// Codex 专属的 REST 与手机桥 MCP:定时任务新建/限域删除、问询长轮询、模型目录、MCP stdio 握手与工具调用。
import { describe, expect, it } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import readline from 'node:readline';
import http from 'node:http';
import { buildApp } from '../src/http.js';
import { openDb, createSession, listCrons } from '../src/db.js';
import { listModelGroups, readModelsCache } from '../src/models.js';
import { ASK_TIMEOUT_MS, BRIDGE_TOOL_TIMEOUT_SEC, bridgeScriptPath, resolveCodexRoute, modePlan, normalizePermissionMode, userMcpServerNames } from '../src/protocol/codex-options.js';

const H = { authorization: 'Bearer t' };

describe('REST · 定时任务(手机桥 CronCreate/CronDelete 的落点)', () => {
  it('POST /api/crons 校验会话与表达式;DELETE 带 ?session= 只能删本会话的', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't', db, routesPath: 'Z:/none.json' });
    const a = createSession(db, { title: 'a' });
    const b = createSession(db, { title: 'b' });
    const bad = await app.inject({ method: 'POST', url: '/api/crons', headers: H, payload: { sessionId: a.id, cron: 'x', prompt: 'p' } });
    expect(bad.statusCode).toBe(400);
    const missing = await app.inject({ method: 'POST', url: '/api/crons', headers: H, payload: { sessionId: 'nope', cron: '0 9 * * *', prompt: 'p' } });
    expect(missing.statusCode).toBe(404);
    const ok = await app.inject({ method: 'POST', url: '/api/crons', headers: H, payload: { sessionId: a.id, cron: '0 9 * * *', prompt: '日报', recurring: false } });
    expect(ok.statusCode).toBe(200);
    const row = ok.json() as { id: string; recurring: number; next_fire: string };
    expect(row.recurring).toBe(0);
    expect(row.next_fire).toBeTruthy();
    expect(listCrons(db, a.id).map((c) => c.prompt)).toEqual(['日报']);
    const cross = await app.inject({ method: 'DELETE', url: `/api/crons/${row.id}?session=${b.id}`, headers: H });
    expect(cross.statusCode).toBe(404); // 越权删别的会话的任务
    const del = await app.inject({ method: 'DELETE', url: `/api/crons/${row.id}?session=${a.id}`, headers: H });
    expect(del.json()).toEqual({ ok: true });
    expect(listCrons(db, a.id)).toEqual([]);
    await app.close();
  });

  it('POST /api/sessions/:id/ask:不在跑 409;在跑转给 askUser', async () => {
    const db = openDb(':memory:');
    let running = false;
    const app = await buildApp({
      token: 't', db, routesPath: 'Z:/none.json',
      isRunning: () => running,
      askUser: async (_id, questions) => ({ answered: true, answers: { q: String((questions as unknown[]).length) } }),
    });
    const s = createSession(db, { title: 's' });
    const payload = { questions: [{ question: 'q', options: [{ label: 'A' }, { label: 'B' }] }] };
    expect((await app.inject({ method: 'POST', url: `/api/sessions/${s.id}/ask`, headers: H, payload })).statusCode).toBe(409);
    running = true;
    const r = await app.inject({ method: 'POST', url: `/api/sessions/${s.id}/ask`, headers: H, payload });
    expect(r.json()).toEqual({ answered: true, answers: { q: '1' } });
    expect((await app.inject({ method: 'POST', url: `/api/sessions/${s.id}/ask`, headers: H, payload: {} })).statusCode).toBe(400);
    await app.close();
  });

  it('POST /api/sessions/:id/ask:长轮询中对端断开 → 把中止信号交给 askUser(撤掉手机上的卡)', async () => {
    const db = openDb(':memory:');
    let aborted = false;
    let entered = false;
    const app = await buildApp({
      token: 't', db, routesPath: 'Z:/none.json',
      isRunning: () => true,
      askUser: (_id, _q, signal) => new Promise((resolve) => {
        entered = true;
        signal?.addEventListener('abort', () => { aborted = true; resolve({ answered: false, answers: {}, reason: '断开' }); });
      }),
    });
    await app.listen({ port: 0, host: '127.0.0.1' });
    const port = (app.server.address() as { port: number }).port;
    const s = createSession(db, { title: 's' });
    const body = JSON.stringify({ questions: [{ question: 'q', options: [{ label: 'A' }, { label: 'B' }] }] });
    const req = http.request({ host: '127.0.0.1', port, path: `/api/sessions/${s.id}/ask`, method: 'POST', headers: { ...H, 'content-type': 'application/json', 'content-length': Buffer.byteLength(body) } });
    req.on('error', () => {});
    req.end(body);
    const until = async (pred: () => boolean) => { const end = Date.now() + 2000; while (!pred()) { if (Date.now() > end) throw new Error('timeout'); await new Promise((r) => setTimeout(r, 5)); } };
    await until(() => entered);
    expect(aborted).toBe(false);
    req.destroy();
    await until(() => aborted);
    await app.close();
  });

  it('POST /api/sessions/:id/ask:等满上限(略短于桥工具超时)也撤卡,模型拿到未作答', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({
      token: 't', db, routesPath: 'Z:/none.json', askTimeoutMs: 30,
      isRunning: () => true,
      askUser: (_id, _q, signal) => new Promise((resolve) => {
        signal?.addEventListener('abort', () => resolve({ answered: false, answers: {}, reason: '超时' }));
      }),
    });
    const s = createSession(db, { title: 's' });
    const r = await app.inject({ method: 'POST', url: `/api/sessions/${s.id}/ask`, headers: H, payload: { questions: [{ question: 'q', options: [] }] } });
    expect(r.json()).toEqual({ answered: false, answers: {}, reason: '超时' });
    expect(ASK_TIMEOUT_MS).toBeLessThan(BRIDGE_TOOL_TIMEOUT_SEC * 1000);
    await app.close();
  });
});

