// OpenCode CLI 解析/引用、模型目录、NDJSON 映射、运行时(假子进程注入)。
// 本环境没有真 opencode CLI:这里全部用假件,不声称真实回合已验证。
import { describe, expect, it } from 'vitest';
import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { PassThrough } from 'node:stream';
import {
  buildOpenCodeSpawnPlan, deleteOpenCodeProviderSession, killOpenCodeChildTree,
  makeCaptureRunner, quoteWindowsArg, resolveOpenCodeBin, siblingExeCandidates,
  type OpenCodeCaptureRunner, type OpenCodeChild, type OpenCodeSpawner,
} from '../src/opencode/cli.js';
import {
  OpenCodeRuntime, OpenCodeTurnMapper, detectAutoApproveFlag,
  isOpenCodeSessionNotFound, openCodePermissionPlan,
} from '../src/opencode/runtime.js';
import {
  OpenCodeModelCatalog, groupOpenCodeModels, parseOpenCodeModels,
} from '../src/models.js';
import type { ProtocolEvent } from '../src/protocol/types.js';

// ---------------------------------------------------------------- 假子进程

class FakeChild extends EventEmitter {
  pid = 4242;
  stdout = new PassThrough();
  stderr = new PassThrough();
  stdinText = '';
  stdinEnded = false;
  kills: string[] = [];
  stdin = {
    write: (data: string) => { this.stdinText += data; return true; },
    end: () => { this.stdinEnded = true; },
    on: () => this.stdin,
  };
  kill(signal?: NodeJS.Signals): boolean {
    this.kills.push(signal ?? 'SIGTERM');
    setImmediate(() => this.emit('close', null, signal ?? 'SIGTERM'));
    return true;
  }
  line(obj: unknown): void {
    this.stdout.write(`${JSON.stringify(obj)}\n`);
  }
  close(code: number | null = 0): void {
    setImmediate(() => this.emit('close', code, null));
  }
}

type SpawnCall = { command: string; args: string[]; cwd: string; child: FakeChild };

function makeSpawner(
  handlers: Array<(child: FakeChild, call: SpawnCall) => void>,
): { spawner: OpenCodeSpawner; calls: SpawnCall[] } {
  const calls: SpawnCall[] = [];
  const spawner: OpenCodeSpawner = (plan) => {
    const child = new FakeChild();
    const call: SpawnCall = { command: plan.command, args: plan.args, cwd: plan.cwd, child };
    calls.push(call);
    const handler = handlers[Math.min(calls.length - 1, handlers.length - 1)];
    setImmediate(() => handler?.(child, call));
    return child as unknown as OpenCodeChild;
  };
  return { spawner, calls };
}

const ev = (type: string, part: Record<string, unknown>, sessionID = 'ses_abc123') => ({
  type, timestamp: 1, sessionID, part,
});
const textPart = (text: string, id = 'prt_1') => ev('text', { type: 'text', id, text });
const stepFinish = (tokens: Record<string, unknown> = {}, cost = 0) => ev('step_finish', {
  type: 'step-finish', id: 'prt_step', reason: 'stop', cost,
  tokens: { input: 10, output: 5, reasoning: 2, cache: { read: 3, write: 1 }, ...tokens },
});

function makeRuntime(opts: {
  handlers: Array<(child: FakeChild, call: SpawnCall) => void>;
  captureRunner?: OpenCodeCaptureRunner;
  providerSessionId?: string | null;
  forkSession?: boolean;
  permissionMode?: string;
  model?: string | null;
  cwd?: string;
  imageDir?: string;
  stallTimeoutMs?: number;
}) {
  const events: ProtocolEvent[] = [];
  const { spawner, calls } = makeSpawner(opts.handlers);
  const runtime = new OpenCodeRuntime({
    appSessionId: 'app-session-1',
    cwd: opts.cwd ?? process.cwd(),
    providerSessionId: opts.providerSessionId ?? null,
    forkSession: opts.forkSession,
    permissionMode: opts.permissionMode ?? 'default',
    model: opts.model ?? null,
    imageDir: opts.imageDir,
    stallTimeoutMs: opts.stallTimeoutMs,
    abortForceDelayMs: 50,
    emit: (e) => events.push(e),
    spawner,
    captureRunner: opts.captureRunner,
    resolver: () => ({ kind: 'direct', path: 'opencode' }),
    killTree: (child) => { (child as unknown as FakeChild).kill('SIGTERM'); },
  });
  return { runtime, events, calls };
}

const kinds = (events: ProtocolEvent[]) => events.map((e) => e.kind);

// ---------------------------------------------------------------- CLI 解析

