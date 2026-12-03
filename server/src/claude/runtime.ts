// Adapted from Claude-Flutter's SDK stream, permission bridge and transcript resume flow.
// Both projects carry the copyright and MIT license of cheng1212.
import fs from 'node:fs';
import path from 'node:path';
import { randomUUID } from 'node:crypto';
import { query } from '@anthropic-ai/claude-agent-sdk';
import type { Options as SdkOptions, PermissionMode, PermissionResult, SDKUserMessage } from '@anthropic-ai/claude-agent-sdk';
import type { ProtocolEvent } from '../protocol/types.js';
import { sanitizeCliError } from '../protocol/cli-error-sanitize.js';
import { resolveClaudeExecutable } from './cli-path.js';
import { resolveClaudeRoute } from './catalog.js';
import { transformMessage } from './transform.js';

type Row = Record<string, unknown>;
type Decision = { allow: boolean; message?: string; updatedInput?: unknown; rememberTool?: boolean };
type QueryFn = (args: { prompt: AsyncIterable<SDKUserMessage>; options: SdkOptions }) =>
  AsyncIterable<unknown> & {
    setPermissionMode?: (mode: PermissionMode) => Promise<unknown>;
    close?: () => void;
  };
type UserContent = SDKUserMessage['message']['content'];
type ContentBlock = Exclude<UserContent, string>[number];
type Media = 'image/png' | 'image/jpeg' | 'image/gif' | 'image/webp';
type Options = {
  appSessionId: string;
  cwd: string;
  providerSessionId?: string | null;
  forkSession?: boolean;
  model?: string | null;
  permissionMode?: string;
  thinkingLevel?: string | null;
  routesPath?: string;
  approvalTimeoutMs?: number;
  emit: (ev: ProtocolEvent) => void;
  queryFn?: QueryFn;
};
type Pending = { toolName: string; input: unknown; resolve: (decision: Decision) => void };
type Active = { abort: AbortController; done: Promise<void>; instance?: ReturnType<QueryFn> };
const interactive = new Set(['AskUserQuestion', 'ExitPlanMode']);
const MIME: Record<string, Media> = { '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.gif': 'image/gif', '.webp': 'image/webp' };
const MiB = 1024 * 1024;

function modeOf(mode?: string): PermissionMode {
  return mode === 'plan' || mode === 'dontAsk' || mode === 'bypassPermissions' ? mode : 'default';
}
function userContent(cwd: string, sessionId: string, text: string, images: string[], imagePaths: string[]): UserContent {
  if (images.length === 0 && imagePaths.length === 0) return text;
  const blocks: ContentBlock[] = [{ type: 'text', text: text.trim() || '请查看附图。' }];
  let total = 0;
  const append = (media_type: Media, data: string) => {
    const size = Buffer.byteLength(data, 'base64');
    total += size;
    if (size === 0 || size > 5 * MiB || total > 20 * MiB) {
      throw new Error('Claude Code 图片需为单张不超过 5 MB、每条消息合计不超过 20 MB');
    }
    blocks.push({ type: 'image', source: { type: 'base64', media_type, data } });
  };
  for (const uri of images) {
    const m = /^data:(image\/(?:png|jpeg|gif|webp));base64,([A-Za-z0-9+/]+={0,2})$/.exec(uri);
    if (!m) throw new Error('Claude Code 不支持这个图片格式');
    append(m[1] as Media, m[2]);
  }
  if (imagePaths.length) {
    // A session that had no project gets its own uploads-<id> directory.
    const realCwd = fs.realpathSync(cwd);
    const root = path.basename(realCwd) === `uploads-${sessionId.slice(0, 8)}`
      ? realCwd : fs.realpathSync(path.join(realCwd, 'uploads'));
    for (const input of imagePaths) {
      const file = fs.realpathSync(path.resolve(cwd, input));
      const rel = path.relative(root, file);
      if (!rel || rel === '..' || rel.startsWith('..' + path.sep) || path.isAbsolute(rel)) {
        throw new Error('图片不在当前会话的上传目录');
      }
      const media = MIME[path.extname(file).toLowerCase()];
      const st = fs.statSync(file);
      if (!media || !st.isFile() || st.size > 5 * MiB || total + st.size > 20 * MiB) {
        throw new Error('Claude Code 图片格式或大小不符合要求');
      }
      append(media, fs.readFileSync(file).toString('base64'));
    }
  }
  return blocks;
}

