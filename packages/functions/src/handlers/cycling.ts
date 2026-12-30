/**
 * Cycling Handlers
 *
 * Express app for cycling-related endpoints.
 */

import { type Request, type Response, type NextFunction } from 'express';
import { info, warn, error as logError } from 'firebase-functions/logger';
import {
  createFTPEntrySchema,
  createWeightGoalSchema,
  calculateVO2MaxSchema,
  updateCyclingProfileSchema,
  createCyclingActivitySchema,
  type CyclingActivity,
  type CyclingActivityImport,
  type StravaSyncErrorCode,
} from '../shared.js';
import { validate } from '../middleware/validate.js';
import { errorHandler, NotFoundError, ValidationError } from '../middleware/error-handler.js';
import { createBaseApp } from '../middleware/create-resource-router.js';
import { asyncHandler } from '../middleware/async-handler.js';
import * as cyclingService from '../services/firestore-cycling.service.js';
import * as stravaService from '../services/strava.service.js';
import { getIntervalsCalendarService } from '../services/index.js';
import { confirmIntervalsRideSchema } from '../schemas/intervals-calendar.schema.js';
import {
  calculateTrainingLoadMetrics,
  type DailyTSS,
} from '../services/training-load.service.js';
import {
  estimateVO2MaxFromFTP,
  categorizeVO2Max,
} from '../services/vo2max.service.js';

function getStravaSyncErrorCode(error: unknown): StravaSyncErrorCode {
  if (error instanceof TypeError) {
    return 'unavailable';
  }

  if (typeof error === 'object' && error !== null && 'statusCode' in error) {
    const statusCode = error.statusCode;
    if (statusCode === 401 || statusCode === 403) {
      return 'authorization_failed';
    }
    if (statusCode === 429) {
      return 'rate_limited';
    }
    if (typeof statusCode === 'number' && statusCode >= 500) {
      return 'unavailable';
    }
  }

  return 'failed';
}

const app = createBaseApp('cycling');
const BACKFILL_DELAY_MS = process.env['NODE_ENV'] === 'test' ? 0 : 1000;
// Version metadata is small. The repository separately limits full stream payloads.
const STREAM_BATCH_SIZE = 192;
const STREAM_RETRY_BATCH_SIZE = 12;
const VALID_STREAMS_BEFORE_REBATCH = 6;

// For now, we'll use a header to identify the user
// In production, this would come from Firebase Auth
function getUserId(req: Request): string {
  const userId = req.headers['x-user-id'];
  if (typeof userId === 'string' && userId.length > 0) {
    return userId;
  }
  // Default to a test user for development
  return 'default-user';
}

// ============ Cycling Activities ============

// GET /cycling/activities
app.get(
  '/activities',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);
    const limitParam = req.query['limit'];
    const limit =
      typeof limitParam === 'string' ? parseInt(limitParam, 10) : undefined;

    const activities = await cyclingService.getCyclingActivities(
      userId,
      limit !== undefined && !isNaN(limit) && limit > 0 ? limit : undefined
    );

    res.json({ success: true, data: activities });
  })
);

