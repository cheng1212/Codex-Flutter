import { describe, expect, it } from 'vitest';
import { createServer } from 'node:http';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { WebSocket } from 'ws';
import { buildApp } from '../src/http.js';
import { attachWsGateway } from '../src/gateway/ws-gateway.js';
import { RunRegistry } from '../src/runs/run-registry.js';
import { openDb, createSession, updateSession } from '../src/db.js';
import { SessionRuntime } from '../src/protocol/sdk-client.js';
import type { ThreadEvent } from '@openai/codex-sdk';
import { makeFactory, untilAborted } from './helpers/fake-codex.js';
import { createAuthThrottle } from '../src/auth-throttle.js';
import type { ProtocolEvent } from '../src/protocol/types.js';

// eslint-disable-next-line @typescript-eslint/no-explicit-any
type AnyMessage = any;

function listen(app: Awaited<ReturnType<typeof buildApp>>): Promise<number> {
  return new Promise((resolve) => {
    app.server.listen(0, () => resolve((app.server.address() as { port: number }).port));
  });
}

function wsConnect(port: number): Promise<{ ws: WebSocket; next: () => Promise<AnyMessage>; nextAny: () => Promise<AnyMessage>; pending: () => AnyMessage[] }> {
  const ws = new WebSocket(`ws://127.0.0.1:${port}`);
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const queue: any[] = [];
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const waiters: ((v: any) => void)[] = [];
  ws.on('message', (raw) => {
    const parsed = JSON.parse(String(raw));
    const waiter = waiters.shift();
    if (waiter) waiter(parsed);
    else queue.push(parsed);
  });
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const nextAny = () => queue.length ? Promise.resolve(queue.shift() as AnyMessage) : new Promise((r) => waiters.push(r));
  return new Promise((resolve) => {
    ws.on('open', () => resolve({
      ws,
      // 默认跳过 sessions_dirty 控制帧(列表刷新广播),业务事件断言不用到处防御
      next: () => nextAny().then(function loop(m: AnyMessage): AnyMessage | Promise<AnyMessage> {
        return m.kind === 'sessions_dirty' ? nextAny().then(loop) : m;
      }),
      nextAny,
      pending: () => queue as AnyMessage[],
    }));
  });
}

async function waitFor(predicate: () => boolean, timeoutMs = 2000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error('waitFor timeout');
    await new Promise((r) => setTimeout(r, 10));
  }
}