describe('resolveOpenCodeBin', () => {
  it('OPENCODE_BIN 覆盖最优先并按扩展名分类', () => {
    expect(resolveOpenCodeBin({ platform: 'win32', env: { OPENCODE_BIN: '"C:\\tools\\opencode.exe"' } }))
      .toEqual({ kind: 'exe', path: 'C:\\tools\\opencode.exe' });
    expect(resolveOpenCodeBin({ platform: 'win32', env: { OPENCODE_BIN: 'C:\\tools\\opencode.cmd' } }).kind).toBe('cmd');
    expect(resolveOpenCodeBin({ platform: 'linux', env: { OPENCODE_BIN: '/opt/oc' } }))
      .toEqual({ kind: 'direct', path: '/opt/oc' });
  });

  it('非 Windows 直接 spawn opencode', () => {
    expect(resolveOpenCodeBin({ platform: 'linux', env: {} })).toEqual({ kind: 'direct', path: 'opencode' });
  });

  it('Windows:where 同时列 exe/cmd 时优先真 exe', () => {
    const r = resolveOpenCodeBin({
      platform: 'win32', env: {},
      whereOutput: () => 'C:\\Users\\u\\AppData\\Roaming\\npm\\opencode.cmd\r\nC:\\Users\\u\\AppData\\Roaming\\npm\\opencode.exe\r\n',
      exists: () => true,
    });
    expect(r).toEqual({ kind: 'exe', path: 'C:\\Users\\u\\AppData\\Roaming\\npm\\opencode.exe' });
  });

  it('Windows:只有 shim 时找 sibling node_modules 真 exe(opencode-ai / @opencode/cli)', () => {
    const shim = 'C:\\npm\\opencode.cmd';
    const candidates = siblingExeCandidates(shim);
    expect(candidates[0]).toContain('node_modules\\opencode-ai\\bin\\opencode.exe');
    expect(candidates.some((c) => c.includes('@opencode\\cli\\bin\\opencode.exe'))).toBe(true);
    const r = resolveOpenCodeBin({
      platform: 'win32', env: {},
      whereOutput: () => `${shim}\r\n`,
      exists: (f) => f === candidates[1],
    });
    expect(r).toEqual({ kind: 'exe', path: candidates[1] });
  });

  it('Windows:只剩 .cmd shim 时保留 cmd;where 无结果退回裸名', () => {
    expect(resolveOpenCodeBin({
      platform: 'win32', env: {},
      whereOutput: () => 'C:\\npm\\opencode.cmd\r\n',
      exists: () => false,
    })).toEqual({ kind: 'cmd', path: 'C:\\npm\\opencode.cmd' });
    expect(resolveOpenCodeBin({
      platform: 'win32', env: {}, whereOutput: () => null, exists: () => false,
    })).toEqual({ kind: 'direct', path: 'opencode' });
  });
});

describe('Windows 引用与 spawn 计划', () => {
  it('quoteWindowsArg:普通原样,空格/特殊字符加引号,尾反斜杠翻倍', () => {
    expect(quoteWindowsArg('run')).toBe('run');
    expect(quoteWindowsArg('--format')).toBe('--format');
    expect(quoteWindowsArg('C:\\my proj\\app')).toBe('"C:\\my proj\\app"');
    expect(quoteWindowsArg('C:\\my proj\\')).toBe('"C:\\my proj\\\\"');
    expect(quoteWindowsArg('a&b')).toBe('"a&b"');
    expect(quoteWindowsArg('')).toBe('""');
    expect(() => quoteWindowsArg('a"b')).toThrow(/非法字符/);
    expect(() => quoteWindowsArg('a\nb')).toThrow(/非法字符/);
  });

  it('.cmd 经 cmd.exe /d /s /c verbatim;exe 参数原样数组', () => {
    const plan = buildOpenCodeSpawnPlan(
      { kind: 'cmd', path: 'C:\\npm\\opencode.cmd' },
      ['run', '--dir', 'C:\\my proj'],
      { comspec: 'C:\\Windows\\System32\\cmd.exe' },
    );
    expect(plan.command).toBe('C:\\Windows\\System32\\cmd.exe');
    expect(plan.args).toEqual(['/d', '/s', '/c', '"C:\\npm\\opencode.cmd run --dir "C:\\my proj""']);
    expect(plan.windowsVerbatimArguments).toBe(true);

    const exe = buildOpenCodeSpawnPlan({ kind: 'exe', path: 'C:\\oc\\opencode.exe' }, ['run', '--dir', 'C:\\a b']);
    expect(exe).toEqual({ command: 'C:\\oc\\opencode.exe', args: ['run', '--dir', 'C:\\a b'], windowsVerbatimArguments: false });
  });

  it('.cmd 路径含 % 拒绝执行(防 cmd 变量展开)', () => {
    expect(() => buildOpenCodeSpawnPlan(
      { kind: 'cmd', path: 'C:\\npm\\opencode.cmd' }, ['run', '--dir', 'C:\\100%\\proj'],
    )).toThrow(/%/);
  });

  it('killOpenCodeChildTree:Windows 走 taskkill /T,POSIX TERM 后 KILL', async () => {
    const child = new FakeChild();
    const taskkills: number[] = [];
    killOpenCodeChildTree(child as unknown as OpenCodeChild, {
      platform: 'win32', spawnTaskkill: (pid) => taskkills.push(pid),
    });
    expect(taskkills).toEqual([4242]);

    const child2 = new FakeChild();
    child2.kill = (signal?: NodeJS.Signals) => { child2.kills.push(signal ?? 'SIGTERM'); return true; };
    killOpenCodeChildTree(child2 as unknown as OpenCodeChild, { platform: 'linux', forceAfterMs: 5 });
    expect(child2.kills).toEqual(['SIGTERM']);
    await new Promise((r) => setTimeout(r, 20));
    expect(child2.kills).toEqual(['SIGTERM', 'SIGKILL']);
  });
});

