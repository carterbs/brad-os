/**
 * Apple Health history routes (versioned under /health-sync/history/v1).
 *
 * Every route requires a verified Firebase Auth account matching the
 * server-configured allowed UID. `x-user-id` is never consulted here.
 */

import express, { type NextFunction, type Request, type Response } from 'express';
import { info } from 'firebase-functions/logger';
import type { ZodType } from 'zod';
import { asyncHandler } from '../middleware/async-handler.js';
import {
  getHealthSyncOwner,
  requireHealthSyncOwner,
} from '../middleware/health-history-auth.js';
import {
  dailyMovementQuerySchema,
  deleteHealthHistorySchema,
  disconnectHealthHistorySchema,
  enrollHealthHistorySchema,
  healthHistoryBatchSchema,
  legacyActivitiesQuerySchema,
  measurementsQuerySchema,
  overnightVitalsQuerySchema,
  workoutsQuerySchema,
} from '../schemas/health-history.schema.js';
import * as healthHistoryService from '../services/firestore-health-history.service.js';

const TAG = '[Health History]';

export const healthHistoryRouter = express.Router({ strict: true });

healthHistoryRouter.use(requireHealthSyncOwner);

function validationError(res: Response, details: unknown): void {
  res.status(400).json({
    success: false,
    error: {
      code: 'VALIDATION_ERROR',
      message: 'Invalid request',
      details,
    },
  });
}

function parseOrRespond<T>(
  schema: ZodType<T>,
  value: unknown,
  res: Response
): T | null {
  const result = schema.safeParse(value);
  if (!result.success) {
    validationError(res, result.error.issues);
    return null;
  }
  return result.data;
}

// GET /health-sync/history/v1/status
healthHistoryRouter.get(
  '/status',
  asyncHandler(async (_req: Request, res: Response, _next: NextFunction) => {
    const owner = getHealthSyncOwner(res);
    const status = await healthHistoryService.getHealthHistoryStatus(owner.uid);
    res.json({ success: true, data: status });
  })
);

// POST /health-sync/history/v1/enroll
healthHistoryRouter.post(
  '/enroll',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const owner = getHealthSyncOwner(res);
    const input = parseOrRespond(enrollHealthHistorySchema, req.body, res);
    if (input === null) return;
    const enrollment = await healthHistoryService.enrollHealthHistory(
      owner.uid,
      input.reportingTimeZone
    );
    info(`${TAG} enrollment updated`, { generation: enrollment.generation });
    res.json({ success: true, data: enrollment });
  })
);

// POST /health-sync/history/v1/batches
healthHistoryRouter.post(
  '/batches',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const owner = getHealthSyncOwner(res);
    const input = parseOrRespond(healthHistoryBatchSchema, req.body, res);
    if (input === null) return;
    const result = await healthHistoryService.commitHealthHistoryBatch(
      owner.uid,
      input
    );
    res.json({ success: true, data: result });
  })
);

// GET /health-sync/history/v1/daily-movement
healthHistoryRouter.get(
  '/daily-movement',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const owner = getHealthSyncOwner(res);
    const query = parseOrRespond(dailyMovementQuerySchema, req.query, res);
    if (query === null) return;
    const result = await healthHistoryService.listDailyMovement(owner.uid, query);
    res.json({ success: true, data: result });
  })
);

// GET /health-sync/history/v1/workouts
healthHistoryRouter.get(
  '/workouts',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const owner = getHealthSyncOwner(res);
    const query = parseOrRespond(workoutsQuerySchema, req.query, res);
    if (query === null) return;
    const result = await healthHistoryService.listWorkouts(owner.uid, query);
    res.json({ success: true, data: result });
  })
);

// GET /health-sync/history/v1/measurements
healthHistoryRouter.get(
  '/measurements',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const owner = getHealthSyncOwner(res);
    const query = parseOrRespond(measurementsQuerySchema, req.query, res);
    if (query === null) return;
    const result = await healthHistoryService.listMeasurements(owner.uid, query);
    res.json({ success: true, data: result });
  })
);

// GET /health-sync/history/v1/overnight-vitals
healthHistoryRouter.get(
  '/overnight-vitals',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const owner = getHealthSyncOwner(res);
    const query = parseOrRespond(overnightVitalsQuerySchema, req.query, res);
    if (query === null) return;
    const result = await healthHistoryService.listOvernightVitals(owner.uid, query);
    res.json({ success: true, data: result });
  })
);

// GET /health-sync/history/v1/legacy-activities
healthHistoryRouter.get(
  '/legacy-activities',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const owner = getHealthSyncOwner(res);
    const query = parseOrRespond(legacyActivitiesQuerySchema, req.query, res);
    if (query === null) return;
    if (query.start > query.end) {
      validationError(res, [{ message: 'start must not be after end' }]);
      return;
    }
    const activities = await healthHistoryService.getLegacyActivitiesForRange(
      owner.legacyOwnerId,
      query.start,
      query.end
    );
    res.json({
      success: true,
      data: {
        legacyOwnerConfigured: owner.legacyOwnerId !== null,
        activities,
      },
    });
  })
);

// POST /health-sync/history/v1/disconnect
healthHistoryRouter.post(
  '/disconnect',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const owner = getHealthSyncOwner(res);
    const input = parseOrRespond(disconnectHealthHistorySchema, req.body, res);
    if (input === null) return;
    const status = await healthHistoryService.disconnectHealthHistory(
      owner.uid,
      input.generation
    );
    info(`${TAG} uploads disconnected`, { generation: status.generation });
    res.json({ success: true, data: status });
  })
);

// DELETE /health-sync/history/v1/data
healthHistoryRouter.delete(
  '/data',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const owner = getHealthSyncOwner(res);
    const input = parseOrRespond(deleteHealthHistorySchema, req.body, res);
    if (input === null) return;
    const result = await healthHistoryService.deleteHealthHistoryData(
      owner.uid,
      input.generation
    );
    info(`${TAG} deletion requested`, {
      deleted: result.deleted,
      deletionPending: result.deletionPending,
    });
    res.json({ success: true, data: result });
  })
);
