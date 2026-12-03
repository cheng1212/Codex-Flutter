import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { attachWsGateway } from './gateway/ws-gateway.js';
import { openDb, failStaleRuns, updateSession } from './db.js';
import { loadOrCreateConfig } from './config.js';
import { importLocalSessions } from './local-sessions.js';
import { buildApp } from './http.js';
import { loadCodexRoutes, normalizePermissionMode, resolveCodexRoute, tmpImageDir } from './protocol/codex-options.js';
import { BackgroundRegistry } from './backgrounds.js';
import { RunRegistry } from './runs/run-registry.js';
import { startCronScheduler } from './cron-scheduler.js';
import { SessionRuntime } from './protocol/sdk-client.js';
import { OpenCodeRuntime } from './opencode/runtime.js';
import { ClaudeRuntime } from './claude/runtime.js';
import { WorkBuddyRuntime } from './workbuddy/runtime.js';
import { normalizeEngine, type Engine } from './engine.js';
import type { ProtocolEvent } from './protocol/types.js';
import { restartPlan, spawnRestart } from './restart.js';

const config = loadOrCreateConfig();

// 启动自证:入口文件的真实所在目录。入口是相对路径(src/index.ts)+ 错误 cwd 时,
// 会静默加载另一棵树的旧代码,而命令行里的 tsx 路径还可能被 junction 伪装成
// "看起来对"的那棵(踩过两次)。这行 + /api/health 的 sourceDir 让真相一眼可见。
const SOURCE_DIR = path.dirname(fileURLToPath(import.meta.url));
const STARTED_AT = new Date().toISOString();
console.log(`[codex-flutter-server] source: ${SOURCE_DIR}`);
console.log(`[codex-flutter-server] cwd: ${process.cwd()} (pid ${process.pid})`);

const db = openDb(path.join(config.dataDir, 'codex-flutter.db'));
const staleRuns = failStaleRuns(db);
if (staleRuns > 0) console.log(`[codex-flutter-server] marked ${staleRuns} stale run(s) as interrupted`);
const registry = new RunRegistry();
const backgrounds = new BackgroundRegistry();
// runtime 按会话引擎二选一;map 值带 engine,命中异引擎实例(理论不该发生,
 // engine 创建时定死)就关掉重建,绝不拿 Codex runtime 跑 OpenCode 会话或反之。
type AnyRuntime = {
  send(text: string, images?: string[], imagePaths?: string[]): Promise<void>;
  abort(): Promise<void>;
  shutdown(graceMs?: number): Promise<boolean>;
  update(cfg: Record<string, unknown>): void;
  setPermissionModeLive(mode: string): Promise<void>;
  setModelLive(model: string): Promise<void>;
  pendingPermissions(): { requestId: string; toolName: string; input: unknown }[];
  answerPermission(requestId: string, decision: { allow: boolean; updatedInput?: unknown; message?: string; rememberTool?: boolean }): void;
  askUser(questions: unknown, signal?: AbortSignal): Promise<{ answered: boolean; answers: Record<string, unknown>; message?: string; reason?: string }>;
  currentProviderSessionId(): string | null;
};
const runtimes = new Map<string, { engine: Engine; runtime: AnyRuntime }>();
const runtimeOf = (sessionId: string): AnyRuntime | undefined => runtimes.get(sessionId)?.runtime;

