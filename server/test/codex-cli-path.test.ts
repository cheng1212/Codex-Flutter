// Codex CLI 路径解析:CODEX_CLI_PATH 失效(桌面版自动更新换目录)时自动重新解析,不再把过期路径交给子进程。
import { afterEach, describe, expect, it } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { cliPathFromConfig, codexPathOverride, findPackagedCodexCli, resolveCodexCliPath } from '../src/protocol/codex-options.js';

const tmpDirs: string[] = [];
function mkTmp(): string {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'codex-cli-path-'));
  tmpDirs.push(dir);
  return dir;
}
function touch(file: string): string {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, '');
  return file;
}

afterEach(() => {
  for (const dir of tmpDirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true });
});

describe('cliPathFromConfig', () => {
  it('优先读 [mcp_servers.node_repl.env].CODEX_CLI_PATH,兼容顶层 CODEX_CLI_PATH', () => {
    const dir = mkTmp();
    const nested = path.join(dir, 'nested.toml');
    fs.writeFileSync(nested, String.raw`[mcp_servers.node_repl.env]
CODEX_CLI_PATH = 'C:\Apps\Codex\codex.exe'
`);
    expect(cliPathFromConfig(nested)).toBe(String.raw`C:\Apps\Codex\codex.exe`);

    const top = path.join(dir, 'top.toml');
    fs.writeFileSync(top, String.raw`CODEX_CLI_PATH = 'C:\Top\codex.exe'` + '\n');
    expect(cliPathFromConfig(top)).toBe(String.raw`C:\Top\codex.exe`);
  });

  it('配置缺失或没有 CODEX_CLI_PATH 时返回 null', () => {
    const dir = mkTmp();
    expect(cliPathFromConfig(path.join(dir, 'missing.toml'))).toBeNull();
    const empty = path.join(dir, 'empty.toml');
    fs.writeFileSync(empty, 'model = "x"\n');
    expect(cliPathFromConfig(empty)).toBeNull();
  });
});

describe('findPackagedCodexCli', () => {
  it('在 WindowsApps 多个 Codex 版本中取最新的有效 codex.exe', () => {
    const programFiles = mkTmp();
    const base = path.join(programFiles, 'WindowsApps');
    const oldExe = touch(path.join(base, 'OpenAI.Codex_26.1209.2770.0_x64__abc', 'app', 'resources', 'codex.exe'));
    const newExe = touch(path.join(base, 'OpenAI.Codex_26.1212.2500.0_x64__abc', 'app', 'resources', 'codex.exe'));
    // 更新的版本目录存在但 exe 不完整时跳过,回退到上一个可用版本
    fs.mkdirSync(path.join(base, 'OpenAI.Codex_26.1301.1.0_x64__abc', 'app', 'resources'), { recursive: true });
    expect(findPackagedCodexCli(programFiles)).toBe(newExe);
    expect(findPackagedCodexCli(programFiles)).not.toBe(oldExe);
  });

  it('WindowsApps 不存在或没有安装时返回 null', () => {
    expect(findPackagedCodexCli(mkTmp())).toBeNull();
  });
});

describe('resolveCodexCliPath', () => {
  it('CODEX_CLI_PATH 指向存在的文件时优先使用它', () => {
    const dir = mkTmp();
    const envExe = touch(path.join(dir, 'env', 'codex.exe'));
    const cfgExe = touch(path.join(dir, 'cfg', 'codex.exe'));
    const cfg = path.join(dir, 'config.toml');
    fs.writeFileSync(cfg, `[mcp_servers.node_repl.env]\nCODEX_CLI_PATH = '${cfgExe}'\n`);
    expect(resolveCodexCliPath({ env: { CODEX_CLI_PATH: envExe }, configPath: cfg, programFiles: dir })).toBe(envExe);
  });

  it('CODEX_CLI_PATH 已失效(桌面版更新换目录)时自动回退到 config.toml 的新路径', () => {
    const dir = mkTmp();
    const cfgExe = touch(path.join(dir, 'new', 'codex.exe'));
    const cfg = path.join(dir, 'config.toml');
    fs.writeFileSync(cfg, `[mcp_servers.node_repl.env]\nCODEX_CLI_PATH = '${cfgExe}'\n`);
    const stale = path.join(dir, 'old', 'codex.exe'); // 不创建 → 已失效
    expect(resolveCodexCliPath({ env: { CODEX_CLI_PATH: stale }, configPath: cfg, programFiles: dir })).toBe(cfgExe);
  });

  it('环境变量与 config.toml 都失效时回退到 WindowsApps 最新安装', () => {
    const dir = mkTmp();
    const packaged = touch(path.join(dir, 'WindowsApps', 'OpenAI.Codex_26.1212.2500.0_x64__abc', 'app', 'resources', 'codex.exe'));
    const stale = path.join(dir, 'old', 'codex.exe');
    const cfg = path.join(dir, 'missing.toml');
    expect(resolveCodexCliPath({ env: { CODEX_CLI_PATH: stale }, configPath: cfg, programFiles: dir })).toBe(packaged);
  });

  it('全部来源都不可用时返回 undefined,交给 SDK 自带的平台包兜底', () => {
    const dir = mkTmp();
    expect(resolveCodexCliPath({ env: { CODEX_CLI_PATH: path.join(dir, 'old', 'codex.exe') }, configPath: path.join(dir, 'none.toml'), programFiles: dir })).toBeUndefined();
    expect(resolveCodexCliPath({ env: {}, configPath: path.join(dir, 'none.toml'), programFiles: dir })).toBeUndefined();
  });

  it('codexPathOverride 与 resolveCodexCliPath 使用同一套解析规则', () => {
    const dir = mkTmp();
    const exe = touch(path.join(dir, 'codex.exe'));
    const prev = process.env.CODEX_CLI_PATH;
    try {
      process.env.CODEX_CLI_PATH = exe;
      expect(codexPathOverride()).toBe(exe);
    } finally {
      if (prev === undefined) delete process.env.CODEX_CLI_PATH;
      else process.env.CODEX_CLI_PATH = prev;
    }
  });
});