// POST /cycling/activities/backfill-streams
// Must be registered BEFORE /activities/:id so Express doesn't treat "backfill-streams" as an :id param
app.post(
  '/activities/backfill-streams',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const backfillStart = Date.now();
    const userId = getUserId(req);
    info('[Cycling] POST /activities/backfill-streams', { userId });

    // Get Strava tokens
    const tokens = await cyclingService.getStravaTokens(userId);
    if (tokens === null) {
      res.status(400).json({
        success: false,
        error: 'Strava not connected. Please connect Strava first.',
      });
      return;
    }

    // Refresh tokens if needed
    let accessToken = tokens.accessToken;
    if (stravaService.areTokensExpired(tokens)) {
      const clientId = process.env['STRAVA_CLIENT_ID'] ?? '';
      const clientSecret = process.env['STRAVA_CLIENT_SECRET'] ?? '';

      if (!clientId || !clientSecret) {
        res.status(500).json({
          success: false,
          error: 'Strava credentials not configured on server.',
        });
        return;
      }

      const newTokens = await stravaService.refreshStravaTokens(
        clientId,
        clientSecret,
        tokens.refreshToken
      );
      await cyclingService.setStravaTokens(userId, newTokens);
      accessToken = newTokens.accessToken;
    }

    // Fetch all activities
    const activities = await cyclingService.getCyclingActivities(userId);
    const candidates = activities.filter(
      (a): a is CyclingActivity & { stravaId: number } =>
        a.source === 'strava' && a.stravaId !== undefined
    );

    let backfilled = 0;
    let skipped = activities.length - candidates.length;
    let failed = 0;
    let singleReadsUntil = 0;
    let batchSize = STREAM_BATCH_SIZE;

    for (let index = 0; index < candidates.length;) {
      const batchEnd = Math.min(index + batchSize, candidates.length);
      const batch = index >= singleReadsUntil && batchEnd - index > 1;
      if (batch) {
        const ids = candidates.slice(index, batchEnd).map((a) => a.id);
        let existing: number;
        try {
          existing = await cyclingService.countLeadingValidStreams(userId, ids);
        } catch {
          // Replay in order so a later error cannot prevent earlier repairs.
          // Keep subsequent lookahead small if one ride keeps failing.
          batchSize = STREAM_RETRY_BATCH_SIZE;
          singleReadsUntil = Math.min(index + batchSize, batchEnd);
          continue;
        }
        skipped += existing;
        index += existing;
        if (index === batchEnd) continue;
      }

      const activity = candidates[index++];
      if (!activity) break;
      if (!batch && (await cyclingService.getActivityStreams(userId, activity.id)) !== null) {
        skipped++;
        continue;
      }

      // Discard lookahead across slow provider calls. Wait for a run of valid
      // streams before batching again so alternating gaps stay sequential.
      singleReadsUntil = Math.max(singleReadsUntil, index + VALID_STREAMS_BEFORE_REBATCH);

      try {
        const streams = await stravaService.fetchActivityStreams(
          accessToken,
          activity.stravaId,
          ['watts', 'heartrate', 'time', 'cadence']
        );

        const sampleCount =
          streams.time?.data.length ??
          streams.watts?.data.length ??
          streams.heartrate?.data.length ??
          0;

        if (sampleCount > 0) {
          await cyclingService.saveActivityStreams(userId, activity.id, {
            activityId: activity.id,
            stravaActivityId: activity.stravaId,
            watts: streams.watts?.data,
            heartrate: streams.heartrate?.data,
            time: streams.time?.data,
            cadence: streams.cadence?.data,
            sampleCount,
          });
          backfilled++;
        } else {
          skipped++;
        }

        // Rate limit Strava requests in production; tests run with zero delay.
        if (BACKFILL_DELAY_MS > 0) {
          await new Promise((resolve) =>
            setTimeout(resolve, BACKFILL_DELAY_MS)
          );
        }
      } catch {
        failed++;
      }
    }

    info('[Cycling] POST /activities/backfill-streams complete', {
      userId,
      backfilled,
      skipped,
      failed,
      elapsedMs: Date.now() - backfillStart,
    });
    res.json({
      success: true,
      data: { backfilled, skipped, failed },
    });
  })
);

// Read-only Intervals.icu calendar snapshot. The provider key stays server-side.
app.get(
  '/planned-rides',
  asyncHandler(async (req: Request, res: Response) => {
    const startDate = req.query['startDate'];
    const endDate = req.query['endDate'];
    if (typeof startDate !== 'string' || typeof endDate !== 'string') {
      throw new ValidationError('Planned ride date bounds are required.');
    }
    const forceRefresh = req.query['refresh'] === 'true';
    const result = await getIntervalsCalendarService().getPlannedRides(
      getUserId(req),
      startDate,
      endDate,
      forceRefresh
    );
    res.json({ success: true, data: result });
  })
);

