import { randomUUID } from 'node:crypto';
import { createWriteStream, promises as fs } from 'node:fs';
import path from 'node:path';
import { pipeline } from 'node:stream/promises';

import multer from 'multer';
import express from 'express';

import {
  buildStoredAttachmentRecords,
  buildStoredImageRecords,
  ensureImageAssetsDir,
  isAllowedImageMimeType,
  openStoredAttachmentAsset,
  removeStoredImageAssets,
  verifyStoredImageAssets,
} from '@/modules/assets/services/image-assets.service.js';

const router = express.Router();
const CHUNK_SIZE = 4 * 1024 * 1024;
const MAX_UPLOAD_SIZE = 1024 * 1024 * 1024;
const uploadIdPattern = /^[a-f0-9-]{36}$/;
const activeUploads = new Set<string>();

type UploadMeta = { name: string; mimeType: string; size: number; storedName: string; offset: number; completed?: boolean };

async function uploadPaths(id: string) {
  const dir = path.join(await ensureImageAssetsDir(), '.mobile-uploads');
  await fs.mkdir(dir, { recursive: true });
  return { meta: path.join(dir, `${id}.json`), part: path.join(dir, `${id}.part`), chunk: path.join(dir, `${id}.chunk`) };
}

async function readUpload(id: string) {
  if (!uploadIdPattern.test(id)) return null;
  const paths = await uploadPaths(id);
  try {
    const meta = JSON.parse(await fs.readFile(paths.meta, 'utf8')) as UploadMeta;
    if (meta.completed) return { ...paths, data: meta, offset: meta.offset };
    const actualSize = (await fs.stat(paths.part)).size;
    if (actualSize < meta.offset) return null;
    if (actualSize > meta.offset && !activeUploads.has(id)) await fs.truncate(paths.part, meta.offset);
    return { ...paths, data: meta, offset: meta.offset };
  } catch { return null; }
}

// Mobile uploads use bounded binary chunks. A retry reads the committed offset
// before sending, so a lost response never duplicates bytes in the final file.
router.post('/uploads', async (req, res) => {
  const body = req.body as Partial<UploadMeta> | undefined;
  const size = body?.size;
  const name = body?.name;
  if (typeof name !== 'string' || !name.trim() || name.length > 255 ||
      typeof size !== 'number' || !Number.isSafeInteger(size) || size < 1 || size > MAX_UPLOAD_SIZE) {
    return res.status(400).json({ error: 'Invalid file name or size (maximum 1 GB).' });
  }
  const id = randomUUID();
  const paths = await uploadPaths(id);
  const storedName = `${id}-${name.replace(/[^a-zA-Z0-9.-]/g, '_')}`;
  const meta: UploadMeta = { name, size, storedName, offset: 0, mimeType: typeof body?.mimeType === 'string' ? body.mimeType.slice(0, 128) : 'application/octet-stream' };
  await fs.writeFile(paths.meta, JSON.stringify(meta), { flag: 'wx' });
  await fs.writeFile(paths.part, '', { flag: 'wx' });
  return res.status(201).json({ uploadId: id, chunkSize: CHUNK_SIZE, offset: 0 });
});

router.get('/uploads/:id', async (req, res) => {
  const upload = await readUpload(req.params.id);
  return upload ? res.json({ offset: upload.offset, size: upload.data.size, chunkSize: CHUNK_SIZE }) : res.status(404).json({ error: 'Upload not found' });
});

router.delete('/uploads/:id', async (req, res) => {
  const upload = await readUpload(req.params.id);
  if (!upload) return res.status(404).json({ error: 'Upload not found' });
  if (activeUploads.has(req.params.id)) return res.status(409).json({ error: 'Upload is active' });
  await Promise.all([fs.rm(upload.meta, { force: true }), fs.rm(upload.part, { force: true })]);
  return res.json({ cancelled: true });
});

router.put('/uploads/:id/chunks/:index', async (req, res) => {
  const id = req.params.id;
  const upload = await readUpload(id);
  if (!upload) return res.status(404).json({ error: 'Upload not found' });
  const index = Number(req.params.index);
  if (!Number.isSafeInteger(index) || index !== Math.floor(upload.offset / CHUNK_SIZE) || upload.offset >= upload.data.size || activeUploads.has(id)) {
    return res.status(409).json({ error: 'Chunk out of order', offset: upload.offset });
  }
  const expected = Math.min(CHUNK_SIZE, upload.data.size - upload.offset);
  if (req.headers['content-type'] !== 'application/octet-stream' || Number(req.headers['content-length']) !== expected) {
    return res.status(400).json({ error: 'Invalid chunk length or content type' });
  }
  activeUploads.add(id);
  try {
    await pipeline(req, createWriteStream(upload.chunk));
    const bytes = await fs.readFile(upload.chunk);
    if (bytes.length !== expected) return res.status(400).json({ error: 'Incomplete chunk' });
    await fs.appendFile(upload.part, bytes);
    const nextMeta = upload.meta + '.next';
    await fs.writeFile(nextMeta, JSON.stringify({ ...upload.data, offset: upload.offset + bytes.length }));
    await fs.rename(nextMeta, upload.meta);
    await fs.unlink(upload.chunk);
    return res.json({ offset: upload.offset + bytes.length });
  } catch {
    return res.status(500).json({ error: 'Chunk upload failed' });
  } finally {
    activeUploads.delete(id);
    await fs.rm(upload.chunk, { force: true });
  }
});