describe('capture runner / provider 删除', () => {
  it('makeCaptureRunner 收集 stdout/stderr 与退出码,stdin 立即关闭', async () => {
    const { spawner, calls } = makeSpawner([(child) => {
      child.stdout.write('openai/gpt-x\n');
      child.stderr.write('warn\n');
      child.close(0);
    }]);
    const runner = makeCaptureRunner({ spawner, resolver: () => ({ kind: 'direct', path: 'opencode' }) });
    const r = await runner(['models'], { timeoutMs: 1000 });
    expect(r).toEqual({ code: 0, stdout: 'openai/gpt-x\n', stderr: 'warn\n' });
    expect(calls[0].child.stdinEnded).toBe(true);
  });

  it('makeCaptureRunner 超时拒绝 ETIMEDOUT 并杀子进程', async () => {
    const { spawner, calls } = makeSpawner([() => { /* 永不退出 */ }]);
    const runner = makeCaptureRunner({ spawner, resolver: () => ({ kind: 'direct', path: 'opencode' }) });
    await expect(runner(['models'], { timeoutMs: 20 })).rejects.toMatchObject({ code: 'ETIMEDOUT' });
    expect(calls[0].child.kills.length).toBeGreaterThan(0);
  });

  it('deleteOpenCodeProviderSession:合法 id 调 session delete,失败/非法 id 静默 false', async () => {
    const seen: string[][] = [];
    const okRunner: OpenCodeCaptureRunner = async (args) => { seen.push(args); return { code: 0, stdout: '', stderr: '' }; };
    expect(await deleteOpenCodeProviderSession('ses_abc123', okRunner)).toBe(true);
    expect(seen).toEqual([['session', 'delete', 'ses_abc123']]);
    expect(await deleteOpenCodeProviderSession('bad id; rm', okRunner)).toBe(false);
    expect(seen).toHaveLength(1);
    const failRunner: OpenCodeCaptureRunner = async () => { throw new Error('nope'); };
    expect(await deleteOpenCodeProviderSession('ses_abc123', failRunner)).toBe(false);
  });
});

// ---------------------------------------------------------------- 模型目录

