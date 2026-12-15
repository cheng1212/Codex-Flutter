// Codex 转录(rollout)读取工具:~/.codex/sessions/YYYY/MM/DD/rollout-<时间>-<threadId>.jsonl。
//
// 为什么 runtime 还要读 rollout:codex exec 的 JSON 事件流(SDK ThreadEvent)信息不全 ——
// 实测(codex-cli 0.146.1 + 本地假 Responses 服务器):
//   - 被沙箱拒掉的 apply_patch、某些秒退命令**根本不出 item**,只在 rollout 里留 *_output;
//   - turn.completed.usage 是**整条线程累计**,不是本轮用量;真实上下文占用只在
//     token_count.last_token_usage 里;上下文窗口只在 token_count.model_context_window 里;
//   - file_change item 只有路径没有 diff,补丁原文只在 rollout 的 apply_patch 调用里;
//   - 自动/手动压缩只在 rollout 留 event_msg context_compacted。
// 所以每轮记下 rollout 起始偏移,轮中/轮后读增量补齐这些信息。全部同步小读,失败一律降级为空。
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { randomUUID } from 'node:crypto';

type AnyRecord = Record<string, unknown>;

/** Codex 数据根(与 CLI 同一个 CODEX_HOME 约定,测试可注入)。 */
export function codexHome(): string {
  return process.env.CODEX_HOME ?? path.join(os.homedir(), '.codex');
}

export function sessionsDir(): string {
  return path.join(codexHome(), 'sessions');
}

