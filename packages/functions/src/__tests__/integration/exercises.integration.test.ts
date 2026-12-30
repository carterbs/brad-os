/**
 * Integration Tests for Exercises API
 *
 * These tests run against the standalone API backed by the Firestore emulator.
 * Run with: npm run test:integration:emulator
 */

import { describe, it, expect, beforeAll } from 'vitest';
import { getFirestoreDb } from '../../firebase.js';
import type { PreviousExerciseSession } from '../../shared.js';
import { type ApiResponse, createExercise, createWorkout, createWorkoutSet } from '../utils/index.js';
import { HEALTH_URL, integrationApiUrl } from './api-config.js';

const EXERCISES_URL = integrationApiUrl('exercises');

interface Exercise {
  id: string;
  name: string;
  weight_increment: number;
  is_custom: boolean;
  created_at: string;
  updated_at: string;
}

interface ApiError {
  success: boolean;
  error: {
    code: string;
    message: string;
  };
}

async function checkApiRunning(): Promise<boolean> {
  try {
    const response = await fetch(HEALTH_URL);
    return response.ok;
  } catch {
    return false;
  }
}

describe('Exercises API (Integration)', () => {
  beforeAll(async () => {
    const isRunning = await checkApiRunning();
    if (!isRunning) {
      throw new Error(
        'Standalone integration API is not running.\n' +
          'Run the suite with: npm run test:integration:emulator'
      );
    }
  });

  it('should create and retrieve an exercise', async () => {
    // Create exercise
    const createResponse = await fetch(EXERCISES_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        name: 'Integration Test Exercise',
        weight_increment: 5,
      }),
    });

    expect(createResponse.status).toBe(201);
    const createResult = (await createResponse.json()) as ApiResponse<Exercise>;
    expect(createResult.success).toBe(true);
    expect(createResult.data.name).toBe('Integration Test Exercise');
    expect(createResult.data.weight_increment).toBe(5);
    expect(createResult.data.is_custom).toBe(true);
    expect(createResult.data.id).toBeDefined();

    const exerciseId = createResult.data.id;

    // Retrieve exercise
    const getResponse = await fetch(`${EXERCISES_URL}/${exerciseId}`);
    expect(getResponse.status).toBe(200);
    const getResult = (await getResponse.json()) as ApiResponse<Exercise>;
    expect(getResult.success).toBe(true);
    expect(getResult.data.id).toBe(exerciseId);
    expect(getResult.data.name).toBe('Integration Test Exercise');

    // Clean up
    const deleteResponse = await fetch(`${EXERCISES_URL}/${exerciseId}`, {
      method: 'DELETE',
    });
    expect(deleteResponse.status).toBe(200);
  });

  it('should list all exercises', async () => {
    const response = await fetch(EXERCISES_URL);
    expect(response.status).toBe(200);

    const result = (await response.json()) as ApiResponse<Exercise[]>;
    expect(result.success).toBe(true);
    expect(Array.isArray(result.data)).toBe(true);
  });

  it('should update an exercise', async () => {
    // Create
    const createResponse = await fetch(EXERCISES_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name: 'Update Test', weight_increment: 2.5 }),
    });
    const createResult = (await createResponse.json()) as ApiResponse<Exercise>;
    const exerciseId = createResult.data.id;

    // Update
    const updateResponse = await fetch(`${EXERCISES_URL}/${exerciseId}`, {
      method: 'PUT',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name: 'Updated Name', weight_increment: 10 }),
    });
    expect(updateResponse.status).toBe(200);

    const updateResult = (await updateResponse.json()) as ApiResponse<Exercise>;
    expect(updateResult.data.name).toBe('Updated Name');
    expect(updateResult.data.weight_increment).toBe(10);

    // Clean up
    await fetch(`${EXERCISES_URL}/${exerciseId}`, { method: 'DELETE' });
  });

  it('should return 404 for non-existent exercise', async () => {
    const response = await fetch(`${EXERCISES_URL}/non-existent-id`);
    expect(response.status).toBe(404);

    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('NOT_FOUND');
  });

  it('reads the latest logged session with set states and leaves exercise history unchanged', async () => {
    const createResponse = await fetch(EXERCISES_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name: `Previous Session ${Date.now()}`, weight_increment: 2.5 }),
    });
    expect(createResponse.status).toBe(201);
    const createResult = (await createResponse.json()) as ApiResponse<Exercise>;
    const exerciseId = createResult.data.id;
    const suffix = `${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
    const workoutIds = {
      logged: `logged-${suffix}`,
      skipped: `skipped-${suffix}`,
      current: `current-${suffix}`,
      pending: `pending-${suffix}`,
    };
    const setIds = {
      loggedFirst: `logged-1-${suffix}`,
      loggedSecond: `logged-2-${suffix}`,
      loggedFourth: `logged-4-${suffix}`,
      skippedFirst: `skipped-1-${suffix}`,
      skippedSecond: `skipped-2-${suffix}`,
      currentFirst: `current-1-${suffix}`,
      pendingFirst: `pending-1-${suffix}`,
    };
    const db = getFirestoreDb();
    const workouts = db.collection('dev_workouts');
    const workoutSets = db.collection('dev_workout_sets');

    try {
      const workoutRecords = [
        { id: workoutIds.logged, scheduled_date: '2026-12-01', completed_at: '2026-12-01T09:00:00.000Z', status: 'completed' },
        { id: workoutIds.skipped, scheduled_date: '2026-12-10', completed_at: '2026-12-10T09:30:00.000Z', status: 'completed' },
        { id: workoutIds.current, scheduled_date: '2026-12-11', completed_at: '2026-12-11T10:00:00.000Z', status: 'completed' },
        { id: workoutIds.pending, scheduled_date: '2026-12-12', completed_at: null, status: 'in_progress' },
      ];
      for (const workout of workoutRecords) {
        await workouts.doc(workout.id).set({
          mesocycle_id: `meso-${suffix}`,
          plan_day_id: `day-${suffix}`,
          week_number: 1,
          scheduled_date: workout.scheduled_date,
          status: workout.status,
          started_at: `${workout.scheduled_date}T08:00:00.000Z`,
          completed_at: workout.completed_at,
        });
      }

      const setRecords = [
        { id: setIds.loggedFirst, workout_id: workoutIds.logged, set_number: 1, status: 'completed', actual_weight: 0, actual_reps: 8 },
        { id: setIds.loggedSecond, workout_id: workoutIds.logged, set_number: 2, status: 'skipped', actual_weight: null, actual_reps: null },
        { id: setIds.loggedFourth, workout_id: workoutIds.logged, set_number: 4, status: 'completed', actual_weight: 112.5, actual_reps: 6 },
        { id: setIds.skippedFirst, workout_id: workoutIds.skipped, set_number: 1, status: 'skipped', actual_weight: null, actual_reps: null },
        { id: setIds.skippedSecond, workout_id: workoutIds.skipped, set_number: 2, status: 'skipped', actual_weight: null, actual_reps: null },
        { id: setIds.currentFirst, workout_id: workoutIds.current, set_number: 1, status: 'completed', actual_weight: 999, actual_reps: 1 },
        { id: setIds.pendingFirst, workout_id: workoutIds.pending, set_number: 1, status: 'completed', actual_weight: 1000, actual_reps: 1 },
      ];
      for (const set of setRecords) {
        await workoutSets.doc(set.id).set({
          workout_id: set.workout_id,
          exercise_id: exerciseId,
          set_number: set.set_number,
          target_reps: 10,
          target_weight: 135,
          status: set.status,
          actual_weight: set.actual_weight,
          actual_reps: set.actual_reps,
        });
      }

      const comparisonResponse = await fetch(
        `${EXERCISES_URL}/${exerciseId}/previous-session?exclude_workout_id=${workoutIds.current}`
      );
      expect(comparisonResponse.status).toBe(200);
      const comparison = (await comparisonResponse.json()) as ApiResponse<{
        exercise_id: string;
        workout_id: string;
        completed_at: string | null;
        started_at: string | null;
        scheduled_date: string;
        sets: Array<{ set_number: number; status: string; actual_weight: number | null; actual_reps: number | null }>;
      } | null>;
      expect(comparison.data?.exercise_id).toBe(exerciseId);
      expect(comparison.data?.workout_id).toBe(workoutIds.pending);
      expect(comparison.data?.completed_at).toBeNull();
      expect(comparison.data?.started_at).toBe('2026-12-12T08:00:00.000Z');
      expect(comparison.data?.scheduled_date).toBe('2026-12-12');
      expect(comparison.data?.sets).toEqual([
        { set_number: 1, status: 'completed', actual_weight: 1000, actual_reps: 1 },
      ]);

      const historyResponse = await fetch(`${EXERCISES_URL}/${exerciseId}/history`);
      expect(historyResponse.status).toBe(200);
      const history = (await historyResponse.json()) as ApiResponse<{
        entries: Array<{ workout_id: string; sets: Array<{ weight: number; reps: number }> }>;
        personal_record: { weight: number; reps: number; date: string } | null;
      }>;
      expect(history.data.entries).toEqual([
        {
          workout_id: workoutIds.logged,
          date: '2026-12-01T09:00:00.000Z',
          week_number: 1,
          mesocycle_id: `meso-${suffix}`,
          sets: [
            { set_number: 1, weight: 0, reps: 8 },
            { set_number: 4, weight: 112.5, reps: 6 },
          ],
          best_weight: 112.5,
          best_set_reps: 6,
        },
        {
          workout_id: workoutIds.current,
          date: '2026-12-11T10:00:00.000Z',
          week_number: 1,
          mesocycle_id: `meso-${suffix}`,
          sets: [{ set_number: 1, weight: 999, reps: 1 }],
          best_weight: 999,
          best_set_reps: 1,
        },
      ]);
      expect(history.data.personal_record).toEqual({
        weight: 999,
        reps: 1,
        date: '2026-12-11T10:00:00.000Z',
      });
    } finally {
      await Promise.all(Object.values(setIds).map((id) => workoutSets.doc(id).delete()));
      await Promise.all(Object.values(workoutIds).map((id) => workouts.doc(id).delete()));
      await fetch(`${EXERCISES_URL}/${exerciseId}`, { method: 'DELETE' });
    }
  });

  it('batches previous sessions in request order and excludes the current workout for every lift', async () => {
    const db = getFirestoreDb();
    const press = createExercise();
    const row = createExercise({ name: 'Row' });
    const firstTime = createExercise({ name: 'First time' });
    const previous = createWorkout({ scheduled_date: '2026-12-01', status: 'in_progress' });
    const current = createWorkout({ scheduled_date: '2026-12-10', status: 'in_progress' });
    const logged = { status: 'completed', actual_reps: 8 } as const;
    const sets = [
      createWorkoutSet({ ...logged, workout_id: previous.id, exercise_id: press.id, actual_weight: 0 }),
      createWorkoutSet({ ...logged, workout_id: previous.id, exercise_id: row.id, actual_weight: 75 }),
      createWorkoutSet({ ...logged, workout_id: current.id, exercise_id: press.id, actual_weight: 100 }),
      createWorkoutSet({ ...logged, workout_id: current.id, exercise_id: firstTime.id, actual_weight: 50 }),
    ];
    const seed = db.batch();
    const cleanup = db.batch();
    for (const [collection, records] of [
      ['dev_exercises', [press, row, firstTime]],
      ['dev_workouts', [previous, current]],
      ['dev_workout_sets', sets],
    ] as const) {
      for (const { id, ...data } of records) {
        const ref = db.collection(collection).doc(id);
        seed.set(ref, data);
        cleanup.delete(ref);
      }
    }
    await seed.commit();
    try {
      const singles = await Promise.all([row, firstTime, press].map(async ({ id }) => {
        const response = await fetch(
          `${EXERCISES_URL}/${id}/previous-session?exclude_workout_id=${current.id}`
        );
        expect(response.status).toBe(200);
        const result = (await response.json()) as ApiResponse<PreviousExerciseSession | null>;
        return { exercise_id: id, session: result.data };
      }));
      expect(singles).toMatchObject([
        { session: { workout_id: previous.id, sets: [{ actual_weight: 75 }] } },
        { session: null },
        { session: { workout_id: previous.id, sets: [{ actual_weight: 0 }] } },
      ]);

      const response = await fetch(`${EXERCISES_URL}/previous-sessions`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          exercise_ids: [row.id, firstTime.id, row.id, press.id],
          exclude_workout_id: current.id,
        }),
      });
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ success: true, data: singles });
    } finally {
      await cleanup.commit();
    }
  });

  it('should validate exercise creation', async () => {
    // Empty name should fail
    const response = await fetch(EXERCISES_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name: '', weight_increment: 5 }),
    });

    expect(response.status).toBe(400);
    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });
});
