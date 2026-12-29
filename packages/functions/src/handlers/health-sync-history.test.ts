import '../__tests__/supertest-loopback.setup.js';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import request from 'supertest';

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

import { healthSyncApp } from './health-sync.js';

const VALID_SAMPLE_ID = '123e4567-e89b-42d3-a456-426614174000';
const SINGLE_OWNER_ID = 'default-user';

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
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('uses the fixed single owner and ignores caller-supplied owner hints', async () => {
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
      .get('/history/v1/status?owner=spoofed-user&userId=spoofed-user')
      .set('x-user-id', 'spoofed-user');
    expect(response.status).toBe(200);
    expect(mockHistoryService.getHealthHistoryStatus).toHaveBeenCalledWith(SINGLE_OWNER_ID);
  });

  it('rejects caller-supplied owner fields in strict request bodies', async () => {
    const response = await request(healthSyncApp)
      .post('/history/v1/batches')
      .send(batchBody({ owner: 'spoofed-user' }));
    expect(response.status).toBe(400);
    expect(mockHistoryService.commitHealthHistoryBatch).not.toHaveBeenCalled();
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
      .send({ reportingTimeZone: 'America/New_York' });
    expect(response.status).toBe(200);
    expect(mockHistoryService.enrollHealthHistory).toHaveBeenCalledWith(
      SINGLE_OWNER_ID,
      'America/New_York'
    );

    const invalid = await request(healthSyncApp)
      .post('/history/v1/enroll')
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
      .send(batchBody());
    expect(response.status).toBe(200);
    expect(mockHistoryService.commitHealthHistoryBatch).toHaveBeenCalledWith(
      SINGLE_OWNER_ID,
      expect.objectContaining({ generation: 1, requestId: 'request-0001' })
    );
  });

  it('normalizes nullable fields omitted by the iPhone batch encoder', async () => {
    const reportingTimeZone = 'America/New_York';
    const date = '2026-03-08';
    const record = { reducerVersion: 'v1', computedAt: '2026-03-09T04:00:00.000Z' };
    const startAt = '2026-03-08T12:00:00.000Z';
    const writes = {
      dailyMovement: [
        { ...record, date, reportingTimeZone, steps: 8123, coverage: 'partial' },
      ],
      workouts: [
        {
          ...record, sampleId: VALID_SAMPLE_ID, activityType: 'strength',
          startAt, endAt: '2026-03-08T12:30:00.000Z', durationSeconds: 1800,
          environment: 'indoor',
        },
      ],
      measurements: [
        {
          computedAt: record.computedAt, sampleId: VALID_SAMPLE_ID, startAt,
          endAt: startAt, recordType: 'vo2Max', vo2MaxMlKgMin: 42,
        },
      ],
      overnightVitals: [
        { ...record, wakeDate: date, reportingTimeZone, wristTemperatureCelsius: 35 },
      ],
    };
    const response = await request(healthSyncApp)
      .post('/history/v1/batches')
      .send(batchBody({ writes, progress: { group: 'dailyMovement', availability: 'partial' } }));

    expect(response.status).toBe(200);
    expect(mockHistoryService.commitHealthHistoryBatch).toHaveBeenCalledWith(
      SINGLE_OWNER_ID,
      expect.objectContaining({
        progress: {
          group: 'dailyMovement', availability: 'partial',
          coverageStart: null, coverageEnd: null, reducerVersion: null, progress: null,
        },
        writes: {
          dailyMovement: [{ ...writes.dailyMovement[0], walkingMinutes: null }],
          workouts: [{
            ...writes.workouts[0], distanceMeters: null, sourceName: null,
            sourceBundle: null, externalId: null, canonicalMatch: null,
          }],
          measurements: [{
            ...writes.measurements[0], sourceName: null, sourceBundle: null,
            fatPercentagePoints: null, leanMassKg: null, heartRateRecoveryBpm: null, context: null,
          }],
          overnightVitals: [{
            ...writes.overnightVitals[0], sleepStartAt: null, sleepEndAt: null,
            respiratoryRateMedianBreathsPerMin: null, respiratoryRateSampleCount: null,
            sourceName: null, sourceBundle: null, wristTemperatureDeviceRevision: null,
          }],
        },
      })
    );
  });

  it.each([
    ['watch9,1', 200],
    ['Watch9,1', 200],
    ['legacy-revision', 200],
    ['other9,1', 400],
    ['watch9,1\n', 400],
  ])('validates wrist temperature device revision %j', async (deviceRevision, status) => {
    const overnightVitals = [{
      wakeDate: '2026-03-08',
      reportingTimeZone: 'America/New_York',
      wristTemperatureCelsius: 35,
      wristTemperatureDeviceRevision: deviceRevision,
      reducerVersion: 'v1',
      computedAt: '2026-03-09T04:00:00.000Z',
    }];
    const response = await request(healthSyncApp)
      .post('/history/v1/batches')
      .send(batchBody({ writes: { overnightVitals } }));

    expect(response.status).toBe(status);
    if (status === 200) {
      expect(mockHistoryService.commitHealthHistoryBatch).toHaveBeenCalledWith(
        SINGLE_OWNER_ID,
        expect.objectContaining({
          writes: { overnightVitals: [expect.objectContaining(overnightVitals[0])] },
        })
      );
    } else {
      expect(mockHistoryService.commitHealthHistoryBatch).not.toHaveBeenCalled();
    }
  });

  it('rejects impossible dates, non-UUIDs, wrong value units, and oversized batches', async () => {
    const impossibleDate = await request(healthSyncApp)
      .post('/history/v1/batches')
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
      SINGLE_OWNER_ID,
      expect.objectContaining({
        writes: expect.objectContaining({
          workouts: [
            expect.objectContaining({ sampleId: VALID_SAMPLE_ID }),
          ],
        }),
      })
    );
  });

  it.each([
    { endAt: '2026-03-01T12:15:00.000Z', durationSeconds: 1800 },
    { endAt: '2026-03-09T13:00:00.000Z', durationSeconds: 600 },
  ])('preserves HealthKit timing fields independently for $endAt', async ({ endAt, durationSeconds }) => {
    const workout = {
      sampleId: VALID_SAMPLE_ID,
      activityType: 'cycling',
      startAt: '2026-03-01T12:00:00.000Z',
      endAt,
      durationSeconds,
      environment: 'outdoor',
      reducerVersion: 'v1',
      computedAt: '2026-03-10T04:00:00.000Z',
    };
    const response = await request(healthSyncApp)
      .post('/history/v1/batches')
      .send(batchBody({ writes: { workouts: [workout] } }));

    expect(response.status).toBe(200);
    expect(mockHistoryService.commitHealthHistoryBatch).toHaveBeenCalledWith(
      SINGLE_OWNER_ID,
      expect.objectContaining({
        writes: { workouts: [expect.objectContaining(workout)] },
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
      .send(missingSequence);
    expect(seqResponse.status).toBe(400);

    const reversedWorkout = await request(healthSyncApp)
      .post('/history/v1/batches')
      .send(
        batchBody({
          writes: {
            workouts: [
              {
                sampleId: VALID_SAMPLE_ID,
                activityType: 'walking',
                startAt: '2026-03-01T12:00:00.000Z',
                endAt: '2026-03-01T11:00:00.000Z',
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
    expect(reversedWorkout.status).toBe(400);
    expect(reversedWorkout.body.error.details).toEqual([
      expect.objectContaining({ path: ['writes', 'workouts', 0, 'endAt'] }),
    ]);

    const impossibleDay = await request(healthSyncApp)
      .post('/history/v1/batches')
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
      .send({ padding: 'x'.repeat(300 * 1024) });
    expect(response.status).toBe(413);
  });

  it('looks up legacy lifts and rides with the fixed single owner only', async () => {
    mockHistoryService.getLegacyActivitiesForRange.mockResolvedValue([]);
    const response = await request(healthSyncApp)
      .get(
        '/history/v1/legacy-activities?start=2026-03-01&end=2026-03-08&owner=spoofed-user&legacyOwnerId=spoofed-user'
      )
      .set('x-user-id', 'spoofed-user')
      .set('Authorization', 'Bearer unrelated-token');
    expect(response.status).toBe(200);
    expect(mockHistoryService.getLegacyActivitiesForRange).toHaveBeenCalledWith(
      SINGLE_OWNER_ID,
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

    expect(
      (
        await request(healthSyncApp)
          .get('/history/v1/daily-movement?start=2026-03-01&end=2026-03-08&limit=50')
      ).status
    ).toBe(200);
    expect(
      (await request(healthSyncApp).get('/history/v1/workouts')).status
    ).toBe(200);
    expect(
      (
        await request(healthSyncApp)
          .get(
            `/history/v1/measurements?recordType=bodyFatPercentage&start=2026-03-01T00:00:00.000Z&limit=10`
          )
      ).status
    ).toBe(200);
    expect(
      (await request(healthSyncApp).get('/history/v1/overnight-vitals')).status
    ).toBe(200);
    expect(
      (
        await request(healthSyncApp)
          .post('/history/v1/disconnect')
          .send({ generation: 1 })
      ).status
    ).toBe(200);
    expect(mockHistoryService.disconnectHealthHistory).toHaveBeenCalledWith(SINGLE_OWNER_ID, 1);
    expect(
      (
        await request(healthSyncApp)
          .delete('/history/v1/data')
          .send({ generation: 2 })
      ).status
    ).toBe(200);
    expect(mockHistoryService.deleteHealthHistoryData).toHaveBeenCalledWith(SINGLE_OWNER_ID, 2);
  });
});
