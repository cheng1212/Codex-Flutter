#!/usr/bin/env node
// Codex Flutter 手机桥(MCP stdio 服务器,零依赖):
// Codex SDK(codex exec)没有 canUseTool 这类交互回调,也没有 Claude Code 的
// CronCreate / AskUserQuestion 内置工具。服务端在每轮 codex exec 的 --config 里挂上本脚本,
// 给模型补上这几样工具,经 HTTP 回调本机服务端:
//   - CronCreate / CronDelete / CronList:定时任务落进服务端 crons 表,由服务端调度器到点触发
//   - AskUserQuestion:在手机上弹问询卡,阻塞到用户作答(对齐 Claude-Flutter 的问询卡)
// 协议:MCP over stdio,换行分隔的 JSON-RPC 2.0。只实现 initialize / tools/list / tools/call / ping。
// 环境变量(服务端注入):CODEXF_URL、CODEXF_TOKEN、CODEXF_SESSION_ID。
import http from 'node:http';
import https from 'node:https';
import readline from 'node:readline';

const BASE = (process.env.CODEXF_URL || 'http://127.0.0.1:3005').replace(/\/+$/, '');
const TOKEN = process.env.CODEXF_TOKEN || '';
const SESSION = process.env.CODEXF_SESSION_ID || '';

const TOOLS = [
  {
    name: 'CronCreate',
    description:
      '在手机端 Codex Flutter 里创建定时任务:到点后服务端会自动把 prompt 作为一条新消息发进当前会话。' +
      'cron 为标准 5 段表达式(分 时 日 月 周,服务器本地时区)。recurring=false 表示只触发一次。',
    inputSchema: {
      type: 'object',
      properties: {
        cron: { type: 'string', description: '5 段 cron 表达式,如 "0 9 * * 1-5"' },
        prompt: { type: 'string', description: '到点时发给本会话的消息内容' },
        recurring: { type: 'boolean', description: '是否重复触发,默认 true' },
      },
      required: ['cron', 'prompt'],
      additionalProperties: false,
    },
  },
  {
    name: 'CronDelete',
    description: '删除当前会话的一个定时任务(id 取自 CronCreate / CronList 的返回)。',
    inputSchema: {
      type: 'object',
      properties: { id: { type: 'string', description: '定时任务 id' } },
      required: ['id'],
      additionalProperties: false,
    },
  },
  {
    name: 'CronList',
    description: '列出当前会话的定时任务(含暂停中的),带下次触发时间。',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
  },
  {
    name: 'AskUserQuestion',
    description:
      '需要用户做选择/确认时,在用户手机上弹出问询卡并等待回答(1-4 个问题,每题 2-4 个选项)。' +
      '用户可能选择跳过,此时按你的最佳判断继续。',
    inputSchema: {
      type: 'object',
      properties: {
        questions: {
          type: 'array',
          minItems: 1,
          maxItems: 4,
          items: {
            type: 'object',
            properties: {
              question: { type: 'string', description: '完整的问题' },
              header: { type: 'string', description: '很短的标签(≤12 字)' },
              multiSelect: { type: 'boolean', description: '是否允许多选' },
              options: {
                type: 'array',
                minItems: 2,
                maxItems: 4,
                items: {
                  type: 'object',
                  properties: {
                    label: { type: 'string' },
                    description: { type: 'string' },
                  },
                  required: ['label'],
                },
              },
            },
            required: ['question', 'options'],
          },
        },
      },
      required: ['questions'],
      additionalProperties: false,
    },
  },
];

