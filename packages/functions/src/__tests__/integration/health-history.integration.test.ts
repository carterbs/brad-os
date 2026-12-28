/**
 * Apple Health history integration tests.
 *
 * Exercises the genuinely mounted Express API routes against the disposable
 * Firestore emulator started by `npm run test:integration:emulator`.
 * Firebase ID token verification is mocked; all persistence is real.
 */

import '../supertest-loopback.setup.js';
import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import request from 'supertest';
import type express from 'express';
import { type ApiResponse } from '../utils/index.js';

const tokenToUid = new Map<string, string>();

vi.mock('firebase-admin/auth', () => ({
  getAuth: () => ({
    verifyIdToken: async (token: string) => {
      const uid = tokenToUid.get(token);
      if (uid === undefined) {
        throw new Error('invalid token');
      }
      return { uid };
    },
  }),
}));

const SAMPLE_A = '123e4567-e89b-42d3-a456-426614174000';
const SAMPLE_B = '123e4567-e89b-42d3-a456-426614174001';

function batchBody(
  generation: number,
  requestId: string,
  overrides: Record<string, unknown> = {}
): Record<string, unknown> {
  return {
    schemaVersion: 1,
    generation,
    requestId,
    reportingTimeZone: 'America/New_York',
    writes: {
      dailyMovement: [
        {
          date: '2026-03-08',
          reportingTimeZone: 'America/New_York',
          steps: 8123,
          walkingMinutes: 32.5,
          coverage: 'full',
          reducerVersion: 'v1',
          computedAt: '2026-03-09T04:00:00.000Z',
        },
      ],
      workouts: [
        {
          sampleId: SAMPLE_A,
          activityType: 'walking',
          startAt: '2026-03-08T12:00:00.000Z',
          endAt: '2026-03-08T12:30:00.000Z',
          durationSeconds: 1800,
          distanceMeters: 2500,
          environment: 'outdoor',
          sourceBundle: 'com.apple.Health',
          sourceName: 'Apple Watch',
          externalId: null,
          canonicalMatch: null,
          reducerVersion: 'v1',
          computedAt: '2026-03-09T04:00:00.000Z',
        },
      ],
      measurements: [
        {
          recordType: 'bodyFatPercentage',
          sampleId: SAMPLE_B,
          startAt: '2026-03-08T07:00:00.000Z',
          endAt: '2026-03-08T07:00:00.000Z',
          sourceName: 'Scale',
          sourceBundle: null,
          fatPercentagePoints: 18.5,
          leanMassKg: null,
          vo2MaxMlKgMin: null,
          heartRateRecoveryBpm: null,
          context: { derived: false },
          computedAt: '2026-03-09T04:00:00.000Z',
        },
      ],
      overnightVitals: [
        {
          wakeDate: '2026-03-08',
          reportingTimeZone: 'America/New_York',
          sleepStartAt: '2026-03-08T03:00:00.000Z',
          sleepEndAt: '2026-03-08T11:00:00.000Z',
          respiratoryRateMedianBreathsPerMin: 14.5,
          respiratoryRateSampleCount: 30,
          wristTemperatureCelsius: 35.8,
          sourceName: 'Apple Watch',
          sourceBundle: 'com.apple.health',
          wristTemperatureDeviceRevision: null,
          reducerVersion: 'v1',
          computedAt: '2026-03-09T04:00:00.000Z',
        },
      ],
    },
    ...overrides,
  };
}

