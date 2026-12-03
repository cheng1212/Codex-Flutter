import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import type { ProtocolEvent } from '../protocol/types.js';

export const WB_CONFIG_ERROR = '未配置 WorkBuddy CLI：在服务端设置 CODEXF_WORKBUDDY_CLI（绝对路径）。';
export const WB_AUTH_ERROR = 'WorkBuddy CLI 尚未授权。请在运行 CodeX Remote 服务的同一 Windows 用户下打开该 CLI，执行 /login 后重试。桌面端登录不等于 CLI 已登录。';

export interface WorkBuddyCliPlan { command: string; args: string[] }

export function workBuddyCliPlan(env = process.env): WorkBuddyCliPlan {
  const file = env.CODEXF_WORKBUDDY_CLI?.trim();
  const node = env.CODEXF_WORKBUDDY_NODE?.trim() || process.execPath;
  const isFile = (name: string) => {
    try { return path.isAbsolute(name) && fs.statSync(name).isFile(); }
    catch { return false; }
  };
  if (!file) throw new Error(WB_CONFIG_ERROR);
  if (!isFile(file)) throw new Error('CODEXF_WORKBUDDY_CLI 必须指向本机存在的绝对文件路径。');
  const args = ['--acp', '--permission-mode', 'default'];
  // Official npm bin/codebuddy is an extensionless Node launcher. Use its
  // bootstrap instead of bypassing it with a bundled dist implementation.
  let nodeLauncher = false;
  if (!path.extname(file)) {
    const fd = fs.openSync(file, 'r');
    try {
      const header = Buffer.alloc(128);
      const size = fs.readSync(fd, header, 0, header.length, 0);
      nodeLauncher = /^#![^\r\n]*\bnode(?:\s|$)/.test(header.toString('utf8', 0, size));
    } finally { fs.closeSync(fd); }
  }
  if (/\.(mjs|cjs|js)$/i.test(file) || nodeLauncher) {
    if (!isFile(node)) throw new Error('CODEXF_WORKBUDDY_NODE 未指向有效的绝对文件路径。');
    return { command: node, args: [file, ...args] };
  }
  if (/\.(cmd|bat|ps1)$/i.test(file) || (process.platform === 'win32' && !/\.exe$/i.test(file))) {
    throw new Error('WorkBuddy CLI 请直接配置 .exe 或官方 JavaScript 入口，不支持 shell 启动脚本。');
  }
  return { command: file, args };
}

export function workBuddyModelCatalog() {
  const common = { engine: 'workbuddy', authState: 'unverified', attachments: false, fork: false };
  try {
    workBuddyCliPlan();
    return {
      ...common, available: true,
      groups: [{ id: 'workbuddy', label: 'WorkBuddy CLI', models: [{ id: 'default', label: 'CLI 默认模型' }] }],
    };
  } catch (e) {
    return { ...common, available: false, groups: [], error: (e as Error).message };
  }
}

export const record = (input: unknown): Record<string, unknown> =>
  input !== null && typeof input === 'object' && !Array.isArray(input) ? input as Record<string, unknown> : {};
export const string = (input: unknown): string => typeof input === 'string' ? input : '';
export const isAuthError = (text: string): boolean =>
  /authentication required|not authenticated|not logged in|please (?:use .*\/login|log in|sign in)|unauthenticated|需要登录|尚未登录|请先登录|请登录/i.test(text);

export type WorkBuddyChild = ChildProcessWithoutNullStreams;
export type WorkBuddySpawner = (plan: WorkBuddyCliPlan, cwd: string) => WorkBuddyChild;
export type AcpId = number | string;
type Pending = { resolve: (value: Record<string, unknown>) => void; reject: (error: Error) => void; timer: NodeJS.Timeout };
const MAX_LINE = 8 * 1024 * 1024;

export const spawnWorkBuddy: WorkBuddySpawner = (plan, cwd) => {
  // Don't hand the app's unrelated service secrets to a CLI subprocess.
  const env = Object.fromEntries(Object.entries(process.env)
    .filter(([name]) => !name.toUpperCase().startsWith('CODEXF_')));
  return spawn(plan.command, plan.args, {
    cwd, env, shell: false, windowsHide: true,
    detached: process.platform !== 'win32', stdio: ['pipe', 'pipe', 'pipe'],
  });
};

