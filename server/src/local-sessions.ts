// 本地 Codex 会话导入器:扫描 ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl,
// 转成 sessions + messages 行,让手机端能看到电脑上的真实旧对话(对齐 Claude-Flutter 的
// ~/.claude/projects 导入)。rollout 行 → ProtocolEvent 的口径与实时映射(codex-transform)一致:
// exec_command → Bash、apply_patch → apply_patch(结果为补丁 diff)、update_plan、spawn_agent → Task …
// 解析规则参考原 codex-flutter server 的 codex-sessions.provider.ts,并用 codex-cli 0.146.1 实测
// 生成的 rollout 校对(session_meta / event_msg user_message / response_item message|reasoning|
// function_call|function_call_output|custom_tool_call|custom_tool_call_output / token_count)。
// 幂等:以 provider_session_id(= threadId)判重,已入库/删过(墓碑)的会话不再导入。
import fs from 'node:fs';
import path from 'node:path';

import { appendOutbound, createSession, getSession, getSessionByProviderSessionId, listTombstonedProviderSessionIds, type Db } from './db.js';
import type { ProtocolEvent } from './protocol/types.js';
import {
  codexHome, sessionsDir, listRolloutFiles, threadIdFromFile, findRolloutPath, readAllRolloutLines,
  cleanExecOutput, patchFiles, generatedImagesFromLines, localImageToDataUri, localPathFromRef,
} from './protocol/rollout.js';
import { PLAN_PREFIX, PLAN_APPROVED_PROMPT, ESCALATED_PROMPT, COMPACT_PROMPT } from './protocol/codex-options.js';
import { unwrapShellCommand } from './protocol/codex-transform.js';

type AnyRecord = Record<string, unknown>;

/** 服务端自己注入的续跑提示:实时流里不显示为用户气泡,导入历史时同样隐藏。 */
const INTERNAL_PROMPTS = [PLAN_APPROVED_PROMPT, ESCALATED_PROMPT, COMPACT_PROMPT];
const EXEC_TOOLS = new Set(['exec_command', 'shell_command', 'shell', 'local_shell']);
/** 协作编排的内部工具:不单独成卡(spawn_agent 才是子代理本体) */
const HIDDEN_TOOLS = new Set(['tool_search', 'write_stdin']);
const MAX_INLINE_IMAGE = 3 * 1024 * 1024;

function str(v: unknown): string {
  return typeof v === 'string' ? v : '';
}

function textOfContent(content: unknown): string {
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return '';
  return content
    .map((c) => {
      const x = (c ?? {}) as AnyRecord;
      return (x.type === 'output_text' || x.type === 'input_text' || x.type === 'text') && typeof x.text === 'string' ? x.text : '';
    })
    .filter(Boolean)
    .join('\n');
}

function parseArgs(raw: unknown): AnyRecord {
  if (raw && typeof raw === 'object' && !Array.isArray(raw)) return raw as AnyRecord;
  try {
    const v = JSON.parse(String(raw ?? '{}')) as unknown;
    return v && typeof v === 'object' && !Array.isArray(v) ? (v as AnyRecord) : { input: raw };
  } catch {
    return { input: String(raw ?? '') };
  }
}

/** 本地图片路径 → data URI(App 气泡直接回显);太大/读不到跳过。 */
function imageToDataUri(file: string): string | null {
  try {
    const st = fs.statSync(file);
    if (!st.isFile() || st.size > MAX_INLINE_IMAGE) return null;
    const ext = path.extname(file).toLowerCase().replace('.', '');
    const mime = ext === 'jpg' || ext === 'jpeg' ? 'image/jpeg' : ext === 'png' ? 'image/png' : ext === 'gif' ? 'image/gif' : ext === 'webp' ? 'image/webp' : '';
    if (!mime) return null;
    return `data:${mime};base64,${fs.readFileSync(file).toString('base64')}`;
  } catch {
    return null;
  }
}

