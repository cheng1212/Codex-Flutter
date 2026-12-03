// OpenCode CLI 的定位与受控调用:Windows 上 npm 可能只装 .cmd shim,
// Node spawn 不能直接执行 shim(无 shell 会 ENOENT/EINVAL),所以:
//   OPENCODE_BIN 覆盖 > where.exe 找真 .exe > shim 旁 node_modules 里的真 exe
//   > 只剩 .cmd/.bat 时经 cmd.exe /d /s /c + 严格引用执行(prompt 永远走 stdin)。
// 所有受控参数(model/session/agent)先校验字符集,路径按 CommandLineToArgvW 规则引用。
import { spawn, spawnSync, type ChildProcess } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

export type OpenCodeBinKind = 'exe' | 'cmd' | 'direct';
export type ResolvedOpenCodeBin = { kind: OpenCodeBinKind; path: string };

export type ResolverDeps = {
  platform?: NodeJS.Platform;
  env?: NodeJS.ProcessEnv;
  /** where.exe opencode 的输出(测试注入);返回 null = 没找到/执行失败 */
  whereOutput?: () => string | null;
  exists?: (file: string) => boolean;
};

function stripQuotes(v: string): string {
  const t = v.trim();
  return t.length >= 2 && t.startsWith('"') && t.endsWith('"') ? t.slice(1, -1) : t;
}

function classify(file: string): OpenCodeBinKind {
  const lower = file.toLowerCase();
  if (lower.endsWith('.cmd') || lower.endsWith('.bat')) return 'cmd';
  if (lower.endsWith('.exe')) return 'exe';
  return 'direct';
}

/** shim 同目录 node_modules 下的真 exe 候选(npm 全局安装布局)。 */
export function siblingExeCandidates(shimPath: string): string[] {
  const dir = path.win32.dirname(shimPath);
  const rel = [
    ['node_modules', 'opencode-ai', 'bin', 'opencode.exe'],
    ['node_modules', '@opencode', 'cli', 'bin', 'opencode.exe'],
    ['node_modules', '@opencode', 'cli-windows-x64', 'bin', 'opencode.exe'],
    ['node_modules', 'opencode-windows-x64', 'bin', 'opencode.exe'],
    ['node_modules', 'opencode-ai', 'node_modules', '@opencode', 'cli-windows-x64', 'bin', 'opencode.exe'],
  ];
  return rel.map((parts) => path.win32.join(dir, ...parts));
}

function defaultWhereOutput(): string | null {
  try {
    const r = spawnSync('where.exe', ['opencode'], {
      encoding: 'utf8', windowsHide: true, timeout: 3000,
    });
    if (r.status !== 0 || !r.stdout?.trim()) return null;
    return r.stdout;
  } catch {
    return null;
  }
}

let resolverCache: { key: string; at: number; value: ResolvedOpenCodeBin } | null = null;
const RESOLVER_CACHE_MS = 60_000;

/**
 * 解析 opencode 可执行文件。OPENCODE_BIN 覆盖最优先(原样尊重,不探活)。
 * 非 Windows 直接 spawn `opencode`(PATH 解析交给 OS)。
 * 结果短缓存 60s:where.exe 不必每轮都跑;装好 CLI 后最多等一分钟
 * (或重启服务)即可被发现。注入 deps 的调用不走缓存(测试确定性)。
 */
export function resolveOpenCodeBin(deps: ResolverDeps = {}): ResolvedOpenCodeBin {
  const platform = deps.platform ?? process.platform;
  const env = deps.env ?? process.env;
  const override = stripQuotes(env.OPENCODE_BIN ?? '');
  if (override) return { kind: classify(override), path: override };
  if (platform !== 'win32') return { kind: 'direct', path: 'opencode' };

  const injected = deps.whereOutput !== undefined || deps.exists !== undefined
    || deps.platform !== undefined || deps.env !== undefined;
  const cacheKey = `${platform}|${env.PATH ?? env.Path ?? ''}`;
  if (!injected && resolverCache && resolverCache.key === cacheKey
    && Date.now() - resolverCache.at < RESOLVER_CACHE_MS) {
    return resolverCache.value;
  }
  const exists = deps.exists ?? ((f: string) => fs.existsSync(f));
  const out = (deps.whereOutput ?? defaultWhereOutput)();
  const lines = (out ?? '').split(/\r?\n/).map((l) => stripQuotes(l)).filter(Boolean);
  let value: ResolvedOpenCodeBin | null = null;
  // 优先真 exe(where 可能同时列 .exe 与 .cmd)
  for (const line of lines) {
    if (classify(line) === 'exe' && exists(line)) { value = { kind: 'exe', path: line }; break; }
  }
  if (!value) {
    for (const line of lines) {
      if (classify(line) !== 'cmd') continue;
      const exe = siblingExeCandidates(line).find((c) => exists(c));
      value = exe ? { kind: 'exe', path: exe } : { kind: 'cmd', path: line };
      break;
    }
  }
  if (!value) {
    // where 没结果:多半没装。退回裸名 spawn,ENOENT 时由调用方翻成可读错误。
    const first = lines[0];
    value = first ? { kind: classify(first), path: first } : { kind: 'direct', path: 'opencode' };
  }
  if (!injected) resolverCache = { key: cacheKey, at: Date.now(), value };
  return value;
}

