// 本地 Codex 会话导入 / 重载 / 子代理 / 活跃度。rollout 行形状取自 codex-cli 0.146.1 实测文件。
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { randomUUID } from 'node:crypto';
import { openDb, listSessions, listMessages, getSessionByProviderSessionId, deleteSession, createSession, updateSession, appendOutbound } from '../src/db.js';
import {
  importLocalSessions, isTranscriptActive, reloadSessionTranscript, normalizeRollout,
  listSubagents, readSubagentTranscript, subagentCounts,
} from '../src/local-sessions.js';
import { clearRolloutPathCache, findRolloutPath } from '../src/protocol/rollout.js';
import { PLAN_PREFIX, ESCALATED_PROMPT } from '../src/protocol/codex-options.js';
import { appendRollout, line } from './helpers/fake-codex.js';

let home: string;
let sessions: string;

beforeEach(() => {
  home = fs.mkdtempSync(path.join(os.tmpdir(), 'codexf-local-'));
  sessions = path.join(home, 'sessions');
  process.env.CODEX_HOME = home;
  clearRolloutPathCache();
});

afterEach(() => {
  delete process.env.CODEX_HOME;
  fs.rmSync(home, { recursive: true, force: true });
});

const user = (message: string, extra: Record<string, unknown> = {}) => line('event_msg', { type: 'user_message', message, images: [], local_images: [], ...extra });
const assistant = (text: string) => line('response_item', { type: 'message', role: 'assistant', content: [{ type: 'output_text', text }] });

/** 一段典型 rollout:提问 → 思考 → exec_command(失败)→ apply_patch → update_plan → 回答。 */
function typicalTurn(): string[] {
  return [
    line('response_item', { type: 'message', role: 'developer', content: [{ type: 'input_text', text: '<permissions instructions>…' }] }),
    line('response_item', { type: 'message', role: 'user', content: [{ type: 'input_text', text: '<environment_context>…' }] }),
    user('做点事\n'),
    line('response_item', { type: 'reasoning', summary: [{ type: 'summary_text', text: '**Plan** 先跑命令' }], content: null }),
    line('response_item', { type: 'function_call', name: 'exec_command', arguments: '{"cmd":"ls /nonexist"}', call_id: 'c1' }),
    line('response_item', { type: 'function_call_output', call_id: 'c1', output: "Chunk ID: 1\nWall time: 0.8 seconds\nProcess exited with code 2\nOriginal token count: 15\nOutput:\nls: cannot access '/nonexist'\n" }),
    line('response_item', { type: 'custom_tool_call', name: 'apply_patch', call_id: 'p1', input: '*** Begin Patch\n*** Add File: a.txt\n+hello\n*** End Patch\n' }),
    line('response_item', { type: 'custom_tool_call_output', call_id: 'p1', output: 'Exit code: 0\nWall time: 0.1 seconds\nOutput:\nSuccess. Updated the following files:\nA a.txt\n' }),
    line('response_item', { type: 'function_call', name: 'update_plan', arguments: '{"plan":[{"step":"a","status":"completed"}]}', call_id: 'u1' }),
    line('response_item', { type: 'function_call_output', call_id: 'u1', output: 'Plan updated' }),
    line('event_msg', { type: 'agent_message', message: '完成' }),
    assistant('完成'),
    line('event_msg', { type: 'token_count', info: null }),
  ];
}

