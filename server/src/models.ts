// Codex 模型目录(/api/models、/api/models/grouped):
//   - 「默认」= 不传 --model,用 ~/.codex/config.toml 的 model(列表里标出实际是谁);
//   - 官方目录 = CLI 自己缓存的 ~/.codex/models_cache.json(含每个模型支持的推理强度);
//     缓存还没生成时退回内置目录(移植自原 codex-flutter server 的 CODEX_PREDEFINED_MODELS);
//   - 自定义路由 = codex-routes.json 的 routes(第三方端点,按 provider 分组)。
// 每个模型条目带 efforts(推理强度可选值)与 defaultEffort,App 的「思考等级」据此出选项。
import fs from 'node:fs';
import path from 'node:path';
import { codexHome } from './protocol/rollout.js';
import { configuredDefaultModel, loadCodexRoutes, type CodexRouteConfig } from './protocol/codex-options.js';

export type ModelEntry = { id: string; label: string; efforts?: string[]; defaultEffort?: string; description?: string };
export type ModelGroup = { id: string; label: string; models: ModelEntry[] };

const ALL_EFFORTS = ['low', 'medium', 'high', 'xhigh'];

/** 内置兜底目录:CLI 还没生成 models_cache.json 时用。 */
export const BUILTIN_MODELS: ModelEntry[] = [
  { id: 'gpt-5.5', label: 'GPT-5.5', efforts: ALL_EFFORTS, defaultEffort: 'medium' },
  { id: 'gpt-5.4-mini', label: 'GPT-5.4 Mini', efforts: ALL_EFFORTS, defaultEffort: 'medium' },
];

type CacheModel = {
  slug?: string;
  display_name?: string;
  description?: string;
  default_reasoning_level?: string;
  supported_reasoning_levels?: { effort?: string }[];
  visibility?: string;
};

/** 读 CLI 的模型缓存;读不到/空 → null。内部审阅模型(codex-auto-review)与隐藏模型不列。 */
export function readModelsCache(file = path.join(codexHome(), 'models_cache.json')): ModelEntry[] | null {
  try {
    const cache = JSON.parse(fs.readFileSync(file, 'utf8')) as { models?: CacheModel[] };
    const out: ModelEntry[] = [];
    for (const m of cache.models ?? []) {
      if (!m.slug || m.slug === 'codex-auto-review' || m.visibility === 'hide') continue;
      const efforts = (m.supported_reasoning_levels ?? []).map((l) => String(l.effort ?? '')).filter(Boolean);
      out.push({
        id: m.slug,
        label: m.display_name || m.slug,
        ...(m.description ? { description: m.description } : {}),
        efforts: efforts.length ? efforts : ALL_EFFORTS,
        defaultEffort: m.default_reasoning_level || 'medium',
      });
    }
    return out.length ? out : null;
  } catch {
    return null;
  }
}

function providerLabel(routes: CodexRouteConfig | null, provider: string): string {
  return routes?.providers?.[provider]?.label ?? provider;
}

export function listModelGroups(routesPath: string, opts: { cacheFile?: string; configPath?: string } = {}): ModelGroup[] {
  const routes = loadCodexRoutes(routesPath);
  const current = configuredDefaultModel(opts.configPath);
  const official = readModelsCache(opts.cacheFile) ?? BUILTIN_MODELS;
  const defaultEntry = official.find((m) => m.id === current);
  const groups: ModelGroup[] = [
    {
      id: 'default',
      label: 'Codex 默认',
      models: [{
        id: 'default',
        label: current ? `默认(${current})` : '默认(~/.codex/config.toml)',
        efforts: defaultEntry?.efforts ?? ALL_EFFORTS,
        defaultEffort: defaultEntry?.defaultEffort ?? 'medium',
      }],
    },
    { id: 'openai', label: 'OpenAI 官方', models: official },
  ];
  const byGroup = new Map<string, ModelGroup>();
  for (const [id, entry] of Object.entries(routes?.routes ?? {})) {
    const provider = entry.provider || entry.modelProvider || 'openai';
    const gid = `route:${provider}`;
    let g = byGroup.get(gid);
    if (!g) {
      g = { id: gid, label: providerLabel(routes, provider), models: [] };
      byGroup.set(gid, g);
    }
    g.models.push({ id, label: entry.label ?? id, efforts: ALL_EFFORTS, defaultEffort: 'medium' });
  }
  groups.push(...byGroup.values());
  return groups;
}

export function listModels(routesPath: string, opts: { cacheFile?: string; configPath?: string } = {}): string[] {
  const ids: string[] = [];
  for (const g of listModelGroups(routesPath, opts)) for (const m of g.models) if (!ids.includes(m.id)) ids.push(m.id);
  return ids;
}
