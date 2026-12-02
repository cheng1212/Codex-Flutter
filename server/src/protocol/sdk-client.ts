import { randomBytes, randomUUID } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { Codex } from '@openai/codex-sdk';
import type { Input, ThreadEvent, ThreadOptions, ModelReasoningEffort } from '@openai/codex-sdk';
import type { ProtocolEvent } from './types.js';
import { sanitizeCliError } from './cli-error-sanitize.js';
import { CodexTurnMapper, usageDelta, type UsageDelta } from './codex-transform.js';
import {
  findRolloutPath, fileSize, readLinesFrom, lastTokenInfo, countRequests, hasCompaction,
  findDenials, findPatches, pickPatchFor, patchFiles, forkRollout, looksDenied, generatedImagesFromLines, type TokenTotals, type Denial,
} from './rollout.js';
import {
  modePlan, mergeConfig, bridgeMcpConfig, userMcpServerNames, hardenCodexSpawnEnv, reconcileThreadLock,
  codexPathOverride, PLAN_PREFIX, PLAN_APPROVED_PROMPT, ESCALATED_PROMPT, COMPACT_PROMPT, planFeedbackPrompt,
  type CodexRouteOptions,
} from './codex-options.js';

type AnyRecord = Record<string, unknown>;

// ------------------------------------------------------------------ SDK 抽象(测试注入假件)

export type ThreadLike = {
  readonly id: string | null;
  runStreamed(input: Input, turnOptions?: { signal?: AbortSignal }): Promise<{ events: AsyncGenerator<ThreadEvent> }>;
};
export type CodexLike = {
  startThread(options?: ThreadOptions): ThreadLike;
  resumeThread(id: string, options?: ThreadOptions): ThreadLike;
};
export type CodexFactory = (options: { config?: AnyRecord; env?: Record<string, string>; codexPathOverride?: string }) => CodexLike;

const defaultFactory: CodexFactory = (options) => new Codex(options as ConstructorParameters<typeof Codex>[0]) as unknown as CodexLike;

export type PermissionDecision = { allow: boolean; message?: string; updatedInput?: unknown; rememberTool?: boolean };

type PendingEntry = {
  resolve: (d: PermissionDecision | null) => void;
  toolName: string;
  input: unknown;
};

/** 「提权重试」审批卡的工具名(App 卡片标题/「本会话总是允许 X」直接显示它)。 */
export const ESCALATE_TOOL = '放开沙箱';
/** 计划模式回合末的「批准计划」卡(沿用 Claude Code 的工具名,App 已有交互语义:不超时)。 */
export const PLAN_TOOL = 'ExitPlanMode';
export const ASK_TOOL = 'AskUserQuestion';

// 这些审批在等用户交互,超时无意义 → 一直等
const INTERACTIVE_TOOLS = new Set([ASK_TOOL, PLAN_TOOL]);

/**
 * resume 目标的 rollout 已不在磁盘(会话被删/清理过)。实测 codex-cli 0.146.1 原文:
 * "thread/resume failed: no rollout found for thread id <id> (code -32600)"。
 * 不当终态错误甩给用户,而是降级:丢掉旧 thread id 原地重开,同一条消息不丢。
 */
export function isLostConversationError(message: string): boolean {
  return /no rollout found for thread id|no conversation found|thread not found/i.test(message);
}

/** 线程被别的 Codex 实例(桌面版 app-server)占着写锁。 */
export function isThreadLockError(message: string): boolean {
  return /thread storage conflict|thread-writer-lock/i.test(message);
}

/** 看门狗"忙碌续期"上限:每次续期间隔 = approvalTimeoutMs,默认 10min × 6 = 1 小时。 */
const BUSY_REARM_LIMIT = 6;

/** 手动压缩指令(App 的「压缩上下文」按钮发的就是它)。 */
const COMPACT_COMMAND = '/compact';

const EFFORTS = new Set(['minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra', 'none']);

/** App 的「思考等级」→ codex model_reasoning_effort;'on'/未设置/未知值 = 不注入(模型默认)。 */
export function effortOf(level: string | null | undefined): ModelReasoningEffort | undefined {
  if (!level || level === 'on' || level === 'default') return undefined;
  if (level === 'off') return 'minimal';
  return EFFORTS.has(level) ? (level as ModelReasoningEffort) : undefined;
}

