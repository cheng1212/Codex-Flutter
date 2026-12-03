import type { FastifyInstance } from 'fastify';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { randomBytes, createHash } from 'node:crypto';
import type { Db } from './db.js';
import { createSession, listSessions, getSession, updateSession, deleteSession, listMessages, sessionUsageSummary, forkSession, buildSessionExport, listCrons, markCronDeleted, usageStats, getCron, setCronStatus, resetCron, listCronRuns, recordCronRun, registerCron } from './db.js';
import { nextFire } from './cron.js';
import { importLocalSessions, reloadSessionTranscript, listSubagents, readSubagentTranscript, subagentCounts, isTranscriptActive } from './local-sessions.js';
import { readOutputTail } from './backgrounds.js';
import { listProjects, createProject, renameProject, renameProjectSessions, deleteProjectDir, projectSessionIds } from './projects.js';
import { listModels, listModelGroups, OpenCodeModelCatalog } from './models.js';
import { engineLabel, isEngine, parseEngineQuery } from './engine.js';
import { claudeModelCatalog } from './claude/catalog.js';
import { workBuddyModelCatalog } from './workbuddy/acp.js';
import { deleteOpenCodeProviderSession, type OpenCodeCaptureRunner } from './opencode/cli.js';
import { normalizePermissionMode, ASK_TIMEOUT_MS } from './protocol/codex-options.js';
import { latestRateLimits } from './protocol/rollout.js';

// Windows 保留设备名(CON/PRN/AUX/NUL/COM1-9/LPT1-9):做文件名会创建失败或行为诡异
const WIN_RESERVED_NAME = /^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)/i;

/** 上传文件名净化:basename 防穿越 → 非法字符/控制字符替换 → 剥尾随点空格(Windows 静默吞)
 *  → 保留名加前缀 → 超长截断(保扩展名)。净化必须自身完备,不依赖 `${Date.now()}_` 前缀兜底。 */
