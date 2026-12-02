// SessionRuntime(Codex 版)回合编排:session_created / 用量增量 / 单一 complete / 中止 /
// 丢失线程降级 / 提权重试卡 / 计划模式批准卡 / 问询卡 / 手动压缩 / 复制会话 / 图片 / 看门狗。
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { randomUUID } from 'node:crypto';
import type { ThreadEvent } from '@openai/codex-sdk';
import { SessionRuntime, ESCALATE_TOOL, PLAN_TOOL, ASK_TOOL, effortOf, isLostConversationError } from '../src/protocol/sdk-client.js';
import { PLAN_PREFIX, PLAN_APPROVED_PROMPT, ESCALATED_PROMPT, COMPACT_PROMPT } from '../src/protocol/codex-options.js';
import { clearRolloutPathCache } from '../src/protocol/rollout.js';
import type { ProtocolEvent } from '../src/protocol/types.js';
import { makeFactory, untilAborted, appendRollout, line, tokenCount, usage } from './helpers/fake-codex.js';

let root: string;
beforeEach(() => {
  root = fs.mkdtempSync(path.join(os.tmpdir(), 'codexf-rt-'));
  clearRolloutPathCache();
});
afterEach(() => {
  fs.rmSync(root, { recursive: true, force: true });
});

function collect() {
  const events: ProtocolEvent[] = [];
  return { events, emit: (e: ProtocolEvent) => events.push(e) };
}

const waitFor = async (pred: () => boolean, ms = 2000) => {
  const end = Date.now() + ms;
  while (!pred()) {
    if (Date.now() > end) throw new Error('waitFor timeout');
    await new Promise((r) => setTimeout(r, 5));
  }
};

const kinds = (events: ProtocolEvent[]) => events.map((e) => e.kind);