describe('OpenCode 模型解析/分组/探针', () => {
  it('parseOpenCodeModels 只认 provider/model 整行,去重保序', () => {
    const ids = parseOpenCodeModels([
      'Available models:',
      'openai/gpt-5.2',
      'anthropic/claude-sonnet-4-5',
      'openrouter/anthropic/claude-x',
      'openai/gpt-5.2',
      'not a model',
      'justoneword',
      '- google/gemini-3-pro',
      '',
    ].join('\n'));
    expect(ids).toEqual([
      'openai/gpt-5.2', 'anthropic/claude-sonnet-4-5',
      'openrouter/anthropic/claude-x', 'google/gemini-3-pro',
    ]);
  });

  it('groupOpenCodeModels 默认组在首,按 provider 分组,条目无 efforts', () => {
    const groups = groupOpenCodeModels(['openai/gpt-5.2', 'anthropic/claude-x', 'openai/gpt-5.2-mini']);
    expect(groups[0]).toEqual({
      id: 'default', label: 'OpenCode 默认',
      models: [{ id: 'default', label: '默认(OpenCode 配置)' }],
    });
    expect(groups[1].label).toBe('OpenAI');
    expect(groups[1].models.map((m) => m.id)).toEqual(['openai/gpt-5.2', 'openai/gpt-5.2-mini']);
    expect(groups[2].label).toBe('Anthropic');
    for (const g of groups) for (const m of g.models) expect(m).not.toHaveProperty('efforts');
  });

  it('catalog 成功带 version 并短缓存;过期后重探', async () => {
    let now = 1000;
    let calls = 0;
    const runner: OpenCodeCaptureRunner = async (args) => {
      calls += 1;
      if (args[0] === '--version') return { code: 0, stdout: '1.2.3\n', stderr: '' };
      return { code: 0, stdout: 'openai/gpt-5.2\n', stderr: '' };
    };
    const catalog = new OpenCodeModelCatalog({ runner, ttlMs: 100, now: () => now });
    const first = await catalog.get();
    expect(first).toMatchObject({ engine: 'opencode', available: true, version: '1.2.3' });
    expect(first.groups[1].models[0].id).toBe('openai/gpt-5.2');
    await catalog.get();
    expect(calls).toBe(2); // 缓存命中,不重跑
    now += 200;
    await catalog.get();
    expect(calls).toBe(4);
  });

  it('catalog CLI 缺失/无模型如实 available:false + 可读 error', async () => {
    const missing: OpenCodeCaptureRunner = async () => {
      const e = new Error('spawn opencode ENOENT') as Error & { code: string };
      e.code = 'ENOENT';
      throw e;
    };
    const r1 = await new OpenCodeModelCatalog({ runner: missing }).get();
    expect(r1.available).toBe(false);
    expect(r1.error).toContain('找不到 OpenCode CLI');
    expect(r1.groups).toHaveLength(1); // 只有默认组

    const empty: OpenCodeCaptureRunner = async (args) => (
      args[0] === '--version'
        ? { code: 0, stdout: '1.0.0\n', stderr: '' }
        : { code: 0, stdout: '\n', stderr: '' }
    );
    const r2 = await new OpenCodeModelCatalog({ runner: empty }).get();
    expect(r2.available).toBe(false);
    expect(r2.error).toContain('没有返回可用模型');
    expect(r2.version).toBe('1.0.0');
  });
});

// ---------------------------------------------------------------- Mapper

