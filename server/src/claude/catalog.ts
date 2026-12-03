import fs from 'node:fs';

type ClaudeRoute = { baseUrl?: string; authToken?: string; model?: string; label?: string; subagentModel?: string };
type ClaudeRoutes = { routes?: Record<string, ClaudeRoute> };

function readRoutes(routesPath?: string): ClaudeRoutes {
  if (!routesPath) return {};
  try {
    const data: unknown = JSON.parse(fs.readFileSync(routesPath, 'utf8'));
    if (data && typeof data === 'object' && !Array.isArray(data)) return data as ClaudeRoutes;
  } catch {
    // Official Claude Code aliases remain available without a custom routes file.
  }
  return {};
}
const stock = [
  { id: 'default', label: '默认（沿用 Claude Code 设置）' },
  { id: 'sonnet', label: 'Claude Sonnet' },
  { id: 'opus', label: 'Claude Opus' },
  { id: 'haiku', label: 'Claude Haiku' },
];
function customRoutes(routesPath?: string): [string, ClaudeRoute][] {
  return Object.entries(readRoutes(routesPath).routes ?? {}).filter(
    ([id, route]) => id !== 'default' && route && typeof route === 'object' &&
      typeof route.baseUrl === 'string' && /^https?:\/\//i.test(route.baseUrl),
  );
}
export function claudeModelCatalog(routesPath?: string) {
  const custom = customRoutes(routesPath);
  const efforts = ['off', 'low', 'medium', 'high', 'xhigh'];
  const groups = [{ id: 'claude', label: 'Claude Code', models: stock.filter(
    (model) => !custom.some(([id]) => id === model.id),
  ).map((model) => ({ ...model, efforts })) }];
  if (custom.length > 0) groups.push({ id: 'claude-routes', label: 'Claude 自定义路由',
    models: custom.map(([id, route]) => ({ id, label: route.label || id, efforts })) });
  // This announces the installed adapter, not whether the host has finished signing in.
  return { engine: 'claude' as const, available: true, groups };
}
export function resolveClaudeRoute(routesPath: string | undefined, model: string | null | undefined) {
  if (!model || model === 'default') return null;
  const entry = customRoutes(routesPath).find(([id]) => id === model)?.[1];
  if (!entry || !entry.baseUrl) return null;
  const upstream = entry.model || model;
  const alias = (entry.subagentModel || upstream).replace(/\[1m\]$/, '');
  return {
    model: upstream,
    env: {
      ANTHROPIC_BASE_URL: entry.baseUrl,
      ANTHROPIC_AUTH_TOKEN: entry.authToken ?? '',
      ANTHROPIC_DEFAULT_HAIKU_MODEL: alias,
      ANTHROPIC_DEFAULT_SONNET_MODEL: alias,
      ANTHROPIC_DEFAULT_OPUS_MODEL: alias,
    },
  };
}
