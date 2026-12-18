import type { Server, IncomingMessage } from 'node:http';
import { WebSocketServer, type WebSocket } from 'ws';
import { normalizeEngine } from '../engine.js';
import type { Db } from '../db.js';
import { appendMessage, updateSession, maxSeq, createRun, finishRun, recordCronToolUse, hasChatSendReceipt, recordChatSendReceipt } from '../db.js';
import { cronExpectCreate, cronResolveCreate, cronResolveDelete } from '../cron-links.js';
import type { OutboundEvent, RunRegistry } from '../runs/run-registry.js';
import { createAuthThrottle, type AuthThrottle } from '../auth-throttle.js';

type RuntimeLike = {
  send(text: string, images?: string[], imagePaths?: string[]): Promise<void>;
  abort(): Promise<void>;
  answerPermission(requestId: string, decision: { allow: boolean; updatedInput?: unknown; message?: string; rememberTool?: boolean }): void;
  /** 在等用户审批的请求:subscribed(isProcessing=true) 带回,客户端重建审批卡。 */
  pendingPermissions?(): { requestId: string; toolName: string; input: unknown }[];
};

export type WsGatewayDeps = {
  db: Db;
  token: string;
  registry: RunRegistry;
  backgrounds?: {
    onToolUse(sessionId: string, toolName: string, toolId: string, input: unknown): void;
    onToolResult(sessionId: string, toolId: string, content: string, isError: boolean): void;
    onTaskEvent(sessionId: string, ev: {
      kind: string; taskId?: string; toolUseId?: string; description?: string;
      taskType?: string; subagentType?: string; status?: string; summary?: string; outputFile?: string;
    }): void;
  };
  runtimeFor(appSessionId: string, opts: { cwd?: string; model?: string | null; permissionMode?: string; thinking?: string }): RuntimeLike;
  /** 鉴权失败限速器:不传则内部新建(与 REST 共用一个实例可由 index 注入) */
  authThrottle?: AuthThrottle;
};

/** attachWsGateway 返回的句柄:供外部(上游代理)往已订阅客户端推瞬态状态。 */
export type WsGatewayHandle = {
  /** upstream_status 等"无 seq、不落库、不补发"的瞬态广播;sessionId 为 null 时发给全部已认证连接。 */
  notify(payload: Record<string, unknown>): void;
  /** 最近一次 chat.send 的会话:上游代理的计时事件归到这里(个人服务器同时只跑一两个回合,足够准)。 */
  lastActiveSession(): string | null;
  /** cron 调度器到点触发:程序化向会话发送 prompt(与 chat.send 同管线;运行中返回 false)。 */
  triggerSession(sessionId: string, prompt: string): boolean;
};

type StateWs = WebSocket & { authed?: boolean; subs?: Set<string>; alive?: boolean; ip?: string };

/** 单帧消息上限(32MB):4 张图(各 ≤5MB data URI)+ JSON 开销也够用,再大直接掐连接。 */
const MAX_WS_FRAME = 32 * 1024 * 1024;
/** 单图 data URI 上限(≈3.7MB 二进制):防一条消息塞几十 MB base64 拖垮 WS、DB 和 CLI。 */
const MAX_IMAGE_URI = 5 * 1024 * 1024;

/** 广播/补发线上的用户图片剥成 imageCount:几 MB 的 base64 不该在实时流和重连补发里
 *  重复传输(手机流量/内存都扛不住);完整 data URI 只进 DB meta(REST 历史仍可回显)。
 *  助手生成图 / 过程图片(tool_result.images)例外:手机本地没有副本,剥掉就永远看不到,
 *  必须带 data URI 下发(服务端已做大小/魔数校验)。 */
function toWire(event: OutboundEvent): OutboundEvent {
  if ((event as { role?: string }).role === 'assistant') return event;
  if (event.kind === 'tool_result') return event;
  const images = (event as { images?: string[] }).images;
  if (!images || images.length === 0) return event;
  const wire = { ...event } as OutboundEvent & { images?: string[]; imageCount?: number };
  delete wire.images;
  wire.imageCount = images.length;
  return wire;
}

// 这些 kind 一律落 messages(带行号 seq),保证 registry seq 与 DB seq 严格 lockstep;
// session_created 额外回填 sessions 表。落库与 WS 订阅解耦(见 ensureSub 常驻订阅)。
const PERSIST_KINDS = new Set(['text', 'thinking', 'tool_use', 'tool_result', 'error', 'usage', 'complete', 'session_created', 'context_compacted']);