export type RuntimeOptions = {
  appSessionId: string;
  providerSessionId?: string | null;
  cwd: string;
  /** 会话选的模型 id(路由模型由 routeOptions.model 改写成上游名);null/undefined = CLI 默认 */
  model?: string | null;
  routeOptions?: CodexRouteOptions | null;
  permissionMode?: string;
  /** 思考等级 = reasoning effort(low/medium/high/xhigh…;on/未设 = 模型默认) */
  thinkingLevel?: string;
  emit: (event: ProtocolEvent) => void;
  codexFactory?: CodexFactory;
  approvalTimeoutMs?: number;
  abortForceDelayMs?: number;
  /** 复制会话:providerSessionId 是分叉起点,首轮前拷一份 rollout 得到独立新线程 */
  forkSession?: boolean;
  /** 手机发来的图片落盘目录(codex 只收本地图片路径) */
  imageDir?: string;
  /** 手机桥 MCP(定时任务/问询卡回调本服务):不传则不挂 */
  bridge?: { url: string; token: string } | null;
  /** 计划获批后会话权限模式切回 default(落库 + 广播),由 index 注入 */
  onPermissionModeChange?: (mode: string) => void;
  /** rollout 根目录(测试注入) */
  sessionsRoot?: string;
};

type PhaseResult = {
  ok: boolean;
  aborted: boolean;
  finalText: string;
  denials: Denial[];
  /** 本阶段的 thread 结束时的累计 token(下一阶段算增量的基线) */
  totals: TokenTotals | null;
};

type SendAgg = {
  started: number;
  usage: UsageDelta;
  requests: number;
  contextTokens: number;
  contextWindow: number;
  anyUsage: boolean;
};

/**
 * 单会话运行时:包装 @openai/codex-sdk,把 ThreadEvent 翻译成 ProtocolEvent。
 * 对外 API 与 Claude-Flutter 的 SessionRuntime 一致(gateway / index 不用分支)。
 *
 * 一次 send = 一个「回合」,可能含多个 codex exec 阶段(提权重试 / 计划获批执行 / 计划修改),
 * 但对 App 只发**一个** complete;usage 按阶段累加,每阶段结束更新一次。
 */
export class SessionRuntime {
  private readonly factory: CodexFactory;
  private turnChain: Promise<void> = Promise.resolve();
  private pending = new Map<string, PendingEntry>();
  /** 「本会话总是允许」记住的审批卡(目前只有提权卡有意义):内存态,重启/删会话即清 */
  private sessionAllowed = new Set<string>();
  private providerSessionId: string | null;
  private forkPending: boolean;
  private aborted = false;
  private abortController: AbortController | null = null;
  private turnGen = 0;
  private forceTurnFinish: (() => void) | null = null;
  /** 当前阶段底层事件生成器的落定承诺:强裁后回合先收尾,但生成器(≈codex
   *  子进程)可能还没死;下一轮必须等它落定,不能与僵尸进程并发写同一线程。 */
  private phaseTask: Promise<void> | null = null;
  /** 当前阶段的事件生成器:强裁时显式 return(),触发 SDK 的 finally 杀子进程 */
  private activeEvents: AsyncGenerator<ThreadEvent> | null = null;
  private openTools = 0;
  /** 上一次看到的线程累计 token(增量基线);null = 下一阶段开工前从 rollout 现读 */
  private lastTotals: TokenTotals | null = null;

  constructor(private opts: RuntimeOptions) {
    this.factory = opts.codexFactory ?? defaultFactory;
    this.providerSessionId = opts.providerSessionId ?? null;
    this.forkPending = opts.forkSession === true;
  }

  currentProviderSessionId(): string | null {
    return this.providerSessionId;
  }

  /** 发一条消息;等本回合终态(成功/错误/中止)返回。images = base64 data URI(可选),
   *  imagePaths = 已落盘的图片绝对路径(REST 分块上传的产物,走 local_image)。 */
  send(text: string, images?: string[], imagePaths?: string[]): Promise<void> {
    const run = this.turnChain.then(async () => {
      // 写锁不提前释放:上一阶段被强裁后生成器/子进程可能还活着,
      // 等它真正落定再开新回合(fail-closed:宁可排队,不与僵尸并发写线程)
      let task = this.phaseTask;
      while (task) {
        await task.catch(() => {});
        if (this.phaseTask === task) break;
        task = this.phaseTask;
      }
      return this.runTurnExclusive(text, images, imagePaths);
    });
    this.turnChain = run.catch(() => {});
    return run;
  }

  pendingPermissions(): { requestId: string; toolName: string; input: unknown }[] {
    return [...this.pending.entries()].map(([requestId, p]) => ({ requestId, toolName: p.toolName, input: p.input }));
  }

  /** 中止当前回合:杀掉 codex 子进程,拒掉在等的审批;进程僵死时延时强裁。
   *  abort 信号经 SDK spawn(signal) 给子进程发 SIGTERM;SDK 不暴露子进程 pid,
   *  本层无法再升级 SIGKILL——强裁时另行 return() 生成器触发 SDK finally 的
   *  child.kill(),且下一轮被 phaseTask 门挡住,不会与未死进程并发。 */
  async abort(): Promise<void> {
    this.aborted = true;
    for (const p of this.pending.values()) p.resolve({ allow: false, message: 'aborted' });
    this.pending.clear();
    try {
      this.abortController?.abort();
    } catch {
      // 已结束
    }
    const force = this.forceTurnFinish;
    if (force) setTimeout(force, this.opts.abortForceDelayMs ?? 6000).unref?.();
  }

