import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { PassThrough, Writable } from 'node:stream';
import { describe, expect, it, vi } from 'vitest';
import { WorkBuddyRuntime } from '../src/workbuddy/runtime.js';
import { WB_AUTH_ERROR, workBuddyCliPlan, workBuddyModelCatalog, type WorkBuddyChild } from '../src/workbuddy/acp.js';
import type { ProtocolEvent } from '../src/protocol/types.js';
import { buildApp } from '../src/http.js';
import { createSession, getSession, getSessionByProviderSessionId, openDb } from '../src/db.js';

type Frame = { id?: number | string; method?: string; params?: Record<string, unknown>; result?: unknown };
type Deliver = (frame: Omit<Frame, 'jsonrpc'> & Record<string, unknown>) => void;
function fakeAcp(onFrame: (frame: Frame, push: Deliver) => boolean | void) {
  const calls: Frame[] = [];
  const child = new EventEmitter();
  const stdout = new PassThrough();
  const push: Deliver = (frame) => stdout.write(JSON.stringify({ jsonrpc: '2.0', ...frame }) + '\n');
  const stdin = new Writable({
    write(chunk, _encoding, done) {
      const frame = JSON.parse(String(chunk)) as Frame;
      calls.push(frame);
      queueMicrotask(() => {
        if (onFrame(frame, push)) return;
        const id = frame.id;
        switch (frame.method) {
          case 'initialize':
            push({ id, result: { protocolVersion: 1, agentCapabilities: { loadSession: true } } }); break;
          case 'session/new':
            push({ id, result: { sessionId: 'wb-provider-session' } }); break;
          case 'session/load':
            push({ method: 'session/update', params: {
              sessionId: frame.params?.sessionId,
              update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: '不要重复导入历史' } },
            } });
            push({ id, result: {} }); break;
          case 'session/prompt':
            for (const text of ['你', '好']) push({ method: 'session/update', params: {
              sessionId: frame.params?.sessionId,
              update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text } },
            } });
            push({ id, result: { stopReason: 'end_turn' } }); break;
        }
      });
      done();
    },
    final(done) { queueMicrotask(() => child.emit('close', 0, null)); done(); },
  });
  return { calls, child: Object.assign(child, { stdin, stdout, stderr: new PassThrough() }) as unknown as WorkBuddyChild };
}
function runtime(emit: (event: ProtocolEvent) => void, spawn: () => WorkBuddyChild) {
  return new WorkBuddyRuntime({
    cwd: process.cwd(), plan: () => ({ command: 'fake', args: ['--acp'] }), emit, spawn,
  });
}
function finish(events: ProtocolEvent[]) { return events.filter((ev) => ev.kind === 'complete'); }

