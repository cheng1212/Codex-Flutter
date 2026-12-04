// engine 贯穿:DB 迁移/创建/列表/fork/导出/墓碑作用域,API 校验与模型查询,
// reload/subagents/rate-limits/ask 的 Codex-only 守卫,删 OpenCode 会话 best-effort。
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import Database from 'better-sqlite3';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { randomUUID } from 'node:crypto';
import { buildApp } from '../src/http.js';
import {
  appendMessage, buildSessionExport, createSession, deleteSession, forkSession,
  getSession, getSessionByProviderSessionId, listCrons, listSessions,
  listTombstonedProviderSessionIds, openDb, recordCronToolUse, updateSession,
} from '../src/db.js';
import {
  importLocalSessions, listSubagents, readSubagentTranscript, reloadSessionTranscript,
} from '../src/local-sessions.js';
import { clearRolloutPathCache } from '../src/protocol/rollout.js';
import type { OpenCodeCaptureRunner } from '../src/opencode/cli.js';
import { appendRollout, line } from './helpers/fake-codex.js';

const H = { authorization: 'Bearer t' };

const fakeRunner: OpenCodeCaptureRunner = async (args) => {
  if (args[0] === '--version') return { code: 0, stdout: '1.2.3\n', stderr: '' };
  if (args[0] === 'models') {
    return { code: 0, stdout: 'openai/gpt-5.2\nanthropic/claude-sonnet-4-5\n', stderr: '' };
  }
  return { code: 0, stdout: '', stderr: '' };
};

describe('DB engine', () => {
  it('旧库迁移:缺失归 Codex，停用或未知引擎保留原始归属', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'oc-db-'));
    const file = path.join(dir, 'old.db');
    try {
      const raw = new Database(file);
      raw.exec(`CREATE TABLE sessions(
        id TEXT PRIMARY KEY, title TEXT NOT NULL, cwd TEXT, provider_session_id TEXT,
        model TEXT, permission_mode TEXT NOT NULL DEFAULT 'default',
        is_pinned INTEGER NOT NULL DEFAULT 0, source TEXT NOT NULL DEFAULT 'app',
        created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
        INSERT INTO sessions(id,title,created_at,updated_at) VALUES('s1','旧会话','2026-01-01','2026-01-01');`);
      raw.close();
      const db = openDb(file);
      expect(getSession(db, 's1')?.engine).toBe('codex');
      db.prepare("UPDATE sessions SET engine='workbuddy' WHERE id='s1'").run();
      db.close();
      const db2 = openDb(file);
      expect(getSession(db2, 's1')).toBeUndefined();
      expect(listSessions(db2)).toEqual([]);
      expect(db2.prepare('SELECT engine FROM sessions WHERE id=?').get('s1'))
        .toEqual({ engine: 'workbuddy' });
      db2.close();
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  it('create/list/get 带 engine;缺省 codex;非法 engine 抛错', () => {
    const db = openDb(':memory:');
    const oc = createSession(db, { title: 'oc', engine: 'opencode', model: 'openai/gpt-5.2' });
    const cx = createSession(db, { title: 'cx' });
    expect(oc.engine).toBe('opencode');
    expect(cx.engine).toBe('codex');
    expect(listSessions(db).find((r) => r.id === oc.id)?.engine).toBe('opencode');
    expect(() => createSession(db, { engine: 'bogus' as never })).toThrow(/invalid engine/);
  });

  it('fork 复制 engine 与 fork_from;导出标注引擎', () => {
    const db = openDb(':memory:');
    const src = createSession(db, {
      title: '源', engine: 'opencode', model: 'anthropic/claude-x', providerSessionId: 'ses_src123',
    });
    appendMessage(db, src.id, { kind: 'text', role: 'user', content: '问题' });
    const copy = forkSession(db, src.id)!;
    expect(copy.engine).toBe('opencode');
    expect(copy.fork_from).toBe('ses_src123');
    expect(copy.provider_session_id).toBeNull();
    expect(copy.model).toBe('anthropic/claude-x');
    expect(buildSessionExport(db, src.id)?.markdown).toContain('- 引擎:OpenCode');
    const cx = createSession(db, { title: 'cx' });
    expect(buildSessionExport(db, cx.id)?.markdown).toContain('- 引擎:Codex');
  });

  it('墓碑只记 Codex:删 OpenCode 会话不拉黑同 id 的 Codex 导入', () => {
    const db = openDb(':memory:');
    const oc = createSession(db, { engine: 'opencode', providerSessionId: 'shared-id-1' });
    const cx = createSession(db, { engine: 'codex', providerSessionId: 'codex-id-1' });
    deleteSession(db, oc.id);
    expect(listTombstonedProviderSessionIds(db).has('shared-id-1')).toBe(false);
    deleteSession(db, cx.id);
    expect(listTombstonedProviderSessionIds(db).has('codex-id-1')).toBe(true);
  });

  it('getSessionByProviderSessionId 按引擎作用域', () => {
    const db = openDb(':memory:');
    const oc = createSession(db, { engine: 'opencode', providerSessionId: 'same-id' });
    expect(getSessionByProviderSessionId(db, 'same-id')).toBeUndefined(); // 缺省查 codex
    expect(getSessionByProviderSessionId(db, 'same-id', 'opencode')?.id).toBe(oc.id);
  });

  it('recordCronToolUse:OpenCode 同名工具不登记,Codex 照常', () => {
    const db = openDb(':memory:');
    const oc = createSession(db, { engine: 'opencode' });
    const cx = createSession(db, { engine: 'codex' });
    const ev = { toolName: 'CronCreate', toolInput: { cron: '*/5 * * * *', prompt: '查构建' } };
    recordCronToolUse(db, oc.id, ev);
    expect(listCrons(db, oc.id)).toHaveLength(0);
    recordCronToolUse(db, cx.id, ev);
    expect(listCrons(db, cx.id)).toHaveLength(1);
  });
});