/** 用户消息正文清洗:剥计划模式前缀;服务端注入的续跑提示整条隐藏(返回 null)。 */
export function cleanUserMessage(text: string): string | null {
  let t = text.replace(/\s+$/, '');
  if (t.startsWith(PLAN_PREFIX.trimEnd())) t = t.slice(PLAN_PREFIX.trimEnd().length).replace(/^\s+/, '');
  for (const p of INTERNAL_PROMPTS) if (t.startsWith(p)) return null;
  return t;
}

/**
 * 整份 rollout → ProtocolEvent[](有状态:call_id 配对工具调用与输出)。
 * 只产出 App 能渲染的 kind(text/thinking/tool_use/tool_result/error)。
 */
export function normalizeRollout(lines: AnyRecord[], opts: { withTimestamps?: boolean } = {}): ProtocolEvent[] {
  const out: ProtocolEvent[] = [];
  const calls = new Map<string, { name: string; patch?: string }>();
  // 生成图:response_item 与 event_msg 同图双记,按 id 去重只出一行
  const generatedSeen = new Set<string>();
  const pushGenerated = (line: AnyRecord): void => {
    for (const img of generatedImagesFromLines([line])) {
      if (generatedSeen.has(img.id) || generatedSeen.has(img.dataUri.slice(-64))) continue;
      generatedSeen.add(img.id);
      generatedSeen.add(img.dataUri.slice(-64));
      push(line, { kind: 'text', role: 'assistant', content: '', images: [img.dataUri] });
    }
  };
  // 重载时保留 rollout 原始时间戳(行首 timestamp),不让全部消息变成"刚刚"
  const push = (line: AnyRecord, ev: ProtocolEvent): void => {
    if (opts.withTimestamps && typeof line.timestamp === 'string' && !Number.isNaN(Date.parse(line.timestamp))
      && (ev.kind === 'text' || ev.kind === 'thinking' || ev.kind === 'tool_use' || ev.kind === 'tool_result' || ev.kind === 'error')) {
      (ev as { createdAt?: string }).createdAt = line.timestamp;
    }
    out.push(ev);
  };
  for (const line of lines) {
    const p = (line.payload ?? {}) as AnyRecord;
    if (line.type === 'event_msg') {
      if (p.type === 'user_message' && (!p.kind || p.kind === 'plain')) {
        const text = cleanUserMessage(str(p.message));
        if (text === null) continue;
        const images: string[] = [];
        for (const img of Array.isArray(p.images) ? p.images : []) {
          if (typeof img === 'string' && img.startsWith('data:image/')) images.push(img);
        }
        for (const img of Array.isArray(p.local_images) ? p.local_images : []) {
          const uri = typeof img === 'string' ? imageToDataUri(img) : null;
          if (uri) images.push(uri);
        }
        if (text.trim() || images.length) {
          push(line, { kind: 'text', role: 'user', content: text, ...(images.length ? { images } : {}) });
        }
      } else if (p.type === 'item_completed') {
        // 过程图片:Codex 的 view_image 落 event_msg item_completed / ImageView {id, path}。
        // 读本地文件转 data URI 挂到工具卡上,手机端过程里直接看到缩略图。
        const it = (p.item ?? {}) as AnyRecord;
        if (it.type === 'ImageView' && typeof it.path === 'string' && it.path) {
          const id = str(it.id) || `img-${out.length}`;
          const uri = localImageToDataUri(it.path);
          const shown = localPathFromRef(it.path);
          push(line, { kind: 'tool_use', toolId: id, toolName: '查看图片', toolInput: { path: shown } });
          push(line, { kind: 'tool_result', toolId: id, content: uri ? '' : shown, isError: false, ...(uri ? { images: [uri] } : {}) });
        }
      } else if (p.type === 'image_generation_end') {
        pushGenerated(line);
      } else if (p.type === 'task_complete') {
        const err = (p.error ?? null) as AnyRecord | null;
        if (err && typeof err.message === 'string' && err.message) push(line, { kind: 'error', content: err.message });
      }
      continue;
    }
    if (line.type !== 'response_item') continue;
    switch (p.type) {
      case 'message': {
        if (p.role !== 'assistant') break;
        const text = textOfContent(p.content);
        if (text.trim()) push(line, { kind: 'text', role: 'assistant', content: text });
        break;
      }
      case 'reasoning': {
        const summary = Array.isArray(p.summary)
          ? (p.summary as AnyRecord[]).map((s) => str(s?.text)).filter(Boolean).join('\n')
          : '';
        if (summary.trim()) push(line, { kind: 'thinking', content: summary });
        break;
      }
      case 'function_call': {
        const name = str(p.name);
        const callId = str(p.call_id);
        const ns = str(p.namespace);
        if (HIDDEN_TOOLS.has(name)) {
          calls.set(callId, { name: '__hidden' });
          break;
        }
        const args = parseArgs(p.arguments);
        let toolName = name;
        let toolInput: unknown = args;
        if (EXEC_TOOLS.has(name)) {
          const cmd = args.cmd ?? args.command;
          toolName = 'Bash';
          toolInput = { command: Array.isArray(cmd) ? unwrapShellCommand(cmd.join(' ')) : String(cmd ?? '') };
        } else if (name === 'spawn_agent') {
          toolName = 'Task';
          toolInput = { description: str(args.message) || str(args.task_name) || '子代理', subagent_type: 'Codex', ...(args.model ? { model: args.model } : {}) };
        } else if (ns.startsWith('mcp__')) {
          toolName = `${ns}__${name}`;
        }
        calls.set(callId, { name: toolName });
        push(line, { kind: 'tool_use', toolId: callId, toolName, toolInput });
        break;
      }
      case 'custom_tool_call': {
        const name = str(p.name);
        const callId = str(p.call_id);
        const input = str(p.input);
        if (name === 'apply_patch') {
          const changes = patchFiles(input);
          const summary = changes.map((c) => `${c.kind === 'add' ? 'A' : c.kind === 'delete' ? 'D' : 'M'} ${c.path}`).join('\n');
          calls.set(callId, { name, patch: input });
          push(line, { kind: 'tool_use', toolId: callId, toolName: 'apply_patch', toolInput: { file_path: summary, changes } });
        } else {
          calls.set(callId, { name });
          push(line, { kind: 'tool_use', toolId: callId, toolName: name, toolInput: { input } });
        }
        break;
      }
      case 'function_call_output':
      case 'custom_tool_call_output': {
        const callId = str(p.call_id);
        const call = calls.get(callId);
        if (!call || call.name === '__hidden') break;
        const raw = typeof p.output === 'string' ? p.output : textOfContent(p.output) || JSON.stringify(p.output ?? '');
        const { body, exitCode } = cleanExecOutput(raw);
        if (call.name === 'apply_patch') {
          const okPatch = exitCode === 0 || /^Success\./m.test(body);
          push(line, { kind: 'tool_result', toolId: callId, content: okPatch && call.patch ? call.patch : body, isError: !okPatch });
        } else if (call.name === 'Bash') {
          const failed = exitCode !== null && exitCode !== 0;
          push(line, { kind: 'tool_result', toolId: callId, content: failed ? `${body.replace(/\s+$/, '')}\n[exit code ${exitCode}]` : body, isError: failed });
        } else {
          push(line, { kind: 'tool_result', toolId: callId, content: body, isError: false });
        }
        break;
      }
      case 'image_generation_call': {
        pushGenerated(line);
        break;
      }
      case 'web_search_call': {
        const action = (p.action ?? {}) as AnyRecord;
        const query = str(action.query) || (Array.isArray(action.queries) ? (action.queries as unknown[]).map(String).join(' / ') : '');
        const id = str(p.id) || `ws-${out.length}`;
        push(line, { kind: 'tool_use', toolId: id, toolName: 'WebSearch', toolInput: { query } });
        push(line, { kind: 'tool_result', toolId: id, content: `已搜索:${query}`, isError: false });
        break;
      }
      default:
        break;
    }
  }
  return out;
}

