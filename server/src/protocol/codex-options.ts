// Codex 运行参数组装:权限模式 → 沙箱、模型路由(codex-routes.json)、手机桥 MCP、
// Windows 子进程环境加固、线程写锁协调。全部是纯函数或只读本机文件,便于单测。
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import TOML from '@iarna/toml';
import type { SandboxMode } from '@openai/codex-sdk';
import { codexHome } from './rollout.js';

type AnyRecord = Record<string, unknown>;

/**
 * 权限模式(四个取值 default / plan / dontAsk / bypassPermissions)→ Codex 的沙箱语义。
 *
 * 根本差异:codex exec(SDK 底层)是非交互进程,**没有 canUseTool 那种逐次审批回调**,
 * approval_policy 只能是 never(其余策略在 exec 里等价于"直接拒")。等价设计:
 *   - 默认放在 workspace-write 沙箱里自动跑(工作区内读写放行,越界写/联网被沙箱拦);
 *   - 本轮结束后若发现有操作被沙箱拦了(读 rollout 判定),手机上弹「提权重试」审批卡:
 *     允许 → 以 danger-full-access 续跑一轮让它重试;「本会话总是允许」→ 之后整个会话都给完全访问。
 *   - plan:read-only 沙箱 + 提示词约束只出计划;回合结束弹「批准计划」卡,批准后切回默认模式执行。
 *   - dontAsk:同样 workspace-write,但被拦就拦了,不弹卡。
 *   - bypassPermissions:danger-full-access,MCP 工具自动批准。
 *   - 旧库/旧客户端存下的 acceptEdits / auto:Codex 没有对应物,一律归一成 default(见 normalizePermissionMode)。
 */
export type ModePlan = {
  sandboxMode: SandboxMode;
  /** 被拦时是否弹「提权重试」卡 */
  escalate: boolean;
  /** 计划模式:只读 + 回合末弹批准卡 */
  plan: boolean;
  /** 用户自己配置的 MCP 服务器一律自动批准(exec 里需要审批的 MCP 调用会被直接取消) */
  approveAllMcp: boolean;
};

export const PERMISSION_MODES = ['default', 'plan', 'dontAsk', 'bypassPermissions'] as const;
export type PermissionMode = (typeof PERMISSION_MODES)[number];
const LEGACY_MODES = new Set(['acceptEdits', 'auto']);

/** 归一权限模式:四个有效值原样返回;旧值 acceptEdits/auto → default;其余(未知/空)→ null。 */
export function normalizePermissionMode(mode: unknown): PermissionMode | null {
  if (typeof mode !== 'string') return null;
  if ((PERMISSION_MODES as readonly string[]).includes(mode)) return mode as PermissionMode;
  return LEGACY_MODES.has(mode) ? 'default' : null;
}

export function modePlan(mode: string | null | undefined, escalated = false): ModePlan {
  // 显式限制模式优先于「本会话总是允许」的提权记忆:用户切到 plan/dontAsk 就是
  // 要收紧权限,记住的提权不能反过来把只读/不询问顶成完全访问。
  // 提权记忆只在 default(及未知值归一的 default)下生效;bypass 本身即完全访问。
  switch (mode) {
    case 'plan':
      return { sandboxMode: 'read-only', escalate: false, plan: true, approveAllMcp: false };
    case 'dontAsk':
      return { sandboxMode: 'workspace-write', escalate: false, plan: false, approveAllMcp: false };
    case 'bypassPermissions':
      return { sandboxMode: 'danger-full-access', escalate: false, plan: false, approveAllMcp: true };
    default:
      return escalated
        ? { sandboxMode: 'danger-full-access', escalate: false, plan: false, approveAllMcp: true }
        : { sandboxMode: 'workspace-write', escalate: true, plan: false, approveAllMcp: false };
  }
}

/** 计划模式给每条用户消息加的约束前缀(导入历史时剥掉,不让它出现在气泡里)。 */
export const PLAN_PREFIX = '[计划模式] 这一轮只做只读调研并给出实施计划:可以读文件、运行只读命令、用 update_plan 列步骤,'
  + '但不要修改任何文件、不要执行有副作用的命令。把完整计划写在最终回复里,等待用户在手机上批准。\n\n';

