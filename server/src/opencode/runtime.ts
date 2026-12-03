// OpenCode 运行时:每轮起一个 `opencode run --format json` 子进程,
// prompt 走 stdin(Windows 长度/引用安全),NDJSON 事件映射成既有 ProtocolEvent。
// 与 Codex SessionRuntime 同一内部接口(send/abort/update/set*Live/
// pendingPermissions/answerPermission/askUser/shutdown/currentProviderSessionId),
// index 按 session.engine 选 runtime,App/gateway 不分支。
//
// 权限语义(四个模式,无假审批卡):default/dontAsk = build agent 不自动批准
// (非交互 run 里 permission ask 会被 OpenCode 拒绝,工具错误如实上屏);
// plan = plan agent; bypassPermissions = build + 探测到的自动批准 flag
// (--auto 优先,旧版 --dangerously-skip-permissions),探测不到就整轮报错,
// 绝不悄悄降级成不 bypass 还声称完全访问。显式 deny 规则始终生效。
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import type { ProtocolEvent } from '../protocol/types.js';
import { sanitizeCliError } from '../protocol/cli-error-sanitize.js';
import { normalizePermissionMode } from '../protocol/codex-options.js';
import {
  buildOpenCodeSpawnPlan, defaultCaptureRunner, defaultOpenCodeSpawner,
  describeOpenCodeSpawnError, isValidOpenCodeModel, isValidOpenCodeSessionId,
  killOpenCodeChildTree, resolveOpenCodeBin,
  type OpenCodeCaptureRunner, type OpenCodeChild, type OpenCodeSpawner,
  type ResolvedOpenCodeBin,
} from './cli.js';

type AnyRecord = Record<string, unknown>;

const rec = (v: unknown): AnyRecord => (v && typeof v === 'object' && !Array.isArray(v) ? v as AnyRecord : {});
const str = (v: unknown): string => (typeof v === 'string' ? v : '');
const num = (v: unknown): number => (typeof v === 'number' && Number.isFinite(v) ? v : 0);

export type OpenCodePermissionPlan = { agent: 'build' | 'plan'; autoApprove: boolean };

export function openCodePermissionPlan(mode: string | null | undefined): OpenCodePermissionPlan {
  switch (normalizePermissionMode(mode) ?? 'default') {
    case 'plan': return { agent: 'plan', autoApprove: false };
    case 'bypassPermissions': return { agent: 'build', autoApprove: true };
    default: return { agent: 'build', autoApprove: false };
  }
}

/** help 文本里探测自动批准 flag:--auto 优先,旧版 --dangerously-skip-permissions。 */
export function detectAutoApproveFlag(helpText: string): '--auto' | '--dangerously-skip-permissions' | null {
  if (/(^|[\s,])--auto(?=[\s,=]|$)/m.test(helpText)) return '--auto';
  if (/(^|[\s,])--dangerously-skip-permissions(?=[\s,=]|$)/m.test(helpText)) {
    return '--dangerously-skip-permissions';
  }
  return null;
}

export function helpSupportsFork(helpText: string): boolean {
  return /(^|[\s,])--fork(?=[\s,=]|$)/m.test(helpText);
}