  /**
   * 停机/重启前回收:中止回合并等底层生成器(子进程)真正落定;
   * 宽限内没落定则强裁+return 生成器再等一轮宽限。返回是否已落定——
   * false 表示子进程可能还活着(SDK 无 pid 可 SIGKILL,只能如实上报)。
   */
  async shutdown(graceMs = 2500): Promise<boolean> {
    await this.abort();
    const settled = async (ms: number): Promise<boolean> => {
      const task = this.phaseTask;
      if (!task) return true;
      let timer: NodeJS.Timeout | undefined;
      const timeout = new Promise<false>((r) => { timer = setTimeout(() => r(false), ms); });
      const done = task.then(() => true, () => true);
      const ok = await Promise.race([done, timeout]);
      if (timer) clearTimeout(timer);
      return ok;
    };
    if (await settled(graceMs)) return true;
    this.forceTurnFinish?.();
    return settled(graceMs);
  }

  answerPermission(requestId: string, decision: PermissionDecision): void {
    const entry = this.pending.get(requestId);
    if (!entry) return;
    this.pending.delete(requestId);
    // 「本会话总是允许」只对提权卡有意义:计划批准/问询卡勾了 rememberTool
    // 也不能被记住,否则后续计划会被自动批准、问询被自动跳过。
    if (decision.allow && decision.rememberTool && entry.toolName === ESCALATE_TOOL) {
      this.sessionAllowed.add(entry.toolName);
    }
    entry.resolve(decision);
  }

  /** 会话级配置热更新:只影响后续阶段(codex exec 每阶段一个新进程,下一阶段起即生效)。
   *  cwd/providerSessionId 也在此列:PATCH 改目录、项目重命名迁移 cwd 后,
   *  已建 runtime 不能还钉在旧目录/旧线程上跑。 */
  update(cfg: { model?: string | null; routeOptions?: CodexRouteOptions | null; permissionMode?: string; thinkingLevel?: string | null; cwd?: string; providerSessionId?: string | null }): void {
    // 不带 thinkingLevel 键(PATCH 改模式/模型)= 保持当前推理强度;带键(chat.send)才覆盖,
    // undefined/null = 回到模型默认。Codex 每阶段新起进程都现读 opts,PATCH 若清掉它,
    // 同一回合后续阶段(提权重试/计划获批执行)会悄悄丢掉用户选的强度。
    const thinkingLevel = 'thinkingLevel' in cfg ? (cfg.thinkingLevel ?? undefined) : this.opts.thinkingLevel;
    const { providerSessionId, ...rest } = cfg;
    this.opts = { ...this.opts, ...rest, thinkingLevel };
    // provider 只在显式给了非空新值时切换(PATCH providerSessionId/DB 现值):
    // fork 待分叉时 opts 里是源线程 id,不能被空值冲掉分叉起点
    if (providerSessionId && providerSessionId !== this.providerSessionId) {
      this.providerSessionId = providerSessionId;
      this.lastTotals = null; // 换线程:用量增量基线作废,下阶段从 rollout 现读
    }
  }

  /** Codex 进程启动后不能改沙箱;新模式下一阶段/下一轮生效(opts 已由 update 改好)。 */
  async setPermissionModeLive(_mode: string): Promise<void> {}

  async setModelLive(_model: string): Promise<void> {}

  /**
   * 手机桥 AskUserQuestion:在 App 上弹问询卡并等作答(MCP 工具调用期间阻塞)。
   * 回合已中止 → 立即返回未作答。
   */
  async askUser(questions: unknown, signal?: AbortSignal): Promise<{ answered: boolean; answers: Record<string, unknown>; message?: string; reason?: string }> {
    if (this.aborted) return { answered: false, answers: {}, reason: '回合已中止' };
    const d = await this.requestPermission(ASK_TOOL, { questions }, signal);
    if (!d) return { answered: false, answers: {}, reason: '超时' };
    if (!d.allow) return { answered: false, answers: {}, reason: d.message || '用户跳过', message: d.message };
    const answers = ((d.updatedInput as AnyRecord | undefined)?.answers ?? {}) as Record<string, unknown>;
    return { answered: true, answers, message: d.message };
  }

  // ---------------------------------------------------------------- 审批

