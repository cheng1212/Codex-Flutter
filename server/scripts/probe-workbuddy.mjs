#!/usr/bin/env node
// Read-only compatibility checks. No login, session creation, or desktop database access.
import { execFile } from 'node:child_process';
import { access, stat } from 'node:fs/promises';
import { delimiter, extname, isAbsolute, join } from 'node:path';
import { parseArgs, promisify } from 'node:util';

const exec = promisify(execFile);
const gatewayTokenKey = 'CODEXF_WB_PROBE_TOKEN';
const { [gatewayTokenKey]: token, ...childEnv } = process.env;

const help = `node server/scripts/probe-workbuddy.mjs [--desktop <absolute exe path>]
  [--cli-entry <absolute path to official CLI .exe or .js/.mjs/.cjs>]
  [--gateway http://127.0.0.1:<port>] [--desktop-session-stdin]
Optional gateway credential: CODEXF_WB_PROBE_TOKEN in this process only.
Run --desktop-session-stdin only with a disposable, deliberately opened desktop
test session: pipe its known ID on stdin. The ID never appears in the report.
The script does not install, launch a gateway, send prompts, or modify sessions.`;

const versionPattern = /\b\d+\.\d+\.\d+(?:\.[0-9]+|[-+][\da-z.-]+)?\b/i;

function loopbackOrigin(input) {
  if (!/^http:\/\/127\.0\.0\.1:[1-9]\d{0,4}\/?$/.test(input)) {
    throw new Error('Gateway must be http://127.0.0.1:<port>, not an external address or URL with credentials.');
  }
  try {
    return new URL(input).origin;
  } catch {
    throw new Error('Invalid gateway port.');
  }
}

async function probeVersion(file, args) {
  try {
    const { stdout } = await exec(file, args, {
      env: childEnv, timeout: 5000, windowsHide: true, maxBuffer: 8 * 1024,
    });
    const version = stdout.match(versionPattern)?.[0];
    return version ? { state: 'detected', version } : { state: 'version-not-reported' };
  } catch {
    return { state: 'version-check-failed' };
  }
}

async function desktopVersion(file) {
  if (!file) return { state: 'not-supplied' };
  if (process.platform !== 'win32') return { state: 'not-windows' };
  if (!isAbsolute(file) || extname(file).toLowerCase() !== '.exe') return { state: 'invalid-path' };
  try {
    if (!(await stat(file)).isFile()) return { state: 'not-a-file' };
  } catch {
    return { state: 'not-found' };
  }
  try {
    // Get version metadata; never execute the WorkBuddy desktop binary.
    const { stdout } = await exec('powershell.exe', [
      '-NoProfile', '-NonInteractive', '-Command',
      '(Get-Item -LiteralPath $env:CODEXF_WB_PROBE_DESKTOP_PATH).VersionInfo.ProductVersion',
    ], {
      env: { ...childEnv, CODEXF_WB_PROBE_DESKTOP_PATH: file },
      windowsHide: true, timeout: 5000, maxBuffer: 8 * 1024,
    });
    return { state: 'file-present', productVersion: stdout.match(versionPattern)?.[0] ?? null };
  } catch {
    return { state: 'file-present-version-unavailable' };
  }
}

async function cliVersion(file) {
  if (!file) {
    // PATH discovery is informational only until an executable is explicitly selected.
    const names = process.platform === 'win32' ? ['codebuddy.exe', 'codebuddy.cmd'] : ['codebuddy'];
    for (const dir of (process.env.PATH ?? '').split(delimiter).filter(isAbsolute)) {
      for (const name of names) {
        try {
          await access(join(dir, name));
          return { state: 'path-entry-present-not-executed', launcher: name };
        } catch { /* try next PATH entry */ }
      }
    }
    return { state: 'not-on-path' };
  }
  if (!isAbsolute(file)) return { state: 'absolute-path-required' };
  const extension = extname(file).toLowerCase();
  if (['.js', '.cjs', '.mjs'].includes(extension)) return probeVersion(process.execPath, [file, '--version']);
  if (extension === '.exe' || (process.platform !== 'win32' && extension === '')) {
    return probeVersion(file, ['--version']);
  }
  return { state: 'unsupported-launcher-use-cli-js-or-exe' };
}

