/**
 * Apple Health history integration tests.
 *
 * Exercises the genuinely mounted Express API routes against the disposable
 * Firestore emulator started by `npm run test:integration:emulator`.
 * The routes use the existing App Check mount and fixed single-owner identity;
 * all persistence is real.
 */

import '../supertest-loopback.setup.js';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import request from 'supertest';
import type express from 'express';
import { type ApiResponse } from '../utils/index.js';

const SAMPLE_A = '123e4567-e89b-42d3-a456-426614174000';
const SAMPLE_B = '123e4567-e89b-42d3-a456-426614174001';

function batchBody(
  generation: number,
  requestId: string,
  overrides: Record<string, unknown> = {}
): Record<string, unknown> {
  const trailingNumber = /(\d+)$/.exec(requestId);
  const derivedSequence = trailingNumber ? Number(trailingNumber[1]) : 1;
  return {
    schemaVersion: 1,
    generation,
    requestId,
    sequence: derivedSequence,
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
          wristTemperatureDeviceRevision: 'watch9,1',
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
  const originalEnv: Record<string, string | undefined> = {};

  beforeAll(async () => {
    for (const name of ['BRAD_LOCAL_DEV_ONLY', 'APP_CHECK_BYPASS']) {
      originalEnv[name] = process.env[name];
    }
    process.env['NODE_ENV'] = 'test';
    process.env['BRAD_LOCAL_DEV_ONLY'] = 'true';
    process.env['APP_CHECK_BYPASS'] = 'true';

    const { createCloudRunApp } = await import('../../cloud-run-app.js');
    app = createCloudRunApp({ developmentOnly: true });
  });

  afterAll(() => {
    for (const [name, value] of Object.entries(originalEnv)) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
  });

  it('keeps the morning score on retry and subsequent recovery syncs', async () => {
    const path = '/api/dev/health-sync/recovery/ratings';
    const answer = { date: '2026-12-30', answeredAt: '2026-12-30T12:00:00Z', rating: 4, morningScore: 84 };
    expect(process.env['FIRESTORE_EMULATOR_HOST']).toBeTruthy();
    const { getFirestoreDb } = await import('../../firebase.js');
    const owner = getFirestoreDb().collection('dev_users').doc('default-user');
    try {
      await request(app).post(path).set('x-user-id', 'other').send(answer).expect(200);
      await request(app).post(path).send(answer).expect(200);
      await request(app).post('/api/dev/health-sync/sync').send({
        recovery: {
          date: answer.date, hrvMs: 38, hrvVsBaseline: 1, rhrBpm: 60, rhrSource: 'baseline', rhrVsBaseline: 0,
          sleepHours: 7, sleepEfficiency: 95, deepSleepPercent: 15, score: 75, state: 'ready', source: 'healthkit',
        },
      }).expect(200);
      const snapshot = await request(app).get('/api/dev/health-sync/recovery').expect(200);
      expect(snapshot.body).toMatchObject({ data: { rhrSource: 'baseline', score: 75 } });
      const response = await request(app).get(path).expect(200);
      const result = response.body as ApiResponse<typeof answer[]>;
      expect(result.data?.filter((value) => value.date === answer.date)).toEqual([answer]);
    } finally {
      await owner.collection('recoverySnapshots').doc(answer.date).delete();
      await owner.collection('morningRatings').doc(answer.date).delete();
    }
  });

  async function enroll(): Promise<number> {
    const response = await request(app)
      .post('/api/dev/health-sync/history/v1/enroll')
      .send({ reportingTimeZone: 'America/New_York' });
    expect(response.status).toBe(200);
    return (response.body as ApiResponse<{ generation: number }>).data!.generation;
  }

  it('derives the fixed single owner server-side and ignores caller identity hints', async () => {
    const { getFirestoreDb } = await import('../../firebase.js');
    const db = getFirestoreDb();
    const spoofedOwner = 'spoofed-owner';
    const enrollResponse = await request(app)
      .post('/api/dev/health-sync/history/v1/enroll?owner=spoofed-owner')
      .set('x-user-id', spoofedOwner)
      .set('Authorization', 'Bearer unrelated-token')
      .send({ reportingTimeZone: 'America/New_York' });
    expect(enrollResponse.status).toBe(200);
    const generation = (enrollResponse.body as ApiResponse<{ generation: number }>).data!.generation;

    const write = await request(app)
      .post('/api/dev/health-sync/history/v1/batches?owner=spoofed-owner')
      .set('x-user-id', spoofedOwner)
      .set('Authorization', 'Bearer unrelated-token')
      .send(
        batchBody(generation, 'single-owner-0001', {
          writes: {
            dailyMovement: [
              {
                date: '2026-02-01',
                reportingTimeZone: 'America/New_York',
                steps: 4321,
                coverage: 'partial',
                reducerVersion: 'v1',
                computedAt: '2026-02-02T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(write.status).toBe(200);

    const ownerRecord = await db
      .collection('dev_users')
      .doc('default-user')
      .collection('healthDailyMovement')
      .doc('2026-02-01')
      .get();
    expect(ownerRecord.exists).toBe(true);
    expect(ownerRecord.data()?.['steps']).toBe(4321);
    expect(ownerRecord.data()?.['walkingMinutes']).toBeNull();
    const spoofedState = await db
      .collection('dev_users')
      .doc(spoofedOwner)
      .collection('healthHistorySyncState')
      .get();
    expect(spoofedState.empty).toBe(true);
    const spoofedMovement = await db
      .collection('dev_users')
      .doc(spoofedOwner)
      .collection('healthDailyMovement')
      .get();
    expect(spoofedMovement.empty).toBe(true);

    const bodyOwner = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(batchBody(generation, 'single-owner-0002', { owner: spoofedOwner }));
    expect(bodyOwner.status).toBe(400);

    const statusResponse = await request(app)
      .get('/api/dev/health-sync/history/v1/status?owner=spoofed-owner')
      .set('x-user-id', spoofedOwner)
      .set('Authorization', 'Bearer unrelated-token');
    expect(statusResponse.status).toBe(200);
    expect((statusResponse.body as ApiResponse<{ enrolled: boolean }>).data!.enrolled).toBe(true);
  });

  it('enrolls, writes, replays, corrects, paginates, deletes, and re-enrolls', async () => {
    const generation = await enroll();
    expect(generation).toBeGreaterThanOrEqual(1);

    // Stale generation is rejected.
    const stale = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(batchBody(generation + 99, 'stale-request-1'));
    expect(stale.status).toBe(409);
    expect((stale.body as ApiResponse).error?.code).toBe('STALE_GENERATION');

    // Valid batch with progress.
    const first = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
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
      .get('/api/dev/health-sync/history/v1/status');
    expect(statusResponse.status).toBe(200);
    const status = (statusResponse.body as ApiResponse<{
      enrolled: boolean;
      generation: number;
      groups: { dailyMovement?: { coverageStart: string; availability: string } };
    }>).data!;
    expect(status.enrolled).toBe(true);
    expect(status.generation).toBe(generation);
    expect(status).toMatchObject({
      enabled: true,
      reportingTimeZone: 'America/New_York',
      deletionPending: false,
      disconnectedAt: null,
      lastSuccessfulCommitAt: firstData.committedAt,
    });
    expect(status.groups.dailyMovement?.coverageStart).toBe('2026-03-01');

    // Corrected upsert overwrites the observation.
    const correction = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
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
      );
    expect(measurements.status).toBe(200);
    const measurementItems = (measurements.body as ApiResponse<{
      items: Array<{ fatPercentagePoints: number }>;
    }>).data!.items;
    expect(measurementItems).toHaveLength(1);
    expect(measurementItems[0]?.fatPercentagePoints).toBe(17.9);

    // Stable pagination across three movement days.
    await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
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
      .get('/api/dev/health-sync/history/v1/daily-movement?start=2026-03-08&end=2026-03-10&limit=2');
    const page1Data = (page1.body as ApiResponse<{
      items: Array<{ date: string }>;
      nextCursor: string | null;
    }>).data!;
    expect(page1Data.items.map((item) => item.date)).toEqual(['2026-03-08', '2026-03-09']);
    expect(page1Data.nextCursor).toBe('2026-03-09');
    const page2 = await request(app)
      .get(
        `/api/dev/health-sync/history/v1/daily-movement?start=2026-03-08&end=2026-03-10&limit=2&cursor=${page1Data.nextCursor}`
      );
    const page2Data = (page2.body as ApiResponse<{ items: Array<{ date: string }> }>).data!;
    expect(page2Data.items.map((item) => item.date)).toEqual(['2026-03-10']);

    // Confirmed deletion removes only named records.
    const deleted = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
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
      .get('/api/dev/health-sync/history/v1/workouts');
    expect((workoutsAfter.body as ApiResponse<{ items: unknown[] }>).data!.items).toHaveLength(0);
    const vitals = await request(app)
      .get('/api/dev/health-sync/history/v1/overnight-vitals');
    expect((vitals.body as ApiResponse<{ items: unknown[] }>).data!.items).toEqual([
      expect.objectContaining({ wristTemperatureDeviceRevision: 'watch9,1' }),
    ]);

    // Re-enrollment increments generation and invalidates previous writer.
    const reenrolled = await request(app)
      .post('/api/dev/health-sync/history/v1/enroll')
      .send({ reportingTimeZone: 'America/New_York' });
    const newGeneration = (reenrolled.body as ApiResponse<{ generation: number }>).data!.generation;
    expect(newGeneration).toBe(generation + 1);
    const oldWriter = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(batchBody(generation, 'request-0005'));
    expect(oldWriter.status).toBe(409);

    // Disconnect invalidates writes, preserves data, and increments generation.
    const disconnected = await request(app)
      .post('/api/dev/health-sync/history/v1/disconnect')
      .send({ generation: newGeneration });
    expect(disconnected.status).toBe(200);
    expect(disconnected.body).toMatchObject({
      data: { enabled: false, disconnectedAt: expect.any(String), lastSuccessfulCommitAt: null },
    });
    const disconnectGeneration = (disconnected.body as ApiResponse<{ generation: number }>).data!.generation;
    expect(disconnectGeneration).toBe(newGeneration + 1);
    const postDisconnectWrite = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(batchBody(newGeneration, 'request-0006'));
    expect(postDisconnectWrite.status).toBe(409);
    const stillReadable = await request(app)
      .get('/api/dev/health-sync/history/v1/overnight-vitals');
    expect((stillReadable.body as ApiResponse<{ items: unknown[] }>).data!.items).toHaveLength(1);

    // Deletion increments generation and clears imported collections.
    const deletedData = await request(app)
      .delete('/api/dev/health-sync/history/v1/data')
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
      .get('/api/dev/health-sync/history/v1/daily-movement');
    expect((afterDelete.body as ApiResponse<{ items: unknown[] }>).data!.items).toHaveLength(0);
  });

  it('compacts receipts without letting an evicted replay overwrite newer data', async () => {
    const generation = await enroll();
    for (let sequence = 1; sequence <= 27; sequence += 1) {
      const response = await request(app)
        .post('/api/dev/health-sync/history/v1/batches')
        .send(
          batchBody(generation, `replay-seq-${String(sequence).padStart(4, '0')}`, {
            sequence,
            writes: {
              dailyMovement: [
                {
                  date: '2026-04-01',
                  reportingTimeZone: 'America/New_York',
                  steps: 8000 + sequence,
                  walkingMinutes: 20,
                  coverage: 'full',
                  reducerVersion: 'v1',
                  computedAt: '2026-04-02T04:00:00.000Z',
                },
              ],
            },
          })
        );
      expect(response.status).toBe(200);
    }
    const replay = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(
        batchBody(generation, 'replay-seq-0001', {
          sequence: 1,
          writes: {
            dailyMovement: [
              {
                date: '2026-04-01',
                reportingTimeZone: 'America/New_York',
                steps: 8001,
                walkingMinutes: 20,
                coverage: 'full',
                reducerVersion: 'v1',
                computedAt: '2026-04-02T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(replay.status).toBe(200);
    const replayData = (replay.body as ApiResponse<{ replayed: boolean; written: number }>).data!;
    expect(replayData.replayed).toBe(true);
    expect(replayData.written).toBe(0);
    const read = await request(app)
      .get('/api/dev/health-sync/history/v1/daily-movement?start=2026-04-01&end=2026-04-01');
    const items = (read.body as ApiResponse<{ items: Array<{ steps: number }> }>).data!.items;
    expect(items[0]?.steps).toBe(8027);
  });

  it('normalizes HealthKit UUID case for writes, corrections, and deletes', async () => {
    const generation = await enroll();
    const uppercaseId = SAMPLE_B.toUpperCase();
    const write = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(
        batchBody(generation, 'case-write-0001', {
          sequence: 1,
          writes: {
            measurements: [
              {
                recordType: 'leanBodyMassKg',
                sampleId: uppercaseId,
                startAt: '2026-04-02T07:00:00.000Z',
                endAt: '2026-04-02T07:00:00.000Z',
                sourceName: "Renpho’s Scale — José",
                sourceBundle: null,
                fatPercentagePoints: null,
                leanMassKg: 61.2,
                vo2MaxMlKgMin: null,
                heartRateRecoveryBpm: null,
                context: { derived: false },
                computedAt: '2026-04-02T08:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(write.status).toBe(200);
    const lower = SAMPLE_B.toLowerCase();
    const read = await request(app)
      .get('/api/dev/health-sync/history/v1/measurements?recordType=leanBodyMassKg');
    const items = (read.body as ApiResponse<{ items: Array<{ sampleId: string; leanMassKg: number }> }>).data!.items;
    expect(items.filter((item) => item.sampleId === lower)).toHaveLength(1);
    expect(items.find((item) => item.sampleId === lower)?.leanMassKg).toBe(61.2);

    const corrected = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(
        batchBody(generation, 'case-write-0002', {
          sequence: 2,
          writes: {
            measurements: [
              {
                recordType: 'leanBodyMassKg',
                sampleId: lower,
                startAt: '2026-04-02T07:00:00.000Z',
                endAt: '2026-04-02T07:00:00.000Z',
                sourceName: "Renpho’s Scale — José",
                sourceBundle: null,
                fatPercentagePoints: null,
                leanMassKg: 62.0,
                vo2MaxMlKgMin: null,
                heartRateRecoveryBpm: null,
                context: { derived: false },
                computedAt: '2026-04-02T09:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(corrected.status).toBe(200);
    const readCorrected = await request(app)
      .get('/api/dev/health-sync/history/v1/measurements?recordType=leanBodyMassKg');
    const correctedItems = (readCorrected.body as ApiResponse<{ items: Array<{ sampleId: string; leanMassKg: number }> }>).data!.items;
    expect(correctedItems.filter((item) => item.sampleId === lower)).toHaveLength(1);
    expect(correctedItems.find((item) => item.sampleId === lower)?.leanMassKg).toBe(62.0);

    const deleted = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(
        batchBody(generation, 'case-write-0003', {
          sequence: 3,
          writes: undefined,
          deletes: {
            measurements: [{ recordType: 'leanBodyMassKg', sampleId: uppercaseId }],
          },
        })
      );
    expect(deleted.status).toBe(200);
    const readDeleted = await request(app)
      .get('/api/dev/health-sync/history/v1/measurements?recordType=leanBodyMassKg');
    const deletedItems = (readDeleted.body as ApiResponse<{ items: Array<{ sampleId: string }> }>).data!.items;
    expect(deletedItems.filter((item) => item.sampleId === lower)).toHaveLength(0);
  });

  it('fences concurrent deletion retries and allows safe re-enrollment afterwards', async () => {
    const { getFirestoreDb } = await import('../../firebase.js');
    const db = getFirestoreDb();
    const generation = await enroll();
    const userDoc = db.collection('dev_users').doc('default-user');
    // Seed enough rows to span multiple deletion pages.
    for (let chunkStart = 0; chunkStart < 450; chunkStart += 150) {
      const batch = db.batch();
      for (let index = chunkStart; index < chunkStart + 150; index += 1) {
        batch.set(userDoc.collection('healthDailyMovement').doc(`2026-05-${String(index % 28 + 1).padStart(2, '0')}-${index}`), {
          date: `2026-05-${String(index % 28 + 1).padStart(2, '0')}`,
          steps: index,
        });
      }
      await batch.commit();
    }
    const stateRef = userDoc.collection('healthHistorySyncState').doc('state');
    const stateSnapshot = await stateRef.get();
    const stateData = stateSnapshot.data() as Record<string, unknown>;
    await stateRef.set({
      ...stateData,
      generation,
      deletionPending: true,
      deletionToken: 'seed-token',
      deletionStartedAt: '2026-04-02T00:00:00.000Z',
      deletionCompletedAt: null,
      receipts: [],
      lastAppliedSequence: 0,
    });
    const [first, second] = await Promise.all([
      request(app)
        .delete('/api/dev/health-sync/history/v1/data')
        .send({ generation }),
      request(app)
        .delete('/api/dev/health-sync/history/v1/data')
        .send({ generation }),
    ]);
    expect([first.status, second.status]).toContain(200);
    let statusResponse = await request(app)
      .get('/api/dev/health-sync/history/v1/status');
    let status = (statusResponse.body as ApiResponse<{
      deletionPending: boolean;
      generation: number;
    }>).data!;
    if (status.deletionPending) {
      const retry = await request(app)
        .delete('/api/dev/health-sync/history/v1/data')
        .send({ generation: status.generation });
      expect(retry.status).toBe(200);
      statusResponse = await request(app)
        .get('/api/dev/health-sync/history/v1/status');
      status = (statusResponse.body as ApiResponse<{ deletionPending: boolean; generation: number }>).data!;
    }
    expect(status.deletionPending).toBe(false);
    const remaining = await userDoc.collection('healthDailyMovement').limit(1).get();
    expect(remaining.empty).toBe(true);

    // Re-enrollment works after fencing and new data survives.
    const reenroll = await request(app)
      .post('/api/dev/health-sync/history/v1/enroll')
      .send({ reportingTimeZone: 'America/New_York' });
    expect(reenroll.status).toBe(200);
    const nextGeneration = (reenroll.body as ApiResponse<{ generation: number }>).data!.generation;
    const write = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(
        batchBody(nextGeneration, 'post-fence-0001', {
          sequence: 1,
          writes: {
            dailyMovement: [
              {
                date: '2026-05-01',
                reportingTimeZone: 'America/New_York',
                steps: 1234,
                walkingMinutes: 5,
                coverage: 'full',
                reducerVersion: 'v1',
                computedAt: '2026-05-02T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(write.status).toBe(200);
    const read = await request(app)
      .get('/api/dev/health-sync/history/v1/daily-movement?start=2026-05-01&end=2026-05-01');
    expect((read.body as ApiResponse<{ items: Array<{ steps: number }> }>).data!.items[0]?.steps).toBe(1234);
  });

  it('paginates workouts and normalized-offset measurements with stable cursor ordering', async () => {
    const generation = await enroll();
    const workoutA = '123e4567-e89b-42d3-a456-4266141740a1';
    const workoutB = '123e4567-e89b-42d3-a456-4266141740b2';
    const measureA = '123e4567-e89b-42d3-a456-4266141740c3';
    const measureB = '123e4567-e89b-42d3-a456-4266141740d4';
    const write = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(
        batchBody(generation, 'cursor-write-0001', {
          sequence: 1,
          writes: {
            workouts: [workoutA, workoutB].map((sampleId) => ({
              sampleId,
              activityType: 'walking',
              startAt: '2026-06-01T12:00:00.000Z',
              endAt: '2026-06-01T12:30:00.000Z',
              durationSeconds: 1860,
              distanceMeters: 2000,
              environment: 'outdoor',
              sourceBundle: null,
              sourceName: 'Apple Watch',
              externalId: null,
              canonicalMatch: null,
              reducerVersion: 'v1',
              computedAt: '2026-06-02T04:00:00.000Z',
            })),
            measurements: [
              {
                recordType: 'vo2Max',
                sampleId: measureA,
                startAt: '2026-06-01T10:00:00+02:00',
                endAt: '2026-06-01T10:00:00+02:00',
                sourceName: 'Apple Watch',
                sourceBundle: null,
                fatPercentagePoints: null,
                leanMassKg: null,
                vo2MaxMlKgMin: 41.2,
                heartRateRecoveryBpm: null,
                context: { vo2MaxMethod: 'Watch' },
                computedAt: '2026-06-02T04:00:00.000Z',
              },
              {
                recordType: 'vo2Max',
                sampleId: measureB,
                startAt: '2026-06-01T08:00:00.000Z',
                endAt: '2026-06-01T08:00:00.000Z',
                sourceName: 'Apple Watch',
                sourceBundle: null,
                fatPercentagePoints: null,
                leanMassKg: null,
                vo2MaxMlKgMin: 41.8,
                heartRateRecoveryBpm: null,
                context: { vo2MaxMethod: 'Watch' },
                computedAt: '2026-06-02T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(write.status).toBe(200);

    const workoutPage1 = await request(app)
      .get('/api/dev/health-sync/history/v1/workouts?limit=1');
    const workoutData1 = (workoutPage1.body as ApiResponse<{
      items: Array<{ sampleId: string }>;
      nextCursor: string | null;
    }>).data!;
    expect(workoutData1.nextCursor).not.toBeNull();
    expect(workoutData1.items[0]).toMatchObject({
      startAt: '2026-06-01T12:00:00.000Z',
      endAt: '2026-06-01T12:30:00.000Z',
      durationSeconds: 1860,
    });
    const workoutPage2 = await request(app)
      .get(`/api/dev/health-sync/history/v1/workouts?limit=1&cursor=${encodeURIComponent(workoutData1.nextCursor ?? '')}`);
    const workoutData2 = (workoutPage2.body as ApiResponse<{
      items: Array<{ sampleId: string }>;
    }>).data!;
    const workoutIds = [...workoutData1.items, ...workoutData2.items].map((item) => item.sampleId);
    expect(new Set(workoutIds).size).toBe(2);
    expect(workoutIds).toEqual([...workoutIds].sort());

    const measurePage1 = await request(app)
      .get('/api/dev/health-sync/history/v1/measurements?recordType=vo2Max&limit=1');
    const measureData1 = (measurePage1.body as ApiResponse<{
      items: Array<{ sampleId: string }>;
      nextCursor: string | null;
    }>).data!;
    expect(measureData1.nextCursor).not.toBeNull();
    const measurePage2 = await request(app)
      .get(`/api/dev/health-sync/history/v1/measurements?recordType=vo2Max&limit=1&cursor=${encodeURIComponent(measureData1.nextCursor ?? '')}`);
    const measureData2 = (measurePage2.body as ApiResponse<{
      items: Array<{ sampleId: string }>;
    }>).data!;
    const measureIds = [...measureData1.items, ...measureData2.items].map((item) => item.sampleId);
    expect(new Set(measureIds).size).toBe(2);
    expect(measureIds).toEqual([measureA, measureB].sort());
  });

  it('refuses sequence gaps while committed lower replays remain harmless', async () => {
    const generation = await enroll();
    const gapResponse = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(
        batchBody(generation, 'gap-seq-0002', {
          sequence: 2,
          writes: {
            dailyMovement: [
              {
                date: '2026-07-01',
                reportingTimeZone: 'America/New_York',
                steps: 2,
                walkingMinutes: 0,
                coverage: 'full',
                reducerVersion: 'v1',
                computedAt: '2026-07-02T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(gapResponse.status).toBe(409);
    expect((gapResponse.body as ApiResponse).error?.code).toBe('SEQUENCE_GAP');
    const emptyRead = await request(app)
      .get('/api/dev/health-sync/history/v1/daily-movement?start=2026-07-01&end=2026-07-01');
    expect((emptyRead.body as ApiResponse<{ items: unknown[] }>).data!.items).toHaveLength(0);

    const first = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(
        batchBody(generation, 'gap-seq-0001', {
          sequence: 1,
          writes: {
            dailyMovement: [
              {
                date: '2026-07-01',
                reportingTimeZone: 'America/New_York',
                steps: 1,
                walkingMinutes: 0,
                coverage: 'full',
                reducerVersion: 'v1',
                computedAt: '2026-07-02T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(first.status).toBe(200);

    const secondGap = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(
        batchBody(generation, 'gap-seq-0003', {
          sequence: 3,
          writes: {
            dailyMovement: [
              {
                date: '2026-07-01',
                reportingTimeZone: 'America/New_York',
                steps: 3,
                walkingMinutes: 0,
                coverage: 'full',
                reducerVersion: 'v1',
                computedAt: '2026-07-02T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(secondGap.status).toBe(409);

    const second = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(
        batchBody(generation, 'gap-seq-0002', {
          sequence: 2,
          writes: {
            dailyMovement: [
              {
                date: '2026-07-01',
                reportingTimeZone: 'America/New_York',
                steps: 2,
                walkingMinutes: 0,
                coverage: 'full',
                reducerVersion: 'v1',
                computedAt: '2026-07-02T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(second.status).toBe(200);

    const oldLowerReplay = await request(app)
      .post('/api/dev/health-sync/history/v1/batches')
      .send(
        batchBody(generation, 'gap-old-lower-0001', {
          sequence: 1,
          writes: {
            dailyMovement: [
              {
                date: '2026-07-01',
                reportingTimeZone: 'America/New_York',
                steps: 99,
                walkingMinutes: 0,
                coverage: 'full',
                reducerVersion: 'v1',
                computedAt: '2026-07-02T04:00:00.000Z',
              },
            ],
          },
        })
      );
    expect(oldLowerReplay.status).toBe(200);
    expect((oldLowerReplay.body as ApiResponse<{ replayed: boolean; written: number }>).data?.replayed).toBe(true);
    expect((oldLowerReplay.body as ApiResponse<{ replayed: boolean; written: number }>).data?.written).toBe(0);

    const read = await request(app)
      .get('/api/dev/health-sync/history/v1/daily-movement?start=2026-07-01&end=2026-07-01');
    expect((read.body as ApiResponse<{ items: Array<{ steps: number }> }>).data!.items[0]?.steps).toBe(2);
  });

  it('uses the fixed single owner for legacy lift and ride projections across endpoints', async () => {
    const { getFirestoreDb } = await import('../../firebase.js');
    const db = getFirestoreDb();
    const legacyUser = db.collection('dev_users').doc('default-user');
    const spoofedUser = db.collection('dev_users').doc('spoofed-legacy-owner');
    await legacyUser.collection('workouts').doc('legacy-workout-1').set({
      status: 'completed',
      scheduled_date: '2026-03-02',
      completed_at: '2026-03-02T18:00:00.000Z',
      plan_day_snapshot: { name: 'Push Day' },
    });
    await legacyUser.collection('cyclingActivities').doc('legacy-ride-1').set({
      name: 'Morning Ride',
      date: '2026-03-03T12:00:00.000Z',
      durationMinutes: 45,
      distanceMeters: 30000,
      stravaId: 555,
      type: 'threshold',
      sourceIdentities: { strava: '555' },
    });
    await spoofedUser.collection('cyclingActivities').doc('spoofed-ride').set({
      name: 'Spoofed Ride',
      date: '2026-03-04T12:00:00.000Z',
      durationMinutes: 30,
      stravaId: 777,
      type: 'fun',
    });

    const mapped = await request(app)
      .get(
        '/api/dev/health-sync/history/v1/legacy-activities?start=2026-03-01&end=2026-03-07&owner=spoofed-legacy-owner'
      )
      .set('x-user-id', 'spoofed-legacy-owner')
      .set('Authorization', 'Bearer unrelated-token');
    expect(mapped.status).toBe(200);
    const mappedData = (mapped.body as ApiResponse<{
      legacyOwnerConfigured: boolean;
      activities: Array<{ kind: string; provider: string; name: string }>;
    }>).data!;
    expect(mappedData.legacyOwnerConfigured).toBe(true);
    expect(mappedData.activities.map((item) => item.kind).sort()).toEqual(['lift', 'ride']);
    expect(mappedData.activities[0]).toMatchObject({
      kind: 'lift',
      provider: 'brados',
      name: 'Push Day',
      startAt: '2026-03-02T18:00:00.000Z',
    });
    expect(mappedData.activities[1]).toMatchObject({
      kind: 'ride',
      name: 'Morning Ride',
      startAt: '2026-03-03T12:00:00.000Z',
      endAt: '2026-03-03T12:45:00.000Z',
      durationMinutes: 45,
      distanceMeters: 30000,
      stravaId: 555,
      sourceIdentities: { strava: '555' },
    });
    expect(mappedData.activities.some((item) => item.name === 'Spoofed Ride')).toBe(false);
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