describe('SessionRuntime · 基本回合', () => {
  it('新线程:session_created → 映射事件 → 一条 usage(新线程无基线)→ 单一 complete', async () => {
    const tid = randomUUID();
    const { factory, calls } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: tid } as ThreadEvent;
      appendRollout(root, tid, [tokenCount([1200, 400, 50], [1200, 400, 50])]);
      yield { type: 'turn.started' } as ThreadEvent;
      yield { type: 'item.completed', item: { id: 'item_0', type: 'reasoning', text: 'think' } } as ThreadEvent;
      yield { type: 'item.started', item: { id: 'item_1', type: 'command_execution', command: "/bin/bash -lc 'ls'", aggregated_output: '', status: 'in_progress' } } as ThreadEvent;
      yield { type: 'item.completed', item: { id: 'item_1', type: 'command_execution', command: "/bin/bash -lc 'ls'", aggregated_output: 'a\n', exit_code: 0, status: 'completed' } } as ThreadEvent;
      yield { type: 'item.completed', item: { id: 'item_2', type: 'agent_message', text: '完成' } } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(1200, 400, 50) } as ThreadEvent;
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/work/demo', emit, codexFactory: factory, sessionsRoot: root, model: 'gpt-5.5', thinkingLevel: 'high' });
    await rt.send('hi');
    // context_usage 是瞬态实时上下文(item 完成时读 rollout 尾),不参与顺序断言
    expect(kinds(events).filter((k) => k !== 'context_usage')).toEqual(['session_created', 'thinking', 'tool_use', 'tool_result', 'text', 'usage', 'complete']);
    expect(events.find((e) => e.kind === 'context_usage')).toEqual({ kind: 'context_usage', contextTokens: 1200 });
    expect(rt.currentProviderSessionId()).toBe(tid);
    expect(events.find((e) => e.kind === 'tool_use')).toMatchObject({ toolName: 'Bash', toolInput: { command: 'ls' } });
    const u = events.find((e) => e.kind === 'usage') as Extract<ProtocolEvent, { kind: 'usage' }>;
    expect(u).toMatchObject({ inputTokens: 800, cacheReadInputTokens: 400, outputTokens: 50, contextTokens: 1200, contextWindow: 258400, numTurns: 1, totalCostUsd: 0 });
    expect(events.at(-1)).toEqual({ kind: 'complete', exitCode: 0, aborted: false });
    expect(calls[0].threadOptions).toMatchObject({ sandboxMode: 'workspace-write', approvalPolicy: 'never', model: 'gpt-5.5', modelReasoningEffort: 'high', workingDirectory: '/work/demo', skipGitRepoCheck: true });
    expect(calls[0].resumeId).toBeNull();
  });

  it('resume:turn.completed 的累计用量减去 rollout 里上轮末的累计 = 本轮增量', async () => {
    const tid = randomUUID();
    appendRollout(root, tid, [tokenCount([3000, 1200, 150], [1000, 400, 50])]);
    const { factory, calls } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: tid } as ThreadEvent;
      appendRollout(root, tid, [tokenCount([4000, 1600, 200], [1000, 400, 50])]);
      yield { type: 'item.completed', item: { id: 'item_0', type: 'agent_message', text: 'ok' } } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(4000, 1600, 200) } as ThreadEvent;
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', providerSessionId: tid, cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    await rt.send('继续');
    expect(calls[0].resumeId).toBe(tid);
    expect(kinds(events)).not.toContain('session_created'); // 同一线程不重复发
    const u = events.find((e) => e.kind === 'usage');
    expect(u).toMatchObject({ inputTokens: 600, cacheReadInputTokens: 400, outputTokens: 50, numTurns: 1 });
  });

  it('turn.failed:错误只报一次(顶层 error 同文去重,Reconnecting 噪音不报),complete exitCode=1', async () => {
    const { factory } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      yield { type: 'error', message: 'Reconnecting... 1/5 (unexpected status 401)' } as ThreadEvent;
      yield { type: 'error', message: 'unexpected status 401 Unauthorized' } as ThreadEvent;
      yield { type: 'turn.failed', error: { message: 'unexpected status 401 Unauthorized' } } as ThreadEvent;
      throw new Error('Codex Exec exited with code 1: boom');
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    await rt.send('x');
    const errs = events.filter((e) => e.kind === 'error');
    expect(errs).toHaveLength(1);
    expect(errs[0]).toMatchObject({ content: 'unexpected status 401 Unauthorized' });
    expect(events.filter((e) => e.kind === 'complete')).toEqual([{ kind: 'complete', exitCode: 1, aborted: false }]);
  });

  it('进程异常退出(无 turn.failed):剥掉 "Codex Exec exited" 前缀报给用户', async () => {
    const { factory } = makeFactory(async function* () {
      throw new Error('Codex Exec exited with code 1: Error loading config.toml: bad');
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    await rt.send('x');
    expect(events.find((e) => e.kind === 'error')).toMatchObject({ content: 'Error loading config.toml: bad' });
    expect(events.at(-1)).toMatchObject({ kind: 'complete', exitCode: 1 });
  });

  it('中止:杀进程 → complete{aborted:true} 恰好一条;回合落定,下一轮可再发', async () => {
    let n = 0;
    const { factory } = makeFactory(async function* (call) {
      n += 1;
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      if (n === 1) {
        yield { type: 'item.started', item: { id: 'item_0', type: 'command_execution', command: 'sleep 99', aggregated_output: '', status: 'in_progress' } } as ThreadEvent;
        await untilAborted(call.signal);
      }
      yield { type: 'turn.completed', usage: usage(1, 0, 1) } as ThreadEvent;
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    const p = rt.send('long');
    await waitFor(() => events.some((e) => e.kind === 'tool_use'));
    await rt.abort();
    await p;
    expect(events.filter((e) => e.kind === 'complete')).toEqual([{ kind: 'complete', exitCode: 1, aborted: true }]);
    await rt.send('again');
    expect(events.at(-1)).toEqual({ kind: 'complete', exitCode: 0, aborted: false });
  });

  it('resume 的线程在磁盘上丢了:提示一次,丢掉旧 id 另起新线程重发同一条消息', async () => {
    const newId = randomUUID();
    const { factory, calls } = makeFactory(async function* (call) {
      if (call.resumeId) throw new Error('Codex Exec exited with code 1: Error: thread/resume: thread/resume failed: no rollout found for thread id deadbeef (code -32600)');
      yield { type: 'thread.started', thread_id: newId } as ThreadEvent;
      yield { type: 'item.completed', item: { id: 'item_0', type: 'agent_message', text: 'fresh' } } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(10, 0, 1) } as ThreadEvent;
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', providerSessionId: randomUUID(), cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    await rt.send('同一条');
    expect(calls).toHaveLength(2);
    expect(calls[1].resumeId).toBeNull();
    expect(calls[1].input).toBe('同一条');
    expect(events.filter((e) => e.kind === 'error')).toHaveLength(1);
    expect(events.find((e) => e.kind === 'session_created')).toMatchObject({ providerSessionId: newId });
    expect(events.at(-1)).toMatchObject({ kind: 'complete', exitCode: 0 });
    expect(isLostConversationError('no rollout found for thread id x')).toBe(true);
  });

  it('看门狗:整段静默且无在跑工具 → 报错并中断,回合落定', async () => {
    const { factory } = makeFactory(async function* (call) {
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      await untilAborted(call.signal);
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root, approvalTimeoutMs: 40 });
    await rt.send('x');
    expect(events.some((e) => e.kind === 'error' && /没有任何输出/.test(e.content))).toBe(true);
    expect(events.at(-1)).toMatchObject({ kind: 'complete', aborted: true });
  });
});

describe('SessionRuntime · 权限等价设计', () => {
  it('沙箱拦截(rollout 里的拒绝输出,SDK 不出 item)→ 弹「放开沙箱」卡;允许 → 完全访问续跑一轮;单一 complete', async () => {
    const tid = randomUUID();
    const { factory, calls } = makeFactory(async function* (_call, i) {
      yield { type: 'thread.started', thread_id: tid } as ThreadEvent;
      if (i === 0) {
        appendRollout(root, tid, [
          line('response_item', { type: 'function_call', name: 'exec_command', call_id: 'c1', arguments: JSON.stringify({ cmd: 'touch /etc/x' }) }),
          line('response_item', { type: 'function_call_output', call_id: 'c1', output: "Chunk ID: 1\nWall time: 0 seconds\nProcess exited with code 1\nOriginal token count: 9\nOutput:\ntouch: cannot touch '/etc/x': Read-only file system\n" }),
          tokenCount([1000, 0, 10], [1000, 0, 10]),
        ]);
        yield { type: 'item.completed', item: { id: 'item_0', type: 'agent_message', text: '被拦了' } } as ThreadEvent;
        yield { type: 'turn.completed', usage: usage(1000, 0, 10) } as ThreadEvent;
      } else {
        appendRollout(root, tid, [tokenCount([2500, 500, 30], [1500, 500, 20])]);
        yield { type: 'item.completed', item: { id: 'item_0', type: 'agent_message', text: '重试成功' } } as ThreadEvent;
        yield { type: 'turn.completed', usage: usage(2500, 500, 30) } as ThreadEvent;
      }
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    const p = rt.send('建文件');
    await waitFor(() => rt.pendingPermissions().length === 1);
    const req = rt.pendingPermissions()[0];
    expect(req.toolName).toBe(ESCALATE_TOOL);
    expect(JSON.stringify(req.input)).toContain('touch /etc/x');
    expect(kinds(events)).not.toContain('complete'); // 等卡期间回合不收尾(App 显示「待确认」)
    // SDK 没出 item 的被拦命令补成卡片(失败态),排在审批卡之前
    const hidden = events.filter((e) => e.kind === 'tool_use' && (e as { toolName: string }).toolName === 'Bash');
    expect(hidden).toEqual([expect.objectContaining({ toolInput: { command: 'touch /etc/x' } })]);
    expect(events.find((e) => e.kind === 'tool_result')).toMatchObject({ isError: true, content: expect.stringContaining('Read-only file system') });
    rt.answerPermission(req.requestId, { allow: true });
    await p;
    expect(calls).toHaveLength(2);
    expect(calls[1].threadOptions.sandboxMode).toBe('danger-full-access');
    expect(calls[1].resumeId).toBe(tid);
    expect(String(calls[1].input)).toContain(ESCALATED_PROMPT);
    expect(events.filter((e) => e.kind === 'complete')).toEqual([{ kind: 'complete', exitCode: 0, aborted: false }]);
    // 两阶段用量累加成一条
    const u = events.filter((e) => e.kind === 'usage');
    expect(u).toHaveLength(1);
    expect(u[0]).toMatchObject({ inputTokens: 1000 + 1000, cacheReadInputTokens: 500, outputTokens: 30, numTurns: 2 });
  });

  it('提权卡勾「本会话总是允许」→ 之后的回合直接完全访问,不再弹卡;拒绝 → 不续跑', async () => {
    const tid = randomUUID();
    const deny = "Output:\npatch rejected: writing outside of the project; rejected by user approval settings";
    const { factory, calls } = makeFactory(async function* (_call, i) {
      yield { type: 'thread.started', thread_id: tid } as ThreadEvent;
      if (i === 0) {
        appendRollout(root, tid, [
          line('response_item', { type: 'custom_tool_call', name: 'apply_patch', call_id: 'p1', input: '*** Begin Patch\n*** Add File: /etc/a\n+x\n*** End Patch\n' }),
          line('response_item', { type: 'custom_tool_call_output', call_id: 'p1', output: deny }),
        ]);
      }
      yield { type: 'turn.completed', usage: usage(10, 0, 1) } as ThreadEvent;
    });
    const { emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    const p = rt.send('x');
    await waitFor(() => rt.pendingPermissions().length === 1);
    rt.answerPermission(rt.pendingPermissions()[0].requestId, { allow: true, rememberTool: true });
    await p;
    expect(calls).toHaveLength(2);
    await rt.send('y');
    expect(calls).toHaveLength(3);
    expect(calls[2].threadOptions.sandboxMode).toBe('danger-full-access');
    // 跳过确认模式下用户 MCP 服务器也自动批准;手机桥 MCP 始终挂着
    expect(rt.pendingPermissions()).toHaveLength(0);
  });

  it('dontAsk:被拦也不弹卡;bypassPermissions:danger-full-access', async () => {
    const tid = randomUUID();
    const { factory, calls } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: tid } as ThreadEvent;
      appendRollout(root, tid, [
        line('response_item', { type: 'function_call', name: 'exec_command', call_id: 'c9', arguments: '{"cmd":"curl x"}' }),
        line('response_item', { type: 'function_call_output', call_id: 'c9', output: 'Output:\ncurl: (6) Could not resolve host: x' }),
      ]);
      yield { type: 'turn.completed', usage: usage(1, 0, 1) } as ThreadEvent;
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root, permissionMode: 'dontAsk' });
    await rt.send('x');
    expect(events.some((e) => e.kind === 'permission_request')).toBe(false);
    rt.update({ permissionMode: 'bypassPermissions' });
    await rt.send('y');
    expect(calls[1].threadOptions.sandboxMode).toBe('danger-full-access');
    expect(events.some((e) => e.kind === 'permission_request')).toBe(false);
  });

  it('计划模式:只读沙箱 + 前缀约束;回合末弹 ExitPlanMode 卡;批准 → 切回 default 并执行', async () => {
    const tid = randomUUID();
    const { factory, calls } = makeFactory(async function* (_call, i) {
      yield { type: 'thread.started', thread_id: tid } as ThreadEvent;
      yield { type: 'item.completed', item: { id: 'item_0', type: 'agent_message', text: i === 0 ? '计划:1. 改 a 2. 测试' : '已执行' } } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(10, 0, 1) } as ThreadEvent;
    });
    const modes: string[] = [];
    const { events, emit } = collect();
    const rt = new SessionRuntime({
      appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root,
      permissionMode: 'plan', onPermissionModeChange: (m) => modes.push(m),
    });
    const p = rt.send('重构 a');
    await waitFor(() => rt.pendingPermissions().length === 1);
    const req = rt.pendingPermissions()[0];
    expect(req.toolName).toBe(PLAN_TOOL);
    expect(req.input).toEqual({ plan: '计划:1. 改 a 2. 测试' });
    expect(calls[0].threadOptions.sandboxMode).toBe('read-only');
    expect(calls[0].input).toBe(PLAN_PREFIX + '重构 a');
    rt.answerPermission(req.requestId, { allow: true });
    await p;
    expect(modes).toEqual(['default']);
    expect(calls[1].threadOptions.sandboxMode).toBe('workspace-write');
    expect(calls[1].input).toBe(PLAN_APPROVED_PROMPT);
    expect(events.filter((e) => e.kind === 'complete')).toHaveLength(1);
  });

  it('计划模式:拒绝并留言 → 带反馈再出一版计划(仍只读);拒绝不留言 → 结束', async () => {
    const { factory, calls } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      yield { type: 'item.completed', item: { id: 'item_0', type: 'agent_message', text: '计划' } } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(10, 0, 1) } as ThreadEvent;
    });
    const { emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root, permissionMode: 'plan' });
    const p = rt.send('x');
    await waitFor(() => rt.pendingPermissions().length === 1);
    rt.answerPermission(rt.pendingPermissions()[0].requestId, { allow: false, message: '别动数据库' });
    await waitFor(() => calls.length === 2 && rt.pendingPermissions().length === 1);
    expect(calls[1].threadOptions.sandboxMode).toBe('read-only');
    expect(String(calls[1].input)).toContain('别动数据库');
    rt.answerPermission(rt.pendingPermissions()[0].requestId, { allow: false });
    await p;
    expect(calls).toHaveLength(2);
  });

  it('问询卡(手机桥 AskUserQuestion):弹卡等作答,返回 answers;中止后不再弹', async () => {
    const { factory } = makeFactory(async function* (call) {
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      await untilAborted(call.signal);
    });
    const { emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    const p = rt.send('x');
    await new Promise((r) => setTimeout(r, 10));
    const asking = rt.askUser([{ question: 'Q?', options: [{ label: 'A' }, { label: 'B' }] }]);
    await waitFor(() => rt.pendingPermissions().length === 1);
    const req = rt.pendingPermissions()[0];
    expect(req.toolName).toBe(ASK_TOOL);
    rt.answerPermission(req.requestId, { allow: true, updatedInput: { answers: { 'Q?': 'A' } } });
    await expect(asking).resolves.toEqual({ answered: true, answers: { 'Q?': 'A' }, message: undefined });
    await rt.abort();
    await p;
    await expect(rt.askUser([])).resolves.toMatchObject({ answered: false });
  });
});

