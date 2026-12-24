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

import { describe, it, expect, beforeAll } from 'vitest';
import { type ApiResponse } from '../utils/index.js';
import { HEALTH_URL, integrationApiUrl } from './api-config.js';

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
