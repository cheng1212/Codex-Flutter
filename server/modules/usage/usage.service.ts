/**
 * Token 用量统计：直接读 Codex 的 rollout 文件（~/.codex/sessions/**.jsonl）。
 *
 * - 每个 token_count 事件里的 total_token_usage 是会话累计值，取相邻两次的差
 *   作为这一刻新增的用量，避免同一累计值重复上报导致翻倍。
 * - 按文件的 mtime+size 缓存解析结果，只有变动过的会话才重新读。
 * - rate_limits（5 小时 / 每周额度）取所有会话里最新的一次快照。
 */
import fsSync from 'node:fs';
import fsp from 'node:fs/promises';
import readline from 'node:readline';

import { getConnection } from '@/modules/database/index.js';
import { isCodexSessionActive } from '@/modules/providers/list/codex/codex-runtime.provider.js';

export type UsageDelta = {
  t: number;
  input: number;
  cached: number;
  output: number;
  reasoning: number;
  model: string;
};

export type RateWindow = {
  usedPercent: number;
  windowMinutes: number | null;
  resetsAt: string | null;
};

export type RateLimitsSnapshot = {
  updatedAt: string;
  primary: RateWindow | null;
  secondary: RateWindow | null;
};

export type ParsedRollout = {
  deltas: UsageDelta[];
  status: 'completed' | 'failed' | 'aborted' | 'interrupted' | 'idle';
  preview: string;
  model: string;
  lastAt: number | null;
  rateLimits: RateLimitsSnapshot | null;
  rateLimitsAt: number;
};

type SessionRef = {
  sessionId: string;
  providerSessionId: string | null;
  title: string;
  projectPath: string | null;
  jsonlPath: string;
};

type CacheEntry = { mtimeMs: number; size: number; parsed: ParsedRollout };

const cache = new Map<string, CacheEntry>();

function num(value: unknown): number {
  const n = Number(value);
  return Number.isFinite(n) ? n : 0;
}

function readWindow(raw: unknown, eventTime: number): RateWindow | null {
  if (!raw || typeof raw !== 'object') return null;
  const w = raw as Record<string, unknown>;
  const usedPercent = num(w.used_percent ?? w.usedPercent);
  const windowMinutes = w.window_minutes != null ? num(w.window_minutes) : null;
  let resetsAt: string | null = null;
  if (w.resets_at != null) {
    const v = num(w.resets_at);
    // 秒级时间戳
    resetsAt = v > 0 ? new Date(v < 1e12 ? v * 1000 : v).toISOString() : null;
  } else if (w.resets_in_seconds != null) {
    resetsAt = new Date(eventTime + num(w.resets_in_seconds) * 1000).toISOString();
  }
  return { usedPercent, windowMinutes, resetsAt };
}