/** resume 目标已不存在的明确信号(只认带 session 的说法,模型不存在不算)。 */
export function isOpenCodeSessionNotFound(message: string): boolean {
  return /session[^\n]{0,60}(not found|does not exist|doesn't exist|unknown|invalid)/i.test(message)
    || /(not found|unknown|invalid)[^\n]{0,40}session/i.test(message)
    || /no session (found|with id)/i.test(message);
}

// ---------------------------------------------------------------- NDJSON 映射

const TOOL_NAME_MAP: Record<string, string> = {
  bash: 'Bash',
  todowrite: 'update_plan',
  task: 'Task',
  question: 'AskUserQuestion',
  read: 'Read',
  grep: 'Grep',
  glob: 'Glob',
  webfetch: 'WebFetch',
  websearch: 'WebSearch',
  apply_patch: 'apply_patch',
  patch: 'apply_patch',
};

function mapToolInput(tool: string, rawInput: unknown): unknown {
  const input: AnyRecord = rawInput && typeof rawInput === 'object' && !Array.isArray(rawInput)
    ? { ...(rawInput as AnyRecord) }
    : { input: rawInput ?? {} };
  if (tool === 'bash') {
    return { ...input, command: str(input.command) || str(input.cmd) };
  }
  if (tool === 'todowrite') {
    const todos = Array.isArray(input.todos) ? input.todos : [];
    const plan = todos.map((t) => {
      const todo = rec(t);
      const status = str(todo.status);
      return {
        step: str(todo.content) || str(todo.step) || str(todo.text),
        status: status === 'completed' ? 'completed'
          : status === 'in_progress' ? 'in_progress' : 'pending',
      };
    });
    return { ...input, plan };
  }
  if (tool === 'task') {
    return {
      ...input,
      description: str(input.description) || str(input.prompt) || '子代理',
      subagent_type: str(input.subagent_type) || str(input.subagentType) || 'OpenCode',
    };
  }
  // 文件类工具统一补 file_path 别名(App 卡片认这个键),原键保留
  const filePath = str(input.filePath) || str(input.file_path) || str(input.path);
  if (filePath && !input.file_path) input.file_path = filePath;
  return input;
}

function outputText(value: unknown): string {
  if (typeof value === 'string') return value;
  if (value === null || value === undefined) return '';
  try { return JSON.stringify(value, null, 2); } catch { return String(value); }
}

function errorText(value: unknown): string {
  if (typeof value === 'string') return value;
  const r = rec(value);
  const data = rec(r.data);
  return str(data.message) || str(r.message) || str(r.name) || outputText(value);
}

export type OpenCodeUsageAgg = {
  inputTokens: number; outputTokens: number;
  cacheReadInputTokens: number; cacheCreationInputTokens: number;
  costUsd: number; steps: number; contextTokens: number;
};

/**
 * 一轮的 NDJSON → ProtocolEvent 映射器(有状态:part 去重、工具配对、用量聚合)。
 * text/reasoning 先以 delta 流式预览,part 收尾(下一类事件/step_finish/回合末 flush)
 * 时发整段落库——同一 part 累计重发只补 delta,不产生重复气泡。
 */
export class OpenCodeTurnMapper {
  /** 本轮第一个 provider session id(后续不同 id 多半是子代理,不劫持 resume 目标) */
  sessionId: string | null = null;
  sawText = false;
  sawTool = false;
  sawReasoning = false;
  failed = false;
  readonly errors: string[] = [];
  readonly usage: OpenCodeUsageAgg = {
    inputTokens: 0, outputTokens: 0, cacheReadInputTokens: 0,
    cacheCreationInputTokens: 0, costUsd: 0, steps: 0, contextTokens: 0,
  };
  finalText = '';

  private pendingText: { id: string; text: string } | null = null;
  private pendingThinking: { id: string; text: string } | null = null;
  private readonly seenText = new Map<string, string>();
  private readonly seenThinking = new Map<string, string>();
  private readonly toolInputs = new Map<string, string>();
  private readonly toolDone = new Set<string>();
  private readonly toolOutputs = new Map<string, string>();
  private anonSeq = 0;

  constructor(private opts: { idPrefix?: string } = {}) {}

  get sawUseful(): boolean {
    return this.sawText || this.sawTool;
  }

  private tid(callId: string): string {
    return `${this.opts.idPrefix ?? 'oc'}:${callId}`;
  }

  /** 把攒着的 text/thinking 整段发出(回合末/中止/出错前调用,保住部分回复)。 */
  flushPending(): ProtocolEvent[] {
    const out: ProtocolEvent[] = [];
    if (this.pendingThinking?.text.trim()) {
      out.push({ kind: 'thinking', content: this.pendingThinking.text });
    }
    this.pendingThinking = null;
    if (this.pendingText?.text.trim()) {
      this.finalText = this.pendingText.text;
      out.push({ kind: 'text', role: 'assistant', content: this.pendingText.text });
    }
    this.pendingText = null;
    return out;
  }

  /** 回合结束时仍没结果的工具卡补 tool_result,别让卡片永远转圈。 */
  flushOpenTools(fallback: string, isError: boolean): ProtocolEvent[] {
    const out: ProtocolEvent[] = [];
    for (const toolId of this.toolInputs.keys()) {
      if (this.toolDone.has(toolId)) continue;
      this.toolDone.add(toolId);
      const prior = this.toolOutputs.get(toolId) ?? '';
      out.push({ kind: 'tool_result', toolId, content: prior || fallback, isError: prior ? false : isError });
    }
    return out;
  }

  usageEvent(durationMs: number): ProtocolEvent | null {
    if (this.usage.steps === 0) return null;
    return {
      kind: 'usage',
      inputTokens: this.usage.inputTokens,
      outputTokens: this.usage.outputTokens,
      cacheReadInputTokens: this.usage.cacheReadInputTokens,
      cacheCreationInputTokens: this.usage.cacheCreationInputTokens,
      totalCostUsd: this.usage.costUsd,
      durationMs,
      numTurns: this.usage.steps,
      contextWindow: 0, // OpenCode 事件不给窗口大小,不编造
      maxOutputTokens: 0,
      ...(this.usage.contextTokens > 0 ? { contextTokens: this.usage.contextTokens } : {}),
    };
  }

  map(raw: unknown): ProtocolEvent[] {
    const ev = rec(raw);
    const out: ProtocolEvent[] = [];
    const sid = str(ev.sessionID) || str(ev.sessionId) || str(ev.session_id);
    if (sid && !this.sessionId) {
      this.sessionId = sid;
      out.push({ kind: 'session_created', providerSessionId: sid });
    }
    const part = rec(ev.part);
    const type = str(ev.type) || str(part.type);

    if (type === 'error' || part.type === 'error') {
      out.push(...this.flushPending());
      const message = errorText(ev.error ?? part.error ?? ev.message ?? part.message) || 'OpenCode 返回了未知错误';
      out.push(...this.pushError(message));
      return out;
    }

    switch (type) {
      case 'step_start':
        return out;
      case 'step_finish': {
        out.push(...this.flushPending());
        const tokens = rec(part.tokens);
        const cache = rec(tokens.cache);
        const input = num(tokens.input);
        const cacheRead = num(cache.read);
        const cacheWrite = num(cache.write);
        this.usage.inputTokens += input;
        // reasoning 单列字段:并入 output 计总量(与会话累计 token 口径一致)
        this.usage.outputTokens += num(tokens.output) + num(tokens.reasoning);
        this.usage.cacheReadInputTokens += cacheRead;
        this.usage.cacheCreationInputTokens += cacheWrite;
        this.usage.costUsd += num(part.cost);
        this.usage.steps += 1;
        const ctx = input + cacheRead + cacheWrite;
        if (ctx > 0) this.usage.contextTokens = ctx;
        if (str(part.reason) === 'error') {
          const message = errorText(part.error) || 'OpenCode 本步执行失败';
          out.push(...this.pushError(message));
        }
        return out;
      }
      case 'text':
        return [...out, ...this.onTextLike(part, 'text')];
      case 'reasoning':
        return [...out, ...this.onTextLike(part, 'thinking')];
      case 'tool_use':
      case 'tool':
        out.push(...this.flushPending());
        return [...out, ...this.onTool(part)];
      default:
        // 未知事件类型不静默吞成错误:忽略(新版 CLI 加事件不该打崩回合)
        return out;
    }
  }

  private pushError(message: string): ProtocolEvent[] {
    const clean = sanitizeCliError(message.trim()) || 'OpenCode 返回了未知错误';
    this.failed = true;
    if (this.errors.includes(clean)) return [];
    this.errors.push(clean);
    return [{ kind: 'error', content: clean }];
  }

  private onTextLike(part: AnyRecord, kind: 'text' | 'thinking'): ProtocolEvent[] {
    if (part.ignored === true) return [];
    const text = str(part.text);
    if (!text) return [];
    const id = str(part.id) || `anon-${kind}-${++this.anonSeq}`;
    const seen = kind === 'text' ? this.seenText : this.seenThinking;
    const prev = seen.get(id) ?? '';
    if (text === prev) return []; // 同 part 原样重发:去重
    seen.set(id, text);
    if (kind === 'text') this.sawText = true;
    else this.sawReasoning = true;

    const out: ProtocolEvent[] = [];
    // 换了 part / 换了种类:先把上一段整段落库,顺序不乱
    const other = kind === 'text' ? this.pendingThinking : this.pendingText;
    if (other) out.push(...this.flushPending());
    const pending = kind === 'text' ? this.pendingText : this.pendingThinking;
    if (pending && pending.id !== id) out.push(...this.flushPending());

    const delta = prev && text.startsWith(prev) ? text.slice(prev.length) : (prev ? '' : text);
    if (kind === 'text') this.pendingText = { id, text };
    else this.pendingThinking = { id, text };
    if (delta) {
      out.push(kind === 'text'
        ? { kind: 'stream_delta', content: delta }
        : { kind: 'thinking_delta', content: delta });
    }
    return out;
  }

  private onTool(part: AnyRecord): ProtocolEvent[] {
    const tool = str(part.tool) || 'tool';
    const callId = str(part.callID) || str(part.callId) || str(part.id) || `anon-tool-${++this.anonSeq}`;
    const toolId = this.tid(callId);
    const state = rec(part.state);
    const status = str(state.status);
    const toolName = TOOL_NAME_MAP[tool] ?? tool;
    const toolInput = mapToolInput(tool, state.input);
    this.sawTool = true;

    const out: ProtocolEvent[] = [];
    const inputJson = (() => { try { return JSON.stringify(toolInput); } catch { return ''; } })();
    if (!this.toolDone.has(toolId) && this.toolInputs.get(toolId) !== inputJson) {
      this.toolInputs.set(toolId, inputJson);
      out.push({ kind: 'tool_use', toolId, toolName, toolInput });
    } else if (!this.toolInputs.has(toolId)) {
      this.toolInputs.set(toolId, inputJson);
    }
    const output = outputText(state.output);
    if (output) this.toolOutputs.set(toolId, output);
    if ((status === 'completed' || status === 'error') && !this.toolDone.has(toolId)) {
      this.toolDone.add(toolId);
      const isError = status === 'error';
      const content = isError
        ? (errorText(state.error) || output || '工具执行失败')
        : output;
      out.push({ kind: 'tool_result', toolId, content, isError });
    }
    return out;
  }
}

// ---------------------------------------------------------------- 运行时

export type OpenCodeRuntimeOptions = {
  appSessionId: string;
  providerSessionId?: string | null;
  cwd: string;
  /** provider/model;null/undefined/'default' = 不传 --model,用 OpenCode 配置 */
  model?: string | null;
  permissionMode?: string;
  /** 思考等级对 OpenCode 不生效(不广告 efforts),仅为接口对齐保留 */
  thinkingLevel?: string;
  emit: (event: ProtocolEvent) => void;
  /** providerSessionId 是 fork 起点:首轮带 --session <源> --fork 分叉 */
  forkSession?: boolean;
  imageDir?: string;
  approvalTimeoutMs?: number;
  /** 静默看门狗:这么久无任何输出判卡死并杀进程(默认 approvalTimeoutMs 或 10 分钟) */
  stallTimeoutMs?: number;
  abortForceDelayMs?: number;
  // 测试注入
  spawner?: OpenCodeSpawner;
  captureRunner?: OpenCodeCaptureRunner;
  resolver?: () => ResolvedOpenCodeBin;
  platform?: NodeJS.Platform;
  killTree?: (child: OpenCodeChild) => void;
};

type AttemptOutcome = {
  ok: boolean;
  aborted: boolean;
  exitCode: number;
  mapper: OpenCodeTurnMapper;
  /** 明确的 session-not-found 且无任何有用事件:可安全 fresh 重试 */
  retryableNotFound: boolean;
};

const TAIL_MAX = 8000;
const LINE_MAX = 5 * 1024 * 1024;

function appendTail(tail: string, chunk: string): string {
  const next = tail + chunk;
  return next.length > TAIL_MAX ? next.slice(-TAIL_MAX) : next;
}

function cleanTail(tail: string): string {
  return tail.replace(/\x1b\[[0-9;]*m/g, '').replace(/[\0-\x08\x0b\x0c\x0e-\x1f\x7f]/g, '').trim();
}

// help 能力缓存:按 captureRunner 身份分桶(测试假件互不污染),正结果缓存 5 分钟
type HelpCaps = { autoFlag: '--auto' | '--dangerously-skip-permissions' | null; fork: boolean; at: number };
const helpCache = new WeakMap<OpenCodeCaptureRunner, HelpCaps>();
const HELP_CACHE_MS = 5 * 60_000;

export class OpenCodeRuntime {
  private turnChain: Promise<void> = Promise.resolve();
  private childSettled: Promise<void> | null = null;
  private activeChild: OpenCodeChild | null = null;
  private providerSessionId: string | null;
  private forkPending: boolean;
  private aborted = false;
  private turnActive = false;
  private forceAttemptFinish: (() => void) | null = null;

  constructor(private opts: OpenCodeRuntimeOptions) {
    this.providerSessionId = opts.providerSessionId ?? null;
    this.forkPending = opts.forkSession === true && !!this.providerSessionId;
  }

  currentProviderSessionId(): string | null {
    return this.providerSessionId;
  }

  send(text: string, images?: string[], imagePaths?: string[]): Promise<void> {
    const run = this.turnChain.then(async () => {
      // 上一轮子进程没真正落定前不开新轮:不与僵尸进程并发写同一 provider 会话
      let settled = this.childSettled;
      while (settled) {
        await settled.catch(() => {});
        if (this.childSettled === settled) break;
        settled = this.childSettled;
      }
      return this.runTurn(text, images, imagePaths);
    });
    this.turnChain = run.catch(() => {});
    return run;
  }

  async abort(): Promise<void> {
    if (!this.turnActive) return;
    this.aborted = true;
    const child = this.activeChild;
    if (child) this.kill(child);
    const force = this.forceAttemptFinish;
    if (force) setTimeout(force, this.opts.abortForceDelayMs ?? 6000).unref?.();
  }

  async shutdown(graceMs = 2500): Promise<boolean> {
    await this.abort();
    const settled = this.childSettled;
    if (!settled) return true;
    let timer: NodeJS.Timeout | undefined;
    const timeout = new Promise<false>((r) => { timer = setTimeout(() => r(false), graceMs); });
    const done = settled.then(() => true, () => true);
    const ok = await Promise.race([done, timeout]);
    if (timer) clearTimeout(timer);
    if (ok) return true;
    this.forceAttemptFinish?.();
    return Promise.race([
      settled.then(() => true, () => true),
      new Promise<false>((r) => setTimeout(() => r(false), graceMs)),
    ]);
  }

  pendingPermissions(): { requestId: string; toolName: string; input: unknown }[] {
    return []; // 无交互审批:ask 在非交互 run 里被拒,不伪造审批卡
  }

  answerPermission(_requestId: string, _decision: unknown): void {}

  async askUser(
    _questions: unknown, _signal?: AbortSignal,
  ): Promise<{ answered: boolean; answers: Record<string, unknown>; message?: string; reason?: string }> {
    return { answered: false, answers: {}, reason: 'OpenCode 不支持手机桥问询卡(桥 MCP 是 Codex 专属)' };
  }

  update(cfg: {
    model?: string | null; permissionMode?: string; thinkingLevel?: string | null;
    cwd?: string; providerSessionId?: string | null; forkSession?: boolean;
    routeOptions?: unknown;
  }): void {
    const { providerSessionId, forkSession, routeOptions: _route, ...rest } = cfg;
    const thinkingLevel = 'thinkingLevel' in cfg
      ? (cfg.thinkingLevel ?? undefined) : this.opts.thinkingLevel;
    this.opts = { ...this.opts, ...rest, thinkingLevel };
    if (forkSession !== undefined) this.forkPending = forkSession && !!this.providerSessionId;
    // provider 只在给了非空新值时切换:fork 待分叉时不能被空值冲掉起点
    if (providerSessionId && providerSessionId !== this.providerSessionId) {
      this.providerSessionId = providerSessionId;
      this.forkPending = false;
    }
  }

  async setPermissionModeLive(mode: string): Promise<void> {
    this.opts = { ...this.opts, permissionMode: mode };
  }

  async setModelLive(model: string): Promise<void> {
    this.opts = { ...this.opts, model };
  }

  // ---------------------------------------------------------------- 内部

  private kill(child: OpenCodeChild): void {
    if (this.opts.killTree) this.opts.killTree(child);
    else killOpenCodeChildTree(child, { platform: this.opts.platform });
  }

  private emitStamped(event: ProtocolEvent): void {
    if (['text', 'thinking', 'tool_use', 'tool_result', 'error'].includes(event.kind)) {
      (event as { createdAt?: string }).createdAt = new Date().toISOString();
    }
    this.opts.emit(event);
  }

  private async helpCaps(): Promise<HelpCaps> {
    const runner = this.opts.captureRunner ?? defaultCaptureRunner;
    const cached = helpCache.get(runner);
    if (cached && Date.now() - cached.at < HELP_CACHE_MS
      && (cached.autoFlag !== null || cached.fork)) {
      return cached;
    }
    const r = await runner(['run', '--help'], { cwd: this.opts.cwd, timeoutMs: 5000 });
    const text = `${r.stdout}\n${r.stderr}`;
    const caps: HelpCaps = {
      autoFlag: detectAutoApproveFlag(text),
      fork: helpSupportsFork(text),
      at: Date.now(),
    };
    // 只缓存探到能力的结果:探不到多半是旧版/未装,装好后下轮立刻能重试
    if (caps.autoFlag !== null || caps.fork) helpCache.set(runner, caps);
    return caps;
  }

  /** 图片附件 → --file 路径清单;任一附件不可用整轮报错,不静默丢图。 */
  private collectFiles(images: string[], imagePaths: string[]): string[] {
    const files: string[] = [];
    for (const p of imagePaths) {
      const ext = path.extname(p).toLowerCase().replace('.', '');
      if (!['png', 'jpg', 'jpeg', 'gif', 'webp'].includes(ext)) {
        throw new Error(`图片附件格式不支持:${path.basename(p)}(仅 png/jpg/gif/webp)`);
      }
      let ok = false;
      try { ok = fs.statSync(p).isFile(); } catch { ok = false; }
      if (!ok) throw new Error(`图片附件不存在或不可读:${p}`);
      files.push(p);
    }
    if (images.length) {
      const dir = this.opts.imageDir;
      if (!dir) throw new Error('服务端未配置图片落盘目录,无法把图片传给 OpenCode');
      fs.mkdirSync(dir, { recursive: true });
      for (const uri of images) {
        const m = /^data:image\/(png|jpeg|gif|webp);base64,([A-Za-z0-9+/=]+)$/.exec(uri.trim());
        if (!m) throw new Error('图片数据格式不支持(仅 png/jpeg/gif/webp 的 data URI)');
        const file = path.join(dir, `${Date.now()}-${randomBytes(4).toString('hex')}.${m[1] === 'jpeg' ? 'jpg' : m[1]}`);
        fs.writeFileSync(file, Buffer.from(m[2], 'base64'));
        files.push(file);
      }
    }
    return files;
  }

  private async runTurn(text: string, images?: string[], imagePaths?: string[]): Promise<void> {
    this.aborted = false;
    this.turnActive = true;
    const started = Date.now();
    let completeEmitted = false;
    let usageEmitted = false;
    const emitUsageOnce = (mapper: OpenCodeTurnMapper | null) => {
      if (usageEmitted || !mapper) return;
      const ev = mapper.usageEvent(Date.now() - started);
      if (ev) {
        usageEmitted = true;
        this.opts.emit(ev);
      }
    };
    const emitCompleteOnce = (exitCode: number, aborted: boolean) => {
      if (completeEmitted) return;
      completeEmitted = true;
      this.opts.emit({ kind: 'complete', exitCode, aborted });
    };

    try {
      const prompt = text.trim() === '' && ((images?.length ?? 0) > 0 || (imagePaths?.length ?? 0) > 0)
        ? '请查看我上传的图片，并确认你能打开它们。'
        : text;
      let files: string[];
      try {
        files = this.collectFiles(images ?? [], imagePaths ?? []);
      } catch (e) {
        this.emitStamped({ kind: 'error', content: e instanceof Error ? e.message : String(e) });
        emitCompleteOnce(1, false);
        return;
      }

      let outcome = await this.attempt(prompt, files, {
        resumeId: this.providerSessionId,
        fork: this.forkPending,
      });

      if (!outcome.ok && !outcome.aborted && outcome.retryableNotFound && !this.aborted) {
        // resume/fork 目标已不存在且本轮无任何有用事件(无副作用):fresh 重试一次,
        // 并如实告诉用户上下文已另起。已有 text/tool 时绝不重试,防重复副作用。
        this.providerSessionId = null;
        this.forkPending = false;
        this.emitStamped({
          kind: 'error',
          content: '原 OpenCode 会话在电脑上找不到了(可能已被删除),已自动另起新会话继续;聊天记录里已有的消息不受影响。',
        });
        outcome = await this.attempt(prompt, files, { resumeId: null, fork: false });
      }

      emitUsageOnce(outcome.mapper);
      emitCompleteOnce(outcome.aborted ? 1 : outcome.exitCode, outcome.aborted || this.aborted);
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      console.warn(`[codex-flutter-server] opencode turn failed (session ${this.opts.appSessionId.slice(0, 8)}):`, message.slice(0, 2000));
      if (!this.aborted) this.emitStamped({ kind: 'error', content: sanitizeCliError(message) });
      emitCompleteOnce(1, this.aborted);
    } finally {
      this.turnActive = false;
      this.activeChild = null;
      this.forceAttemptFinish = null;
    }
  }

  private async attempt(
    prompt: string,
    files: string[],
    target: { resumeId: string | null; fork: boolean },
  ): Promise<AttemptOutcome> {
    const mapper = new OpenCodeTurnMapper({ idPrefix: randomBytes(3).toString('hex') });
    const fail = (message: string): AttemptOutcome => {
      this.emitStamped({ kind: 'error', content: message });
      return { ok: false, aborted: false, exitCode: 1, mapper, retryableNotFound: false };
    };

    if (this.aborted) return { ok: false, aborted: true, exitCode: 1, mapper, retryableNotFound: false };

    const cwd = this.opts.cwd || process.cwd();
    try {
      if (!fs.statSync(cwd).isDirectory()) throw new Error('not a directory');
    } catch {
      return fail(`工作目录不存在或不可用:${cwd};请在会话设置里换一个项目目录`);
    }
    const model = this.opts.model && this.opts.model !== 'default' ? this.opts.model : null;
    if (model && !isValidOpenCodeModel(model)) {
      return fail(`OpenCode 模型 id 不合法:${model}(应为 provider/model 形式);请在模型选择里重新选一个`);
    }
    if (target.resumeId && !isValidOpenCodeSessionId(target.resumeId)) {
      return fail(`OpenCode 会话 id 不合法:${target.resumeId};无法恢复该会话`);
    }

    const plan = openCodePermissionPlan(this.opts.permissionMode);
    let autoFlag: string | null = null;
    if (plan.autoApprove || target.fork) {
      let caps: HelpCaps;
      try {
        caps = await this.helpCaps();
      } catch (e) {
        return fail(describeOpenCodeSpawnError(e));
      }
      if (this.aborted) return { ok: false, aborted: true, exitCode: 1, mapper, retryableNotFound: false };
      if (plan.autoApprove) {
        if (!caps.autoFlag) {
          return fail('当前 OpenCode CLI 不支持自动批准 flag(--auto / --dangerously-skip-permissions 都没有),完全访问模式无法生效;请升级 OpenCode,或改用其他权限模式');
        }
        autoFlag = caps.autoFlag;
      }
      if (target.fork && !caps.fork) {
        return fail('当前 OpenCode CLI 不支持 --fork,无法分叉复制会话;请升级 OpenCode,或新建会话继续(已复制的聊天记录不受影响)');
      }
    }

    // Use the child process cwd; OpenCode 2.x no longer accepts run --dir.
    const args = ['run', '--format', 'json'];
    if (target.resumeId) args.push('--session', target.resumeId);
    if (target.fork && target.resumeId) args.push('--fork');
    if (model) args.push('--model', model);
    args.push('--agent', plan.agent);
    if (autoFlag) args.push(autoFlag);
    for (const f of files) args.push('--file', f);

    let child: OpenCodeChild;
    try {
      const bin = (this.opts.resolver ?? (() => resolveOpenCodeBin()))();
      const spawnPlan = buildOpenCodeSpawnPlan(bin, args);
      child = (this.opts.spawner ?? defaultOpenCodeSpawner)({ ...spawnPlan, cwd });
    } catch (e) {
      const message = e instanceof Error ? e.message : String(e);
      return fail(/含 % 字符|非法字符/.test(message) ? message : describeOpenCodeSpawnError(e));
    }
    this.activeChild = child;

    return new Promise<AttemptOutcome>((resolveAttempt) => {
      let settled = false;
      let stdoutTail = '';
      let stderrTail = '';
      let lineBuf = '';
      let spawnError: Error | null = null;
      let heldNotFoundError: string | null = null;
      let stallTimer: NodeJS.Timeout | null = null;
      let stalled = false;

      let settleChild!: () => void;
      this.childSettled = new Promise<void>((r) => { settleChild = r; });

      const emitMapped = (events: ProtocolEvent[]) => {
        for (const ev of events) {
          if (ev.kind === 'session_created') {
            if (ev.providerSessionId !== this.providerSessionId) {
              this.providerSessionId = ev.providerSessionId;
              this.forkPending = false;
              this.opts.emit(ev);
            }
            continue;
          }
          // session-not-found 错误先扣住:若本轮可 fresh 重试,就不把原始报错
          // 和「已另起新会话」两条都怼给用户;一旦出现有用事件立刻补发。
          if (ev.kind === 'error' && target.resumeId && !mapper.sawUseful
            && isOpenCodeSessionNotFound(ev.content)) {
            heldNotFoundError = ev.content;
            continue;
          }
          if (heldNotFoundError && (ev.kind === 'text' || ev.kind === 'tool_use')) {
            this.emitStamped({ kind: 'error', content: heldNotFoundError });
            heldNotFoundError = null;
          }
          this.emitStamped(ev);
        }
      };

      const armStall = () => {
        if (stallTimer) clearTimeout(stallTimer);
        const stallMs = this.opts.stallTimeoutMs ?? this.opts.approvalTimeoutMs ?? 10 * 60 * 1000;
        stallTimer = setTimeout(() => {
          if (settled) return;
          stalled = true;
          this.emitStamped({
            kind: 'error',
            content: `OpenCode 超过 ${Math.max(1, Math.round(stallMs / 60000))} 分钟没有任何输出,已自动中断;请重发`,
          });
          this.kill(child);
          const force = this.forceAttemptFinish;
          if (force) setTimeout(force, this.opts.abortForceDelayMs ?? 6000).unref?.();
        }, stallMs);
        stallTimer.unref?.();
      };
      armStall();

      const finish = (code: number | null, signal: NodeJS.Signals | null, actualClose = true) => {
        if (settled) return;
        settled = true;
        if (stallTimer) clearTimeout(stallTimer);
        if (this.forceAttemptFinish === forceFinish) this.forceAttemptFinish = null;
        if (this.activeChild === child) this.activeChild = null;
        // 强裁收尾(actualClose=false)只替回合发终态,不假装子进程已落定:
        // childSettled 等真 close,下一轮被它挡住,不与僵尸并发写同一会话。
        if (actualClose) settleChild();

        // 残行(无换行结尾的最后一行)也要解析
        if (lineBuf.trim()) handleLine(lineBuf);
        lineBuf = '';

        const aborted = this.aborted;
        // 部分回复/未收口工具卡先落库,再谈成败
        emitMapped(mapper.flushPending());
        emitMapped(mapper.flushOpenTools(
          aborted ? '回合已中止,工具未返回结果' : 'OpenCode 进程已结束,工具未返回结果',
          true,
        ));

        const tail = cleanTail(stderrTail) || cleanTail(stdoutTail);
        const notFound = !!target.resumeId && !mapper.sawUseful && mapper.usage.steps === 0
          && !mapper.sawReasoning
          && (heldNotFoundError !== null
            || mapper.errors.some(isOpenCodeSessionNotFound)
            || isOpenCodeSessionNotFound(tail));
        if (notFound && !aborted && !stalled) {
          resolveAttempt({ ok: false, aborted: false, exitCode: 1, mapper, retryableNotFound: true });
          return;
        }
        if (heldNotFoundError && !aborted) {
          this.emitStamped({ kind: 'error', content: heldNotFoundError });
          heldNotFoundError = null;
        }

        let ok = !aborted && !stalled && !spawnError && code === 0 && !mapper.failed && mapper.sawUseful;
        if (!aborted && !ok && !stalled) {
          if (spawnError) {
            this.emitStamped({ kind: 'error', content: describeOpenCodeSpawnError(spawnError) });
          } else if (code !== 0 || signal) {
            // 取尾巴最后几行(错误通常在末尾),限长后净化,别整段 stack 怼给用户
            const tailLines = tail.split(/\r?\n/).filter((l) => l.trim()).slice(-3).join('\n');
            const detail = tailLines ? sanitizeCliError(tailLines.slice(-400)) : '';
            const already = mapper.errors.some((e) => detail && (e.includes(detail) || detail.includes(e)));
            if (!already) {
              this.emitStamped({
                kind: 'error',
                content: detail
                  || (signal
                    ? `OpenCode 进程被信号 ${signal} 终止`
                    : `OpenCode 退出码 ${code ?? '未知'},没有返回可用内容;请确认已安装并登录 OpenCode、模型可用后重发`),
              });
            }
          } else if (!mapper.sawUseful && !mapper.failed) {
            this.emitStamped({
              kind: 'error',
              content: 'OpenCode 没有返回任何内容(可能未登录或模型不可用);请在服务端电脑运行 `opencode models` 确认后重发',
            });
          }
          ok = false;
        }
        if (ok && target.fork) this.forkPending = false;
        resolveAttempt({
          ok,
          aborted,
          exitCode: ok ? 0 : 1,
          mapper,
          retryableNotFound: false,
        });
      };

      const forceFinish = () => finish(null, null, false);
      this.forceAttemptFinish = forceFinish;

      const handleLine = (line: string) => {
        const trimmed = line.trim();
        if (!trimmed) return;
        let parsed: unknown;
        try {
          parsed = JSON.parse(trimmed);
        } catch {
          stdoutTail = appendTail(stdoutTail, `${line}\n`);
          return;
        }
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
          stdoutTail = appendTail(stdoutTail, `${line}\n`);
          return;
        }
        emitMapped(mapper.map(parsed));
      };

      child.stdout?.on('data', (chunk: Buffer | string) => {
        armStall();
        lineBuf += String(chunk);
        let idx = lineBuf.indexOf('\n');
        while (idx >= 0) {
          const line = lineBuf.slice(0, idx);
          lineBuf = lineBuf.slice(idx + 1);
          if (line.length <= LINE_MAX) handleLine(line);
          else stdoutTail = appendTail(stdoutTail, line.slice(-TAIL_MAX));
          idx = lineBuf.indexOf('\n');
        }
        if (lineBuf.length > LINE_MAX) {
          stdoutTail = appendTail(stdoutTail, lineBuf.slice(-TAIL_MAX));
          lineBuf = '';
        }
      });
      child.stderr?.on('data', (chunk: Buffer | string) => {
        armStall();
        stderrTail = appendTail(stderrTail, String(chunk));
      });
      child.on('error', (err) => {
        spawnError = err;
        if (settled) settleChild();
        else finish(null, null);
      });
      child.on('close', (code, signal) => {
        if (settled) settleChild(); // 强裁后真落定:放行下一轮
        else finish(code, signal);
      });

      try {
        child.stdin?.on?.('error', () => {});
        child.stdin?.write(prompt);
        child.stdin?.end();
      } catch {
        // stdin 已关:等 close/error 给出终态
      }
    });
  }
}