  /**
   * 弹审批卡并等应答。signal 中止(手机桥的 HTTP 请求断了:codex 被杀/MCP 工具超时)或
   * 审批超时 → 收卡(广播 permission_resolved,各端收起)并按「未作答」返回 null。
   */
  private requestPermission(toolName: string, input: unknown, signal?: AbortSignal): Promise<PermissionDecision | null> {
    // 纵深防御:自动批准只认提权卡,计划/问询卡永远等用户当场应答
    if (toolName === ESCALATE_TOOL && this.sessionAllowed.has(toolName)) return Promise.resolve({ allow: true });
    if (signal?.aborted) return Promise.resolve(null);
    const requestId = randomUUID();
    this.opts.emit({ kind: 'permission_request', requestId, toolName, input });
    return new Promise<PermissionDecision | null>((resolve) => {
      let timer: NodeJS.Timeout | null = null;
      const onAbort = () => withdraw();
      const cleanup = () => {
        if (timer) clearTimeout(timer);
        signal?.removeEventListener('abort', onAbort);
      };
      // 没人应答就撤卡:App 上的卡不撤会一直挂着,点了也无人接收
      const withdraw = () => {
        if (!this.pending.has(requestId)) return;
        this.pending.delete(requestId);
        cleanup();
        this.opts.emit({ kind: 'permission_resolved', requestId });
        resolve(null);
      };
      if (!INTERACTIVE_TOOLS.has(toolName)) {
        timer = setTimeout(withdraw, this.opts.approvalTimeoutMs ?? 10 * 60 * 1000);
      }
      signal?.addEventListener('abort', onAbort, { once: true });
      this.pending.set(requestId, {
        resolve: (d) => {
          cleanup();
          resolve(d);
        },
        toolName,
        input,
      });
    });
  }

  // ---------------------------------------------------------------- 回合编排

  private emitStamped(event: ProtocolEvent): void {
    // 手机端气泡显示时间用:发射时刻即内容产生时刻(近似)
    if (['text', 'thinking', 'tool_use', 'tool_result', 'error'].includes(event.kind)) {
      (event as { createdAt?: string }).createdAt = new Date().toISOString();
    }
    this.opts.emit(event);
  }

  private async runTurnExclusive(text: string, images?: string[], imagePaths?: string[]): Promise<void> {
    this.aborted = false;
    // 丢失线程降级标记只在本回合内有效:上一轮若在「标记后、重开前」被中止,残留的 true
    // 会让下一轮任何失败都被误判成丢线程,把好好的 thread id 扔掉另起新对话
    this.retryLost = false;
    const agg: SendAgg = {
      started: Date.now(),
      usage: { inputTokens: 0, outputTokens: 0, cacheReadInputTokens: 0, cacheCreationInputTokens: 0 },
      requests: 0,
      contextTokens: 0,
      contextWindow: 0,
      anyUsage: false,
    };
    let exitCode = 1;
    try {
      // 复制会话:首轮前把源 rollout 拷成独立新线程(SDK 没有 forkSession)
      if (this.forkPending && this.providerSessionId) {
        this.forkPending = false;
        const forked = forkRollout(this.providerSessionId, this.opts.sessionsRoot);
        if (forked) {
          this.providerSessionId = forked;
          this.lastTotals = null;
          this.opts.emit({ kind: 'session_created', providerSessionId: forked });
        } else {
          this.providerSessionId = null;
          this.opts.emit({ kind: 'error', content: '源会话的 Codex 转录找不到了,副本只能另起新对话(已复制的聊天记录不受影响)。' });
        }
      }

      const compact = text.trim() === COMPACT_COMMAND;
      let mode = this.opts.permissionMode;
      let escalated = this.sessionAllowed.has(ESCALATE_TOOL);
      let plan = modePlan(mode, escalated);
      let prompt = compact ? COMPACT_PROMPT : (plan.plan ? PLAN_PREFIX + text : text);
      let phaseImages = compact ? [] : (images ?? []);
      let phaseImagePaths = compact ? [] : (imagePaths ?? []);
      let planRounds = 0;

      for (;;) {
        let result = await this.runPhase(prompt, phaseImages, phaseImagePaths, plan, agg, compact);
        if (!result.ok && !result.aborted && this.retryLost) {
          // resume 的旧线程在磁盘上已消失:丢掉旧 id 原地重开,同一条消息不丢
          this.retryLost = false;
          this.providerSessionId = null;
          this.lastTotals = null;
          this.opts.emit({
            kind: 'error',
            content: '原对话记录在磁盘上已丢失(可能被清理或删除过),已自动另起新对话继续;聊天记录里已有的消息不受影响。',
          });
          result = await this.runPhase(prompt, phaseImages, phaseImagePaths, plan, agg, compact);
        }
        phaseImages = [];
        phaseImagePaths = [];
        if (result.aborted || this.aborted) {
          exitCode = 1;
          this.emitUsage(agg);
          this.opts.emit({ kind: 'complete', exitCode: 1, aborted: true });
          return;
        }
        if (!result.ok) {
          exitCode = 1;
          break;
        }
        exitCode = 0;
        if (compact) break;

        // 计划模式:回合末弹「批准计划」卡
        if (plan.plan && result.finalText.trim() && planRounds < 5) {
          planRounds += 1;
          const d = await this.requestPermission(PLAN_TOOL, { plan: result.finalText });
          if (this.aborted) break;
          if (d?.allow) {
            mode = 'default';
            this.opts = { ...this.opts, permissionMode: mode };
            this.opts.onPermissionModeChange?.(mode);
            plan = modePlan(mode, escalated);
            prompt = PLAN_APPROVED_PROMPT + (d.message ? `\n用户补充:${d.message}` : '');
            continue;
          }
          if (d && d.message && d.message !== 'aborted') {
            prompt = planFeedbackPrompt(d.message);
            continue;
          }
          break;
        }

        // 被沙箱/审批拦了:弹「提权重试」卡
        if (plan.escalate && result.denials.length > 0) {
          const d = await this.requestPermission(ESCALATE_TOOL, {
            说明: 'Codex 在沙箱里自动运行,下面的操作被拦截了。允许后将以完全访问权限(可写工作区外、可联网、MCP 自动批准)重试一轮。',
            被拦截: result.denials.slice(0, 5).map((x) => ({ 工具: x.tool, 内容: x.input.slice(0, 300), 原因: x.detail.slice(0, 300) })),
          });
          if (this.aborted) break;
          if (d?.allow) {
            escalated = true;
            plan = modePlan(mode, true);
            prompt = ESCALATED_PROMPT + (d.message ? `\n用户补充:${d.message}` : '');
            continue;
          }
          break;
        }
        break;
      }
      this.emitUsage(agg);
      this.opts.emit({ kind: 'complete', exitCode, aborted: this.aborted });
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      this.opts.emit({ kind: 'error', content: sanitizeCliError(message) });
      this.opts.emit({ kind: 'complete', exitCode: 1, aborted: this.aborted });
    } finally {
      this.abortController = null;
    }
  }