export function stopWorkBuddy(child: WorkBuddyChild, force = false): void {
  if (child.exitCode !== null || child.signalCode !== null) return;
  if (process.platform === 'win32' && child.pid) {
    const taskkill = spawn('taskkill.exe', ['/PID', String(child.pid), '/T', '/F'], {
      windowsHide: true, stdio: 'ignore', shell: false,
    });
    taskkill.on('error', () => { try { child.kill(); } catch { /* already stopped */ } });
    return;
  }
  try {
    if (child.pid) process.kill(-child.pid, force ? 'SIGKILL' : 'SIGTERM');
    else child.kill(force ? 'SIGKILL' : 'SIGTERM');
  } catch {
    try { child.kill(force ? 'SIGKILL' : 'SIGTERM'); } catch { /* already stopped */ }
  }
}

export class WorkBuddyAcp {
  private id = 0;
  private buf = '';
  private diagnostic = '';
  private unavailable: Error | undefined;
  private receivedFrame = false;
  private readonly pending = new Map<number, Pending>();
  readonly closed: Promise<void>;
  isClosed = false;

  constructor(
    readonly child: WorkBuddyChild,
    onNotification: (method: string, params: Record<string, unknown>) => void,
    onRequest: (method: string, params: Record<string, unknown>, id: AcpId) => void,
  ) {
    this.closed = new Promise((resolve) => {
      const close = (error?: Error) => {
        if (this.isClosed) return;
        this.isClosed = true;
        this.fail(isAuthError(this.diagnostic) ? new Error(WB_AUTH_ERROR) :
          error ?? new Error(this.receivedFrame
            ? 'WorkBuddy CLI 已结束，没有完成 ACP 回合。'
            : 'WorkBuddy CLI 未返回 ACP 协议响应。请确认该入口实际支持 ACP；当前桌面内置 CLI 可能不能独立使用此模式。'));
        resolve();
      };
      child.once('error', () => close(new Error('WorkBuddy CLI 启动失败，请检查 CLI、Node 路径和运行用户。')));
      child.once('close', () => close());
    });
    child.stdin.on('error', () => this.fail(new Error('WorkBuddy CLI 已关闭输入。')));
    child.stderr.setEncoding('utf8').on('data', (part: string) => {
      this.diagnostic = (this.diagnostic + part).slice(-4096);
    });
    child.stdout.setEncoding('utf8').on('data', (part: string) => {
      if (this.unavailable) return;
      this.buf += part;
      let end: number;
      while ((end = this.buf.indexOf('\n')) >= 0) {
        const line = this.buf.slice(0, end);
        this.buf = this.buf.slice(end + 1);
        if (!this.handleLine(line, onNotification, onRequest)) return;
      }
      if (this.buf.length > MAX_LINE) this.fail(new Error('WorkBuddy ACP 事件超过大小限制。'));
    });
  }

  private handleLine(
    line: string,
    notify: (method: string, params: Record<string, unknown>) => void,
    request: (method: string, params: Record<string, unknown>, id: AcpId) => void,
  ): boolean {
    if (line.length > MAX_LINE) {
      this.fail(new Error('WorkBuddy ACP 事件超过大小限制。'));
      return false;
    }
    let frame: Record<string, unknown>;
    try { frame = record(JSON.parse(line)); }
    catch {
      // Some packaged CLIs print a startup banner before JSON-RPC.
      if (isAuthError(line)) this.fail(new Error(WB_AUTH_ERROR));
      return !this.unavailable;
    }
    if (frame.jsonrpc !== '2.0') return true;
    this.receivedFrame = true;
    const method = string(frame.method);
    const id = frame.id;
    if (method) {
      const params = record(frame.params);
      if (typeof id === 'string' || typeof id === 'number') request(method, params, id);
      else notify(method, params);
    } else if (typeof id === 'number') {
      const request = this.pending.get(id);
      if (!request) return true;
      this.pending.delete(id);
      clearTimeout(request.timer);
      if (frame.error) {
        const err = record(frame.error);
        const data = record(err.data);
        const auth = isAuthError(`${string(err.message)} ${string(data.details)} ${this.diagnostic}`);
        request.reject(new Error(auth ? WB_AUTH_ERROR : 'WorkBuddy CLI 拒绝 ACP 请求，请检查本机 CLI 版本和会话是否可恢复。'));
      } else {
        request.resolve(record(frame.result));
      }
    }
    return true;
  }