export class ClaudeRuntime {
  private providerSessionId: string | null;
  private forkPending: boolean;
  private closed = false;
  private active?: Active;
  private readonly pending = new Map<string, Pending>();
  private readonly allowed = new Set<string>();
  private readonly queryFn: QueryFn;

  constructor(private opts: Options) {
    this.providerSessionId = opts.providerSessionId ?? null;
    this.forkPending = opts.forkSession === true;
    this.queryFn = opts.queryFn ?? query;
  }

  update(cfg: { cwd?: string; model?: string | null; permissionMode?: string; providerSessionId?: string | null; thinkingLevel?: string | null }): void {
    this.opts = { ...this.opts, ...cfg };
    if (typeof cfg.providerSessionId === 'string' && cfg.providerSessionId !== this.providerSessionId) {
      this.providerSessionId = cfg.providerSessionId;
      this.forkPending = false;
    }
  }

  currentProviderSessionId(): string | null { return this.providerSessionId; }
  pendingPermissions() {
    return [...this.pending].map(([requestId, value]) => ({ requestId, toolName: value.toolName, input: value.input }));
  }

  answerPermission(requestId: string, decision: Decision): void {
    const req = this.pending.get(requestId);
    if (!req) return;
    if (decision.allow === true && decision.rememberTool && !interactive.has(req.toolName)) this.allowed.add(req.toolName);
    req.resolve(decision);
  }

  // This adapter uses the SDK's own canUseTool for native approval/question cards, not the Codex bridge.
  async askUser(_questions: unknown, _signal?: AbortSignal) {
    return { answered: false, answers: {}, reason: 'Claude Code 使用原生审批和问询，不使用 Codex 手机桥' };
  }

  async setPermissionModeLive(mode: string): Promise<void> {
    await this.active?.instance?.setPermissionMode?.(modeOf(mode)).catch(() => {});
  }

  async setModelLive(_model: string): Promise<void> {
    // Keep an active SDK request on its original profile. Next turn reads the latest selection.
  }

  send(text: string, images: string[] = [], imagePaths: string[] = []): Promise<void> {
    if (this.closed) return Promise.reject(new Error('Claude Code 会话已关闭'));
    if (this.active) return Promise.reject(new Error('Claude Code 会话正在运行'));
    const turn: Active = { abort: new AbortController(), done: Promise.resolve() };
    this.active = turn;
    turn.done = this.run(turn, text, images, imagePaths).finally(() => {
      if (this.active === turn) this.active = undefined;
    });
    return turn.done;
  }

  async abort(): Promise<void> {
    const active = this.active;
    if (!active) return;
    active.abort.abort();
    for (const req of this.pending.values()) req.resolve({ allow: false, message: 'aborted' });
  }

