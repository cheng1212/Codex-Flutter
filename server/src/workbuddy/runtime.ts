import { randomUUID } from 'node:crypto';
import path from 'node:path';
import type { ProtocolEvent } from '../protocol/types.js';
import {
  isAuthError, record, spawnWorkBuddy, stopWorkBuddy, string,
  workBuddyCliPlan, WorkBuddyAcp, WorkBuddyTurn, WB_AUTH_ERROR,
  type AcpId, type WorkBuddyChild, type WorkBuddyCliPlan, type WorkBuddySpawner,
} from './acp.js';

interface WorkBuddyRuntimeOptions {
  cwd: string;
  model?: string | null;
  permissionMode?: string;
  providerSessionId?: string | null;
  approvalTimeoutMs?: number;
  emit: (ev: ProtocolEvent) => void;
  plan?: () => WorkBuddyCliPlan;
  spawn?: WorkBuddySpawner;
  stop?: (child: WorkBuddyChild, force?: boolean) => void;
}

type Active = {
  rpc: WorkBuddyAcp;
  id: string | null;
  prompting: boolean;
  cancelled: boolean;
  timer?: NodeJS.Timeout;
};

type Approval = {
  toolName: string;
  input: unknown;
  resolve: (allow?: boolean) => void;
};

const mode = (value: string | undefined) => !value || value === 'default';
const model = (value: string | null | undefined) => !value || value === 'default';
const validSessionId = (id: string) => /^[\w.:~-]{1,256}$/.test(id);

async function waitForClose(rpc: WorkBuddyAcp, ms: number): Promise<boolean> {
  if (rpc.isClosed) return true;
  let timer: NodeJS.Timeout | undefined;
  try {
    return await Promise.race([
      rpc.closed.then(() => true),
      new Promise<false>((resolve) => { timer = setTimeout(() => resolve(false), ms); }),
    ]);
  } finally { if (timer) clearTimeout(timer); }
}

export class WorkBuddyRuntime {
  private sid: string | null;
  private active?: Active;
  private retiring?: WorkBuddyAcp;
  private stopped = false;
  private serial: Promise<void> = Promise.resolve();
  private readonly permissions = new Map<string, Approval>();

  constructor(private readonly options: WorkBuddyRuntimeOptions) {
    this.sid = options.providerSessionId ?? null;
  }

  currentProviderSessionId(): string | null { return this.sid; }

  update(cfg: Record<string, unknown>): void {
    if (typeof cfg.providerSessionId === 'string') this.sid = cfg.providerSessionId;
    if (typeof cfg.cwd === 'string') this.options.cwd = cfg.cwd;
    if ('model' in cfg && (typeof cfg.model === 'string' || cfg.model === null)) this.options.model = cfg.model;
    if (typeof cfg.permissionMode === 'string') this.options.permissionMode = cfg.permissionMode;
  }

  async setPermissionModeLive(next: string): Promise<void> { this.options.permissionMode = next; }
  async setModelLive(next: string): Promise<void> { this.options.model = next; }
  async askUser(_questions: unknown, _signal?: AbortSignal): Promise<{ answered: boolean; answers: Record<string, unknown>; reason: string }> {
    return { answered: false, answers: {}, reason: 'WorkBuddy 不使用 Codex 手机桥' };
  }

  pendingPermissions(): { requestId: string; toolName: string; input: unknown }[] {
    return Array.from(this.permissions, ([requestId, value]) => ({ requestId, toolName: value.toolName, input: value.input }));
  }
  answerPermission(requestId: string, decision: { allow: boolean }): void {
    this.permissions.get(requestId)?.resolve(decision.allow);
  }

  async abort(): Promise<void> {
    const active = this.active;
    if (!active || active.cancelled) return;
    active.cancelled = true;
    if (active.id && active.prompting) active.rpc.notify('session/cancel', { sessionId: active.id });
    // Withdrawal, not implicit denial/approval or a sticky permission.
    for (const pending of [...this.permissions.values()]) pending.resolve();
    active.timer = setTimeout(() => {
      active.rpc.fail(new Error('WorkBuddy CLI 回合已中止'));
      this.kill(active.rpc, true);
    }, 3500);
    active.timer.unref();
  }