// ---------------------------------------------------------------- 转录活跃度

/**
 * 这个会话的 rollout **最近还在写** = 电脑端 Codex 正在跑它(不经本服务的回合,
 * runs 表停在上一轮的状态)。窗口 120s:长思考/长命令期间 rollout 会安静一会儿。
 */
export function isTranscriptActive(
  providerId: string | null | undefined,
  opts?: { sessionsDir?: string; withinMs?: number; now?: number },
): boolean {
  if (!providerId) return false;
  // 列表逐行调用:找不到的(已删/已归档)5s 内不重复全盘扫描;真在写的文件早已进路径缓存
  const file = findRolloutPath(providerId, opts?.sessionsDir ?? sessionsDir(), { maxScanAgeMs: 5000 });
  if (!file) return false;
  try {
    const st = fs.statSync(file);
    return (opts?.now ?? Date.now()) - st.mtimeMs < (opts?.withinMs ?? 120_000);
  } catch {
    return false;
  }
}

// ---------------------------------------------------------------- rollout 元数据

type Meta = { id: string; cwd: string; parentId: string | null; nickname: string; role: string; depth: number; isSubagent: boolean };

/** 读文件首行(session_meta):分块读到第一个换行为止,上限 maxBytes;读不全返回 null。 */
function readFirstLine(file: string, maxBytes = 4 * 1024 * 1024): string | null {
  let fd: number | undefined;
  try {
    fd = fs.openSync(file, 'r');
    const chunks: Buffer[] = [];
    let total = 0;
    const buf = Buffer.alloc(64 * 1024);
    while (total < maxBytes) {
      const n = fs.readSync(fd, buf, 0, buf.length, total);
      if (n <= 0) break;
      const nl = buf.subarray(0, n).indexOf(0x0a);
      if (nl >= 0) {
        chunks.push(Buffer.from(buf.subarray(0, nl)));
        return Buffer.concat(chunks).toString('utf8');
      }
      chunks.push(Buffer.from(buf.subarray(0, n)));
      total += n;
    }
    // 没换行:整份文件就一行(刚写完首行)也算数;超上限放弃
    return total < maxBytes && total > 0 ? Buffer.concat(chunks).toString('utf8') : null;
  } catch {
    return null;
  } finally {
    if (fd !== undefined) fs.closeSync(fd);
  }
}