  async shutdown(graceMs = 4500): Promise<boolean> {
    this.closed = true;
    const run = this.active?.done;
    await this.abort();
    if (!run) return true;
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      return await Promise.race([
        run.then(() => true, () => true),
        new Promise<boolean>((resolve) => { timer = setTimeout(() => resolve(false), graceMs); }),
      ]);
    } finally { if (timer) clearTimeout(timer); }
  }

  private emit(ev: ProtocolEvent) { if (!this.closed) this.opts.emit(ev); }

  private canUseTool(turn: Active, toolName: string, input: Row, toolSignal: AbortSignal): Promise<PermissionResult> {
    if (turn.abort.signal.aborted || toolSignal.aborted) return Promise.resolve({ behavior: 'deny', message: 'aborted' });
    if (this.allowed.has(toolName)) return Promise.resolve({ behavior: 'allow', updatedInput: input });
    const requestId = randomUUID();
    return new Promise<PermissionResult>((resolve) => {
      const timer = setTimeout(() => finish({ allow: false, message: '审批已超时' }), this.opts.approvalTimeoutMs ?? 600000);
      timer.unref?.();
      const finish = (decision: Decision) => {
        if (!this.pending.delete(requestId)) return;
        clearTimeout(timer);
        toolSignal.removeEventListener('abort', toolAborted);
        const updated = decision.updatedInput;
        const updatedInput = updated && typeof updated === 'object' && !Array.isArray(updated)
          ? updated as Row : input;
        this.emit({ kind: 'permission_resolved', requestId });
        resolve(decision.allow === true
          ? { behavior: 'allow', updatedInput }
          : { behavior: 'deny', message: decision.message || '未批准' });
      };
      const toolAborted = () => finish({ allow: false, message: 'Claude Code 已取消该审批' });
      this.pending.set(requestId, { toolName, input, resolve: finish });
      toolSignal.addEventListener('abort', toolAborted, { once: true });
      this.emit({ kind: 'permission_request', requestId, toolName, input });
    });
  }

  private async run(turn: Active, text: string, images: string[], imagePaths: string[]) {
    let code = 1;
    let contextTokens = 0;
    let finished = false;
    const signal = turn.abort.signal;
    let release!: () => void;
    const held = new Promise<void>((resolve) => { release = resolve; });
    signal.addEventListener('abort', release, { once: true });
    try {
      const opts = this.opts;
      const content = userContent(opts.cwd, opts.appSessionId, text, images, imagePaths);
      const route = resolveClaudeRoute(opts.routesPath, opts.model);
      const model = route?.model ?? (opts.model === 'default' ? undefined : opts.model ?? undefined);
      const permissionMode = modeOf(opts.permissionMode);
      const env: NodeJS.ProcessEnv = { ...process.env, ...(route?.env ?? {}) };
      if (route) delete env.ANTHROPIC_API_KEY; // only custom endpoint routes override the official credential
      delete env.CLAUDECODE; // this service may have been started from a Claude Code terminal
      const request: SdkOptions = {
        cwd: opts.cwd,
        env,
        includePartialMessages: true,
        abortController: turn.abort,
        settingSources: ['user', 'project', 'local'],
        systemPrompt: { type: 'preset', preset: 'claude_code' },
        canUseTool: (tool, input, meta) => this.canUseTool(turn, tool, input, meta.signal),
        permissionMode,
      };
      if (process.env.CLAUDE_CLI_PATH?.trim()) request.pathToClaudeCodeExecutable = resolveClaudeExecutable();
      if (model) request.model = model;
      const effort = opts.thinkingLevel;
      if (effort === 'low' || effort === 'medium' || effort === 'high' || effort === 'xhigh') request.effort = effort;
      if (effort === 'off') request.thinking = { type: 'disabled' };
      if (permissionMode === 'bypassPermissions') request.allowDangerouslySkipPermissions = true;
      if (route) request.settings = { env: route.env };
      if (this.providerSessionId) {
        request.resume = this.providerSessionId;
        if (this.forkPending) request.forkSession = true;
      }
      const prompt = (async function* (): AsyncGenerator<SDKUserMessage> {
        yield { type: 'user', message: { role: 'user', content }, parent_tool_use_id: null };
        await held;
      })();
      const instance = this.queryFn({ prompt, options: request });
      turn.instance = instance;
      for await (const message of instance) {
        if (signal.aborted) break;
        if (!message || typeof message !== 'object') continue;
        const raw = message as Row;
        if (raw.type === 'system' && raw.subtype === 'init' && typeof raw.session_id === 'string' &&
            raw.session_id && raw.session_id !== this.providerSessionId) {
          this.providerSessionId = raw.session_id;
          this.forkPending = false;
          this.emit({ kind: 'session_created', providerSessionId: raw.session_id });
        }
        for (const ev of transformMessage(raw)) {
          if (ev.kind === 'complete') {
            code = ev.exitCode;
            finished = true;
            continue;
          }
          if (ev.kind === 'context_usage') contextTokens = ev.contextTokens;
          if (ev.kind === 'usage' && contextTokens > 0) ev.contextTokens = contextTokens;
          this.emit(ev);
        }
        if (finished) {
          release();
          break;
        }
      }
      if (!finished && !signal.aborted) this.emit({ kind: 'error', content: 'Claude Code 进程在回合结束前退出；请检查电脑上的登录或模型配置。' });
    } catch (error) {
      if (!signal.aborted) {
        const message = error instanceof Error ? error.message : String(error);
        const friendly = /not logged in|authentication|invalid api key|please.*login|401/i.test(message)
          ? 'Claude Code 未登录或凭据不可用，请先在电脑端完成登录并检查模型设置。'
          : sanitizeCliError(message);
        this.emit({ kind: 'error', content: friendly });
      }
    } finally {
      try { turn.instance?.close?.(); } catch { /* SDK may already be closed. */ }
      signal.removeEventListener('abort', release);
      release();
      for (const req of this.pending.values()) req.resolve({ allow: false, message: '回合已结束' });
      this.emit({ kind: 'complete', exitCode: signal.aborted ? 1 : code, aborted: signal.aborted });
    }
  }
}