  private retryLost = false;

  private emitUsage(agg: SendAgg): void {
    if (!agg.anyUsage) return;
    this.opts.emit({
      kind: 'usage',
      inputTokens: agg.usage.inputTokens,
      outputTokens: agg.usage.outputTokens,
      cacheReadInputTokens: agg.usage.cacheReadInputTokens,
      cacheCreationInputTokens: agg.usage.cacheCreationInputTokens,
      // Codex 不回报费用(订阅/按量都不给):记 0,用量页按 token 统计
      totalCostUsd: 0,
      durationMs: Date.now() - agg.started,
      numTurns: agg.requests,
      contextWindow: agg.contextWindow,
      maxOutputTokens: 0,
      ...(agg.contextTokens > 0 ? { contextTokens: agg.contextTokens } : {}),
    });
  }

  private buildCodex(plan: ReturnType<typeof modePlan>, compact: boolean): CodexLike {
    const route = this.opts.routeOptions ?? null;
    let config: AnyRecord = { ...(route?.config ?? {}) };
    const mcp: AnyRecord = {};
    if (this.opts.bridge) Object.assign(mcp, bridgeMcpConfig({ ...this.opts.bridge, sessionId: this.opts.appSessionId }));
    if (plan.approveAllMcp) {
      for (const name of userMcpServerNames()) mcp[name] = { default_tools_approval_mode: 'approve' };
    }
    if (Object.keys(mcp).length) config = mergeConfig(config, { mcp_servers: mcp });
    // 手动压缩:把自动压缩阈值压到 1,codex 会在本轮请求前先做一次压缩(实测会落 context_compacted)
    if (compact) config.model_auto_compact_token_limit = 1;
    const options: { config?: AnyRecord; env?: Record<string, string>; codexPathOverride?: string } = {};
    if (Object.keys(config).length) options.config = config;
    if (route?.env) {
      // SDK 的 env 是**替换**而非叠加 process.env:必须显式合并,否则子进程丢 PATH/代理
      const base: Record<string, string> = {};
      for (const [k, v] of Object.entries(process.env)) if (v !== undefined) base[k] = v;
      options.env = { ...base, ...route.env };
    }
    const override = codexPathOverride();
    if (override) options.codexPathOverride = override;
    return this.factory(options);
  }