describe('ws gateway', () => {
  it('acknowledges a retried send once across reconnect and DB reopen', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'codex-flutter-ack-'));
    const filename = join(dir, 'test.sqlite');
    const clients: WebSocket[] = [];
    let db = openDb(filename);
    let app: Awaited<ReturnType<typeof buildApp>> | undefined;
    let calls = 0;
    let unblock!: () => void;
    const running = new Promise<void>((resolve) => { unblock = resolve; });
    async function start() {
      app = await buildApp({ token: 't' });
      attachWsGateway(app.server, {
        db, token: 't', registry: new RunRegistry(),
        runtimeFor: () => ({
          send: async () => { calls++; await running; },
          abort: async () => {},
          answerPermission: () => {},
        }),
      });
      return listen(app);
    }
    async function connect(port: number) {
      const conn = await wsConnect(port);
      clients.push(conn.ws);
      conn.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
      expect(await conn.next()).toMatchObject({ kind: 'authenticated', chatSendAck: true });
      return conn;
    }
    async function shutdown() {
      for (const ws of clients.splice(0)) ws.terminate();
      await app?.close();
      app = undefined;
    }
    try {
      const sessionId = createSession(db, { title: 'weak network' }).id;
      const send = { type: 'chat.send', sessionId, content: 'hello', clientMessageId: 'message-1' };
      const accepted = { kind: 'chat_send_ack', sessionId, clientMessageId: 'message-1', accepted: true };
      const port = await start();
      const first = await connect(port);
      first.ws.send(JSON.stringify(send));
      expect(await first.next()).toMatchObject({ kind: 'text', role: 'user', clientMessageId: 'message-1' });
      first.ws.terminate(); // Treat the first ack as unobserved by the app.
      await waitFor(() => calls === 1);
      const retried = await connect(port);
      retried.ws.send(JSON.stringify(send));
      expect(await retried.next()).toEqual(accepted);
      retried.ws.send(JSON.stringify({ ...send, clientMessageId: 'message-2' }));
      expect(await retried.next()).toEqual({ ...accepted, clientMessageId: 'message-2', accepted: false, content: 'RUN_IN_PROGRESS' });
      expect(calls).toBe(1);
      const userCount = () => db.prepare("SELECT COUNT(*) AS count FROM messages WHERE session_id=? AND role='user'").get(sessionId);
      expect(userCount()).toEqual({ count: 1 });
      unblock();
      await waitFor(() => (db.prepare('SELECT count(*) AS count FROM runs WHERE ended_at IS NOT NULL').get() as { count: number }).count === 1);
      await shutdown();
      db.close();
      db = openDb(filename);
      const reopened = await connect(await start());
      reopened.ws.send(JSON.stringify(send));
      expect(await reopened.next()).toEqual(accepted);
      expect(calls).toBe(1);
      expect(userCount()).toEqual({ count: 1 });
    } finally {
      unblock();
      await shutdown();
      if (db.open) db.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('rejects invalid sends and rolls back a failed receipt write before retrying', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    let calls = 0;
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: () => ({
        send: async () => { calls++; },
        abort: async () => {},
        answerPermission: () => {},
      }),
    });
    const conn = await wsConnect(await listen(app));
    try {
      conn.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
      await conn.next();
      const sessionId = createSession(db).id;
      const send = { type: 'chat.send', sessionId, content: 'hello', clientMessageId: 'recoverable' };
      conn.ws.send(JSON.stringify({ ...send, content: '' }));
      expect(await conn.next()).toMatchObject({ kind: 'chat_send_ack', sessionId, clientMessageId: 'recoverable', accepted: false, content: 'sessionId and content required' });

      db.exec("CREATE TRIGGER break_receipt BEFORE INSERT ON chat_send_receipts BEGIN SELECT RAISE(ABORT, 'forced write failure'); END");
      conn.ws.send(JSON.stringify(send));
      expect(await conn.next()).toMatchObject({ kind: 'chat_send_ack', accepted: false, content: 'forced write failure' });
      expect(calls).toBe(0);
      expect(registry.lastSeq(sessionId)).toBe(0);
      expect(registry.isRunning(sessionId)).toBe(false);
      expect(db.prepare('SELECT COUNT(*) AS count FROM messages').get()).toEqual({ count: 0 });
      expect(db.prepare('SELECT COUNT(*) AS count FROM runs').get()).toEqual({ count: 0 });

      db.exec('DROP TRIGGER break_receipt');
      conn.ws.send(JSON.stringify(send));
      expect(await conn.next()).toMatchObject({ kind: 'text', seq: 1, clientMessageId: 'recoverable' });
      expect(await conn.next()).toMatchObject({ kind: 'chat_send_ack', accepted: true });
      expect(await conn.next()).toMatchObject({ kind: 'complete' });
      expect(calls).toBe(1);
    } finally {
      conn.ws.terminate();
      await app.close();
      db.close();
    }
  });

  it('审批恢复:App 重启重连后,subscribed.pending 与 replay 双通道找回待审批', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    const runtimes = new Map<string, SessionRuntime>();
    let started = false;
    const { factory } = makeFactory(async function* (call) {
      started = true;
      yield { type: 'thread.started', thread_id: '11111111-2222-3333-4444-555555555555' } as ThreadEvent;
      await untilAborted(call.signal); // 回合挂住:等问询卡作答
    });
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor(sessionId: string, opts: { model?: string | null; permissionMode?: string }) {
        const existing = runtimes.get(sessionId);
        if (existing) return existing;
        const rt = new SessionRuntime({
          appSessionId: sessionId,
          cwd: 'C:/tmp',
          model: opts.model ?? null,
          permissionMode: opts.permissionMode,
          approvalTimeoutMs: 60000,
          emit: (e) => registry.push(sessionId, e),
          codexFactory: factory,
          sessionsRoot: 'Z:/none',
        });
        runtimes.set(sessionId, rt);
        return rt;
      },
    });
    const port = await listen(app);
    const s = createSession(db, { title: 'perm' });

    // 第一台"手机":开跑 → CLI 调 canUseTool → 审批挂起 → 掉线(App 重启)
    const a = await wsConnect(port);
    a.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await a.next();
    a.ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: '构建 apk' }));
    await waitFor(() => started);
    // Codex 回合中的交互审批只有一条通路:手机桥 MCP 的 AskUserQuestion(经 /ask → runtime.askUser)
    const allowing = runtimes.get(s.id)!.askUser([{ question: '用哪个构建?', options: [{ label: 'debug' }, { label: 'release' }] }]);
    await waitFor(() =>
      (db.prepare('SELECT COUNT(*) AS c FROM messages WHERE session_id=?').get(s.id) as { c: number }).c >= 1);
    await waitFor(() => runtimes.get(s.id)!.pendingPermissions().length === 1);
    a.ws.close();

    // 第二台"手机":REST 只能锚到 DB max(permission_request 占号不落库),重连订阅
    const b = await wsConnect(port);
    b.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await b.next();
    const maxSeq = (db.prepare('SELECT COALESCE(MAX(seq),0) AS m FROM messages WHERE session_id=?').get(s.id) as { m: number }).m;
    b.ws.send(JSON.stringify({ type: 'chat.subscribe', sessions: [{ sessionId: s.id, lastSeq: maxSeq }] }));
    const sub = await b.next();
    expect(sub).toMatchObject({ kind: 'subscribed', isProcessing: true });
    const pendings = sub.pending as { requestId: string; toolName: string }[];
    expect(pendings.some((p) => p.toolName === 'AskUserQuestion')).toBe(true);
    // 通道一(确定性):pending 里的 requestId 直接应答,问询放行
    b.ws.send(JSON.stringify({ type: 'chat.permission-response', sessionId: s.id, requestId: pendings[0].requestId, allow: true, updatedInput: { answers: { '用哪个构建?': 'release' } } }));
    await expect(allowing).resolves.toEqual(expect.objectContaining({ answered: true, answers: { '用哪个构建?': 'release' } }));
    // 通道二(缓冲补发):permission_request 占号进环形缓冲,replay 会重放它
    const replay = await b.next();
    expect(replay.kind).toBe('replay');
    expect(replay.events.some((e: { kind: string }) => e.kind === 'permission_request')).toBe(true);
    b.ws.close();
    for (const rt of runtimes.values()) void rt.abort(); // 收尾:挂着的回合 abort 掉
    await app.close();
  });

  it('未 auth 报 error 并关闭;auth 后 chat.send 事件带 seq;重连可补发', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: (sessionId: string) => ({
        send: async (text: string) => {
          registry.push(sessionId, { kind: 'text', role: 'assistant', content: `echo:${text}` });
          registry.finish(sessionId, 0, false);
        },
        answerPermission: () => {},
        abort: async () => {},
      }) as unknown as SessionRuntime,
    });
    const port = await listen(app);

    // 1) 未鉴权 → error + 关闭
    const bad = await wsConnect(port);
    bad.ws.send(JSON.stringify({ type: 'chat.send', sessionId: 'x', content: 'y' }));
    expect((await bad.next()).kind).toBe('error');
    bad.ws.close();

    // 2) 鉴权 + 会话 + 发消息:runtime 自发 complete,不应出现第二条
    const conn1 = await wsConnect(port);
    const { ws, next, pending } = conn1;
    ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    expect((await next()).kind).toBe('authenticated');
    const s = createSession(db, { title: 'ws' });
    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: '你好' }));
    const e1 = await next();
    expect(e1).toMatchObject({ kind: 'text', role: 'user', content: '你好', seq: 1 });
    const e2 = await next();
    expect(e2).toMatchObject({ kind: 'text', content: 'echo:你好', seq: 2 });
    const e3 = await next();
    expect(e3).toMatchObject({ kind: 'complete', exitCode: 0, seq: 3 });
    await new Promise((r) => setTimeout(r, 50)); // 给 finally 一拍,确认没有多余 complete
    expect(pending().filter((m) => m.kind === 'complete')).toHaveLength(0);

    // 3) 重连补发(用户消息也在补发流里)
    const { ws: ws2, next: next2 } = await wsConnect(port);
    ws2.send(JSON.stringify({ type: 'auth', token: 't' }));
    await next2();
    ws2.send(JSON.stringify({ type: 'chat.subscribe', sessions: [{ sessionId: s.id, lastSeq: 0 }] }));
    expect((await next2()).kind).toBe('subscribed');
    const replay = await next2();
    expect(replay.kind).toBe('replay');
    expect(replay.events).toHaveLength(3);
    expect(replay.events[0]).toMatchObject({ kind: 'text', role: 'user', content: '你好' });
    ws.close();
    ws2.close();
    await app.close();
  });

  it('chat.send 持久化用户消息(text/role=user,meta 带完整事件)', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: (sessionId: string) => ({
        send: async (text: string) => {
          registry.push(sessionId, { kind: 'text', role: 'assistant', content: `r:${text}` });
          registry.finish(sessionId, 0, false);
        },
        answerPermission: () => {},
        abort: async () => {},
      }) as unknown as SessionRuntime,
    });
    const port = await listen(app);
    const { ws, next } = await wsConnect(port);
    ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await next();
    const s = createSession(db, { title: 'usermsg' });
    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: '我的问题' }));
    await next(); // user text
    await next(); // assistant text
    await next(); // complete

    const rows = db.prepare(
      'SELECT kind, role, content, meta FROM messages WHERE session_id=? ORDER BY seq',
    ).all(s.id) as { kind: string; role: string | null; content: string; meta: string | null }[];
    expect(rows[0]).toMatchObject({ kind: 'text', role: 'user', content: '我的问题' });
    const meta = JSON.parse(rows[0].meta ?? '{}') as Record<string, unknown>;
    expect(meta).toMatchObject({ kind: 'text', role: 'user', content: '我的问题', seq: 1 });
    ws.close();
    await app.close();
  });

  it('RUN_IN_PROGRESS 守卫;permission-response / abort 送达 runtime', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    const calls: string[] = [];
    let releaseSend: () => void = () => {};
    const gate = new Promise<void>((r) => { releaseSend = r; });
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: (sessionId: string) => ({
        send: (text: string) => {
          registry.push(sessionId, { kind: 'text', role: 'assistant', content: `got:${text}` });
          return gate; // 不结束:模拟运行中
        },
        answerPermission: (requestId: string) => { calls.push(`perm:${requestId}`); },
        abort: async () => { calls.push('abort'); releaseSend(); },
      }) as unknown as SessionRuntime,
    });
    const port = await listen(app);

    const { ws, next } = await wsConnect(port);
    ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await next();
    const s = createSession(db, { title: 'guard' });
    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'a' }));
    expect((await next()).kind).toBe('text'); // 用户消息
    expect((await next()).kind).toBe('text'); // got:a

    // 运行中再发 → RUN_IN_PROGRESS
    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'b' }));
    expect(await next()).toMatchObject({ kind: 'error', content: 'RUN_IN_PROGRESS' });

    ws.send(JSON.stringify({ type: 'chat.permission-response', sessionId: s.id, requestId: 'r1', allow: true }));
    await waitFor(() => calls.some((c) => c.startsWith('perm:')));
    // 多端同步广播:应答端会先收到 permission_resolved(无 seq 瞬态),多端卡片同步的数据源
    expect(await next()).toMatchObject({ kind: 'permission_resolved', requestId: 'r1' });
    ws.send(JSON.stringify({ type: 'chat.abort', sessionId: s.id }));
    await waitFor(() => calls.includes('abort'));
    expect(await next()).toMatchObject({ kind: 'complete', exitCode: 1 }); // finally 兜底

    // 中断落定后 running 已释放:同一会话能继续发(卡死恢复链路的关键一步)
    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'c' }));
    expect(await next()).toMatchObject({ kind: 'text', role: 'user', content: 'c', seq: 4 });
    ws.close();
    await app.close();
  });

  it('runtime 自发 complete 后 running 被清,同一会话可继续下一轮', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: (sessionId: string) => ({
        send: async (text: string) => {
          registry.push(sessionId, { kind: 'text', role: 'assistant', content: `echo:${text}` });
          registry.finish(sessionId, 0, false); // runtime 自己发 complete
        },
        answerPermission: () => {},
        abort: async () => {},
      }) as unknown as SessionRuntime,
    });
    const port = await listen(app);
    const { ws, next } = await wsConnect(port);
    ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await next();
    const s = createSession(db, { title: 'reuse' });

    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'one' }));
    expect(await next()).toMatchObject({ kind: 'text', role: 'user', seq: 1 });
    expect(await next()).toMatchObject({ kind: 'text', content: 'echo:one', seq: 2 });
    expect(await next()).toMatchObject({ kind: 'complete', seq: 3 });

    // 第二轮:不应 RUN_IN_PROGRESS
    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'two' }));
    expect(await next()).toMatchObject({ kind: 'text', role: 'user', seq: 4 });
    expect(await next()).toMatchObject({ kind: 'text', content: 'echo:two', seq: 5 });
    expect(await next()).toMatchObject({ kind: 'complete', seq: 6 });
    ws.close();
    await app.close();
  });

  it('双连接订阅同一会话:消息只持久化一份,两边都收到', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: (sessionId: string) => ({
        send: async (text: string) => {
          registry.push(sessionId, { kind: 'text', role: 'assistant', content: `r:${text}` });
          registry.finish(sessionId, 0, false);
        },
        answerPermission: () => {},
        abort: async () => {},
      }) as unknown as SessionRuntime,
    });
    const port = await listen(app);
    const s = createSession(db, { title: 'duo' });

    const connA = await wsConnect(port);
    connA.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await connA.next();
    connA.ws.send(JSON.stringify({ type: 'chat.subscribe', sessions: [{ sessionId: s.id, lastSeq: 0 }] }));
    await connA.next();

    const connB = await wsConnect(port);
    connB.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await connB.next();
    connB.ws.send(JSON.stringify({ type: 'chat.subscribe', sessions: [{ sessionId: s.id, lastSeq: 0 }] }));
    await connB.next();

    connA.ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'hi' }));
    expect(await connA.next()).toMatchObject({ kind: 'text', role: 'user', content: 'hi' });
    expect(await connA.next()).toMatchObject({ kind: 'text', content: 'r:hi' });
    expect(await connA.next()).toMatchObject({ kind: 'complete' });
    expect(await connB.next()).toMatchObject({ kind: 'text', role: 'user', content: 'hi' }); // B 也在听
    expect(await connB.next()).toMatchObject({ kind: 'text', content: 'r:hi' });
    expect(await connB.next()).toMatchObject({ kind: 'complete' });

    const rows = db.prepare('SELECT COUNT(*) AS c FROM messages WHERE session_id=?').get(s.id) as { c: number };
    expect(rows.c).toBe(3); // 用户消息 + 助手回复 + complete(也落库,保证 seq 与 DB 行号同步)
    connA.ws.close();
    connB.ws.close();
    await app.close();
  });

  it('delta 不占号不落库:事件 seq 与 DB 行号 lockstep,补发流不含 delta', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: (sessionId: string) => ({
        send: async (text: string) => {
          registry.push(sessionId, { kind: 'stream_delta', content: 'a' });
          registry.push(sessionId, { kind: 'stream_delta', content: 'b' });
          registry.push(sessionId, { kind: 'text', role: 'assistant', content: `r:${text}` });
          registry.finish(sessionId, 0, false);
        },
        answerPermission: () => {},
        abort: async () => {},
      }) as unknown as SessionRuntime,
    });
    const port = await listen(app);
    const { ws, next } = await wsConnect(port);
    ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await next();
    const s = createSession(db, { title: 'delta' });
    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'q' }));
    expect(await next()).toMatchObject({ kind: 'text', role: 'user', seq: 1 });
    const d1 = await next();
    expect(d1).toMatchObject({ kind: 'stream_delta', content: 'a' });
    expect(d1.seq).toBeUndefined(); // 瞬态:无 seq,前端不去重
    expect(await next()).toMatchObject({ kind: 'stream_delta', content: 'b' });
    expect(await next()).toMatchObject({ kind: 'text', content: 'r:q', seq: 2 });
    expect(await next()).toMatchObject({ kind: 'complete', seq: 3 });

    // 事件 seq == DB 行号,一一对齐
    const rows = db.prepare('SELECT seq, kind FROM messages WHERE session_id=? ORDER BY seq').all(s.id) as { seq: number; kind: string }[];
    expect(rows.map((r) => [r.seq, r.kind])).toEqual([[1, 'text'], [2, 'text'], [3, 'complete']]);

    // 重连补发:只有持久化事件,没有 delta 碎片
    const { ws: ws2, next: next2 } = await wsConnect(port);
    ws2.send(JSON.stringify({ type: 'auth', token: 't' }));
    await next2();
    ws2.send(JSON.stringify({ type: 'chat.subscribe', sessions: [{ sessionId: s.id, lastSeq: 0 }] }));
    await next2(); // subscribed
    const replay = await next2();
    expect(replay.events.map((e: { kind: string }) => e.kind)).toEqual(['text', 'text', 'complete']);
    ws.close();
    ws2.close();
    await app.close();
  });

  it('订阅吸收客户端水位:老客户端带更大 lastSeq 回来,发号与 DB 行号都越过水位不撞车', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: (sessionId: string) => ({
        send: async (text: string) => {
          registry.push(sessionId, { kind: 'text', role: 'assistant', content: `r:${text}` });
          registry.finish(sessionId, 0, false);
        },
        answerPermission: () => {},
        abort: async () => {},
      }) as unknown as SessionRuntime,
    });
    const port = await listen(app);
    const { ws, next } = await wsConnect(port);
    ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await next();
    const s = createSession(db, { title: 'wm' });

    // 模拟老服务时代的客户端:seq 水位 17000(DB 只有 0 行)
    ws.send(JSON.stringify({ type: 'chat.subscribe', sessions: [{ sessionId: s.id, lastSeq: 17000 }] }));
    const sub = await next();
    expect(sub).toMatchObject({ kind: 'subscribed', sessionId: s.id, lastSeq: 17000 });

    // 之后发送:新 seq 必须 > 17000,否则老客户端按 seq 去重把回显当旧事件丢弃
    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'q' }));
    expect(await next()).toMatchObject({ kind: 'text', role: 'user', seq: 17001 });
    expect(await next()).toMatchObject({ kind: 'text', content: 'r:q', seq: 17002 });
    expect(await next()).toMatchObject({ kind: 'complete', seq: 17003 });

    // DB 行号 = 事件号(同一 seq 空间),REST 重建不会与实时流分家
    const rows = db.prepare('SELECT seq FROM messages WHERE session_id=? ORDER BY seq').all(s.id) as { seq: number }[];
    expect(rows.map((r) => r.seq)).toEqual([17001, 17002, 17003]);
    ws.close();
    await app.close();
  });

  it('零客户端也落库:订阅者全走光,持久化与 run 收尾照常(解耦回归)', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    let release: () => void = () => {};
    const gate = new Promise<void>((r) => { release = r; });
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: (sessionId: string) => ({
        send: async () => {
          registry.push(sessionId, { kind: 'text', role: 'assistant', content: 'slow' });
          await gate; // 等测试先把客户端关光
          registry.finish(sessionId, 0, false);
        },
        answerPermission: () => {},
        abort: async () => {},
      }) as unknown as SessionRuntime,
    });
    const port = await listen(app);
    const { ws, next } = await wsConnect(port);
    ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await next();
    const s = createSession(db, { title: 'solo' });
    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'go' }));
    await next(); // 用户消息回显
    ws.close(); // 客户端全走光;修复前 fanout 被摘除 → 之后的事件只进内存,run 行永远 running
    await new Promise((r) => setTimeout(r, 50));
    release();
    await new Promise((r) => setTimeout(r, 50));

    const rows = db.prepare('SELECT seq, kind FROM messages WHERE session_id=? ORDER BY seq').all(s.id) as { seq: number; kind: string }[];
    expect(rows.map((r) => [r.seq, r.kind])).toEqual([[1, 'text'], [2, 'text'], [3, 'complete']]);
    const run = db.prepare('SELECT status FROM runs WHERE session_id=?').get(s.id) as { status: string };
    expect(run.status).toBe('success'); // run 收尾没丢
    await app.close();
  });

  it('闲置会话的列表失效信号发给未订阅该会话的设备', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const gateway = attachWsGateway(app.server, {
      db, token: 't', registry: new RunRegistry(),
      runtimeFor() { throw new Error('无需创建运行时'); },
    });
    const port = await listen(app);
    const device = await wsConnect(port);
    try {
      device.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
      expect(await device.next()).toMatchObject({ kind: 'authenticated' });
      gateway.notify({ kind: 'sessions_dirty', sessionId: 'idle' });
      expect(await device.nextAny()).toEqual({ kind: 'sessions_dirty', sessionId: 'idle' });
    } finally {
      device.ws.close();
      await app.close();
      db.close();
    }
  });

  it('sessions_dirty 广播:未订阅的客户端也收到开跑/跑完通知(会话列表徽章数据源)', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: (sessionId: string) => ({
        send: async (text: string) => {
          registry.push(sessionId, { kind: 'text', role: 'assistant', content: `r:${text}` });
          registry.finish(sessionId, 0, false);
        },
        answerPermission: () => {},
        abort: async () => {},
      }) as unknown as SessionRuntime,
    });
    const port = await listen(app);

    // 旁听者:只 auth 不订阅——它代表停在会话列表页的手机
    const listener = await wsConnect(port);
    listener.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await listener.nextAny();

    const sender = await wsConnect(port);
    sender.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await sender.nextAny();
    const s = createSession(db, { title: 'dirty' });
    sender.ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'go' }));
    await sender.next(); // user text
    await sender.next(); // assistant text
    await sender.next(); // complete

    // 旁听者收到的两拍都是 sessions_dirty:开跑一拍、跑完一拍,均不占 seq 不落库
    expect(await listener.nextAny()).toMatchObject({ kind: 'sessions_dirty', sessionId: s.id });
    expect(await listener.nextAny()).toMatchObject({ kind: 'sessions_dirty', sessionId: s.id });
    expect(listener.pending().every((m) => m.kind !== 'text')).toBe(true);

    const rows = db.prepare('SELECT COUNT(*) AS c FROM messages WHERE session_id=?').get(s.id) as { c: number };
    expect(rows.c).toBe(3); // 控制帧没进消息表
    listener.ws.close();
    sender.ws.close();
    await app.close();
  });

  it('权限模式 PATCH 后,已建运行时的下一轮 codex exec 用新沙箱(不重启生效)', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    const runtimes = new Map<string, SessionRuntime>();
    const { factory, calls } = makeFactory(async function* () {
      yield { type: 'thread.started', thread_id: '11111111-2222-3333-4444-666666666666' } as ThreadEvent;
      yield { type: 'turn.completed', usage: { input_tokens: 1, cached_input_tokens: 0, cache_write_input_tokens: 0, output_tokens: 1, reasoning_output_tokens: 0 } } as ThreadEvent;
    });
    attachWsGateway(app.server, {
      db, token: 't', registry,
      // 镜像 index.ts runtimeFor:每次 send 都读 DB 现值,已建实例 update() 后复用
      runtimeFor: (sessionId: string) => {
        const session = db.prepare('SELECT * FROM sessions WHERE id=?').get(sessionId) as
          | { provider_session_id: string | null; permission_mode: string }
          | undefined;
        if (!session) throw new Error(`session not found: ${sessionId}`);
        const cfg = { model: null, permissionMode: session.permission_mode, routeOptions: null };
        const existing = runtimes.get(sessionId);
        if (existing) { existing.update(cfg); return existing; }
        const runtime = new SessionRuntime({
          appSessionId: sessionId,
          providerSessionId: session.provider_session_id,
          cwd: process.cwd(),
          ...cfg,
          emit: (e) => registry.push(sessionId, e),
          codexFactory: factory,
          sessionsRoot: 'Z:/none',
        });
        runtimes.set(sessionId, runtime);
        return runtime;
      },
    });
    const port = await listen(app);
    const { ws, next } = await wsConnect(port);
    ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await next();
    const s = createSession(db, { title: 'pm' }); // permission_mode 默认 default

    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'a' }));
    await next(); // user text
    await next(); // session_created
    await next(); // usage
    await next(); // complete
    expect(calls[0].threadOptions.sandboxMode).toBe('workspace-write'); // default → 工作区沙箱

    updateSession(db, s.id, { permissionMode: 'bypassPermissions' }); // 等价手机端 PATCH /api/sessions/:id
    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'b' }));
    await next(); // user text
    await next(); // usage
    await next(); // complete
    expect(calls).toHaveLength(2);
    expect(calls[1].threadOptions.sandboxMode).toBe('danger-full-access'); // 第二轮就热更新到位
    ws.close();
    await app.close();
  });

  it('图片瘦身:线上(广播+补发)剥 base64 → imageCount,超限图丢弃,DB meta 仍存原图', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: (sessionId: string) => ({
        send: async () => { registry.finish(sessionId, 0, false); },
        answerPermission: () => {},
        abort: async () => {},
      }) as unknown as SessionRuntime,
    });
    const port = await listen(app);

    // 第二台手机先订阅:验证实时广播也是瘦身载荷
    const watcher = await wsConnect(port);
    watcher.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await watcher.nextAny();
    const s = createSession(db, { title: 'img' });
    watcher.ws.send(JSON.stringify({ type: 'chat.subscribe', sessions: [{ sessionId: s.id, lastSeq: 0 }] }));
    expect((await watcher.nextAny()).kind).toBe('subscribed');

    const { ws, next, nextAny } = await wsConnect(port);
    ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await nextAny();
    const tiny = `data:image/png;base64,${'A'.repeat(1000)}`;
    const oversized = `data:image/png;base64,${'B'.repeat(5 * 1024 * 1024)}`;
    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: '看图', images: [tiny, oversized] }));
    const echo = await next(); // 发送方自己的回显
    expect(echo).toMatchObject({ kind: 'text', role: 'user', imageCount: 1 });
    expect(JSON.stringify(echo)).not.toContain('AAAA'); // base64 不上线
    await next(); // complete

    const liveWire = await watcher.next(); // 旁听者收到的实时广播
    expect(liveWire).toMatchObject({ kind: 'text', role: 'user', imageCount: 1 });
    expect(JSON.stringify(liveWire)).not.toContain('AAAA');

    // 重连补发视角:lastSeq 0 → replay 整段历史,同样没有 base64
    const rejoin = await wsConnect(port);
    rejoin.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await rejoin.nextAny();
    rejoin.ws.send(JSON.stringify({ type: 'chat.subscribe', sessions: [{ sessionId: s.id, lastSeq: 0 }] }));
    expect((await rejoin.nextAny()).kind).toBe('subscribed');
    const replay = await rejoin.nextAny();
    expect(replay.kind).toBe('replay');
    const userEv = replay.events.find((e: AnyMessage) => e.kind === 'text' && e.role === 'user');
    expect(userEv).toMatchObject({ imageCount: 1 });
    expect(JSON.stringify(replay)).not.toContain('AAAA');

    // DB meta 仍存完整 data URI(REST 历史回显的数据源),超限图在入口就被丢掉
    const meta = (db.prepare("SELECT meta FROM messages WHERE session_id=? AND role='user'").get(s.id) as { meta: string }).meta;
    expect(meta).toContain(tiny);
    expect(meta).not.toContain(oversized);

    // 只带超限图、没文字 → 过滤后空手,直接报参数错,不进运行时
    ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: '', images: [oversized] }));
    expect(await nextAny()).toMatchObject({ kind: 'error', content: 'sessionId and content required' });
    ws.close();
    watcher.ws.close();
    rejoin.ws.close();
    await app.close();
  }, 15000);
  it('permission-response 跨端竞态:重复应答转发两次+广播照发,未知会话静默不炸', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    const perms: string[] = [];
    let runtimeBuilt = false;
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: (sessionId: string) => {
        runtimeBuilt = true;
        return {
          send: () => Promise.resolve(), // 回合立即结束:complete 广播进队列,断言前排干
          answerPermission: (requestId: string) => { perms.push(requestId); },
          abort: async () => {},
        };
      },
    }) as never;
    const port = await listen(app);

    const a = await wsConnect(port);
    const b = await wsConnect(port);
    for (const w of [a, b]) {
      w.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
      await w.next();
    }
    const s = createSession(db, { title: 'race' });
    for (const w of [a, b]) {
      w.ws.send(JSON.stringify({ type: 'chat.subscribe', sessions: [{ sessionId: s.id, lastSeq: 0 }] }));
      expect(await w.next()).toMatchObject({ kind: 'subscribed' });
    }
    // 审批必然发生在有 runtime 的会话:先发一条消息让 gateway 建 runtime(真实时序)
    a.ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'start' }));
    await waitFor(() => runtimeBuilt);
    await new Promise((r) => setTimeout(r, 50));
    a.pending().splice(0); // 排干 complete 等广播,后续断言只看 permission_resolved
    b.pending().splice(0);

    // 两端"同时"应答同一 requestId:转发语义两次都送达(最终幂等由 CLI 保证),广播两次(收卡无副作用)
    const resp = JSON.stringify({ type: 'chat.permission-response', sessionId: s.id, requestId: 'r1', allow: true });
    a.ws.send(resp);
    b.ws.send(resp);
    await waitFor(() => perms.filter((p) => p === 'r1').length === 2);
    expect(await a.next()).toMatchObject({ kind: 'permission_resolved', requestId: 'r1' });
    expect(await a.next()).toMatchObject({ kind: 'permission_resolved', requestId: 'r1' });

    // 未知会话:静默——server 不炸,已知会话的广播仍然可达
    b.ws.send(JSON.stringify({ type: 'chat.permission-response', sessionId: 'nope', requestId: 'x', allow: true }));
    a.ws.send(resp);
    expect(await a.next()).toMatchObject({ kind: 'permission_resolved', requestId: 'r1' });
    expect(perms.filter((p) => p === 'x')).toHaveLength(0);

    a.ws.close();
    b.ws.close();
    await app.close();
  });
});