describe('SessionRuntime · 压缩 / 复制 / 图片 / 参数', () => {
  it('/compact:压缩阈值压到 1 + 固定确认提示;rollout 出现 context_compacted → 发 manual 压缩事件', async () => {
    const tid = randomUUID();
    appendRollout(root, tid, [tokenCount([90000, 0, 100], [90000, 0, 100])]);
    const { factory, calls } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: tid } as ThreadEvent;
      appendRollout(root, tid, [line('event_msg', { type: 'context_compacted' }), tokenCount([95000, 0, 110], [5000, 0, 10])]);
      yield { type: 'item.completed', item: { id: 'item_0', type: 'agent_message', text: '已压缩' } } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(95000, 0, 110) } as ThreadEvent;
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', providerSessionId: tid, cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    await rt.send('/compact');
    expect(calls[0].options.config).toMatchObject({ model_auto_compact_token_limit: 1 });
    expect(calls[0].input).toBe(COMPACT_PROMPT);
    expect(events.find((e) => e.kind === 'context_compacted')).toEqual({ kind: 'context_compacted', trigger: 'manual', preTokens: 90000, postTokens: 5000 });
  });

  it('复制会话:首轮前拷 rollout 得到新线程,session_created 回填,resume 新 id', async () => {
    const src = randomUUID();
    appendRollout(root, src, [line('event_msg', { type: 'user_message', message: 'old' })]);
    let resumed: string | null = null;
    const { factory } = makeFactory(async function* (call) {
      resumed = call.resumeId;
      yield { type: 'thread.started', thread_id: call.resumeId! } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(1, 0, 1) } as ThreadEvent;
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', providerSessionId: src, forkSession: true, cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    await rt.send('分叉后第一句');
    const created = events.filter((e) => e.kind === 'session_created');
    expect(created).toHaveLength(1);
    const forked = (created[0] as { providerSessionId: string }).providerSessionId;
    expect(forked).not.toBe(src);
    expect(resumed).toBe(forked);
    const files = fs.readdirSync(root, { recursive: true }).map(String);
    expect(files.some((f) => f.includes(forked))).toBe(true);
  });

  it('图片:data URI 落盘成 local_image 输入;坏图丢弃', async () => {
    const { factory, calls } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(1, 0, 1) } as ThreadEvent;
    });
    const { emit } = collect();
    const imageDir = path.join(root, 'img');
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root, imageDir });
    await rt.send('看图', ['data:image/png;base64,iVBORw0KGgo=', 'data:text/plain;base64,AAAA']);
    const input = calls[0].input as { type: string; path?: string; text?: string }[];
    expect(input[0]).toEqual({ type: 'text', text: '看图' });
    expect(input).toHaveLength(2);
    expect(input[1].type).toBe('local_image');
    expect(fs.existsSync(input[1].path!)).toBe(true);
  });

  it('图片:imagePaths 已落盘路径直接拼 local_image;非白名单扩展与不存在的文件丢弃', async () => {
    const { factory, calls } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(1, 0, 1) } as ThreadEvent;
    });
    const { emit } = collect();
    const imgDir = path.join(root, 'img2');
    fs.mkdirSync(imgDir, { recursive: true });
    const real = path.join(imgDir, 'a.jpg');
    fs.writeFileSync(real, Buffer.from('fake-jpeg'));
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    await rt.send('看这几张', [], [real, path.join(imgDir, 'evil.exe'), path.join(imgDir, 'missing.png')]);
    const input = calls[0].input as { type: string; path?: string; text?: string }[];
    expect(input[0]).toEqual({ type: 'text', text: '看这几张' });
    expect(input).toHaveLength(2); // 只有真实存在的 jpg 留下
    expect(input[1]).toEqual({ type: 'local_image', path: real });
  });

  it('空文字 + 有图片时补默认指令,绝不把空 prompt 交给 CLI', async () => {
    const { factory, calls } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(1, 0, 1) } as ThreadEvent;
    });
    const { emit } = collect();
    const imgDir = path.join(root, 'img3');
    fs.mkdirSync(imgDir, { recursive: true });
    const real = path.join(imgDir, 'b.png');
    fs.writeFileSync(real, Buffer.from('fake-png'));
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    await rt.send('', [], [real]);
    const input = calls[0].input as { type: string; path?: string; text?: string }[];
    expect(input[0]).toEqual({ type: 'text', text: '请查看我上传的图片，并确认你能打开它们。' });
    expect(input[1]).toEqual({ type: 'local_image', path: real });
  });

  it('路由模型 + 手机桥 MCP:config 深合并,env 叠加 process.env,上游模型名改写', async () => {
    const { factory, calls } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(1, 0, 1) } as ThreadEvent;
    });
    const { emit } = collect();
    const rt = new SessionRuntime({
      appSessionId: 'sess-1', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root, model: 'my-glm',
      routeOptions: { config: { model_provider: 'glm', model_providers: { glm: { name: 'glm', base_url: 'http://x' } } }, env: { CODEX_API_KEY: 'k' }, model: 'glm-5' },
      bridge: { url: 'http://127.0.0.1:3005', token: 'tok' },
    });
    await rt.send('x');
    const cfg = calls[0].options.config as Record<string, Record<string, Record<string, unknown>>>;
    expect(cfg.model_provider).toBe('glm');
    expect(cfg.mcp_servers.codex_flutter).toMatchObject({
      default_tools_approval_mode: 'approve', tool_timeout_sec: 3600,
      env: { CODEXF_URL: 'http://127.0.0.1:3005', CODEXF_TOKEN: 'tok', CODEXF_SESSION_ID: 'sess-1' },
    });
    expect(calls[0].options.env?.CODEX_API_KEY).toBe('k');
    expect(calls[0].options.env?.PATH).toBe(process.env.PATH);
    expect(calls[0].threadOptions.model).toBe('glm-5');
  });

  it('effortOf:on/未设 = 不注入;合法强度透传;未知值丢弃', () => {
    expect(effortOf(undefined)).toBeUndefined();
    expect(effortOf('on')).toBeUndefined();
    expect(effortOf('xhigh')).toBe('xhigh');
    expect(effortOf('bogus')).toBeUndefined();
  });
});

