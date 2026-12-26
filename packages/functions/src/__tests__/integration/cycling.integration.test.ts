/**
 * Integration Tests for Cycling API
 *
 * These tests run against the standalone API backed by the Firestore emulator
 * and verify core cycling read/write flows:
 * - Activities CRUD (POST, GET, GET/:id, DELETE)
 * - FTP read/write (POST, GET, GET /history)
 * - Cycling profile read/write (PUT, GET)
 * - Schema validation (FTP negative value failure path)
 *
 * Run with: npm run test:integration:emulator
 */

import { createHash } from 'node:crypto';
import { describe, it, expect, beforeAll, vi } from 'vitest';
import { type ApiResponse } from '../utils/index.js';
import { HEALTH_URL, integrationApiUrl } from './api-config.js';
import { getFirestoreDb } from '../../firebase.js';
import { CyclingActivityRepository, cyclingActivityIdentityFingerprint } from '../../repositories/cycling-activity.repository.js';
import { runWithEnvironment } from '../../runtime/environment-context.js';
import { ConflictError } from '../../types/errors.js';
import { processStravaActivityEvent } from '../../handlers/strava-webhook.js';
import * as cyclingService from '../../services/firestore-cycling.service.js';
import * as stravaService from '../../services/strava.service.js';
import type {
  ActivityStreams,
  ActivityStreamData,
  CyclingActivityIdentityEvidence,
  CyclingActivityImport,
  StravaActivity,
} from '../../types/cycling.js';

const CYCLING_URL = integrationApiUrl('cycling');

// Local interfaces for assertions
interface CyclingActivity {
  id: string;
  stravaId?: number;
  userId: string;
  date: string;
  durationMinutes: number;
  avgPower: number;
  normalizedPower: number;
  maxPower: number;
  avgHeartRate: number;
  maxHeartRate: number;
  tss: number;
  intensityFactor: number;
  type: string;
  source: string;
  sourceIdentities?: Record<string, string>;
  identityEvidence?: Record<string, unknown>;
  peak5MinPower?: number;
  peak20MinPower?: number;
  createdAt: string;
}

interface FTPEntry {
  id: string;
  userId: string;
  value: number;
  date: string;
  source: string;
}

interface CyclingProfile {
  userId: string;
  weightKg: number;
  maxHR?: number;
  restingHR?: number;
}

interface ApiError {
  success: boolean;
  error: {
    code: string;
    message: string;
  };
}

interface CyclingSyncStatus {
  lastAttemptAt: string | null;
  lastOutcome: 'success' | 'failure' | null;
  lastError: string | null;
  lastSuccessfulImportAt: string | null;
  historyState: 'unknown' | 'empty' | 'available';
}

// Helper functions

/**
 * Check if the standalone integration API is running.
 */
async function checkApiRunning(): Promise<boolean> {
  try {
    const response = await fetch(HEALTH_URL);
    return response.ok;
  } catch {
    return false;
  }
}

/**
 * Generate a unique user ID for test isolation.
 * @param scope A descriptive scope (e.g., "activities", "ftp", "profile")
 */
function makeUserId(scope: string): string {
  const timestamp = Date.now();
  const random = Math.floor(Math.random() * 100000);
  return `test-${scope}-${timestamp}-${random}`;
}

/**
 * Build JSON headers with x-user-id for requests.
 */
function buildJsonHeaders(userId: string): Record<string, string> {
  return {
    'Content-Type': 'application/json',
    'x-user-id': userId,
  };
}

/**
 * Create a valid cycling activity payload.
 */
function createValidActivity(
  overrides?: Partial<Record<string, unknown>>
): Record<string, unknown> {
  return {
    stravaId: 987654321,
    date: '2026-02-20',
    durationMinutes: 75,
    avgPower: 210,
    normalizedPower: 225,
    maxPower: 430,
    avgHeartRate: 148,
    maxHeartRate: 178,
    tss: 88,
    intensityFactor: 0.86,
    type: 'threshold',
    source: 'strava',
    createdAt: '2026-02-20T12:00:00.000Z',
    ...overrides,
  };
}

async function inDevEnvironment<T>(operation: () => Promise<T>): Promise<T> {
  return runWithEnvironment('dev', operation);
}

function createCyclingImport(
  userId: string,
  source: string,
  sourceRecordId: string,
  identityEvidence: CyclingActivityIdentityEvidence | undefined,
  overrides: Partial<CyclingActivityImport> = {}
): CyclingActivityImport {
  return {
    userId,
    source,
    sourceRecordId,
    ...(source === 'strava' ? { stravaId: Number(sourceRecordId) } : {}),
    date: '2026-12-24',
    durationMinutes: 60,
    distanceMeters: identityEvidence?.distanceMeters,
    avgPower: 222,
    normalizedPower: 234,
    maxPower: 420,
    avgHeartRate: 148,
    maxHeartRate: 178,
    tss: 84,
    intensityFactor: 0.86,
    type: 'threshold',
    identityEvidence,
    createdAt: '2026-12-24T12:00:00.000Z',
    ...overrides,
  };
}

function identityIndexRef(
  userId: string,
  evidence: CyclingActivityIdentityEvidence
): FirebaseFirestore.DocumentReference {
  const fingerprint = cyclingActivityIdentityFingerprint(evidence);
  if (fingerprint === null) {
    throw new Error('Expected complete cycling identity evidence');
  }
  return getFirestoreDb()
    .collection('dev_users')
    .doc(userId)
    .collection('cyclingActivityImportKeys')
    .doc(`identity-${fingerprint}`);
}

function sourceIndexRef(
  userId: string,
  source: string,
  sourceRecordId: string
): FirebaseFirestore.DocumentReference {
  const key = createHash('sha256')
    .update(`${userId}\0source\0${source}\0${sourceRecordId}`)
    .digest('hex');
  return getFirestoreDb()
    .collection('dev_users')
    .doc(userId)
    .collection('cyclingActivityImportKeys')
    .doc(`source-${key}`);
}

// Test suite

