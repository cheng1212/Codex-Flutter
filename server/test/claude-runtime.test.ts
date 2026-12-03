import { describe, expect, it } from 'vitest';
import { ClaudeRuntime } from '../src/claude/runtime.js';
import type { ProtocolEvent } from '../src/protocol/types.js';
import type { Options } from '@anthropic-ai/claude-agent-sdk';

describe('ClaudeRuntime', () => {
  it('normalizes streaming text and uses the new provider ID only after SDK fork', async () => {
    const sent: Options[] = [];
    const events: ProtocolEvent[] = [];
    const runtime = new ClaudeRuntime({
      appSessionId: 'local01', cwd: '.',
      providerSessionId: 'source-provider', forkSession: true,
      model: 'sonnet', permissionMode: 'plan', thinkingLevel: 'high',
      emit: (ev) => events.push(ev),
      queryFn({ prompt, options }) {
        sent.push(options);
        return (async function* () {
          const user = await prompt[Symbol.asyncIterator]().next();
          expect(user.value).toMatchObject({ type: 'user' });
          yield { type: 'system', subtype: 'init', session_id: 'fork-provider' };
          yield { type: 'stream_event', event: { type: 'content_block_delta', delta: { type: 'text_delta', text: '你好' } } };
          yield { type: 'assistant', message: { content: [{ type: 'text', text: '你好' }] } };
          yield { type: 'result', subtype: 'success', usage: { input_tokens: 7 }, total_cost_usd: 100 };
        })();
      },
    });
    await runtime.send('第一次');
    await runtime.send('继续');
    expect(sent[0]).toMatchObject({ resume: 'source-provider', forkSession: true,
      model: 'sonnet', permissionMode: 'plan', effort: 'high', includePartialMessages: true });
    expect(sent[1].resume).toBe('fork-provider');
    expect(sent[1].forkSession).toBeUndefined();
    expect(events.filter((ev) => ev.kind === 'session_created')).toEqual([
      { kind: 'session_created', providerSessionId: 'fork-provider' },
    ]);
    expect(events).toContainEqual({ kind: 'stream_delta', content: '你好' });
    expect(events.find((ev) => ev.kind === 'usage')).toMatchObject({ inputTokens: 7, totalCostUsd: 0 });
    expect(events.filter((ev) => ev.kind === 'complete')).toEqual([
      { kind: 'complete', exitCode: 0, aborted: false },
      { kind: 'complete', exitCode: 0, aborted: false },
    ]);
  });

  it('preserves the provider ID on a failed resume and surfaces a readable error', async () => {
    const events: ProtocolEvent[] = [];
    const runtime = new ClaudeRuntime({
      appSessionId: 'local02', cwd: '.', providerSessionId: 'existing',
      emit: (ev) => events.push(ev),
      queryFn() {
        return (async function* () {
          yield { type: 'result', subtype: 'error_during_execution', startup_failure_reason: 'resume_target_not_found' };
        })();
      },
    });
    await runtime.send('继续原会话');
    expect(runtime.currentProviderSessionId()).toBe('existing');
    expect(events).toContainEqual({ kind: 'error', content: '找不到原来的 Claude Code 会话。已保留 App 历史，可另建会话继续。' });
    expect(events.at(-1)).toEqual({ kind: 'complete', exitCode: 1, aborted: false });
  });
});