describe('SessionRuntime · 审计修复回归', () => {
  it('丢线程标记不跨回合:上一轮「标记后被中止」,下一轮普通失败不能扔掉 thread id', async () => {
    const tid = randomUUID();
    const { factory, calls } = makeFactory(async function* (call, i) {
      yield { type: 'thread.started', thread_id: tid } as ThreadEvent;
      if (i === 0) {
        // 丢线程错误先以顶层 error 事件出现(retryLost 被置位),随后用户中止
        yield { type: 'error', message: `thread/resume failed: no rollout found for thread id ${tid}` } as ThreadEvent;
        await untilAborted(call.signal);
      }
      yield { type: 'turn.failed', error: { message: 'unexpected status 500' } } as ThreadEvent;
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', providerSessionId: tid, cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    const p = rt.send('一');
    await waitFor(() => calls.length === 1);
    await new Promise((r) => setTimeout(r, 10));
    await rt.abort();
    await p;
    await rt.send('二');
    expect(calls).toHaveLength(2); // 没有误触发「另起新线程重发」
    expect(calls[1].resumeId).toBe(tid);
    expect(rt.currentProviderSessionId()).toBe(tid);
    expect(events.some((e) => e.kind === 'error' && /已丢失/.test(e.content))).toBe(false);
    expect(events.at(-1)).toMatchObject({ kind: 'complete', exitCode: 1, aborted: false });
  });

  it('中止后强裁:僵住的进程迟到的事件不再发出(不串进下一回合)', async () => {
    let release: () => void = () => {};
    const gate = new Promise<void>((r) => { release = r; });
    const { factory } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      await gate; // 无视 signal:模拟杀不掉的进程
      yield { type: 'item.completed', item: { id: 'item_9', type: 'agent_message', text: '迟到的话' } } as ThreadEvent;
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root, abortForceDelayMs: 10 });
    const p = rt.send('x');
    await new Promise((r) => setTimeout(r, 10));
    await rt.abort();
    await p;
    expect(events.at(-1)).toMatchObject({ kind: 'complete', aborted: true });
    release();
    await new Promise((r) => setTimeout(r, 20));
    expect(events.some((e) => e.kind === 'text')).toBe(false);
  });

  it('update 不带 thinkingLevel 键(PATCH 改模式)保留推理强度;带键 undefined 才回到默认', async () => {
    const { factory, calls } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(1, 0, 1) } as ThreadEvent;
    });
    const { emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root, thinkingLevel: 'high' });
    rt.update({ permissionMode: 'dontAsk', model: null, routeOptions: null });
    await rt.send('a');
    expect(calls[0].threadOptions.modelReasoningEffort).toBe('high');
    rt.update({ thinkingLevel: undefined });
    await rt.send('b');
    expect(calls[1].threadOptions.modelReasoningEffort).toBeUndefined();
  });

  it('问询卡:请求方断开(signal 中止)→ 撤卡广播 permission_resolved,返回未作答', async () => {
    const { factory } = makeFactory(async function* (call) {
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      await untilAborted(call.signal);
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    const p = rt.send('x');
    await new Promise((r) => setTimeout(r, 10));
    const ac = new AbortController();
    const asking = rt.askUser([{ question: 'Q?', options: [{ label: 'A' }, { label: 'B' }] }], ac.signal);
    await waitFor(() => rt.pendingPermissions().length === 1);
    const { requestId } = rt.pendingPermissions()[0];
    ac.abort();
    await expect(asking).resolves.toMatchObject({ answered: false });
    expect(rt.pendingPermissions()).toHaveLength(0);
    expect(events).toContainEqual({ kind: 'permission_resolved', requestId });
    await rt.abort();
    await p;
  });

  it('提权卡超时:撤卡广播 permission_resolved,回合照常收尾', async () => {
    const tid = randomUUID();
    const { factory } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: tid } as ThreadEvent;
      appendRollout(root, tid, [
        line('response_item', { type: 'function_call', name: 'exec_command', call_id: 'c1', arguments: JSON.stringify({ cmd: 'touch /etc/x' }) }),
        line('response_item', { type: 'function_call_output', call_id: 'c1', output: 'Output:\nRead-only file system\n' }),
      ]);
      yield { type: 'turn.completed', usage: usage(1, 0, 1) } as ThreadEvent;
    });
    const { events, emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root, approvalTimeoutMs: 30 });
    await rt.send('x');
    const req = events.find((e) => e.kind === 'permission_request') as Extract<ProtocolEvent, { kind: 'permission_request' }>;
    expect(events).toContainEqual({ kind: 'permission_resolved', requestId: req.requestId });
    expect(events.at(-1)).toMatchObject({ kind: 'complete', exitCode: 0 });
  });
});