/**
 * session_meta 解析结果按路径缓存:首行写下后不再变,而会话列表(子代理计数)/子代理面板
 * 每次都要扫全盘 rollout —— 不缓存的话每个文件都要重读几十 KB 的 base_instructions。
 * 只缓存成功结果(新文件首行可能还没写完)。
 */
const metaCache = new Map<string, Meta>();

function readMeta(file: string): Meta | null {
  const cached = metaCache.get(file);
  if (cached) return cached;
  const meta = parseMeta(readFirstLine(file));
  if (meta) metaCache.set(file, meta);
  return meta;
}

function parseMeta(first: string | null): Meta | null {
  if (!first) return null;
  try {
    const obj = JSON.parse(first) as AnyRecord;
    if (obj.type !== 'session_meta') return null;
    const p = (obj.payload ?? {}) as AnyRecord;
    const id = str(p.id);
    if (!id) return null;
    const source = p.source;
    const spawn = (source && typeof source === 'object' ? ((source as AnyRecord).subagent as AnyRecord | undefined)?.thread_spawn : undefined) as AnyRecord | undefined;
    const isSubagent = p.thread_source === 'subagent' || (typeof source === 'object' && source !== null && 'subagent' in source);
    return {
      id,
      cwd: str(p.cwd),
      parentId: str(p.parent_thread_id) || str(spawn?.parent_thread_id) || null,
      nickname: str(p.agent_nickname) || str(spawn?.agent_nickname),
      role: str(spawn?.agent_role),
      depth: typeof spawn?.depth === 'number' ? spawn.depth : 1,
      isSubagent,
    };
  } catch {
    return null;
  }
}

