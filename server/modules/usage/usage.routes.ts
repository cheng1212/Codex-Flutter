import express, { type Request, type Response } from 'express';

import { getSessionsOverview, getUsageSummary, type UsageRange } from '@/modules/usage/usage.service.js';
import { asyncHandler, createApiSuccessResponse } from '@/shared/utils.js';

const router = express.Router();

/** GET /api/usage/summary?range=today|7d|30d&utcOffset=480 */
router.get(
  '/summary',
  asyncHandler(async (req: Request, res: Response) => {
    const raw = String(req.query.range ?? 'today');
    const range: UsageRange = raw === '7d' || raw === '30d' ? raw : 'today';
    const offset = Number(req.query.utcOffset);
    const utcOffset = Number.isFinite(offset) && Math.abs(offset) <= 14 * 60 ? offset : 480;
    res.json(createApiSuccessResponse(await getUsageSummary(range, utcOffset)));
  }),
);

/** GET /api/usage/sessions —— 会话列表卡片上的 Token、状态、摘要 */
router.get(
  '/sessions',
  asyncHandler(async (_req: Request, res: Response) => {
    res.json(createApiSuccessResponse({ sessions: await getSessionsOverview() }));
  }),
);

export default router;
