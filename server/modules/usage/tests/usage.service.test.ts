import assert from 'node:assert/strict';
import test from 'node:test';

import { parseRolloutLines } from '@/modules/usage/usage.service.js';

const line = (timestamp: string, type: string, payload: Record<string, unknown>) =>
  JSON.stringify({ timestamp, type, payload });

const tokenCount = (timestamp: string, input: number, cached: number, output: number, rateLimits?: unknown) =>
  line(timestamp, 'event_msg', {
    type: 'token_count',
    info: { total_token_usage: { input_tokens: input, cached_input_tokens: cached, output_tokens: output, total_tokens: input + output } },
    ...(rateLimits ? { rate_limits: rateLimits } : {}),
  });

test('parseRolloutLines takes deltas of cumulative usage and skips repeats', () => {
  const parsed = parseRolloutLines([
    line('2026-12-01T02:00:00.000Z', 'turn_context', { model: 'gpt-5-codex' }),
    line('2026-12-01T02:00:00.000Z', 'event_msg', { type: 'task_started' }),
    tokenCount('2026-12-01T02:00:05.000Z', 1000, 400, 200),
    tokenCount('2026-12-01T02:00:06.000Z', 1000, 400, 200),
    tokenCount('2026-12-01T02:00:09.000Z', 2500, 1400, 300, {
      primary: { used_percent: 42, window_minutes: 300, resets_in_seconds: 600 },
      secondary: { used_percent: 10, window_minutes: 10080, resets_at: 1764900000 },
    }),
    line('2026-12-01T02:00:10.000Z', 'event_msg', { type: 'task_complete', last_agent_message: '全部完成' }),
  ]);

  assert.equal(parsed.deltas.length, 2);
  assert.deepEqual(
    parsed.deltas.map((d) => [d.input, d.cached, d.output, d.model]),
    [[1000, 400, 200, 'gpt-5-codex'], [1500, 1000, 100, 'gpt-5-codex']],
  );
  assert.equal(parsed.status, 'completed');
  assert.equal(parsed.preview, '全部完成');
  assert.equal(parsed.rateLimits?.primary?.usedPercent, 42);
  assert.equal(parsed.rateLimits?.primary?.resetsAt, '2026-12-01T02:10:09.000Z');
  assert.equal(parsed.rateLimits?.secondary?.resetsAt, new Date(1764900000 * 1000).toISOString());
});

test('parseRolloutLines marks unfinished and failed turns', () => {
  assert.equal(
    parseRolloutLines([line('2026-12-01T02:00:00.000Z', 'event_msg', { type: 'task_started' })]).status,
    'interrupted',
  );
  assert.equal(
    parseRolloutLines([
      line('2026-12-01T02:00:00.000Z', 'event_msg', { type: 'task_started' }),
      line('2026-12-01T02:00:01.000Z', 'event_msg', { type: 'error', message: 'boom' }),
    ]).status,
    'failed',
  );
});