describe('模型目录 / 路由 / 权限映射', () => {
  it('models_cache.json → 官方组(带推理强度);默认组标出 config.toml 的模型;codex-routes 按 provider 分组', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'codexf-models-'));
    const cacheFile = path.join(dir, 'models_cache.json');
    const configPath = path.join(dir, 'config.toml');
    const routesPath = path.join(dir, 'codex-routes.json');
    fs.writeFileSync(cacheFile, JSON.stringify({ models: [
      { slug: 'gpt-5.6-sol', display_name: 'GPT-5.6 Sol', default_reasoning_level: 'high', supported_reasoning_levels: [{ effort: 'low' }, { effort: 'high' }, { effort: 'xhigh' }] },
      { slug: 'codex-auto-review', display_name: 'review' },
    ] }));
    fs.writeFileSync(configPath, 'model = "gpt-5.6-sol"\n[mcp_servers.fs]\ncommand = "x"\n');
    fs.writeFileSync(routesPath, JSON.stringify({ providers: { glm: { baseUrl: 'http://glm', apiKey: 'k', label: '智谱' } }, routes: { 'glm-5': { provider: 'glm', label: 'GLM 5' } } }));
    expect(readModelsCache(cacheFile)?.map((m) => m.id)).toEqual(['gpt-5.6-sol']);
    const groups = listModelGroups(routesPath, { cacheFile, configPath });
    expect(groups.map((g) => g.label)).toEqual(['Codex 默认', 'OpenAI 官方', '智谱']);
    expect(groups[0].models[0]).toMatchObject({ id: 'default', label: '默认(gpt-5.6-sol)', efforts: ['low', 'high', 'xhigh'], defaultEffort: 'high' });
    expect(groups[2].models[0]).toMatchObject({ id: 'glm-5', label: 'GLM 5' });
    expect(userMcpServerNames(configPath)).toEqual(['fs']);
    fs.rmSync(dir, { recursive: true, force: true });
  });

  it('resolveCodexRoute:只路由显式列出的模型;第三方 provider 钉 model_provider + env_key', () => {
    const routes = { providers: { glm: { baseUrl: 'http://glm/v1', apiKey: 'k' } }, routes: { 'glm-5': { provider: 'glm', model: 'glm-5-plus' }, 'gpt-x': { provider: 'openai' } } };
    expect(resolveCodexRoute(routes, 'default')).toBeNull();
    expect(resolveCodexRoute(routes, 'unknown')).toBeNull();
    expect(resolveCodexRoute(routes, 'gpt-x')).toEqual({ config: { model_provider: 'openai' } });
    expect(resolveCodexRoute(routes, 'glm-5')).toEqual({
      config: { model_provider: 'glm', model_providers: { glm: { name: 'glm', wire_api: 'responses', base_url: 'http://glm/v1', env_key: 'CODEX_API_KEY' } } },
      env: { CODEX_API_KEY: 'k' },
      model: 'glm-5-plus',
    });
  });

  it('normalizePermissionMode:四个有效值原样,旧 acceptEdits/auto → default,未知 → null', () => {
    for (const m of ['default', 'plan', 'dontAsk', 'bypassPermissions']) expect(normalizePermissionMode(m)).toBe(m);
    expect(normalizePermissionMode('acceptEdits')).toBe('default');
    expect(normalizePermissionMode('auto')).toBe('default');
    expect(normalizePermissionMode('bogus')).toBeNull();
    expect(normalizePermissionMode(undefined)).toBeNull();
  });

  it('modePlan:权限模式 → Codex 沙箱', () => {
    expect(modePlan('default')).toMatchObject({ sandboxMode: 'workspace-write', escalate: true });
    expect(modePlan('acceptEdits')).toMatchObject({ sandboxMode: 'workspace-write', escalate: true });
    expect(modePlan('dontAsk')).toMatchObject({ sandboxMode: 'workspace-write', escalate: false });
    expect(modePlan('plan')).toMatchObject({ sandboxMode: 'read-only', plan: true, escalate: false });
    expect(modePlan('bypassPermissions')).toMatchObject({ sandboxMode: 'danger-full-access', approveAllMcp: true });
    expect(modePlan('default', true)).toMatchObject({ sandboxMode: 'danger-full-access', escalate: false });
    // 显式限制模式压过提权记忆:切 plan/dontAsk 不能被"总是允许"顶成完全访问
    expect(modePlan('plan', true)).toMatchObject({ sandboxMode: 'read-only', plan: true, escalate: false, approveAllMcp: false });
    expect(modePlan('dontAsk', true)).toMatchObject({ sandboxMode: 'workspace-write', plan: false, escalate: false, approveAllMcp: false });
  });
});