describe('Apple Health history API (Integration)', () => {
  let app: express.Application;
  let ownerUid: string;
  let otherUid: string;
  let ownerToken: string;
  let otherToken: string;
  const originalEnv: Record<string, string | undefined> = {};

  beforeAll(async () => {
    for (const name of [
      'HEALTH_SYNC_ALLOWED_UID',
      'HEALTH_SYNC_LEGACY_OWNER_UID',
      'HEALTH_SYNC_LEGACY_OWNER_ID',
      'BRAD_LOCAL_DEV_ONLY',
      'APP_CHECK_BYPASS',
    ]) {
      originalEnv[name] = process.env[name];
    }
    const suffix = `${Date.now()}-${Math.floor(Math.random() * 100000)}`;
    ownerUid = `history-owner-${suffix}`;
    otherUid = `history-other-${suffix}`;
    ownerToken = `owner-token-${suffix}`;
    otherToken = `other-token-${suffix}`;
    tokenToUid.set(ownerToken, ownerUid);
    tokenToUid.set(otherToken, otherUid);

    process.env['NODE_ENV'] = 'test';
    process.env['BRAD_LOCAL_DEV_ONLY'] = 'true';
    process.env['APP_CHECK_BYPASS'] = 'true';
    process.env['HEALTH_SYNC_ALLOWED_UID'] = ownerUid;
    process.env['HEALTH_SYNC_LEGACY_OWNER_UID'] = ownerUid;
    process.env['HEALTH_SYNC_LEGACY_OWNER_ID'] = 'default-user';
    delete process.env['HEALTH_SYNC_TEST_AUTH_TOKEN'];

    const { createCloudRunApp } = await import('../../cloud-run-app.js');
    app = createCloudRunApp({ developmentOnly: true });
  });

  afterAll(() => {
    for (const [name, value] of Object.entries(originalEnv)) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
  });

  beforeEach(() => {
    process.env['HEALTH_SYNC_ALLOWED_UID'] = ownerUid;
    process.env['HEALTH_SYNC_LEGACY_OWNER_UID'] = ownerUid;
  });

  const ownerAuth = (): Record<string, string> => ({
    Authorization: `Bearer ${ownerToken}`,
  });

  async function enroll(): Promise<number> {
    const response = await request(app)
      .post('/api/dev/health-sync/history/v1/enroll')
      .set(ownerAuth())
      .send({ reportingTimeZone: 'America/New_York' });
    expect(response.status).toBe(200);
    return (response.body as ApiResponse<{ generation: number }>).data!.generation;
  }

  it('rejects missing, invalid, and wrong identities and ignores x-user-id', async () => {
    const missing = await request(app)
      .get('/api/dev/health-sync/history/v1/status')
      .set('x-user-id', otherUid);
    expect(missing.status).toBe(401);

    const invalid = await request(app)
      .get('/api/dev/health-sync/history/v1/status')
      .set('Authorization', 'Bearer unknown-token');
    expect(invalid.status).toBe(401);

    const wrong = await request(app)
      .get('/api/dev/health-sync/history/v1/status')
      .set('Authorization', `Bearer ${otherToken}`)
      .set('x-user-id', ownerUid);
    expect(wrong.status).toBe(403);

    const missingConfig = process.env['HEALTH_SYNC_ALLOWED_UID'];
    delete process.env['HEALTH_SYNC_ALLOWED_UID'];
    const disabled = await request(app)
      .get('/api/dev/health-sync/history/v1/status')
      .set(ownerAuth());
    expect(disabled.status).toBe(503);
    expect((disabled.body as ApiResponse).error?.code).toBe('HEALTH_SYNC_NOT_CONFIGURED');
    process.env['HEALTH_SYNC_ALLOWED_UID'] = missingConfig;
  });

  it('enrolls, writes, replays, corrects, paginates, deletes, and re-enrolls', async () => {
    const generation = await enroll();
    expect(generation).toBeGreaterThanOrEqual(1);

    // Stale generation is rejected.
    const stale = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .set(ownerAuth())
      .send(batchBody(generation + 99, 'stale-request-1'));
    expect(stale.status).toBe(409);
    expect((stale.body as ApiResponse).error?.code).toBe('STALE_GENERATION');

    // Valid batch with progress.
    const first = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .set(ownerAuth())
      .send(
        batchBody(generation, 'request-0001', {
          progress: {
            group: 'dailyMovement',
            availability: 'full',
            coverageStart: '2026-03-01',
            coverageEnd: '2026-03-08',
            reducerVersion: 'v1',
            progress: 'window:2026-03',
          },
        })
      );
    expect(first.status).toBe(200);
    const firstData = (first.body as ApiResponse<{
      written: number;
      deleted: number;
      replayed: boolean;
      committedAt: string;
      group: { lastSuccessfulCommitAt: string; availability: string };
    }>).data!;
    expect(firstData.written).toBe(4);
    expect(firstData.replayed).toBe(false);
    expect(firstData.group.availability).toBe('full');

    // Duplicate replay does not double-apply or change committed counts.
    const replay = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .set(ownerAuth())
      .send(batchBody(generation, 'request-0001'));
    expect(replay.status).toBe(200);
    const replayData = (replay.body as ApiResponse<{
      replayed: boolean;
      committedAt: string;
      written: number;
    }>).data!;
    expect(replayData.replayed).toBe(true);
    expect(replayData.committedAt).toBe(firstData.committedAt);

    // Status reports committed progress.
    const statusResponse = await request(app)
      .get('/api/dev/health-sync/history/v1/status')
      .set(ownerAuth());
    expect(statusResponse.status).toBe(200);
    const status = (statusResponse.body as ApiResponse<{
      enrolled: boolean;
      generation: number;
      groups: { dailyMovement?: { coverageStart: string; availability: string } };
    }>).data!;
    expect(status.enrolled).toBe(true);
    expect(status.generation).toBe(generation);
    expect(status.groups.dailyMovement?.coverageStart).toBe('2026-03-01');

    // Corrected upsert overwrites the observation.
    const correction = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .set(ownerAuth())
      .send(
        batchBody(generation, 'request-0002', {
          writes: {
            measurements: [
              {
                recordType: 'bodyFatPercentage',
                sampleId: SAMPLE_B,
                startAt: '2026-03-08T07:00:00.000Z',
                endAt: '2026-03-08T07:00:00.000Z',
                sourceName: 'Scale',
                sourceBundle: null,
                fatPercentagePoints: 17.9,
                leanMassKg: null,
                vo2MaxMlKgMin: null,
                heartRateRecoveryBpm: null,
                context: { derived: false },
                computedAt: '2026-03-09T05:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(correction.status).toBe(200);
    const measurements = await request(app)
      .get(
        '/api/dev/health-sync/history/v1/measurements?recordType=bodyFatPercentage&limit=10'
      )
      .set(ownerAuth());
    expect(measurements.status).toBe(200);
    const measurementItems = (measurements.body as ApiResponse<{
      items: Array<{ fatPercentagePoints: number }>;
    }>).data!.items;
    expect(measurementItems).toHaveLength(1);
    expect(measurementItems[0]?.fatPercentagePoints).toBe(17.9);

    // Stable pagination across three movement days.
    await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .set(ownerAuth())
      .send(
        batchBody(generation, 'request-0003', {
          writes: {
            dailyMovement: ['2026-03-09', '2026-03-10'].map((date) => ({
              date,
              reportingTimeZone: 'America/New_York',
              steps: 5000,
              walkingMinutes: 10,
              coverage: 'full',
              reducerVersion: 'v1',
              computedAt: '2026-03-11T04:00:00.000Z',
            })),
          },
        })
      );
    const page1 = await request(app)
      .get('/api/dev/health-sync/history/v1/daily-movement?start=2026-03-08&end=2026-03-10&limit=2')
      .set(ownerAuth());
    const page1Data = (page1.body as ApiResponse<{
      items: Array<{ date: string }>;
      nextCursor: string | null;
    }>).data!;
    expect(page1Data.items.map((item) => item.date)).toEqual(['2026-03-08', '2026-03-09']);
    expect(page1Data.nextCursor).toBe('2026-03-09');
    const page2 = await request(app)
      .get(
        `/api/dev/health-sync/history/v1/daily-movement?start=2026-03-08&end=2026-03-10&limit=2&cursor=${page1Data.nextCursor}`
      )
      .set(ownerAuth());
    const page2Data = (page2.body as ApiResponse<{ items: Array<{ date: string }> }>).data!;
    expect(page2Data.items.map((item) => item.date)).toEqual(['2026-03-10']);

    // Confirmed deletion removes only named records.
    const deleted = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .set(ownerAuth())
      .send(
        batchBody(generation, 'request-0004', {
          writes: undefined,
          deletes: {
            workouts: [SAMPLE_A],
            measurements: [{ recordType: 'bodyFatPercentage', sampleId: SAMPLE_B }],
          },
        })
      );
    expect(deleted.status).toBe(200);
    const workoutsAfter = await request(app)
      .get('/api/dev/health-sync/history/v1/workouts')
      .set(ownerAuth());
    expect((workoutsAfter.body as ApiResponse<{ items: unknown[] }>).data!.items).toHaveLength(0);
    const vitals = await request(app)
      .get('/api/dev/health-sync/history/v1/overnight-vitals')
      .set(ownerAuth());
    expect((vitals.body as ApiResponse<{ items: unknown[] }>).data!.items).toHaveLength(1);

    // Re-enrollment increments generation and invalidates previous writer.
    const reenrolled = await request(app)
      .post('/api/dev/health-sync/history/v1/enroll')
      .set(ownerAuth())
      .send({ reportingTimeZone: 'America/New_York' });
    const newGeneration = (reenrolled.body as ApiResponse<{ generation: number }>).data!.generation;
    expect(newGeneration).toBe(generation + 1);
    const oldWriter = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .set(ownerAuth())
      .send(batchBody(generation, 'request-0005'));
    expect(oldWriter.status).toBe(409);

    // Disconnect invalidates writes, preserves data, and increments generation.
    const disconnected = await request(app)
      .post('/api/dev/health-sync/history/v1/disconnect')
      .set(ownerAuth())
      .send({ generation: newGeneration });
    expect(disconnected.status).toBe(200);
    const disconnectGeneration = (disconnected.body as ApiResponse<{ generation: number }>).data!.generation;
    expect(disconnectGeneration).toBe(newGeneration + 1);
    const postDisconnectWrite = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .set(ownerAuth())
      .send(batchBody(newGeneration, 'request-0006'));
    expect(postDisconnectWrite.status).toBe(409);
    const stillReadable = await request(app)
      .get('/api/dev/health-sync/history/v1/overnight-vitals')
      .set(ownerAuth());
    expect((stillReadable.body as ApiResponse<{ items: unknown[] }>).data!.items).toHaveLength(1);

    // Deletion increments generation and clears imported collections.
    const deletedData = await request(app)
      .delete('/api/dev/health-sync/history/v1/data')
      .set(ownerAuth())
      .send({ generation: disconnectGeneration });
    expect(deletedData.status).toBe(200);
    const deleteResult = (deletedData.body as ApiResponse<{
      deleted: number;
      deletionPending: boolean;
      status: { generation: number };
    }>).data!;
    expect(deleteResult.deletionPending).toBe(false);
    expect(deleteResult.deleted).toBeGreaterThanOrEqual(4);
    const afterDelete = await request(app)
      .get('/api/dev/health-sync/history/v1/daily-movement')
      .set(ownerAuth());
    expect((afterDelete.body as ApiResponse<{ items: unknown[] }>).data!.items).toHaveLength(0);
  });

  it('keeps separate verified owners isolated', async () => {
    const ownerGeneration = await enroll();
    await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .set(ownerAuth())
      .send(batchBody(ownerGeneration, 'owner-only-0001'));

    process.env['HEALTH_SYNC_ALLOWED_UID'] = otherUid;
    const otherStatus = await request(app)
      .get('/api/dev/health-sync/history/v1/status')
      .set('Authorization', `Bearer ${otherToken}`);
    expect(otherStatus.status).toBe(200);
    expect((otherStatus.body as ApiResponse<{ enrolled: boolean }>).data!.enrolled).toBe(false);

    const otherRead = await request(app)
      .get('/api/dev/health-sync/history/v1/daily-movement')
      .set('Authorization', `Bearer ${otherToken}`)
      .set('x-user-id', ownerUid);
    expect(otherRead.status).toBe(200);
    expect((otherRead.body as ApiResponse<{ items: unknown[] }>).data!.items).toHaveLength(0);

    const crossWrite = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .set('Authorization', `Bearer ${ownerToken}`)
      .send(batchBody(ownerGeneration, 'cross-owner-0001'));
    expect(crossWrite.status).toBe(403);
  });

  it('authorizes legacy owner lookups through explicit mapping only', async () => {
    const { getFirestoreDb } = await import('../../firebase.js');
    const db = getFirestoreDb();
    const legacyUser = db.collection('dev_users').doc('default-user');
    await legacyUser.collection('workouts').doc('legacy-workout-1').set({
      status: 'completed',
      scheduled_date: '2026-03-02',
      completed_at: '2026-03-02T18:00:00.000Z',
      plan_day_snapshot: { name: 'Push Day' },
    });
    await legacyUser.collection('cyclingActivities').doc('legacy-ride-1').set({
      date: '2026-03-03T12:00:00.000Z',
      durationMinutes: 45,
      distanceMeters: 30000,
      stravaId: 555,
      type: 'threshold',
      sourceIdentities: { strava: '555' },
    });

    const mapped = await request(app)
      .get(
        '/api/dev/health-sync/history/v1/legacy-activities?start=2026-03-01&end=2026-03-07'
      )
      .set(ownerAuth());
    expect(mapped.status).toBe(200);
    const mappedData = (mapped.body as ApiResponse<{
      legacyOwnerConfigured: boolean;
      activities: Array<{ kind: string; provider: string; name: string }>;
    }>).data!;
    expect(mappedData.legacyOwnerConfigured).toBe(true);
    expect(mappedData.activities.map((item) => item.kind).sort()).toEqual(['lift', 'ride']);
    expect(mappedData.activities.find((item) => item.kind === 'lift')?.provider).toBe('brados');

    process.env['HEALTH_SYNC_LEGACY_OWNER_UID'] = otherUid;
    const unmapped = await request(app)
      .get(
        '/api/dev/health-sync/history/v1/legacy-activities?start=2026-03-01&end=2026-03-07'
      )
      .set(ownerAuth());
    const unmappedData = (unmapped.body as ApiResponse<{
      legacyOwnerConfigured: boolean;
      activities: unknown[];
    }>).data!;
    expect(unmappedData.legacyOwnerConfigured).toBe(false);
    expect(unmappedData.activities).toHaveLength(0);
  });

  it('keeps legacy health sync endpoints working', async () => {
    const response = await request(app)
      .post('/api/dev/health-sync/weight/bulk')
      .set('x-user-id', 'default-user')
      .send({ weights: [{ weightLbs: 180, date: '2026-03-08' }] });
    expect(response.status).toBe(200);
    expect((response.body as ApiResponse<{ added: number }>).data!.added).toBe(1);
  });
});