export function sanitizeFileName(raw: string): string {
  let name = path
    .basename(String(raw ?? ''))
    .replace(/[\\/:*?"<>|\x00-\x1f\x7f]/g, '_')
    .replace(/[. ]+$/, '');
  if (!name) name = 'file';
  if (WIN_RESERVED_NAME.test(name)) name = `_${name}`;
  if (name.length > 120) {
    const dot = name.lastIndexOf('.');
    const ext = dot > 0 ? name.slice(dot) : '';
    name = ext.length < 120 ? `${name.slice(0, 120 - ext.length)}${ext}` : name.slice(0, 120);
  }
  return name;
}

// ---------------------------------------------------------------- 分块上传(自研断点续传 v1)

export const kMaxUploadBytes = 1024 * 1024 * 1024; // 1GB
export const kUploadChunkBytes = 4 * 1024 * 1024; // 4MiB
const UPLOAD_TTL_MS = 24 * 3600 * 1000; // 未完成上传 24h 后清理
const UPLOAD_ID_RE = /^[A-Za-z0-9_-]{8,64}$/;
const MAX_UPLOADS_PER_SESSION = 2; // 每会话并发上传上限

export type UploadMeta = {
  uploadId: string;
  sessionId: string;
  fileName: string;
  size: number;
  chunkSize: number;
  totalChunks: number;
  sha256?: string;
  kind: 'file' | 'image';
  mimeType?: string;
  status: 'uploading' | 'complete';
  createdAt: number;
  path?: string;
};

export function uploadTmpRoot(dataDir: string): string {
  return path.join(dataDir, 'upload-tmp');
}

function uploadDir(dataDir: string, uploadId: string): string {
  return path.join(uploadTmpRoot(dataDir), uploadId);
}

function partPath(dataDir: string, uploadId: string): string {
  return path.join(uploadDir(dataDir, uploadId), 'data.part');
}

function readMeta(dataDir: string, uploadId: string): UploadMeta | null {
  try {
    const raw = fs.readFileSync(path.join(uploadDir(dataDir, uploadId), 'meta.json'), 'utf8');
    const m = JSON.parse(raw) as UploadMeta;
    if (!m || m.uploadId !== uploadId || !UPLOAD_ID_RE.test(m.uploadId)) return null;
    return m;
  } catch {
    return null;
  }
}

function writeMeta(dataDir: string, meta: UploadMeta): void {
  fs.mkdirSync(uploadDir(dataDir, meta.uploadId), { recursive: true });
  fs.writeFileSync(path.join(uploadDir(dataDir, meta.uploadId), 'meta.json'), JSON.stringify(meta));
}

/** have[] 以磁盘 chunk-<i> 标记文件存在为准,不信内存/客户端自报。 */
export function haveChunks(dataDir: string, uploadId: string): number[] {
  const dir = uploadDir(dataDir, uploadId);
  let names: string[];
  try {
    names = fs.readdirSync(dir);
  } catch {
    return [];
  }
  const have: number[] = [];
  for (const n of names) {
    const m = /^chunk-(\d+)$/.exec(n);
    if (m) have.push(Number(m[1]));
  }
  return have.sort((a, b) => a - b);
}

function newUploadId(): string {
  return `${Date.now().toString(36)}-${randomBytes(6).toString('hex')}`;
}

function sha256File(file: string): Promise<string> {
  const hash = createHash('sha256');
  return new Promise<string>((resolve, reject) => {
    const rs = fs.createReadStream(file, { highWaterMark: 4 * 1024 * 1024 });
    rs.on('data', (c) => hash.update(c as Buffer));
    rs.on('error', reject);
    rs.on('end', () => resolve(hash.digest('hex')));
  });
}

/** 过期清理:删 createdAt 超 24h 未完成的上传临时目录(启动时 + 每小时各跑一次)。
 *  无 meta 的孤儿目录按目录 mtime 同口径清理。返回删除的目录数。 */
export function cleanupExpiredUploads(dataDir: string, now = Date.now()): number {
  const root = uploadTmpRoot(dataDir);
  let names: string[];
  try {
    names = fs.readdirSync(root);
  } catch {
    return 0;
  }
  let removed = 0;
  for (const name of names) {
    const dir = path.join(root, name);
    let st: fs.Stats;
    try {
      st = fs.statSync(dir);
    } catch {
      continue;
    }
    if (!st.isDirectory()) continue;
    const meta = readMeta(dataDir, name);
    const born = meta ? meta.createdAt : st.mtimeMs;

    if (now - born > UPLOAD_TTL_MS) {
      try {
        fs.rmSync(dir, { recursive: true, force: true });
        removed++;
      } catch {
        // 删不掉留待下轮
      }
    }
  }
  return removed;
}

/** 会话删除联动:删该会话名下的全部 upload-tmp(不论完成与否),
 *  以及已完成上传落盘的那个文件(meta.path 记录的、只属于本会话的文件)。 */
export function deleteUploadsForSession(dataDir: string, sessionId: string): number {
  const root = uploadTmpRoot(dataDir);
  let names: string[];
  try {
    names = fs.readdirSync(root);
  } catch {
    return 0;
  }
  let removed = 0;
  for (const name of names) {
    const meta = readMeta(dataDir, name);
    if (meta && meta.sessionId === sessionId) {
      try {
        fs.rmSync(path.join(root, name), { recursive: true, force: true });
        removed++;
      } catch {
        // 删不掉留待过期清理
      }
      if (meta.path) {
        try { fs.rmSync(meta.path, { force: true }); } catch { /* 删不掉不影响删除结果 */ }
      }
    }
  }
  return removed;
}

function isUnderDir(file: string, dir: string): boolean {
  const f = path.resolve(file);
  const d = path.resolve(dir);
  return f.startsWith(d + path.sep);
}

/**
 * 删会话时只清它自己的上传,绝不整删 <cwd>/uploads——多会话共用同一 cwd
 * 是正常用法,整删会把其他会话的上传一起带走。清理范围:
 *  ① upload-tmp + 已完成上传记录的文件(deleteUploadsForSession);
 *  ② 本会话消息 meta 里记录的 imagePaths(限落在 <cwd>/uploads 或本会话
 *     uploads-<sid8> 目录之内的,防记录被污染时误删任意文件);
 *  ③ 本会话专属的 uploads-<sid8> 目录(无 cwd 会话的落盘目录;若还有别的
 *     会话把 cwd 指在那里则不整删,只走 ①②)。
 * 必须在 deleteSession 之前调用(消息删了就找不到记录了)。
 */
export function deleteSessionUploadFiles(
  db: Db, dataDir: string, sessionId: string, cwd: string | null, projectsRoot?: string,
): void {
  const sid8 = sessionId.slice(0, 8);
  const ownDirs: string[] = [];
  if (cwd && path.basename(path.resolve(cwd)) === `uploads-${sid8}`) ownDirs.push(cwd);
  if (projectsRoot) {
    const dir = path.join(projectsRoot, `uploads-${sid8}`);
    if (!ownDirs.some((d) => path.resolve(d) === path.resolve(dir))) ownDirs.push(dir);
  }
  // ② 消息记录的图片路径
  try {
    const rows = db.prepare('SELECT meta FROM messages WHERE session_id=? AND meta IS NOT NULL')
      .all(sessionId) as { meta: string }[];
    const allowedRoots = [...(cwd ? [path.join(cwd, 'uploads')] : []), ...ownDirs];
    for (const r of rows) {
      let meta: { imagePaths?: unknown };
      try { meta = JSON.parse(r.meta) as { imagePaths?: unknown }; } catch { continue; }
      if (!Array.isArray(meta.imagePaths)) continue;
      for (const p of meta.imagePaths) {
        if (typeof p !== 'string' || !p) continue;
        if (!allowedRoots.some((root) => isUnderDir(p, root))) continue;
        try { fs.rmSync(p, { force: true }); } catch { /* 忽略 */ }
      }
    }
  } catch {
    // 记录扫描失败不挡删除主流程
  }
  // ① upload-tmp + 记录文件
  deleteUploadsForSession(dataDir, sessionId);
  // ③ 专属目录(无其他会话占用才整删)
  for (const dir of ownDirs) {
    const resolved = path.resolve(dir);
    let shared = false;
    try {
      const others = db.prepare('SELECT cwd FROM sessions WHERE id<>? AND cwd IS NOT NULL')
        .all(sessionId) as { cwd: string }[];
      shared = others.some((o) => path.resolve(o.cwd) === resolved);
    } catch { /* 查不到按不共享处理 */ }
    if (shared) continue;
    try { fs.rmSync(dir, { recursive: true, force: true }); } catch { /* 忽略 */ }
  }
}

function countActiveUploads(dataDir: string, sessionId: string): number {
  const root = uploadTmpRoot(dataDir);
  let names: string[];
  try {
    names = fs.readdirSync(root);
  } catch {
    return 0;
  }
  let n = 0;
  for (const name of names) {
    const meta = readMeta(dataDir, name);
    if (meta && meta.sessionId === sessionId && meta.status === 'uploading') n++;
  }
  return n;
}

/** complete 的落盘目录:复用 /files 的 cwd 逻辑(有 cwd → <cwd>/uploads,
 *  无 cwd → 建 uploads-<sid8> 并回填会话)。 */
function sessionUploadsDir(deps: { db: Db; projectsRoot?: string }, id: string, cwd: string | null): string {
  if (cwd) return path.join(cwd, 'uploads');
  const dir = path.join(deps.projectsRoot ?? path.join(os.homedir(), 'codex-projects'), `uploads-${id.slice(0, 8)}`);
  deps.db.prepare('UPDATE sessions SET cwd=? WHERE id=?').run(dir, id);
  return dir;
}

function registerUploadRoutes(app: FastifyInstance, deps: { db: Db; projectsRoot?: string; dataDir: string }): void {
  const dataDir = deps.dataDir;

  // POST init:201 {uploadId, chunkSize, totalChunks, have:[], expiresAt}
  app.post('/api/sessions/:id/uploads', async (req, reply) => {
    const id = (req.params as { id: string }).id;
    const session = deps.db.prepare('SELECT cwd FROM sessions WHERE id=?').get(id) as { cwd: string | null } | undefined;
    if (!session) return reply.code(404).send({ error: '会话不存在' });
    const body = (req.body ?? {}) as { fileName?: unknown; size?: unknown; sha256?: unknown; kind?: unknown; mimeType?: unknown };
    const fileName = sanitizeFileName(String(body.fileName ?? 'file'));
    const size = Number(body.size);
    if (!Number.isSafeInteger(size) || size <= 0 || size > kMaxUploadBytes) {
      return reply.code(400).send({ error: size > kMaxUploadBytes ? `文件是 ${(size / (1024 * 1024 * 1024)).toFixed(2)}GB,单个文件最大 1GB` : '文件大小非法(需大于 0 且不超过 1GB)' });
    }
    const totalChunks = Math.ceil(size / kUploadChunkBytes);
    if (totalChunks > 1024) return reply.code(400).send({ error: '文件分块数超过 1024' });
    const sha256 = typeof body.sha256 === 'string' && body.sha256.length > 0 ? body.sha256 : undefined;
    if (sha256 !== undefined && !/^[0-9a-fA-F]{64}$/.test(sha256)) {
      return reply.code(400).send({ error: 'sha256 须为 64 位十六进制' });
    }
    const kind = body.kind === 'image' ? 'image' : 'file';
    if (countActiveUploads(dataDir, id) >= MAX_UPLOADS_PER_SESSION) {
      return reply.code(409).send({ error: '同时上传不能超过 2 个,等一个传完再开始' });
    }
    // 磁盘余量:余量 < size×1.2 直接拒绝(507),别传一半才发现写不下
    try {
      const st = fs.statfsSync(uploadTmpRoot(dataDir));
      if (typeof st.bavail === 'number' && st.bavail * st.bsize < size * 1.2) {
        return reply.code(507).send({ error: '电脑磁盘空间不足,先清理后再上传' });
      }
    } catch {
      // statfs 不可用(旧 Node/异形文件系统):跳过检查,写盘失败再报错
    }
    const uploadId = newUploadId();
    const meta: UploadMeta = {
      uploadId, sessionId: id, fileName, size,
      chunkSize: kUploadChunkBytes, totalChunks,
      ...(sha256 ? { sha256 } : {}), kind,
      ...(typeof body.mimeType === 'string' ? { mimeType: body.mimeType } : {}),
      status: 'uploading', createdAt: Date.now(),
    };
    try {
      writeMeta(dataDir, meta);
      // 预建空 .part,chunk 按偏移写入(不 append、不读整块进内存)
      fs.writeFileSync(partPath(dataDir, uploadId), Buffer.alloc(0));
    } catch (e) {
      return reply.code(500).send({ error: `创建上传失败:${e instanceof Error ? e.message : String(e)}` });
    }
    return reply.code(201).send({ uploadId, chunkSize: kUploadChunkBytes, totalChunks, have: [], expiresAt: meta.createdAt + UPLOAD_TTL_MS });
  });

  // GET status:have 以磁盘 chunk-<i> 为准
  app.get('/api/sessions/:id/uploads/:uploadId', async (req, reply) => {
    const { id, uploadId } = req.params as { id: string; uploadId: string };
    if (!UPLOAD_ID_RE.test(uploadId)) return reply.code(404).send({ error: '上传不存在' });
    const meta = readMeta(dataDir, uploadId);
    if (!meta || meta.sessionId !== id) return reply.code(404).send({ error: '上传不存在' });
    return {
      uploadId: meta.uploadId, fileName: meta.fileName, size: meta.size,
      chunkSize: meta.chunkSize, totalChunks: meta.totalChunks,
      have: haveChunks(dataDir, uploadId), status: meta.status,
      ...(meta.path ? { path: meta.path } : {}),
    };
  });

  // GET list:该会话的上传(已完成带 path)
  app.get('/api/sessions/:id/uploads', async (req, reply) => {
    const id = (req.params as { id: string }).id;
    if (!deps.db.prepare('SELECT 1 FROM sessions WHERE id=?').get(id)) {
      return reply.code(404).send({ error: '会话不存在' });
    }
    const root = uploadTmpRoot(dataDir);
    let names: string[];
    try {
      names = fs.readdirSync(root);
    } catch {
      names = [];
    }
    const uploads = [];
    for (const name of names) {
      const meta = readMeta(dataDir, name);
      if (!meta || meta.sessionId !== id) continue;
      uploads.push({
        uploadId: meta.uploadId, fileName: meta.fileName, size: meta.size,
        chunkSize: meta.chunkSize, totalChunks: meta.totalChunks,
        have: haveChunks(dataDir, name), status: meta.status,
        ...(meta.path ? { path: meta.path } : {}),
      });
    }
    return { uploads };
  });

  // PUT chunk:octet-stream,Content-Length 必须等于期望块长(末块除外)。
  // bodyLimit 显式抬到块大小+1MiB:Fastify 默认 1MiB 会把 4MiB 块 413 掉。
  app.put('/api/sessions/:id/uploads/:uploadId/chunks/:index', { bodyLimit: kUploadChunkBytes + 1024 * 1024 }, async (req, reply) => {
    const { id, uploadId, index: indexRaw } = req.params as { id: string; uploadId: string; index: string };
    if (!UPLOAD_ID_RE.test(uploadId)) return reply.code(404).send({ error: '上传不存在' });
    const meta = readMeta(dataDir, uploadId);
    if (!meta || meta.sessionId !== id) return reply.code(404).send({ error: '上传不存在' });
    if (meta.status === 'complete') return reply.code(409).send({ error: '该上传已完成' });
    if (!deps.db.prepare('SELECT 1 FROM sessions WHERE id=?').get(id)) {
      return reply.code(404).send({ error: '会话不存在' });
    }
    const index = Number(indexRaw);
    if (!Number.isInteger(index) || index < 0 || index >= meta.totalChunks) {
      return reply.code(400).send({ error: '块序号非法' });
    }
    const buf = req.body as Buffer | undefined;
    if (!Buffer.isBuffer(buf) || buf.length === 0) return reply.code(400).send({ error: '空块' });
    const expected = Math.min(meta.chunkSize, meta.size - index * meta.chunkSize);
    if (buf.length !== expected) {
      return reply.code(400).send({ error: `第 ${index + 1} 块长度应为 ${expected} 字节,实际 ${buf.length} 字节` });
    }
    const part = partPath(dataDir, uploadId);
    try {
      const fd = fs.openSync(part, 'r+');
      try {
        fs.writeSync(fd, buf, 0, buf.length, index * meta.chunkSize);
      } finally {
        fs.closeSync(fd);
      }
      // 落盘成功才记 have 标记:have[] 只认磁盘上的 chunk-<i>
      fs.writeFileSync(path.join(uploadDir(dataDir, uploadId), `chunk-${index}`), Buffer.alloc(0));
    } catch (e) {
      return reply.code(500).send({ error: `写入块失败:${e instanceof Error ? e.message : String(e)}` });
    }
    return { index, received: buf.length, have: haveChunks(dataDir, uploadId) };
  });

  // POST complete:块齐全校验 + 全文件 SHA-256 校验 + rename 到 <cwd>/uploads/
  app.post('/api/sessions/:id/uploads/:uploadId/complete', async (req, reply) => {
    const { id, uploadId } = req.params as { id: string; uploadId: string };
    if (!UPLOAD_ID_RE.test(uploadId)) return reply.code(404).send({ error: '上传不存在' });
    const meta = readMeta(dataDir, uploadId);
    if (!meta || meta.sessionId !== id) return reply.code(404).send({ error: '上传不存在' });
    const session = deps.db.prepare('SELECT cwd FROM sessions WHERE id=?').get(id) as { cwd: string | null } | undefined;
    if (!session) return reply.code(404).send({ error: '会话已被删除' });
    if (meta.status === 'complete' && meta.path) {
      return { ok: true, path: meta.path, fileName: meta.fileName, size: meta.size };
    }
    const have = haveChunks(dataDir, uploadId);
    const missing = [];
    for (let i = 0; i < meta.totalChunks; i++) if (!have.includes(i)) missing.push(i);
    if (missing.length > 0) return reply.code(409).send({ error: `还有 ${missing.length} 块没传完`, missing });
    const part = partPath(dataDir, uploadId);
    let actualSize = 0;
    try {
      actualSize = fs.statSync(part).size;
    } catch {
      return reply.code(409).send({ error: '上传文件丢失,请重新上传', missing: [...Array(meta.totalChunks).keys()] });
    }
    if (actualSize !== meta.size) {
      return reply.code(409).send({ error: `文件大小不符(应为 ${meta.size} 字节,实际 ${actualSize} 字节)`, missing: [] });
    }
    const body = (req.body ?? {}) as { sha256?: unknown };
    const wantSha = typeof body.sha256 === 'string' && body.sha256 ? body.sha256 : meta.sha256;
    if (wantSha) {
      const actual = await sha256File(part);
      if (actual.toLowerCase() !== wantSha.toLowerCase()) {
        // 校验失败保留 .part 供重试,不删临时目录
        return reply.code(422).send({ error: '文件校验失败(内容与记录不一致),请重新上传缺失块后重试' });
      }
    }
    const dir = sessionUploadsDir(deps, id, session.cwd);
    fs.mkdirSync(dir, { recursive: true });
    const target = path.join(dir, `${Date.now()}_${meta.fileName}`);
    try {
      fs.renameSync(part, target);
    } catch {
      // 跨盘 rename 失败时退回拷贝(不同挂载点的 upload-tmp 与 cwd)
      await fs.promises.copyFile(part, target);
      await fs.promises.unlink(part);
    }
    writeMeta(dataDir, { ...meta, status: 'complete', path: target });
    return { ok: true, path: target, fileName: meta.fileName, size: meta.size };
  });

  // DELETE cancel:幂等,不存在也 200
  app.delete('/api/sessions/:id/uploads/:uploadId', async (req) => {
    const { uploadId } = req.params as { id: string; uploadId: string };
    if (UPLOAD_ID_RE.test(uploadId)) {
      fs.rmSync(uploadDir(dataDir, uploadId), { recursive: true, force: true });
    }
    return { ok: true };
  });

  // 过期清理:启动时扫一次,之后每小时扫一次(不阻塞启动,不留悬挂句柄)
  try {
    cleanupExpiredUploads(dataDir);
  } catch {
    // 清理失败不影响服务启动
  }
  const timer = setInterval(() => {
    try {
      cleanupExpiredUploads(dataDir);
    } catch {
      // 下轮再试
    }
  }, 3600_000);
  timer.unref?.();
}

export function registerHttpRoutes(app: FastifyInstance, deps: { db: Db; routesPath: string; claudeRoutesPath?: string; onSessionDeleted?: (sessionId: string) => void; onSessionsChanged?: () => void; onSessionPatched?: (sessionId: string, patch: { model?: string; permissionMode?: string; cwd?: string; title?: string; isPinned?: boolean; archived?: boolean }) => void; onProjectRenamed?: (sessionIds: string[]) => void; isRunning?: (sessionId: string) => boolean; isAwaiting?: (sessionId: string) => boolean; backgrounds?: (sessionId: string) => unknown[]; projectsRoot?: string; onRestart?: () => void; triggerSession?: (sessionId: string, prompt: string) => boolean; askUser?: (sessionId: string, questions: unknown, signal?: AbortSignal) => Promise<{ answered: boolean; answers: Record<string, unknown>; message?: string; reason?: string }>; askTimeoutMs?: number; dataDir?: string; opencodeRunner?: OpenCodeCaptureRunner; deleteOpenCodeSession?: (providerSessionId: string) => Promise<unknown> | unknown }): void {
  const dataDir = deps.dataDir ?? path.join(os.tmpdir(), 'codex-flutter-upload-tmp');
  registerUploadRoutes(app, { db: deps.db, projectsRoot: deps.projectsRoot, dataDir });
  // OpenCode 模型探针:每进程一份短缓存目录;runner 可注入(测试不碰真 CLI)
  const openCodeCatalog = new OpenCodeModelCatalog({ runner: deps.opencodeRunner });
  // 删 OpenCode 会话时 best-effort 删 provider 会话:fire-and-forget,
  // CLI 缺失/子命令不存在/超时都吞掉,绝不阻塞或弄失败 App 侧删除。
  const scheduleOpenCodeDelete = (row: { engine?: string; provider_session_id?: string | null } | undefined) => {
    if (!row || row.engine !== 'opencode' || !row.provider_session_id) return;
    const providerId = row.provider_session_id;
    try {
      const r = deps.deleteOpenCodeSession
        ? deps.deleteOpenCodeSession(providerId)
        : deleteOpenCodeProviderSession(providerId, deps.opencodeRunner);
      void Promise.resolve(r).catch(() => {});
    } catch { /* best-effort */ }
  };
  // 自我重启:先回 202(客户端拿得到响应),再由 index 侧延迟拉起新实例并退出。
  // 重启会掐断本进程所有 WS/在跑回合 —— app 端会看到连接断几秒后自动重连。
  app.post('/api/server/restart', async (_req, reply) => {
    if (!deps.onRestart) return reply.code(501).send({ error: '本进程不支持自我重启(非标准启动方式)' });
    reply.code(202).send({ ok: true, message: '服务器正在重启,约 5-10 秒后自动恢复' });
    deps.onRestart();
  });

  // 项目文件夹:总目录下的子文件夹 = 项目;新建会话/移动会话从这里选,也可现场新建
  app.get('/api/projects', async () => {
    const root = deps.projectsRoot ?? '';
    return { root, projects: root ? listProjects(root) : [] };
  });

  app.post('/api/projects', async (req, reply) => {
    const root = deps.projectsRoot ?? '';
    if (!root) return reply.code(400).send({ error: '未配置项目总目录' });
    const body = (req.body ?? {}) as { name?: unknown };
    const created = createProject(root, String(body.name ?? ''));
    if (!created.ok) return reply.code(400).send({ error: '项目名非法(禁空/禁路径符号/禁 .. 与 Windows 保留名)' });
    return { ok: true, name: created.name, cwd: path.join(root, created.name) };
  });

  // 重命名项目:文件夹改名 + 该项目下(cwd 恰为项目目录)会话 cwd 同步迁移;运行中 → 409
  app.patch('/api/projects/:name', async (req, reply) => {
    const root = deps.projectsRoot ?? '';
    if (!root) return reply.code(400).send({ error: '未配置项目总目录' });
    const oldName = String((req.params as Record<string, unknown>).name ?? '');
    const body = (req.body ?? {}) as { name?: unknown };
    const ids = projectSessionIds(deps.db, root, oldName);
    const running = ids.filter((id) => deps.isRunning?.(id));
    if (running.length) return reply.code(409).send({ error: `项目下有 ${running.length} 个会话正在运行,先停止再操作` });
    if (ids.some((id) => {
      const session = getSession(deps.db, id);
      return session?.engine === 'workbuddy' && session.provider_session_id;
    })) {
      return reply.code(409).send({ error: '该项目含已关联 CLI 的 WorkBuddy 会话，暂不能重命名项目' });
    }
    const r = renameProject(root, oldName, String(body.name ?? ''));
    if (!r.ok) return reply.code(400).send({ error: r.error ?? '重命名失败' });
    const moved = renameProjectSessions(deps.db, root, oldName, r.name);
    // 已建 runtime 的 cwd 跟着迁移 + 各端列表广播(否则后续回合还在旧目录跑)
    deps.onProjectRenamed?.(ids);
    return { ok: true, name: r.name, moved };
  });

  // 删除项目:递归删文件夹(含其中文件) + 级联删该项目下全部会话;运行中 → 409
  app.delete('/api/projects/:name', async (req, reply) => {
    const root = deps.projectsRoot ?? '';
    if (!root) return reply.code(400).send({ error: '未配置项目总目录' });
    const name = String((req.params as Record<string, unknown>).name ?? '');
    const ids = projectSessionIds(deps.db, root, name);
    const running = ids.filter((id) => deps.isRunning?.(id));
    if (running.length) return reply.code(409).send({ error: `项目下有 ${running.length} 个会话正在运行,先停止再操作` });
    for (const id of ids) {
      const row = getSession(deps.db, id);
      deps.onSessionDeleted?.(id); // 先中止 runtime/清 registry,防幽灵事件继续落库
      deleteSessionUploadFiles(deps.db, dataDir, id, path.join(root, name), deps.projectsRoot);
      if (deleteSession(deps.db, id)) scheduleOpenCodeDelete(row);
    }
    const r = deleteProjectDir(root, name);
    if (!r.ok) return reply.code(400).send({ error: r.error ?? '删除失败' });
    return { ok: true, removed: ids.length };
  });

  // 模型目录按引擎:?engine= 缺省 codex(旧客户端兼容),非法值 400 不猜。
  // OpenCode 返回 string[](默认在首位);分组带 available/error/version 元数据。
  app.get('/api/models', async (req, reply) => {
    const engine = parseEngineQuery((req.query as { engine?: string }).engine);
    if (!engine) return reply.code(400).send({ error: "engine 需为 'codex'、'opencode'、'claude' 或 'workbuddy'" });
    if (engine === 'opencode') {
      const r = await openCodeCatalog.get();
      const ids: string[] = [];
      for (const g of r.groups) for (const m of g.models) if (!ids.includes(m.id)) ids.push(m.id);
      return ids;
    }
    if (engine === 'claude') return claudeModelCatalog(deps.claudeRoutesPath).groups.flatMap((group) => group.models.map((model) => model.id));
    if (engine === 'workbuddy') return workBuddyModelCatalog().available ? ['default'] : [];
    return listModels(deps.routesPath);
  });

  // 分组模型:Codex 一级 默认/OpenAI 官方/自定义路由供应商(带 efforts);
  // OpenCode 按 provider 分组(条目无 efforts)。两者都带 engine/available。
  app.get('/api/models/grouped', async (req, reply) => {
    const engine = parseEngineQuery((req.query as { engine?: string }).engine);
    if (!engine) return reply.code(400).send({ error: "engine 需为 'codex'、'opencode'、'claude' 或 'workbuddy'" });
    if (engine === 'opencode') return openCodeCatalog.get();
    if (engine === 'claude') return claudeModelCatalog(deps.claudeRoutesPath);
    if (engine === 'workbuddy') return workBuddyModelCatalog();
    return { groups: listModelGroups(deps.routesPath), engine: 'codex' as const, available: true };
  });

  // 附带 isRunning/awaitingApproval:手机列表标"运行中"/"待确认"徽章;排序本就是 置顶 → 最近更新
  app.get('/api/sessions', async () => {
    const counts = subagentCounts();
    return listSessions(deps.db).map((row) => ({
      ...row,
      // 子代理计数/转录活跃度是 Codex rollout 概念:OpenCode 行恒 0/false,
      // 不能拿它的 provider id 去撞 Codex 线程。
      subagentCount: row.engine === 'codex'
        ? counts.get(String(row.provider_session_id ?? '')) ?? 0 : 0,
      // 「在跑」有两个来源,缺一不可:
      //  ①本进程 runtime(经本服务发的回合)
      //  ②rollout 最近还在写 = 电脑端 codex CLI 直接在跑这个 local 会话
      //     (这类回合不经本服务,runs 表停在上一轮的 success,只看 ① 会显示"已完成")
      isRunning: (deps.isRunning?.(row.id) ?? false)
        || (row.engine === 'codex' && isTranscriptActive(row.provider_session_id)),
      awaitingApproval: deps.isAwaiting?.(row.id) ?? false,
    }));
  });

  app.post('/api/sessions/import-local', async (req, reply) => {
    const body = (req.body ?? {}) as { sessionsDir?: string; projectsDir?: string; engine?: string };
    // 本地导入是 Codex rollout 专属:OpenCode 暂不导入本地旧会话,如实回 0
    const engine = parseEngineQuery(body.engine ?? (req.query as { engine?: string }).engine);
    if (!engine) return reply.code(400).send({ error: "engine 需为 'codex'、'opencode'、'claude' 或 'workbuddy'" });
    if (engine !== 'codex') return { imported: 0, skipped: 0 };
    const imported = importLocalSessions(deps.db, { sessionsDir: body.sessionsDir ?? body.projectsDir });
    if (imported.imported > 0) deps.onSessionsChanged?.();
    return imported;
  });

  app.post('/api/sessions', async (req, reply) => {
    const body = (req.body ?? {}) as Record<string, unknown>;
    // engine 缺省 codex(旧客户端);给了非法值 400,绝不静默建错引擎的会话
    if (body.engine !== undefined && !isEngine(body.engine)) {
      return reply.code(400).send({ error: "engine 需为 'codex'、'opencode'、'claude' 或 'workbuddy'" });
    }
    if (body.engine === 'workbuddy' && body.model != null && body.model !== 'default') {
      return reply.code(400).send({ error: 'WorkBuddy 仅支持 CLI 默认模型' });
    }
    const created = createSession(deps.db, {
      title: typeof body.title === 'string' ? body.title : undefined,
      cwd: typeof body.cwd === 'string' ? body.cwd : undefined,
      model: typeof body.model === 'string' ? body.model : undefined,
      engine: isEngine(body.engine) ? body.engine : 'codex',
    });
    deps.onSessionsChanged?.();
    return created;
  });

  app.get('/api/sessions/:id', async (req, reply) => {
    const row = getSession(deps.db, (req.params as { id: string }).id);
    if (!row) return reply.code(404).send({ error: 'not found' });
    return row;
  });

  // PATCH 白名单 + 类型收敛:字符串 "false" 不再被真值判断成置顶;
  // permissionMode 只认四个模式(旧客户端发来的 acceptEdits/auto 归一成 default),未知值拒收保持原值。
  app.patch('/api/sessions/:id', async (req, reply) => {
    const body = (req.body ?? {}) as Record<string, unknown>;
    // engine 是会话不可变归属:PATCH 想改引擎(或给非法值)直接 400,
    // 防 Codex 会话被改成 OpenCode 后拿旧 provider id 去 resume(反之亦然)。
    if (body.engine !== undefined) {
      const cur = getSession(deps.db, (req.params as { id: string }).id);
      if (!cur) return reply.code(404).send({ error: 'not found' });
      if (!isEngine(body.engine) || body.engine !== cur.engine) {
        return reply.code(400).send({ error: 'engine 不可修改:会话引擎在创建时定死' });
      }
    }
    const current = getSession(deps.db, (req.params as { id: string }).id);
    if (!current) return reply.code(404).send({ error: 'not found' });
    if (current.engine === 'workbuddy') {
      if (body.providerSessionId !== undefined) return reply.code(400).send({ error: 'WorkBuddy provider 会话只能由 CLI 创建' });
      if (typeof body.cwd === 'string' && body.cwd !== current.cwd &&
          (current.provider_session_id || deps.isRunning?.(current.id))) {
        return reply.code(409).send({ error: 'WorkBuddy 会话开始运行后不能更换工作目录，请在目标项目创建新会话' });
      }
      if (body.model !== undefined && body.model !== 'default') return reply.code(400).send({ error: 'WorkBuddy 仅支持 CLI 默认模型' });
      if (body.permissionMode !== undefined && normalizePermissionMode(body.permissionMode) !== 'default') {
        return reply.code(400).send({ error: 'WorkBuddy 仅支持默认审批' });
      }
    }
    const patch: { title?: string; isPinned?: boolean; providerSessionId?: string; model?: string; permissionMode?: string; cwd?: string; archived?: boolean; tags?: string[] } = {};
    if (typeof body.title === 'string') patch.title = body.title;
    if (body.isPinned !== undefined) patch.isPinned = body.isPinned === true || body.isPinned === 'true';
    if (typeof body.providerSessionId === 'string') patch.providerSessionId = body.providerSessionId;
    if (typeof body.model === 'string') patch.model = body.model;
    const mode = normalizePermissionMode(body.permissionMode);
    if (mode) patch.permissionMode = mode;
    if (typeof body.cwd === 'string') patch.cwd = body.cwd;
    if (body.archived !== undefined) patch.archived = body.archived === true || body.archived === 'true';
    if (Array.isArray(body.tags)) {
      const tags = body.tags.filter((t): t is string => typeof t === 'string' && t.trim().length > 0).map((t) => t.trim());
      if (tags.length <= 10) patch.tags = tags;
    }
    const row = updateSession(deps.db, (req.params as { id: string }).id, patch);
    if (!row) return reply.code(404).send({ error: 'not found' });
    // 真热切换 + 跨端广播:模型/模式/cwd 现场刷新已建 runtime;
    // 置顶/归档/改名也要广播 sessions_dirty,否则其他端列表要等手动刷新。
    // 没有活着的实例也不亏,下一条 send 的 runtimeFor 自会读 DB 新值。
    if (Object.keys(patch).length > 0) {
      deps.onSessionPatched?.((req.params as { id: string }).id, {
        model: patch.model, permissionMode: patch.permissionMode, cwd: patch.cwd,
        title: patch.title, isPinned: patch.isPinned, archived: patch.archived,
      });
    }
    return row;
  });

  // 定时任务列表(next_fire 现算,倒计时数据源)
  // ?session= 会话过滤:app 会话弹层/快捷条指示灯都以"本会话"语义使用,漏传会混入别会话的 cron
  // ?paused=1 连暂停中的一起返回(管理面板要看全量;调度器口径仍只看 active)
  app.get('/api/crons', async (req) => {
    const q = req.query as { session?: string; paused?: string };
    return { crons: listCrons(deps.db, q.session || undefined, { includePaused: q.paused === '1' }) };
  });

  // 新建定时任务(手机桥 MCP 的 CronCreate 调这里):Codex 没有内置 cron 工具,任务只存在于
  // 本服务的 crons 表,由服务端调度器到点触发,与 CLI 进程是否活着无关。
  app.post('/api/crons', async (req, reply) => {
    const body = (req.body ?? {}) as { sessionId?: unknown; cron?: unknown; prompt?: unknown; recurring?: unknown };
    const sessionId = String(body.sessionId ?? '');
    const cron = String(body.cron ?? '').trim();
    const prompt = String(body.prompt ?? '').trim();
    if (!getSession(deps.db, sessionId)) return reply.code(404).send({ error: '会话不存在' });
    if (!cron || !prompt) return reply.code(400).send({ error: 'cron 与 prompt 必填' });
    if (cron.split(/\s+/).length !== 5 || !nextFire(cron, new Date())) {
      return reply.code(400).send({ error: 'cron 表达式非法(需 5 段:分 时 日 月 周,且一年内会触发)' });
    }
    const row = registerCron(deps.db, sessionId, { cron, prompt, recurring: body.recurring !== false });
    const nf = nextFire(row.cron, new Date());
    return { ...row, next_fire: nf ? nf.toISOString() : null };
  });

  app.delete('/api/crons/:id', async (req, reply) => {
    const id = (req.params as { id: string }).id;
    const scope = (req.query as { session?: string }).session;
    const row = getCron(deps.db, id);
    // 手机桥带 ?session=:只许删本会话的任务(模型不能越权删别的会话的定时任务)
    if (scope && (!row || row.session_id !== scope)) return reply.code(404).send({ error: 'not found' });
    markCronDeleted(deps.db, id);
    // Codex 的定时任务只在本服务调度(cron-scheduler),标记删除即生效,不需要再通知会话
    return { ok: true };
  });

  // 启用/暂停(面板开关)
  app.patch('/api/crons/:id', async (req, reply) => {
    const id = (req.params as { id: string }).id;
    const body = (req.body ?? {}) as { status?: unknown };
    const status = String(body.status ?? '');
    if (status !== 'active' && status !== 'paused') return reply.code(400).send({ error: "status 需为 'active' 或 'paused'" });
    setCronStatus(deps.db, id, status);
    return { ok: true, status };
  });

  // 立即运行一次(不等 cron 到点):与调度器共用同一条触发管线,结果落执行历史
  app.post('/api/crons/:id/run', async (req, reply) => {
    const id = (req.params as { id: string }).id;
    const row = getCron(deps.db, id);
    if (!row) return reply.code(404).send({ error: 'not found' });
    if (deps.isRunning?.(row.session_id)) {
      recordCronRun(deps.db, id, row.session_id, 'skipped', '手动运行时会话正在运行');
      return reply.code(409).send({ error: '会话正在运行,先等它跑完' });
    }
    const ok = deps.triggerSession?.(row.session_id, row.prompt) ?? false;
    recordCronRun(deps.db, id, row.session_id, ok ? 'success' : 'failed', ok ? '手动运行' : '触发失败(会话不可用)');
    if (!ok) return reply.code(409).send({ error: '触发失败:会话不可用' });
    return { ok: true };
  });

  // 重启任务:次数/上次结果清零,重新开始计时
  app.post('/api/crons/:id/restart', async (req, reply) => {
    const id = (req.params as { id: string }).id;
    if (!getCron(deps.db, id)) return reply.code(404).send({ error: 'not found' });
    resetCron(deps.db, id);
    return { ok: true };
  });

  // 执行历史(最近 30 条)
  app.get('/api/crons/:id/runs', async (req) => ({
    runs: listCronRuns(deps.db, (req.params as { id: string }).id),
  }));

  // 完整重载:从磁盘 CLI 转录补回中断/重启丢失的事件(幂等)
  app.post('/api/sessions/:id/reload', async (req) => {
    const id = (req.params as { id: string }).id;
    const r = reloadSessionTranscript(deps.db, id, { isRunning: deps.isRunning?.(id) ?? false });
    // 重建失败(转录缺失/损坏)如实回报 ok:false+error,现有消息已保留
    return { ok: r.ok !== false, ...r };
  });

  // 导出会话为 markdown(JSON 包裹,客户端拿 markdown 落盘/分享)
  app.get('/api/sessions/:id/export', async (req, reply) => {
    const out = buildSessionExport(deps.db, (req.params as { id: string }).id);
    if (!out) return reply.code(404).send({ error: 'not found' });
    return out;
  });

  // 复制会话:消息与配置全拷;fork_from 指向源 CLI 会话,下一轮 send 由 SDK forkSession 分叉独立 provider 会话。
  app.post('/api/sessions/:id/fork', async (req, reply) => {
    const session = getSession(deps.db, (req.params as { id: string }).id);
    if (session?.engine === 'workbuddy') return reply.code(409).send({ error: 'WorkBuddy CLI 暂不支持分叉' });
    const row = forkSession(deps.db, (req.params as { id: string }).id);
    if (!row) return reply.code(404).send({ error: 'not found' });
    deps.onSessionsChanged?.();
    return row;
  });

  // 幂等删除:会话不存在 = 已删过,照样 {ok:true}。手机端批量循环里重复删不再 404 报错。
  app.delete('/api/sessions/:id', async (req) => {
    const id = (req.params as { id: string }).id;
    const row = getSession(deps.db, id);
    // 只清本会话自己的上传记录/专属目录,绝不整删共享的 <cwd>/uploads
    deleteSessionUploadFiles(deps.db, dataDir, id, row?.cwd ?? null, deps.projectsRoot);
    const existed = deleteSession(deps.db, id);
    if (existed) {
      deps.onSessionDeleted?.(id); // 中止 runtime + 清 registry,防幽灵事件落库
      scheduleOpenCodeDelete(row);
    }
    return { ok: true };
  });

  // 批量删除:一次请求搞定,App 不用循环单删(中途失败断一半)。
  app.post('/api/sessions/batch-delete', async (req) => {
    const body = (req.body ?? {}) as { ids?: unknown };
    const ids = Array.isArray(body.ids) ? body.ids.map(String).filter(Boolean).slice(0, 500) : [];
    const deleted: string[] = [];
    const deletedRows = new Map<string, ReturnType<typeof getSession>>();
    for (const id of ids) {
      const row = getSession(deps.db, id);
      if (!row) { deleteSession(deps.db, id); continue; } // 不存在:清孤儿消息,计入 missing
      deleteSessionUploadFiles(deps.db, dataDir, id, row.cwd, deps.projectsRoot);
      if (deleteSession(deps.db, id)) { deleted.push(id); deletedRows.set(id, row); }
    }
    for (const id of deleted) {
      deps.onSessionDeleted?.(id);
      scheduleOpenCodeDelete(deletedRows.get(id));
    }
    return { ok: true, deleted: deleted.length, missing: ids.filter((i) => !deleted.includes(i)) };
  });

  // 文件上传(手机 → 电脑):存到会话 cwd 的 uploads/ 子目录,CLI 直接读本地文件。
  // body 为 JSON {fileName, dataB64}(base64,跨平台传输层友好);
  // 会话无 cwd 时自动创建 uploads-<sid8> 工作目录并回填会话(手机新建的会话 cwd 为 null)。
  // bodyLimit 必须显式抬:Fastify 默认 1MiB,50MB 文件的 base64(≈67MB)会被 413 拒掉,
  // "整文件直传"实际只剩 <750KB 能用(审计外顺手发现的隐患)。
  app.post('/api/sessions/:id/files', { bodyLimit: 72 * 1024 * 1024 }, async (req, reply) => {
    const id = (req.params as { id: string }).id;
    const session = deps.db
      .prepare('SELECT cwd FROM sessions WHERE id=?')
      .get(id) as { cwd: string | null } | undefined;
    if (!session) return reply.code(404).send({ error: '会话不存在' });

    const body = (req.body ?? {}) as { fileName?: unknown; dataB64?: unknown };
    const safeName = sanitizeFileName(String(body.fileName ?? 'file'));
    const dataB64 = String(body.dataB64 ?? '');
    if (!dataB64) return reply.code(400).send({ error: '空文件' });
    const buf = Buffer.from(dataB64, 'base64');
    if (buf.length === 0) return reply.code(400).send({ error: '空文件' });
    if (buf.length > 50 * 1024 * 1024) {
      return reply.code(413).send({ error: '文件超过 50MB 上限' });
    }

    let dir: string;
    if (session.cwd) {
      dir = path.join(session.cwd, 'uploads');
    } else {
      dir = path.join(deps.projectsRoot ?? path.join(os.homedir(), 'codex-projects'), `uploads-${id.slice(0, 8)}`);
      fs.mkdirSync(dir, { recursive: true });
      deps.db.prepare('UPDATE sessions SET cwd=? WHERE id=?').run(dir, id);
    }
    fs.mkdirSync(dir, { recursive: true });
    const target = path.join(dir, `${Date.now()}_${safeName}`);
    fs.writeFileSync(target, buf);
    return { ok: true, path: target, fileName: safeName, size: buf.length };
  });

  // 手机桥 AskUserQuestion:在 App 上弹问询卡,阻塞到用户作答/跳过/中止(长轮询,MCP 工具超时 1 小时)。
  // 会话不在跑(没有 runtime)→ 409,模型会拿到"没有回答"继续。
  app.post('/api/sessions/:id/ask', async (req, reply) => {
    const id = (req.params as { id: string }).id;
    const body = (req.body ?? {}) as { questions?: unknown };
    if (!Array.isArray(body.questions) || body.questions.length === 0) return reply.code(400).send({ error: 'questions 必填' });
    // 手机桥 MCP 是 Codex 专属:OpenCode 会话不弹问询卡
    const session = getSession(deps.db, id);
    if (session && session.engine !== 'codex') {
      return reply.code(409).send({ error: `${engineLabel(session.engine)} 不使用 Codex 手机桥问询卡` });
    }
    if (!deps.askUser || !deps.isRunning?.(id)) return reply.code(409).send({ error: '会话不在运行,无法提问' });
    // 长轮询期间对端断开(codex 被中止/MCP 工具超时杀了桥进程)→ 撤掉手机上的问询卡,
    // 否则卡一直挂着、用户作答也无人接收
    // 等满 ASK_TIMEOUT_MS 也撤卡:codex 侧桥工具 1 小时超时后调用已取消,桥进程却还活着、连接不断
    const ac = new AbortController();
    const onClose = () => { if (!reply.raw.writableFinished) ac.abort(); };
    reply.raw.once('close', onClose);
    const timer = setTimeout(() => ac.abort(), deps.askTimeoutMs ?? ASK_TIMEOUT_MS);
    try {
      return await deps.askUser(id, body.questions, ac.signal);
    } finally {
      clearTimeout(timer);
      reply.raw.off('close', onClose);
    }
  });

  app.get('/api/sessions/:id/messages', async (req) => {
    const id = (req.params as { id: string }).id;
    const q = req.query as { limit?: string; offset?: string; beforeSeq?: string };
    return listMessages(deps.db, id, {
      limit: q.limit ? Number(q.limit) : undefined,
      offset: q.offset ? Number(q.offset) : undefined,
      beforeSeq: q.beforeSeq ? Number(q.beforeSeq) : undefined,
    });
  });

  // 后台任务列表(Bash run_in_background + SDK task_* 登记的统一视图;
  // 带落盘输出文件的任务现场读最新输出尾,不等模型调 BashOutput)
  app.get('/api/sessions/:id/backgrounds', async (req) => {
    const rows = (deps.backgrounds?.((req.params as { id: string }).id) ?? []) as Array<Record<string, unknown>>;
    for (const row of rows) {
      if (typeof row.outputFile === 'string' && row.outputFile) {
        row.outputTail = await readOutputTail(row.outputFile);
      }
    }
    return { backgrounds: rows };
  });

  // 子代理虚拟会话:列表(meta 元数据)+ 只读转录。不入 sessions 表,面板按此渲染。
  app.get('/api/sessions/:id/subagents', async (req) => ({
    subagents: listSubagents(deps.db, (req.params as { id: string }).id),
  }));

  app.get('/api/sessions/:id/subagents/:agentId/messages', async (req) => ({
    messages: readSubagentTranscript(
      deps.db,
      (req.params as { id: string }).id,
      (req.params as { agentId: string }).agentId,
    ),
  }));

  // 会话用量聚合:累计 token/缓存/费用 + 最近一轮上下文占用 + 消息构成(按字符量估算)
  app.get('/api/sessions/:id/usage', async (req) => {
    return sessionUsageSummary(deps.db, (req.params as { id: string }).id);
  });

  // 全局用量聚合(runs 表):?range=today|1d|7d|30d|all(默认 7d)→ 总览/按模型/按日×模型
  // 边界用**自然日**:7d = 今天 00:00 往前数 7 天(含今天),today = 今天 00:00 起。
  // 原实现是滚动 168 小时——卡片写「近 7 天」、图例从 9月7日 起,口径对不上用户直觉。
  app.get('/api/usage', async (req) => {
    const range = String((req.query as Record<string, unknown>).range ?? '7d');
    const days = range === 'all' ? 0 : range === 'today' ? 1 : range === '30d' ? 30 : range === '1d' ? 1 : 7;
    let since: string | null = null;
    if (days > 0) {
      const d = new Date();
      d.setHours(0, 0, 0, 0); // 今天 00:00(服务器本地时区)
      d.setDate(d.getDate() - (days - 1)); // 含今天:7d = 今天 + 前 6 天
      since = d.toISOString();
    }
    return { range, generatedAt: new Date().toISOString(), ...usageStats(deps.db, since) };
  });

  // 剩余额度:最近一次 Codex 请求写进 rollout 的 rate_limits 快照(5 小时/7 天窗口)。
  // 无数据(还没跑过/读不到)返回空 windows,App 显示如实空态,不报错。
  app.get('/api/rate-limits', async (req, reply) => {
    const engine = parseEngineQuery((req.query as { engine?: string }).engine);
    if (!engine) return reply.code(400).send({ error: "engine 需为 'codex'、'opencode'、'claude' 或 'workbuddy'" });
    // 剩余额度是 Codex rollout 快照:OpenCode 如实回空窗口,不冒充有额度数据
    if (engine !== 'codex') {
      return { planType: null, updatedAt: null, windows: [], engine, available: false };
    }
    return { ...(latestRateLimits() ?? { planType: null, updatedAt: null, windows: [] }), engine: 'codex' as const, available: true };
  });
}