async function getJson(origin, path) {
  const headers = { 'X-CodeBuddy-Request': '1', accept: 'application/json' };
  if (token) headers.authorization = `Bearer ${token}`;
  try {
    const r = await fetch(origin + path, { headers, redirect: 'manual', signal: AbortSignal.timeout(4500) });
    if (!r.ok) {
      await r.body?.cancel();
      const state = r.status === 401 || r.status === 403 ? 'not-authorized'
        : r.status >= 300 && r.status < 400 ? 'redirect-not-followed' : 'http-error';
      return { status: r.status, state };
    }
    // Limit memory even if the local service replies with an unexpectedly large body.
    const reader = r.body?.getReader();
    if (!reader) return { status: r.status, state: 'empty-body' };
    const parts = [];
    let size = 0;
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > 2 * 1024 * 1024) {
        await reader.cancel();
        return { status: r.status, state: 'body-too-large' };
      }
      parts.push(Buffer.from(value));
    }
    try {
      return { status: r.status, state: 'json', body: JSON.parse(Buffer.concat(parts).toString('utf8')) };
    } catch {
      return { status: r.status, state: 'not-json' };
    }
  } catch {
    return { state: 'unreachable-or-timeout' };
  }
}

function statusOnly({ status, state }) {
  return { status: status ?? null, state };
}

async function knownSessionId(enabled) {
  if (!enabled) return null;
  if (process.stdin.isTTY) throw new Error('Pipe an explicitly chosen desktop test session ID on stdin.');
  let value = '';
  for await (const chunk of process.stdin) {
    value += chunk;
    if (value.length > 256) throw new Error('Session ID must fit on one short line.');
  }
  value = value.trim();
  if (!/^[\w.:-]{1,128}$/.test(value)) throw new Error('Invalid test session ID.');
  return value;
}

async function gatewayProbe(origin, id) {
  const [health, spec] = await Promise.all([
    getJson(origin, '/api/v1/health'),
    getJson(origin, '/api/openapi.json'),
  ]);
  const paths = spec.body?.paths ?? {};
  const declared = {
    runs: Boolean(paths['/api/v1/runs']?.post),
    stream: Boolean(paths['/api/v1/runs/{runId}/stream']?.get),
    cancel: Boolean(paths['/api/v1/runs/{runId}/cancel']?.post),
    sessions: Boolean(paths['/api/v1/sessions']?.get),
    acp: Boolean(paths['/api/v1/acp/connect']?.post && paths['/api/v1/acp']?.post),
  };
  let match = { state: 'not-requested' };
  if (id) {
    const reply = await getJson(origin, '/api/v1/sessions?cwd=*');
    const data = reply.body?.data ?? reply.body;
    const rows = Array.isArray(data) ? data : data?.sessions;
    match = {
      ...statusOnly(reply),
      listed: Array.isArray(rows) ? rows.some(
        item => item && (item.sessionId === id || item.id === id || item.session_id === id),
      ) : null,
    };
  }
  return {
    health: { ...statusOnly(health), reportedOk: health.body?.data?.status === 'ok' },
    openapi: { ...statusOnly(spec), declared },
    desktopTestSession: match,
    // Listing a session is not proof of writable desktop parity, account or model availability.
    liveModelAndResume: 'not-tested',
  };
}

async function main() {
  let values;
  try {
    ({ values } = parseArgs({ options: {
      desktop: { type: 'string' },
      'cli-entry': { type: 'string' },
      gateway: { type: 'string' },
      'desktop-session-stdin': { type: 'boolean' },
      help: { type: 'boolean' },
    } }));
  } catch {
    throw new Error('Unrecognized or missing argument. Run with --help.');
  }
  if (values.help) return console.log(help);
  const origin = values.gateway ? loopbackOrigin(values.gateway) : null;
  if (values['desktop-session-stdin'] && !origin) throw new Error('Session comparison requires an explicit loopback gateway.');
  const id = await knownSessionId(values['desktop-session-stdin']);
  const [desktop, cli, gateway] = await Promise.all([
    desktopVersion(values.desktop),
    cliVersion(values['cli-entry']),
    origin ? gatewayProbe(origin, id) : { state: 'not-configured' },
  ]);
  console.log(JSON.stringify({ platform: process.platform, node: process.version, desktop, cli, gateway }, null, 2));
}
main().catch(error => {
  // All expected input errors above are fixed messages, not user data.
  console.error(error instanceof Error && [
    'Gateway must be http://127.0.0.1:<port>, not an external address or URL with credentials.',
    'Invalid gateway port.',
    'Unrecognized or missing argument. Run with --help.',
    'Session comparison requires an explicit loopback gateway.',
    'Pipe an explicitly chosen desktop test session ID on stdin.',
    'Session ID must fit on one short line.',
    'Invalid test session ID.',
  ].includes(error.message) ? error.message : 'WorkBuddy probe could not finish.');
  process.exitCode = 2;
});