/** 解析一份 rollout 文本（导出给测试用）。 */
export function parseRolloutLines(lines: Iterable<string>): ParsedRollout {
  const result: ParsedRollout = {
    deltas: [],
    status: 'idle',
    preview: '',
    model: '',
    lastAt: null,
    rateLimits: null,
    rateLimitsAt: 0,
  };
  const prev = { input: 0, cached: 0, output: 0, reasoning: 0 };
  let model = '';

  for (const line of lines) {
    if (!line.trim()) continue;
    let entry: Record<string, any>;
    try {
      entry = JSON.parse(line);
    } catch {
      continue;
    }
    const t = entry.timestamp ? new Date(entry.timestamp).getTime() : NaN;
    const time = Number.isFinite(t) ? t : (result.lastAt ?? 0);
    if (Number.isFinite(t)) result.lastAt = t;
    const payload = entry.payload ?? {};

    if (entry.type === 'turn_context' && typeof payload.model === 'string') {
      model = payload.model;
      result.model = model;
      continue;
    }
    if (entry.type !== 'event_msg') continue;

    switch (payload.type) {
      case 'token_count': {
        const total = payload.info?.total_token_usage;
        if (total) {
          const now = {
            input: num(total.input_tokens),
            cached: num(total.cached_input_tokens),
            output: num(total.output_tokens),
            reasoning: num(total.reasoning_output_tokens),
          };
          // 累计值变小说明被重置（例如上下文压缩后新开计数），这时把当前值整体算作新增
          const reset = now.input < prev.input || now.output < prev.output;
          const d = {
            input: reset ? now.input : now.input - prev.input,
            cached: reset ? now.cached : Math.max(0, now.cached - prev.cached),
            output: reset ? now.output : now.output - prev.output,
            reasoning: reset ? now.reasoning : Math.max(0, now.reasoning - prev.reasoning),
          };
          if (d.input > 0 || d.output > 0) {
            result.deltas.push({ t: time, ...d, model });
          }
          Object.assign(prev, now);
        }
        if (payload.rate_limits && time >= result.rateLimitsAt) {
          result.rateLimitsAt = time;
          result.rateLimits = {
            updatedAt: new Date(time).toISOString(),
            primary: readWindow(payload.rate_limits.primary, time),
            secondary: readWindow(payload.rate_limits.secondary, time),
          };
        }
        break;
      }
      case 'task_started':
        result.status = 'interrupted';
        break;
      case 'task_complete':
        result.status = 'completed';
        if (typeof payload.last_agent_message === 'string' && payload.last_agent_message.trim()) {
          result.preview = payload.last_agent_message.trim();
        }
        break;
      case 'turn_aborted':
        result.status = 'aborted';
        break;
      case 'error':
        result.status = 'failed';
        if (typeof payload.message === 'string') result.preview = payload.message;
        break;
      case 'agent_message':
        if (typeof payload.message === 'string' && payload.message.trim()) {
          result.preview = payload.message.trim();
        }
        break;
      default:
        break;
    }
  }
  if (result.preview.length > 160) result.preview = `${result.preview.slice(0, 160)}…`;
  return result;
}

async function parseFile(filePath: string): Promise<ParsedRollout | null> {
  let stat: fsSync.Stats;
  try {
    stat = await fsp.stat(filePath);
  } catch {
    return null;
  }
  const cached = cache.get(filePath);
  if (cached && cached.mtimeMs === stat.mtimeMs && cached.size === stat.size) {
    return cached.parsed;
  }
  const lines: string[] = [];
  const rl = readline.createInterface({ input: fsSync.createReadStream(filePath), crlfDelay: Infinity });
  for await (const line of rl) lines.push(line);
  const parsed = parseRolloutLines(lines);
  cache.set(filePath, { mtimeMs: stat.mtimeMs, size: stat.size, parsed });
  return parsed;
}

function listCodexSessions(): SessionRef[] {
  const rows = getConnection()
    .prepare(
      `SELECT session_id, provider_session_id, custom_name, project_path, jsonl_path
       FROM sessions
       WHERE provider = 'codex' AND jsonl_path IS NOT NULL AND jsonl_path != ''`,
    )
    .all() as Array<Record<string, string | null>>;
  return rows.map((r) => ({
    sessionId: String(r.session_id),
    providerSessionId: r.provider_session_id ?? null,
    title: (r.custom_name ?? '').trim() || String(r.session_id),
    projectPath: r.project_path ?? null,
    jsonlPath: String(r.jsonl_path),
  }));
}

function projectName(projectPath: string | null): string {
  if (!projectPath) return '未归属项目';
  const parts = projectPath.split(/[\\/]/).filter(Boolean);
  return parts[parts.length - 1] || projectPath;
}

export type UsageRange = 'today' | '7d' | '30d';

type Bucket = { label: string; input: number; output: number; cached: number };

function emptyTotals() {
  return { input: 0, cached: 0, output: 0, reasoning: 0, total: 0, sessions: 0, turns: 0 };
}

/**
 * 计算某个时间段的用量汇总。utcOffsetMinutes 是手机所在时区（东八区 = 480），
 * 用来把“今天”“每天”切在用户的零点。
 */