/** rollout 文件名 → threadId(文件名末尾 36 位 UUID)。不是 rollout 返回 null。 */
export function threadIdFromFile(file: string): string | null {
  const base = path.basename(file);
  const m = /^rollout-.*-([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl$/i.exec(base);
  return m ? m[1] : null;
}

/** 递归列出 sessions 下全部 rollout(新目录优先:日期目录倒序)。 */
export function listRolloutFiles(root = sessionsDir()): string[] {
  const out: string[] = [];
  if (!fs.existsSync(root)) return out;
  const stack = [root];
  while (stack.length > 0) {
    const dir = stack.pop()!;
    let entries: fs.Dirent[];
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      continue;
    }
    // 倒序压栈后弹出顺序 = 升序;这里要新的先出,所以按名字升序压栈
    entries.sort((a, b) => a.name.localeCompare(b.name));
    for (const e of entries) {
      const full = path.join(dir, e.name);
      if (e.isDirectory()) stack.push(full);
      else if (e.isFile() && e.name.endsWith('.jsonl') && e.name.startsWith('rollout-')) out.push(full);
    }
  }
  return out;
}

const pathCache = new Map<string, string>();
/** 最近一次全盘扫描(按根目录):给只读查询做"刚扫过就别再扫"的节流 */
let lastScan: { root: string; at: number } = { root: '', at: 0 };

/**
 * threadId → rollout 路径(命中缓存先验存在;未命中全扫一次并顺手灌满缓存)。
 * maxScanAgeMs:未命中时若同一根目录在这么久之内刚全扫过,直接判无、不再扫 ——
 * 会话列表逐行查活跃度时,rollout 已被删/归档的会话每行都会触发一次全盘扫描。
 * runtime 收尾等必须拿到新文件的调用不传(始终现扫)。
 */
export function findRolloutPath(
  threadId: string | null | undefined,
  root = sessionsDir(),
  opts: { maxScanAgeMs?: number } = {},
): string | null {
  if (!threadId) return null;
  const cached = pathCache.get(threadId);
  if (cached && fs.existsSync(cached)) return cached;
  if (opts.maxScanAgeMs !== undefined && lastScan.root === root && Date.now() - lastScan.at < opts.maxScanAgeMs) return null;
  let hit: string | null = null;
  for (const f of listRolloutFiles(root)) {
    const id = threadIdFromFile(f);
    if (!id) continue;
    pathCache.set(id, f);
    if (id === threadId) hit = f;
  }
  lastScan = { root, at: Date.now() };
  return hit;
}

/** 测试用:清路径缓存(fixtures 换目录时)。 */
export function clearRolloutPathCache(): void {
  pathCache.clear();
  lastScan = { root: '', at: 0 };
}

export function fileSize(file: string | null): number {
  if (!file) return 0;
  try {
    return fs.statSync(file).size;
  } catch {
    return 0;
  }
}

/** 从 offset 读到文件尾,按行解析 JSON(半行/坏行跳过)。 */
export function readLinesFrom(file: string | null, offset = 0, maxBytes = 8 * 1024 * 1024): AnyRecord[] {
  if (!file) return [];
  let fd: number | undefined;
  try {
    const size = fs.statSync(file).size;
    const start = Math.max(offset, size - maxBytes, 0);
    if (start >= size) return [];
    const buf = Buffer.alloc(size - start);
    fd = fs.openSync(file, 'r');
    fs.readSync(fd, buf, 0, buf.length, start);
    const text = buf.toString('utf8');
    const lines = text.split(/\r?\n/);
    // 从中间截起时第一行可能是半行:JSON.parse 失败自然丢弃
    return lines.map(parseLine).filter((x): x is AnyRecord => x !== null);
  } catch {
    return [];
  } finally {
    if (fd !== undefined) fs.closeSync(fd);
  }
}

export function readAllRolloutLines(file: string): AnyRecord[] {
  try {
    return fs.readFileSync(file, 'utf8').split(/\r?\n/).map(parseLine).filter((x): x is AnyRecord => x !== null);
  } catch {
    return [];
  }
}

function parseLine(line: string): AnyRecord | null {
  const t = line.trim();
  if (!t) return null;
  try {
    const v = JSON.parse(t) as unknown;
    return v && typeof v === 'object' && !Array.isArray(v) ? (v as AnyRecord) : null;
  } catch {
    return null;
  }
}

export type TokenTotals = {
  input_tokens: number;
  cached_input_tokens: number;
  cache_write_input_tokens: number;
  output_tokens: number;
  reasoning_output_tokens: number;
};

export type TokenInfo = {
  total: TokenTotals | null;
  /** 最后一次请求的用量:input_tokens(含缓存命中)= 当前真实上下文占用 */
  last: TokenTotals | null;
  contextWindow: number;
};

function totalsOf(v: unknown): TokenTotals | null {
  if (!v || typeof v !== 'object') return null;
  const u = v as AnyRecord;
  const n = (k: string) => (Number.isFinite(Number(u[k])) ? Number(u[k]) : 0);
  return {
    input_tokens: n('input_tokens'),
    cached_input_tokens: n('cached_input_tokens'),
    cache_write_input_tokens: n('cache_write_input_tokens'),
    output_tokens: n('output_tokens'),
    reasoning_output_tokens: n('reasoning_output_tokens'),
  };
}

/** 一批行里最后一个 token_count 快照;没有返回 null。 */
export function lastTokenInfo(lines: AnyRecord[]): TokenInfo | null {
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    const p = lines[i].payload as AnyRecord | undefined;
    if (lines[i].type !== 'event_msg' || p?.type !== 'token_count') continue;
    const info = p.info as AnyRecord | null | undefined;
    if (!info) continue;
    return {
      total: totalsOf(info.total_token_usage),
      last: totalsOf(info.last_token_usage),
      contextWindow: Number(info.model_context_window ?? 0) || 0,
    };
  }
  return null;
}

export type RateLimitWindow = {
  windowMinutes: number;
  usedPercent: number;
  remainingPercent: number;
  /** 重置时刻 ISO;rollout 没给/给坏值时 null */
  resetsAt: string | null;
};

export type RateLimitsSnapshot = {
  planType: string | null;
  /** 快照时刻(该 token_count 行的 timestamp)ISO;行上没有时 null */
  updatedAt: string | null;
  windows: RateLimitWindow[];
};

function rateWindowOf(v: unknown): RateLimitWindow | null {
  if (!v || typeof v !== 'object') return null;
  const w = v as AnyRecord;
  const used = Number(w.used_percent);
  const mins = Number(w.window_minutes);
  if (!Number.isFinite(used) || !Number.isFinite(mins) || mins <= 0) return null;
  const usedClamped = Math.min(100, Math.max(0, used));
  const resetsSec = Number(w.resets_at);
  return {
    windowMinutes: Math.round(mins),
    usedPercent: Math.round(usedClamped * 10) / 10,
    remainingPercent: Math.round((100 - usedClamped) * 10) / 10,
    resetsAt: Number.isFinite(resetsSec) && resetsSec > 0 ? new Date(resetsSec * 1000).toISOString() : null,
  };
}