export const PLAN_APPROVED_PROMPT = '用户已在手机上批准了上面的计划。现在按计划开始执行,完成后简要汇报。';

export const ESCALATED_PROMPT = '用户已在手机上批准放开沙箱(本轮为完全访问权限、MCP 工具自动批准)。'
  + '请重试刚才被沙箱/审批拦截的操作,并继续完成原来的任务。';

export function planFeedbackPrompt(message: string): string {
  return `${PLAN_PREFIX}用户没有批准计划,反馈如下,请据此修改计划:\n${message}`;
}

/** 手动压缩用的提示(配合 model_auto_compact_token_limit=1 让 codex 在本轮开头先压缩)。 */
export const COMPACT_PROMPT = '(上下文已由用户手动压缩。请只回复一句「已压缩」,不要做其他事。)';

// ---------------------------------------------------------------- 模型路由

export type CodexRouteEntry = {
  baseUrl?: string;
  apiKey?: string;
  model?: string;
  label?: string;
  provider?: string;
  modelProvider?: string;
  wireApi?: string;
};
export type CodexRouteConfig = {
  defaultRoute?: CodexRouteEntry;
  routes?: Record<string, CodexRouteEntry>;
  providers?: Record<string, { baseUrl?: string; apiKey?: string; wireApi?: string; label?: string }>;
};

export type CodexRouteOptions = {
  config?: AnyRecord;
  env?: Record<string, string>;
  model?: string;
};

export function loadCodexRoutes(file: string): CodexRouteConfig | null {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8')) as CodexRouteConfig;
  } catch {
    return null;
  }
}

/**
 * 模型 id → new Codex() 的 config/env + 上游模型名(移植自原 codex-flutter server 的 buildCodexOptions)。
 * 只有 routes 里显式列出的模型才注入 model_provider(钉死端点,不让 ~/.codex/config.toml 的全局
 * model_provider 抢走);官方目录里的模型/default 不注入,走 CLI 自己的配置。
 */
export function resolveCodexRoute(routes: CodexRouteConfig | null, model: string | null | undefined): CodexRouteOptions | null {
  if (!model || model === 'default') return null;
  const route = routes?.routes?.[model];
  if (!route) return null;
  const providerName = route.provider || route.modelProvider || 'openai';
  const targetModel = route.model || model;
  if (providerName === 'openai' && !route.baseUrl) {
    return { config: { model_provider: 'openai' }, ...(targetModel !== model ? { model: targetModel } : {}) };
  }
  const provider = routes?.providers?.[providerName] ?? {};
  const baseUrl = provider.baseUrl || route.baseUrl;
  const apiKey = provider.apiKey || route.apiKey;
  const block: AnyRecord = { name: providerName, wire_api: provider.wireApi || route.wireApi || 'responses' };
  if (baseUrl) block.base_url = baseUrl;
  if (apiKey) block.env_key = 'CODEX_API_KEY';
  return {
    config: { model_provider: providerName, model_providers: { [providerName]: block } },
    ...(apiKey ? { env: { CODEX_API_KEY: apiKey } } : {}),
    ...(targetModel !== model ? { model: targetModel } : {}),
  };
}

// ---------------------------------------------------------------- MCP

/** 手机桥 MCP 脚本的绝对路径(server/mcp/codex-flutter-mcp.mjs)。 */
export function bridgeScriptPath(): string {
  return path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..', 'mcp', 'codex-flutter-mcp.mjs');
}

export const BRIDGE_SERVER_NAME = 'codex_flutter';

/** 手机桥工具超时(codex 侧 tool_timeout_sec):AskUserQuestion 长轮询最多等这么久。 */
export const BRIDGE_TOOL_TIMEOUT_SEC = 3600;
/** 服务端问询卡的等待上限:略短于桥工具超时 —— 过了 codex 那边已取消调用,卡再挂着答了也没人收。 */
export const ASK_TIMEOUT_MS = (BRIDGE_TOOL_TIMEOUT_SEC - 60) * 1000;