/** ~/.codex/session_index.jsonl → threadId→thread_name(Codex 自己生成的会话名)。 */
function readIndexNames(file = path.join(codexHome(), 'session_index.jsonl')): Map<string, string> {
  const map = new Map<string, string>();
  try {
    for (const line of fs.readFileSync(file, 'utf8').split(/\r?\n/)) {
      if (!line.trim()) continue;
      try {
        const o = JSON.parse(line) as AnyRecord;
        if (typeof o.id === 'string' && typeof o.thread_name === 'string' && o.thread_name.trim()) map.set(o.id, o.thread_name);
      } catch { /* 坏行跳过 */ }
    }
  } catch { /* 没有索引文件 */ }
  return map;
}

function normalizeTitle(raw: string | undefined, fallback: string): string {
  const t = (raw ?? '').replace(/\s+/g, ' ').trim();
  return t ? t.slice(0, 120) : fallback;
}

// ---------------------------------------------------------------- 重载

/**
 * 完整重载:按 provider_session_id 找 rollout,按文件行序**整体重建**消息(rollout 是权威真相,
 * 顺序天然正确、同文消息不丢)。会话正在本服务上跑时跳过(实时流权威,防 seq 锁步错位)。
 *
 * 数据安全:先把替代消息全部构建好再换;rollout 缺失/为空/损坏(有坏行且重建
 * 结果比现有内容还少)时保留现有消息并回报失败,绝不先删后建把历史删光。
 * 现有控制事件(usage/complete/session_created/context_compacted,rollout 重建
 * 不产出)与原始时间戳一并保留:控制事件按原序接在重建内容之后重新编号。
 */
export type ReloadResult = { merged: number; ok?: boolean; error?: string };

const CONTROL_KINDS = new Set(['usage', 'complete', 'session_created', 'context_compacted']);

export function reloadSessionTranscript(
  db: Db, sessionId: string,
  opts: { sessionsDir?: string; isRunning?: boolean } = {},
): ReloadResult {
  const session = getSession(db, sessionId);
  // OpenCode 没有 Codex rollout:DB 历史即权威,重载是 no-op(merged=0),绝不拿
  // provider id 去扫 ~/.codex 把别人的转录盖进来。
  if (session && session.engine !== 'codex') return { merged: 0, ok: true };
  if (!session?.provider_session_id) return { merged: 0 };
  if (opts.isRunning) return { merged: 0 };
  const existing = db.prepare('SELECT * FROM messages WHERE session_id=? ORDER BY seq')
    .all(sessionId) as Array<{
      id: string; seq: number; kind: string; role: string | null;
      content: string; meta: string | null; created_at: string;
    }>;
  const file = findRolloutPath(session.provider_session_id, opts.sessionsDir ?? sessionsDir());
  if (!file) {
    return existing.length
      ? { merged: 0, ok: false, error: '找不到 Codex 转录文件,已保留现有消息' }
      : { merged: 0 };
  }
  // 先构建替代集:逐行解析并统计坏行,构建完成前不动现有消息
  let lines: AnyRecord[] = [];
  let corrupt = 0;
  try {
    for (const raw of fs.readFileSync(file, 'utf8').split(/\r?\n/)) {
      const t = raw.trim();
      if (!t) continue;
      try {
        const v = JSON.parse(t) as unknown;
        if (v && typeof v === 'object' && !Array.isArray(v)) lines.push(v as AnyRecord);
        else corrupt += 1;
      } catch {
        corrupt += 1;
      }
    }
  } catch {
    return existing.length
      ? { merged: 0, ok: false, error: 'Codex 转录文件读取失败,已保留现有消息' }
      : { merged: 0 };
  }
  const events = normalizeRollout(lines, { withTimestamps: true });
  const existingContent = existing.filter((m) => !CONTROL_KINDS.has(m.kind)).length;
  if (events.length === 0 && existing.length > 0) {
    return { merged: 0, ok: false, error: 'Codex 转录为空或损坏,已保留现有消息' };
  }
  if (corrupt > 0 && events.length < existingContent) {
    return { merged: 0, ok: false, error: 'Codex 转录损坏(重建结果少于现有消息),已保留现有消息' };
  }
  const controls = existing.filter((m) => CONTROL_KINDS.has(m.kind));
  db.transaction(() => {
    db.prepare('DELETE FROM messages WHERE session_id=?').run(sessionId);
    let seq = 0;
    for (const ev of events) {
      seq += 1;
      appendOutbound(db, sessionId, { seq, ...ev });
    }
    // 控制事件原样保留(id/内容/meta/原始时间),只换 seq 接在重建内容之后
    const ins = db.prepare('INSERT INTO messages(id,session_id,seq,kind,role,content,meta,created_at) VALUES(?,?,?,?,?,?,?,?)');
    for (const m of controls) {
      seq += 1;
      ins.run(m.id, sessionId, seq, m.kind, m.role, m.content, m.meta, m.created_at);
    }
  })();
  const after = events.length + controls.length;
  return { merged: after - existing.length };
}

