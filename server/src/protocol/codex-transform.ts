// Codex SDK ThreadEvent → 内部 ProtocolEvent 的唯一映射点(对拍 @openai/codex-sdk 0.146 的 index.d.ts)。
//
// 设计:App 的 reducer / 卡片 / 计划面板是按 Claude-Flutter 的事件词汇写的,这里把 Codex 的
// item 翻成同一套词汇,App 不用认识两套协议:
//   agent_message        → text(assistant);item.updated 若带增量文本 → stream_delta
//   reasoning            → thinking;item.updated → thinking_delta
//   command_execution    → tool_use 'Bash' {command} + tool_result(输出,失败标红)
//   file_change          → tool_use 'apply_patch' {file_path, changes} + tool_result(补丁 diff,App 按 diff 着色)
//   mcp_tool_call        → tool_use 'mcp__<server>__<tool>' + tool_result
//   web_search           → tool_use 'WebSearch' {query} + tool_result
//   todo_list            → tool_use 'update_plan' {plan:[{step,status}]}(同 toolId 反复发 = 原地更新计划)
//   error item           → error(已知噪音过滤)
//   turn.failed / error  → error(Reconnecting… 进度提示不当错误)
// 实测要点(codex-cli 0.146.1 对假 Responses 服务器):agent_message/reasoning 只在 item.completed
// 出现一次(没有逐字流);command/file_change/mcp/todo 有 started→completed;
// todo_list 只有 completed 布尔,没有 in_progress,这里推断「第一个未完成 = 进行中」。
//
// 纯逻辑 + 少量逐轮状态(按 item id 记已发文本/已开工具),一轮一个实例。
import type { ThreadEvent, ThreadItem } from '@openai/codex-sdk';
import type { ProtocolEvent } from './types.js';
import { generatedImageDataUri, localImageToDataUri, localPathFromRef } from './rollout.js';

type AnyRecord = Record<string, unknown>;