describe('ws gateway · 鉴权失败限速', () => {
  it('连续失败到阈值后,后续 auth(连对的 token)一律 尝试过多', async () => {
    const app = await buildApp({ token: 't' });
    attachWsGateway(app.server, {
      db: openDb(':memory:'),
      token: 't',
      registry: new RunRegistry(),
      authThrottle: createAuthThrottle({ maxFails: 2 }),
      runtimeFor(sessionId: string) {
        throw new Error('限速测试不需要 runtime');
      },
    });
    const port = await listen(app);
    const failOnce = async () => {
      const c = await wsConnect(port);
      c.ws.send(JSON.stringify({ type: 'auth', token: 'bad' }));
      expect(await c.nextAny()).toMatchObject({ kind: 'error', content: 'unauthorized' });
      await new Promise<void>((resolve) => c.ws.on('close', () => resolve()));
    };
    await failOnce();
    await failOnce(); // 到阈值(maxFails=2)
    const third = await wsConnect(port);
    third.ws.send(JSON.stringify({ type: 'auth', token: 'bad' }));
    expect(await third.nextAny()).toMatchObject({ kind: 'error', content: '尝试过多,请稍后再试' });
    await new Promise<void>((resolve) => third.ws.on('close', () => resolve()));
    // 封禁期内对的 token 也拒
    const fourth = await wsConnect(port);
    fourth.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    expect(await fourth.nextAny()).toMatchObject({ kind: 'error', content: '尝试过多,请稍后再试' });
    await new Promise<void>((resolve) => fourth.ws.on('close', () => resolve()));
    await app.close();
  });
});