/**
 * 一批行里最后一个带 rate_limits 的 token_count 快照;没有返回 null。
 * window_minutes 是数据不是常量:有的套餐 primary 就是 10080(7 天)、
 * secondary 为 null,调用方按 windowMinutes 标注,别写死 primary=5 小时。
 */
export function rateLimitsFromLines(lines: AnyRecord[]): RateLimitsSnapshot | null {
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    const p = lines[i].payload as AnyRecord | undefined;
    if (lines[i].type !== 'event_msg' || p?.type !== 'token_count') continue;
    const rl = p.rate_limits as AnyRecord | null | undefined;
    if (!rl || typeof rl !== 'object') continue;
    const windows = [rateWindowOf(rl.primary), rateWindowOf(rl.secondary)]
      .filter((w): w is RateLimitWindow => w !== null)
      .sort((a, b) => a.windowMinutes - b.windowMinutes);
    if (windows.length === 0) continue;
    const ts = typeof lines[i].timestamp === 'string' ? Date.parse(lines[i].timestamp as string) : NaN;
    return {
      planType: typeof rl.plan_type === 'string' && rl.plan_type ? rl.plan_type : null,
      updatedAt: Number.isFinite(ts) ? new Date(ts).toISOString() : null,
      windows,
    };
  }
  return null;
}

/**
 * 最近一次 Codex 请求后的剩余额度快照:扫最近若干 rollout 的尾部,
 * 取 timestamp 最新的 rate_limits。只读尾部限量,失败/无数据降级 null。
 * 这是快照不是实时查询 —— 电脑端或 App 里跑过一轮后才会更新。
 */
export function latestRateLimits(root = sessionsDir()): RateLimitsSnapshot | null {
  try {
    const files = listRolloutFiles(root)
      .slice(0, 500)
      .map((f) => ({ f, mtime: fileMtime(f) }))
      .sort((a, b) => b.mtime - a.mtime)
      .slice(0, 20);
    let best: RateLimitsSnapshot | null = null;
    let bestAt = -1;
    for (const { f, mtime } of files) {
      const snap = rateLimitsFromLines(readLinesFrom(f, 0, 256 * 1024));
      if (!snap) continue;
      const at = snap.updatedAt ? Date.parse(snap.updatedAt) : mtime;
      if (at > bestAt) {
        best = snap;
        bestAt = at;
      }
    }
    return best;
  } catch {
    return null;
  }
}

function fileMtime(file: string): number {
  try {
    return fs.statSync(file).mtimeMs;
  } catch {
    return 0;
  }
}

/** 本轮请求次数(每次模型请求落一条 token_count)。 */
export function countRequests(lines: AnyRecord[]): number {
  let n = 0;
  for (const l of lines) {
    if (l.type === 'event_msg' && (l.payload as AnyRecord | undefined)?.type === 'token_count') n += 1;
  }
  return n;
}

export function hasCompaction(lines: AnyRecord[]): boolean {
  return lines.some((l) => l.type === 'compacted'
    || (l.type === 'event_msg' && (l.payload as AnyRecord | undefined)?.type === 'context_compacted'));
}

/**
 * 沙箱/审批拦截的特征文本。codex exec 固定 approval_policy=never(没有交互审批通道),
 * 越界操作只会以失败输出的形式回给模型 —— 我们据此在手机上弹「提权重试」卡。
 * 网络类特征只在 workspace-write(默认无网络)下才有意义,由调用方决定是否启用。
 */
const DENIAL_PATTERNS: RegExp[] = [
  /rejected by user approval settings/i,
  /writing outside of the project/i,
  /user cancelled MCP tool call/i,
  /Read-only file system/i,
  /Operation not permitted/i,
  /Permission denied/i,
  /Access is denied/i,
  /blocked by (the )?sandbox|sandbox (denied|error)/i,
];
const NETWORK_PATTERNS: RegExp[] = [
  /Could not resolve (host|proxy)/i,
  /Temporary failure in name resolution/i,
  /Network is unreachable/i,
  /getaddrinfo (ENOTFOUND|EAI_AGAIN)/i,
  /network access (is )?(disabled|restricted)/i,
];