describe('WorkBuddy ACP isolation', () => {
  it('creates then reloads the same session, ignores replay and emits one complete each turn', async () => {
    const first = fakeAcp(() => {});
    const second = fakeAcp(() => {});
    const events: ProtocolEvent[] = [];
    const clients = [first, second];
    const rt = runtime((ev) => events.push(ev), () => clients.shift()!.child);
    await rt.send('first');
    await rt.send('second');
    expect(first.calls.some((f) => f.method === 'session/new')).toBe(true);
    expect(second.calls.find((f) => f.method === 'session/load')?.params?.sessionId).toBe('wb-provider-session');
    expect(second.calls.find((f) => f.method === 'session/prompt')?.params?.prompt).toEqual([{ type: 'text', text: 'second' }]);
    expect(events.filter((ev) => ev.kind === 'session_created')).toHaveLength(1);
    expect(events.filter((ev) => ev.kind === 'text').map((ev) => ev.content)).toEqual(['你好', '你好']);
    expect(events.filter((ev) => ev.kind === 'stream_delta').map((ev) => ev.content)).toEqual(['你', '好', '你', '好']);
    expect(finish(events)).toEqual(Array(2).fill({ kind: 'complete', exitCode: 0, aborted: false }));
  });

  it('does not save a new provider ID or report success for a login failure', async () => {
    const fake = fakeAcp((f, push) => {
      if (f.method !== 'session/prompt') return;
      push({ id: f.id, error: { code: -32000, message: 'Authentication required' } });
      return true;
    });
    const events: ProtocolEvent[] = [];
    const rt = runtime((ev) => events.push(ev), () => fake.child);
    await rt.send('hello');
    expect(rt.currentProviderSessionId()).toBeNull();
    expect(events).toContainEqual(expect.objectContaining({ kind: 'error', content: WB_AUTH_ERROR }));
    expect(finish(events)).toEqual([{ kind: 'complete', exitCode: 1, aborted: false }]);
  });

  it('does not misreport a generic ACP server error as missing login', async () => {
    const fake = fakeAcp((f, push) => {
      if (f.method !== 'session/prompt') return;
      push({ id: f.id, error: { code: -32000, message: 'Model capacity exceeded' } });
      return true;
    });
    const events: ProtocolEvent[] = [];
    await runtime((ev) => events.push(ev), () => fake.child).send('hello');
    expect(events).toContainEqual(expect.objectContaining({ kind: 'error', content: expect.stringContaining('拒绝 ACP 请求') }));
    expect(events).not.toContainEqual(expect.objectContaining({ kind: 'error', content: WB_AUTH_ERROR }));
    expect(finish(events)).toEqual([{ kind: 'complete', exitCode: 1, aborted: false }]);
  });

  it('uses the upstream allow-once option only and finishes a cancelled turn', async () => {
    let choiceRpc: Frame | undefined;
    let prompt: Frame | undefined;
    let resolved = 0;
    const fake = fakeAcp((f, push) => {
      if (f.method === 'session/prompt') {
        prompt = f;
        push({ id: 'tool-1', method: 'session/request_permission', params: {
          sessionId: f.params?.sessionId,
          toolCall: { title: 'Review edit', rawInput: { path: 'example' } },
          options: [
            { kind: 'allow_always', optionId: 'always' },
            { kind: 'allow_once', optionId: 'allow-once' },
            { kind: 'reject_once', optionId: 'reject-once' },
          ],
        } });
        return true;
      }
      if (f.id === 'tool-1') { choiceRpc = f; return true; }
      if (f.method === 'session/cancel') {
        push({ id: prompt?.id, result: { stopReason: 'cancelled' } });
        return true;
      }
    });
    const events: ProtocolEvent[] = [];
    const approved: { resolve: () => void } = { resolve: () => {} };
    const seen = new Promise<void>((resolve) => { approved.resolve = resolve; });
    const rt = runtime((ev) => {
      events.push(ev);
      if (ev.kind === 'permission_request') {
        approved.resolve();
        rt.answerPermission(ev.requestId, { allow: true });
      }
      if (ev.kind === 'permission_resolved') resolved++;
    }, () => fake.child);
    const send = rt.send('edit');
    await seen;
    await rt.abort();
    await send;
    expect(choiceRpc?.result).toEqual({ outcome: { outcome: 'selected', optionId: 'allow-once' } });
    expect(fake.calls.some((f) => f.method === 'session/cancel')).toBe(true);
    expect(resolved).toBe(1);
    expect(finish(events)).toEqual([{ kind: 'complete', exitCode: 1, aborted: true }]);
  });

  it('rejects attachments without starting a CLI', async () => {
    const events: ProtocolEvent[] = [];
    const spawn = vi.fn();
    const rt = runtime((ev) => events.push(ev), spawn);
    await rt.send('hello', [], ['/should-not-read']);
    expect(spawn).not.toHaveBeenCalled();
    expect(events).toContainEqual(expect.objectContaining({ kind: 'error', content: expect.stringContaining('附件') }));
    expect(finish(events)).toHaveLength(1);
  });

  it('requires an explicit CLI file and emits an argv array with a default permission mode', () => {
    expect(() => workBuddyCliPlan({})).toThrow('未配置');
    expect(() => workBuddyCliPlan({ CODEXF_WORKBUDDY_CLI: 'relative.mjs' })).toThrow('绝对文件路径');
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'wb-cli-'));
    const file = path.join(directory, 'example CLI.mjs');
    try {
      fs.writeFileSync(file, 'export {};');
      expect(workBuddyCliPlan({ CODEXF_WORKBUDDY_CLI: file })).toEqual({
        command: process.execPath, args: [file, '--acp', '--permission-mode', 'default'],
      });
      const launcher = path.join(directory, 'codebuddy');
      fs.writeFileSync(launcher, '#!/usr/bin/env node\nrequire("../dist/codebuddy-headless");');
      expect(workBuddyCliPlan({ CODEXF_WORKBUDDY_CLI: launcher })).toEqual({
        command: process.execPath, args: [launcher, '--acp', '--permission-mode', 'default'],
      });
    } finally { fs.rmSync(directory, { recursive: true, force: true }); }
  });
});

describe('WorkBuddy HTTP and persisted engine', () => {
  it('preserves WorkBuddy rows on reopen and scopes provider IDs by engine', () => {
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'wb-engine-'));
    const file = path.join(directory, 'saved.db');
    try {
      const db = openDb(file);
      const old = createSession(db, { providerSessionId: 'same-provider-id' });
      const wb = createSession(db, { engine: 'workbuddy', providerSessionId: 'same-provider-id' });
      db.close();
      const reopened = openDb(file);
      try {
        expect(getSession(reopened, wb.id)?.engine).toBe('workbuddy');
        expect(getSessionByProviderSessionId(reopened, 'same-provider-id')?.id).toBe(old.id);
        expect(getSessionByProviderSessionId(reopened, 'same-provider-id', 'workbuddy')?.id).toBe(wb.id);
      } finally { reopened.close(); }
    } finally { fs.rmSync(directory, { recursive: true, force: true }); }
  });

  it('reports the exact provider, forbids unsafe overrides and does not silently fork', async () => {
    const db = openDb(':memory:');
    const app = await buildApp({ db, routesPath: '/missing-routes', token: 'test-secret' });
    const headers = { authorization: 'Bearer test-secret' };
    try {
      const catalog = await app.inject({ method: 'GET', url: '/api/models/grouped?engine=workbuddy', headers });
      expect(catalog.json()).toMatchObject({ engine: 'workbuddy', authState: 'unverified', attachments: false });
      expect(catalog.json()).toEqual(workBuddyModelCatalog());
      const session = await app.inject({ method: 'POST', url: '/api/sessions', headers, payload: { engine: 'workbuddy' } });
      expect(session.json().engine).toBe('workbuddy');
      const sessionUrl = '/api/sessions/' + session.json().id;
      for (const payload of [{ engine: 'codex' }, { permissionMode: 'bypassPermissions' }, { providerSessionId: 'foreign' }, { model: 'not-default' }]) {
        const response = await app.inject({ method: 'PATCH', url: sessionUrl, headers, payload });
        expect(response.statusCode).toBe(400);
      }
      expect((await app.inject({ method: 'POST', url: sessionUrl + '/fork', headers })).statusCode).toBe(409);
    } finally {
      await app.close();
      db.close();
    }
  });
});
