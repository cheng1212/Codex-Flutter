import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import express from 'express';

import assetsRoutes from '@/modules/assets/assets.routes.js';

test('mobile upload commits ordered chunks and returns an attachment path', async () => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), 'cloudcli-mobile-upload-'));
  const prior = process.env.CLOUDCLI_DATA_ROOT;
  process.env.CLOUDCLI_DATA_ROOT = root;
  const app = express();
  app.use(express.json());
  app.use('/api/assets', assetsRoutes);
  const server = createServer(app);
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  const address = server.address();
  assert(address && typeof address !== 'string');
  const base = 'http://127.0.0.1:' + address.port + '/api/assets';
  try {
    const size = 4 * 1024 * 1024 + 3;
    const init = await fetch(base + '/uploads', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name: 'test.bin', size, mimeType: 'application/octet-stream' }),
    });
    assert.equal(init.status, 201);
    const { uploadId } = await init.json() as { uploadId: string };
    const first = await fetch(base + '/uploads/' + uploadId + '/chunks/0', {
      method: 'PUT', headers: { 'Content-Type': 'application/octet-stream' },
      body: Buffer.alloc(4 * 1024 * 1024, 7),
    });
    assert.equal(first.status, 200);
    const retry = await fetch(base + '/uploads/' + uploadId + '/chunks/0', {
      method: 'PUT', headers: { 'Content-Type': 'application/octet-stream' },
      body: Buffer.alloc(4 * 1024 * 1024, 7),
    });
    assert.equal(retry.status, 409);
    const status = await fetch(base + '/uploads/' + uploadId);
    assert.equal((await status.json() as { offset: number }).offset, 4 * 1024 * 1024);
    const second = await fetch(base + '/uploads/' + uploadId + '/chunks/1', {
      method: 'PUT', headers: { 'Content-Type': 'application/octet-stream' },
      body: Buffer.from([1, 2, 3]),
    });
    assert.equal(second.status, 200);
    const complete = await fetch(base + '/uploads/' + uploadId + '/complete', { method: 'POST' });
    assert.equal(complete.status, 200);
    const result = await complete.json() as { attachment: { path: string; size: number } };
    assert.equal(result.attachment.size, size);
    const repeated = await fetch(base + '/uploads/' + uploadId + '/complete', { method: 'POST' });
    assert.equal(repeated.status, 200);
    assert.deepEqual(await repeated.json(), result);
    const stored = await fs.readFile(result.attachment.path);
    assert.equal(stored.length, size);
    assert.deepEqual([...stored.subarray(-3)], [1, 2, 3]);

    const cancelledInit = await fetch(base + '/uploads', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name: 'cancel.bin', size: 10 }),
    });
    const cancelledId = (await cancelledInit.json() as { uploadId: string }).uploadId;
    assert.equal((await fetch(base + '/uploads/' + cancelledId, { method: 'DELETE' })).status, 200);
    assert.equal((await fetch(base + '/uploads/' + cancelledId)).status, 404);
    const gigabyte = await fetch(base + '/uploads', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name: 'large.bin', size: 1024 * 1024 * 1024 }),
    });
    assert.equal(gigabyte.status, 201);
    const gigabyteId = (await gigabyte.json() as { uploadId: string }).uploadId;
    assert.equal((await fetch(base + '/uploads/' + gigabyteId, { method: 'DELETE' })).status, 200);
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    if (prior === undefined) delete process.env.CLOUDCLI_DATA_ROOT;
    else process.env.CLOUDCLI_DATA_ROOT = prior;
    await fs.rm(root, { recursive: true, force: true });
  }
});