// ---------------------------------------------------------------- 子代理(只读虚拟会话)

export type SubagentSummary = {
  agentId: string;
  agentType: string;
  description: string;
  toolUseId: string;
  spawnDepth: number;
  model: string;
  bytes: number;
  updatedAt: string;
};

/** 从 rollout 头部采样模型(turn_context.model)。 */
function sampleModel(file: string): string {
  let fd: number | undefined;
  try {
    fd = fs.openSync(file, 'r');
    const buf = Buffer.alloc(512 * 1024);
    const n = fs.readSync(fd, buf, 0, buf.length, 0);
    return buf.toString('utf8', 0, n).match(/"type":"turn_context","payload":\{[^\n]*?"model":"([^"]+)"/)?.[1] ?? '';
  } catch {
    return '';
  } finally {
    if (fd !== undefined) fs.closeSync(fd);
  }
}

function firstUserMessage(file: string): string {
  for (const l of readAllRolloutLines(file)) {
    const p = (l.payload ?? {}) as AnyRecord;
    if (l.type === 'event_msg' && p.type === 'user_message' && typeof p.message === 'string') return p.message.trim();
  }
  return '';
}

/**
 * 子代理列表:Codex 的子代理是独立线程(rollout 的 session_meta 带 parent_thread_id /
 * source.subagent.thread_spawn,实测 0.146.1)。按父线程 id 找出来,只读展示。
 */
export function listSubagents(db: Db, sessionId: string, opts: { sessionsDir?: string } = {}): SubagentSummary[] {
  const session = getSession(db, sessionId);
  if (session && session.engine !== 'codex') return []; // 子代理面板是 Codex rollout 概念
  const parent = session?.provider_session_id;
  if (!parent) return [];
  const rows: SubagentSummary[] = [];
  for (const f of listRolloutFiles(opts.sessionsDir ?? sessionsDir())) {
    const meta = readMeta(f);
    if (!meta?.isSubagent || meta.parentId !== parent) continue;
    let bytes = 0;
    let updatedAt = '';
    try {
      const st = fs.statSync(f);
      bytes = st.size;
      updatedAt = st.mtime.toISOString();
    } catch { /* 元数据留空 */ }
    rows.push({
      agentId: meta.id,
      agentType: meta.role || meta.nickname || 'Codex',
      description: firstUserMessage(f).slice(0, 200) || meta.nickname,
      toolUseId: '',
      spawnDepth: meta.depth,
      model: sampleModel(f),
      bytes,
      updatedAt,
    });
  }
  rows.sort((a, b) => b.updatedAt.localeCompare(a.updatedAt) || a.agentId.localeCompare(b.agentId));
  return rows;
}

