import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { randomBytes } from 'node:crypto';

export type ServerConfig = {
  token: string;
  port: number;
  dataDir: string;
  /** Codex 自定义模型路由表(第三方端点);不存在则只有官方目录 */
  routesPath: string;
  claudeRoutesPath: string;
  publicDir: string;
  /** web 端构建产物目录:非空则挂 SPA 静态托管(根路径直接出 web 登录页) */
  webDir: string;
  /** 项目文件夹总目录:子文件夹 = 项目,新建/移动会话从这里选 */
  projectsRoot: string;
  approvalTimeoutMs: number;
};

/**
 * 环境变量前缀 CODEXF_(与 Claude-Flutter 的 ZCODE_ 分开:两个服务端可以同机共存,
 * 数据目录/端口/令牌互不串)。默认端口沿用原 codex-flutter server 的 3005。
 */
export function defaultDataDir(): string {
  return process.env.CODEXF_DATA_DIR ?? path.join(os.homedir(), '.codex-flutter-server');
}

/** 弱令牌判定:知名弱口令,或长度不足 24(随机串 128bit 熵不到)。只用于告警/health 暴露,不改放行逻辑。 */
export function isWeakToken(token: string): boolean {
  return token === '123456' || token.length < 24;
}

export function loadOrCreateConfig(dataDir = defaultDataDir()): ServerConfig {
  fs.mkdirSync(dataDir, { recursive: true });
  // 静态分发目录(/download/*):放 APK 等给手机直接下载的文件,免鉴权
  const publicDir = process.env.CODEXF_PUBLIC_DIR ?? path.join(dataDir, 'public');
  fs.mkdirSync(publicDir, { recursive: true });
  const projectsRoot = process.env.CODEXF_PROJECTS_ROOT ?? path.join(os.homedir(), 'codex-projects');
  fs.mkdirSync(projectsRoot, { recursive: true });
  const file = path.join(dataDir, 'config.json');
  let stored: { token?: string } = {};
  try {
    stored = JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    // 首次运行,文件不存在
  }
  // token:env 显式指定最优先;存储值照用;首启无存储值才随机生成。
  const token = process.env.CODEXF_TOKEN ?? (stored.token || randomBytes(18).toString('base64url'));
  if (stored.token !== token) {
    fs.writeFileSync(file, JSON.stringify({ token }, null, 2));
  }
  // 弱令牌启动告警:0.0.0.0 + 弱令牌 = 局域网内任何设备可驱动 Codex 执行任意命令
  if (isWeakToken(token)) {
    console.warn(
      '[codex-flutter-server] ⚠️ 正在以弱令牌运行:0.0.0.0 监听下,局域网内任何设备都可能凭它驱动 Codex 执行任意命令。\n' +
      '[codex-flutter-server]    换强令牌:设 CODEXF_TOKEN 环境变量,或删除配置文件里的 token 字段后重启(会自动生成强令牌)。',
    );
  }
  return {
    token,
    port: Number(process.env.CODEXF_PORT) || 3005,
    dataDir,
    webDir: process.env.CODEXF_WEB_DIR ?? path.join(dataDir, 'web'),
    routesPath: process.env.CODEXF_CODEX_ROUTES_PATH
      ?? path.join(os.homedir(), 'litellm', 'codex-routes.json'),
    claudeRoutesPath: process.env.CODEXF_CLAUDE_ROUTES_PATH
      ?? path.join(os.homedir(), 'litellm', 'claude-routes.json'),
    publicDir,
    projectsRoot,
    approvalTimeoutMs: Number(process.env.CODEXF_APPROVAL_TIMEOUT_MS) || 10 * 60 * 1000,
  };
}
