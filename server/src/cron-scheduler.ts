// cron 调度器(架构级新功能):server 常驻循环,扫描到点的任务,
// 程序化触发对应会话(与 ws chat.send 同管线,由 gateway.triggerSession 提供)。
//
// 到期判定(修复前永不触发的根因):不能拿 listCrons 现算的 next_fire 判到期——
// 它恒在未来。正确口径:锚点(anchor_at,创建/恢复/重启时刻;老数据回落
// created_at)之后第一个计划时刻为到期点,now >= 该时刻即触发。
// - 调度器启动时刻也参与取大:停机期间错过的计划时刻不补跑,下一次是启动后
//   第一个计划时刻;
// - 触发成功后把已触发水位拨到 now:同一计划时刻不重复触发,长时间停摆后
//   也只补一轮,不逐分钟追赶爆发;
// - 会话正在运行(trigger 返回 false)→ 不拨水位,下轮扫描重试;skipped 只记
//   一笔/计划时刻,避免每 30s 灌一条历史;
// - recurring=false 触发后标记 done;
// - 扫描周期 30s:分钟粒度的 cron 语义下足够及时,且开销可忽略。
import type { Db } from './db.js';
import { getSession, listCrons, markCronDeleted, recordCronRun } from './db.js';
import { nextFire } from './cron.js';

export type CronTrigger = (sessionId: string, prompt: string) => boolean;

export type CronScheduler = {
  stop(): void;
  /** 跑一轮扫描(测试注入 now 用;生产由定时器调用)。返回本轮成功触发数。 */
  tick(): number;
};

export function startCronScheduler(
  db: Db,
  trigger: CronTrigger,
  tickMs = 30_000,
  nowFn: () => number = Date.now,
): CronScheduler {
  const startedAt = nowFn();
  // cronId → 已触发水位(ms):到期点 = 水位之后第一个计划时刻
  const firedUntil = new Map<string, number>();
  // cronId → 已记过 skipped 的计划时刻(ms),防历史灌水
  const skippedFor = new Map<string, number>();

  const tick = (): number => {
    let fired = 0;
    let rows;
    try {
      rows = listCrons(db).filter((row) => getSession(db, row.session_id) != null);
    } catch (e) {
      console.warn('[codex-flutter-server] cron scheduler list failed:', e instanceof Error ? e.message : e);
      return 0;
    }
    const now = nowFn();
    const activeIds = new Set(rows.map((r) => r.id));
    // 已暂停/删除的任务清掉内存水位:恢复时按新锚点重新起算,不补跑暂停期
    for (const id of [...firedUntil.keys()]) if (!activeIds.has(id)) firedUntil.delete(id);
    for (const id of [...skippedFor.keys()]) if (!activeIds.has(id)) skippedFor.delete(id);

    for (const r of rows) {
      try {
        const anchor = Math.max(
          startedAt,
          Date.parse(r.anchor_at ?? r.created_at) || 0,
        );
        const since = Math.max(anchor, firedUntil.get(r.id) ?? 0);
        const due = nextFire(r.cron, new Date(since));
        if (!due) continue; // 表达式非法/一年内不触发
        const fire = due.getTime();
        if (fire > now) continue; // 还没到点
        if (trigger(r.session_id, r.prompt)) {
          firedUntil.set(r.id, now);
          skippedFor.delete(r.id);
          recordCronRun(db, r.id, r.session_id, 'success');
          fired += 1;
          console.log(`[codex-flutter-server] cron fired: session=${r.session_id.slice(0, 8)} ${r.cron}`);
          if (r.recurring === 0) markCronDeleted(db, r.id); // 一次性任务触发即完成
        } else if (skippedFor.get(r.id) !== fire) {
          // 会话在跑(不打断当前回合)或会话不可用:记一笔但不计入"已跑次数",
          // 水位不拨,下轮扫描重试(一次性任务也不会因此永久丢失)
          skippedFor.set(r.id, fire);
          recordCronRun(db, r.id, r.session_id, 'skipped', '会话在运行或不可用,本轮跳过');
          console.log(`[codex-flutter-server] cron skipped: session=${r.session_id.slice(0, 8)} ${r.cron}`);
        }
      } catch (e) {
        // 单条任务异常不挡其他任务到点触发
        console.warn('[codex-flutter-server] cron scheduler tick failed for one cron:', e instanceof Error ? e.message : e);
      }
    }
    return fired;
  };

  const timer = setInterval(tick, tickMs);
  timer.unref?.();
  return { stop: () => clearInterval(timer), tick };
}
