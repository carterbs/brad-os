import '../__tests__/supertest-loopback.setup.js';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import request from 'supertest';
import { type ApiResponse } from '../__tests__/utils/index.js';

const mockHistoryService = vi.hoisted(() => ({
  getHealthHistoryStatus: vi.fn(),
  enrollHealthHistory: vi.fn(),
  commitHealthHistoryBatch: vi.fn(),
  listDailyMovement: vi.fn(),
  listWorkouts: vi.fn(),
  listMeasurements: vi.fn(),
  listOvernightVitals: vi.fn(),
  getLegacyActivitiesForRange: vi.fn(),
  disconnectHealthHistory: vi.fn(),
  deleteHealthHistoryData: vi.fn(),
}));

const mockVerifyToken = vi.hoisted(() => vi.fn());

vi.mock('../firebase.js', () => ({
  getFirestoreDb: vi.fn(),
  getCollectionName: vi.fn((name: string) => name),
}));

vi.mock('../middleware/app-check.js', () => ({
  requireAppCheck: (_req: unknown, _res: unknown, next: () => void): void =>
    next(),
}));

vi.mock('../services/firestore-recovery.service.js', () => ({
  upsertRecoverySnapshot: vi.fn(),
  upsertRecoveryBaseline: vi.fn(),
  addWeightEntry: vi.fn(),
  addWeightEntries: vi.fn(),
  getRecoverySnapshot: vi.fn(),
  getLatestRecoverySnapshot: vi.fn(),
  getRecoveryHistory: vi.fn(),
  getRecoveryBaseline: vi.fn(),
  getWeightHistory: vi.fn(),
  getLatestWeight: vi.fn(),
  addHRVEntries: vi.fn(),
  getHRVHistory: vi.fn(),
  addRHREntries: vi.fn(),
  getRHRHistory: vi.fn(),
  addSleepEntries: vi.fn(),
  getSleepHistory: vi.fn(),
}));

vi.mock('../services/firestore-health-history.service.js', () => mockHistoryService);

vi.mock('firebase-admin/auth', () => ({
  getAuth: () => ({ verifyIdToken: mockVerifyToken }),
}));

import { healthSyncApp } from './health-sync.js';

const VALID_SAMPLE_ID = '123e4567-e89b-42d3-a456-426614174000';
const ALLOWED_UID = 'owner-uid-123';

function batchBody(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    schemaVersion: 1,
    generation: 1,
    requestId: 'request-0001',
    sequence: 1,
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
    },
    ...overrides,
  };
}