// Explicitly link one fetched plan event to one existing canonical BradOS ride.
app.post(
  '/planned-rides/:eventId/confirm',
  asyncHandler(async (req: Request, res: Response) => {
    const parsed = confirmIntervalsRideSchema.safeParse(req.body);
    const startDate = req.query['startDate'];
    const endDate = req.query['endDate'];
    if (!parsed.success || typeof startDate !== 'string' || typeof endDate !== 'string') {
      throw new ValidationError('A canonical ride ID and planned ride date bounds are required.');
    }
    const providerId = req.params['eventId'];
    if (providerId === undefined) throw new ValidationError('A provider event ID is required.');
    const event = await getIntervalsCalendarService().confirmRide(
      getUserId(req),
      providerId,
      parsed.data.activityId,
      startDate,
      endDate
    );
    res.json({ success: true, data: event });
  })
);

// GET /cycling/activities/:id
app.get(
  '/activities/:id',
  asyncHandler(async (req: Request, res: Response, next: NextFunction) => {
    const userId = getUserId(req);
    const id = req.params['id'] ?? '';

    const activity = await cyclingService.getCyclingActivityById(userId, id);
    if (activity === null) {
      next(new NotFoundError('CyclingActivity', id));
      return;
    }

    res.json({ success: true, data: activity });
  })
);

// GET /cycling/activities/:id/streams
app.get(
  '/activities/:id/streams',
  asyncHandler(async (req: Request, res: Response, next: NextFunction) => {
    const userId = getUserId(req);
    const id = req.params['id'] ?? '';

    const result = await cyclingService.getCyclingActivityWithStreams(userId, id);
    if (result === null) {
      next(new NotFoundError('CyclingActivity', id));
      return;
    }

    const { streams } = result;
    if (streams === null) {
      res.status(404).json({
        success: false,
        error: {
          code: 'NOT_FOUND',
          message: `Streams for activity ${id} not found`,
        },
      });
      return;
    }

    res.json({ success: true, data: streams });
  })
);

// POST /cycling/activities
app.post(
  '/activities',
  validate(createCyclingActivitySchema),
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);
    const body = req.body as CyclingActivityImport;

    // Ensure userId is set correctly
    const activityData: CyclingActivityImport = {
      ...body,
      userId,
    };

    const activity = await cyclingService.createCyclingActivity(
      userId,
      activityData
    );

    res.status(201).json({ success: true, data: activity });
  })
);

// DELETE /cycling/activities/:id
app.delete(
  '/activities/:id',
  asyncHandler(async (req: Request, res: Response, next: NextFunction) => {
    const userId = getUserId(req);
    const id = req.params['id'] ?? '';

    const deleted = await cyclingService.deleteCyclingActivity(userId, id);
    if (!deleted) {
      next(new NotFoundError('CyclingActivity', id));
      return;
    }

    res.json({ success: true, data: { deleted: true } });
  })
);

// ============ Training Load ============

// GET /cycling/training-load
app.get(
  '/training-load',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);

    // Get activities for the last 60 days for accurate CTL calculation
    const activities = await cyclingService.getCyclingActivities(userId);

    // Filter to last 60 days and map to DailyTSS format
    const sixtyDaysAgo = new Date();
    sixtyDaysAgo.setDate(sixtyDaysAgo.getDate() - 60);

    const dailyTSS: DailyTSS[] = activities
      .filter((a) => new Date(a.date) >= sixtyDaysAgo)
      .map((a) => ({
        date: a.date,
        tss: a.tss,
      }));

    // Calculate training load metrics
    const metrics = calculateTrainingLoadMetrics(dailyTSS, 60);

    // Get recent workouts (last 7 days) for the response
    const sevenDaysAgo = new Date();
    sevenDaysAgo.setDate(sevenDaysAgo.getDate() - 7);
    const recentCyclingWorkouts = activities.filter(
      (a) => new Date(a.date) >= sevenDaysAgo
    );

    res.json({
      success: true,
      data: {
        recentCyclingWorkouts,
        atl: metrics.atl,
        ctl: metrics.ctl,
        tsb: metrics.tsb,
      },
    });
  })
);

// ============ FTP ============

// GET /cycling/ftp
app.get(
  '/ftp',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);

    const ftp = await cyclingService.getCurrentFTP(userId);

    res.json({ success: true, data: ftp });
  })
);

