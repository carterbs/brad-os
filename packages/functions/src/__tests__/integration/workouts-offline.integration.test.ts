/**
 * Offline workout protocol integration tests.
 *
 * Exercises the mounted Express routes against a real disposable Firestore
 * emulator, including transaction replay, concurrent duplicate delivery,
 * durable completion effects, and legacy mutation fencing.
 */

import '../supertest-loopback.setup.js';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import request from 'supertest';
import type express from 'express';
import type { Firestore } from 'firebase-admin/firestore';
import {
  type ApiResponse,
} from '../utils/index.js';
import type {
  OfflineWorkoutOperation,
  OfflineWorkoutOperationsResponse,
  OfflineWorkoutPackage,
  OfflineWorkoutReceipt,
} from '../../shared.js';

const WORKOUT_ID = 'offline-it-workout-1';
const SET_ID = 'offline-it-set-1';
const SECOND_WORKOUT_ID = 'offline-it-workout-2';
const SECOND_SET_ID = 'offline-it-set-2';
const EXERCISE_ID = 'offline-it-exercise-1';
const PLAN_DAY_ID = 'offline-it-plan-day-1';
const PLAN_DAY_EXERCISE_ID = 'offline-it-plan-day-exercise-1';
const INSTALLATION_ID = 'offline-it-installation-1';
const PAIRING_ID = 'offline-it-pairing-1';

function makeOperation(
  kind: OfflineWorkoutOperation['kind'],
  payload: Record<string, unknown>,
  overrides: {
    operationId: string;
    workoutId: string;
    attemptId: string;
    localSequence: number;
    expectedRevision: number;
  }
): OfflineWorkoutOperation {
  return {
    protocolVersion: 1,
    operationId: overrides.operationId,
    workoutId: overrides.workoutId,
    attemptId: overrides.attemptId,
    scope: {
      installationId: INSTALLATION_ID,
      environment: 'dev',
      pairingId: PAIRING_ID,
    },
    writerId: 'offline-it-phone',
    writerGeneration: 1,
    localSequence: overrides.localSequence,
    expectedRevision: overrides.expectedRevision,
    kind,
    payload,
  } as OfflineWorkoutOperation;
}

function startOperation(pkg: OfflineWorkoutPackage, attemptId: string, operationId: string): OfflineWorkoutOperation {
  return makeOperation(
    'start',
    { package: pkg, startedAt: '2026-12-29T12:05:00.000Z' },
    {
      operationId,
      workoutId: pkg.workoutId,
      attemptId,
      localSequence: 1,
      expectedRevision: 0,
    }
  );
}