// 不用全局 fetch:它底层 undici 的 headersTimeout 默认 300s,AskUserQuestion 是长轮询
// (用户可能隔很久才作答),5 分钟一到 fetch 就抛 "fetch failed",模型拿到调用失败、手机上的卡却还挂着。
// node:http 默认不设响应超时,等多久由 MCP 的 tool_timeout_sec(1 小时)兜底。
function api(method, path, body) {
  return new Promise((resolve, reject) => {
    const url = new URL(BASE + path);
    const payload = body === undefined ? undefined : JSON.stringify(body);
    const req = (url.protocol === 'https:' ? https : http).request(url, {
      method,
      headers: {
        authorization: `Bearer ${TOKEN}`,
        'content-type': 'application/json',
        ...(payload === undefined ? {} : { 'content-length': Buffer.byteLength(payload) }),
      },
    }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('error', reject);
      res.on('end', () => {
        const text = Buffer.concat(chunks).toString('utf8');
        let data = null;
        try { data = text ? JSON.parse(text) : null; } catch { data = { raw: text }; }
        const status = res.statusCode ?? 0;
        if (status < 200 || status >= 300) reject(new Error((data && data.error) || `HTTP ${status}`));
        else resolve(data);
      });
    });
    req.on('error', reject);
    if (payload !== undefined) req.write(payload);
    req.end();
  });
}

const ok = (text) => ({ content: [{ type: 'text', text }] });
const fail = (text) => ({ content: [{ type: 'text', text }], isError: true });

async function callTool(name, args) {
  const a = args && typeof args === 'object' ? args : {};
  if (!SESSION) return fail('缺少 CODEXF_SESSION_ID:本工具只能在 Codex Flutter 服务端拉起的会话里使用');
  try {
    if (name === 'CronCreate') {
      const r = await api('POST', '/api/crons', {
        sessionId: SESSION, cron: String(a.cron ?? ''), prompt: String(a.prompt ?? ''),
        recurring: a.recurring !== false,
      });
      return ok(JSON.stringify({ id: r.id, cron: r.cron, next_fire: r.next_fire, recurring: r.recurring !== 0 }));
    }
    if (name === 'CronDelete') {
      await api('DELETE', `/api/crons/${encodeURIComponent(String(a.id ?? ''))}?session=${encodeURIComponent(SESSION)}`);
      return ok(JSON.stringify({ id: a.id, deleted: true }));
    }
    if (name === 'CronList') {
      const r = await api('GET', `/api/crons?session=${encodeURIComponent(SESSION)}&paused=1`);
      return ok(JSON.stringify((r.crons ?? []).map((c) => ({
        id: c.id, cron: c.cron, prompt: c.prompt, status: c.status, recurring: c.recurring !== 0, next_fire: c.next_fire,
      }))));
    }
    if (name === 'AskUserQuestion') {
      const r = await api('POST', `/api/sessions/${encodeURIComponent(SESSION)}/ask`, { questions: a.questions ?? [] });
      if (!r.answered) return ok(`用户没有回答(${r.reason || '已跳过'}),请按你的最佳判断继续。`);
      const lines = Object.entries(r.answers ?? {}).filter(([, ans]) => String(ans ?? '').trim()).map(([q, ans]) => `问:${q}\n答:${ans}`);
      if (lines.length === 0) return ok(`用户确认了,但没有选择具体选项${r.message ? `;留言:${r.message}` : ''}。请按你的最佳判断继续。`);
      return ok(`用户的回答:\n${lines.join('\n')}${r.message ? `\n留言:${r.message}` : ''}`);
    }
    return fail(`未知工具:${name}`);
  } catch (e) {
    return fail(`调用失败:${e instanceof Error ? e.message : String(e)}`);
  }
}

function reply(id, result) {
  process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id, result }) + '\n');
}
function replyError(id, code, message) {
  process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id, error: { code, message } }) + '\n');
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', (line) => {
  let msg;
  try { msg = JSON.parse(line); } catch { return; }
  if (!msg || typeof msg !== 'object') return;
  const { id, method, params } = msg;
  if (id === undefined || id === null) return; // 通知(notifications/initialized 等)无需应答
  if (method === 'initialize') {
    reply(id, {
      protocolVersion: params?.protocolVersion || '2025-06-18',
      capabilities: { tools: {} },
      serverInfo: { name: 'codex-flutter', version: '1.0.0' },
    });
  } else if (method === 'ping') {
    reply(id, {});
  } else if (method === 'tools/list') {
    reply(id, { tools: TOOLS });
  } else if (method === 'tools/call') {
    void callTool(params?.name, params?.arguments).then((r) => reply(id, r));
  } else {
    replyError(id, -32601, `method not found: ${method}`);
  }
});
rl.on('close', () => process.exit(0));