/** 子代理转录(只读):agentId = 子线程 id;必须确实是本会话的子代理,防越权读别的线程。 */
export function readSubagentTranscript(
  db: Db, sessionId: string, agentId: string,
  opts: { sessionsDir?: string } = {},
): Array<{ seq: number } & ProtocolEvent> {
  if (!/^[A-Za-z0-9_-]+$/.test(agentId)) return [];
  const session = getSession(db, sessionId);
  if (session && session.engine !== 'codex') return [];
  if (!session?.provider_session_id) return [];
  const file = findRolloutPath(agentId, opts.sessionsDir ?? sessionsDir());
  if (!file) return [];
  const meta = readMeta(file);
  if (!meta?.isSubagent || meta.parentId !== session.provider_session_id) return [];
  return normalizeRollout(readAllRolloutLines(file)).map((ev, i) => ({ seq: i + 1, ...ev }) as { seq: number } & ProtocolEvent);
}

let subagentCountCache: { at: number; counts: Map<string, number> } | null = null;

/** 全盘子代理数量索引(30s 缓存):会话列表的「子代理 N」信号,按父 threadId 键。 */
export function subagentCounts(opts: { sessionsDir?: string } = {}): Map<string, number> {
  if (subagentCountCache && Date.now() - subagentCountCache.at < 30_000) return subagentCountCache.counts;
  const counts = new Map<string, number>();
  for (const f of listRolloutFiles(opts.sessionsDir ?? sessionsDir())) {
    const meta = readMeta(f);
    if (meta?.isSubagent && meta.parentId) counts.set(meta.parentId, (counts.get(meta.parentId) ?? 0) + 1);
  }
  subagentCountCache = { at: Date.now(), counts };
  return counts;
}

// ---------------------------------------------------------------- 导入

export type ImportResult = { imported: number; skipped: number };

/**
 * 扫描 ~/.codex/sessions,把未导入的顶层会话写进 SQLite(子代理线程跳过,它们挂在父会话的子代理面板)。
 * 幂等:provider_session_id 已存在/有墓碑则跳过。单文件失败不中断整体。
 */
export function importLocalSessions(db: Db, opts: { sessionsDir?: string; projectsDir?: string } = {}): ImportResult {
  const root = opts.sessionsDir ?? opts.projectsDir ?? sessionsDir();
  const names = readIndexNames();
  const tombstones = listTombstonedProviderSessionIds(db);
  let imported = 0;
  let skipped = 0;
  for (const file of listRolloutFiles(root)) {
    const stem = threadIdFromFile(file);
    if (stem && (tombstones.has(stem) || getSessionByProviderSessionId(db, stem))) {
      skipped += 1;
      continue;
    }
    const meta = readMeta(file);
    if (!meta || meta.isSubagent || !meta.cwd) {
      skipped += 1;
      continue;
    }
    if (tombstones.has(meta.id) || getSessionByProviderSessionId(db, meta.id)) {
      skipped += 1;
      continue;
    }
    const lines = readAllRolloutLines(file);
    const events = normalizeRollout(lines);
    if (events.length === 0) {
      skipped += 1;
      continue;
    }
    let createdAt: string | undefined;
    let updatedAt: string | undefined;
    try {
      const st = fs.statSync(file);
      createdAt = st.birthtime.toISOString();
      updatedAt = st.mtime.toISOString();
    } catch { /* 用当前时间 */ }
    const firstUser = events.find((e) => e.kind === 'text' && e.role === 'user') as { content?: string } | undefined;
    const title = normalizeTitle(names.get(meta.id) ?? firstUser?.content, normalizeTitle(path.basename(meta.cwd), '本地会话'));
    const session = createSession(db, {
      engine: 'codex',
      title,
      cwd: meta.cwd,
      source: 'local',
      providerSessionId: meta.id,
      createdAt,
      updatedAt,
    });
    let seq = 0;
    for (const ev of events) {
      seq += 1;
      appendOutbound(db, session.id, { seq, ...ev });
    }
    imported += 1;
  }
  return { imported, skipped };
}