export function looksDenied(text: string, opts: { network?: boolean } = {}): boolean {
  if (!text) return false;
  if (DENIAL_PATTERNS.some((re) => re.test(text))) return true;
  return opts.network === true && NETWORK_PATTERNS.some((re) => re.test(text));
}

/** exec_command 的输出带一段头("Chunk ID/Wall time/Process exited with code N/…/Output:"),剥成正文 + 退出码。 */
export function cleanExecOutput(output: string): { body: string; exitCode: number | null } {
  const m = /^(?:Chunk ID:[^\n]*\n)?(?:Wall time:[^\n]*\n)?(?:Process exited with code (-?\d+)\n)?(?:Exit code: (-?\d+)\n)?(?:Wall time:[^\n]*\n)?(?:Original token count:[^\n]*\n)?Output:\r?\n([\s\S]*)$/.exec(output);
  if (!m) return { body: output, exitCode: null };
  const code = m[1] ?? m[2];
  return { body: m[3], exitCode: code === undefined ? null : Number(code) };
}

export type Denial = { tool: string; detail: string; input: string };

/**
 * 本轮增量行里被拦截的工具调用(含不出 SDK item 的那些)。
 * 输入取对应 call(按 call_id 配对),供提权卡展示「拦了什么」。
 */
export function findDenials(lines: AnyRecord[], opts: { network?: boolean } = {}): Denial[] {
  const calls = new Map<string, { tool: string; input: string }>();
  const out: Denial[] = [];
  for (const l of lines) {
    if (l.type !== 'response_item') continue;
    const p = (l.payload ?? {}) as AnyRecord;
    const callId = String(p.call_id ?? '');
    if (p.type === 'function_call' || p.type === 'custom_tool_call') {
      let input = String(p.type === 'function_call' ? p.arguments ?? '' : p.input ?? '');
      if (p.name === 'exec_command' || p.name === 'shell_command' || p.name === 'shell') {
        try {
          const a = JSON.parse(input) as AnyRecord;
          input = String(a.cmd ?? (Array.isArray(a.command) ? a.command.join(' ') : a.command ?? input));
        } catch { /* 原样 */ }
      }
      calls.set(callId, { tool: String(p.name ?? ''), input });
    } else if (p.type === 'function_call_output' || p.type === 'custom_tool_call_output') {
      const raw = typeof p.output === 'string' ? p.output : JSON.stringify(p.output ?? '');
      const { body } = cleanExecOutput(raw);
      if (looksDenied(body, opts)) {
        const call = calls.get(callId);
        out.push({ tool: call?.tool ?? 'unknown', input: call?.input ?? '', detail: body.trim().slice(0, 600) });
      }
    }
  }
  return out;
}

/** 本轮 apply_patch 原文(按出现顺序)。 */
export function findPatches(lines: AnyRecord[]): string[] {
  const out: string[] = [];
  for (const l of lines) {
    const p = (l.payload ?? {}) as AnyRecord;
    if (l.type === 'response_item' && p.type === 'custom_tool_call' && p.name === 'apply_patch' && typeof p.input === 'string') {
      out.push(p.input);
    }
  }
  return out;
}

/** 补丁 → 涉及文件(kind:add/delete/update;Move to 记为 update)。 */
export function patchFiles(patch: string): { path: string; kind: 'add' | 'delete' | 'update' }[] {
  const out: { path: string; kind: 'add' | 'delete' | 'update' }[] = [];
  for (const line of patch.split(/\r?\n/)) {
    const m = /^\*\*\* (Add|Delete|Update) File: (.+)$/.exec(line);
    if (m) out.push({ path: m[2].trim(), kind: m[1].toLowerCase() as 'add' | 'delete' | 'update' });
  }
  return out;
}

/** 在一批补丁里找覆盖给定路径的那个(按文件名尾段匹配,codex item 给绝对路径、补丁里常是相对路径)。 */
export function pickPatchFor(patches: string[], paths: string[]): string | null {
  const tails = paths.map((p) => p.replace(/\\/g, '/').split('/').filter(Boolean).slice(-2).join('/'));
  for (let i = patches.length - 1; i >= 0; i -= 1) {
    const files = patchFiles(patches[i]).map((f) => f.path.replace(/\\/g, '/'));
    if (tails.some((t) => files.some((f) => f === t || f.endsWith('/' + t) || t.endsWith('/' + f) || f.endsWith(t)))) {
      return patches[i];
    }
  }
  return null;
}