function send(ws: WebSocket, payload: unknown): void {
  // 单个客户端发送抛错(连接已坏)不能连累其他客户端与调用方
  try {
    if (ws.readyState === ws.OPEN) ws.send(JSON.stringify(payload));
  } catch {
    // 死连接由心跳验活摘除
  }
}

/** 控制事件(无 seq,不落库):任一会话开跑/跑完都喊一嗓子,各端刷新会话列表的"运行中"徽章。 */
function broadcastDirty(wss: WebSocketServer, sessionId: string): void {
  for (const client of wss.clients) {
    const c = client as StateWs;
    if (c.authed) send(c, { kind: 'sessions_dirty', sessionId });
  }
}

export function attachWsGateway(server: Server, deps: WsGatewayDeps): WsGatewayHandle {
  const wss = new WebSocketServer({ server, maxPayload: MAX_WS_FRAME });
  const throttle = deps.authThrottle ?? createAuthThrottle();
  const runtimes = new Map<string, RuntimeLike>();
  let lastSend: string | null = null;
  // 每会话一条全局订阅(持久化+广播只做一次);refs = 订阅中的连接数
  const sessionSubs = new Map<string, { off: () => void; refs: number }>();
  // 开跑过的会话常驻一条订阅:落库/收 run 不能依赖"有没有人正看着",
  // 否则零客户端期间的事件只进内存环,重启即丢,run 行也永远停在 running。
  const permanentSubs = new Set<string>();
  // 进行中的 run:落 usage/complete 进 runs 表(会话用量统计的数据源)
  const activeRuns = new Map<string, { runId: string; usage: unknown }>();
  // 后台任务登记(Bash run_in_background / BashOutput / KillShell)
  const backgrounds = deps.backgrounds;

  /** 回合落定收尾:runtime 已发终态只清 running,否则兜底补 complete;
   *  无论哪步抛错,running 必须清掉,会话不能永久 RUN_IN_PROGRESS。 */
  const settleRun = (sessionId: string): void => {
    try {
      const last = deps.registry.lastEvent(sessionId);
      if (last && last.kind === 'complete') deps.registry.clearRunning(sessionId);
      else deps.registry.finish(sessionId, 1, false);
    } catch {
      deps.registry.clearRunning(sessionId);
    }
  };

  // fanout 分段隔离:旁路登记(cron/后台任务)、落库、广播任一段抛错都只记日志,
  // 不连累其他段,更不能冒泡回 registry 把会话卡死或打崩进程。
  // Accepted sends may already be committed together with their run and dedup receipt.
  const prePersisted = new WeakSet<OutboundEvent>();
  const fanout = (sessionId: string, event: OutboundEvent): void => {
    const guard = (stage: string, fn: () => void): void => {
      try {
        fn();
      } catch (e) {
        console.warn(`[codex-flutter-server] fanout ${stage} failed (session ${sessionId.slice(0, 8)}, kind ${event.kind}):`, e instanceof Error ? e.message : e);
      }
    };
    guard('side-effects', () => {
      if (event.kind === 'tool_use') {
        const cronToolName = String((event as { toolName?: unknown }).toolName ?? '');
        const cronToolId = String((event as { toolId?: unknown }).toolId ?? '');
        // 手机桥 Cron 工具是 Codex 专属:OpenCode 同名工具不登记/不绑定
        // (服务端调度触发 OpenCode 会话靠 crons 表,不靠工具拦截)。
        if (sessionEngine(sessionId) === 'codex') {
          recordCronToolUse(deps.db, sessionId, event as unknown as { toolName?: unknown; toolInput?: unknown });
          // cron 双 id 绑定:CronCreate 记"等结果",CronDelete 按 CLI job id 命中镜像行标删
          if (cronToolName === 'CronCreate') cronExpectCreate(sessionId, cronToolId);
          if (cronToolName === 'CronDelete') {
            const delId = String(((event as { toolInput?: unknown }).toolInput as { id?: unknown } | undefined)?.id ?? '');
            if (delId) cronResolveDelete(deps.db, sessionId, delId);
          }
        }
        backgrounds?.onToolUse(
          sessionId,
          cronToolName,
          cronToolId,
          (event as { toolInput?: unknown }).toolInput,
        );
      }
      if (event.kind === 'tool_result') {
        const cronContent = String((event as { content?: unknown }).content ?? '');
        if (sessionEngine(sessionId) === 'codex') {
          cronResolveCreate(deps.db, sessionId, String((event as { toolId?: unknown }).toolId ?? ''), cronContent);
        }
        backgrounds?.onToolResult(
          sessionId,
          String((event as { toolId?: unknown }).toolId ?? ''),
          cronContent,
          (event as { isError?: unknown }).isError === true,
        );
      }
      if (event.kind === 'task_started' || event.kind === 'task_updated' || event.kind === 'task_complete') {
        backgrounds?.onTaskEvent(sessionId, event as unknown as { kind: string; taskId?: string });
      }
    });
    guard('run-bookkeeping', () => {
      if (event.kind === 'usage') {
        const row = activeRuns.get(sessionId);
        if (row) row.usage = event; // 完成时随 run 一起落库
      } else if (event.kind === 'complete') {
        const row = activeRuns.get(sessionId);
        if (row) {
          activeRuns.delete(sessionId);
          const u = row.usage as { totalCostUsd?: number } | null;
          finishRun(deps.db, row.runId, {
            status: (event as { aborted?: boolean }).aborted ? 'aborted' : (event as { exitCode?: number }).exitCode === 0 ? 'success' : 'error',
            totalCostUsd: u?.totalCostUsd,
            usage: row.usage,
          });
        }
        broadcastDirty(wss, sessionId); // 跑完:各端列表的"运行中"徽章该灭了
      } else if (event.kind === 'permission_request') {
        // 弹审批也喊一嗓子:会话列表亮琥珀"待确认",那才是最需要用户回去处理的会话
        broadcastDirty(wss, sessionId);
      }
    });
    guard('persist', () => {
      if (PERSIST_KINDS.has(event.kind) && !prePersisted.has(event)) {
        const content = event.kind === 'tool_use'
          ? JSON.stringify((event as unknown as { toolInput: unknown }).toolInput)
          : String((event as { content?: string }).content ?? '');
        appendMessage(deps.db, sessionId, {
          seq: event.seq, // 用 registry 发的号落库:WS 与 DB 同一 seq 空间
          kind: event.kind,
          role: (event as { role?: string }).role,
          content,
          meta: event,
        });
      }
      if (event.kind === 'session_created') {
        updateSession(deps.db, sessionId, { providerSessionId: (event as { providerSessionId: string }).providerSessionId });
      }
    });
    // 线上载荷剥图 + 全体订阅者复用同一串 JSON(每事件只 stringify 一次);
    // 逐客户端隔离:一个死连接抛错不挡其他端收到事件
    guard('broadcast', () => {
      const wire = toWire(event);
      const payload = JSON.stringify({ ...wire, sessionId });
      for (const client of wss.clients) {
        const c = client as StateWs;
        if (!c.authed || !c.subs?.has(sessionId) || c.readyState !== c.OPEN) continue;
        try {
          c.send(payload);
        } catch {
          // 死连接由心跳验活摘除
        }
      }
    });
  };
  const sessionEngine = (sessionId: string): string => {
    try {
      const row = deps.db.prepare('SELECT engine FROM sessions WHERE id=?').get(sessionId) as { engine?: string } | undefined;
      return normalizeEngine(row?.engine);
    } catch {
      return 'codex';
    }
  };
  const sessionModel = (sessionId: string): string | null => {
    try {
      const row = deps.db.prepare('SELECT model FROM sessions WHERE id=?').get(sessionId) as { model?: string | null } | undefined;
      return row?.model ?? null;
    } catch {
      return null;
    }
  };

  const ensureSub = (sessionId: string): void => {
    const existing = sessionSubs.get(sessionId);
    if (existing) { existing.refs++; return; }
    sessionSubs.set(sessionId, { refs: 1, off: deps.registry.subscribe(sessionId, (e) => fanout(sessionId, e)) });
  };

  const dropRef = (sessionId: string): void => {
    const entry = sessionSubs.get(sessionId);
    if (!entry) return;
    entry.refs = Math.max(0, entry.refs - 1);
    if (entry.refs <= 0 && !permanentSubs.has(sessionId)) { entry.off(); sessionSubs.delete(sessionId); }
  };

  // 服务端心跳验活:30s 一轮 ping,两轮无 pong 的死连接(手机杀后台没断干净)强制摘除,
  // 不然 wss.clients 越积越多,fanout 还在往死连接上写。
  const heartbeat = setInterval(() => {
    for (const client of wss.clients) {
      const c = client as StateWs;
      if (c.alive === false) { c.terminate(); continue; }
      c.alive = false;
      c.ping();
    }
  }, 30_000);
  heartbeat.unref();
  wss.on('close', () => clearInterval(heartbeat));

  wss.on('connection', (raw: WebSocket, req: IncomingMessage) => {
    const ws = raw as StateWs;
    ws.ip = req.socket.remoteAddress ?? 'unknown';
    const subs = new Set<string>();
    ws.subs = subs;
    ws.alive = true;
    ws.on('pong', () => { ws.alive = true; });

    ws.on('message', (rawMsg) => {
      let parsed: unknown;
      try { parsed = JSON.parse(String(rawMsg)); } catch { return; }
      // 畸形帧(null/数组/字符串/数字/type 非字符串)直接忽略:
      // 未鉴权连接发一个 null 就能打崩进程是硬拦,这里先验形状再访问字段。
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return;
      const data = parsed as Record<string, unknown>;
      if (typeof data.type !== 'string') return;
      try {
        handleMessage(data);
      } catch (e) {
        // 单条消息处理抛错不能打崩进程/连累其他连接
        console.warn('[codex-flutter-server] ws message handler failed:', e instanceof Error ? e.message : e);
      }
    });

    const handleMessage = (data: Record<string, unknown>): void => {
      const type = data.type as string;

      if (type === 'auth') {
        // 失败按来源限速(堵无限重试爆破弱令牌);语义与 REST 一致:
        // 进入时已被封 → 拒为「尝试过多」;触发封禁的那次仍回 unauthorized,下一次起 429。
        const ip = ws.ip ?? 'unknown';
        const wasBlocked = throttle.blocked(ip);
        if (wasBlocked) {
          ws.authed = false;
        } else {
          ws.authed = data.token === deps.token;
          if (ws.authed) throttle.reset(ip);
          else throttle.fail(ip);
        }
        send(ws, ws.authed ? { kind: 'authenticated', chatSendAck: true } : { kind: 'error', content: wasBlocked ? '尝试过多,请稍后再试' : 'unauthorized' });
        if (!ws.authed) ws.close();
        return;
      }
      if (!ws.authed) { send(ws, { kind: 'error', content: 'unauthorized' }); ws.close(); return; }

      if (type === 'ping') { send(ws, { kind: 'pong' }); return; }

      if (type === 'chat.subscribe') {
        const entries = Array.isArray(data.sessions) ? data.sessions as { sessionId?: string; lastSeq?: number }[] : [];
        for (const entry of entries) {
          const sessionId = String(entry?.sessionId ?? '');
          if (!sessionId) continue;
          if (!subs.has(sessionId)) { subs.add(sessionId); ensureSub(sessionId); }
          // 吸收客户端水位(只进不退):重启后指针从 DB maxSeq 起步,若某客户端已见过
          // 更大的 seq(老服务时代发出去的),把指针抬过去,防新事件 seq 撞车被去重吞掉。
          const clientSeq = Number(entry.lastSeq ?? 0);
          if (Number.isFinite(clientSeq) && clientSeq > 0) deps.registry.seedSeq(sessionId, clientSeq);
          const live = deps.registry.isRunning(sessionId);
          // pending:等审批的请求随 subscribed 带回(App 重启后重建审批卡,不再丢卡卡死)。
          // replay 也会补发 permission_request(占号进缓冲),这里是确定性通道,双保险。
          const pending = live ? runtimes.get(sessionId)?.pendingPermissions?.() ?? [] : [];
          send(ws, { kind: 'subscribed', sessionId, isProcessing: live, lastSeq: deps.registry.lastSeq(sessionId), pending });
          const replayed = deps.registry.replay(sessionId, entry.lastSeq ?? 0);
          if (replayed.length) send(ws, { kind: 'replay', sessionId, events: replayed.map(toWire) });
        }
        return;
      }

      if (type === 'chat.permission-response') {
        const sessionId = String(data.sessionId ?? '');
        const requestId = String(data.requestId ?? '');
        const runtime = runtimes.get(sessionId);
        runtime?.answerPermission(requestId, {
          allow: Boolean(data.allow),
          updatedInput: data.updatedInput,
          message: typeof data.message === 'string' ? data.message : undefined,
          rememberTool: data.rememberTool === true,
        });
        // 多端同步:任一端应答后,其余端同 requestId 的审批卡立刻收起
        // (无 seq 瞬态广播,不落库不补发——审批是瞬态交互,replay 由 pending 通道兜底)
        for (const client of wss.clients) {
          const c = client as StateWs;
          if (c.authed && c.subs?.has(sessionId) && c.readyState === c.OPEN) {
            send(c, { kind: 'permission_resolved', requestId, sessionId });
          }
        }
        return;
      }

      if (type === 'chat.abort') {
        const sessionId = String(data.sessionId ?? '');
        const runtime = runtimes.get(sessionId);
        if (runtime) void runtime.abort();
        return;
      }

      if (type === 'chat.send') {
        const sessionId = String(data.sessionId ?? '');
        const clientMessageId = typeof data.clientMessageId === 'string' ? data.clientMessageId : undefined;
        const ack = (accepted: boolean, content?: string) =>
          send(ws, { kind: 'chat_send_ack', sessionId, clientMessageId, accepted, ...(content !== undefined && { content }) });
        const reject = (content: string, omitLegacySessionId = false) => {
          if (clientMessageId !== undefined) ack(false, content);
          else send(ws, { kind: 'error', content, ...(!omitLegacySessionId && { sessionId }) });
        };
        if (data.clientMessageId !== undefined &&
            (clientMessageId === undefined || !clientMessageId.trim() || clientMessageId.length > 128)) {
          reject('invalid clientMessageId');
          return;
        }
        // Check before RUN_IN_PROGRESS: an already accepted message may still be running.
        if (clientMessageId !== undefined && sessionId) {
          try {
            if (hasChatSendReceipt(deps.db, sessionId, clientMessageId)) { ack(true); return; }
          } catch (error) {
            reject(error instanceof Error ? error.message : String(error));
            return;
          }
        }
        const content = typeof data.content === 'string' ? data.content : '';
        const images = Array.isArray(data.images)
          ? data.images.filter((x: unknown): x is string =>
              typeof x === 'string' && x.length <= MAX_IMAGE_URI && /^data:image\//.test(x)).slice(0, 4)
          : [];
        // imagePaths(REST 分块上传已落盘的图):路径必须落在会话 uploads/、无 cwd 会话的
        // uploads-<sid8>/ 或 chat-images/ 之下(防穿越读任意文件);超 30 张回 error,
        // 不静默截断;不与 data URI 混发。
        const imagePathsRaw = Array.isArray(data.imagePaths) ? data.imagePaths : [];
        if (images.length > 0 && imagePathsRaw.length > 0) {
          reject('images 与 imagePaths 不能同时发送');
          return;
        }
        if (imagePathsRaw.length > 30) {
          reject('一次最多发 30 张图片');
          return;
        }
        const imagePaths: string[] = [];
        for (const p of imagePathsRaw) {
          if (typeof p !== 'string' || !p) {
            reject('图片路径非法');
            return;
          }
          const norm = p.replace(/\\/g, '/');
          const okPath = norm.startsWith('chat-images/') || norm.includes('/chat-images/')
            || norm.includes('/uploads/') || norm.startsWith('uploads/')
            || /(^|\/)uploads-[0-9a-f]{8}\//.test(norm);
          if (!okPath) {
            reject('图片路径不在会话上传目录内');
            return;
          }
          imagePaths.push(p);
        }
        const options = (data.options ?? {}) as { model?: string; permissionMode?: string; thinking?: string };
        if (!sessionId || (!content && images.length === 0 && imagePaths.length === 0)) { reject('sessionId and content required', true); return; }
        if (deps.registry.isRunning(sessionId)) { reject('RUN_IN_PROGRESS'); return; }

        // 每次 send 都经 runtimeFor 取/建运行时:命中已建实例时,runtimeFor 会用 DB 最新的
        // model/permission_mode(PATCH 后)热更新它,权限模式/换模型不重启即生效。
        // 会话已删/不存在会抛错 → 回 error,不让异常炸掉 ws 事件循环。
        let runtime: RuntimeLike;
        try {
          runtime = deps.runtimeFor(sessionId, { model: options.model, permissionMode: options.permissionMode, thinking: options.thinking });
        } catch (error) {
          reject(error instanceof Error ? error.message : String(error));
          return;
        }
        try {
          // Align the registry with history before assigning the user message sequence.
          deps.registry.seedSeq(sessionId, maxSeq(deps.db, sessionId));
          const event = { kind: 'text' as const, role: 'user' as const, content,
            ...(clientMessageId !== undefined && { clientMessageId }),
            ...(images.length ? { images } : {}),
            ...(imagePaths.length ? { imagePaths, imageCount: imagePaths.length } : {}) };
          deps.registry.push(sessionId, event, (outbound) => {
            const { id: runId } = deps.db.transaction(() => {
              const run = createRun(deps.db, sessionId, options.model ?? sessionModel(sessionId));
              appendMessage(deps.db, sessionId, { seq: outbound.seq, kind: 'text', role: 'user', content, meta: outbound });
              if (clientMessageId !== undefined) recordChatSendReceipt(deps.db, sessionId, clientMessageId);
              return run;
            })();
            prePersisted.add(outbound);
            activeRuns.set(sessionId, { runId, usage: null });
            runtimes.set(sessionId, runtime);
            lastSend = sessionId;
            if (!permanentSubs.has(sessionId)) {
              permanentSubs.add(sessionId);
              ensureSub(sessionId); // Keep persistence active when no client is watching.
            }
            if (!subs.has(sessionId)) {
              subs.add(sessionId);
              ensureSub(sessionId);
            }
            deps.registry.begin(sessionId);
            broadcastDirty(wss, sessionId);
          });
        } catch (error) {
          reject(error instanceof Error ? error.message : String(error));
          return;
        }
        if (clientMessageId !== undefined) ack(true);
        void Promise.resolve().then(() => runtime.send(content, images, imagePaths)).catch((error: unknown) => {
          deps.registry.push(sessionId, { kind: 'error', content: error instanceof Error ? error.message : String(error) });
        }).finally(() => settleRun(sessionId));
        return;
      }
    };

    ws.on('close', () => {
      for (const sessionId of subs) dropRef(sessionId);
      subs.clear();
    });
  });

  // cron 调度器到点触发(程序化 chat.send):与 ws 消息路径同一套
  // seedSeq→begin→createRun→push(用户消息)→runtime.send;
  // 返回 false = 会话不存在或正在运行(调度器跳过本轮)。
  function triggerSession(sessionId: string, prompt: string): boolean {
    if (!sessionId || deps.registry.isRunning(sessionId)) return false;
    let runtime: RuntimeLike;
    try {
      runtime = deps.runtimeFor(sessionId, {});
    } catch {
      return false; // 会话不存在(cwd 无效等)
    }
    runtimes.set(sessionId, runtime);
    ensureSub(sessionId);
    deps.registry.seedSeq(sessionId, maxSeq(deps.db, sessionId));
    deps.registry.begin(sessionId);
    broadcastDirty(wss, sessionId);
    try {
      activeRuns.set(sessionId, { runId: createRun(deps.db, sessionId, sessionModel(sessionId)).id, usage: null });
      deps.registry.push(sessionId, { kind: 'text', role: 'user', content: prompt });
    } catch {
      deps.registry.finish(sessionId, 1, false);
      return false;
    }
    runtime.send(prompt).catch(() => {
      deps.registry.finish(sessionId, 1, false);
    }).finally(() => settleRun(sessionId));
    return true;
  }

  return {
    triggerSession(sessionId, prompt) {
      return triggerSession(sessionId, prompt);
    },
    notify(payload) {
      const sessionId = payload.sessionId as string | null | undefined;
      const data = JSON.stringify(payload);
      for (const client of wss.clients) {
        const c = client as StateWs;
        if (!c.authed || c.readyState !== c.OPEN) continue;
        // 会话列表变更只发失效信号，所有已认证设备都需要重新拉列表。
        // 内容事件仍按会话订阅隔离。
        if (payload.kind !== 'sessions_dirty' && sessionId && !c.subs?.has(sessionId)) continue;
        try {
          c.send(data);
        } catch {
          // 死连接由心跳验活摘除,不挡其他端
        }
      }
    },
    lastActiveSession: () => lastSend,
  };
}