// runtimeFor 与 PATCH 回调共用的"会话配置现算":DB 现值 + codex-routes 热读。
// 返回 null = 会话不存在。
const refreshCfg = (sessionId: string, opts?: { model?: string | null; permissionMode?: string; thinking?: string }) => {
  const session = db.prepare('SELECT * FROM sessions WHERE id=?').get(sessionId) as
    | { cwd: string | null; provider_session_id: string | null; fork_from: string | null; model: string | null; permission_mode: string; engine?: string }
    | undefined;
  if (!session) return null;
  const engine = normalizeEngine(session.engine);
  const modelId = opts?.model ?? session.model ?? 'default';
  // 路由表现读(不缓存启动快照):运行中改 codex-routes.json,聊天路由与 /api/models 立即一致。
  // codex-routes 只对 Codex 有意义;OpenCode 模型是 provider/model 原样透传。
  const route = engine === 'codex'
    ? resolveCodexRoute(loadCodexRoutes(config.routesPath), modelId) : null;
  const cfg = {
    model: modelId === 'default' ? null : modelId,
    routeOptions: route,
    // cwd/provider 现算:PATCH 改目录、项目重命名迁移后,已建 runtime 跟着走,
    // 不能还钉在旧目录/旧线程上跑(改错工程的风险)
    cwd: session.cwd || (engine === 'claude' || engine === 'workbuddy' ? config.projectsRoot : process.cwd()),
    providerSessionId: session.provider_session_id ?? undefined,
    // 旧库/旧客户端的 acceptEdits/auto 归一成 default
    permissionMode: normalizePermissionMode(opts?.permissionMode ?? session.permission_mode) ?? 'default',
    // 思考等级 = Codex reasoning effort;OpenCode 不广告 efforts,忽略该选项
    thinkingLevel: (engine === 'opencode' || engine === 'workbuddy') ? undefined : opts?.thinking,
  };
  return {
    session, cfg, engine,
    // 复制会话:无独立 provider id 且记了 fork_from → 首轮前拷 rollout 分叉
    resumeId: session.provider_session_id ?? session.fork_from ?? null,
    fork: !session.provider_session_id && !!session.fork_from,
  };
};

const app = await buildApp({
  token: config.token,
  db,
  routesPath: config.routesPath,
  claudeRoutesPath: config.claudeRoutesPath,
  publicDir: config.publicDir,
  webDir: config.webDir,
  projectsRoot: config.projectsRoot,
  dataDir: config.dataDir,
  sourceDir: SOURCE_DIR,
  startedAt: STARTED_AT,
  // 健康检查里的"在跑会话数":原来只声明没接线,恒为 0(排查状态问题时会被误导)
  runningCount: () => [...runtimes.keys()].filter((id) => registry.isRunning(id)).length,
  // 会话列表的"运行中"徽章数据源
  isRunning: (sessionId) => registry.isRunning(sessionId),
  backgrounds: (sessionId) => backgrounds.list(sessionId),
  // "待确认"徽章数据源:在跑且 runtime 手里有等审批的请求
  isAwaiting: (sessionId) => {
    const runtime = runtimeOf(sessionId);
    return registry.isRunning(sessionId) && (runtime?.pendingPermissions().length ?? 0) > 0;
  },
  // 会话被删:中止还在跑的 runtime 并清 registry,防幽灵事件继续给已删会话发号落库
  onSessionDeleted(sessionId) {
    const runtime = runtimeOf(sessionId);
    if (runtime) {
      runtimes.delete(sessionId);
      void runtime.shutdown().catch(() => {});
    }
    registry.forget(sessionId);
    gateway.notify({ kind: 'sessions_dirty', sessionId }); // 各端列表同步删掉这一行
  },
  // 项目重命名:该项目下会话 cwd 已迁移,逐个刷新 runtime(cwd/provider 现算)
  // 并广播列表变更;没有会话也广播一嗓子(项目名本身变了)
  onProjectRenamed(sessionIds) {
    for (const sessionId of sessionIds) {
      const runtime = runtimeOf(sessionId);
      const ctx = refreshCfg(sessionId);
      if (runtime && ctx) {
        const { thinkingLevel: _keep, ...cfg } = ctx.cfg;
        runtime.update(cfg);
      }
      gateway.notify({ kind: 'sessions_dirty', sessionId });
    }
    if (sessionIds.length === 0) gateway.notify({ kind: 'sessions_dirty', sessionId: null });
  },
  // REST 持久化后的列表失效通知与运行时是否存在无关。
  onSessionsChanged: () => { gateway.notify({ kind: 'sessions_dirty' }); },
  onSessionPatched(sessionId, patch) {
    const runtime = runtimeOf(sessionId);
    if (runtime && (patch.model !== undefined || patch.permissionMode !== undefined || patch.cwd !== undefined)) {
      const ctx = refreshCfg(sessionId);
      if (ctx) {
        const { thinkingLevel: _keep, ...cfg } = ctx.cfg;
        runtime.update(cfg);
      }
      if (patch.permissionMode !== undefined) void runtime.setPermissionModeLive(patch.permissionMode);
      if (patch.model !== undefined) void runtime.setModelLive(patch.model);
    }
    gateway.notify({ kind: 'sessions_dirty', sessionId });
  },
  // app 点「重启服务器」:拉起脱离进程树的新实例,再走优雅停机退出。
  // gateway 还没建(声明在后面),所以重启动作走闭包引用,调用时已初始化。
  onRestart: () => { void restartSelf(); },
  // 定时任务「立即运行」:复用 gateway 的程序化触发(与到点触发同一条管线)
  triggerSession: (sessionId, prompt) => gateway.triggerSession(sessionId, prompt),
  // 手机桥 AskUserQuestion:转给在跑的 runtime 弹问询卡
  askUser: async (sessionId, questions, signal) => {
    const runtime = runtimeOf(sessionId);
    if (!runtime) return { answered: false, answers: {}, reason: '会话不在运行' };
    return runtime.askUser(questions, signal);
  },
}); // buildApp 内部已挂 REST

