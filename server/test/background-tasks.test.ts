// 后台任务登记表回归(与 Claude-Flutter 同一实现:Codex 当前不产生 task_* 事件,登记表保持通用)。
import { describe, expect, it } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

describe('BackgroundRegistry:task 生命周期', () => {
  it('与 Bash run_in_background 合并为一条;状态补丁;完成带输出文件', async () => {
    const { BackgroundRegistry, readOutputTail } = await import('../src/backgrounds.js');
    const reg = new BackgroundRegistry();
    reg.onToolUse('s1', 'Bash', 'tool9', { command: 'npm run build', run_in_background: true });
    reg.onTaskEvent('s1', {
      kind: 'task_started', taskId: 't1', toolUseId: 'tool9',
      description: '跑构建', taskType: 'local_bash', isBackgrounded: true,
    });
    let rows = reg.list('s1');
    expect(rows.length).toBe(1);
    expect(rows[0]).toMatchObject({ id: 'tool9', taskId: 't1', command: 'npm run build', status: 'running' });

    reg.onTaskEvent('s1', { kind: 'task_updated', taskId: 't1', status: 'killed' });
    expect(reg.list('s1')[0].status).toBe('killed');

    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'zcode-bg-'));
    const out = path.join(dir, 'out.log');
    fs.writeFileSync(out, 'l1\nl2\nl3\n', 'utf8');
    reg.onTaskEvent('s1', { kind: 'task_complete', taskId: 't1', status: 'completed', summary: '构建完成', outputFile: out });
    rows = reg.list('s1');
    expect(rows[0]).toMatchObject({ status: 'completed', summary: '构建完成', outputFile: out });
    expect(await readOutputTail(out)).toContain('l3');
    expect(await readOutputTail(path.join(dir, 'nope.log'))).toBe('');

    // toolUseId 不指向已登记行 → 自立条目
    reg.onTaskEvent('s1', { kind: 'task_started', taskId: 't2', description: '研究', taskType: 'local_agent', isBackgrounded: true });
    expect(reg.list('s1').length).toBe(2);
  });
});