describe('Cycling API (Integration)', () => {
  beforeAll(async () => {
    const isRunning = await checkApiRunning();
    if (!isRunning) {
      throw new Error(
        'Standalone integration API is not running.\n' +
          'Run the suite with: npm run test:integration:emulator'
      );
    }
  });

  describe('Activities CRUD', () => {
    it('should create, list, fetch, and delete cycling activities', async () => {
      const userId = makeUserId('activities');
      const headers = buildJsonHeaders(userId);

      // Create activity
      const createResponse = await fetch(`${CYCLING_URL}/activities`, {
        method: 'POST',
        headers,
        body: JSON.stringify(createValidActivity()),
      });
      expect(createResponse.status).toBe(201);
      const createResult =
        (await createResponse.json()) as ApiResponse<CyclingActivity>;
      expect(createResult.success).toBe(true);
      expect(createResult.data.id).toBeDefined();
      const activityId = createResult.data.id;
      expect(createResult.data.stravaId).toBe(987654321);
      expect(createResult.data.type).toBe('threshold');
      expect(createResult.data.tss).toBe(88);
      expect(createResult.data.userId).toBe(userId);

      // List activities
      const listResponse = await fetch(`${CYCLING_URL}/activities`, {
        headers,
      });
      expect(listResponse.status).toBe(200);
      const listResult = (await listResponse.json()) as ApiResponse<
        CyclingActivity[]
      >;
      expect(listResult.success).toBe(true);
      expect(Array.isArray(listResult.data)).toBe(true);
      const activityInList = listResult.data.find((a) => a.id === activityId);
      expect(activityInList).toBeDefined();
      expect(activityInList?.stravaId).toBe(987654321);

      // Get activity by ID
      const getResponse = await fetch(
        `${CYCLING_URL}/activities/${activityId}`,
        {
          headers,
        }
      );
      expect(getResponse.status).toBe(200);
      const getResult =
        (await getResponse.json()) as ApiResponse<CyclingActivity>;
      expect(getResult.success).toBe(true);
      expect(getResult.data.id).toBe(activityId);
      expect(getResult.data.stravaId).toBe(987654321);
      expect(getResult.data.type).toBe('threshold');
      expect(getResult.data.tss).toBe(88);
      expect(getResult.data.userId).toBe(userId);

      // Delete activity
      const deleteResponse = await fetch(
        `${CYCLING_URL}/activities/${activityId}`,
        {
          method: 'DELETE',
          headers,
        }
      );
      expect(deleteResponse.status).toBe(200);
      const deleteResult = (await deleteResponse.json()) as ApiResponse<{
        deleted: boolean;
      }>;
      expect(deleteResult.success).toBe(true);
      expect(deleteResult.data.deleted).toBe(true);

      // Verify activity is deleted (404)
      const getDeletedResponse = await fetch(
        `${CYCLING_URL}/activities/${activityId}`,
        { headers }
      );
      expect(getDeletedResponse.status).toBe(404);
      const getDeletedResult = (await getDeletedResponse.json()) as ApiError;
      expect(getDeletedResult.success).toBe(false);
      expect(getDeletedResult.error.code).toBe('NOT_FOUND');
    });
  });

  describe('source-neutral activity imports', () => {
    const identityEvidence = {
      startTime: '2026-02-20T12:00:00.000Z',
      elapsedSeconds: 3600,
      distanceMeters: 32000,
      totalWorkKilojoules: 840,
    };

    function crossSourceActivity(source: string, sourceRecordId: string, stravaId?: number) {
      const isStrava = source === 'strava';
      return createValidActivity({
        source,
        sourceRecordId,
        stravaId,
        identityEvidence,
        avgPower: isStrava ? 222 : 177,
        normalizedPower: isStrava ? 234 : 198,
      });
    }

    async function importActivity(
      userId: string,
      activity: Record<string, unknown>
    ): Promise<{ status: number; data: CyclingActivity | undefined }> {
      const response = await fetch(`${CYCLING_URL}/activities`, {
        method: 'POST',
        headers: buildJsonHeaders(userId),
        body: JSON.stringify(activity),
      });
      const body = (await response.json()) as ApiResponse<CyclingActivity>;
      return { status: response.status, data: body.success ? body.data : undefined };
    }

    it.each([
      { firstSource: 'strava', secondSource: 'garmin' },
      { firstSource: 'garmin', secondSource: 'strava' },
    ])('coalesces exact cross-source evidence in either order: $firstSource then $secondSource', async ({
      firstSource,
      secondSource,
    }) => {
      const userId = makeUserId('cross-source');
      const firstSourceRecordId = firstSource === 'strava' ? '91' : 'garmin-record-91';
      const secondSourceRecordId = secondSource === 'strava' ? '204' : 'garmin-record-204';
      const first = await importActivity(
        userId,
        crossSourceActivity(
          firstSource,
          firstSourceRecordId,
          firstSource === 'strava' ? 91 : undefined
        )
      );
      const secondInputs = await Promise.all([
        importActivity(
          userId,
          crossSourceActivity(
            secondSource,
            secondSourceRecordId,
            secondSource === 'strava' ? 204 : undefined
          )
        ),
        importActivity(
          userId,
          crossSourceActivity(
            secondSource,
            secondSourceRecordId,
            secondSource === 'strava' ? 204 : undefined
          )
        ),
      ]);
      const second = secondInputs[0];

      expect(first.status).toBe(201);
      expect(secondInputs.every((result) => result.status === 201)).toBe(true);
      expect(first.data?.id).toBe(second.data?.id);
      expect(secondInputs[1]?.data?.id).toBe(first.data?.id);

      const replayFirst = await importActivity(
        userId,
        crossSourceActivity(
          firstSource,
          firstSourceRecordId,
          firstSource === 'strava' ? 91 : undefined
        )
      );
      const replaySecond = await importActivity(
        userId,
        crossSourceActivity(
          secondSource,
          secondSourceRecordId,
          secondSource === 'strava' ? 204 : undefined
        )
      );
      const listResponse = await fetch(`${CYCLING_URL}/activities`, {
        headers: buildJsonHeaders(userId),
      });
      const listBody = (await listResponse.json()) as ApiResponse<CyclingActivity[]>;
      const getResponse = await fetch(
        `${CYCLING_URL}/activities/${first.data?.id ?? ''}`,
        { headers: buildJsonHeaders(userId) }
      );
      const stored = (await getResponse.json()) as ApiResponse<CyclingActivity>;

      expect(replayFirst.data?.id).toBe(first.data?.id);
      expect(replaySecond.data?.id).toBe(first.data?.id);
      expect(listBody.data).toHaveLength(1);
      expect(stored.data.source).toBe('strava');
      expect(stored.data.stravaId).toBe(firstSource === 'strava' ? 91 : 204);
      expect(stored.data.avgPower).toBe(222);
      expect(stored.data.normalizedPower).toBe(234);
      expect(stored.data.sourceIdentities).toEqual({
        [firstSource]: firstSourceRecordId,
        [secondSource]: secondSourceRecordId,
      });
    });

    it('keeps close workouts separate and replayable', async () => {
      const userId = makeUserId('nearby-rides');
      const firstIdentity = identityEvidence;
      const secondIdentity = {
        ...identityEvidence,
        startTime: '2026-02-20T12:12:00.000Z',
        distanceMeters: 30500,
        totalWorkKilojoules: 800,
      };
      const first = await importActivity(
        userId,
        createValidActivity({
          source: 'garmin',
          sourceRecordId: 'nearby-1',
          stravaId: undefined,
          identityEvidence: firstIdentity,
        })
      );
      const second = await importActivity(
        userId,
        createValidActivity({
          source: 'garmin',
          sourceRecordId: 'nearby-2',
          stravaId: undefined,
          identityEvidence: secondIdentity,
        })
      );
      const firstReplay = await importActivity(
        userId,
        createValidActivity({
          source: 'garmin',
          sourceRecordId: 'nearby-1',
          stravaId: undefined,
          identityEvidence: firstIdentity,
        })
      );
      const secondReplay = await importActivity(
        userId,
        createValidActivity({
          source: 'garmin',
          sourceRecordId: 'nearby-2',
          stravaId: undefined,
          identityEvidence: secondIdentity,
        })
      );
      const listResponse = await fetch(`${CYCLING_URL}/activities`, {
        headers: buildJsonHeaders(userId),
      });
      const listBody = (await listResponse.json()) as ApiResponse<CyclingActivity[]>;

      expect(first.data?.id).not.toBe(second.data?.id);
      expect(firstReplay.data?.id).toBe(first.data?.id);
      expect(secondReplay.data?.id).toBe(second.data?.id);
      expect(listBody.data).toHaveLength(2);
    });

    it('does not infer identity from incomplete evidence or matching provider-local IDs', async () => {
      const userId = makeUserId('ambiguous-rides');
      const incompleteIdentity = { startTime: identityEvidence.startTime };
      const ambiguousStrava = await importActivity(
        userId,
        createValidActivity({
          source: 'strava',
          sourceRecordId: '777',
          stravaId: 777,
          identityEvidence: incompleteIdentity,
        })
      );
      const ambiguousGarmin = await importActivity(
        userId,
        createValidActivity({
          source: 'garmin',
          sourceRecordId: '777',
          stravaId: undefined,
          identityEvidence: incompleteIdentity,
        })
      );
      const localIdStrava = await importActivity(
        userId,
        createValidActivity({ source: 'strava', sourceRecordId: '888', stravaId: 888 })
      );
      const localIdGarmin = await importActivity(
        userId,
        createValidActivity({ source: 'garmin', sourceRecordId: '888', stravaId: undefined })
      );
      const listResponse = await fetch(`${CYCLING_URL}/activities`, {
        headers: buildJsonHeaders(userId),
      });
      const listBody = (await listResponse.json()) as ApiResponse<CyclingActivity[]>;

      expect(ambiguousStrava.data?.id).not.toBe(ambiguousGarmin.data?.id);
      expect(localIdStrava.data?.id).not.toBe(localIdGarmin.data?.id);
      expect(listBody.data).toHaveLength(4);
    });

    it('rejects conflicting identity evidence without changing stored provenance', async () => {
      const userId = makeUserId('conflicting-identity');
      const first = await importActivity(
        userId,
        createValidActivity({
          source: 'garmin',
          sourceRecordId: 'conflict-1',
          stravaId: undefined,
          identityEvidence,
        })
      );
      const conflict = await fetch(`${CYCLING_URL}/activities`, {
        method: 'POST',
        headers: buildJsonHeaders(userId),
        body: JSON.stringify(
          createValidActivity({
            source: 'garmin',
            sourceRecordId: 'conflict-1',
            stravaId: undefined,
            identityEvidence: {
              ...identityEvidence,
              startTime: '2026-02-20T12:01:00.000Z',
            },
          })
        ),
      });
      const getResponse = await fetch(
        `${CYCLING_URL}/activities/${first.data?.id ?? ''}`,
        { headers: buildJsonHeaders(userId) }
      );
      const stored = (await getResponse.json()) as ApiResponse<CyclingActivity>;

      expect(conflict.status).toBe(409);
      expect(stored.data.sourceIdentities).toEqual({ garmin: 'conflict-1' });
      expect(stored.data.identityEvidence).toEqual(identityEvidence);
      expect(stored.data.id).toBe(first.data?.id);
      const listResponse = await fetch(`${CYCLING_URL}/activities`, {
        headers: buildJsonHeaders(userId),
      });
      const listBody = (await listResponse.json()) as ApiResponse<CyclingActivity[]>;
      expect(listBody.data).toHaveLength(1);
    });
  });

  describe('Strava in-place refresh identity reconciliation', () => {
    const originalEvidence: CyclingActivityIdentityEvidence = {
      startTime: '2026-12-24T12:00:00.000Z',
      elapsedSeconds: 3600,
      distanceMeters: 32000,
      totalWorkKilojoules: 840,
    };
    const refreshedEvidence: CyclingActivityIdentityEvidence = {
      startTime: '2026-12-24T12:00:00.000Z',
      elapsedSeconds: 3540,
      distanceMeters: 31000,
      totalWorkKilojoules: 840,
    };
    const nearbyEvidence: CyclingActivityIdentityEvidence = {
      startTime: '2026-12-24T12:12:00.000Z',
      elapsedSeconds: 3600,
      distanceMeters: 30500,
      totalWorkKilojoules: 800,
    };

    it('recalculates and invalidates peaks through the authoritative webhook transaction', async () => {
      const repository = new CyclingActivityRepository();
      const userId = makeUserId('strava-webhook-peak-refresh');
      const athleteId = 7246801;
      const stravaId = 7246802;
      const startDate = '2026-12-24T12:00:00.000Z';
      const activityFor = (
        durationSeconds: number,
        watts: number,
        distanceMeters: number,
        totalWorkKilojoules: number
      ): StravaActivity => ({
        id: stravaId,
        type: 'Ride',
        moving_time: durationSeconds,
        elapsed_time: durationSeconds,
        average_watts: watts,
        weighted_average_watts: watts,
        max_watts: watts,
        distance: distanceMeters,
        kilojoules: totalWorkKilojoules,
        start_date: startDate,
      });
      const stream = (data: number[]) => ({
        data,
        series_type: 'time',
        original_size: data.length,
        resolution: 'high',
      });
      const streamsFor = (durationSeconds: number, watts: number): ActivityStreams => {
        const time = Array.from({ length: durationSeconds + 1 }, (_, index) => index);
        const sampleCount = durationSeconds + 1;
        return {
          watts: stream(Array.from({ length: sampleCount }, () => watts)),
          time: stream(time),
        };
      };

      const initialActivity = activityFor(1800, 200, 32000, 840);
      const initialEvidence: CyclingActivityIdentityEvidence = {
        startTime: startDate,
        elapsedSeconds: 1800,
        distanceMeters: 32000,
        totalWorkKilojoules: 840,
      };
      const ride = await inDevEnvironment(() =>
        repository.create(
          userId,
          createCyclingImport(userId, 'strava', String(stravaId), initialEvidence, {
            durationMinutes: 30,
            peak5MinPower: 100,
            peak20MinPower: 90,
          })
        )
      );
      const unrelated = await inDevEnvironment(() =>
        repository.create(
          userId,
          createCyclingImport(userId, 'garmin', 'unrelated-ride', nearbyEvidence, {
            peak5MinPower: 333,
            peak20MinPower: 300,
          })
        )
      );
      const unrelatedStreams: Omit<ActivityStreamData, 'createdAt'> = {
        activityId: unrelated.id,
        stravaActivityId: 8123456,
        watts: [155, 160, 165],
        time: [0, 1, 2],
        sampleCount: 3,
      };
      await inDevEnvironment(() =>
        repository.saveStreams(userId, unrelated.id, unrelatedStreams)
      );
      await inDevEnvironment(() =>
        cyclingService.setStravaTokens(userId, {
          accessToken: 'synthetic-access-token',
          refreshToken: 'synthetic-refresh-token',
          expiresAt: Math.floor(Date.now() / 1000) + 3600,
          athleteId,
        })
      );
      await inDevEnvironment(() =>
        cyclingService.setAthleteToUserMapping(athleteId, userId)
      );

      let currentActivity = initialActivity;
      let currentStreams: ActivityStreams = streamsFor(1800, 200);
      const activityFetch = vi
        .spyOn(stravaService, 'fetchStravaActivity')
        .mockImplementation(async () => currentActivity);
      const streamsFetch = vi
        .spyOn(stravaService, 'fetchActivityStreams')
        .mockImplementation(async () => currentStreams);

      const sendUpdate = async (): Promise<void> =>
        inDevEnvironment(() =>
          processStravaActivityEvent({
            aspect_type: 'update',
            event_time: 1798113600,
            object_id: stravaId,
            object_type: 'activity',
            owner_id: athleteId,
            subscription_id: 1,
          })
        );
      const readState = async (label: string): Promise<Record<string, unknown>> => {
        const stored = await inDevEnvironment(() =>
          repository.findById(userId, ride.id)
        );
        const storedStreams = await inDevEnvironment(() =>
          repository.getStreams(userId, ride.id)
        );
        const activityResponse = await fetch(`${CYCLING_URL}/activities/${ride.id}`, {
          headers: buildJsonHeaders(userId),
        });
        const activityBody =
          (await activityResponse.json()) as ApiResponse<CyclingActivity>;
        const streamsResponse = await fetch(
          `${CYCLING_URL}/activities/${ride.id}/streams`,
          { headers: buildJsonHeaders(userId) }
        );
        const streamsBody =
          (await streamsResponse.json()) as ApiResponse<ActivityStreamData>;
        expect(activityResponse.status).toBe(200);
        expect(streamsResponse.status).toBe(200);
        const firestoreWatts = storedStreams?.watts ?? [];
        const apiWatts = streamsBody.data.watts ?? [];
        return {
          label,
          activityId: stored?.id ?? null,
          firestorePeak5MinPower: stored?.peak5MinPower ?? null,
          firestorePeak20MinPower: stored?.peak20MinPower ?? null,
          apiPeak5MinPower: activityBody.data.peak5MinPower ?? null,
          apiPeak20MinPower: activityBody.data.peak20MinPower ?? null,
          apiHasPeak5MinPower: Object.prototype.hasOwnProperty.call(
            activityBody.data,
            'peak5MinPower'
          ),
          apiHasPeak20MinPower: Object.prototype.hasOwnProperty.call(
            activityBody.data,
            'peak20MinPower'
          ),
          firestoreSampleCount: storedStreams?.sampleCount ?? null,
          apiSampleCount: streamsBody.data.sampleCount,
          firestoreFirstWatts: firestoreWatts[0] ?? null,
          firestoreLastWatts: firestoreWatts[firestoreWatts.length - 1] ?? null,
          apiFirstWatts: apiWatts[0] ?? null,
          apiLastWatts: apiWatts[apiWatts.length - 1] ?? null,
          source: stored?.source ?? null,
          stravaId: stored?.stravaId ?? null,
        };
      };

      const observations: Record<string, unknown>[] = [];
      try {
        await sendUpdate();
        observations.push(await readState('1800s-200w'));

        currentStreams = {};
        await sendUpdate();
        observations.push(await readState('missing-streams'));

        currentActivity = activityFor(600, 210, 10500, 126);
        currentStreams = streamsFor(600, 210);
        await sendUpdate();
        observations.push(await readState('600s-210w'));

        currentActivity = activityFor(180, 220, 3000, 36);
        currentStreams = streamsFor(180, 220);
        await sendUpdate();
        observations.push(await readState('180s-220w'));
        await sendUpdate();
        observations.push(await readState('repeated-180s-220w'));

        const collisionEvidence: CyclingActivityIdentityEvidence = {
          startTime: '2026-12-24T12:30:00.000Z',
          elapsedSeconds: 900,
          distanceMeters: 15000,
          totalWorkKilojoules: 300,
        };
        const collisionOwner = await inDevEnvironment(() =>
          repository.create(
            userId,
            createCyclingImport(
              userId,
              'garmin',
              'identity-collision-owner',
              collisionEvidence
            )
          )
        );
        const collisionRefresh = createCyclingImport(
          userId,
          'strava',
          String(stravaId),
          collisionEvidence
        );
        await expect(
          inDevEnvironment(() =>
            repository.replaceFromStrava(
              userId,
              ride.id,
              collisionRefresh,
              {
                activityId: ride.id,
                stravaActivityId: stravaId,
                watts: [220, 220],
                time: [0, 1],
                sampleCount: 2,
              },
              { peak5MinPower: null, peak20MinPower: null }
            )
          )
        ).rejects.toBeInstanceOf(ConflictError);

        const finalMain = await inDevEnvironment(() =>
          repository.findById(userId, ride.id)
        );
        const finalMainStreams = await inDevEnvironment(() =>
          repository.getStreams(userId, ride.id)
        );
        const finalMainWatts = finalMainStreams?.watts ?? [];
        const finalMainSnapshot = await inDevEnvironment(() =>
          getFirestoreDb()
            .collection('dev_users')
            .doc(userId)
            .collection('cyclingActivities')
            .doc(ride.id)
            .get()
        );
        const finalMainData = finalMainSnapshot.data();
        const finalUnrelated = await inDevEnvironment(() =>
          repository.findById(userId, unrelated.id)
        );
        const finalUnrelatedStreams = await inDevEnvironment(() =>
          repository.getStreams(userId, unrelated.id)
        );
        const allActivities = await inDevEnvironment(() =>
          repository.findAllByUser(userId)
        );
        const activeIdentity = await inDevEnvironment(() =>
          identityIndexRef(userId, {
            startTime: startDate,
            elapsedSeconds: 180,
            distanceMeters: 3000,
            totalWorkKilojoules: 36,
          }).get()
        );
        const activeSource = await inDevEnvironment(() =>
          sourceIndexRef(userId, 'strava', String(stravaId)).get()
        );
        const initialIdentity = await inDevEnvironment(() =>
          identityIndexRef(userId, initialEvidence).get()
        );
        const collisionIdentity = await inDevEnvironment(() =>
          identityIndexRef(userId, collisionEvidence).get()
        );

        expect(observations).toEqual([
          {
            label: '1800s-200w',
            activityId: ride.id,
            firestorePeak5MinPower: 200,
            firestorePeak20MinPower: 200,
            apiPeak5MinPower: 200,
            apiPeak20MinPower: 200,
            apiHasPeak5MinPower: true,
            apiHasPeak20MinPower: true,
            firestoreSampleCount: 1801,
            apiSampleCount: 1801,
            firestoreFirstWatts: 200,
            firestoreLastWatts: 200,
            apiFirstWatts: 200,
            apiLastWatts: 200,
            source: 'strava',
            stravaId,
          },
          {
            label: 'missing-streams',
            activityId: ride.id,
            firestorePeak5MinPower: 200,
            firestorePeak20MinPower: 200,
            apiPeak5MinPower: 200,
            apiPeak20MinPower: 200,
            apiHasPeak5MinPower: true,
            apiHasPeak20MinPower: true,
            firestoreSampleCount: 1801,
            apiSampleCount: 1801,
            firestoreFirstWatts: 200,
            firestoreLastWatts: 200,
            apiFirstWatts: 200,
            apiLastWatts: 200,
            source: 'strava',
            stravaId,
          },
          {
            label: '600s-210w',
            activityId: ride.id,
            firestorePeak5MinPower: 210,
            firestorePeak20MinPower: null,
            apiPeak5MinPower: 210,
            apiPeak20MinPower: null,
            apiHasPeak5MinPower: true,
            apiHasPeak20MinPower: false,
            firestoreSampleCount: 601,
            apiSampleCount: 601,
            firestoreFirstWatts: 210,
            firestoreLastWatts: 210,
            apiFirstWatts: 210,
            apiLastWatts: 210,
            source: 'strava',
            stravaId,
          },
          {
            label: '180s-220w',
            activityId: ride.id,
            firestorePeak5MinPower: null,
            firestorePeak20MinPower: null,
            apiPeak5MinPower: null,
            apiPeak20MinPower: null,
            apiHasPeak5MinPower: false,
            apiHasPeak20MinPower: false,
            firestoreSampleCount: 181,
            apiSampleCount: 181,
            firestoreFirstWatts: 220,
            firestoreLastWatts: 220,
            apiFirstWatts: 220,
            apiLastWatts: 220,
            source: 'strava',
            stravaId,
          },
          {
            label: 'repeated-180s-220w',
            activityId: ride.id,
            firestorePeak5MinPower: null,
            firestorePeak20MinPower: null,
            apiPeak5MinPower: null,
            apiPeak20MinPower: null,
            apiHasPeak5MinPower: false,
            apiHasPeak20MinPower: false,
            firestoreSampleCount: 181,
            apiSampleCount: 181,
            firestoreFirstWatts: 220,
            firestoreLastWatts: 220,
            apiFirstWatts: 220,
            apiLastWatts: 220,
            source: 'strava',
            stravaId,
          },
        ]);
        expect(finalMain).toMatchObject({
          id: ride.id,
          source: 'strava',
          stravaId,
        });
        expect(finalMain?.peak5MinPower).toBeUndefined();
        expect(finalMain?.peak20MinPower).toBeUndefined();
        expect(finalMainData).not.toHaveProperty('peak5MinPower');
        expect(finalMainData).not.toHaveProperty('peak20MinPower');
        expect(finalMainStreams?.sampleCount).toBe(181);
        expect(activeIdentity.data()?.['activityId']).toBe(ride.id);
        expect(initialIdentity.exists).toBe(false);
        expect(activeSource.data()?.['activityId']).toBe(ride.id);
        expect(collisionIdentity.data()?.['activityId']).toBe(collisionOwner.id);
        expect(finalUnrelated).toMatchObject({
          id: unrelated.id,
          peak5MinPower: 333,
          peak20MinPower: 300,
        });
        expect(finalUnrelatedStreams).toMatchObject({
          activityId: unrelated.id,
          watts: [155, 160, 165],
          sampleCount: 3,
        });
        expect(finalMainWatts[0]).toBe(220);
        expect(finalMainWatts[finalMainWatts.length - 1]).toBe(220);
        expect(collisionOwner.id).not.toBe(ride.id);
        expect(allActivities.filter((activity) => activity.stravaId === stravaId))
          .toHaveLength(1);
      } finally {
        activityFetch.mockRestore();
        streamsFetch.mockRestore();
      }
    });

    it('refreshes the same Strava ride and reconciles identity indexes atomically', async () => {
      const repository = new CyclingActivityRepository();
      const userId = makeUserId('strava-refresh');
      const stravaId = '987654321';
      const original = createCyclingImport(
        userId,
        'strava',
        stravaId,
        originalEvidence
      );
      const stravaRide = await inDevEnvironment(() =>
        repository.create(userId, original)
      );
      const initialStreams: Omit<ActivityStreamData, 'createdAt'> = {
        activityId: stravaRide.id,
        stravaActivityId: Number(stravaId),
        watts: [200, 215],
        heartrate: [140, 145],
        time: [0, 1],
        sampleCount: 2,
      };
      await inDevEnvironment(() =>
        repository.saveStreams(userId, stravaRide.id, initialStreams)
      );
      const identicalReplay = await inDevEnvironment(() =>
        repository.create(userId, original)
      );
      const garminMatch = await inDevEnvironment(() =>
        repository.create(
          userId,
          createCyclingImport(
            userId,
            'garmin',
            'garmin-987654321',
            originalEvidence
          )
        )
      );
      const nearbyRide = await inDevEnvironment(() =>
        repository.create(
          userId,
          createCyclingImport(
            userId,
            'garmin',
            'garmin-nearby-987654321',
            nearbyEvidence
          )
        )
      );

      expect(identicalReplay.id).toBe(stravaRide.id);
      expect(garminMatch.id).toBe(stravaRide.id);
      expect(nearbyRide.id).not.toBe(stravaRide.id);
      const originalIdentityIndex = identityIndexRef(userId, originalEvidence);
      const refreshedIdentityIndex = identityIndexRef(userId, refreshedEvidence);
      expect((await originalIdentityIndex.get()).data()?.['activityId']).toBe(
        stravaRide.id
      );

      const refreshed = createCyclingImport(
        userId,
        'strava',
        stravaId,
        refreshedEvidence,
        { durationMinutes: 59, distanceMeters: 31000 }
      );
      const refreshedStreams: Omit<ActivityStreamData, 'createdAt'> = {
        activityId: stravaRide.id,
        stravaActivityId: Number(stravaId),
        watts: [205, 225, 230],
        heartrate: [142, 147, 149],
        time: [0, 1, 2],
        sampleCount: 3,
      };
      const replaced = await inDevEnvironment(() =>
        repository.replaceFromStrava(
          userId,
          stravaRide.id,
          refreshed,
          refreshedStreams
        )
      );

      expect(replaced).toBe(true);
      const stored = await inDevEnvironment(() =>
        repository.findByStravaId(userId, Number(stravaId))
      );
      const streams = await inDevEnvironment(() =>
        repository.getStreams(userId, stravaRide.id)
      );
      expect(stored).toMatchObject({
        id: stravaRide.id,
        stravaId: Number(stravaId),
        durationMinutes: 59,
        distanceMeters: 31000,
        identityEvidence: refreshedEvidence,
        sourceIdentities: {
          strava: stravaId,
          garmin: 'garmin-987654321',
        },
      });
      expect(streams).toMatchObject({
        activityId: stravaRide.id,
        watts: [205, 225, 230],
        heartrate: [142, 147, 149],
        sampleCount: 3,
      });
      expect((await originalIdentityIndex.get()).exists).toBe(false);
      expect((await refreshedIdentityIndex.get()).data()?.['activityId']).toBe(
        stravaRide.id
      );
      expect(
        (await sourceIndexRef(userId, 'strava', stravaId).get()).data()?.[
          'activityId'
        ]
      ).toBe(stravaRide.id);

      const linkedGarminReplay = await inDevEnvironment(() =>
        repository.create(
          userId,
          createCyclingImport(
            userId,
            'garmin',
            'garmin-987654321',
            refreshedEvidence
          )
        )
      );
      expect(linkedGarminReplay.id).toBe(stravaRide.id);
      await expect(
        inDevEnvironment(() =>
          repository.create(
            userId,
            createCyclingImport(
              userId,
              'wahoo',
              'wahoo-old-987654321',
              originalEvidence
            )
          )
        )
      ).rejects.toBeInstanceOf(ConflictError);
      expect((await originalIdentityIndex.get()).exists).toBe(false);
      const stillRefreshed = await inDevEnvironment(() =>
        repository.findById(userId, stravaRide.id)
      );
      expect(stillRefreshed?.identityEvidence).toEqual(refreshedEvidence);
      const storedActivities = await inDevEnvironment(() =>
        repository.findAllByUser(userId)
      );
      expect(storedActivities).toHaveLength(2);
    });

    it('rejects mismatched authority and an identity owned by another ride without partial writes', async () => {
      const repository = new CyclingActivityRepository();
      const userId = makeUserId('strava-refresh-conflict');
      const stravaId = '987654321';
      const original = await inDevEnvironment(() =>
        repository.create(
          userId,
          createCyclingImport(
            userId,
            'strava',
            stravaId,
            originalEvidence
          )
        )
      );
      const initialStreams: Omit<ActivityStreamData, 'createdAt'> = {
        activityId: original.id,
        stravaActivityId: Number(stravaId),
        watts: [190, 200],
        sampleCount: 2,
      };
      await inDevEnvironment(() =>
        repository.saveStreams(userId, original.id, initialStreams)
      );
      const otherOwner = await inDevEnvironment(() =>
        repository.create(
          userId,
          createCyclingImport(
            userId,
            'garmin',
            'garmin-new-identity-owner',
            refreshedEvidence
          )
        )
      );
      expect(otherOwner.id).not.toBe(original.id);

      const wrongSource = createCyclingImport(
        userId,
        'garmin',
        'garmin-wrong-source',
        originalEvidence
      );
      await expect(
        inDevEnvironment(() =>
          repository.replaceFromStrava(userId, original.id, wrongSource)
        )
      ).rejects.toBeInstanceOf(ConflictError);

      const wrongStravaId = createCyclingImport(
        userId,
        'strava',
        '987654322',
        originalEvidence
      );
      await expect(
        inDevEnvironment(() =>
          repository.replaceFromStrava(userId, original.id, wrongStravaId)
        )
      ).resolves.toBe(false);

      const correctSource = createCyclingImport(
        userId,
        'strava',
        stravaId,
        originalEvidence
      );
      await expect(
        inDevEnvironment(() =>
          repository.replaceFromStrava(userId, 'wrong-canonical-id', correctSource)
        )
      ).rejects.toBeInstanceOf(ConflictError);
      await expect(
        inDevEnvironment(() =>
          repository.replaceFromStrava(
            userId,
            original.id,
            createCyclingImport(
              userId,
              'strava',
              stravaId,
              refreshedEvidence,
              { durationMinutes: 59, distanceMeters: 31000 }
            )
          )
        )
      ).rejects.toBeInstanceOf(ConflictError);

      const stored = await inDevEnvironment(() =>
        repository.findById(userId, original.id)
      );
      const streams = await inDevEnvironment(() =>
        repository.getStreams(userId, original.id)
      );
      expect(stored).toMatchObject({
        id: original.id,
        durationMinutes: 60,
        distanceMeters: 32000,
        identityEvidence: originalEvidence,
        sourceIdentities: { strava: stravaId },
      });
      expect(streams).toMatchObject({ watts: [190, 200], sampleCount: 2 });
      expect((await identityIndexRef(userId, originalEvidence).get()).data()?.[
        'activityId'
      ]).toBe(original.id);
      expect((await identityIndexRef(userId, refreshedEvidence).get()).data()?.[
        'activityId'
      ]).toBe(otherOwner.id);
      expect((await sourceIndexRef(userId, 'strava', stravaId).get()).data()?.[
        'activityId'
      ]).toBe(original.id);
    });

    it('preserves absent refresh data and does not restore a deleted ride', async () => {
      const repository = new CyclingActivityRepository();
      const userId = makeUserId('strava-refresh-sparse');
      const stravaId = '987654321';
      const original = await inDevEnvironment(() =>
        repository.create(
          userId,
          createCyclingImport(
            userId,
            'strava',
            stravaId,
            originalEvidence,
            { ef: 1.58, peak5MinPower: 410 }
          )
        )
      );
      const initialStreams: Omit<ActivityStreamData, 'createdAt'> = {
        activityId: original.id,
        stravaActivityId: Number(stravaId),
        watts: [200, 210],
        sampleCount: 2,
      };
      await inDevEnvironment(() =>
        repository.saveStreams(userId, original.id, initialStreams)
      );
      const sparseRefresh = createCyclingImport(
        userId,
        'strava',
        stravaId,
        undefined,
        {
          avgPower: 0,
          normalizedPower: 0,
          maxPower: 0,
          avgHeartRate: 0,
          maxHeartRate: 0,
          tss: 0,
          intensityFactor: 0,
          distanceMeters: undefined,
        }
      );
      const sparseResult = await inDevEnvironment(() =>
        repository.replaceFromStrava(userId, original.id, sparseRefresh)
      );
      expect(sparseResult).toBe(true);
      const sparseStored = await inDevEnvironment(() =>
        repository.findByStravaId(userId, Number(stravaId))
      );
      const preservedStreams = await inDevEnvironment(() =>
        repository.getStreams(userId, original.id)
      );
      expect(sparseStored).toMatchObject({
        id: original.id,
        durationMinutes: 60,
        distanceMeters: 32000,
        avgPower: 222,
        normalizedPower: 234,
        identityEvidence: originalEvidence,
        sourceIdentities: { strava: stravaId },
        ef: 1.58,
        peak5MinPower: 410,
      });
      expect(preservedStreams).toMatchObject({
        activityId: original.id,
        watts: [200, 210],
        sampleCount: 2,
      });

      const deletedId = '987654322';
      const deletedRide = await inDevEnvironment(() =>
        repository.create(
          userId,
          createCyclingImport(
            userId,
            'strava',
            deletedId,
            nearbyEvidence
          )
        )
      );
      const deletedStreams: Omit<ActivityStreamData, 'createdAt'> = {
        activityId: deletedRide.id,
        stravaActivityId: Number(deletedId),
        watts: [180, 190],
        sampleCount: 2,
      };
      await inDevEnvironment(() =>
        repository.saveStreams(userId, deletedRide.id, deletedStreams)
      );
      await inDevEnvironment(() => repository.delete(userId, deletedRide.id));
      const delayedResult = await inDevEnvironment(() =>
        repository.replaceFromStrava(
          userId,
          deletedRide.id,
          createCyclingImport(
            userId,
            'strava',
            deletedId,
            nearbyEvidence
          ),
          deletedStreams
        )
      );
      expect(delayedResult).toBe(false);
      expect(await inDevEnvironment(() => repository.findById(userId, deletedRide.id))).toBeNull();
      expect(await inDevEnvironment(() => repository.getStreams(userId, deletedRide.id))).toBeNull();
      expect((await identityIndexRef(userId, nearbyEvidence).get()).exists).toBe(
        false
      );
      expect((await sourceIndexRef(userId, 'strava', deletedId).get()).exists).toBe(
        false
      );
    });
  });

  it('retains historical FTP and ride metrics without exposing cycling planning', async () => {
    const headers = buildJsonHeaders(makeUserId('history'));
    const date = new Date().toISOString().slice(0, 10);
    const ftp = await fetch(`${CYCLING_URL}/ftp`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ value: 265, date, source: 'manual' }),
    });
    expect(ftp.status).toBe(201);
    const ride = await fetch(`${CYCLING_URL}/activities`, {
      method: 'POST',
      headers,
      body: JSON.stringify(createValidActivity({ date })),
    });
    expect(ride.status).toBe(201);
    const history = await fetch(`${CYCLING_URL}/ftp/history`, { headers });
    expect(history.status).toBe(200);
    const historyBody = (await history.json()) as ApiResponse<FTPEntry[]>;
    expect(historyBody.data[0]?.value).toBe(265);
    const load = await fetch(`${CYCLING_URL}/training-load`, { headers });
    expect(load.status).toBe(200);
    const loadBody = (await load.json()) as ApiResponse<{
      recentCyclingWorkouts: CyclingActivity[];
      atl: number;
      ctl: number;
      tsb: number;
    }>;
    expect(loadBody.data.recentCyclingWorkouts[0]?.tss).toBe(88);
    expect(loadBody.data.atl).toBeGreaterThan(0);
    expect(loadBody.data.ctl).toBeGreaterThan(0);
    for (const [method, path] of [
      ['POST', '/block'],
      ['PUT', '/block/example/complete'],
      ['GET', '/blocks'],
    ]) {
      const response = await fetch(`${CYCLING_URL}${path}`, {
        method,
        headers,
      });
      expect(response.status).toBe(404);
    }
  });

  describe('Strava sync status', () => {
    it('returns explicit missing history and records a safe failed manual attempt', async () => {
      const userId = makeUserId('sync-status');
      const headers = buildJsonHeaders(userId);

      const initialResponse = await fetch(`${CYCLING_URL}/sync`, { headers });
      expect(initialResponse.status).toBe(200);
      const initial =
        (await initialResponse.json()) as ApiResponse<CyclingSyncStatus>;
      expect(initial.data).toEqual({
        lastAttemptAt: null,
        lastOutcome: null,
        lastError: null,
        lastSuccessfulImportAt: null,
        historyState: 'unknown',
      });

      const failureResponse = await fetch(`${CYCLING_URL}/sync`, {
        method: 'POST',
        headers,
        body: JSON.stringify({}),
      });
      expect(failureResponse.status).toBe(400);
      const failureBody = (await failureResponse.json()) as {
        success: false;
        error: string;
      };
      expect(failureBody.error).toBe(
        'Strava not connected. Please connect Strava first.'
      );

      const latestResponse = await fetch(`${CYCLING_URL}/sync`, { headers });
      const latest =
        (await latestResponse.json()) as ApiResponse<CyclingSyncStatus>;
      expect(latest.data.lastAttemptAt).not.toBeNull();
      expect(latest.data.lastOutcome).toBe('failure');
      expect(latest.data.lastError).toBe(
        'Strava not connected. Please connect Strava first.'
      );
      expect(latest.data.lastSuccessfulImportAt).toBeNull();
      expect(latest.data.historyState).toBe('unknown');
    });
  });

  describe('FTP Operations', () => {
    it('should create FTP entry and return it from current + history endpoints', async () => {
      const userId = makeUserId('ftp');
      const headers = buildJsonHeaders(userId);

      // Initial GET /ftp should return null
      const initialGetResponse = await fetch(`${CYCLING_URL}/ftp`, {
        headers,
      });
      expect(initialGetResponse.status).toBe(200);
      const initialGetResult =
        (await initialGetResponse.json()) as ApiResponse<FTPEntry | null>;
      expect(initialGetResult.success).toBe(true);
      expect(initialGetResult.data).toBe(null);

      // Create FTP entry
      const createResponse = await fetch(`${CYCLING_URL}/ftp`, {
        method: 'POST',
        headers,
        body: JSON.stringify({
          value: 265,
          date: '2026-02-21',
          source: 'test',
        }),
      });
      expect(createResponse.status).toBe(201);
      const createResult =
        (await createResponse.json()) as ApiResponse<FTPEntry>;
      expect(createResult.success).toBe(true);
      expect(createResult.data.id).toBeDefined();
      const ftpId = createResult.data.id;
      expect(createResult.data.value).toBe(265);
      expect(createResult.data.source).toBe('test');

      // Get current FTP
      const getCurrentResponse = await fetch(`${CYCLING_URL}/ftp`, {
        headers,
      });
      expect(getCurrentResponse.status).toBe(200);
      const getCurrentResult =
        (await getCurrentResponse.json()) as ApiResponse<FTPEntry>;
      expect(getCurrentResult.success).toBe(true);
      expect(getCurrentResult.data.id).toBe(ftpId);
      expect(getCurrentResult.data.value).toBe(265);
      expect(getCurrentResult.data.source).toBe('test');

      // Get FTP history
      const historyResponse = await fetch(`${CYCLING_URL}/ftp/history`, {
        headers,
      });
      expect(historyResponse.status).toBe(200);
      const historyResult = (await historyResponse.json()) as ApiResponse<
        FTPEntry[]
      >;
      expect(historyResult.success).toBe(true);
      expect(Array.isArray(historyResult.data)).toBe(true);
      const createdInHistory = historyResult.data.find((f) => f.id === ftpId);
      expect(createdInHistory).toBeDefined();
      expect(createdInHistory?.value).toBe(265);
    });
  });

  describe('Cycling Profile Operations', () => {
    it('should upsert cycling profile and read it back', async () => {
      const userId = makeUserId('profile');
      const headers = buildJsonHeaders(userId);

      // Initial GET /profile should return null
      const initialGetResponse = await fetch(`${CYCLING_URL}/profile`, {
        headers,
      });
      expect(initialGetResponse.status).toBe(200);
      const initialGetResult =
        (await initialGetResponse.json()) as ApiResponse<CyclingProfile | null>;
      expect(initialGetResult.success).toBe(true);
      expect(initialGetResult.data).toBe(null);

      // PUT profile
      const putResponse = await fetch(`${CYCLING_URL}/profile`, {
        method: 'PUT',
        headers,
        body: JSON.stringify({
          weightKg: 74.5,
          maxHR: 190,
          restingHR: 52,
        }),
      });
      expect(putResponse.status).toBe(200);
      const putResult =
        (await putResponse.json()) as ApiResponse<CyclingProfile>;
      expect(putResult.success).toBe(true);
      expect(putResult.data.weightKg).toBe(74.5);
      expect(putResult.data.maxHR).toBe(190);
      expect(putResult.data.restingHR).toBe(52);
      expect(putResult.data.userId).toBe(userId);

      // GET profile and verify it persisted
      const getResponse = await fetch(`${CYCLING_URL}/profile`, {
        headers,
      });
      expect(getResponse.status).toBe(200);
      const getResult =
        (await getResponse.json()) as ApiResponse<CyclingProfile>;
      expect(getResult.success).toBe(true);
      expect(getResult.data.weightKg).toBe(74.5);
      expect(getResult.data.maxHR).toBe(190);
      expect(getResult.data.restingHR).toBe(52);
      expect(getResult.data.userId).toBe(userId);
    });
  });

  describe('Validation Failure Path', () => {
    it('should reject invalid FTP payload (negative value)', async () => {
      const userId = makeUserId('ftp-validation');
      const headers = buildJsonHeaders(userId);

      const response = await fetch(`${CYCLING_URL}/ftp`, {
        method: 'POST',
        headers,
        body: JSON.stringify({
          value: -10,
          date: '2026-02-21',
          source: 'test',
        }),
      });

      expect(response.status).toBe(400);
      const result = (await response.json()) as ApiError;
      expect(result.success).toBe(false);
      expect(result.error.code).toBe('VALIDATION_ERROR');
    });
  });
});