  /** 手机图片(data URI)→ 本地文件 → local_image 输入。坏图丢弃,不拖垮整轮。
   *  imagePaths = 已落盘图片的绝对路径(REST 分块上传产物):扩展名白名单
   *  png|jpeg|gif|webp + 文件必须存在才拼 local_image;与 data URI 不同时用。
   *  注意:30 张图一次进 thread.runStreamed 是否被 SDK/模型接受尚未真机验证,
   *  若报错再按每轮最多 10 张拆轮(预案,不默认做)。 */
  private buildInput(prompt: string, images: string[], imagePaths: string[] = []): Input {
    // 空文字 + 有附件:绝不把空 prompt 交给 CLI(stdin 读不到 prompt 会报
    // "No prompt provided via stdin")。App 端 _send() 已补默认指令,这里是纵深防御。
    const effectivePrompt =
      prompt.trim() === '' && (images.length > 0 || imagePaths.length > 0)
        ? '请查看我上传的图片，并确认你能打开它们。'
        : prompt;
    if (!images.length && !imagePaths.length) return effectivePrompt;
    const items: Exclude<Input, string> = [{ type: 'text', text: effectivePrompt }];
    for (const p of imagePaths) {
      const ext = path.extname(p).toLowerCase().replace('.', '');
      if (!['png', 'jpg', 'jpeg', 'gif', 'webp'].includes(ext)) continue;
      try {
        if (!fs.statSync(p).isFile()) continue;
      } catch {
        continue;
      }
      items.push({ type: 'local_image', path: p });
    }
    if (!images.length) return items.length > 1 ? items : effectivePrompt;
    const dir = this.opts.imageDir;
    if (!dir) return items.length > 1 ? items : effectivePrompt;
    fs.mkdirSync(dir, { recursive: true });
    for (const uri of images) {
      const m = /^data:image\/(png|jpeg|gif|webp);base64,([A-Za-z0-9+/=]+)$/.exec(uri.trim());
      if (!m) continue;
      const file = path.join(dir, `${Date.now()}-${randomBytes(4).toString('hex')}.${m[1] === 'jpeg' ? 'jpg' : m[1]}`);
      try {
        fs.writeFileSync(file, Buffer.from(m[2], 'base64'));
        items.push({ type: 'local_image', path: file });
      } catch {
        // 写盘失败:这张图跳过
      }
    }
    return items.length > 1 ? items : effectivePrompt;
  }