describe('手机桥 MCP(stdio JSON-RPC)', () => {
  it('initialize → tools/list → tools/call CronCreate / AskUserQuestion 回调本服务', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({
      token: 't', db, routesPath: 'Z:/none.json',
      isRunning: () => true,
      askUser: async () => ({ answered: true, answers: { '选哪个?': 'B' } }),
    });
    await app.listen({ port: 0, host: '127.0.0.1' });
    const port = (app.server.address() as { port: number }).port;
    const s = createSession(db, { title: 'mcp' });
    const child = spawn(process.execPath, [bridgeScriptPath()], {
      env: { ...process.env, CODEXF_URL: `http://127.0.0.1:${port}`, CODEXF_TOKEN: 't', CODEXF_SESSION_ID: s.id },
      stdio: ['pipe', 'pipe', 'inherit'],
    });
    const rl = readline.createInterface({ input: child.stdout! });
    const waiting = new Map<number, (v: Record<string, unknown>) => void>();
    rl.on('line', (l) => {
      const msg = JSON.parse(l) as { id: number };
      waiting.get(msg.id)?.(msg as unknown as Record<string, unknown>);
    });
    let id = 0;
    const call = (method: string, params?: unknown) => new Promise<Record<string, unknown>>((resolve) => {
      id += 1;
      waiting.set(id, resolve);
      child.stdin!.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
    });
    try {
      const init = await call('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'codex', version: '0.146.1' } });
      expect(init.result).toMatchObject({ protocolVersion: '2025-06-18', capabilities: { tools: {} } });
      child.stdin!.write(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }) + '\n');
      const list = await call('tools/list');
      expect(((list.result as { tools: { name: string }[] }).tools).map((t) => t.name)).toEqual(['CronCreate', 'CronDelete', 'CronList', 'AskUserQuestion']);
      const created = await call('tools/call', { name: 'CronCreate', arguments: { cron: '*/5 * * * *', prompt: '巡检' } });
      const text = ((created.result as { content: { text: string }[] }).content[0].text);
      expect(JSON.parse(text)).toMatchObject({ cron: '*/5 * * * *', recurring: true });
      expect(listCrons(db, s.id).map((c) => c.prompt)).toEqual(['巡检']);
      const listed = await call('tools/call', { name: 'CronList', arguments: {} });
      expect(((listed.result as { content: { text: string }[] }).content[0].text)).toContain('巡检');
      const asked = await call('tools/call', { name: 'AskUserQuestion', arguments: { questions: [{ question: '选哪个?', options: [{ label: 'A' }, { label: 'B' }] }] } });
      expect(((asked.result as { content: { text: string }[] }).content[0].text)).toContain('答:B');
      const bad = await call('tools/call', { name: 'CronCreate', arguments: { cron: 'nope', prompt: 'x' } });
      expect(bad.result).toMatchObject({ isError: true });
      const unknown = await call('nope/method');
      expect(unknown.error).toMatchObject({ code: -32601 });
    } finally {
      child.kill();
      await app.close();
    }
  });
});