  private write(frame: Record<string, unknown>): void {
    if (!this.isClosed && !this.unavailable) this.child.stdin.write(JSON.stringify({ jsonrpc: '2.0', ...frame }) + '\n');
  }

  request(method: string, params: Record<string, unknown>, timeoutMs = 20_000): Promise<Record<string, unknown>> {
    if (this.unavailable) return Promise.reject(this.unavailable);
    const id = ++this.id;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(method === 'session/prompt' ? 'WorkBuddy 回复超时。' : 'WorkBuddy ACP 启动或恢复会话超时。'));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      this.write({ id, method, params });
    });
  }

  notify(method: string, params: Record<string, unknown>): void { this.write({ method, params }); }
  respond(id: AcpId, result: unknown): void { this.write({ id, result }); }
  refuse(id: AcpId): void { this.write({ id, error: { code: -32601, message: 'Client method not supported' } }); }

  fail(error: Error): void {
    this.unavailable ??= error;
    for (const waiter of this.pending.values()) {
      clearTimeout(waiter.timer);
      waiter.reject(error);
    }
    this.pending.clear();
  }
}

const stringify = (value: unknown) => JSON.stringify(value ?? null);
type Tool = { name: string; input: unknown; signature: string; done: boolean };

export class WorkBuddyTurn {
  text = '';
  thought = '';
  useful = false;
  private readonly tools = new Map<string, Tool>();

  constructor(private readonly emit: (ev: ProtocolEvent) => void, private readonly prefix: string) {}

  update(update: Record<string, unknown>): void {
    if (record(update._meta)['codebuddy.ai/memberEvent']) return;
    const kind = string(update.sessionUpdate);
    const content = record(update.content);
    const message = string(content.text);
    switch (kind) {
      case 'agent_message_chunk':
        if (message) {
          this.flushThought();
          this.text += message;
          // Such a CLI auth-error message is delivered as an assistant chunk on some builds.
          if (!isAuthError(this.text) && !/^auth(?:entication)?(?: required)?\.?$/i.test(this.text)) {
            this.emit({ kind: 'stream_delta', content: message });
          }
        }
        break;
      case 'agent_thought_chunk':
        if (message) {
          this.flushText();
          this.thought += message;
          this.emit({ kind: 'thinking_delta', content: message });
        }
        break;
      case 'tool_call':
      case 'tool_call_update': {
        const rawId = string(update.toolCallId);
        if (!rawId) break;
        this.flush();
        const id = `${this.prefix}:${rawId}`;
        const prev = this.tools.get(id);
        if (prev?.done) break;
        const name = string(update.title) || prev?.name || 'WorkBuddy 工具';
        const input = update.rawInput ?? prev?.input ?? {};
        const signature = stringify([name, input]);
        if (signature !== prev?.signature) this.emit({ kind: 'tool_use', toolId: id, toolName: name, toolInput: input });
        const status = string(update.status);
        const done = status === 'completed' || status === 'failed';
        this.tools.set(id, { name, input, signature, done });
        this.useful = true;
        if (done) {
          const output = update.rawOutput ?? update.content;
          this.emit({
            kind: 'tool_result', toolId: id, content: typeof output === 'string' ? output : (output == null ? '' : stringify(output)),
            isError: status === 'failed',
          });
        }
        break;
      }
    }
  }

  flushText(): void {
    if (this.text.trim() && !isAuthError(this.text)) {
      this.emit({ kind: 'text', role: 'assistant', content: this.text });
      this.useful = true;
    }
    this.text = '';
  }
  flushThought(): void {
    if (this.thought.trim()) this.emit({ kind: 'thinking', content: this.thought });
    this.thought = '';
  }
  flush(): void { this.flushThought(); this.flushText(); }

  finishTools(aborted: boolean): void {
    for (const [toolId, tool] of this.tools) {
      if (!tool.done) this.emit({ kind: 'tool_result', toolId, isError: true, content: aborted ? '回合已中止' : 'WorkBuddy 未返回工具结果' });
    }
  }
}