/**
 * 复制会话(SDK 没有 forkSession):把源 rollout 拷成一份新 threadId 的 rollout,
 * 改写首行 session_meta 的 id/session_id。实测 `codex exec resume <新id>` 能带着全部历史续跑。
 * 失败返回 null(调用方降级为另起新线程)。
 */
export function forkRollout(sourceThreadId: string, root = sessionsDir()): string | null {
  const src = findRolloutPath(sourceThreadId, root);
  if (!src) return null;
  try {
    const raw = fs.readFileSync(src, 'utf8');
    const nl = raw.indexOf('\n');
    const firstLine = nl >= 0 ? raw.slice(0, nl) : raw;
    const rest = nl >= 0 ? raw.slice(nl + 1) : '';
    const first = JSON.parse(firstLine) as AnyRecord;
    const payload = (first.payload ?? {}) as AnyRecord;
    if (first.type !== 'session_meta') return null;
    const newId = randomUUID();
    payload.id = newId;
    if ('session_id' in payload) payload.session_id = newId;
    payload.forked_from_id = sourceThreadId;
    first.payload = payload;
    const d = new Date();
    const pad = (n: number) => String(n).padStart(2, '0');
    const dir = path.join(root, String(d.getFullYear()), pad(d.getMonth() + 1), pad(d.getDate()));
    fs.mkdirSync(dir, { recursive: true });
    const stamp = `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}-${pad(d.getMinutes())}-${pad(d.getSeconds())}`;
    const target = path.join(dir, `rollout-${stamp}-${newId}.jsonl`);
    fs.writeFileSync(target, JSON.stringify(first) + '\n' + rest);
    pathCache.set(newId, target);
    return newId;
  } catch {
    return null;
  }
}

// ---------------------------------------------------------------- 生成图片
// Codex 内置 image_gen 的产物不在 exec 事件词汇里(SDK ThreadItem 无此类型),
// 真数据在 rollout:response_item/image_generation_call 与
// event_msg/image_generation_end,字段 {id|call_id,status,revised_prompt,
// result(base64 原图),saved_path?}(openai/codex 源码 ImageGenerationItem /
// ImageGenerationEndEvent;CLI 有时不落盘,saved_path 可能缺失或指向不存在的
// 文件,result base64 才是权威)。这里统一提取成 data URI,供 mapper 实时
// 路径与 phase 收尾/历史导入共用。

/** 单张生成图上限(解码后字节):防异常大 base64 拖垮 WS/DB/App 内存。 */
export const MAX_GENERATED_IMAGE_BYTES = 10 * 1024 * 1024;

function sniffImageMime(buf: Buffer): string | null {
  if (buf.length >= 8 && buf[0] === 0x89 && buf[1] === 0x50 && buf[2] === 0x4e && buf[3] === 0x47) return 'image/png';
  if (buf.length >= 3 && buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff) return 'image/jpeg';
  if (buf.length >= 6 && buf.toString('ascii', 0, 4) === 'GIF8') return 'image/gif';
  if (buf.length >= 12 && buf.toString('ascii', 0, 4) === 'RIFF' && buf.toString('ascii', 8, 12) === 'WEBP') return 'image/webp';
  return null;
}

/** base64 原图 → data URI;字符集/大小/魔数任一不合规返回 null(不把垃圾当图发)。 */
export function generatedImageDataUri(result: unknown): string | null {
  if (typeof result !== 'string') return null;
  const b64 = result.trim();
  if (!b64 || b64.length > Math.ceil(MAX_GENERATED_IMAGE_BYTES * 4 / 3) + 4) return null;
  if (!/^[A-Za-z0-9+/]+={0,2}$/.test(b64)) return null;
  let buf: Buffer;
  try {
    buf = Buffer.from(b64, 'base64');
  } catch {
    return null;
  }
  if (!buf.length || buf.length > MAX_GENERATED_IMAGE_BYTES) return null;
  const mime = sniffImageMime(buf);
  if (!mime) return null;
  return `data:${mime};base64,${b64}`;
}

// ---------------------------------------------------------------- 过程图片(查看图片)
// Codex 的 view_image 工具调用在 rollout 里落 event_msg item_completed / ImageView
// {id, path},实时 exec 事件流里是 item.completed / image_view {id, path}。
// 手机端看不到电脑本地文件,这里把本地图片读成 data URI 随 tool_result 下发。