/** 手机桥 MCP 的 --config 片段:定时任务/问询卡工具。approve = exec 里不会被"用户取消"。 */
export function bridgeMcpConfig(bridge: { url: string; token: string; sessionId: string; script?: string }): AnyRecord {
  return {
    [BRIDGE_SERVER_NAME]: {
      command: process.execPath,
      args: [bridge.script ?? bridgeScriptPath()],
      env: { CODEXF_URL: bridge.url, CODEXF_TOKEN: bridge.token, CODEXF_SESSION_ID: bridge.sessionId },
      // AskUserQuestion 会一直等用户作答:工具超时给足一小时(codex 默认 60s)
      tool_timeout_sec: BRIDGE_TOOL_TIMEOUT_SEC,
      startup_timeout_sec: 20,
      default_tools_approval_mode: 'approve',
    },
  };
}

/** 用户 ~/.codex/config.toml 里配置的 MCP 服务器名(提权/跳过确认时逐个设为自动批准)。 */
export function userMcpServerNames(configPath = path.join(codexHome(), 'config.toml')): string[] {
  try {
    const parsed = TOML.parse(fs.readFileSync(configPath, 'utf8')) as AnyRecord;
    const servers = parsed.mcp_servers as AnyRecord | undefined;
    return servers && typeof servers === 'object' ? Object.keys(servers).filter((k) => k !== BRIDGE_SERVER_NAME) : [];
  } catch {
    return [];
  }
}

/** ~/.codex/config.toml 顶层 model(「默认」模型实际是谁,模型列表里展示用)。 */
export function configuredDefaultModel(configPath = path.join(codexHome(), 'config.toml')): string | null {
  try {
    const parsed = TOML.parse(fs.readFileSync(configPath, 'utf8')) as AnyRecord;
    return typeof parsed.model === 'string' && parsed.model ? parsed.model : null;
  } catch {
    return null;
  }
}

/** 深合并两份 codex config 对象(路由 + 桥 + 压缩开关),后者覆盖前者的叶子。 */
export function mergeConfig(a: AnyRecord | undefined, b: AnyRecord | undefined): AnyRecord {
  const out: AnyRecord = { ...(a ?? {}) };
  for (const [k, v] of Object.entries(b ?? {})) {
    const prev = out[k];
    if (v && typeof v === 'object' && !Array.isArray(v) && prev && typeof prev === 'object' && !Array.isArray(prev)) {
      out[k] = mergeConfig(prev as AnyRecord, v as AnyRecord);
    } else {
      out[k] = v;
    }
  }
  return out;
}

// ---------------------------------------------------------------- Windows 加固(移植自原 codex-flutter server)

/**
 * Windows:codex.exe 的 DLL 搜索只认正确大小写的 NoDefaultCurrentDirectoryInExePath,
 * 继承来的全大写变体会被忽略 → 当前目录进 DLL 搜索路径,偶发 STATUS_DLL_INIT_FAILED(0xC0000142)。
 * 同时把系统代理(注册表)转成 HTTPS_PROXY,否则 codex 连 wss 会卡住再回落。非 Windows 不动。
 */
export function hardenCodexSpawnEnv(): void {
  if (process.platform !== 'win32') return;
  delete process.env.NODEFAULTCURRENTDIRECTORYINEXEPATH;
  process.env.NoDefaultCurrentDirectoryInExePath = '1';
  if (process.env.HTTPS_PROXY || process.env.HTTP_PROXY || process.env.ALL_PROXY) return;
  let proxy: string | null = null;
  try {
    const out = execFileSync('reg', [
      'query', 'HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings', '/v', 'ProxyServer',
    ], { encoding: 'utf8', windowsHide: true, timeout: 3000 });
    proxy = /ProxyServer\s+REG_SZ\s+(\S+)/.exec(out)?.[1] ?? null;
  } catch {
    // 没有代理配置
  }
  if (proxy) {
    const value = /^https?:\/\//.test(proxy) ? proxy : `http://${proxy}`;
    process.env.HTTPS_PROXY = value;
    process.env.HTTP_PROXY = value;
    process.env.ALL_PROXY = value;
    process.env.NO_PROXY = '127.0.0.1,localhost,::1';
  }
}

/**
 * 线程写锁协调(Windows,移植自原 codex-flutter server):桌面版 Codex 会在
 * ~/.codex/thread-writer-locks/<id>.lock 占住线程,另一实例 resume 会报 thread storage conflict。
 * 用 PowerShell 独占打开探测是否真有活进程持有:没有 → 删掉残留锁;有/探测失败 → 不抢。
 * 非 Windows 返回 'ok'(交给 codex 自己报错,由 runtime 翻成可读提示)。
 */