// GET /cycling/ftp/history
app.get(
  '/ftp/history',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);

    const history = await cyclingService.getFTPHistory(userId);

    res.json({ success: true, data: history });
  })
);

// POST /cycling/ftp
app.post(
  '/ftp',
  validate(createFTPEntrySchema),
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);
    const body = req.body as {
      value: number;
      date: string;
      source: 'manual' | 'test';
    };

    const ftp = await cyclingService.createFTPEntry(userId, body);

    res.status(201).json({ success: true, data: ftp });
  })
);

// ============ Weight Goal ============

// GET /cycling/weight-goal
app.get(
  '/weight-goal',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);

    const goal = await cyclingService.getWeightGoal(userId);

    res.json({ success: true, data: goal });
  })
);

// POST /cycling/weight-goal
app.post(
  '/weight-goal',
  validate(createWeightGoalSchema),
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);
    const body = req.body as {
      targetWeightLbs: number;
      targetDate: string;
      startWeightLbs: number;
      startDate: string;
    };

    const goal = await cyclingService.setWeightGoal(userId, body);

    res.status(201).json({ success: true, data: goal });
  })
);

// ============ Strava Sync ============

// GET /cycling/sync
// Return safe per-user sync status without exposing Strava credentials.
app.get(
  '/sync',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);
    const status = await cyclingService.getStravaSyncStatus(userId);
    res.json({ success: true, data: status });
  })
);