/** 剥掉 codex 给命令套的 shell 外壳:`/bin/bash -lc 'echo hi'` → `echo hi`(PowerShell -Command 同理)。 */
export function unwrapShellCommand(command: string): string {
  const cmd = String(command ?? '').trim();
  const m = /^(?:"([^"]*)"|(\S+))\s+(?:-l?c|-Command|\/c)\s+([\s\S]+)$/i.exec(cmd);
  if (!m) return cmd;
  // 外壳程序名必须像个 shell,别把普通命令的 -c 参数误剥
  const exe = (m[1] ?? m[2] ?? '').toLowerCase();
  if (!/(?:^|[\\/])(?:(?:ba|z|da|k)?sh|powershell|pwsh|cmd)(?:\.exe)?$/.test(exe)) return cmd;
  let body = m[3].trim();
  if (body.length >= 2 && body.startsWith("'") && body.endsWith("'")) {
    body = body.slice(1, -1).replace(/'\\''/g, "'");
  } else if (body.length >= 2 && body.startsWith('"') && body.endsWith('"')) {
    body = body.slice(1, -1).replace(/\\"/g, '"');
  }
  return body;
}

export type PlanStatus = 'pending' | 'in_progress' | 'completed';

/** Codex todo_list({text,completed})→ update_plan 形状;第一个未完成项推断为进行中。 */
export function todoItemsToPlan(items: { text: string; completed: boolean }[]): { step: string; status: PlanStatus }[] {
  let current = false;
  return (items ?? []).map((it) => {
    if (it.completed) return { step: it.text, status: 'completed' as const };
    if (!current) {
      current = true;
      return { step: it.text, status: 'in_progress' as const };
    }
    return { step: it.text, status: 'pending' as const };
  });
}

/** 已知不该当错误怼给用户的提示(实测):重连进度、WebSocket 回落 HTTPS、长线程提醒、
 * 换模型续聊提醒(非致命,回合照常跑;用户自己切的模型,不必红字警告)。 */
export function isNoiseMessage(message: string): boolean {
  return /^Reconnecting\.\.\./.test(message)
    || /^Falling back from WebSockets to HTTPS/i.test(message)
    || /^Heads up: Long threads/i.test(message)
    || /^This session was recorded with model .+ but is resuming with /i.test(message);
}

/** MCP 工具结果:文本块拼正文,图片块(mimeType + base64 data)转 data URI 一起带回。 */
function mcpResultText(item: Extract<ThreadItem, { type: 'mcp_tool_call' }>): { text: string; images: string[] } {
  if (item.error?.message) return { text: item.error.message, images: [] };
  const blocks = item.result?.content ?? [];
  const parts: string[] = [];
  const images: string[] = [];
  for (const b of blocks as unknown[]) {
    const x = b as AnyRecord;
    if (x?.type === 'text' && typeof x.text === 'string') parts.push(x.text);
    else if (x?.type === 'image') {
      // MCP ImageContent:{type:'image', data(base64), mimeType};不合规/过大的跳过
      const mime = typeof x.mimeType === 'string' ? x.mimeType : '';
      const data = typeof x.data === 'string' ? x.data.trim() : '';
      if (/^image\/(png|jpeg|jpg|gif|webp)$/i.test(mime) && data && data.length <= 5.5 * 1024 * 1024 && /^[A-Za-z0-9+/]+={0,2}$/.test(data)) {
        images.push(`data:${mime.toLowerCase() === 'image/jpg' ? 'image/jpeg' : mime.toLowerCase()};base64,${data}`);
      } else {
        parts.push('[图片]');
      }
    } else parts.push(JSON.stringify(x ?? ''));
  }
  if (parts.length === 0 && images.length > 0) return { text: '', images };
  if (parts.length === 0 && item.result?.structured_content != null) {
    return { text: JSON.stringify(item.result.structured_content), images };
  }
  return { text: parts.join('\n'), images };
}

function fileChangeSummary(changes: { path: string; kind: string }[]): string {
  const mark = (k: string) => (k === 'add' ? 'A' : k === 'delete' ? 'D' : 'M');
  return changes.map((c) => `${mark(c.kind)} ${c.path}`).join('\n');
}

export type MapperOptions = {
  /** toolId 前缀:codex 每个 exec 进程的 item id 都从 item_0 重新数,不加前缀会跨轮撞号 */
  idPrefix: string;
  /** file_change 完成时查补丁原文(读 rollout);拿不到返回 null,退回文件清单 */
  patchLookup?: (paths: string[]) => string | null;
};

/** 一轮(一次 codex exec)的事件映射器。 */
export class CodexTurnMapper {
  private readonly texts = new Map<string, string>();
  private readonly toolStarted = new Set<string>();
  private readonly toolDone = new Set<string>();
  /** 最近一条非噪音的顶层 error:turn.failed 带同一条消息时不重复发 */
  private lastError: string | null = null;
  /** 本轮最终回复(最后一条 agent_message):计划模式据此弹「批准计划」卡 */
  finalText = '';
  failed = false;
  failureMessage = '';
  usage: Extract<ThreadEvent, { type: 'turn.completed' }>['usage'] | null = null;
  /** 本轮 SDK 层看得到的拦截(MCP 调用被取消等);rollout 层的拦截由 runtime 另行补齐 */
  readonly deniedOutputs: string[] = [];
  /** 本轮 SDK 已出卡的命令(剥壳后):rollout 里被拦、SDK 却没出 item 的命令据此补卡 */
  readonly commands = new Set<string>();
  /** 本轮 SDK 已出卡的补丁涉及路径 */
  readonly patchedPaths = new Set<string>();
  /** 本轮已实时发出的生成图 call id / data URI 尾段:phase 收尾扫 rollout 时据此去重 */
  readonly generatedImageIds = new Set<string>();
  readonly generatedImageKeys = new Set<string>();

  constructor(private readonly opts: MapperOptions) {}

  /** 本轮已开工、还没收到结果的工具(看门狗判"忙碌静默"用)。 */
  openToolCount(): number {
    let n = 0;
    for (const id of this.toolStarted) if (!this.toolDone.has(id)) n += 1;
    return n;
  }

  private tid(item: { id: string }): string {
    return `${this.opts.idPrefix}:${item.id}`;
  }

  map(ev: ThreadEvent): ProtocolEvent[] {
    switch (ev.type) {
      case 'thread.started':
      case 'turn.started':
        return [];
      case 'turn.completed':
        this.usage = ev.usage;
        return [];
      case 'turn.failed': {
        this.failed = true;
        const msg = ev.error?.message ?? 'turn failed';
        this.failureMessage = msg;
        if (this.lastError === msg) return [];
        return [{ kind: 'error', content: msg }];
      }
      case 'error': {
        const msg = String(ev.message ?? '');
        if (!msg || isNoiseMessage(msg)) return [];
        this.lastError = msg;
        return [{ kind: 'error', content: msg }];
      }
      case 'item.started':
        return this.onItem(ev.item, 'started');
      case 'item.updated':
        return this.onItem(ev.item, 'updated');
      case 'item.completed':
        return this.onItem(ev.item, 'completed');
      default:
        return [];
    }
  }

  private toolUse(item: ThreadItem, toolName: string, toolInput: unknown): ProtocolEvent[] {
    const toolId = this.tid(item);
    if (this.toolStarted.has(toolId)) return [];
    this.toolStarted.add(toolId);
    return [{ kind: 'tool_use', toolId, toolName, toolInput }];
  }

  private toolResult(item: ThreadItem, content: string, isError: boolean, images?: string[]): ProtocolEvent[] {
    const toolId = this.tid(item);
    if (this.toolDone.has(toolId)) return [];
    this.toolDone.add(toolId);
    return [{ kind: 'tool_result', toolId, content, isError, ...(images && images.length ? { images } : {}) }];
  }

  private onItem(item: ThreadItem, phase: 'started' | 'updated' | 'completed'): ProtocolEvent[] {
    if (!item || typeof item !== 'object') return [];
    switch (item.type) {
      case 'agent_message':
        return this.streamed(item.id, item.text ?? '', phase, 'text');
      case 'reasoning':
        return this.streamed(item.id, item.text ?? '', phase, 'thinking');
      case 'command_execution': {
        const command = unwrapShellCommand(item.command);
        this.commands.add(command);
        const out = this.toolUse(item, 'Bash', { command });
        if (phase !== 'completed') return out;
        const failed = item.status === 'failed' || (typeof item.exit_code === 'number' && item.exit_code !== 0);
        let body = item.aggregated_output ?? '';
        if (failed && typeof item.exit_code === 'number') {
          body = body ? `${body.replace(/\s+$/, '')}\n[exit code ${item.exit_code}]` : `[exit code ${item.exit_code}]`;
        }
        return [...out, ...this.toolResult(item, body, failed)];
      }
      case 'file_change': {
        const changes = Array.isArray(item.changes) ? item.changes : [];
        for (const c of changes) this.patchedPaths.add(c.path);
        const summary = fileChangeSummary(changes);
        const out = this.toolUse(item, 'apply_patch', { file_path: summary, changes });
        if (phase !== 'completed') return out;
        const failed = item.status === 'failed';
        const patch = this.opts.patchLookup?.(changes.map((c) => c.path)) ?? null;
        return [...out, ...this.toolResult(item, patch ?? summary, failed)];
      }
      case 'mcp_tool_call': {
        const name = `mcp__${item.server}__${item.tool}`;
        const out = this.toolUse(item, name, item.arguments ?? {});
        if (phase !== 'completed') return out;
        const { text, images } = mcpResultText(item);
        const failed = item.status === 'failed' || Boolean(item.error);
        if (failed && item.error?.message) this.deniedOutputs.push(item.error.message);
        return [...out, ...this.toolResult(item, text, failed, images)];
      }
      case 'web_search': {
        const out = this.toolUse(item, 'WebSearch', { query: item.query });
        if (phase !== 'completed') return out;
        return [...out, ...this.toolResult(item, `已搜索:${item.query}`, false)];
      }
      case 'todo_list': {
        // 计划面板取最近一次 update_plan:同一 toolId 每次更新都重发 tool_use,App reducer 原地替换入参
        const toolId = this.tid(item);
        const plan = todoItemsToPlan(Array.isArray(item.items) ? item.items : []);
        this.toolStarted.add(toolId);
        const out: ProtocolEvent[] = [{ kind: 'tool_use', toolId, toolName: 'update_plan', toolInput: { plan } }];
        if (phase === 'completed') out.push(...this.toolResult(item, '计划已更新', false));
        return out;
      }
      case 'error': {
        if (phase !== 'completed') return [];
        const msg = String(item.message ?? '');
        if (!msg || isNoiseMessage(msg)) return [];
        return [{ kind: 'error', content: msg }];
      }
      default: {
        // SDK 新增的 item 类型(协作代理等):通用工具卡兜底,别静默丢
        const anyItem = item as unknown as AnyRecord;
        const fake = anyItem as unknown as ThreadItem;
        if (anyItem.type === 'collab_tool_call') return this.collab(anyItem, fake, phase);
        if (anyItem.type === 'image_generation') return this.imageGeneration(anyItem, fake, phase);
        if (anyItem.type === 'image_view' || anyItem.type === 'ImageView') return this.imageView(anyItem, fake, phase);
        const { id: _id, type, ...rest } = anyItem;
        const out = this.toolUse(fake, String(type ?? 'item'), rest);
        if (phase !== 'completed') return out;
        const status = String(anyItem.status ?? '');
        return [...out, ...this.toolResult(fake, JSON.stringify(rest), status === 'failed')];
      }
    }
  }

  /**
   * 生成图片(SDK ThreadItem 无此类型,exec 运行时发 image_generation item:
   * {id,status,revised_prompt,result(base64),saved_path?})。completed 且
   * result 是合规图片 → assistant text 事件带 images(data URI),App 内联
   * 显示、落库进 meta 历史可回显。没有 result(只有 saved_path)时不在这里
   * 猜路径:phase 收尾扫 rollout 补发;两者皆无才退回通用工具卡,不静默丢。
   */
  private imageGeneration(it: AnyRecord, fake: ThreadItem, phase: 'started' | 'updated' | 'completed'): ProtocolEvent[] {
    if (phase !== 'completed') return [];
    const status = String(it.status ?? '');
    const imageField = (it.image ?? {}) as AnyRecord;
    const dataUri = status === 'failed' || status === 'error'
      ? null
      : generatedImageDataUri(it.result) ?? generatedImageDataUri(imageField.result);
    if (!dataUri) {
      if (typeof it.saved_path === 'string' && it.saved_path) return []; // rollout 补发
      const { id: _id, type, ...rest } = it;
      const out = this.toolUse(fake, String(type ?? 'image_generation'), rest);
      return [...out, ...this.toolResult(fake, JSON.stringify(rest), status === 'failed')];
    }
    const id = String(it.id ?? it.call_id ?? '');
    if (id) this.generatedImageIds.add(id);
    this.generatedImageKeys.add(dataUri.slice(-64));
    return [{ kind: 'text', role: 'assistant', content: '', images: [dataUri] }];
  }

  /**
   * 查看图片(exec 流里的 image_view item:{id, path})。SDK 类型里还没有,
   * 落到通用分支会变成一坨 JSON 文本,手机上根本看不到图。
   * 这里读本地文件转 data URI 附在 tool_result.images 上,App 过程卡片直接出缩略图。
   */
  private imageView(it: AnyRecord, fake: ThreadItem, phase: 'started' | 'updated' | 'completed'): ProtocolEvent[] {
    if (phase !== 'completed') return [];
    const path = typeof it.path === 'string' ? it.path : '';
    const uri = path ? localImageToDataUri(path) : null;
    const out = this.toolUse(fake, '查看图片', { path: path ? localPathFromRef(path) : '' });
    return [...out, ...this.toolResult(fake, uri ? '' : path, false, uri ? [uri] : undefined)];
  }

  /**
   * 多代理协作(SDK 类型里还没有,实测 0.146.1 发 collab_tool_call):
   * spawn_agent → 'Task' 卡(App 的子代理面板按 Task/Agent 聚合);wait_agent/send_input/close_agent 照常成卡。
   */
  private collab(it: AnyRecord, fake: ThreadItem, phase: 'started' | 'updated' | 'completed'): ProtocolEvent[] {
    const tool = String(it.tool ?? 'collab');
    const receivers = Array.isArray(it.receiver_thread_ids) ? (it.receiver_thread_ids as unknown[]).map(String) : [];
    const out = tool === 'spawn_agent'
      ? this.toolUse(fake, 'Task', { description: String(it.prompt ?? '') || '子代理', subagent_type: 'Codex', ...(typeof it.model === 'string' && it.model ? { model: it.model } : {}) })
      : this.toolUse(fake, tool, { prompt: it.prompt ?? undefined, targets: receivers });
    if (phase !== 'completed') return out;
    const states = (it.agents_states ?? {}) as Record<string, { status?: string; message?: string | null }>;
    const lines = Object.entries(states).map(([id, st]) => `${id}: ${st?.status ?? ''}${st?.message ? ` — ${st.message}` : ''}`);
    const body = lines.length ? lines.join('\n') : (receivers.length ? receivers.join('\n') : tool);
    return [...out, ...this.toolResult(fake, body, it.status === 'failed')];
  }

  /** 文本类 item:updated 带增量就发 delta;completed 发整段(App 收到整段会清掉流式缓冲)。 */
  private streamed(id: string, text: string, phase: 'started' | 'updated' | 'completed', kind: 'text' | 'thinking'): ProtocolEvent[] {
    const prev = this.texts.get(id) ?? '';
    if (phase !== 'completed') {
      if (text.length > prev.length && text.startsWith(prev)) {
        this.texts.set(id, text);
        const delta = text.slice(prev.length);
        return [kind === 'text' ? { kind: 'stream_delta', content: delta } : { kind: 'thinking_delta', content: delta }];
      }
      return [];
    }
    this.texts.set(id, text);
    if (!text.trim()) return [];
    if (kind === 'text') {
      this.finalText = text;
      return [{ kind: 'text', role: 'assistant', content: text }];
    }
    return [{ kind: 'thinking', content: text }];
  }
}

export type UsageDelta = {
  inputTokens: number;
  outputTokens: number;
  cacheReadInputTokens: number;
  cacheCreationInputTokens: number;
};

type Totals = { input_tokens: number; cached_input_tokens: number; cache_write_input_tokens?: number; output_tokens: number };

/**
 * turn.completed.usage 是整条线程的累计值(实测:resume 后数字接着上一轮往上加),
 * 本轮用量 = 本次累计 − 上轮末累计。口径换成 Claude-Flutter 的:inputTokens 不含缓存命中
 * (OpenAI 的 input_tokens 含 cached,要减掉),cacheRead = cached_input_tokens。
 */
export function usageDelta(cur: Totals, prev: Totals | null | undefined): UsageDelta {
  const sub = (a: number, b: number | undefined) => Math.max(0, (a || 0) - (b || 0));
  const p = prev ?? { input_tokens: 0, cached_input_tokens: 0, cache_write_input_tokens: 0, output_tokens: 0 };
  // 累计值倒退(压缩/换线程后被重置)时不能减出负数:按本次值本身算
  const reset = (cur.input_tokens || 0) < (p.input_tokens || 0);
  const base = reset ? { input_tokens: 0, cached_input_tokens: 0, cache_write_input_tokens: 0, output_tokens: 0 } : p;
  const input = sub(cur.input_tokens, base.input_tokens);
  const cached = sub(cur.cached_input_tokens, base.cached_input_tokens);
  const write = sub(cur.cache_write_input_tokens ?? 0, base.cache_write_input_tokens ?? 0);
  return {
    inputTokens: Math.max(0, input - cached - write),
    outputTokens: sub(cur.output_tokens, base.output_tokens),
    cacheReadInputTokens: cached,
    cacheCreationInputTokens: write,
  };
}
