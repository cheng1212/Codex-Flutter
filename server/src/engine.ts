// 会话引擎:暂时只有 Codex 与 OpenCode 两个(用户 2026-12-03 决定,不做多引擎注册表)。
// engine 是会话的不可变归属:provider_session_id 只在所属引擎内有意义,
// Codex 的本地导入/墓碑/转录逻辑绝不能认领或删除 OpenCode 会话。
export const ENGINES = ['codex', 'opencode'] as const;
export type Engine = (typeof ENGINES)[number];

export function isEngine(value: unknown): value is Engine {
  return value === 'codex' || value === 'opencode';
}

/** 落库/旧数据归一:未知值一律按 Codex(存量会话迁移前的默认归属)。 */
export function normalizeEngine(value: unknown): Engine {
  return value === 'opencode' ? 'opencode' : 'codex';
}

/**
 * API 边界解析:?engine= 缺省 = codex(向后兼容旧客户端);
 * 给了但不是 codex/opencode → null,调用方回 400,不静默猜。
 */
export function parseEngineQuery(value: unknown): Engine | null {
  if (value === undefined || value === null || value === '') return 'codex';
  return isEngine(value) ? value : null;
}