describe('SessionRuntime · 硬拦修复', () => {
  it('提权记忆不覆盖 plan:切计划模式仍只读并弹批准卡,计划卡 rememberTool 不被记住', async () => {
    const tid = randomUUID();
    const deny = "Output:\npatch rejected: writing outside of the project; rejected by user approval settings";
    const { factory, calls } = makeFactory(async function* (_call, i) {
      yield { type: 'thread.started', thread_id: tid } as ThreadEvent;
      if (i === 0) {
        appendRollout(root, tid, [
          line('response_item', { type: 'custom_tool_call', name: 'apply_patch', call_id: 'p1', input: '*** Begin Patch\n*** Add File: /etc/a\n+x\n*** End Patch\n' }),
          line('response_item', { type: 'custom_tool_call_output', call_id: 'p1', output: deny }),
        ]);
      }
      yield { type: 'item.completed', item: { id: 'item_0', type: 'agent_message', text: '计划文本' } } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(10, 0, 1) } as ThreadEvent;
    });
    const { emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    // 先拿到「本会话总是允许」提权记忆
    const p1 = rt.send('x');
    await waitFor(() => rt.pendingPermissions().length === 1);
    rt.answerPermission(rt.pendingPermissions()[0].requestId, { allow: true, rememberTool: true });
    await p1;
    expect(calls[1].threadOptions.sandboxMode).toBe('danger-full-access');
    // 切 plan:提权记忆不能顶掉只读,批准卡照常弹
    rt.update({ permissionMode: 'plan' });
    const p2 = rt.send('做计划');
    await waitFor(() => rt.pendingPermissions().length === 1);
    expect(rt.pendingPermissions()[0].toolName).toBe(PLAN_TOOL);
    expect(calls[2].threadOptions.sandboxMode).toBe('read-only');
    expect(String(calls[2].input)).toContain(PLAN_PREFIX);
    rt.answerPermission(rt.pendingPermissions()[0].requestId, { allow: true, rememberTool: true });
    await p2;
    // 再进 plan:上一张计划卡勾了 rememberTool 也不能自动批准
    rt.update({ permissionMode: 'plan' });
    const p3 = rt.send('再做计划');
    await waitFor(() => rt.pendingPermissions().length === 1);
    expect(rt.pendingPermissions()[0].toolName).toBe(PLAN_TOOL);
    rt.answerPermission(rt.pendingPermissions()[0].requestId, { allow: false });
    await p3;
  });

  it('问询卡 rememberTool 不被记住:下次问询照常弹卡', async () => {
    const { factory } = makeFactory(async function* () {
      yield { type: 'turn.completed', usage: usage(1, 0, 1) } as ThreadEvent;
    });
    const { emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    const q1 = rt.askUser([{ question: 'Q1?' }]);
    await waitFor(() => rt.pendingPermissions().length === 1);
    expect(rt.pendingPermissions()[0].toolName).toBe(ASK_TOOL);
    rt.answerPermission(rt.pendingPermissions()[0].requestId, { allow: true, rememberTool: true, updatedInput: { answers: {} } });
    await q1;
    const q2 = rt.askUser([{ question: 'Q2?' }]);
    await waitFor(() => rt.pendingPermissions().length === 1);
    rt.answerPermission(rt.pendingPermissions()[0].requestId, { allow: false });
    await q2;
  });

  it('update(cwd/providerSessionId):下一轮在新目录 resume 新线程', async () => {
    const tid1 = randomUUID();
    const tid2 = randomUUID();
    const { factory, calls } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: tid1 } as ThreadEvent;
      yield { type: 'turn.completed', usage: usage(1, 0, 1) } as ThreadEvent;
    });
    const { emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/old', emit, codexFactory: factory, sessionsRoot: root });
    await rt.send('x');
    rt.update({ cwd: '/new', providerSessionId: tid2 });
    await rt.send('y');
    expect(calls[1].threadOptions.workingDirectory).toBe('/new');
    expect(calls[1].resumeId).toBe(tid2);
  });

  it('强裁后生成器未落定:return() 被调用,下一轮等它落定才开跑(不与僵尸并发)', async () => {
    let release!: () => void;
    const gate = new Promise<void>((r) => { release = r; });
    let returnCalls = 0;
    let factoryCalls = 0;
    const zombieEvents = {
      [Symbol.asyncIterator]() { return this; },
      next: async () => {
        if (factoryCalls === 1 && returnCalls === 0 && !(zombieEvents as { started?: boolean }).started) {
          (zombieEvents as { started?: boolean }).started = true;
          return { done: false, value: { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent };
        }
        await gate; // 子进程僵死:不发事件、忽略 abort
        return { done: true, value: undefined };
      },
      return: async () => { returnCalls += 1; return { done: true, value: undefined }; },
    };
    const thread = () => ({
      id: null,
      runStreamed: async () => {
        factoryCalls += 1;
        if (factoryCalls === 1) return { events: zombieEvents as unknown as AsyncGenerator<ThreadEvent> };
        return {
          events: (async function* () {
            yield { type: 'turn.completed', usage: usage(1, 0, 1) } as ThreadEvent;
          })(),
        };
      },
    });
    const factory = () => ({ startThread: thread, resumeThread: thread });
    const { events, emit } = collect();
    const rt = new SessionRuntime({
      appSessionId: 'a', cwd: '/w', emit, sessionsRoot: root, abortForceDelayMs: 10,
      codexFactory: factory as never,
    });
    const p1 = rt.send('long');
    await waitFor(() => factoryCalls === 1);
    await rt.abort();
    await p1; // 强裁收尾
    expect(events.at(-1)).toMatchObject({ kind: 'complete', aborted: true });
    expect(returnCalls).toBeGreaterThanOrEqual(1);
    const p2 = rt.send('next');
    await new Promise((r) => setTimeout(r, 40));
    expect(factoryCalls).toBe(1); // 僵尸未落定,下一轮不开跑
    release();
    await p2;
    expect(factoryCalls).toBe(2);
    expect(events.at(-1)).toMatchObject({ kind: 'complete', exitCode: 0 });
  });

  it('shutdown:等子进程落定返回 true;僵死则宽限后返回 false(不无限等)', async () => {
    const { factory } = makeFactory(async function* (call) {
      yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
      await untilAborted(call.signal);
    });
    const { emit } = collect();
    const rt = new SessionRuntime({ appSessionId: 'a', cwd: '/w', emit, codexFactory: factory, sessionsRoot: root });
    const p = rt.send('long');
    await new Promise((r) => setTimeout(r, 20));
    await expect(rt.shutdown(1000)).resolves.toBe(true);
    await p;

    let release!: () => void;
    const gate = new Promise<void>((r) => { release = r; });
    const zombieFactory = () => ({
      startThread: () => ({
        id: null,
        runStreamed: async () => ({
          events: (async function* () {
            yield { type: 'thread.started', thread_id: randomUUID() } as ThreadEvent;
            await gate;
          })(),
        }),
      }),
      resumeThread: () => { throw new Error('unused'); },
    });
    const rt2 = new SessionRuntime({
      appSessionId: 'b', cwd: '/w', emit, sessionsRoot: root, abortForceDelayMs: 10,
      codexFactory: zombieFactory as never,
    });
    const p2 = rt2.send('stuck');
    await new Promise((r) => setTimeout(r, 20));
    await expect(rt2.shutdown(30)).resolves.toBe(false);
    release();
    await p2;
  });
});