export function clearOpenCodeBinCache(): void {
  resolverCache = null;
}

// ---------------------------------------------------------------- 受控参数校验

/** provider/model:首段 provider,余下可含 / : . - _(如 openrouter/anthropic/claude-x)。 */
export const OPENCODE_MODEL_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*\/[A-Za-z0-9][A-Za-z0-9._\-/:]*$/;
export const OPENCODE_SESSION_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{2,127}$/;

export function isValidOpenCodeModel(model: string): boolean {
  return model.length <= 200 && OPENCODE_MODEL_RE.test(model) && !model.endsWith('/') && !model.includes('//');
}

export function isValidOpenCodeSessionId(id: string): boolean {
  return OPENCODE_SESSION_RE.test(id);
}

// ---------------------------------------------------------------- Windows 引用

/**
 * 单个参数的 Windows 命令行引用(CommandLineToArgvW 规则):
 * 无特殊字符原样;否则双引号包裹,引号前的反斜杠翻倍、引号本身转义。
 * 含换行/NUL/双引号的参数直接拒绝——合法 Windows 路径不可能含这些,
 * 受控参数更不该有,宁可报错也不拼一条可能被注入的命令行。
 */
export function quoteWindowsArg(arg: string): string {
  if (/[\0\r\n"]/.test(arg)) throw new Error(`参数含非法字符,拒绝拼装命令行: ${JSON.stringify(arg.slice(0, 80))}`);
  if (arg !== '' && !/[\s&|<>^()%!]/.test(arg)) return arg;
  // CommandLineToArgvW:反斜杠只在紧邻引号时才需要翻倍——内部反斜杠原样,
  // 尾随反斜杠(紧邻收尾引号)翻倍。参数内引号已在上面拒绝。
  const trailing = arg.match(/\\+$/)?.[0].length ?? 0;
  return `"${arg}${'\\'.repeat(trailing)}"`;
}

export type OpenCodeSpawnPlan = {
  command: string;
  args: string[];
  windowsVerbatimArguments: boolean;
};

/**
 * 已解析 bin + 参数 → spawn 计划。.cmd/.bat 必须经 cmd.exe:
 * `cmd.exe /d /s /c "<整条命令行>"`,verbatim 交给 Node 原样传递。
 * % 在 cmd 里会做变量展开(引号也挡不住),含 % 的参数拒绝执行并报错,
 * 不给注入/展开留口子(prompt 走 stdin,不受此限)。
 */
export function buildOpenCodeSpawnPlan(
  bin: ResolvedOpenCodeBin,
  args: string[],
  opts: { comspec?: string } = {},
): OpenCodeSpawnPlan {
  if (bin.kind !== 'cmd') {
    return { command: bin.path, args: [...args], windowsVerbatimArguments: false };
  }
  for (const a of [bin.path, ...args]) {
    if (a.includes('%')) {
      throw new Error('路径或参数含 % 字符,经 cmd.exe 调用 OpenCode 时会被变量展开,已拒绝执行;请把项目移到不含 % 的目录,或用 OPENCODE_BIN 指向真 opencode.exe');
    }
  }
  const line = [bin.path, ...args].map(quoteWindowsArg).join(' ');
  return {
    command: opts.comspec || process.env.ComSpec || 'cmd.exe',
    args: ['/d', '/s', '/c', `"${line}"`],
    windowsVerbatimArguments: true,
  };
}

// ---------------------------------------------------------------- 子进程抽象(测试注入假件)

export type OpenCodeChild = {
  pid?: number;
  stdin: { write(data: string): unknown; end(): unknown; on?(event: string, cb: (...a: unknown[]) => void): unknown } | null;
  stdout: NodeJS.ReadableStream | null;
  stderr: NodeJS.ReadableStream | null;
  on(event: 'error', cb: (err: Error) => void): unknown;
  on(event: 'close', cb: (code: number | null, signal: NodeJS.Signals | null) => void): unknown;
  kill(signal?: NodeJS.Signals): boolean;
};

export type OpenCodeSpawner = (plan: OpenCodeSpawnPlan & { cwd: string }) => OpenCodeChild;

export const defaultOpenCodeSpawner: OpenCodeSpawner = (plan) => {
  const child: ChildProcess = spawn(plan.command, plan.args, {
    cwd: plan.cwd,
    windowsHide: true,
    windowsVerbatimArguments: plan.windowsVerbatimArguments,
    stdio: ['pipe', 'pipe', 'pipe'],
    env: process.env,
  });
  return child as unknown as OpenCodeChild;
};

/**
 * 杀进程树:Windows 用 taskkill /T /F(子进程的孙进程一并回收),
 * POSIX 先 TERM、宽限后 KILL。best-effort:失败不抛。
 */
export function killOpenCodeChildTree(
  child: OpenCodeChild,
  opts: { platform?: NodeJS.Platform; forceAfterMs?: number; spawnTaskkill?: (pid: number) => void } = {},
): void {
  const platform = opts.platform ?? process.platform;
  if (platform === 'win32' && child.pid) {
    try {
      if (opts.spawnTaskkill) opts.spawnTaskkill(child.pid);
      else {
        const tk = spawn('taskkill.exe', ['/PID', String(child.pid), '/T', '/F'], {
          windowsHide: true, stdio: 'ignore',
        });
        tk.on('error', () => { try { child.kill(); } catch { /* 已退出 */ } });
      }
      return;
    } catch {
      // 落到 child.kill 兜底
    }
  }
  try { child.kill('SIGTERM'); } catch { /* 已退出 */ }
  const timer = setTimeout(() => {
    try { child.kill('SIGKILL'); } catch { /* 已退出 */ }
  }, opts.forceAfterMs ?? 3000);
  timer.unref?.();
}

// ---------------------------------------------------------------- 一次性捕获(models / --help / --version / session delete)

export type CaptureResult = { code: number | null; stdout: string; stderr: string };
export type OpenCodeCaptureRunner = (
  args: string[],
  opts: { cwd?: string; timeoutMs?: number },
) => Promise<CaptureResult>;

const CAPTURE_MAX_BYTES = 2 * 1024 * 1024;

export function makeCaptureRunner(deps: {
  resolver?: () => ResolvedOpenCodeBin;
  spawner?: OpenCodeSpawner;
  platform?: NodeJS.Platform;
} = {}): OpenCodeCaptureRunner {
  const spawner = deps.spawner ?? defaultOpenCodeSpawner;
  return (args, opts) => new Promise<CaptureResult>((resolve, reject) => {
    let child: OpenCodeChild;
    try {
      const bin = (deps.resolver ?? (() => resolveOpenCodeBin()))();
      const plan = buildOpenCodeSpawnPlan(bin, args);
      child = spawner({ ...plan, cwd: opts.cwd ?? process.cwd() });
    } catch (e) {
      reject(e instanceof Error ? e : new Error(String(e)));
      return;
    }
    let stdout = '';
    let stderr = '';
    let settled = false;
    const timeoutMs = opts.timeoutMs ?? 10_000;
    const timer = setTimeout(() => {
      killOpenCodeChildTree(child, { platform: deps.platform, forceAfterMs: 1000 });
      finish(null, true);
    }, timeoutMs);
    timer.unref?.();
    const finish = (code: number | null, timedOut = false) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (timedOut) {
        const err = new Error(`OpenCode 命令超时(${Math.round(timeoutMs / 1000)}s): opencode ${args.join(' ')}`);
        (err as { code?: string }).code = 'ETIMEDOUT';
        reject(err);
        return;
      }
      resolve({ code, stdout, stderr });
    };
    child.stdout?.on('data', (chunk: Buffer | string) => {
      if (stdout.length < CAPTURE_MAX_BYTES) stdout += String(chunk).slice(0, CAPTURE_MAX_BYTES - stdout.length);
    });
    child.stderr?.on('data', (chunk: Buffer | string) => {
      if (stderr.length < CAPTURE_MAX_BYTES) stderr += String(chunk).slice(0, CAPTURE_MAX_BYTES - stderr.length);
    });
    child.on('error', (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(err);
    });
    child.on('close', (code) => finish(code));
    try {
      child.stdin?.on?.('error', () => {});
      child.stdin?.end();
    } catch { /* stdin 已关 */ }
  });
}

export const defaultCaptureRunner: OpenCodeCaptureRunner = makeCaptureRunner();

/** spawn 失败翻成可读文案:找不到 CLI 是最常见情形,必须说清下一步。 */
export function describeOpenCodeSpawnError(error: unknown): string {
  const err = error as { code?: string; message?: string } | null;
  const code = err?.code ?? '';
  const message = err?.message ?? String(error);
  if (code === 'ENOENT' || /ENOENT|not recognized|不是内部或外部命令/i.test(message)) {
    return '找不到 OpenCode CLI:请确认服务端电脑已安装 OpenCode 并能在命令行运行 `opencode --version`,或设置 OPENCODE_BIN 指向 opencode 可执行文件';
  }
  if (code === 'EACCES' || code === 'EPERM') {
    return `OpenCode CLI 无法执行(权限不足):${message}`;
  }
  if (code === 'ETIMEDOUT') return message;
  return `OpenCode CLI 启动失败:${message}`;
}

/**
 * best-effort 删除 OpenCode provider 会话(`opencode session delete <id>`)。
 * 该子命令在不同 CLI 版本上未必存在——失败/超时一律吞掉,绝不阻塞或弄失败 App 侧删除。
 */
export async function deleteOpenCodeProviderSession(
  providerSessionId: string,
  runner: OpenCodeCaptureRunner = defaultCaptureRunner,
  timeoutMs = 3000,
): Promise<boolean> {
  if (!isValidOpenCodeSessionId(providerSessionId)) return false;
  try {
    const r = await runner(['session', 'delete', providerSessionId], { timeoutMs });
    return r.code === 0;
  } catch {
    return false;
  }
}
