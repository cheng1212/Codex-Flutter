import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { describe, expect, it } from 'vitest';
import { restartPlan, spawnRestart } from '../src/restart.js';

describe('restartPlan · 自我重启命令推导', () => {
  it('复现当前启动方式:execPath + argv[1..] + 原 cwd', () => {
    const plan = restartPlan({
      execPath: 'C:\\node\\node.exe',
      argv: [
        'C:\\node\\node.exe',
        '--require', 'D:\\WorkSpace\\zcode-dev\\server\\node_modules\\tsx\\dist\\preflight.cjs',
        '--import', 'file:///D:/WorkSpace/zcode-dev/server/node_modules/tsx/dist/loader.mjs',
        'src/index.ts',
      ],
      cwd: 'D:\\WorkSpace\\zcode-dev\\server',
      logFile: 'C:\\Users\\x\\.codex-flutter-server\\server.out.log',
    });
    expect(plan.cmd).toBe('C:\\node\\node.exe');
    // 去掉 argv[0](node 自身),其余参数原样保留——相对入口 src/index.ts 靠 cwd 解析
    expect(plan.args).toEqual([
      '--require', 'D:\\WorkSpace\\zcode-dev\\server\\node_modules\\tsx\\dist\\preflight.cjs',
      '--import', 'file:///D:/WorkSpace/zcode-dev/server/node_modules/tsx/dist/loader.mjs',
      'src/index.ts',
    ]);
    expect(plan.args).not.toContain('C:\\node\\node.exe');
    expect(plan.cwd).toBe('D:\\WorkSpace\\zcode-dev\\server');
    expect(plan.logFile).toContain('server.out.log');
  });

  it('编译产物启动(node dist/index.js)同样复现', () => {
    const plan = restartPlan({
      execPath: 'C:\\node\\node.exe',
      argv: ['C:\\node\\node.exe', 'dist/index.js'],
      cwd: 'D:\\WorkSpace\\zcode-dev\\server',
      logFile: 'log.txt',
    });
    expect(plan.args).toEqual(['dist/index.js']);
  });

  it('日志文件打不开也不能让重启失败(EBUSY 降级)', () => {
    // 用一个目录当"日志文件":openSync 必失败(实测旧进程 stdout 占着日志时会 EBUSY)
    const dirAsLog = fs.mkdtempSync(path.join(os.tmpdir(), 'zcode-restart-'));
    const plan = restartPlan({
      execPath: process.execPath,
      argv: [process.execPath, '-e', 'process.exit(0)'],
      cwd: process.cwd(),
      logFile: dirAsLog, // 目录 → 打不开
    });
    // 关键:不抛异常(spawn 仍执行),且返回 pid
    expect(() => spawnRestart(plan)).not.toThrow();
    const pid = spawnRestart(plan);
    expect(typeof pid === 'number' || pid === undefined).toBe(true);
    fs.rmSync(dirAsLog, { recursive: true, force: true });
  });
});
