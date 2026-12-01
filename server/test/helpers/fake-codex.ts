// Codex SDK 假件:按 handler 脚本吐 ThreadEvent,记录每次 exec 的参数;顺带模拟 rollout 落盘。
// 事件形状对拍 @openai/codex-sdk 0.146 的 index.d.ts 与 codex-cli 0.146.1 的实测输出。
import fs from 'node:fs';
import path from 'node:path';
import type { Input, ThreadEvent, ThreadOptions } from '@openai/codex-sdk';
import type { CodexFactory } from '../../src/protocol/sdk-client.js';

export type FakeCall = {
  options: { config?: Record<string, unknown>; env?: Record<string, string>; codexPathOverride?: string };
  threadOptions: ThreadOptions;
  resumeId: string | null;
  input: Input;
  signal?: AbortSignal;
};

export function makeFactory(handler: (call: FakeCall, index: number) => AsyncGenerator<ThreadEvent>): { factory: CodexFactory; calls: FakeCall[] } {
  const calls: FakeCall[] = [];
  const thread = (options: FakeCall['options'], threadOptions: ThreadOptions | undefined, resumeId: string | null) => ({
    id: resumeId,
    async runStreamed(input: Input, turnOptions?: { signal?: AbortSignal }) {
      const call: FakeCall = { options, threadOptions: threadOptions ?? {}, resumeId, input, signal: turnOptions?.signal };
      calls.push(call);
      return { events: handler(call, calls.length - 1) };
    },
  });
  const factory: CodexFactory = (options) => ({
    startThread: (to) => thread(options, to, null),
    resumeThread: (id, to) => thread(options, to, id),
  });
  return { factory, calls };
}

/** 一直挂着直到 signal 中止(模拟长命令/等审批),中止时像 SDK 一样抛 AbortError。 */
export function untilAborted(signal?: AbortSignal): Promise<never> {
  return new Promise((_, reject) => {
    const fail = () => {
      const e = new Error('The operation was aborted');
      e.name = 'AbortError';
      reject(e);
    };
    if (signal?.aborted) fail();
    else signal?.addEventListener('abort', fail, { once: true });
  });
}

export function rolloutFile(root: string, threadId: string): string {
  const dir = path.join(root, '2026', '12', '01');
  fs.mkdirSync(dir, { recursive: true });
  return path.join(dir, `rollout-2026-12-01T01-00-00-${threadId}.jsonl`);
}

export const line = (type: string, payload: unknown) => JSON.stringify({ timestamp: '2026-12-01T01:00:00.000Z', type, payload });

/** 追加 rollout 行(首次写入自动补 session_meta)。 */
export function appendRollout(root: string, threadId: string, lines: string[], meta: Record<string, unknown> = {}): string {
  const file = rolloutFile(root, threadId);
  if (!fs.existsSync(file)) {
    fs.writeFileSync(file, line('session_meta', { id: threadId, session_id: threadId, cwd: '/work/demo', source: 'exec', thread_source: 'user', ...meta }) + '\n');
  }
  fs.appendFileSync(file, lines.map((l) => l + '\n').join(''));
  return file;
}

export const tokenCount = (total: [number, number, number], last: [number, number, number], window = 258400) => line('event_msg', {
  type: 'token_count',
  info: {
    total_token_usage: { input_tokens: total[0], cached_input_tokens: total[1], cache_write_input_tokens: 0, output_tokens: total[2], reasoning_output_tokens: 0, total_tokens: total[0] + total[2] },
    last_token_usage: { input_tokens: last[0], cached_input_tokens: last[1], cache_write_input_tokens: 0, output_tokens: last[2], reasoning_output_tokens: 0, total_tokens: last[0] + last[2] },
    model_context_window: window,
  },
});

export const usage = (input: number, cached: number, output: number) => ({
  input_tokens: input, cached_input_tokens: cached, cache_write_input_tokens: 0, output_tokens: output, reasoning_output_tokens: 0,
});