export function reconcileThreadLock(threadId: string | null): 'ok' | 'stale' | 'held' | 'unknown' {
  if (!threadId || process.platform !== 'win32') return 'ok';
  const lockPath = path.join(codexHome(), 'thread-writer-locks', `${threadId}.lock`);
  if (!fs.existsSync(lockPath)) return 'ok';
  const script = `try { $f=[System.IO.File]::Open('${lockPath.replace(/'/g, "''")}','Open','ReadWrite','None'); $f.Close(); 'FREE' } catch { 'HELD' }`;
  let out = '';
  try {
    out = String(spawnSync('powershell', ['-NoProfile', '-NonInteractive', '-Command', script], {
      encoding: 'utf8', timeout: 8000, windowsHide: true,
    }).stdout ?? '').trim();
  } catch {
    return 'unknown';
  }
  if (out === 'HELD') return 'held';
  if (out !== 'FREE') return 'unknown';
  try {
    fs.unlinkSync(lockPath);
    return 'stale';
  } catch {
    return 'held';
  }
}

function isExistingFile(file: string): boolean {
  try {
    return fs.statSync(file).isFile();
  } catch {
    return false;
  }
}

/** 从 ~/.codex/config.toml 读 CODEX_CLI_PATH(桌面版写在 [mcp_servers.node_repl.env] 里,也兼容顶层)。 */
export function cliPathFromConfig(configPath: string): string | null {
  try {
    const parsed = TOML.parse(fs.readFileSync(configPath, 'utf8')) as AnyRecord;
    const servers = parsed.mcp_servers as AnyRecord | undefined;
    const nodeRepl = servers?.node_repl as AnyRecord | undefined;
    const env = nodeRepl?.env as AnyRecord | undefined;
    const raw = env?.CODEX_CLI_PATH ?? parsed.CODEX_CLI_PATH;
    if (typeof raw !== 'string') return null;
    const v = raw.trim().replace(/^["']|["']$/g, '');
    return v || null;
  } catch {
    return null;
  }
}

/** 扫 WindowsApps 下已安装的 Codex 桌面版,按目录名倒序取最新的 codex.exe(读不到目录时返回 null)。 */
export function findPackagedCodexCli(programFiles = process.env.ProgramFiles || 'C:\\Program Files'): string | null {
  try {
    const base = path.join(programFiles, 'WindowsApps');
    const dirs = fs.readdirSync(base)
      .filter((name) => /^OpenAI\.Codex_/i.test(name))
      .sort((a, b) => b.localeCompare(a, 'en', { numeric: true }));
    for (const dir of dirs) {
      const exe = path.join(base, dir, 'app', 'resources', 'codex.exe');
      if (isExistingFile(exe)) return exe;
    }
  } catch {
    // WindowsApps 目录无权限读取时忽略,交给后面的兜底
  }
  return null;
}

/**
 * 解析 codex 可执行文件:CODEX_CLI_PATH(必须真实存在)→ config.toml → WindowsApps 最新安装 → undefined(SDK 自带)。
 * 每次 buildCodex 都会调用:Codex 桌面版自动更新后旧路径失效,下一轮就能自动换成新路径,无需重启服务。
 */
export function resolveCodexCliPath(opts: { env?: NodeJS.ProcessEnv; configPath?: string; programFiles?: string } = {}): string | undefined {
  const env = opts.env ?? process.env;
  const fromEnv = (env.CODEX_CLI_PATH ?? '').trim().replace(/^["']|["']$/g, '');
  if (fromEnv && isExistingFile(fromEnv)) return fromEnv;
  const fromConfig = cliPathFromConfig(opts.configPath ?? path.join(codexHome(), 'config.toml'));
  if (fromConfig && isExistingFile(fromConfig)) return fromConfig;
  return findPackagedCodexCli(opts.programFiles) ?? undefined;
}

/** codex 可执行文件覆盖(CODEX_CLI_PATH);路径失效时自动重新解析,不再把过期路径交给子进程。 */
export function codexPathOverride(): string | undefined {
  return resolveCodexCliPath();
}

export function tmpImageDir(dataDir?: string): string {
  return path.join(dataDir ?? os.tmpdir(), 'chat-images');
}