describe('normalizeRollout', () => {
  it('rollout 行 → 与实时映射同口径的事件(developer/环境消息、token_count 不出行)', () => {
    const tid = randomUUID();
    const file = appendRollout(sessions, tid, typicalTurn());
    const lines = fs.readFileSync(file, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
    expect(normalizeRollout(lines)).toEqual([
      { kind: 'text', role: 'user', content: '做点事' },
      { kind: 'thinking', content: '**Plan** 先跑命令' },
      { kind: 'tool_use', toolId: 'c1', toolName: 'Bash', toolInput: { command: 'ls /nonexist' } },
      { kind: 'tool_result', toolId: 'c1', content: "ls: cannot access '/nonexist'\n[exit code 2]", isError: true },
      { kind: 'tool_use', toolId: 'p1', toolName: 'apply_patch', toolInput: { file_path: 'A a.txt', changes: [{ path: 'a.txt', kind: 'add' }] } },
      { kind: 'tool_result', toolId: 'p1', content: '*** Begin Patch\n*** Add File: a.txt\n+hello\n*** End Patch\n', isError: false },
      { kind: 'tool_use', toolId: 'u1', toolName: 'update_plan', toolInput: { plan: [{ step: 'a', status: 'completed' }] } },
      { kind: 'tool_result', toolId: 'u1', content: 'Plan updated', isError: false },
      { kind: 'text', role: 'assistant', content: '完成' },
    ]);
  });

  it('剥计划模式前缀;服务端注入的续跑提示不出用户气泡;spawn_agent → Task;MCP 命名空间;失败回合出错误行', () => {
    const out = normalizeRollout([
      { type: 'event_msg', payload: { type: 'user_message', message: PLAN_PREFIX + '重构' } },
      { type: 'event_msg', payload: { type: 'user_message', message: ESCALATED_PROMPT } },
      { type: 'response_item', payload: { type: 'function_call', name: 'spawn_agent', namespace: 'multi_agent_v1', arguments: '{"message":"查文档"}', call_id: 's1' } },
      { type: 'response_item', payload: { type: 'function_call', name: 'CronCreate', namespace: 'mcp__codex_flutter', arguments: '{"cron":"0 9 * * *","prompt":"x"}', call_id: 'm1' } },
      { type: 'response_item', payload: { type: 'tool_search_call', call_id: 'ts' } },
      { type: 'event_msg', payload: { type: 'task_complete', error: { message: '401 Unauthorized' } } },
    ]);
    expect(out).toEqual([
      { kind: 'text', role: 'user', content: '重构' },
      { kind: 'tool_use', toolId: 's1', toolName: 'Task', toolInput: { description: '查文档', subagent_type: 'Codex' } },
      { kind: 'tool_use', toolId: 'm1', toolName: 'mcp__codex_flutter__CronCreate', toolInput: { cron: '0 9 * * *', prompt: 'x' } },
      { kind: 'error', content: '401 Unauthorized' },
    ]);
  });

  it('用户图片:data URL 直接用;local_images 读文件转 data URI', () => {
    const img = path.join(home, 'x.png');
    fs.writeFileSync(img, Buffer.from('89504e47', 'hex'));
    const out = normalizeRollout([{ type: 'event_msg', payload: { type: 'user_message', message: '看图', images: ['data:image/png;base64,AAA='], local_images: [img, '/nope.png'] } }]);
    expect(out).toEqual([{ kind: 'text', role: 'user', content: '看图', images: ['data:image/png;base64,AAA=', 'data:image/png;base64,iVBORw=='] }]);
  });

  it('过程图片:event_msg item_completed / ImageView → 查看图片工具卡 + data URI;文件缺失只留路径', () => {
    const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=';
    const img = path.join(home, 'preview.png');
    fs.writeFileSync(img, Buffer.from(png, 'base64'));
    const missing = path.join(home, 'gone.png');
    const out = normalizeRollout([
      { type: 'event_msg', payload: { type: 'item_completed', item: { type: 'ImageView', id: 'exec-1', path: `file:///${img.replace(/\\/g, '/')}` } } },
      { type: 'event_msg', payload: { type: 'item_completed', item: { type: 'ImageView', id: 'exec-2', path: missing } } },
      { type: 'event_msg', payload: { type: 'item_completed', item: { type: 'CommandExecution', id: 'x', command: ['echo', 'hi'] } } },
    ]);
    expect(out).toEqual([
      { kind: 'tool_use', toolId: 'exec-1', toolName: '查看图片', toolInput: { path: img } },
      { kind: 'tool_result', toolId: 'exec-1', content: '', isError: false, images: [`data:image/png;base64,${png}`] },
      { kind: 'tool_use', toolId: 'exec-2', toolName: '查看图片', toolInput: { path: missing } },
      { kind: 'tool_result', toolId: 'exec-2', content: missing, isError: false },
    ]);
  });

  it('生成图片:response_item 与 event_msg 双记只出一行;坏 base64/失败不出图', () => {
    const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=';
    const out = normalizeRollout([
      { type: 'response_item', payload: { type: 'image_generation_call', id: 'ig_1', status: 'completed', revised_prompt: '猫', result: png } },
      { type: 'event_msg', payload: { type: 'image_generation_end', call_id: 'ig_1', status: 'completed', result: png, saved_path: '/x/ig_1.png' } },
      { type: 'event_msg', payload: { type: 'image_generation_end', call_id: 'ig_2', status: 'completed', result: 'not-base64!!' } },
      { type: 'event_msg', payload: { type: 'image_generation_end', call_id: 'ig_3', status: 'failed', result: png } },
    ]);
    expect(out).toEqual([
      { kind: 'text', role: 'assistant', content: '', images: [`data:image/png;base64,${png}`] },
    ]);
  });
});

describe('importLocalSessions', () => {
  it('导入顶层会话(source=local),标题取 session_index 的 thread_name,子代理线程跳过;幂等', () => {
    const db = openDb(':memory:');
    const a = randomUUID();
    const b = randomUUID();
    const sub = randomUUID();
    appendRollout(sessions, a, typicalTurn(), { cwd: 'D:\\work\\app' });
    appendRollout(sessions, b, [user('第二个会话的问题')], { cwd: '/home/u/proj' });
    appendRollout(sessions, sub, [user('子任务')], { thread_source: 'subagent', parent_thread_id: a, source: { subagent: { thread_spawn: { parent_thread_id: a, depth: 1, agent_nickname: 'Carver' } } } });
    fs.writeFileSync(path.join(home, 'session_index.jsonl'), JSON.stringify({ id: a, thread_name: '修复构建' }) + '\n');

    const first = importLocalSessions(db);
    expect(first).toEqual({ imported: 2, skipped: 1 });
    const rows = listSessions(db);
    const ra = rows.find((r) => r.provider_session_id === a)!;
    const rb = rows.find((r) => r.provider_session_id === b)!;
    expect(ra).toMatchObject({ source: 'local', title: '修复构建', cwd: 'D:\\work\\app' });
    expect(rb.title).toBe('第二个会话的问题'); // 无索引名 → 首条用户消息
    expect(listMessages(db, ra.id).total).toBe(9);

    const second = importLocalSessions(db);
    expect(second).toEqual({ imported: 0, skipped: 3 });
  });

  it('删除过的会话不复活(墓碑)', () => {
    const db = openDb(':memory:');
    const e = randomUUID();
    appendRollout(sessions, e, [user('to be deleted')]);
    expect(importLocalSessions(db).imported).toBe(1);
    deleteSession(db, getSessionByProviderSessionId(db, e)!.id);
    expect(importLocalSessions(db).imported).toBe(0);
    expect(getSessionByProviderSessionId(db, e)).toBeUndefined();
  });

  it('session_meta 首行超过 256KB(超长 base_instructions)照样识别导入', () => {
    const db = openDb(':memory:');
    const tid = randomUUID();
    appendRollout(sessions, tid, [user('长指令会话')], { base_instructions: { text: 'x'.repeat(400 * 1024) } });
    expect(importLocalSessions(db).imported).toBe(1);
    expect(getSessionByProviderSessionId(db, tid)?.title).toBe('长指令会话');
  });

  it('空转录(没有可显示的消息)不导入', () => {
    const db = openDb(':memory:');
    appendRollout(sessions, randomUUID(), [line('event_msg', { type: 'task_started' })]);
    expect(importLocalSessions(db).imported).toBe(0);
  });
});

describe('reloadSessionTranscript · 完整重载', () => {
  it('按 rollout 整体重建:同文消息不吞、顺序正确、幂等;在跑时跳过;无 provider 0', () => {
    const db = openDb(':memory:');
    const tid = randomUUID();
    appendRollout(sessions, tid, [user('继续'), assistant('回答A'), user('继续'), assistant('回答B')]);
    const s = createSession(db, { title: '断线' });
    updateSession(db, s.id, { providerSessionId: tid });
    appendOutbound(db, s.id, { seq: 1, kind: 'text', role: 'user', content: '继续' });
    appendOutbound(db, s.id, { seq: 2, kind: 'text', role: 'assistant', content: '回答B' }); // 中段缺失

    expect(reloadSessionTranscript(db, s.id, { isRunning: true })).toEqual({ merged: 0 });
    expect(reloadSessionTranscript(db, s.id)).toEqual({ merged: 2 });
    const contents = listMessages(db, s.id, { limit: 10 }).messages.reverse().map((m) => m.content);
    expect(contents).toEqual(['继续', '回答A', '继续', '回答B']);
    expect(reloadSessionTranscript(db, s.id)).toEqual({ merged: 0 });
    expect(reloadSessionTranscript(db, 'nope')).toEqual({ merged: 0 });
  });

  it('rollout 损坏/为空:保留现有消息并回报失败,不删光历史', () => {
    const db = openDb(':memory:');
    const tid = randomUUID();
    const file = appendRollout(sessions, tid, [user('问题'), assistant('回答')]);
    const s = createSession(db, { title: 'keep' });
    updateSession(db, s.id, { providerSessionId: tid });
    appendOutbound(db, s.id, { seq: 1, kind: 'text', role: 'user', content: '问题' });
    appendOutbound(db, s.id, { seq: 2, kind: 'text', role: 'assistant', content: '回答' });

    fs.writeFileSync(file, 'not json at all\n{{{broken\n');
    const r1 = reloadSessionTranscript(db, s.id);
    expect(r1.ok).toBe(false);
    expect(r1.error).toBeTruthy();
    expect(listMessages(db, s.id).total).toBe(2);

    fs.writeFileSync(file, '');
    const r2 = reloadSessionTranscript(db, s.id);
    expect(r2.ok).toBe(false);
    expect(listMessages(db, s.id).total).toBe(2);
    const contents = listMessages(db, s.id, { limit: 10 }).messages.reverse().map((m) => m.content);
    expect(contents).toEqual(['问题', '回答']);
  });

  it('重载保留控制事件(usage/complete)与原始时间戳', () => {
    const db = openDb(':memory:');
    const tid = randomUUID();
    appendRollout(sessions, tid, [user('问题'), assistant('回答')]);
    const s = createSession(db, { title: 'ctrl' });
    updateSession(db, s.id, { providerSessionId: tid });
    appendOutbound(db, s.id, { seq: 1, kind: 'text', role: 'user', content: '问题' });
    appendOutbound(db, s.id, { seq: 2, kind: 'usage', content: '' });
    appendOutbound(db, s.id, { seq: 3, kind: 'complete', content: '' });
    db.prepare("UPDATE messages SET created_at='2026-01-01T00:00:00.000Z' WHERE session_id=? AND kind IN ('usage','complete')").run(s.id);

    expect(reloadSessionTranscript(db, s.id).merged).toBe(1); // 补回 assistant,控制事件保留
    const rows = listMessages(db, s.id, { limit: 10 }).messages.reverse();
    expect(rows.map((m) => m.kind)).toEqual(['text', 'text', 'usage', 'complete']);
    // 重建消息用 rollout 原始时间(helpers 的固定 timestamp),控制事件保留原时间
    expect(rows[0].created_at).toBe('2026-12-01T01:00:00.000Z');
    expect(rows[2].created_at).toBe('2026-01-01T00:00:00.000Z');
    expect(rows[3].created_at).toBe('2026-01-01T00:00:00.000Z');
    // 幂等:再重载不增不减
    expect(reloadSessionTranscript(db, s.id)).toEqual({ merged: 0 });
  });
});

describe('子代理虚拟会话', () => {
  it('listSubagents / readSubagentTranscript / subagentCounts:按 parent_thread_id 关联,别人的线程读不到', () => {
    const db = openDb(':memory:');
    const parent = randomUUID();
    const sub = randomUUID();
    const stranger = randomUUID();
    appendRollout(sessions, parent, [user('主')]);
    appendRollout(sessions, sub, [
      line('turn_context', { cwd: '/w', model: 'gpt-5.5' }),
      user('查一下文档'),
      assistant('查到了'),
    ], { thread_source: 'subagent', parent_thread_id: parent, agent_nickname: 'Carver', source: { subagent: { thread_spawn: { parent_thread_id: parent, depth: 1, agent_nickname: 'Carver', agent_role: null } } } });
    appendRollout(sessions, stranger, [user('别人的')]);
    const s = createSession(db, { title: 'p' });
    updateSession(db, s.id, { providerSessionId: parent });

    const list = listSubagents(db, s.id);
    expect(list).toHaveLength(1);
    expect(list[0]).toMatchObject({ agentId: sub, agentType: 'Carver', description: '查一下文档', spawnDepth: 1, model: 'gpt-5.5' });
    expect(readSubagentTranscript(db, s.id, sub).map((e) => e.kind)).toEqual(['text', 'text']);
    expect(readSubagentTranscript(db, s.id, stranger)).toEqual([]); // 不是本会话的子代理
    expect(readSubagentTranscript(db, s.id, '../etc')).toEqual([]);
    expect(subagentCounts().get(parent)).toBe(1);
  });
});

describe('isTranscriptActive · rollout 活跃度', () => {
  it('刚写过 → true;久未更新 → false;找不到/无 id → false', () => {
    const tid = randomUUID();
    const file = appendRollout(sessions, tid, [user('x')]);
    expect(isTranscriptActive(tid, { sessionsDir: sessions })).toBe(true);
    const old = (Date.now() - 600_000) / 1000;
    fs.utimesSync(file, old, old);
    expect(isTranscriptActive(tid, { sessionsDir: sessions })).toBe(false);
    expect(isTranscriptActive(randomUUID(), { sessionsDir: sessions })).toBe(false);
    expect(isTranscriptActive(null)).toBe(false);
  });

  it('找不到的线程:5s 内不重复全盘扫描;runtime 式的现查(不带节流)照常能找到新文件', () => {
    const missing = randomUUID();
    expect(isTranscriptActive(missing, { sessionsDir: sessions })).toBe(false); // 全扫一次
    appendRollout(sessions, missing, [user('后写的')]);
    expect(isTranscriptActive(missing, { sessionsDir: sessions })).toBe(false); // 节流期内不再扫
    expect(findRolloutPath(missing, sessions)).toBeTruthy(); // 不节流的调用现扫
    expect(isTranscriptActive(missing, { sessionsDir: sessions })).toBe(true); // 已进缓存
  });
});