export async function getUsageSummary(range: UsageRange, utcOffsetMinutes = 480, nowMs = Date.now()) {
  const offsetMs = utcOffsetMinutes * 60_000;
  const dayMs = 86_400_000;
  const localDayStart = (ms: number) => Math.floor((ms + offsetMs) / dayMs) * dayMs - offsetMs;
  const todayStart = localDayStart(nowMs);
  const days = range === 'today' ? 1 : range === '7d' ? 7 : 30;
  const from = todayStart - (days - 1) * dayMs;
  const prevFrom = from - days * dayMs;

  const buckets: Bucket[] = [];
  const bucketIndex = (t: number) =>
    range === 'today' ? Math.floor((t - from) / 3_600_000) : Math.floor((t - from) / dayMs);
  if (range === 'today') {
    for (let h = 0; h < 24; h += 1) buckets.push({ label: `${h}时`, input: 0, output: 0, cached: 0 });
  } else {
    for (let i = 0; i < days; i += 1) {
      const d = new Date(from + i * dayMs + offsetMs);
      buckets.push({ label: `${d.getUTCMonth() + 1}/${d.getUTCDate()}`, input: 0, output: 0, cached: 0 });
    }
  }

  const totals = emptyTotals();
  const previous = emptyTotals();
  const byModel = new Map<string, number>();
  const byProject = new Map<string, { name: string; path: string | null; total: number }>();
  const bySession: Array<{ sessionId: string; title: string; project: string; total: number }> = [];
  let rateLimits: RateLimitsSnapshot | null = null;
  let rateLimitsAt = 0;

  for (const ref of listCodexSessions()) {
    const parsed = await parseFile(ref.jsonlPath);
    if (!parsed) continue;
    if (parsed.rateLimits && parsed.rateLimitsAt > rateLimitsAt) {
      rateLimitsAt = parsed.rateLimitsAt;
      rateLimits = parsed.rateLimits;
    }
    let sessionTotal = 0;
    let prevSessionTotal = 0;
    for (const d of parsed.deltas) {
      const all = d.input + d.output;
      if (d.t >= from && d.t <= nowMs) {
        totals.input += d.input - d.cached;
        totals.cached += d.cached;
        totals.output += d.output;
        totals.reasoning += d.reasoning;
        totals.total += all;
        totals.turns += 1;
        sessionTotal += all;
        const i = bucketIndex(d.t);
        if (i >= 0 && i < buckets.length) {
          buckets[i].input += d.input - d.cached;
          buckets[i].cached += d.cached;
          buckets[i].output += d.output;
        }
        const modelKey = d.model || parsed.model || '未知模型';
        byModel.set(modelKey, (byModel.get(modelKey) ?? 0) + all);
      } else if (d.t >= prevFrom && d.t < from) {
        previous.total += all;
        prevSessionTotal += all;
      }
    }
    if (sessionTotal > 0) {
      totals.sessions += 1;
      const key = ref.projectPath ?? '';
      const p = byProject.get(key) ?? { name: projectName(ref.projectPath), path: ref.projectPath, total: 0 };
      p.total += sessionTotal;
      byProject.set(key, p);
      bySession.push({ sessionId: ref.sessionId, title: ref.title, project: projectName(ref.projectPath), total: sessionTotal });
    }
    if (prevSessionTotal > 0) previous.sessions += 1;
  }

  const top = <T extends { total: number }>(list: T[]) => list.sort((a, b) => b.total - a.total).slice(0, 10);
  return {
    range,
    from: new Date(from).toISOString(),
    to: new Date(nowMs).toISOString(),
    totals,
    previous: { total: previous.total, sessions: previous.sessions },
    series: buckets,
    models: top([...byModel.entries()].map(([name, total]) => ({ name, total }))),
    projects: top([...byProject.values()]),
    sessions: top(bySession),
    rateLimits,
  };
}

/** 会话列表用的概况：每个会话的累计 Token、最后状态、最后一句回复。 */
export async function getSessionsOverview() {
  const out: Record<string, { total: number; status: string; preview: string; model: string; lastAt: string | null }> = {};
  for (const ref of listCodexSessions()) {
    const parsed = await parseFile(ref.jsonlPath);
    if (!parsed) continue;
    const active =
      isCodexSessionActive(ref.sessionId) ||
      (ref.providerSessionId ? isCodexSessionActive(ref.providerSessionId) : false);
    out[ref.sessionId] = {
      total: parsed.deltas.reduce((s, d) => s + d.input + d.output, 0),
      status: active ? 'running' : parsed.status,
      preview: parsed.preview,
      model: parsed.model,
      lastAt: parsed.lastAt ? new Date(parsed.lastAt).toISOString() : null,
    };
  }
  return out;
}