describe('OpenCodeTurnMapper', () => {
  it('text 累计重发只补 delta,flush 发整段;原样重发去重', () => {
    const m = new OpenCodeTurnMapper({ idPrefix: 't' });
    expect(kinds(m.map(textPart('你好')))).toEqual(['session_created', 'stream_delta']);
    expect(m.map(textPart('你好'))).toEqual([]);
    const delta = m.map(textPart('你好,世界'));
    expect(delta).toEqual([{ kind: 'stream_delta', content: ',世界' }]);
    expect(m.flushPending()).toEqual([{ kind: 'text', role: 'assistant', content: '你好,世界' }]);
    expect(m.flushPending()).toEqual([]);
    expect(m.sawText).toBe(true);
  });

  it('reasoning → thinking;换种类先 flush 上一段', () => {
    const m = new OpenCodeTurnMapper({ idPrefix: 't' });
    m.map(ev('reasoning', { type: 'reasoning', id: 'r1', text: '想一想' }));
    const out = m.map(textPart('答案'));
    expect(out[0]).toEqual({ kind: 'thinking', content: '想一想' });
    expect(m.flushPending()).toEqual([{ kind: 'text', role: 'assistant', content: '答案' }]);
  });

  it('工具映射:bash→Bash, todowrite→update_plan, task→Task, question→AskUserQuestion, edit 保留原生', () => {
    const m = new OpenCodeTurnMapper({ idPrefix: 't' });
    const tool = (name: string, callID: string, input: unknown, state: Record<string, unknown> = {}) => m.map(ev('tool_use', {
      type: 'tool', tool: name, callID,
      state: { status: 'completed', input, output: 'ok', ...state },
    }));
    expect(tool('bash', 'c1', { command: 'ls' })[1]).toMatchObject({
      kind: 'tool_use', toolName: 'Bash', toolInput: { command: 'ls' },
    });
    const todo = tool('todowrite', 'c2', {
      todos: [
        { content: '第一步', status: 'completed' },
        { content: '第二步', status: 'in_progress' },
        { content: '第三步', status: 'pending' },
      ],
    });
    expect(todo[0]).toMatchObject({
      toolName: 'update_plan',
      toolInput: {
        plan: [
          { step: '第一步', status: 'completed' },
          { step: '第二步', status: 'in_progress' },
          { step: '第三步', status: 'pending' },
        ],
      },
    });
    expect(tool('task', 'c3', { description: '查资料', prompt: 'p' })[0])
      .toMatchObject({ toolName: 'Task', toolInput: { description: '查资料', subagent_type: 'OpenCode' } });
    expect(tool('question', 'c4', { questions: [{ question: '选哪个?' }] })[0])
      .toMatchObject({ toolName: 'AskUserQuestion' });
    expect(tool('edit', 'c5', { filePath: '/a/b.ts', oldString: 'x', newString: 'y' })[0])
      .toMatchObject({ toolName: 'edit', toolInput: { file_path: '/a/b.ts' } });
  });

  it('工具 running→completed 配对稳定 callID;error 状态标 isError;结果只发一次', () => {
    const m = new OpenCodeTurnMapper({ idPrefix: 't' });
    const running = m.map(ev('tool_use', {
      type: 'tool', tool: 'bash', callID: 'c1',
      state: { status: 'running', input: { command: 'make' } },
    }));
    expect(kinds(running)).toEqual(['session_created', 'tool_use']);
    const done = m.map(ev('tool_use', {
      type: 'tool', tool: 'bash', callID: 'c1',
      state: { status: 'error', input: { command: 'make' }, error: 'permission denied' },
    }));
    expect(done).toEqual([{
      kind: 'tool_result', toolId: 't:c1', content: 'permission denied', isError: true,
    }]);
    expect(m.map(ev('tool_use', {
      type: 'tool', tool: 'bash', callID: 'c1',
      state: { status: 'error', input: { command: 'make' }, error: 'permission denied' },
    }))).toEqual([]);
  });

  it('step_finish 聚合 usage/cost,contextTokens 取末步 input+cache', () => {
    const m = new OpenCodeTurnMapper({ idPrefix: 't' });
    m.map(stepFinish({}, 0.01));
    m.map(stepFinish({ input: 20, output: 7, reasoning: 0, cache: { read: 5, write: 0 } }, 0.02));
    const usage = m.usageEvent(1234);
    expect(usage).toMatchObject({
      kind: 'usage', inputTokens: 30, outputTokens: 14,
      cacheReadInputTokens: 8, cacheCreationInputTokens: 1,
      numTurns: 2, contextWindow: 0, contextTokens: 25, durationMs: 1234,
    });
    expect((usage as { totalCostUsd: number }).totalCostUsd).toBeCloseTo(0.03);
  });

  it('error 去重;session id 只认第一个(子代理 id 不劫持)', () => {
    const m = new OpenCodeTurnMapper({ idPrefix: 't' });
    const err = { type: 'error', sessionID: 'ses_abc123', error: { name: 'UnknownError', data: { message: 'boom' } } };
    expect(kinds(m.map(err))).toEqual(['session_created', 'error']);
    expect(m.map(err)).toEqual([]);
    expect(m.map(textPart('hi', 'p9'))).toEqual([{ kind: 'stream_delta', content: 'hi' }]);
    const childEv = { ...textPart('子代理', 'p10'), sessionID: 'ses_child99' };
    expect(kinds(m.map(childEv))).not.toContain('session_created');
    expect(m.sessionId).toBe('ses_abc123');
    expect(m.failed).toBe(true);
  });

  it('flushOpenTools 给未收口工具补结果', () => {
    const m = new OpenCodeTurnMapper({ idPrefix: 't' });
    m.map(ev('tool_use', {
      type: 'tool', tool: 'bash', callID: 'c1',
      state: { status: 'running', input: { command: 'sleep 9' } },
    }));
    expect(m.flushOpenTools('回合已中止', true)).toEqual([{
      kind: 'tool_result', toolId: 't:c1', content: '回合已中止', isError: true,
    }]);
    expect(m.flushOpenTools('x', true)).toEqual([]);
  });

  it('权限计划与 flag 探测/session-not-found 判定', () => {
    expect(openCodePermissionPlan('default')).toEqual({ agent: 'build', autoApprove: false });
    expect(openCodePermissionPlan('dontAsk')).toEqual({ agent: 'build', autoApprove: false });
    expect(openCodePermissionPlan('plan')).toEqual({ agent: 'plan', autoApprove: false });
    expect(openCodePermissionPlan('bypassPermissions')).toEqual({ agent: 'build', autoApprove: true });
    expect(detectAutoApproveFlag('  --auto  auto-approve\n  --dangerously-skip-permissions')).toBe('--auto');
    expect(detectAutoApproveFlag('  --dangerously-skip-permissions  skip')).toBe('--dangerously-skip-permissions');
    expect(detectAutoApproveFlag('  --agent <name>')).toBeNull();
    expect(isOpenCodeSessionNotFound('Session not found: ses_x')).toBe(true);
    expect(isOpenCodeSessionNotFound('Model not found: openai/nope')).toBe(false);
  });
});

// ---------------------------------------------------------------- Runtime