const gateway = attachWsGateway(app.server, {
  db,
  token: config.token,
  registry,
  backgrounds,
  runtimeFor(sessionId, opts) {
    const ctx = refreshCfg(sessionId, opts);
    if (!ctx) throw new Error(`session not found: ${sessionId}`);
    const existing = runtimes.get(sessionId);
    if (existing && existing.engine === ctx.engine) {
      existing.runtime.update(ctx.cfg);
      return existing.runtime;
    }
    if (existing) {
      // 异引擎残留实例:关掉重建,不复用
      runtimes.delete(sessionId);
      void existing.runtime.shutdown().catch(() => {});
    }
    const emit = (event: ProtocolEvent) => registry.push(sessionId, event);
    const runtime: AnyRuntime = ctx.engine === 'workbuddy'
      ? new WorkBuddyRuntime({
        cwd: ctx.cfg.cwd,
        model: ctx.cfg.model,
        permissionMode: ctx.cfg.permissionMode,
        providerSessionId: ctx.session.provider_session_id,
        approvalTimeoutMs: config.approvalTimeoutMs,
        emit,
      })
      : ctx.engine === 'claude'
      ? new ClaudeRuntime({
        appSessionId: sessionId,
        cwd: ctx.cfg.cwd,
        model: ctx.cfg.model,
        permissionMode: ctx.cfg.permissionMode,
        thinkingLevel: ctx.cfg.thinkingLevel,
        providerSessionId: ctx.resumeId,
        forkSession: ctx.fork,
        routesPath: config.claudeRoutesPath,
        approvalTimeoutMs: config.approvalTimeoutMs,
        emit,
      })
      : ctx.engine === 'opencode'
      ? new OpenCodeRuntime({
        appSessionId: sessionId,
        forkSession: ctx.fork,
        model: ctx.cfg.model,
        permissionMode: ctx.cfg.permissionMode,
        providerSessionId: ctx.resumeId,
        cwd: ctx.session.cwd || process.cwd(),
        approvalTimeoutMs: config.approvalTimeoutMs,
        imageDir: tmpImageDir(config.dataDir),
        emit,
      })
      : new SessionRuntime({
        appSessionId: sessionId,
        forkSession: ctx.fork,
        ...ctx.cfg,
        // 构造时 provider 用 resumeId(含 fork 起点),cwd 与 cfg 同值;
        // 后续 update() 只在 DB 有真实 provider 时才切换,不冲掉 fork 起点
        providerSessionId: ctx.resumeId,
        cwd: ctx.session.cwd || process.cwd(),
        approvalTimeoutMs: config.approvalTimeoutMs,
        imageDir: tmpImageDir(config.dataDir),
        // 手机桥 MCP 回调本机服务(定时任务 / 问询卡);走回环地址,令牌同 App。
        // 桥是 Codex 专属,OpenCode runtime 不挂(也不声称能调)。
        bridge: { url: `http://127.0.0.1:${config.port}`, token: config.token },
        // 计划获批:会话权限模式落库切回 default,各端列表/聊天页跟着刷新
        onPermissionModeChange: (mode) => {
          updateSession(db, sessionId, { permissionMode: mode });
          gateway.notify({ kind: 'sessions_dirty', sessionId });
        },
        emit,
      });
    runtimes.set(sessionId, { engine: ctx.engine, runtime });
    return runtime;
  },
});

console.log(`[codex-flutter-server] listening on http://0.0.0.0:${config.port}`);
await app.listen({ port: config.port, host: '0.0.0.0' });

// cron 调度器:到点任务自动触发对应会话(程序化 chat.send 同管线)
const cronScheduler = startCronScheduler(db, (sessionId, prompt) =>
  gateway.triggerSession(sessionId, prompt),
);

