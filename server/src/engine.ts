// 引擎是会话不可变归属：provider_session_id 不跨引擎解读。
export const ENGINES = ['codex', 'opencode', 'claude', 'workbuddy'] as const;
export type Engine = (typeof ENGINES)[number];

export function isEngine(value: unknown): value is Engine {
  return value === 'codex' || value === 'opencode' || value === 'claude' || value === 'workbuddy';
}

/** 落库/旧数据归一:未知值一律按 Codex(存量会话迁移前的默认归属)。 */
export function normalizeEngine(value: unknown): Engine {
  return isEngine(value) ? value : 'codex';
}

/**
 * API 边界解析:?engine= 缺省 = codex(向后兼容旧客户端);
 * 给了但不是合法引擎 → null,调用方回 400,不静默猜。
 */
export function parseEngineQuery(value: unknown): Engine | null {
  if (value === undefined || value === null || value === '') return 'codex';
  return isEngine(value) ? value : null;
}

export function engineLabel(value: unknown): string {
  switch (normalizeEngine(value)) {
    case 'opencode': return 'OpenCode';
    case 'claude': return 'Claude Code';
    case 'workbuddy': return 'WorkBuddy';
    default: return 'Codex';
  }
}
