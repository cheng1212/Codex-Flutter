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
import {
  defaultCaptureRunner, describeOpenCodeSpawnError, isValidOpenCodeModel,
  type OpenCodeCaptureRunner,
} from './opencode/cli.js';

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

// ---------------------------------------------------------------- OpenCode 模型目录
// `opencode models` 每行一个 provider/model;按 provider 分组,首组恒为「默认」
// (不传 --model,用 OpenCode 自己的配置)。OpenCode 模型条目不带 efforts:
// App 的思考等级对 OpenCode 不生效,绝不广告不存在的选项。

export type OpenCodeModelsResult = {
  groups: ModelGroup[];
  engine: 'opencode';
  available: boolean;
  error?: string;
  version?: string;
};

const PROVIDER_LABELS: Record<string, string> = {
  opencode: 'OpenCode',
  openai: 'OpenAI',
  anthropic: 'Anthropic',
  google: 'Google',
  openrouter: 'OpenRouter',
  'github-copilot': 'GitHub Copilot',
  azure: 'Azure',
  bedrock: 'Amazon Bedrock',
  vertex: 'Google Vertex',
  deepseek: 'DeepSeek',
  xai: 'xAI',
  groq: 'Groq',
  mistral: 'Mistral',
  ollama: 'Ollama',
};

export function openCodeProviderLabel(provider: string): string {
  return PROVIDER_LABELS[provider]
    ?? provider.split(/[-_]/).filter(Boolean)
      .map((w) => w.charAt(0).toUpperCase() + w.slice(1)).join(' ')
    ?? provider;
}

/** 解析 `opencode models` 输出:只认形似 provider/model 的整行,去重保序。 */
export function parseOpenCodeModels(stdout: string): string[] {
  const out: string[] = [];
  for (const raw of String(stdout ?? '').split(/\r?\n/)) {
    const line = raw.trim().replace(/^[-*•]\s*/, '');
    if (!line || line.includes(' ')) continue;
    if (!isValidOpenCodeModel(line)) continue;
    if (!out.includes(line)) out.push(line);
  }
  return out;
}

export function groupOpenCodeModels(ids: string[]): ModelGroup[] {
  const groups: ModelGroup[] = [{
    id: 'default',
    label: 'OpenCode 默认',
    models: [{ id: 'default', label: '默认(OpenCode 配置)' }],
  }];
  const byProvider = new Map<string, ModelGroup>();
  for (const id of ids) {
    const slash = id.indexOf('/');
    const provider = id.slice(0, slash);
    const model = id.slice(slash + 1);
    let g = byProvider.get(provider);
    if (!g) {
      g = { id: provider, label: openCodeProviderLabel(provider), models: [] };
      byProvider.set(provider, g);
      groups.push(g);
    }
    g.models.push({ id, label: model, description: id });
  }
  return groups;
}

function tailText(text: string, max = 300): string {
  const clean = text.replace(/\x1b\[[0-9;]*m/g, '').trim();
  return clean.length > max ? clean.slice(-max) : clean;
}

/**
 * OpenCode 模型目录探针:跑 `opencode models`(超时封顶)+ best-effort `--version`,
 * 结果短缓存(默认 30s)。CLI 缺失/未登录/无模型都如实回 available:false + error,
 * groups 至少带默认组,App 能展示错误而不是空白或挂起。
 */
export class OpenCodeModelCatalog {
  private cache: { at: number; value: OpenCodeModelsResult } | null = null;
  private inflight: Promise<OpenCodeModelsResult> | null = null;

  constructor(private opts: {
    runner?: OpenCodeCaptureRunner;
    ttlMs?: number;
    timeoutMs?: number;
    now?: () => number;
  } = {}) {}

  async get(): Promise<OpenCodeModelsResult> {
    const now = (this.opts.now ?? Date.now)();
    if (this.cache && now - this.cache.at < (this.opts.ttlMs ?? 30_000)) return this.cache.value;
    if (this.inflight) return this.inflight;
    this.inflight = this.probe()
      .then((value) => {
        this.cache = { at: (this.opts.now ?? Date.now)(), value };
        return value;
      })
      .finally(() => { this.inflight = null; });
    return this.inflight;
  }

  private async probe(): Promise<OpenCodeModelsResult> {
    const runner = this.opts.runner ?? defaultCaptureRunner;
    const timeoutMs = this.opts.timeoutMs ?? 10_000;
    let version: string | undefined;
    try {
      const v = await runner(['--version'], { timeoutMs: Math.min(timeoutMs, 5000) });
      const text = tailText(v.stdout || v.stderr, 80).split(/\r?\n/)[0]?.trim();
      if (v.code === 0 && text) version = text;
    } catch {
      // 版本只是元数据,探不到不挡模型列表;缺 CLI 时 models 那步会给出主错误
    }
    try {
      const r = await runner(['models'], { timeoutMs });
      const ids = parseOpenCodeModels(r.stdout);
      if (r.code === 0 && ids.length > 0) {
        return { groups: groupOpenCodeModels(ids), engine: 'opencode', available: true, ...(version ? { version } : {}) };
      }
      const detail = tailText(r.stderr || r.stdout);
      const error = r.code === 0
        ? 'OpenCode 没有返回可用模型:请确认已在服务端电脑登录 OpenCode(`opencode auth login`)并配置了 provider'
        : `OpenCode 模型列表获取失败${detail ? `:${detail}` : `(退出码 ${r.code ?? '未知'})`};请确认已安装并登录 OpenCode`;
      return {
        groups: groupOpenCodeModels([]), engine: 'opencode', available: false, error,
        ...(version ? { version } : {}),
      };
    } catch (e) {
      return {
        groups: groupOpenCodeModels([]), engine: 'opencode', available: false,
        error: describeOpenCodeSpawnError(e),
        ...(version ? { version } : {}),
      };
    }
  }
}