describe('Codex 本地逻辑守卫', () => {
  let home: string;
  let sessions: string;
  beforeEach(() => {
    home = fs.mkdtempSync(path.join(os.tmpdir(), 'oc-local-'));
    sessions = path.join(home, 'sessions');
    process.env.CODEX_HOME = home;
    clearRolloutPathCache();
  });
  afterEach(() => {
    delete process.env.CODEX_HOME;
    fs.rmSync(home, { recursive: true, force: true });
  });

  it('OpenCode 会话 reload 是 DB 权威 no-op,消息原样保留', () => {
    const db = openDb(':memory:');
    const oc = createSession(db, { engine: 'opencode', providerSessionId: 'ses_abc123' });
    appendMessage(db, oc.id, { kind: 'text', role: 'assistant', content: '已有回复' });
    expect(reloadSessionTranscript(db, oc.id)).toEqual({ merged: 0, ok: true });
    expect(listSessions(db)).toHaveLength(1);
  });

  it('OpenCode 会话 subagents 恒空', () => {
    const db = openDb(':memory:');
    const oc = createSession(db, { engine: 'opencode', providerSessionId: 'ses_abc123' });
    expect(listSubagents(db, oc.id)).toEqual([]);
    expect(readSubagentTranscript(db, oc.id, 'whatever')).toEqual([]);
  });

  it('导入器不认领 OpenCode 会话:同 provider id 的 Codex 本地会话照常导入', () => {
    const db = openDb(':memory:');
    const tid = randomUUID();
    createSession(db, { engine: 'opencode', providerSessionId: tid, title: 'oc 占位' });
    appendRollout(sessions, tid, [
      line('event_msg', { type: 'user_message', message: '电脑上的 Codex 对话', images: [], local_images: [] }),
    ]);
    const r = importLocalSessions(db);
    expect(r.imported).toBe(1);
    const imported = getSessionByProviderSessionId(db, tid, 'codex');
    expect(imported?.engine).toBe('codex');
    expect(imported?.source).toBe('local');
  });
});