  async shutdown(graceMs = 2500): Promise<boolean> {
    this.stopped = true;
    await this.abort();
    const rpc = this.active?.rpc ?? this.retiring;
    if (!rpc || await waitForClose(rpc, graceMs)) return true;
    this.kill(rpc, true);
    return waitForClose(rpc, graceMs);
  }

  send(text: string, images?: string[], files?: string[]): Promise<void> {
    const run = this.serial.then(() => this.run(text, images, files));
    this.serial = run.catch(() => {});
    return run;
  }

  private kill(rpc: WorkBuddyAcp, force?: boolean): void {
    if (!rpc.isClosed) (this.options.stop ?? stopWorkBuddy)(rpc.child, force);
  }

  private push(ev: ProtocolEvent): void {
    if ('content' in ev && (ev.kind === 'text' || ev.kind === 'thinking' || ev.kind === 'error' || ev.kind === 'tool_result')) {
      this.options.emit({ ...ev, createdAt: new Date().toISOString() });
    } else {
      this.options.emit(ev);
    }
  }

  private permission(active: Active, params: Record<string, unknown>, id: AcpId): void {
    const rpc = active.rpc;
    const cancelled = { outcome: { outcome: 'cancelled' } };
    if (!active.prompting || active.cancelled || !active.id || params.sessionId !== active.id) {
      rpc.respond(id, cancelled);
      return;
    }
    const options = Array.isArray(params.options) ? params.options.map(record) : [];
    const choice = (kind: string) => string(options.find((o) => o.kind === kind)?.optionId);
    if (!choice('allow_once')) {
      // Text questions, blanket allow and other non-equivalent request kinds
      // cannot be answered faithfully through our yes/no approval control.
      rpc.respond(id, cancelled);
      return;
    }
    const tool = record(params.toolCall);
    const requestId = `wb:${randomUUID()}`;
    const toolName = string(tool.title) || 'WorkBuddy 工具';
    const input = tool.rawInput ?? { title: toolName };
    const resolve = (allow?: boolean) => {
      if (!this.permissions.delete(requestId)) return;
      clearTimeout(timer);
      const optionId = !active.cancelled && allow !== undefined ?
        choice(allow ? 'allow_once' : 'reject_once') : '';
      rpc.respond(id, optionId ? { outcome: { outcome: 'selected', optionId } } : cancelled);
      this.push({ kind: 'permission_resolved', requestId });
    };
    const timer = setTimeout(() => resolve(), this.options.approvalTimeoutMs ?? 10 * 60_000);
    this.permissions.set(requestId, { toolName, input, resolve });
    this.push({ kind: 'permission_request', requestId, toolName, input });
  }