// POST /cycling/sync
// Sync historical activities from Strava
app.post(
  '/sync',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const syncStart = Date.now();
    const userId = getUserId(req);
    info('[Cycling Sync] Manual sync started', { userId });

    try {
      // Get user's Strava tokens
      const tokens = await cyclingService.getStravaTokens(userId);
      if (tokens === null) {
        warn('[Cycling Sync] No Strava tokens', { userId });
        const message =
          cyclingService.getStravaSyncErrorMessage('not_connected');
        await cyclingService.recordStravaSyncCompletion(userId, {
          outcome: 'failure',
          errorCode: 'not_connected',
        });
        res.status(400).json({
          success: false,
          error: message,
        });
        return;
      }
      info('[Cycling Sync] Tokens found', {
        athleteId: tokens.athleteId,
        expiresAt: tokens.expiresAt,
        expiresAtISO: new Date(tokens.expiresAt * 1000).toISOString(),
      });

      // Get user's current FTP for TSS calculation
      const ftpEntry = await cyclingService.getCurrentFTP(userId);
      const ftp = ftpEntry?.value ?? 200;
      info('[Cycling Sync] FTP', {
        ftp,
        source: ftpEntry ? 'history' : 'default',
      });

      // Refresh tokens if needed
      let accessToken = tokens.accessToken;
      if (stravaService.areTokensExpired(tokens)) {
        info('[Cycling Sync] Tokens expired, refreshing...');
        const clientId = process.env['STRAVA_CLIENT_ID'] ?? '';
        const clientSecret = process.env['STRAVA_CLIENT_SECRET'] ?? '';

        if (!clientId || !clientSecret) {
          logError('[Cycling Sync] Missing Strava credentials', {
            clientIdSet: Boolean(clientId),
            clientSecretSet: Boolean(clientSecret),
          });
          const message = cyclingService.getStravaSyncErrorMessage(
            'credentials_missing'
          );
          await cyclingService.recordStravaSyncCompletion(userId, {
            outcome: 'failure',
            errorCode: 'credentials_missing',
          });
          res.status(500).json({
            success: false,
            error: message,
          });
          return;
        }

        const refreshStart = Date.now();
        const newTokens = await stravaService.refreshStravaTokens(
          clientId,
          clientSecret,
          tokens.refreshToken
        );
        info('[Cycling Sync] Tokens refreshed', {
          elapsedMs: Date.now() - refreshStart,
        });
        await cyclingService.setStravaTokens(userId, newTokens);
        accessToken = newTokens.accessToken;
      } else {
        info('[Cycling Sync] Tokens still valid');
      }

      // Fetch activities (up to 200 per page, get 2 pages = 400 activities)
      const allActivities: stravaService.StravaActivity[] = [];
      for (let page = 1; page <= 2; page++) {
        info('[Cycling Sync] Fetching page from Strava', { page });
        const fetchStart = Date.now();
        const activities = await stravaService.fetchStravaActivities(
          accessToken,
          page,
          200
        );
        info('[Cycling Sync] Fetched page', {
          page,
          count: activities.length,
          elapsedMs: Date.now() - fetchStart,
        });
        if (activities.length === 0) break;
        allActivities.push(...activities);
      }

      // Filter to cycling activities only
      const cyclingActivities =
        stravaService.filterCyclingActivities(allActivities);
      info('[Cycling Sync] Filtered activities', {
        cycling: cyclingActivities.length,
        total: allActivities.length,
      });

      // Existing Strava records still pass through the repository when older
      // records lack complete identity evidence. Newer imports remain a no-op.
      const existingActivities =
        await cyclingService.getCyclingActivities(userId);
      const existingStravaActivities = new Map<number, CyclingActivity>();
      for (const activity of existingActivities) {
        if (activity.stravaId !== undefined) {
          existingStravaActivities.set(activity.stravaId, activity);
        }
      }
      info('[Cycling Sync] Existing activities in DB', {
        count: existingActivities.length,
      });

      let imported = 0;
      let skipped = 0;
      let skippedNoPower = 0;

      for (const stravaActivity of cyclingActivities) {
        const existingActivity = existingStravaActivities.get(stravaActivity.id);
        const existingEvidence = existingActivity?.identityEvidence;
        const hasCompleteStoredEvidence =
          existingEvidence?.startTime !== undefined &&
          existingEvidence.elapsedSeconds !== undefined &&
          existingEvidence.distanceMeters !== undefined &&
          existingEvidence.totalWorkKilojoules !== undefined;
        const hasCompleteIncomingEvidence =
          Number.isFinite(Date.parse(stravaActivity.start_date)) &&
          Number.isFinite(stravaActivity.elapsed_time) &&
          stravaActivity.elapsed_time > 0 &&
          stravaActivity.distance !== undefined &&
          stravaActivity.distance > 0 &&
          stravaActivity.kilojoules !== undefined &&
          stravaActivity.kilojoules > 0;
        const alreadyImported = existingActivity !== undefined;

        if (
          alreadyImported &&
          (hasCompleteStoredEvidence || !hasCompleteIncomingEvidence)
        ) {
          skipped++;
          continue;
        }

        const hasWeightedPower =
          stravaActivity.weighted_average_watts !== undefined &&
          stravaActivity.weighted_average_watts !== null &&
          stravaActivity.weighted_average_watts > 0;
        const hasAvgPower =
          stravaActivity.average_watts !== undefined &&
          stravaActivity.average_watts !== null &&
          stravaActivity.average_watts > 0;
        if (!alreadyImported && !hasWeightedPower && !hasAvgPower) {
          skippedNoPower++;
          skipped++;
          continue;
        }

        const processedActivity = stravaService.processStravaActivity(
          stravaActivity,
          ftp,
          userId
        );
        const savedActivity = await cyclingService.createCyclingActivity(
          userId,
          processedActivity
        );
        existingStravaActivities.set(stravaActivity.id, savedActivity);

        if (alreadyImported) {
          // The import service backfilled source identity and evidence without
          // increasing the durable activity count.
          skipped++;
          continue;
        }

        info('[Cycling Sync] Imported activity', {
          stravaId: stravaActivity.id,
          type: stravaActivity.type,
          date: stravaActivity.start_date,
          tss: processedActivity.tss,
          intensityFactor: processedActivity.intensityFactor,
        });
        imported++;
      }

      const elapsedMs = Date.now() - syncStart;
      info('[Cycling Sync] Sync complete', {
        elapsedMs,
        imported,
        skipped,
        skippedNoPower,
        skippedAlreadyExist: skipped - skippedNoPower,
      });

      await cyclingService.recordStravaSyncCompletion(userId, {
        outcome: 'success',
        imported: imported > 0,
        historyState:
          existingActivities.length > 0 || imported > 0 ? 'available' : 'empty',
      });

      res.json({
        success: true,
        data: {
          total: cyclingActivities.length,
          imported,
          skipped,
          message: `Imported ${imported} activities, skipped ${skipped} (already synced or no power data).`,
        },
      });
    } catch (syncError: unknown) {
      const errorCode = getStravaSyncErrorCode(syncError);
      const message = cyclingService.getStravaSyncErrorMessage(errorCode);
      logError('[Cycling Sync] Manual sync failed', {
        userId,
        errorCode,
        elapsedMs: Date.now() - syncStart,
      });
      await cyclingService.recordStravaSyncCompletion(userId, {
        outcome: 'failure',
        errorCode,
      });
      res.status(errorCode === 'unavailable' ? 503 : 502).json({
        success: false,
        error: message,
      });
    }
  })
);