describe('API engine', () => {
  it('POST /api/sessions 接受 engine,缺省 codex,非法 400;列表/详情带 engine', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't', db, routesPath: 'Z:/none.json', opencodeRunner: fakeRunner });
    const oc = await app.inject({
      method: 'POST', url: '/api/sessions', headers: H,
      payload: { title: 'oc', engine: 'opencode', model: 'openai/gpt-5.2' },
    });
    expect(oc.statusCode).toBe(200);
    expect(oc.json()).toMatchObject({ engine: 'opencode', model: 'openai/gpt-5.2' });
    const cx = await app.inject({ method: 'POST', url: '/api/sessions', headers: H, payload: { title: 'cx' } });
    expect(cx.json()).toMatchObject({ engine: 'codex' });
    const claude = await app.inject({
      method: 'POST', url: '/api/sessions', headers: H,
      payload: { title: 'claude', engine: 'claude', model: 'sonnet' },
    });
    expect(claude.statusCode).toBe(200);
    expect(claude.json()).toMatchObject({ engine: 'claude', model: 'sonnet' });
    const bad = await app.inject({
      method: 'POST', url: '/api/sessions', headers: H, payload: { title: 'x', engine: 'unknown-engine' },
    });
    expect(bad.statusCode).toBe(400);

    const list = await app.inject({ method: 'GET', url: '/api/sessions', headers: H });
    const rows = list.json() as Array<{ engine: string; subagentCount: number }>;
    expect(rows.map((r) => r.engine).sort()).toEqual(['claude', 'codex', 'opencode']);
    expect(rows.find((r) => r.engine === 'opencode')?.subagentCount).toBe(0);
    const detail = await app.inject({
      method: 'GET', url: `/api/sessions/${(oc.json() as { id: string }).id}`, headers: H,
    });
    expect(detail.json()).toMatchObject({ engine: 'opencode' });
    await app.close();
  });

  it('PATCH 改 engine 400,同值放行,其他字段照常', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't', db, routesPath: 'Z:/none.json', opencodeRunner: fakeRunner });
    const oc = createSession(db, { engine: 'opencode' });
    const change = await app.inject({
      method: 'PATCH', url: `/api/sessions/${oc.id}`, headers: H, payload: { engine: 'codex' },
    });
    expect(change.statusCode).toBe(400);
    const same = await app.inject({
      method: 'PATCH', url: `/api/sessions/${oc.id}`, headers: H,
      payload: { engine: 'opencode', title: '改名' },
    });
    expect(same.statusCode).toBe(200);
    expect(same.json()).toMatchObject({ engine: 'opencode', title: '改名' });
    await app.close();
  });

  it('Claude 模型目录独立，额度端点不回退到 Codex', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't', db, routesPath: 'Z:/none.json', opencodeRunner: fakeRunner });
    const info = await app.inject({ method: 'GET', url: '/api/models/grouped?engine=claude', headers: H });
    expect(info.json()).toMatchObject({ engine: 'claude', available: true, groups: [
      { id: 'claude', models: expect.arrayContaining([expect.objectContaining({ id: 'sonnet' })]) },
    ] });
    const limits = await app.inject({ method: 'GET', url: '/api/rate-limits?engine=claude', headers: H });
    expect(limits.json()).toMatchObject({ engine: 'claude', available: false, windows: [] });
    await app.close();
    db.close();
  });

  it('GET /api/models?engine=opencode 返回 string[];grouped 带元数据且无 efforts', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't', db, routesPath: 'Z:/none.json', opencodeRunner: fakeRunner });
    const models = await app.inject({ method: 'GET', url: '/api/models?engine=opencode', headers: H });
    expect(models.json()).toEqual(['default', 'openai/gpt-5.2', 'anthropic/claude-sonnet-4-5']);

    const grouped = await app.inject({ method: 'GET', url: '/api/models/grouped?engine=opencode', headers: H });
    const body = grouped.json() as {
      engine: string; available: boolean; version?: string;
      groups: Array<{ id: string; label: string; models: Array<Record<string, unknown>> }>;
    };
    expect(body).toMatchObject({ engine: 'opencode', available: true, version: '1.2.3' });
    expect(body.groups[0].id).toBe('default');
    for (const g of body.groups) for (const m of g.models) expect(m).not.toHaveProperty('efforts');

    const codexGrouped = await app.inject({ method: 'GET', url: '/api/models/grouped', headers: H });
    expect(codexGrouped.json()).toMatchObject({ engine: 'codex', available: true });
    expect((codexGrouped.json() as { groups: unknown[] }).groups.length).toBeGreaterThan(0);

    const bad = await app.inject({ method: 'GET', url: '/api/models?engine=bogus', headers: H });
    expect(bad.statusCode).toBe(400);
    const badGrouped = await app.inject({ method: 'GET', url: '/api/models/grouped?engine=bogus', headers: H });
    expect(badGrouped.statusCode).toBe(400);
    await app.close();
  });

  it('OpenCode CLI 不可用时 grouped 如实 available:false + error', async () => {
    const db = openDb(':memory:');
    const missing: OpenCodeCaptureRunner = async () => {
      const e = new Error('spawn opencode ENOENT') as Error & { code: string };
      e.code = 'ENOENT';
      throw e;
    };
    const app = await buildApp({ token: 't', db, routesPath: 'Z:/none.json', opencodeRunner: missing });
    const grouped = await app.inject({ method: 'GET', url: '/api/models/grouped?engine=opencode', headers: H });
    expect(grouped.statusCode).toBe(200);
    expect(grouped.json()).toMatchObject({ engine: 'opencode', available: false });
    expect((grouped.json() as { error: string }).error).toContain('找不到 OpenCode CLI');
    await app.close();
  });

  it('rate-limits:OpenCode 空窗口 available:false,Codex 照常,非法 engine 400', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't', db, routesPath: 'Z:/none.json', opencodeRunner: fakeRunner });
    const oc = await app.inject({ method: 'GET', url: '/api/rate-limits?engine=opencode', headers: H });
    expect(oc.json()).toEqual({
      planType: null, updatedAt: null, windows: [], engine: 'opencode', available: false,
    });
    const cx = await app.inject({ method: 'GET', url: '/api/rate-limits', headers: H });
    expect(cx.json()).toMatchObject({ engine: 'codex', available: true });
    const bad = await app.inject({ method: 'GET', url: '/api/rate-limits?engine=bogus', headers: H });
    expect(bad.statusCode).toBe(400);
    await app.close();
  });

  it('reload/subagents/ask 对 OpenCode 的守卫', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({
      token: 't', db, routesPath: 'Z:/none.json', opencodeRunner: fakeRunner,
      isRunning: () => true,
      askUser: async () => ({ answered: true, answers: {} }),
    });
    const oc = createSession(db, { engine: 'opencode', providerSessionId: 'ses_abc123' });
    appendMessage(db, oc.id, { kind: 'text', role: 'assistant', content: '回复' });
    const reload = await app.inject({ method: 'POST', url: `/api/sessions/${oc.id}/reload`, headers: H });
    expect(reload.json()).toEqual({ ok: true, merged: 0 });
    const subs = await app.inject({ method: 'GET', url: `/api/sessions/${oc.id}/subagents`, headers: H });
    expect(subs.json()).toEqual({ subagents: [] });
    const ask = await app.inject({
      method: 'POST', url: `/api/sessions/${oc.id}/ask`, headers: H,
      payload: { questions: [{ question: '?' }] },
    });
    expect(ask.statusCode).toBe(409);
    await app.close();
  });

  it('fork/export 路由带 engine', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't', db, routesPath: 'Z:/none.json', opencodeRunner: fakeRunner });
    const oc = createSession(db, { engine: 'opencode', providerSessionId: 'ses_src123' });
    const fork = await app.inject({ method: 'POST', url: `/api/sessions/${oc.id}/fork`, headers: H });
    expect(fork.json()).toMatchObject({ engine: 'opencode', fork_from: 'ses_src123' });
    const exp = await app.inject({ method: 'GET', url: `/api/sessions/${oc.id}/export`, headers: H });
    expect((exp.json() as { markdown: string }).markdown).toContain('OpenCode');
    await app.close();
  });

  it('删除 OpenCode 会话 best-effort 调 provider 删除;失败不挡删除;Codex 不调', async () => {
    const db = openDb(':memory:');
    const deleted: string[] = [];
    const app = await buildApp({
      token: 't', db, routesPath: 'Z:/none.json', opencodeRunner: fakeRunner,
      deleteOpenCodeSession: async (id) => { deleted.push(id); throw new Error('cli gone'); },
    });
    const oc = createSession(db, { engine: 'opencode', providerSessionId: 'ses_del123' });
    const cx = createSession(db, { engine: 'codex', providerSessionId: 'codex-1' });
    const r1 = await app.inject({ method: 'DELETE', url: `/api/sessions/${oc.id}`, headers: H });
    expect(r1.json()).toEqual({ ok: true });
    expect(deleted).toEqual(['ses_del123']);
    const r2 = await app.inject({ method: 'DELETE', url: `/api/sessions/${cx.id}`, headers: H });
    expect(r2.json()).toEqual({ ok: true });
    expect(deleted).toEqual(['ses_del123']);

    const oc2 = createSession(db, { engine: 'opencode', providerSessionId: 'ses_del456' });
    const batch = await app.inject({
      method: 'POST', url: '/api/sessions/batch-delete', headers: H, payload: { ids: [oc2.id] },
    });
    expect(batch.json()).toMatchObject({ deleted: 1 });
    expect(deleted).toEqual(['ses_del123', 'ses_del456']);
    await app.close();
  });

  it('import-local 对 opencode 回 0,不扫 Codex rollout', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't', db, routesPath: 'Z:/none.json', opencodeRunner: fakeRunner });
    const r = await app.inject({
      method: 'POST', url: '/api/sessions/import-local', headers: H, payload: { engine: 'opencode' },
    });
    expect(r.json()).toEqual({ imported: 0, skipped: 0 });
    const bad = await app.inject({
      method: 'POST', url: '/api/sessions/import-local', headers: H, payload: { engine: 'bogus' },
    });
    expect(bad.statusCode).toBe(400);
    await app.close();
  });

  it('updateSession 不改 engine(无此 patch 通道)', () => {
    const db = openDb(':memory:');
    const oc = createSession(db, { engine: 'opencode' });
    updateSession(db, oc.id, { title: '新名', model: 'openai/gpt-5.2' });
    expect(getSession(db, oc.id)).toMatchObject({ engine: 'opencode', title: '新名' });
  });
});