describe('OpenCodeRuntime', () => {
  it('基本回合:prompt 走 stdin 不进 argv,session_created/text/usage/complete 恰好一次', async () => {
    const { runtime, events, calls } = makeRuntime({
      model: 'openai/gpt-5.2',
      handlers: [(child) => {
        child.line(ev('step_start', { type: 'step-start', id: 's1' }));
        child.line(textPart('你好!'));
        child.line(stepFinish({}, 0.005));
        child.close(0);
      }],
    });
    await runtime.send('帮我看看这个项目');
    expect(calls).toHaveLength(1);
    expect(calls[0].args).toEqual([
      'run', '--format', 'json', '--dir', process.cwd(),
      '--model', 'openai/gpt-5.2', '--agent', 'build',
    ]);
    expect(calls[0].args.join(' ')).not.toContain('帮我看看');
    expect(calls[0].child.stdinText).toBe('帮我看看这个项目');
    expect(calls[0].child.stdinEnded).toBe(true);
    expect(kinds(events)).toEqual([
      'session_created', 'stream_delta', 'text', 'usage', 'complete',
    ]);
    expect(events.at(-1)).toEqual({ kind: 'complete', exitCode: 0, aborted: false });
    expect(runtime.currentProviderSessionId()).toBe('ses_abc123');
  });

  it('第二轮 resume 带 --session;plan 模式用 plan agent 且不探 help', async () => {
    let helpCalls = 0;
    const captureRunner: OpenCodeCaptureRunner = async () => {
      helpCalls += 1;
      return { code: 0, stdout: '--auto --fork', stderr: '' };
    };
    const { runtime, calls } = makeRuntime({
      captureRunner,
      providerSessionId: 'ses_old123',
      permissionMode: 'plan',
      handlers: [(child) => { child.line(textPart('计划如下', 'p1')); child.close(0); }],
    });
    await runtime.send('出个计划');
    expect(calls[0].args).toContain('--session');
    expect(calls[0].args).toContain('ses_old123');
    expect(calls[0].args.slice(-2)).toEqual(['--agent', 'plan']);
    expect(helpCalls).toBe(0);
  });

  it('bypass 探测 --auto 优先并缓存;旧版回落 --dangerously-skip-permissions', async () => {
    let helpCalls = 0;
    const captureRunner: OpenCodeCaptureRunner = async () => {
      helpCalls += 1;
      return { code: 0, stdout: 'Usage: opencode run\n  --auto\n  --dangerously-skip-permissions\n  --fork', stderr: '' };
    };
    const { runtime, calls } = makeRuntime({
      captureRunner,
      permissionMode: 'bypassPermissions',
      handlers: [(child) => { child.line(textPart('好')); child.close(0); }],
    });
    await runtime.send('一');
    await runtime.send('二');
    expect(calls[0].args).toContain('--auto');
    expect(calls[0].args).not.toContain('--dangerously-skip-permissions');
    expect(helpCalls).toBe(1); // 能力缓存

    const legacy: OpenCodeCaptureRunner = async () => ({
      code: 0, stdout: '  --dangerously-skip-permissions', stderr: '',
    });
    const second = makeRuntime({
      captureRunner: legacy,
      permissionMode: 'bypassPermissions',
      handlers: [(child) => { child.line(textPart('好')); child.close(0); }],
    });
    await second.runtime.send('一');
    expect(second.calls[0].args).toContain('--dangerously-skip-permissions');
  });

  it('bypass 探不到自动批准 flag:整轮报错,不 spawn run、不悄悄降级', async () => {
    const captureRunner: OpenCodeCaptureRunner = async () => ({
      code: 0, stdout: 'Usage: opencode run --agent <name>', stderr: '',
    });
    const { runtime, events, calls } = makeRuntime({
      captureRunner,
      permissionMode: 'bypassPermissions',
      handlers: [(child) => child.close(0)],
    });
    await runtime.send('做事');
    expect(calls).toHaveLength(0);
    expect(kinds(events)).toEqual(['error', 'complete']);
    expect((events[0] as { content: string }).content).toContain('不支持自动批准');
    expect(events.at(-1)).toMatchObject({ exitCode: 1, aborted: false });
  });

  it('fork 首轮带 --session 源 + --fork,新 id 落定;不支持 --fork 时报错不 spawn', async () => {
    const captureRunner: OpenCodeCaptureRunner = async () => ({
      code: 0, stdout: '--auto --fork', stderr: '',
    });
    const { runtime, calls } = makeRuntime({
      captureRunner,
      providerSessionId: 'ses_src123',
      forkSession: true,
      handlers: [(child) => {
        child.line(ev('text', { type: 'text', id: 'p1', text: '分叉回复' }, 'ses_fork456'));
        child.close(0);
      }],
    });
    await runtime.send('继续');
    expect(calls[0].args).toContain('--fork');
    expect(calls[0].args).toContain('ses_src123');
    expect(runtime.currentProviderSessionId()).toBe('ses_fork456');

    const noFork: OpenCodeCaptureRunner = async () => ({ code: 0, stdout: '--auto', stderr: '' });
    const second = makeRuntime({
      captureRunner: noFork,
      providerSessionId: 'ses_src123',
      forkSession: true,
      handlers: [(child) => child.close(0)],
    });
    await second.runtime.send('继续');
    expect(second.calls).toHaveLength(0);
    expect(kinds(second.events)).toEqual(['error', 'complete']);
    expect((second.events[0] as { content: string }).content).toContain('--fork');
  });

  it('图片:imagePaths 与 data URI 都走 --file;坏附件整轮报错不 spawn', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'oc-img-'));
    const img = path.join(dir, 'photo.png');
    fs.writeFileSync(img, Buffer.from('89504e47', 'hex'));
    try {
      const { runtime, calls } = makeRuntime({
        imageDir: path.join(dir, 'chat-images'),
        handlers: [(child) => { child.line(textPart('看到了')); child.close(0); }],
      });
      await runtime.send('', [], [img]);
      expect(calls[0].args).toContain('--file');
      expect(calls[0].args).toContain(img);
      expect(calls[0].child.stdinText).toContain('请查看我上传的图片');

      const dataUri = `data:image/png;base64,${Buffer.from('89504e47', 'hex').toString('base64')}`;
      await runtime.send('看这张', [dataUri]);
      const fileArgs = calls[1].args.filter((a) => a.endsWith('.png'));
      expect(fileArgs).toHaveLength(1);
      expect(fs.existsSync(fileArgs[0])).toBe(true);

      const bad = makeRuntime({ handlers: [(child) => child.close(0)] });
      await bad.runtime.send('看图', [], [path.join(dir, 'missing.png')]);
      expect(bad.calls).toHaveLength(0);
      expect(kinds(bad.events)).toEqual(['error', 'complete']);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  it('错误路径:error 事件/exit 非零尾巴/spawn ENOENT/空回复都如实报错,complete 恰好一次', async () => {
    const errEv = makeRuntime({
      handlers: [(child) => {
        child.line({ type: 'error', sessionID: 'ses_abc123', error: { data: { message: 'provider auth failed' } } });
        child.close(0);
      }],
    });
    await errEv.runtime.send('hi');
    expect(kinds(errEv.events)).toEqual(['session_created', 'error', 'complete']);
    expect(errEv.events.at(-1)).toMatchObject({ exitCode: 1 });

    const nonzero = makeRuntime({
      handlers: [(child) => {
        child.stdout.write('not json noise\n');
        child.stderr.write('Error: model unavailable\n');
        child.close(1);
      }],
    });
    await nonzero.runtime.send('hi');
    const errText = nonzero.events.find((e) => e.kind === 'error') as { content: string };
    expect(errText.content).toContain('model unavailable');
    expect(kinds(nonzero.events).filter((k) => k === 'complete')).toHaveLength(1);

    const enoent = makeRuntime({
      handlers: [(child) => {
        const e = new Error('spawn opencode ENOENT') as Error & { code: string };
        e.code = 'ENOENT';
        setImmediate(() => child.emit('error', e));
      }],
    });
    await enoent.runtime.send('hi');
    expect((enoent.events.find((e) => e.kind === 'error') as { content: string }).content)
      .toContain('找不到 OpenCode CLI');

    const empty = makeRuntime({ handlers: [(child) => child.close(0)] });
    await empty.runtime.send('hi');
    expect((empty.events.find((e) => e.kind === 'error') as { content: string }).content)
      .toContain('没有返回任何内容');
    expect(empty.events.at(-1)).toMatchObject({ exitCode: 1, aborted: false });
  });

  it('resume 目标不存在且无有用事件:fresh 重试一次并提示;已有工具事件绝不重试', async () => {
    const { runtime, events, calls } = makeRuntime({
      providerSessionId: 'ses_gone123',
      handlers: [
        (child) => {
          child.stderr.write('Error: Session not found: ses_gone123\n');
          child.close(1);
        },
        (child) => {
          child.line(ev('text', { type: 'text', id: 'p1', text: '新会话回复' }, 'ses_new456'));
          child.close(0);
        },
      ],
    });
    await runtime.send('继续聊');
    expect(calls).toHaveLength(2);
    expect(calls[0].args).toContain('ses_gone123');
    expect(calls[1].args).not.toContain('--session');
    const errors = events.filter((e) => e.kind === 'error') as Array<{ content: string }>;
    expect(errors).toHaveLength(1);
    expect(errors[0].content).toContain('另起新会话');
    expect(events.at(-1)).toMatchObject({ exitCode: 0, aborted: false });
    expect(runtime.currentProviderSessionId()).toBe('ses_new456');

    const withTool = makeRuntime({
      providerSessionId: 'ses_gone123',
      handlers: [(child) => {
        child.line(ev('tool_use', {
          type: 'tool', tool: 'bash', callID: 'c1',
          state: { status: 'completed', input: { command: 'ls' }, output: 'a.txt' },
        }, 'ses_gone123'));
        child.stderr.write('Error: Session not found\n');
        child.close(1);
      }],
    });
    await withTool.runtime.send('继续');
    expect(withTool.calls).toHaveLength(1); // 已有副作用,不重试
    expect(withTool.events.at(-1)).toMatchObject({ exitCode: 1 });
  });

  it('abort 杀子进程、部分回复落库、complete aborted;下一轮可正常跑', async () => {
    const { runtime, events, calls } = makeRuntime({
      handlers: [
        (child) => { child.line(textPart('说到一半')); /* 挂住 */ },
        (child) => { child.line(textPart('第二轮好了', 'p2')); child.close(0); },
      ],
    });
    const first = runtime.send('长任务');
    await new Promise((r) => setTimeout(r, 20));
    await runtime.abort();
    await first;
    expect(calls[0].child.kills.length).toBeGreaterThan(0);
    expect(events).toContainEqual(expect.objectContaining({ kind: 'text', content: '说到一半' }));
    expect(events.filter((e) => e.kind === 'complete')).toEqual([
      { kind: 'complete', exitCode: 1, aborted: true },
    ]);
    await runtime.send('再来');
    expect(calls).toHaveLength(2);
    expect(events.at(-1)).toMatchObject({ kind: 'complete', exitCode: 0, aborted: false });
  });

  it('并发 send 串行化:第二轮等第一轮子进程落定才 spawn', async () => {
    const order: string[] = [];
    const { runtime, calls } = makeRuntime({
      handlers: [
        (child) => { order.push('first'); setTimeout(() => child.close(0), 30); child.line(textPart('一')); },
        (child) => { order.push('second'); child.line(textPart('二', 'p2')); child.close(0); },
      ],
    });
    await Promise.all([runtime.send('一'), runtime.send('二')]);
    expect(order).toEqual(['first', 'second']);
    expect(calls).toHaveLength(2);
  });

  it('update/set*Live 改下一轮参数;无审批卡;askUser 如实拒绝', async () => {
    const { runtime, calls } = makeRuntime({
      handlers: [(child) => { child.line(textPart('好')); child.close(0); }],
    });
    runtime.update({ model: 'anthropic/claude-x', permissionMode: 'plan', cwd: process.cwd() });
    await runtime.setModelLive('google/gemini-3-pro');
    await runtime.send('hi');
    expect(calls[0].args).toContain('google/gemini-3-pro');
    expect(calls[0].args.slice(-2)).toEqual(['--agent', 'plan']);
    expect(runtime.pendingPermissions()).toEqual([]);
    runtime.answerPermission('nope', { allow: true });
    const ask = await runtime.askUser([{ question: '?' }]);
    expect(ask.answered).toBe(false);
    expect(ask.reason).toContain('OpenCode');
  });

  it('非法 model/session/cwd 整轮报错不 spawn', async () => {
    const badModel = makeRuntime({ model: 'not a model; rm -rf', handlers: [(c) => c.close(0)] });
    await badModel.runtime.send('hi');
    expect(badModel.calls).toHaveLength(0);
    expect((badModel.events[0] as { content: string }).content).toContain('模型 id 不合法');

    const badSession = makeRuntime({ providerSessionId: 'bad id!', handlers: [(c) => c.close(0)] });
    await badSession.runtime.send('hi');
    expect(badSession.calls).toHaveLength(0);
    expect((badSession.events[0] as { content: string }).content).toContain('会话 id 不合法');

    const badCwd = makeRuntime({ cwd: '/definitely/not/here-oc', handlers: [(c) => c.close(0)] });
    await badCwd.runtime.send('hi');
    expect(badCwd.calls).toHaveLength(0);
    expect((badCwd.events[0] as { content: string }).content).toContain('工作目录不存在');
  });

  it('静默看门狗:超时杀进程并报错,complete 非 aborted', async () => {
    const { runtime, events, calls } = makeRuntime({
      stallTimeoutMs: 30,
      handlers: [() => { /* 无任何输出挂住 */ }],
    });
    await runtime.send('hi');
    expect(calls[0].child.kills.length).toBeGreaterThan(0);
    expect(events.some((e) => e.kind === 'error'
      && (e as { content: string }).content.includes('没有任何输出'))).toBe(true);
    expect(events.at(-1)).toMatchObject({ kind: 'complete', exitCode: 1, aborted: false });
  });

  it('shutdown 中止在跑回合并等落定', async () => {
    const { runtime } = makeRuntime({
      handlers: [(child) => { child.line(textPart('跑着')); }],
    });
    const turn = runtime.send('长任务');
    await new Promise((r) => setTimeout(r, 20));
    expect(await runtime.shutdown(1000)).toBe(true);
    await turn;
  });
});
