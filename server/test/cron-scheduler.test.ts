// cron 调度器到期判定:锚点之后第一个计划时刻到期即触发。
// 回归背景:listCrons 现算的 next_fire 恒在未来,旧调度器拿它判到期 → 永不触发。
import { describe, expect, it } from 'vitest';
import { openDb, createSession, registerCron, getCron, setCronStatus, listCronRuns } from '../src/db.js';
import { startCronScheduler } from '../src/cron-scheduler.js';

/** 造一个约 2 分钟后到期的每小时 cron,返回锚点时刻(ms)。 */
function setup(opts: { recurring?: boolean } = {}) {
  const db = openDb(':memory:');
  const s = createSession(db, { title: 's' });
  const minute = (new Date().getMinutes() + 2) % 60;
  const c = registerCron(db, s.id, { cron: `${minute} * * * *`, prompt: '巡检', recurring: opts.recurring });
  const anchor = Date.parse(c.created_at);
  let now = anchor;
  const calls: Array<{ sessionId: string; prompt: string }> = [];
  let triggerOk = true;
  const scheduler = startCronScheduler(db, (sessionId, prompt) => {
    calls.push({ sessionId, prompt });
    return triggerOk;
  }, 30_000, () => now);
  return {
    db, s, c, anchor, calls, scheduler,
    setNow: (ms: number) => { now = ms; },
    setTriggerOk: (ok: boolean) => { triggerOk = ok; },
  };
}

describe('cron scheduler · 到期触发', () => {
  it('保留已停用引擎的定时任务，但不触发', () => {
    const { db, s, c, anchor, calls, scheduler, setNow } = setup();
    try {
      db.prepare('UPDATE sessions SET engine=? WHERE id=?').run('workbuddy', s.id);
      setNow(anchor + 3 * 60_000);
      expect(scheduler.tick()).toBe(0);
      expect(calls).toEqual([]);
      expect(getCron(db, c.id)?.status).toBe('active');
    } finally {
      scheduler.stop();
      db.close();
    }
  });

  it('未到点不触发;到点触发一次;同一计划时刻不重复;下一周期再触发', () => {
    const { c, anchor, calls, scheduler, setNow } = setup();
    setNow(anchor + 5_000);
    expect(scheduler.tick()).toBe(0);
    expect(calls).toHaveLength(0);

    setNow(anchor + 3 * 60_000); // 已过到期点
    expect(scheduler.tick()).toBe(1);
    expect(calls).toEqual([{ sessionId: c.session_id, prompt: '巡检' }]);

    expect(scheduler.tick()).toBe(0); // 同一时刻重复扫描不重复触发
    expect(calls).toHaveLength(1);

    setNow(anchor + 65 * 60_000); // 下一个整点周期
    expect(scheduler.tick()).toBe(1);
    expect(calls).toHaveLength(2);
    scheduler.stop();
  });

  it('一次性任务触发后标记删除,不再触发', () => {
    const { db, c, anchor, calls, scheduler, setNow } = setup({ recurring: false });
    setNow(anchor + 3 * 60_000);
    expect(scheduler.tick()).toBe(1);
    expect(getCron(db, c.id)?.status).toBe('deleted');
    setNow(anchor + 65 * 60_000);
    expect(scheduler.tick()).toBe(0);
    expect(calls).toHaveLength(1);
    scheduler.stop();
  });

  it('会话在跑(trigger=false)不丢任务:下轮重试,skipped 只记一笔', () => {
    const { db, c, anchor, scheduler, setNow, setTriggerOk } = setup();
    setTriggerOk(false);
    setNow(anchor + 3 * 60_000);
    expect(scheduler.tick()).toBe(0);
    expect(scheduler.tick()).toBe(0); // 重试但不灌历史
    expect(listCronRuns(db, c.id).filter((r) => r.status === 'skipped')).toHaveLength(1);
    setTriggerOk(true);
    expect(scheduler.tick()).toBe(1); // 同一到期点重试成功
    expect(listCronRuns(db, c.id).filter((r) => r.status === 'success')).toHaveLength(1);
    scheduler.stop();
  });

  it('暂停中的任务到点不触发;恢复后按新锚点计时,不补跑暂停期', () => {
    const { db, c, anchor, calls, scheduler, setNow } = setup();
    setCronStatus(db, c.id, 'paused');
    setNow(anchor + 3 * 60_000);
    expect(scheduler.tick()).toBe(0);
    expect(calls).toHaveLength(0);
    // 恢复:锚点拨到恢复时刻(这里用假时钟对齐锚点,模拟真实恢复)
    setCronStatus(db, c.id, 'active');
    db.prepare('UPDATE crons SET anchor_at=? WHERE id=?')
      .run(new Date(anchor + 3 * 60_000).toISOString(), c.id);
    expect(scheduler.tick()).toBe(0); // 暂停期错过的那次不补跑
    setNow(anchor + 65 * 60_000);
    expect(scheduler.tick()).toBe(1); // 恢复后第一个计划时刻正常触发
    scheduler.stop();
  });
});