/** 过程图片单张上限:预览图通常几百 KB,4MB 足够且不至于撑爆 WS 帧。 */
export const MAX_INLINE_IMAGE_BYTES = 4 * 1024 * 1024;

/** file:/// URL 或本地路径 → 本地文件路径(去前缀 + URL 解码)。 */
export function localPathFromRef(ref: string): string {
  let raw = String(ref ?? '').trim();
  if (/^file:\/\//i.test(raw)) raw = raw.replace(/^file:\/\//i, '');
  // file:///C:/x → /C:/x:Windows 盘符路径去掉多余的前导斜杠
  if (/^\/[A-Za-z]:[\\/]/.test(raw)) raw = raw.slice(1);
  try { raw = decodeURIComponent(raw); } catch { /* 原样用 */ }
  // Windows 下统一成反斜杠(展示与 fs 都更自然)
  if (process.platform === 'win32' && /^[A-Za-z]:\//.test(raw)) raw = raw.replace(/\//g, '\\');
  return raw;
}

/** 本地图片文件 → data URI;不存在/非图片/过大返回 null。 */
export function localImageToDataUri(ref: string): string | null {
  const file = localPathFromRef(ref);
  if (!file) return null;
  try {
    const st = fs.statSync(file);
    if (!st.isFile() || st.size <= 0 || st.size > MAX_INLINE_IMAGE_BYTES) return null;
    const buf = fs.readFileSync(file);
    const mime = sniffImageMime(buf);
    if (!mime) return null;
    return `data:${mime};base64,${buf.toString('base64')}`;
  } catch {
    return null;
  }
}

/** saved_path 兜底:只读 ~/.codex/generated_images 之内的文件(防穿越读任意文件)。 */
function generatedImageFromSavedPath(savedPath: unknown, generatedImagesDir: string): string | null {
  if (typeof savedPath !== 'string' || !savedPath) return null;
  const raw = savedPath.startsWith('file://') ? savedPath.slice('file://'.length) : savedPath;
  let decoded = raw;
  try { decoded = decodeURIComponent(raw); } catch { /* 原样用 */ }
  const root = path.resolve(generatedImagesDir);
  const target = path.resolve(decoded);
  if (target !== root && !target.startsWith(root + path.sep)) return null;
  try {
    const st = fs.statSync(target);
    if (!st.isFile() || st.size > MAX_GENERATED_IMAGE_BYTES) return null;
    const buf = fs.readFileSync(target);
    const mime = sniffImageMime(buf);
    if (!mime) return null;
    return `data:${mime};base64,${buf.toString('base64')}`;
  } catch {
    return null;
  }
}

export type GeneratedImage = { id: string; dataUri: string };

/**
 * 从 rollout 行里提取生成图(两种记录形态都认,按 call id 去重,
 * response_item 与 event_msg 同图只出一次)。status 明确失败的不出图。
 */
export function generatedImagesFromLines(
  lines: AnyRecord[],
  opts: { generatedImagesDir?: string } = {},
): GeneratedImage[] {
  const dir = opts.generatedImagesDir ?? path.join(codexHome(), 'generated_images');
  const out: GeneratedImage[] = [];
  const seen = new Set<string>();
  for (const line of lines) {
    const p = (line.payload ?? {}) as AnyRecord;
    const isCall = line.type === 'response_item' && p.type === 'image_generation_call';
    const isEnd = line.type === 'event_msg' && p.type === 'image_generation_end';
    if (!isCall && !isEnd) continue;
    const status = typeof p.status === 'string' ? p.status : '';
    if (status === 'failed' || status === 'error') continue;
    const id = String(p.call_id ?? p.id ?? '');
    // 新版 event_msg 把 result 包在 image:{result};旧版/ response_item 是顶层 result
    const imageField = (p.image ?? {}) as AnyRecord;
    const dataUri = generatedImageDataUri(p.result)
      ?? generatedImageDataUri(imageField.result)
      ?? generatedImageFromSavedPath(p.saved_path, dir);
    if (!dataUri) continue;
    const key = id || dataUri.slice(-64);
    if (seen.has(key)) continue;
    seen.add(key);
    out.push({ id: key, dataUri });
  }
  return out;
}