  /** 跑一个 codex exec 阶段;不发 complete(由 runTurnExclusive 统一收尾)。 */
  private runPhase(prompt: string, images: string[], imagePaths: string[], plan: ReturnType<typeof modePlan>, agg: SendAgg, compact: boolean): Promise<PhaseResult> {
    hardenCodexSpawnEnv();
    const gen = ++this.turnGen;
    const controller = new AbortController();
    this.abortController = controller;
    const sessionsRoot = this.opts.sessionsRoot;
    const resumeId = this.providerSessionId;

    // 增量基线:上一阶段末的线程累计;服务重启后首轮从 rollout 现读
    let rolloutPath = resumeId ? findRolloutPath(resumeId, sessionsRoot) : null;
    const baseFile = rolloutPath;
    const startOffset = fileSize(rolloutPath);
    const before = resumeId && rolloutPath ? lastTokenInfo(readLinesFrom(rolloutPath, Math.max(0, startOffset - 512 * 1024))) : null;
    if (resumeId && !this.lastTotals) this.lastTotals = before?.total ?? null;
    const prevTotals = resumeId ? this.lastTotals : null;
    const preContext = before?.last?.input_tokens ?? agg.contextTokens;
    // 本阶段新增的 rollout 行:同一文件从开工时的偏移读;新线程(开工时还没文件)从头读
    const phaseLines = () => readLinesFrom(rolloutPath, rolloutPath && rolloutPath === baseFile ? startOffset : 0);

    const mapper = new CodexTurnMapper({
      idPrefix: randomBytes(3).toString('hex'),
      patchLookup: (paths) => pickPatchFor(findPatches(phaseLines()), paths),
    });

    return new Promise<PhaseResult>((resolvePhase) => {
      let done = false;
      let stallTimer: NodeJS.Timeout | null = null;
      const finish = (r: PhaseResult) => {
        if (done) return;
        done = true;
        if (stallTimer) clearTimeout(stallTimer);
        if (this.forceTurnFinish === forceFinish) this.forceTurnFinish = null;
        resolvePhase(r);
      };
      const forceFinish = () => {
        if (done || this.turnGen !== gen) return;
        // 强裁不只是替回合收尾:再 abort 一次(SIGTERM)+ return 生成器
        // (触发 SDK finally 的 child.kill()),尽量把子进程真正回收;
        // 生成器若仍不落定,phaseTask 门会挡住下一轮,不与僵尸并发。
        try { controller.abort(); } catch { /* 已结束 */ }
        const events = this.activeEvents;
        if (events) void events.return(undefined as never).catch(() => {});
        finish({ ok: false, aborted: true, finalText: '', denials: [], totals: null });
      };
      this.forceTurnFinish = forceFinish;

      // 静默看门狗:approvalTimeoutMs 内没有任何事件且不在等审批 → 若有在跑的工具(长构建)续期,
      // 连续 BUSY_REARM_LIMIT 个周期仍无输出才判卡死并中断。
      const stallMs = this.opts.approvalTimeoutMs ?? 10 * 60 * 1000;
      let busyRears = 0;
      const armStall = () => {
        if (stallTimer) clearTimeout(stallTimer);
        stallTimer = setTimeout(() => {
          if (done) return;
          if (this.pending.size > 0) { armStall(); return; }
          if (mapper.openToolCount() > 0 && busyRears < BUSY_REARM_LIMIT) {
            busyRears += 1;
            armStall();
            return;
          }
          this.opts.emit({
            kind: 'error',
            content: `回合超过 ${Math.round((stallMs * (1 + Math.min(busyRears, BUSY_REARM_LIMIT))) / 60000)} 分钟没有任何输出,已自动中断;请重发`,
          });
          void this.abort();
        }, stallMs);
        stallTimer.unref?.();
      };
      armStall();

      const task = (async () => {
        let lastCtxEmit = 0;
        try {
          if (resumeId) {
            const lock = reconcileThreadLock(resumeId);
            if (lock === 'held' || lock === 'unknown') {
              this.emitStamped({
                kind: 'error',
                content: lock === 'held'
                  ? `Codex 线程 ${resumeId} 正被电脑端的 Codex 占用;请先在电脑上结束该会话再重试。`
                  : `无法确认 Codex 线程 ${resumeId} 的锁归属,为安全起见暂不接管;请先在电脑上结束该会话再重试。`,
              });
              finish({ ok: false, aborted: false, finalText: '', denials: [], totals: null });
              return;
            }
          }
          const codex = this.buildCodex(plan, compact);
          const threadOptions: ThreadOptions = {
            workingDirectory: this.opts.cwd,
            skipGitRepoCheck: true,
            sandboxMode: plan.sandboxMode,
            // exec 没有交互审批通道:固定 never,越界由沙箱拦、手机提权卡兜底(见 codex-options.modePlan)
            approvalPolicy: 'never',
          };
          const model = this.opts.routeOptions?.model ?? this.opts.model ?? undefined;
          if (model) threadOptions.model = model;
          const effort = effortOf(this.opts.thinkingLevel);
          if (effort) threadOptions.modelReasoningEffort = effort;
          const thread = resumeId ? codex.resumeThread(resumeId, threadOptions) : codex.startThread(threadOptions);
          const streamed = await thread.runStreamed(this.buildInput(prompt, images, imagePaths), { signal: controller.signal });
          this.activeEvents = streamed.events;

          for await (const ev of streamed.events) {
            // 中止后强裁(forceFinish)已替本阶段收尾:僵住的进程迟到的事件不能再串进下一回合;
            // break 会触发 SDK 生成器的 finally,顺手把子进程杀掉
            if (done) break;
            armStall();
            busyRears = 0;
            if (ev.type === 'thread.started') {
              const id = ev.thread_id;
              if (id && id !== this.providerSessionId) {
                this.providerSessionId = id;
                this.lastTotals = null;
                this.opts.emit({ kind: 'session_created', providerSessionId: id });
              }
              if (!rolloutPath) rolloutPath = findRolloutPath(id, sessionsRoot);
              continue;
            }
            for (const out of mapper.map(ev)) {
              if (out.kind === 'error' && isLostConversationError(out.content) && resumeId && !this.retryLost) {
                this.retryLost = true;
                continue;
              }
              this.emitStamped(out);
            }
            // 回复途中的实时上下文占用:工具完成时顺手读一次 rollout 尾巴(≥3s 节流)
            if (ev.type === 'item.completed' && Date.now() - lastCtxEmit > 3000) {
              lastCtxEmit = Date.now();
              if (!rolloutPath && this.providerSessionId) rolloutPath = findRolloutPath(this.providerSessionId, sessionsRoot);
              const info = lastTokenInfo(readLinesFrom(rolloutPath, Math.max(0, fileSize(rolloutPath) - 64 * 1024)));
              const ctx = info?.last?.input_tokens ?? 0;
              if (ctx > 0) {
                agg.contextTokens = ctx;
                this.opts.emit({ kind: 'context_usage', contextTokens: ctx });
              }
            }
          }
          if (this.aborted || controller.signal.aborted) {
            finish({ ok: false, aborted: true, finalText: mapper.finalText, denials: [], totals: null });
            return;
          }
          // ---- 阶段收尾:用量增量、上下文、压缩、拦截(rollout 是权威)
          if (!rolloutPath && this.providerSessionId) rolloutPath = findRolloutPath(this.providerSessionId, sessionsRoot);
          const lines = phaseLines();
          // 生成图片补发:exec item 没带 result(或压根没出 item)时,rollout 的
          // image_generation_call/end 是权威;mapper 已实时发过的按 id/尾段去重。
          // 图片行 base64 可达 MB 级,单独放宽读取上限,别被 phaseLines 的 8MB 截断。
          const imageLines = readLinesFrom(
            rolloutPath,
            rolloutPath && rolloutPath === baseFile ? startOffset : 0,
            64 * 1024 * 1024,
          );
          for (const img of generatedImagesFromLines(imageLines)) {
            if (mapper.generatedImageIds.has(img.id) || mapper.generatedImageKeys.has(img.dataUri.slice(-64))) continue;
            this.emitStamped({ kind: 'text', role: 'assistant', content: '', images: [img.dataUri] });
          }
          const info = lastTokenInfo(lines);
          let totals: TokenTotals | null = null;
          if (mapper.usage) {
            totals = {
              input_tokens: mapper.usage.input_tokens,
              cached_input_tokens: mapper.usage.cached_input_tokens,
              cache_write_input_tokens: mapper.usage.cache_write_input_tokens ?? 0,
              output_tokens: mapper.usage.output_tokens,
              reasoning_output_tokens: mapper.usage.reasoning_output_tokens,
            };
            const d = usageDelta(totals, prevTotals);
            agg.usage.inputTokens += d.inputTokens;
            agg.usage.outputTokens += d.outputTokens;
            agg.usage.cacheReadInputTokens += d.cacheReadInputTokens;
            agg.usage.cacheCreationInputTokens += d.cacheCreationInputTokens;
            agg.anyUsage = true;
            this.lastTotals = totals;
          }
          agg.requests += countRequests(lines) || (mapper.usage ? 1 : 0);
          if (info?.last?.input_tokens) agg.contextTokens = info.last.input_tokens;
          if (info?.contextWindow) agg.contextWindow = info.contextWindow;
          if (hasCompaction(lines)) {
            this.opts.emit({
              kind: 'context_compacted',
              trigger: compact ? 'manual' : 'auto',
              preTokens: preContext,
              postTokens: info?.last?.input_tokens ?? 0,
            });
          }
          if (mapper.failed || (!mapper.usage && mapper.failureMessage)) {
            if (this.retryLost) {
              finish({ ok: false, aborted: false, finalText: '', denials: [], totals });
              return;
            }
            finish({ ok: false, aborted: false, finalText: mapper.finalText, denials: [], totals });
            return;
          }
          const network = plan.sandboxMode === 'workspace-write';
          const denials = findDenials(lines, { network });
          for (const msg of mapper.deniedOutputs) {
            if (looksDenied(msg) && !denials.some((x) => x.detail === msg)) denials.push({ tool: 'mcp', input: '', detail: msg });
          }
          // 被拦却没出 SDK item 的调用(实测:沙箱拒掉的 apply_patch、秒退的越界命令)补成卡片,
          // 否则手机上只看到「放开沙箱」卡却找不到对应的操作
          denials.forEach((d, i) => {
            const toolId = `denied-${gen}-${i}`;
            if (/^(exec_command|shell_command|shell|local_shell)$/.test(d.tool) && !mapper.commands.has(d.input)) {
              this.emitStamped({ kind: 'tool_use', toolId, toolName: 'Bash', toolInput: { command: d.input } });
              this.emitStamped({ kind: 'tool_result', toolId, content: d.detail, isError: true });
            } else if (d.tool === 'apply_patch') {
              const files = patchFiles(d.input);
              if (files.length && files.every((f) => [...mapper.patchedPaths].some((p) => p.endsWith(f.path)))) return;
              const summary = files.map((f) => `${f.kind === 'add' ? 'A' : f.kind === 'delete' ? 'D' : 'M'} ${f.path}`).join('\n');
              this.emitStamped({ kind: 'tool_use', toolId, toolName: 'apply_patch', toolInput: { file_path: summary, changes: files } });
              this.emitStamped({ kind: 'tool_result', toolId, content: d.detail, isError: true });
            }
          });
          finish({ ok: true, aborted: false, finalText: mapper.finalText, denials, totals });
        } catch (error) {
          if (this.aborted || controller.signal.aborted) {
            finish({ ok: false, aborted: true, finalText: mapper.finalText, denials: [], totals: null });
            return;
          }
          const message = error instanceof Error ? error.message : String(error);
          // 原文落服务端日志:给用户的文案会被净化/截短(过长的 stderr 会换成通用提示)
          console.warn(`[codex-flutter-server] codex exec failed (session ${this.opts.appSessionId.slice(0, 8)}):`, message.slice(0, 4000));
          if (isLostConversationError(message) && resumeId && !this.retryLost) {
            this.retryLost = true;
            finish({ ok: false, aborted: false, finalText: '', denials: [], totals: null });
            return;
          }
          // 重复:turn.failed 已经报过同一原因时不再追加 "Codex Exec exited…" 的二次报错
          if (!mapper.failed) {
            const friendly = isThreadLockError(message)
              ? 'Codex 线程正被另一个 Codex 实例(多半是电脑端桌面版)占用;请先在电脑上结束该会话再重试。'
              : sanitizeCliError(message.replace(/^Codex Exec exited with [^:]*:\s*/, '').trim() || message);
            this.emitStamped({ kind: 'error', content: friendly });
          }
          finish({ ok: false, aborted: false, finalText: mapper.finalText, denials: [], totals: null });
        } finally {
          if (this.activeEvents && this.turnGen === gen) this.activeEvents = null;
        }
      })();
      this.phaseTask = task.then(() => {}, () => {});
      void task.catch(() => {}); // 落定状态由 phaseTask 表达,不留未处理拒绝
    });
  }
}