router.post('/uploads/:id/complete', async (req, res) => {
  const upload = await readUpload(req.params.id);
  if (!upload) return res.status(404).json({ error: 'Upload not found' });
  if (activeUploads.has(req.params.id) || upload.offset !== upload.data.size) return res.status(409).json({ error: 'Upload incomplete', offset: upload.offset });
  const destination = path.join(await ensureImageAssetsDir(), upload.data.storedName);
  if (!upload.data.completed) {
    try { await fs.rename(upload.part, destination); } catch (error) {
      if ((await fs.stat(destination).catch(() => null))?.size !== upload.data.size) throw error;
    }
  }
  await fs.writeFile(upload.meta, JSON.stringify({ ...upload.data, completed: true }));
  return res.json({ attachment: { path: destination, name: upload.data.name, mimeType: upload.data.mimeType, size: upload.data.size } });
});

// Multer writes uploads straight into the global assets folder; the service
// owns the folder location and the response record shape.
const storage = multer.diskStorage({
  destination: (req, file, cb) => {
    ensureImageAssetsDir()
      .then((assetsDir) => cb(null, assetsDir))
      .catch((error) => cb(error as Error, ''));
  },
  filename: (req, file, cb) => {
    const uniqueSuffix = `${Date.now()}-${Math.round(Math.random() * 1e9)}`;
    const sanitizedName = file.originalname.replace(/[^a-zA-Z0-9.-]/g, '_');
    cb(null, `${uniqueSuffix}-${sanitizedName}`);
  },
});

const upload = multer({
  storage,
  fileFilter: (req, file, cb) => {
    if (isAllowedImageMimeType(file.mimetype)) {
      cb(null, true);
    } else {
      cb(new Error('Invalid file type. Only JPEG, PNG, GIF, WebP, and SVG are allowed.'));
    }
  },
  limits: {
    fileSize: 5 * 1024 * 1024, // 5MB
    files: 5,
  },
});

const attachmentUpload = multer({
  storage,
  limits: {
    fileSize: 10 * 1024 * 1024,
    files: 10,
  },
});

/**
 * Stores chat image attachments in the global `~/.cloudcli/assets` folder and
 * returns their absolute paths for use in provider prompts and chat history.
 */
router.post('/images', (req, res) => {
  upload.array('images', 5)(req, res, async (err: unknown) => {
    if (err) {
      const message = err instanceof Error ? err.message : 'Upload failed';
      return res.status(400).json({ error: message });
    }

    const files = Array.isArray(req.files) ? req.files : [];
    if (files.length === 0) {
      return res.status(400).json({ error: 'No image files provided' });
    }

    // The mimetype filter above only sees what the client declared; confirm
    // the stored bytes really are the image format they claim to be.
    const verifyError = await verifyStoredImageAssets(files);
    if (verifyError) {
      await removeStoredImageAssets(files);
      return res.status(400).json({ error: verifyError });
    }

    res.json({ images: buildStoredImageRecords(files) });
  });
});

/**
 * Stores provider-neutral chat attachments. Files of any MIME type are
 * accepted because providers inspect them as data through their file-reading
 * tools; uploads are capped at 10 files and 10MB per file.
 */
router.post('/files', (req, res) => {
  attachmentUpload.array('files', 10)(req, res, (err: unknown) => {
    if (err) {
      const message = err instanceof Error ? err.message : 'Upload failed';
      return res.status(400).json({ error: message });
    }

    const files = Array.isArray(req.files) ? req.files : [];
    if (files.length === 0) {
      return res.status(400).json({ error: 'No files provided' });
    }

    res.json({ attachments: buildStoredAttachmentRecords(files) });
  });
});

/**
 * Serves one stored image asset by filename. Only files directly inside the
 * global assets folder are reachable; traversal attempts resolve to null.
 */
router.get('/images/:filename', async (req, res) => {
  const asset = await openStoredAttachmentAsset(req.params.filename);
  if (asset.status === 'invalid') {
    return res.status(400).json({ error: 'Invalid asset filename' });
  }
  if (asset.status === 'missing') {
    return res.status(404).json({ error: 'Asset not found' });
  }

  res.setHeader('Content-Type', asset.contentType);
  // Stored-XSS hardening: never let the browser sniff a different type, and
  // force SVGs (which can carry scripts when rendered as a document) to
  // download instead of rendering inline. The chat UI is unaffected — it
  // fetches assets as blobs and shows them through <img>, where SVG scripts
  // never execute.
  res.setHeader('X-Content-Type-Options', 'nosniff');
  if (asset.contentType === 'image/svg+xml') {
    res.setHeader('Content-Disposition', 'attachment');
  }
  asset.stream.pipe(res);
  asset.stream.on('error', (error) => {
    console.error('Error streaming image asset:', error);
    if (!res.headersSent) {
      res.status(500).json({ error: 'Error reading asset' });
    }
  });
});

/**
 * Downloads one stored non-image attachment. Content-Disposition prevents
 * uploaded HTML or other active formats from rendering in the application.
 */
router.get('/files/:filename', async (req, res) => {
  const asset = await openStoredAttachmentAsset(req.params.filename);
  if (asset.status === 'invalid') {
    return res.status(400).json({ error: 'Invalid asset filename' });
  }
  if (asset.status === 'missing') {
    return res.status(404).json({ error: 'Asset not found' });
  }

  res.setHeader('Content-Type', asset.contentType);
  res.setHeader('X-Content-Type-Options', 'nosniff');
  res.setHeader('Content-Disposition', `attachment; filename="${req.params.filename.replace(/["\r\n]/g, '_')}"`);
  asset.stream.pipe(res);
  asset.stream.on('error', (error) => {
    console.error('Error streaming attachment asset:', error);
    if (!res.headersSent) {
      res.status(500).json({ error: 'Error reading asset' });
    }
  });
});

export default router;