  private async run(text: string, images?: string[], files?: string[]): Promise<void> {
    let code = 1;
    let active: Active | undefined;
    let turn: WorkBuddyTurn | undefined;
    try {
      if (this.stopped) throw new Error('WorkBuddy 会话已关闭。');
      if (images?.length || files?.length) throw new Error('WorkBuddy CLI 适配目前只支持文字，还不能发送图片和附件。');
      if (!mode(this.options.permissionMode)) throw new Error('WorkBuddy CLI 目前只支持默认审批模式。');
      if (!model(this.options.model)) throw new Error('WorkBuddy CLI 适配目前只支持本机默认模型。');
      if (!path.isAbsolute(this.options.cwd)) throw new Error('WorkBuddy 要求绝对工作目录，请为会话选择服务端项目。');
      if (this.sid && !validSessionId(this.sid)) throw new Error('WorkBuddy 会话 ID 无效，未尝试打开其他会话。');
      if (this.retiring && !await waitForClose(this.retiring, 3500)) throw new Error('上一轮 WorkBuddy CLI 尚未退出，未启动并行回合。');
      if (this.stopped) throw new Error('WorkBuddy 会话已关闭。');

      const plan = (this.options.plan ?? workBuddyCliPlan)();
      const child = (this.options.spawn ?? spawnWorkBuddy)(plan, this.options.cwd);
      const rpc: WorkBuddyAcp = new WorkBuddyAcp(child, (method, params) => {
        if (active?.prompting && method === 'session/update' && params.sessionId === active.id) turn?.update(record(params.update));
      }, (method, params, id) => {
        if (active && method === 'session/request_permission') this.permission(active, params, id);
        else rpc.refuse(id);
      });
      active = { rpc, id: null, prompting: false, cancelled: false };
      this.active = active;
      const init = await rpc.request('initialize', {
        protocolVersion: 1, clientInfo: { name: 'codex-remote', version: '2' },
        clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false },
      });
      if (active.cancelled) return;
      if (init.protocolVersion !== 1) throw new Error('WorkBuddy CLI 未协商 ACP 1，请核对本机版本。');

      const requested = this.sid;
      const params = { cwd: this.options.cwd, mcpServers: [] };
      const caps = record(init.agentCapabilities);
      if (requested && caps.loadSession !== true) throw new Error('该 WorkBuddy CLI 未宣告支持恢复会话；已保留旧会话，未另起新对话。');
      const opened = await rpc.request(requested ? 'session/load' : 'session/new',
        requested ? { ...params, sessionId: requested } : params);
      if (active.cancelled) return;
      const returned = string(opened.sessionId);
      const sid = requested ?? returned;
      if (!sid || !validSessionId(sid) || (requested && returned && returned !== requested)) {
        throw new Error('WorkBuddy 未返回预期的会话 ID，未发送消息。');
      }
      active.id = sid;
      // The CLI's environment and stored settings remain authoritative. If the
      // upstream reports a non-default mode, explicitly switch or stop.
      const currentMode = string(record(opened.modes).currentModeId);
      if (currentMode && currentMode !== 'default') {
        await rpc.request('session/set_mode', { sessionId: sid, modeId: 'default' });
      }
      if (active.cancelled) return;
      const rememberSession = () => {
        if (this.sid === null) {
          this.sid = sid;
          this.push({ kind: 'session_created', providerSessionId: sid });
        }
      };
      turn = new WorkBuddyTurn((ev) => {
        if (ev.kind === 'tool_use' || ev.kind === 'text') rememberSession();
        this.push(ev);
      }, randomUUID());
      active.prompting = true;
      const result = await rpc.request('session/prompt', {
        sessionId: sid, prompt: [{ type: 'text', text }],
      }, Math.max(12 * 60_000, (this.options.approvalTimeoutMs ?? 10 * 60_000) + 60_000));
      if (active.cancelled) return;
      if (isAuthError(turn.text) || isAuthError(string(result.message))) throw new Error(WB_AUTH_ERROR);
      const reason = string(result.stopReason);
      if (reason === 'cancelled') { active.cancelled = true; return; }
      if (reason !== 'end_turn' && reason !== 'refusal') {
        throw new Error('WorkBuddy 回合未正常完成，可能已达到模型或请求上限。');
      }
      turn.flush();
      if (!turn.useful && reason !== 'refusal') throw new Error('WorkBuddy 未返回可用内容，请检查本机 CLI 登录和模型配置。');
      rememberSession();
      code = 0;
    } catch (e) {
      if (!active?.cancelled) this.push({ kind: 'error', content: e instanceof Error ? e.message : 'WorkBuddy 回合失败。' });
    } finally {
      if (active?.timer) clearTimeout(active.timer);
      for (const pending of [...this.permissions.values()]) pending.resolve();
      turn?.flush();
      turn?.finishTools(active?.cancelled === true);

      if (active) {
        active.prompting = false;
        this.active = undefined;
        this.retiring = active.rpc;
        // A separate child owns each turn. End its input after the final
        // response, giving it time to persist the provider session before kill.
        if (!active.rpc.isClosed) {
          active.rpc.child.stdin.end();
          if (!await waitForClose(active.rpc, 1200)) {
            this.kill(active.rpc);
            if (!await waitForClose(active.rpc, 1000)) this.kill(active.rpc, true);
          }
        }
      }
      this.push({ kind: 'complete', exitCode: active?.cancelled ? 1 : code, aborted: active?.cancelled === true });
    }
  }
}