// 本机会话导入在 listen 之后异步跑:不让手机连上来干等(会话多时全量解析要一会儿)。
void (async () => {
  try {
    const sum = importLocalSessions(db);
    if (sum.imported > 0) {
      console.log(`[codex-flutter-server] imported ${sum.imported} local sessions (${sum.skipped} skipped)`);
      gateway.notify({ kind: 'sessions_dirty' });
    }
  } catch (error) {
    console.warn('[codex-flutter-server] local session import failed:', error instanceof Error ? error.message : error);
  }
})();

// 优雅停机:中断在跑的回合,给落库/finishRun 一点宽限再退,别靠 failStaleRuns 兜底。
let shuttingDown = false;
const shutdown = (signal: string) => {
  if (shuttingDown) return;
  shuttingDown = true;
  cronScheduler.stop(); // 停调度器必须在停机路径上:曾误放模块顶层,30s 定时任务启动即被停、永不自动触发
  const live = [...runtimes.entries()].filter(([id]) => registry.isRunning(id));
  console.log(`[codex-flutter-server] ${signal}: aborting ${live.length} running session(s)...`);
  // 等子进程真正回收再退(runtime.shutdown:abort→等落定→强裁),别直接 exit
  // 把 codex 子进程孤儿化;总宽限封顶,回收不了也如实记日志后退出
  // (SDK 不暴露子进程 pid,本层无法 SIGKILL)。
  const deadline = setTimeout(() => process.exit(0), 8000);
  deadline.unref();
  void Promise.all(live.map(([, entry]) => entry.runtime.shutdown(2500).catch(() => false)))
    .then((results) => {
      const stuck = results.filter((ok) => !ok).length;
      if (stuck > 0) console.warn(`[codex-flutter-server] shutdown: ${stuck} engine child process(es) did not settle in grace period`);
    })
    .finally(() => process.exit(0));
};

// 自我重启(app 端「重启服务器」):拉起**脱离当前进程树**的新实例,再优雅退出。
// 顺序很讲究:先让 REST 应答发出去 → abort 在跑回合并等落库 → 关 HTTP 释放端口
// → 才 spawn 新实例(否则新旧抢端口)→ 退出。新实例启动要 2~3 秒(tsx 编译),
// 那会儿端口已经空了。
let restarting = false;
async function restartSelf(): Promise<void> {
  if (restarting || shuttingDown) return;
  restarting = true;
  const plan = restartPlan({
    execPath: process.execPath,
    argv: process.argv, // 复现当前启动方式(tsx 加载器 + src/index.ts)
    cwd: process.cwd(),
    logFile: path.join(config.dataDir, 'server.out.log'),
  });
  console.log(`[codex-flutter-server] restart requested: ${plan.cmd} ${plan.args.join(' ')} (cwd=${plan.cwd})`);
  const live = [...runtimes.entries()].filter(([id]) => registry.isRunning(id));
  if (live.length) console.log(`[codex-flutter-server] restart: aborting ${live.length} running session(s)...`);
  // 等子进程回收再拉新实例(宽限 1.5s:重启不该让用户干等;回收不了记日志继续,
  // 新实例的线程写锁协调会处理残留锁)
  const settled = await Promise.all(live.map(([, entry]) => entry.runtime.shutdown(750).catch(() => false)));
  const stuck = settled.filter((ok) => !ok).length;
  if (stuck > 0) console.warn(`[codex-flutter-server] restart: ${stuck} engine child process(es) did not settle in grace period`);
  try {
    await app.close(); // 释放监听端口,让新实例能绑上
  } catch (error) {
    console.warn('[codex-flutter-server] restart: close failed (continuing):', error instanceof Error ? error.message : error);
  }
  try {
    const pid = spawnRestart(plan);
    console.log(`[codex-flutter-server] restart: new instance spawned (pid=${pid}), exiting.`);
  } catch (error) {
    console.error('[codex-flutter-server] restart: spawn failed, staying alive:', error instanceof Error ? error.message : error);
    restarting = false; // 拉不起来就别死,留着旧进程继续服务
    return;
  }
  setTimeout(() => process.exit(0), 300).unref();
}
process.on('SIGINT', () => shutdown('SIGINT'));
process.on('SIGTERM', () => shutdown('SIGTERM'));