describe('Offline workout protocol (Integration)', () => {
  let app: express.Application;
  let db: Firestore;
  const originalEnv: Record<string, string | undefined> = {};

  async function cleanup(): Promise<void> {
    const deleteQuery = async (collectionName: string, field: string, value: string): Promise<void> => {
      const snapshot = await db.collection(collectionName).where(field, '==', value).get();
      for (const doc of snapshot.docs) {
        await doc.ref.delete();
      }
    };
    for (const workoutId of [WORKOUT_ID, SECOND_WORKOUT_ID]) {
      await db.collection('dev_workouts').doc(workoutId).delete().catch(() => undefined);
      await deleteQuery('dev_workout_sets', 'workout_id', workoutId);
      await deleteQuery('dev_workout_offline_operations', 'workoutId', workoutId);
      await deleteQuery('dev_workout_offline_attempts', 'workoutId', workoutId);
      await deleteQuery('dev_workout_offline_effects', 'workoutId', workoutId);
    }
    await deleteQuery('dev_plan_day_exercises', 'plan_day_id', PLAN_DAY_ID);
    await db.collection('dev_plan_days').doc(PLAN_DAY_ID).delete().catch(() => undefined);
    await db.collection('dev_exercises').doc(EXERCISE_ID).delete().catch(() => undefined);
  }

  async function seedWorkout(workoutId: string, setId: string): Promise<void> {
    await db.collection('dev_workouts').doc(workoutId).set({
      mesocycle_id: 'offline-it-meso-1',
      plan_day_id: PLAN_DAY_ID,
      duration_weeks: 7,
      week_number: 1,
      scheduled_date: '2026-12-29',
      status: 'pending',
      started_at: null,
      completed_at: null,
    });
    await db.collection('dev_workout_sets').doc(setId).set({
      workout_id: workoutId,
      exercise_id: EXERCISE_ID,
      set_number: 1,
      target_reps: 10,
      target_weight: 100,
      actual_reps: null,
      actual_weight: null,
      status: 'pending',
    });
  }

  async function seedReferenceData(): Promise<void> {
    await db.collection('dev_exercises').doc(EXERCISE_ID).set({
      name: 'Synthetic Press',
      weight_increment: 5,
      is_custom: true,
      created_at: '2026-12-01T00:00:00.000Z',
      updated_at: '2026-12-01T00:00:00.000Z',
    });
    await db.collection('dev_plan_days').doc(PLAN_DAY_ID).set({
      plan_id: 'offline-it-plan-1',
      day_of_week: 1,
      name: 'Synthetic Upper',
      sort_order: 0,
    });
    await db.collection('dev_plan_day_exercises').doc(PLAN_DAY_EXERCISE_ID).set({
      plan_day_id: PLAN_DAY_ID,
      exercise_id: EXERCISE_ID,
      sets: 1,
      reps: 10,
      weight: 100,
      rest_seconds: 90,
      sort_order: 0,
      min_reps: 8,
      max_reps: 12,
    });
  }

  async function preparePackage(workoutId: string): Promise<OfflineWorkoutPackage> {
    const response = await request(app)
      .post(`/api/dev/workouts/${workoutId}/prepare`)
      .send({ protocolVersion: 1, timeZone: 'America/New_York' });
    expect(response.status).toBe(200);
    const body = response.body as ApiResponse<OfflineWorkoutPackage>;
    expect(body.success).toBe(true);
    if (body.data === undefined) throw new Error('Expected prepared package');
    return body.data;
  }

  beforeAll(async () => {
    for (const name of ['BRAD_LOCAL_DEV_ONLY', 'APP_CHECK_BYPASS', 'NODE_ENV']) {
      originalEnv[name] = process.env[name];
    }
    process.env['NODE_ENV'] = 'test';
    process.env['BRAD_LOCAL_DEV_ONLY'] = 'true';
    process.env['APP_CHECK_BYPASS'] = 'true';

    const { createCloudRunApp } = await import('../../cloud-run-app.js');
    const { getFirestoreDb } = await import('../../firebase.js');
    app = createCloudRunApp({ developmentOnly: true });
    db = getFirestoreDb();
    await cleanup();
    await seedReferenceData();
    await seedWorkout(WORKOUT_ID, SET_ID);
    await seedWorkout(SECOND_WORKOUT_ID, SECOND_SET_ID);
  });

  afterAll(async () => {
    await cleanup();
    for (const [name, value] of Object.entries(originalEnv)) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
  });

  it('prepares without mutating workout state and reconciles concurrent replay once', async () => {
    const pkg = await preparePackage(WORKOUT_ID);
    expect(pkg.workoutId).toBe(WORKOUT_ID);
    expect(pkg.exercises[0]?.sets[0]?.setId).toBe(SET_ID);

    const beforeStart = await db.collection('dev_workouts').doc(WORKOUT_ID).get();
    expect(beforeStart.data()?.['status']).toBe('pending');
    expect(beforeStart.data()?.['offline']).toBeUndefined();
    const operationsBeforeStart = await db
      .collection('dev_workout_offline_operations')
      .where('workoutId', '==', WORKOUT_ID)
      .get();
    expect(operationsBeforeStart.empty).toBe(true);

    const start = startOperation(pkg, 'offline-it-attempt-1', 'offline-it-op-start-1');
    const firstStart = await request(app)
      .post(`/api/dev/workouts/${WORKOUT_ID}/operations`)
      .send({ protocolVersion: 1, operations: [start] });
    expect(firstStart.status).toBe(200);
    const firstStartBody = firstStart.body as ApiResponse<OfflineWorkoutOperationsResponse>;
    const startReceipt = firstStartBody.data?.results[0]?.receipt;
    expect(startReceipt?.revision).toBe(1);
    expect(startReceipt?.workoutStatus).toBe('in_progress');

    const replayStart = await request(app)
      .post(`/api/dev/workouts/${WORKOUT_ID}/operations`)
      .send({ protocolVersion: 1, operations: [start] });
    expect(replayStart.status).toBe(200);
    const replayStartBody = replayStart.body as ApiResponse<OfflineWorkoutOperationsResponse>;
    expect(replayStartBody.data?.results[0]?.status).toBe('replayed');
    expect(replayStartBody.data?.results[0]?.receipt).toEqual(startReceipt);

    const log = makeOperation(
      'logSet',
      { setId: SET_ID, actualReps: 11, actualWeight: 105 },
      {
        operationId: 'offline-it-op-log-1',
        workoutId: WORKOUT_ID,
        attemptId: 'offline-it-attempt-1',
        localSequence: 2,
        expectedRevision: 1,
      }
    );
    const concurrentLogs = await Promise.all([
      request(app)
        .post(`/api/dev/workouts/${WORKOUT_ID}/operations`)
        .send({ protocolVersion: 1, operations: [log] }),
      request(app)
        .post(`/api/dev/workouts/${WORKOUT_ID}/operations`)
        .send({ protocolVersion: 1, operations: [log] }),
    ]);
    const logStatuses = concurrentLogs
      .map((response) => (response.body as ApiResponse<OfflineWorkoutOperationsResponse>).data?.results[0]?.status)
      .sort();
    expect(concurrentLogs.every((response) => response.status === 200)).toBe(true);
    expect(logStatuses).toEqual(['accepted', 'replayed']);
    const logReceipt = (concurrentLogs[0]?.body as ApiResponse<OfflineWorkoutOperationsResponse>).data?.results[0]?.receipt;
    const setAfterLog = await db.collection('dev_workout_sets').doc(SET_ID).get();
    expect(setAfterLog.data()?.['actual_reps']).toBe(11);
    expect(setAfterLog.data()?.['actual_weight']).toBe(105);

    const changedLog = makeOperation(
      'logSet',
      { setId: SET_ID, actualReps: 12, actualWeight: 105 },
      {
        operationId: 'offline-it-op-log-1',
        workoutId: WORKOUT_ID,
        attemptId: 'offline-it-attempt-1',
        localSequence: 2,
        expectedRevision: 1,
      }
    );
    const conflict = await request(app)
      .post(`/api/dev/workouts/${WORKOUT_ID}/operations`)
      .send({ protocolVersion: 1, operations: [changedLog] });
    expect(conflict.status).toBe(409);
    expect((conflict.body as ApiResponse).error?.details).toEqual(
      expect.objectContaining({
        results: [expect.objectContaining({ error: expect.objectContaining({ reason: 'payload_mismatch' }) })],
      })
    );
    expect((await db.collection('dev_workout_sets').doc(SET_ID).get()).data()?.['actual_reps']).toBe(11);

    const complete = makeOperation(
      'complete',
      { completedAt: '2026-12-29T12:45:00.000Z', confirmedRemainingSets: true },
      {
        operationId: 'offline-it-op-complete-1',
        workoutId: WORKOUT_ID,
        attemptId: 'offline-it-attempt-1',
        localSequence: 3,
        expectedRevision: 2,
      }
    );
    const firstComplete = await request(app)
      .post(`/api/dev/workouts/${WORKOUT_ID}/operations`)
      .send({ protocolVersion: 1, operations: [complete] });
    expect(firstComplete.status).toBe(200);
    const completeReceipt = (firstComplete.body as ApiResponse<OfflineWorkoutOperationsResponse>).data?.results[0]?.receipt;
    expect(completeReceipt?.revision).toBe(3);
    expect(completeReceipt?.effects).toHaveLength(4);
    expect(completeReceipt?.completedAt).toBe('2026-12-29T12:45:00.000Z');

    const replayComplete = await request(app)
      .post(`/api/dev/workouts/${WORKOUT_ID}/operations`)
      .send({ protocolVersion: 1, operations: [complete] });
    expect(replayComplete.status).toBe(200);
    const replayCompleteBody = replayComplete.body as ApiResponse<OfflineWorkoutOperationsResponse>;
    expect(replayCompleteBody.data?.results[0]?.status).toBe('replayed');
    expect(replayCompleteBody.data?.results[0]?.receipt).toEqual(completeReceipt);

    const effects = await db
      .collection('dev_workout_offline_effects')
      .where('workoutId', '==', WORKOUT_ID)
      .get();
    expect(effects.size).toBe(4);
    const completedWorkout = await db.collection('dev_workouts').doc(WORKOUT_ID).get();
    expect(completedWorkout.data()?.['status']).toBe('completed');
    expect(completedWorkout.data()?.['completed_at']).toBe('2026-12-29T12:45:00.000Z');

    const receiptLookup = await request(app).get(
      `/api/dev/workouts/${WORKOUT_ID}/operations/offline-it-op-complete-1?installationId=${INSTALLATION_ID}&environment=dev&pairingId=${PAIRING_ID}`
    );
    expect(receiptLookup.status).toBe(200);
    expect((receiptLookup.body as ApiResponse<OfflineWorkoutReceipt>).data).toEqual(completeReceipt);
    expect(logReceipt?.operationId).toBe('offline-it-op-log-1');

    const wrongScopeLookup = await request(app).get(
      `/api/dev/workouts/${WORKOUT_ID}/operations/offline-it-op-complete-1?installationId=${INSTALLATION_ID}&environment=dev&pairingId=other-pairing`
    );
    expect(wrongScopeLookup.status).toBe(409);
  });

  it('fences legacy workout and set mutations after an offline start', async () => {
    const pkg = await preparePackage(SECOND_WORKOUT_ID);
    const start = startOperation(pkg, 'offline-it-attempt-2', 'offline-it-op-start-2');
    const started = await request(app)
      .post(`/api/dev/workouts/${SECOND_WORKOUT_ID}/operations`)
      .send({ protocolVersion: 1, operations: [start] });
    expect(started.status).toBe(200);

    const legacyComplete = await request(app).put(`/api/dev/workouts/${SECOND_WORKOUT_ID}/complete`);
    expect(legacyComplete.status).toBe(409);
    const legacyUpdate = await request(app)
      .put(`/api/dev/workouts/${SECOND_WORKOUT_ID}`)
      .send({ status: 'completed' });
    expect(legacyUpdate.status).toBe(409);
    const legacyLog = await request(app)
      .put(`/api/dev/workout-sets/${SECOND_SET_ID}/log`)
      .send({ actual_reps: 10, actual_weight: 100 });
    expect(legacyLog.status).toBe(409);

    const set = await db.collection('dev_workout_sets').doc(SECOND_SET_ID).get();
    expect(set.data()?.['status']).toBe('pending');
    const workout = await db.collection('dev_workouts').doc(SECOND_WORKOUT_ID).get();
    expect(workout.data()?.['status']).toBe('in_progress');
  });
});