describe('Health Sync history routes', () => {
  const originalEnv = { ...process.env };

  beforeEach(() => {
    vi.clearAllMocks();
    delete process.env['HEALTH_SYNC_LEGACY_OWNER_UID'];
    delete process.env['HEALTH_SYNC_LEGACY_OWNER_ID'];
    process.env['HEALTH_SYNC_ALLOWED_UID'] = ALLOWED_UID;
    mockVerifyToken.mockResolvedValue({ uid: ALLOWED_UID });
  });

  afterEach(() => {
    process.env = { ...originalEnv };
  });

  it('fails closed when owner provisioning is missing', async () => {
    delete process.env['HEALTH_SYNC_ALLOWED_UID'];
    const response = await request(healthSyncApp).get('/history/v1/status');
    expect(response.status).toBe(503);
    const body = response.body as ApiResponse;
    expect(body.error?.code).toBe('HEALTH_SYNC_NOT_CONFIGURED');
    expect(mockHistoryService.getHealthHistoryStatus).not.toHaveBeenCalled();
  });

  it('requires a bearer token and ignores x-user-id', async () => {
    const response = await request(healthSyncApp)
      .get('/history/v1/status')
      .set('x-user-id', 'spoofed-user');
    expect(response.status).toBe(401);
    const body = response.body as ApiResponse;
    expect(body.error?.code).toBe('AUTH_REQUIRED');
    expect(mockHistoryService.getHealthHistoryStatus).not.toHaveBeenCalled();
  });

  it('rejects an invalid token', async () => {
    mockVerifyToken.mockRejectedValue(new Error('bad token'));
    const response = await request(healthSyncApp)
      .get('/history/v1/status')
      .set('Authorization', 'Bearer not-valid');
    expect(response.status).toBe(401);
    expect((response.body as ApiResponse).error?.code).toBe('AUTH_INVALID');
  });

  it('rejects a verified account that is not the configured owner', async () => {
    mockVerifyToken.mockResolvedValue({ uid: 'someone-else' });
    const response = await request(healthSyncApp)
      .get('/history/v1/status')
      .set('Authorization', 'Bearer token');
    expect(response.status).toBe(403);
    expect((response.body as ApiResponse).error?.code).toBe('ACCOUNT_NOT_ALLOWED');
  });

  it('scopes reads and writes to the verified owner, not x-user-id', async () => {
    mockHistoryService.getHealthHistoryStatus.mockResolvedValue({
      schemaVersion: 1,
      configured: true,
      enrolled: true,
      enabled: true,
      generation: 2,
      reportingTimeZone: 'America/New_York',
      lastSuccessfulCommitAt: null,
      deletionPending: false,
      disconnectedAt: null,
      groups: {},
    });
    const response = await request(healthSyncApp)
      .get('/history/v1/status')
      .set('Authorization', 'Bearer token')
      .set('x-user-id', 'spoofed-user');
    expect(response.status).toBe(200);
    expect(mockHistoryService.getHealthHistoryStatus).toHaveBeenCalledWith(ALLOWED_UID);
  });

  it('enrolls with a validated reporting time zone', async () => {
    mockHistoryService.enrollHealthHistory.mockResolvedValue({
      generation: 1,
      reportingTimeZone: 'America/New_York',
      enabled: true,
      enrolledAt: '2026-03-09T04:00:00.000Z',
    });
    const response = await request(healthSyncApp)
      .post('/history/v1/enroll')
      .set('Authorization', 'Bearer token')
      .send({ reportingTimeZone: 'America/New_York' });
    expect(response.status).toBe(200);
    expect(mockHistoryService.enrollHealthHistory).toHaveBeenCalledWith(
      ALLOWED_UID,
      'America/New_York'
    );

    const invalid = await request(healthSyncApp)
      .post('/history/v1/enroll')
      .set('Authorization', 'Bearer token')
      .send({ reportingTimeZone: 'Mars/Olympus' });
    expect(invalid.status).toBe(400);
  });

  it('accepts a valid bounded batch', async () => {
    mockHistoryService.commitHealthHistoryBatch.mockResolvedValue({
      committed: true,
      replayed: false,
      requestId: 'request-0001',
      generation: 1,
      committedAt: '2026-03-09T04:00:00.000Z',
      written: 1,
      deleted: 0,
      group: null,
    });
    const response = await request(healthSyncApp)
      .post('/history/v1/batches')
      .set('Authorization', 'Bearer token')
      .send(batchBody());
    expect(response.status).toBe(200);
    expect(mockHistoryService.commitHealthHistoryBatch).toHaveBeenCalledWith(
      ALLOWED_UID,
      expect.objectContaining({ generation: 1, requestId: 'request-0001' })
    );
  });

  it('rejects impossible dates, non-UUIDs, wrong value units, and oversized batches', async () => {
    const impossibleDate = await request(healthSyncApp)
      .post('/history/v1/batches')
      .set('Authorization', 'Bearer token')
      .send(
        batchBody({
          writes: {
            dailyMovement: [
              {
                date: '2026-02-30',
                reportingTimeZone: 'America/New_York',
                steps: 1,
                walkingMinutes: 0,
                coverage: 'full',
                reducerVersion: 'v1',
                computedAt: '2026-03-09T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(impossibleDate.status).toBe(400);

    const badUuid = await request(healthSyncApp)
      .post('/history/v1/batches')
      .set('Authorization', 'Bearer token')
      .send(
        batchBody({
          writes: {
            workouts: [
              {
                sampleId: 'not-a-uuid',
                activityType: 'walking',
                startAt: '2026-03-08T12:00:00.000Z',
                endAt: '2026-03-08T12:30:00.000Z',
                durationSeconds: 1800,
                distanceMeters: 2500,
                environment: 'outdoor',
                sourceBundle: null,
                sourceName: null,
                externalId: null,
                canonicalMatch: null,
                reducerVersion: 'v1',
                computedAt: '2026-03-09T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(badUuid.status).toBe(400);

    const wrongUnits = await request(healthSyncApp)
      .post('/history/v1/batches')
      .set('Authorization', 'Bearer token')
      .send(
        batchBody({
          writes: {
            measurements: [
              {
                recordType: 'bodyFatPercentage',
                sampleId: VALID_SAMPLE_ID,
                startAt: '2026-03-08T12:00:00.000Z',
                endAt: '2026-03-08T12:00:00.000Z',
                sourceName: 'Scale',
                sourceBundle: null,
                fatPercentagePoints: null,
                leanMassKg: 55,
                vo2MaxMlKgMin: null,
                heartRateRecoveryBpm: null,
                context: null,
                computedAt: '2026-03-09T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(wrongUnits.status).toBe(400);

    const tooMany = await request(healthSyncApp)
      .post('/history/v1/batches')
      .set('Authorization', 'Bearer token')
      .send(
        batchBody({
          writes: {
            dailyMovement: Array.from({ length: 201 }, (_, index) => ({
              date: '2026-03-08',
              reportingTimeZone: 'America/New_York',
              steps: index,
              walkingMinutes: 0,
              coverage: 'full',
              reducerVersion: 'v1',
              computedAt: '2026-03-09T04:00:00.000Z',
            })),
          },
        })
      );
    expect(tooMany.status).toBe(400);
    expect(mockHistoryService.commitHealthHistoryBatch).not.toHaveBeenCalled();
  });

  it('accepts Unicode, apostrophes, and typographic punctuation in source labels', async () => {
    mockHistoryService.commitHealthHistoryBatch.mockResolvedValue({
      committed: true,
      replayed: false,
      requestId: 'request-0001',
      generation: 1,
      committedAt: '2026-03-09T04:00:00.000Z',
      written: 1,
      deleted: 0,
      group: null,
    });
    const response = await request(healthSyncApp)
      .post('/history/v1/batches')
      .set('Authorization', 'Bearer token')
      .send(
        batchBody({
          writes: {
            workouts: [
              {
                sampleId: VALID_SAMPLE_ID.toUpperCase(),
                activityType: 'walking',
                startAt: '2026-03-08T12:00:00.000Z',
                endAt: '2026-03-08T12:30:00.000Z',
                durationSeconds: 1800,
                distanceMeters: 2500,
                environment: 'outdoor',
                sourceBundle: 'com.apple.health',
                sourceName: "José’s Apple Watch — Oura Ring’s ⌚️",
                externalId: null,
                canonicalMatch: null,
                reducerVersion: 'v1',
                computedAt: '2026-03-09T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(response.status).toBe(200);
    expect(mockHistoryService.commitHealthHistoryBatch).toHaveBeenCalledWith(
      ALLOWED_UID,
      expect.objectContaining({
        writes: expect.objectContaining({
          workouts: [
            expect.objectContaining({ sampleId: VALID_SAMPLE_ID }),
          ],
        }),
      })
    );
  });

  it('rejects impossible ISO timestamps, invalid intervals, and missing sequence', async () => {
    const badInstants = [
      '2026-02-30T12:00:00.000Z',
      '2026-03-08T24:00:00.000Z',
      '2026-03-08T12:60:00.000Z',
      '2026-03-08T12:00:00+25:00',
      '2026-03-08T12:00:00+14:01',
      '2025-02-29T12:00:00.000Z',
    ];
    for (const instant of badInstants) {
      const response = await request(healthSyncApp)
        .post('/history/v1/batches')
        .set('Authorization', 'Bearer token')
        .send(
          batchBody({
            writes: {
              dailyMovement: [
                {
                  date: '2026-03-08',
                  reportingTimeZone: 'America/New_York',
                  steps: 1,
                  walkingMinutes: 0,
                  coverage: 'full',
                  reducerVersion: 'v1',
                  computedAt: instant,
                },
              ],
            },
          })
        );
      expect(response.status).toBe(400);
    }

    const missingSequence = batchBody();
    delete missingSequence['sequence'];
    const seqResponse = await request(healthSyncApp)
      .post('/history/v1/batches')
      .set('Authorization', 'Bearer token')
      .send(missingSequence);
    expect(seqResponse.status).toBe(400);

    const longWorkout = await request(healthSyncApp)
      .post('/history/v1/batches')
      .set('Authorization', 'Bearer token')
      .send(
        batchBody({
          writes: {
            workouts: [
              {
                sampleId: VALID_SAMPLE_ID,
                activityType: 'walking',
                startAt: '2026-03-01T12:00:00.000Z',
                endAt: '2026-03-09T13:00:00.000Z',
                durationSeconds: 600,
                distanceMeters: null,
                environment: 'outdoor',
                sourceBundle: null,
                sourceName: null,
                externalId: null,
                canonicalMatch: null,
                reducerVersion: 'v1',
                computedAt: '2026-03-09T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(longWorkout.status).toBe(400);

    const impossibleDay = await request(healthSyncApp)
      .post('/history/v1/batches')
      .set('Authorization', 'Bearer token')
      .send(
        batchBody({
          writes: {
            dailyMovement: [
              {
                date: '2025-02-29',
                reportingTimeZone: 'America/New_York',
                steps: 1,
                walkingMinutes: 0,
                coverage: 'full',
                reducerVersion: 'v1',
                computedAt: '2026-03-09T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(impossibleDay.status).toBe(400);
    expect(mockHistoryService.commitHealthHistoryBatch).not.toHaveBeenCalled();
  });

  it('rejects oversized request bodies with 413', async () => {
    const response = await request(healthSyncApp)
      .post('/history/v1/batches')
      .set('Authorization', 'Bearer token')
      .send({ padding: 'x'.repeat(300 * 1024) });
    expect(response.status).toBe(413);
  });

  it('accepts an explicit server-side legacy owner mapping only', async () => {
    process.env['HEALTH_SYNC_LEGACY_OWNER_UID'] = 'someone-else';
    mockHistoryService.getLegacyActivitiesForRange.mockResolvedValue([]);
    await request(healthSyncApp)
      .get('/history/v1/legacy-activities?start=2026-03-01&end=2026-03-08')
      .set('Authorization', 'Bearer token');
    expect(mockHistoryService.getLegacyActivitiesForRange).toHaveBeenCalledWith(
      null,
      '2026-03-01',
      '2026-03-08'
    );

    mockHistoryService.getLegacyActivitiesForRange.mockClear();
    process.env['HEALTH_SYNC_LEGACY_OWNER_UID'] = ALLOWED_UID;
    process.env['HEALTH_SYNC_LEGACY_OWNER_ID'] = 'default-user';
    await request(healthSyncApp)
      .get('/history/v1/legacy-activities?start=2026-03-01&end=2026-03-08')
      .set('Authorization', 'Bearer token');
    expect(mockHistoryService.getLegacyActivitiesForRange).toHaveBeenCalledWith(
      'default-user',
      '2026-03-01',
      '2026-03-08'
    );
  });

  it('routes paginated reads, disconnect, and delete with validated bodies', async () => {
    mockHistoryService.listDailyMovement.mockResolvedValue({ items: [], nextCursor: null });
    mockHistoryService.listWorkouts.mockResolvedValue({ items: [], nextCursor: null });
    mockHistoryService.listMeasurements.mockResolvedValue({ items: [], nextCursor: null });
    mockHistoryService.listOvernightVitals.mockResolvedValue({ items: [], nextCursor: null });
    mockHistoryService.disconnectHealthHistory.mockResolvedValue({
      schemaVersion: 1,
      configured: true,
      enrolled: true,
      enabled: false,
      generation: 2,
      reportingTimeZone: 'America/New_York',
      lastSuccessfulCommitAt: null,
      deletionPending: false,
      disconnectedAt: '2026-03-09T04:00:00.000Z',
      groups: {},
    });
    mockHistoryService.deleteHealthHistoryData.mockResolvedValue({
      deleted: 2,
      deletionPending: false,
      status: {
        schemaVersion: 1,
        configured: true,
        enrolled: true,
        enabled: false,
        generation: 3,
        reportingTimeZone: 'America/New_York',
        lastSuccessfulCommitAt: null,
        deletionPending: false,
        disconnectedAt: '2026-03-09T04:00:00.000Z',
        groups: {},
      },
    });

    const auth = { Authorization: 'Bearer token' };
    expect(
      (
        await request(healthSyncApp)
          .get('/history/v1/daily-movement?start=2026-03-01&end=2026-03-08&limit=50')
          .set(auth)
      ).status
    ).toBe(200);
    expect(
      (await request(healthSyncApp).get('/history/v1/workouts').set(auth)).status
    ).toBe(200);
    expect(
      (
        await request(healthSyncApp)
          .get(
            `/history/v1/measurements?recordType=bodyFatPercentage&start=2026-03-01T00:00:00.000Z&limit=10`
          )
          .set(auth)
      ).status
    ).toBe(200);
    expect(
      (await request(healthSyncApp).get('/history/v1/overnight-vitals').set(auth)).status
    ).toBe(200);
    expect(
      (
        await request(healthSyncApp)
          .post('/history/v1/disconnect')
          .set(auth)
          .send({ generation: 1 })
      ).status
    ).toBe(200);
    expect(mockHistoryService.disconnectHealthHistory).toHaveBeenCalledWith(ALLOWED_UID, 1);
    expect(
      (
        await request(healthSyncApp)
          .delete('/history/v1/data')
          .set(auth)
          .send({ generation: 2 })
      ).status
    ).toBe(200);
    expect(mockHistoryService.deleteHealthHistoryData).toHaveBeenCalledWith(ALLOWED_UID, 2);
  });
});