describe('ws gateway imagePaths(REST 分块上传的图片路径)', () => {
  async function setup() {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    const sent: Array<{ text: string; images?: string[]; imagePaths?: string[] }> = [];
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: () => ({
        send: async (text: string, images?: string[], imagePaths?: string[]) => {
          sent.push({ text, images, imagePaths });
        },
        abort: async () => {},
        answerPermission: () => {},
      }),
    });
    const port = await listen(app);
    const s = createSession(db, { title: 'img' });
    const c = await wsConnect(port);
    c.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await c.next();
    return { db, app, registry, sent, port, s, c };
  }

  it('合法 uploads/ 路径透传给 runtime;超 30 张与穿越路径回 error;不与 data URI 混发', async () => {
    const { app, sent, s, c } = await setup();
    const good = '/computer/work/uploads/1234_photo.jpg';
    c.ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: '看这张图', imagePaths: [good] }));
    await waitFor(() => sent.length === 1);
    expect(sent[0].imagePaths).toEqual([good]);
    const echo = await c.next(); // 发送方收到自己的用户消息回显(带 imageCount),先消费掉
    expect(echo).toMatchObject({ kind: 'text', role: 'user', imageCount: 1 });
    const done = await c.next(); // 假 runtime 立即 resolve,gateway 补发 complete 兜底终态
    expect(done).toMatchObject({ kind: 'complete' });
    // 31 张 → error,不进 runtime
    c.ws.send(JSON.stringify({
      type: 'chat.send', sessionId: s.id, content: '太多',
      imagePaths: Array.from({ length: 31 }, (_, i) => `/x/uploads/${i}.jpg`),
    }));
    const errMany = await c.next();
    expect(errMany).toMatchObject({ kind: 'error', content: '一次最多发 30 张图片' });
    expect(sent.length).toBe(1);
    // 穿越路径 → error
    c.ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: '坏', imagePaths: ['/etc/passwd'] }));
    const errPath = await c.next();
    expect(errPath).toMatchObject({ kind: 'error', content: '图片路径不在会话上传目录内' });
    expect(sent.length).toBe(1);
    // data URI + imagePaths 混发 → error
    c.ws.send(JSON.stringify({
      type: 'chat.send', sessionId: s.id, content: '混',
      images: ['data:image/png;base64,AAAA'], imagePaths: [good],
    }));
    const errBoth = await c.next();
    expect(errBoth).toMatchObject({ kind: 'error', content: 'images 与 imagePaths 不能同时发送' });
    expect(sent.length).toBe(1);
    c.ws.close();
    await app.close();
  });

  it('无 cwd 会话的 uploads-<sid8>/ 路径透传给 runtime;不合规路径仍回 error', async () => {
    const { app, sent, s, c } = await setup();
    // Windows 形态(反斜杠):归一化后命中 uploads-<8 位小写 hex>/ 目录段
    const win = 'C:\\Users\\x\\codex-projects\\uploads-abcd1234\\123_photo.jpg';
    c.ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: '看这张图', imagePaths: [win] }));
    await waitFor(() => sent.length === 1);
    expect(sent[0].imagePaths).toEqual([win]);
    await c.next(); // 用户消息回显
    await c.next(); // complete 兜底终态
    // POSIX 形态
    const posix = '/home/x/codex-projects/uploads-abcd1234/123_photo.jpg';
    c.ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: '再看这张', imagePaths: [posix] }));
    await waitFor(() => sent.length === 2);
    expect(sent[1].imagePaths).toEqual([posix]);
    await c.next(); // 用户消息回显
    await c.next(); // complete 兜底终态
    // 任意路径 / 不合规的 uploads- 前缀 → error,不进 runtime
    for (const bad of ['C:/Windows/secret.jpg', '../uploads-x/photo.jpg', '/home/x/uploads-ABCD1234/photo.jpg']) {
      c.ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: '坏', imagePaths: [bad] }));
      const err = await c.next();
      expect(err).toMatchObject({ kind: 'error', content: '图片路径不在会话上传目录内' });
      expect(sent.length).toBe(2);
    }
    c.ws.close();
    await app.close();
  });

  it('畸形帧(null/数组/字符串/数字/type 非字符串)不打崩进程,之后仍可鉴权通信', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    attachWsGateway(app.server, {
      db, token: 't', registry,
      runtimeFor: () => ({ send: async () => {}, answerPermission: () => {}, abort: async () => {} }) as unknown as SessionRuntime,
    });
    const port = await listen(app);
    const c = await wsConnect(port);
    // 未鉴权先发畸形帧:旧实现读 null.type 直接打崩进程
    for (const raw of ['null', '[]', '"hello"', '123', 'true', '{}', '{"type":123}', 'not json']) {
      c.ws.send(raw);
    }
    c.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    expect((await c.next()).kind).toBe('authenticated');
    // 鉴权后畸形帧同样忽略,ping 仍有 pong
    for (const raw of ['null', '[1,2]', '"x"', '42']) c.ws.send(raw);
    c.ws.send(JSON.stringify({ type: 'ping' }));
    expect((await c.next()).kind).toBe('pong');
    c.ws.close();
    await app.close();
  });

  it('fanout 旁路抛错(backgrounds)不挡落库/广播/收尾,会话不卡死', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ token: 't' });
    const registry = new RunRegistry();
    attachWsGateway(app.server, {
      db, token: 't', registry,
      backgrounds: {
        onToolUse: () => { throw new Error('backgrounds boom'); },
        onToolResult: () => { throw new Error('backgrounds boom'); },
        onTaskEvent: () => { throw new Error('backgrounds boom'); },
      },
      runtimeFor: (sessionId: string) => ({
        send: async () => {
          registry.push(sessionId, { kind: 'tool_use', toolId: 't1', toolName: 'Bash', toolInput: { command: 'ls' } });
          registry.push(sessionId, { kind: 'text', role: 'assistant', content: 'done' });
          registry.finish(sessionId, 0, false);
        },
        answerPermission: () => {},
        abort: async () => {},
      }) as unknown as SessionRuntime,
    });
    const port = await listen(app);
    const c = await wsConnect(port);
    c.ws.send(JSON.stringify({ type: 'auth', token: 't' }));
    await c.next();
    const s = createSession(db, { title: 'fanout' });
    c.ws.send(JSON.stringify({ type: 'chat.send', sessionId: s.id, content: 'hi' }));
    const kinds: string[] = [];
    for (let i = 0; i < 4; i++) kinds.push((await c.next()).kind);
    expect(kinds).toEqual(['text', 'tool_use', 'text', 'complete']);
    expect(registry.isRunning(s.id)).toBe(false);
    const rows = db.prepare('SELECT kind FROM messages WHERE session_id=? ORDER BY seq').all(s.id) as { kind: string }[];
    expect(rows.map((r) => r.kind)).toEqual(['text', 'tool_use', 'text', 'complete']);
    c.ws.close();
    await app.close();
  });
});
