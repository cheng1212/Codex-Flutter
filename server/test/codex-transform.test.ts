// Codex ThreadEvent → ProtocolEvent 映射。事件样本取自 codex-cli 0.146.1 对本地假 Responses 服务器的实测输出。
import { describe, expect, it } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { ThreadEvent } from '@openai/codex-sdk';
import { CodexTurnMapper, unwrapShellCommand, todoItemsToPlan, usageDelta, isNoiseMessage } from '../src/protocol/codex-transform.js';
import { cleanExecOutput, findDenials, patchFiles, pickPatchFor, looksDenied, lastTokenInfo, rateLimitsFromLines, latestRateLimits } from '../src/protocol/rollout.js';
import type { ProtocolEvent } from '../src/protocol/types.js';

const run = (events: unknown[], opts: Partial<ConstructorParameters<typeof CodexTurnMapper>[0]> = {}) => {
  const m = new CodexTurnMapper({ idPrefix: 't1', ...opts });
  const out: ProtocolEvent[] = [];
  for (const e of events) out.push(...m.map(e as ThreadEvent));
  return { m, out };
};

describe('CodexTurnMapper · 实测事件流', () => {
  it('reasoning / todo_list / command_execution / file_change / agent_message 全链路', () => {
    // codex-cli 0.146.1 实测输出(假服务器脚本:update_plan + exec_command + apply_patch + update_plan + 消息)
    const { m, out } = run([
      { type: 'thread.started', thread_id: '01a22f36-ad33-78c0-a117-e53f6c9a9309' },
      { type: 'turn.started' },
      { type: 'item.completed', item: { id: 'item_0', type: 'reasoning', text: '**Plan** I will run a command' } },
      { type: 'item.started', item: { id: 'item_1', type: 'todo_list', items: [{ text: 'run echo', completed: false }, { text: 'write file', completed: false }] } },
      { type: 'item.started', item: { id: 'item_2', type: 'command_execution', command: "/bin/bash -lc 'echo hi && sleep 1 && ls /nonexist'", aggregated_output: '', exit_code: null, status: 'in_progress' } },
      { type: 'item.completed', item: { id: 'item_2', type: 'command_execution', command: "/bin/bash -lc 'echo hi && sleep 1 && ls /nonexist'", aggregated_output: "ls: cannot access '/nonexist': No such file or directory\n", exit_code: 2, status: 'failed' } },
      { type: 'item.started', item: { id: 'item_3', type: 'file_change', changes: [{ path: '/tmp/cx/a.txt', kind: 'add' }], status: 'in_progress' } },
      { type: 'item.completed', item: { id: 'item_3', type: 'file_change', changes: [{ path: '/tmp/cx/a.txt', kind: 'add' }], status: 'completed' } },
      { type: 'item.updated', item: { id: 'item_1', type: 'todo_list', items: [{ text: 'run echo', completed: true }, { text: 'write file', completed: true }] } },
      { type: 'item.completed', item: { id: 'item_4', type: 'agent_message', text: 'All done. 完成' } },
      { type: 'item.completed', item: { id: 'item_1', type: 'todo_list', items: [{ text: 'run echo', completed: true }, { text: 'write file', completed: true }] } },
      { type: 'turn.completed', usage: { input_tokens: 3000, cached_input_tokens: 1200, cache_write_input_tokens: 0, output_tokens: 150, reasoning_output_tokens: 30 } },
    ], { patchLookup: () => '*** Begin Patch\n*** Add File: a.txt\n+hello\n*** End Patch\n' });
    expect(out).toEqual([
      { kind: 'thinking', content: '**Plan** I will run a command' },
      { kind: 'tool_use', toolId: 't1:item_1', toolName: 'update_plan', toolInput: { plan: [{ step: 'run echo', status: 'in_progress' }, { step: 'write file', status: 'pending' }] } },
      { kind: 'tool_use', toolId: 't1:item_2', toolName: 'Bash', toolInput: { command: 'echo hi && sleep 1 && ls /nonexist' } },
      { kind: 'tool_result', toolId: 't1:item_2', content: "ls: cannot access '/nonexist': No such file or directory\n[exit code 2]", isError: true },
      { kind: 'tool_use', toolId: 't1:item_3', toolName: 'apply_patch', toolInput: { file_path: 'A /tmp/cx/a.txt', changes: [{ path: '/tmp/cx/a.txt', kind: 'add' }] } },
      { kind: 'tool_result', toolId: 't1:item_3', content: '*** Begin Patch\n*** Add File: a.txt\n+hello\n*** End Patch\n', isError: false },
      // 同 toolId 重发 = App 原地更新计划面板
      { kind: 'tool_use', toolId: 't1:item_1', toolName: 'update_plan', toolInput: { plan: [{ step: 'run echo', status: 'completed' }, { step: 'write file', status: 'completed' }] } },
      { kind: 'text', role: 'assistant', content: 'All done. 完成' },
      { kind: 'tool_use', toolId: 't1:item_1', toolName: 'update_plan', toolInput: { plan: [{ step: 'run echo', status: 'completed' }, { step: 'write file', status: 'completed' }] } },
      { kind: 'tool_result', toolId: 't1:item_1', content: '计划已更新', isError: false },
    ]);
    expect(m.finalText).toBe('All done. 完成');
    expect(m.usage?.input_tokens).toBe(3000);
    expect(m.openToolCount()).toBe(0);
  });

  it('mcp_tool_call:mcp__<server>__<tool>;结果取文本块;"user cancelled" 记为拦截', () => {
    const { m, out } = run([
      { type: 'item.started', item: { id: 'item_0', type: 'mcp_tool_call', server: 'codex_flutter', tool: 'CronCreate', arguments: { cron: '0 9 * * *', prompt: 'daily' }, result: null, error: null, status: 'in_progress' } },
      { type: 'item.completed', item: { id: 'item_0', type: 'mcp_tool_call', server: 'codex_flutter', tool: 'CronCreate', arguments: { cron: '0 9 * * *', prompt: 'daily' }, result: { content: [{ type: 'text', text: '{"id":"c1"}' }], structured_content: null }, error: null, status: 'completed' } },
      { type: 'item.completed', item: { id: 'item_1', type: 'mcp_tool_call', server: 'fs', tool: 'write', arguments: {}, result: null, error: { message: 'user cancelled MCP tool call' }, status: 'failed' } },
    ]);
    expect(out[0]).toEqual({ kind: 'tool_use', toolId: 't1:item_0', toolName: 'mcp__codex_flutter__CronCreate', toolInput: { cron: '0 9 * * *', prompt: 'daily' } });
    expect(out[1]).toEqual({ kind: 'tool_result', toolId: 't1:item_0', content: '{"id":"c1"}', isError: false });
    // 只有 completed 的调用也补发 tool_use(不丢卡)
    expect(out[2]).toMatchObject({ kind: 'tool_use', toolName: 'mcp__fs__write' });
    expect(out[3]).toEqual({ kind: 'tool_result', toolId: 't1:item_1', content: 'user cancelled MCP tool call', isError: true });
    expect(m.deniedOutputs).toEqual(['user cancelled MCP tool call']);
  });

  it('collab_tool_call(SDK 类型外,实测):spawn_agent → Task 卡(子代理面板)', () => {
    const { out } = run([
      { type: 'item.started', item: { id: 'item_0', type: 'collab_tool_call', tool: 'spawn_agent', sender_thread_id: 'p', receiver_thread_ids: [], prompt: 'say hi', agents_states: {}, status: 'in_progress' } },
      { type: 'item.completed', item: { id: 'item_0', type: 'collab_tool_call', tool: 'spawn_agent', sender_thread_id: 'p', receiver_thread_ids: ['sub1'], prompt: 'say hi', agents_states: { sub1: { status: 'pending_init', message: null } }, status: 'completed' } },
    ]);
    expect(out[0]).toEqual({ kind: 'tool_use', toolId: 't1:item_0', toolName: 'Task', toolInput: { description: 'say hi', subagent_type: 'Codex' } });
    expect(out[1]).toEqual({ kind: 'tool_result', toolId: 't1:item_0', content: 'sub1: pending_init', isError: false });
  });

  it('web_search / 噪音 error item / 未知 item 兜底成通用卡', () => {
    const { out } = run([
      { type: 'item.started', item: { id: 'item_0', type: 'web_search', query: 'codex sdk' } },
      { type: 'item.completed', item: { id: 'item_0', type: 'web_search', query: 'codex sdk' } },
      { type: 'item.completed', item: { id: 'item_1', type: 'error', message: 'Falling back from WebSockets to HTTPS transport. 401' } },
      { type: 'item.completed', item: { id: 'item_2', type: 'error', message: 'Heads up: Long threads and multiple compactions can cause the model to be less accurate.' } },
      { type: 'item.completed', item: { id: 'item_3', type: 'error', message: 'real warning' } },
      { type: 'item.completed', item: { id: 'item_4', type: 'image_generation', status: 'completed', path: 'x.png' } },
    ]);
    expect(out[0]).toMatchObject({ toolName: 'WebSearch', toolInput: { query: 'codex sdk' } });
    expect(out[1]).toMatchObject({ kind: 'tool_result', content: '已搜索:codex sdk' });
    expect(out[2]).toEqual({ kind: 'error', content: 'real warning' });
    expect(out[3]).toMatchObject({ kind: 'tool_use', toolName: 'image_generation', toolInput: { status: 'completed', path: 'x.png' } });
    expect(out).toHaveLength(5);
  });

  it('image_generation completed 带 result → assistant 图片行;只有 saved_path 时留给 rollout 补发', () => {
    const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=';
    const { m, out } = run([
      { type: 'item.completed', item: { id: 'ig_1', type: 'image_generation', status: 'completed', revised_prompt: '猫', result: png, saved_path: '/home/u/.codex/generated_images/ig_1.png' } },
      { type: 'item.completed', item: { id: 'ig_2', type: 'image_generation', status: 'completed', saved_path: '/home/u/.codex/generated_images/ig_2.png' } },
      { type: 'item.completed', item: { id: 'ig_3', type: 'image_generation', status: 'failed', result: png } },
    ]);
    expect(out).toEqual([
      { kind: 'text', role: 'assistant', content: '', images: [`data:image/png;base64,${png}`] },
      { kind: 'tool_use', toolId: 't1:ig_3', toolName: 'image_generation', toolInput: { status: 'failed', result: png } },
      { kind: 'tool_result', toolId: 't1:ig_3', content: JSON.stringify({ status: 'failed', result: png }), isError: true },
    ]);
    expect(m.generatedImageIds.has('ig_1')).toBe(true);
  });

  it('image_view(exec 流里的查看图片):本地文件读成 data URI 挂到 tool_result.images;文件缺失只留路径', () => {
    const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=', 'base64');
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'codex-view-img-'));
    try {
      const file = path.join(dir, '预览 图.png');
      fs.writeFileSync(file, png);
      const ref = `file:///${file.replace(/\\/g, '/')}`;
      const { out } = run([
        { type: 'item.started', item: { id: 'iv_1', type: 'image_view', path: ref } },
        { type: 'item.completed', item: { id: 'iv_1', type: 'image_view', path: ref } },
        { type: 'item.completed', item: { id: 'iv_2', type: 'ImageView', path: path.join(dir, 'missing.png') } },
      ]);
      const dataUri = `data:image/png;base64,${png.toString('base64')}`;
      expect(out[0]).toEqual({ kind: 'tool_use', toolId: 't1:iv_1', toolName: '查看图片', toolInput: { path: file } });
      expect(out[1]).toEqual({ kind: 'tool_result', toolId: 't1:iv_1', content: '', isError: false, images: [dataUri] });
      expect(out[2]).toMatchObject({ kind: 'tool_use', toolId: 't1:iv_2', toolName: '查看图片' });
      expect(out[3]).toMatchObject({ kind: 'tool_result', toolId: 't1:iv_2', content: path.join(dir, 'missing.png'), isError: false });
      expect((out[3] as { images?: string[] }).images).toBeUndefined();
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  it('mcp_tool_call 结果里的 image 内容块 → tool_result.images data URI;坏/非图块降级成 [图片] 文本', () => {
    const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=';
    const { out } = run([
      { type: 'item.started', item: { id: 'm1', type: 'mcp_tool_call', server: 's', tool: 'shot', arguments: {}, status: 'in_progress' } },
      { type: 'item.completed', item: { id: 'm1', type: 'mcp_tool_call', server: 's', tool: 'shot', arguments: {}, status: 'completed', result: { content: [{ type: 'text', text: '已截图' }, { type: 'image', data: png, mimeType: 'image/png' }, { type: 'image', data: 'bad!!', mimeType: 'image/png' }] } } },
    ]);
    expect(out[0]).toMatchObject({ kind: 'tool_use', toolName: 'mcp__s__shot' });
    expect(out[1]).toEqual({
      kind: 'tool_result', toolId: 't1:m1', content: '已截图\n[图片]', isError: false,
      images: [`data:image/png;base64,${png}`],
    });
  });

  it('item.updated 带增量文本 → stream_delta / thinking_delta,completed 发整段', () => {
    const { out } = run([
      { type: 'item.updated', item: { id: 'a', type: 'agent_message', text: '你好' } },
      { type: 'item.updated', item: { id: 'a', type: 'agent_message', text: '你好,世界' } },
      { type: 'item.updated', item: { id: 'r', type: 'reasoning', text: '想' } },
      { type: 'item.completed', item: { id: 'a', type: 'agent_message', text: '你好,世界' } },
    ]);
    expect(out).toEqual([
      { kind: 'stream_delta', content: '你好' },
      { kind: 'stream_delta', content: ',世界' },
      { kind: 'thinking_delta', content: '想' },
      { kind: 'text', role: 'assistant', content: '你好,世界' },
    ]);
  });

  it('跨轮 toolId 不撞号:不同前缀', () => {
    const a = run([{ type: 'item.started', item: { id: 'item_0', type: 'command_execution', command: 'ls', aggregated_output: '', status: 'in_progress' } }], { idPrefix: 'aa' });
    const b = run([{ type: 'item.started', item: { id: 'item_0', type: 'command_execution', command: 'ls', aggregated_output: '', status: 'in_progress' } }], { idPrefix: 'bb' });
    expect((a.out[0] as { toolId: string }).toolId).not.toBe((b.out[0] as { toolId: string }).toolId);
    expect(a.m.openToolCount()).toBe(1);
  });
});

describe('辅助函数', () => {
  it('unwrapShellCommand:bash -lc / PowerShell -Command;普通命令不动', () => {
    expect(unwrapShellCommand("/bin/bash -lc 'echo hi && ls'")).toBe('echo hi && ls');
    expect(unwrapShellCommand("/bin/zsh -lc 'echo '\\''q'\\'''")).toBe("echo 'q'");
    expect(unwrapShellCommand('"C:\\WINDOWS\\System32\\WindowsPowerShell\\v1.0\\powershell.exe" -Command "Get-ChildItem"')).toBe('Get-ChildItem');
    expect(unwrapShellCommand('python -c "print(1)"')).toBe('python -c "print(1)"');
    expect(unwrapShellCommand('ls -la')).toBe('ls -la');
  });

  it('todoItemsToPlan:第一个未完成 = in_progress', () => {
    expect(todoItemsToPlan([{ text: 'a', completed: true }, { text: 'b', completed: false }, { text: 'c', completed: false }]))
      .toEqual([{ step: 'a', status: 'completed' }, { step: 'b', status: 'in_progress' }, { step: 'c', status: 'pending' }]);
  });

  it('usageDelta:线程累计相减;input 扣掉缓存命中;累计倒退按本次值', () => {
    expect(usageDelta(
      { input_tokens: 4000, cached_input_tokens: 1600, cache_write_input_tokens: 0, output_tokens: 200 },
      { input_tokens: 3000, cached_input_tokens: 1200, cache_write_input_tokens: 0, output_tokens: 150 },
    )).toEqual({ inputTokens: 600, outputTokens: 50, cacheReadInputTokens: 400, cacheCreationInputTokens: 0 });
    expect(usageDelta({ input_tokens: 100, cached_input_tokens: 0, output_tokens: 5 }, { input_tokens: 900, cached_input_tokens: 0, output_tokens: 50 }))
      .toEqual({ inputTokens: 100, outputTokens: 5, cacheReadInputTokens: 0, cacheCreationInputTokens: 0 });
  });

  it('isNoiseMessage', () => {
    expect(isNoiseMessage('Reconnecting... 2/5 (unexpected status 401)')).toBe(true);
    expect(isNoiseMessage('unexpected status 401')).toBe(false);
    // 换模型续聊提醒:非致命,不当红字错误
    expect(isNoiseMessage("This session was recorded with model `gpt-6.1-sol` but is resuming with `gpt-6-luna`. Consider switching back to `gpt-6.1-sol` as it may affect Codex performance.")).toBe(true);
  });

  it('换模型续聊警告不产出 error 事件(error 事件与 error item 两条路)', () => {
    const msg = "This session was recorded with model `gpt-6.1-sol` but is resuming with `gpt-6-luna`. Consider switching back to `gpt-6.1-sol` as it may affect Codex performance.";
    const m = new CodexTurnMapper({ idPrefix: 't' });
    expect(m.map({ type: 'error', message: msg } as never)).toEqual([]);
    expect(m.map({ type: 'item.completed', item: { id: 'e1', type: 'error', message: msg } } as never)).toEqual([]);
    expect(m.failed).toBe(false);
  });

  it('cleanExecOutput:剥 exec_command / apply_patch 输出头,取退出码(实测格式)', () => {
    expect(cleanExecOutput("Chunk ID: eb686b\nWall time: 0.0000 seconds\nProcess exited with code 1\nOriginal token count: 17\nOutput:\ntouch: cannot touch '/var/x': Read-only file system\n"))
      .toEqual({ body: "touch: cannot touch '/var/x': Read-only file system\n", exitCode: 1 });
    expect(cleanExecOutput('Exit code: 0\nWall time: 0.1 seconds\nOutput:\nSuccess. Updated the following files:\nA a.txt\n'))
      .toEqual({ body: 'Success. Updated the following files:\nA a.txt\n', exitCode: 0 });
    expect(cleanExecOutput('Plan updated')).toEqual({ body: 'Plan updated', exitCode: null });
  });

  it('findDenials:沙箱/审批拒绝(含不出 SDK item 的 apply_patch);网络特征仅在 workspace-write 下算', () => {
    const lines = [
      { type: 'response_item', payload: { type: 'function_call', name: 'exec_command', call_id: 'c1', arguments: '{"cmd":"touch /var/x"}' } },
      { type: 'response_item', payload: { type: 'function_call_output', call_id: 'c1', output: "Process exited with code 1\nOutput:\ntouch: cannot touch '/var/x': Read-only file system\n" } },
      { type: 'response_item', payload: { type: 'custom_tool_call', name: 'apply_patch', call_id: 'p1', input: '*** Begin Patch\n*** Add File: /var/z\n+x\n*** End Patch\n' } },
      { type: 'response_item', payload: { type: 'custom_tool_call_output', call_id: 'p1', output: 'patch rejected: writing outside of the project; rejected by user approval settings' } },
      { type: 'response_item', payload: { type: 'function_call', name: 'exec_command', call_id: 'c2', arguments: '{"cmd":"curl x"}' } },
      { type: 'response_item', payload: { type: 'function_call_output', call_id: 'c2', output: 'Output:\ncurl: (6) Could not resolve host: x\n' } },
      { type: 'response_item', payload: { type: 'function_call', name: 'exec_command', call_id: 'c3', arguments: '{"cmd":"ls"}' } },
      { type: 'response_item', payload: { type: 'function_call_output', call_id: 'c3', output: 'Output:\na\n' } },
    ];
    expect(findDenials(lines).map((d) => d.input)).toEqual(['touch /var/x', '*** Begin Patch\n*** Add File: /var/z\n+x\n*** End Patch\n']);
    expect(findDenials(lines, { network: true }).map((d) => d.input)).toContain('curl x');
    expect(looksDenied('all good')).toBe(false);
  });

  it('patchFiles / pickPatchFor:绝对路径 item 匹配相对路径补丁', () => {
    const p1 = '*** Begin Patch\n*** Update File: src/a.ts\n@@\n-x\n+y\n*** End Patch\n';
    const p2 = '*** Begin Patch\n*** Add File: b.md\n+hi\n*** Delete File: c.md\n*** End Patch\n';
    expect(patchFiles(p2)).toEqual([{ path: 'b.md', kind: 'add' }, { path: 'c.md', kind: 'delete' }]);
    expect(pickPatchFor([p1, p2], ['/home/u/proj/src/a.ts'])).toBe(p1);
    expect(pickPatchFor([p1, p2], ['/home/u/proj/b.md'])).toBe(p2);
    expect(pickPatchFor([p1], ['/x/zzz.ts'])).toBeNull();
  });

  it('lastTokenInfo:取最后一个 token_count(实测结构)', () => {
    const info = lastTokenInfo([
      { type: 'event_msg', payload: { type: 'token_count', info: { total_token_usage: { input_tokens: 1 }, last_token_usage: { input_tokens: 1 }, model_context_window: 1 } } },
      { type: 'event_msg', payload: { type: 'token_count', info: { total_token_usage: { input_tokens: 6000, cached_input_tokens: 2400, output_tokens: 300 }, last_token_usage: { input_tokens: 1000, cached_input_tokens: 400, output_tokens: 50 }, model_context_window: 258400 } } },
      { type: 'event_msg', payload: { type: 'token_count', info: null } },
    ]);
    expect(info).toMatchObject({ contextWindow: 258400, total: { input_tokens: 6000 }, last: { input_tokens: 1000 } });
  });

  it('rateLimitsFromLines:primary 5h + secondary 7d,剩余=100-已用', () => {
    const snap = rateLimitsFromLines([
      { timestamp: '2026-12-02T10:00:00.000Z', type: 'event_msg', payload: { type: 'token_count', info: {}, rate_limits: { limit_id: 'codex', primary: { used_percent: 41, window_minutes: 300, resets_at: 1792171200 }, secondary: { used_percent: 12.5, window_minutes: 10080, resets_at: 1792600000 }, plan_type: 'plus' } } },
    ]);
    expect(snap).toEqual({
      planType: 'plus',
      updatedAt: '2026-12-02T10:00:00.000Z',
      windows: [
        { windowMinutes: 300, usedPercent: 41, remainingPercent: 59, resetsAt: new Date(1792171200 * 1000).toISOString() },
        { windowMinutes: 10080, usedPercent: 12.5, remainingPercent: 87.5, resetsAt: new Date(1792600000 * 1000).toISOString() },
      ],
    });
  });

  it('rateLimitsFromLines:secondary null / primary 就是 10080 时只给一个 7 天窗口', () => {
    const snap = rateLimitsFromLines([
      { type: 'event_msg', payload: { type: 'token_count', rate_limits: { primary: { used_percent: 87, window_minutes: 10080, resets_at: 1788160471 }, secondary: null, plan_type: 'prolite' } } },
    ]);
    expect(snap?.planType).toBe('prolite');
    expect(snap?.updatedAt).toBeNull();
    expect(snap?.windows).toEqual([
      { windowMinutes: 10080, usedPercent: 87, remainingPercent: 13, resetsAt: new Date(1788160471 * 1000).toISOString() },
    ]);
  });

  it('rateLimitsFromLines:取最后一个带 rate_limits 的,无数据/坏数据返回 null', () => {
    expect(rateLimitsFromLines([])).toBeNull();
    expect(rateLimitsFromLines([{ type: 'event_msg', payload: { type: 'token_count', info: {} } }])).toBeNull();
    expect(rateLimitsFromLines([
      { type: 'event_msg', payload: { type: 'token_count', rate_limits: { primary: null, secondary: null } } },
    ])).toBeNull();
    const snap = rateLimitsFromLines([
      { timestamp: '2026-12-02T09:00:00.000Z', type: 'event_msg', payload: { type: 'token_count', rate_limits: { primary: { used_percent: 10, window_minutes: 300, resets_at: 1792171200 } } } },
      { timestamp: '2026-12-02T10:00:00.000Z', type: 'event_msg', payload: { type: 'token_count', rate_limits: { primary: { used_percent: 20, window_minutes: 300, resets_at: 1792171200 } } } },
      { type: 'event_msg', payload: { type: 'token_count', info: null } },
    ]);
    expect(snap?.windows[0].remainingPercent).toBe(80);
    expect(snap?.updatedAt).toBe('2026-12-02T10:00:00.000Z');
  });

  it('latestRateLimits:目录不存在降级 null', () => {
    expect(latestRateLimits('/nonexistent-codex-sessions-dir')).toBeNull();
  });
});