// ============ VO2 Max ============

// GET /cycling/vo2max
app.get(
  '/vo2max',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);

    const history = await cyclingService.getVO2MaxHistory(userId);
    const latest = history[0];

    res.json({
      success: true,
      data: {
        latest: latest
          ? { ...latest, category: categorizeVO2Max(latest.value) }
          : null,
        history,
      },
    });
  })
);

// POST /cycling/vo2max/calculate
app.post(
  '/vo2max/calculate',
  validate(calculateVO2MaxSchema),
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);
    const { weightKg } = req.body as { weightKg: number };

    // Get current FTP
    const ftpEntry = await cyclingService.getCurrentFTP(userId);
    if (ftpEntry === null) {
      res.status(400).json({
        success: false,
        error: 'No FTP set. Please set your FTP first.',
      });
      return;
    }

    // Calculate VO2 max from FTP
    const vo2max = estimateVO2MaxFromFTP(ftpEntry.value, weightKg);
    if (vo2max === null) {
      res.status(400).json({
        success: false,
        error: 'Invalid FTP or weight values.',
      });
      return;
    }

    // Save the estimate
    const estimate = await cyclingService.saveVO2MaxEstimate(userId, {
      userId,
      date: new Date().toISOString().split('T')[0] ?? new Date().toISOString(),
      value: vo2max,
      method: 'ftp_derived',
      sourcePower: ftpEntry.value,
      sourceWeight: weightKg,
      createdAt: new Date().toISOString(),
    });

    // Also save weight to cycling profile
    await cyclingService.setCyclingProfile(userId, { weightKg });

    res.status(201).json({
      success: true,
      data: {
        ...estimate,
        category: categorizeVO2Max(vo2max),
      },
    });
  })
);

// ============ Cycling Profile ============

// GET /cycling/profile
app.get(
  '/profile',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);

    const profile = await cyclingService.getCyclingProfile(userId);

    res.json({ success: true, data: profile });
  })
);

// PUT /cycling/profile
app.put(
  '/profile',
  validate(updateCyclingProfileSchema),
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);
    const body = req.body as {
      weightKg: number;
      maxHR?: number;
      restingHR?: number;
    };

    const profile = await cyclingService.setCyclingProfile(userId, body);

    res.json({ success: true, data: profile });
  })
);

// ============ Efficiency Factor ============

// GET /cycling/ef
app.get(
  '/ef',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const userId = getUserId(req);

    // Get activities with EF data
    const activities = await cyclingService.getCyclingActivities(userId);

    // Filter to activities with EF data and steady rides (IF < 0.88)
    const efHistory = activities
      .filter((a) => a.ef !== undefined && a.ef > 0 && a.intensityFactor < 0.88)
      .map((a) => ({
        activityId: a.id,
        date: a.date,
        ef: a.ef ?? 0,
        normalizedPower: a.normalizedPower,
        avgHeartRate: a.avgHeartRate,
        activityType: a.type,
      }));

    res.json({ success: true, data: efHistory });
  })
);

// Error handler must be last
app.use(errorHandler);

export const cyclingApp = app;
