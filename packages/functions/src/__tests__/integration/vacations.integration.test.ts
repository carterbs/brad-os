/**
 * Integration tests for vacation policy persistence and training projections.
 * Run with: npm run test:integration:emulator
 */

import { afterEach, beforeAll, describe, expect, it } from 'vitest';
import type { ApiResponse } from '../utils/index.js';
import type { VacationPreview, VacationSnapshot } from '../../types/vacation.js';
import { HEALTH_URL, integrationApiUrl } from './api-config.js';

const VACATIONS_URL = integrationApiUrl('vacations');
const WORKOUTS_URL = integrationApiUrl('workouts');
const TRAINING_URL = integrationApiUrl('training');
const MESOCYCLES_URL = integrationApiUrl('mesocycles');
const PLANS_URL = integrationApiUrl('plans');
const EXERCISES_URL = integrationApiUrl('exercises');

interface Workout {
  id: string;
  scheduled_date: string;
  status: string;
  vacation_pause?: {
    windowId: string;
    revision: number;
    scope: 'training';
    startDate: string;
    lastAwayDate: string;
  };
}

interface CreatedResources {
  mesocycles: string[];
  plans: string[];
  exercises: string[];
}

const created: CreatedResources = { mesocycles: [], plans: [], exercises: [] };

async function checkApiRunning(): Promise<boolean> {
  try {
    return (await fetch(HEALTH_URL)).ok;
  } catch {
    return false;
  }
}

function addDays(day: string, count: number): string {
  const [year, month, date] = day.split('-').map(Number);
  return new Date(Date.UTC(year ?? 0, (month ?? 1) - 1, (date ?? 1) + count))
    .toISOString()
    .slice(0, 10);
}

function payload<T>(body: ApiResponse<T>, label: string): T {
  if (body.data === undefined) {
    throw new Error(`${label} did not return data: ${body.error?.message ?? 'unknown error'}`);
  }
  return body.data;
}

async function readSnapshot(): Promise<VacationSnapshot> {
  const response = await fetch(VACATIONS_URL);
  const body = (await response.json()) as ApiResponse<VacationSnapshot>;
  return payload(body, 'Vacation snapshot');
}

async function cancelFutureWindows(): Promise<void> {
  const snapshot = await readSnapshot();
  let revision = snapshot.revision;
  for (const window of snapshot.windows) {
    if (window.startDate < snapshot.planningDate) continue;
    const response = await fetch(VACATIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        action: 'cancel',
        windowId: window.id,
        effectiveDate: snapshot.planningDate,
        expectedRevision: revision,
        mutationId: `cleanup-${snapshot.revision}-${window.id}`,
      }),
    });
    const body = (await response.json()) as ApiResponse<VacationSnapshot>;
    if (response.ok && body.success) revision = payload(body, 'Vacation cancellation').revision;
  }
}

async function cleanupResources(): Promise<void> {
  await cancelFutureWindows();
  for (const id of created.mesocycles) {
    await fetch(`${MESOCYCLES_URL}/${id}/cancel`, { method: 'PUT' }).catch(() => undefined);
  }
  for (const id of created.plans) {
    await fetch(`${PLANS_URL}/${id}`, { method: 'DELETE' }).catch(() => undefined);
  }
  for (const id of created.exercises) {
    await fetch(`${EXERCISES_URL}/${id}`, { method: 'DELETE' }).catch(() => undefined);
  }
  created.mesocycles.length = 0;
  created.plans.length = 0;
  created.exercises.length = 0;
}

async function createWorkoutOn(day: string): Promise<Workout> {
  const exerciseResponse = await fetch(EXERCISES_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ name: `Vacation exercise ${Date.now()}`, weight_increment: 5 }),
  });
  const exercise = (await exerciseResponse.json()) as ApiResponse<{ id: string }>;
  const exerciseId = payload(exercise, 'Exercise creation').id;
  created.exercises.push(exerciseId);

  const planResponse = await fetch(PLANS_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ name: `Vacation plan ${Date.now()}`, duration_weeks: 2 }),
  });
  const plan = (await planResponse.json()) as ApiResponse<{ id: string }>;
  const planId = payload(plan, 'Plan creation').id;
  created.plans.push(planId);

  const dayOfWeek = new Date(`${day}T00:00:00.000Z`).getUTCDay();
  const dayResponse = await fetch(`${PLANS_URL}/${planId}/days`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ day_of_week: dayOfWeek, name: 'Away day', sort_order: 0 }),
  });
  const planDay = (await dayResponse.json()) as ApiResponse<{ id: string }>;
  const planDayId = payload(planDay, 'Plan day creation').id;
  await fetch(`${PLANS_URL}/${planId}/days/${planDayId}/exercises`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      exercise_id: exerciseId,
      sets: 2,
      reps: 8,
      weight: 50,
      rest_seconds: 60,
      sort_order: 0,
    }),
  });

  const mesocycleResponse = await fetch(MESOCYCLES_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ plan_id: planId, start_date: day, duration_weeks: 1 }),
  });
  const mesocycle = (await mesocycleResponse.json()) as ApiResponse<{ id: string }>;
  const mesocycleId = payload(mesocycle, 'Mesocycle creation').id;
  created.mesocycles.push(mesocycleId);
  await fetch(`${MESOCYCLES_URL}/${mesocycleId}/start`, { method: 'PUT' });

  const scheduleResponse = await fetch(
    `${WORKOUTS_URL}/schedule?startDate=${day}&endDate=${addDays(day, 7)}`
  );
  const schedule = (await scheduleResponse.json()) as ApiResponse<Workout[]>;
  const workout = payload(schedule, 'Workout schedule').find((item) => item.scheduled_date === day);
  if (workout === undefined) throw new Error('Expected generated workout');
  return workout;
}

describe('Vacations API', () => {
  beforeAll(async () => {
    if (!(await checkApiRunning())) {
      throw new Error('Vacation integration tests require the standalone API and Firestore emulator');
    }
  });

  afterEach(async () => {
    await cleanupResources();
  });

  it('previews, saves once under concurrent duplicate mutation IDs, and reads back confirmed state', async () => {
    await cancelFutureWindows();
    const before = await readSnapshot();
    const start = addDays(before.planningDate, 60);
    const last = addDays(start, 8);
    const request = {
      action: 'create',
      expectedRevision: before.revision,
      mutationId: `vacation-create-${Date.now()}`,
      startDate: start,
      lastAwayDate: last,
      scopes: ['training', 'meals'],
    };

    const previewResponse = await fetch(`${VACATIONS_URL}/preview`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ action: 'create', startDate: start, lastAwayDate: last, scopes: ['training', 'meals'] }),
    });
    const preview = (await previewResponse.json()) as ApiResponse<VacationPreview>;
    expect(previewResponse.status).toBe(200);
    expect(payload(preview, 'Vacation preview')).toMatchObject({ days: 9, returnDate: addDays(last, 1) });
    expect((await readSnapshot()).revision).toBe(before.revision);

    const [firstResponse, duplicateResponse] = await Promise.all([
      fetch(VACATIONS_URL, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(request),
      }),
      fetch(VACATIONS_URL, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(request),
      }),
    ]);
    const first = (await firstResponse.json()) as ApiResponse<VacationSnapshot>;
    const duplicate = (await duplicateResponse.json()) as ApiResponse<VacationSnapshot>;
    expect(firstResponse.status).toBe(200);
    expect(duplicateResponse.status).toBe(200);
    const firstSnapshot = payload(first, 'First vacation mutation');
    const duplicateSnapshot = payload(duplicate, 'Duplicate vacation mutation');
    expect(firstSnapshot.revision).toBe(before.revision + 1);
    expect(duplicateSnapshot).toEqual(firstSnapshot);

    const saved = await readSnapshot();
    expect(saved.revision).toBe(before.revision + 1);
    expect(saved.windows.filter((window) => window.startDate === start)).toHaveLength(1);
  });

  it('rejects invalid and overlapping windows and resolves concurrent revisions with one winner', async () => {
    await cancelFutureWindows();
    const before = await readSnapshot();
    const start = addDays(before.planningDate, 100);
    const last = addDays(start, 4);
    const baseResponse = await fetch(VACATIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        action: 'create',
        expectedRevision: before.revision,
        mutationId: `vacation-base-${Date.now()}`,
        startDate: start,
        lastAwayDate: last,
        scopes: ['training', 'meals'],
      }),
    });
    const base = (await baseResponse.json()) as ApiResponse<VacationSnapshot>;
    expect(baseResponse.status).toBe(200);
    const baseSnapshot = payload(base, 'Base vacation mutation');
    const window = baseSnapshot.windows.find((item) => item.startDate === start);
    if (window === undefined) throw new Error('Expected saved vacation window');

    const overlap = await fetch(`${VACATIONS_URL}/preview`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        action: 'create',
        startDate: addDays(start, 1),
        lastAwayDate: addDays(last, 1),
        scopes: ['training'],
      }),
    });
    expect(overlap.status).toBe(400);

    const [trainingResponse, mealsResponse] = await Promise.all([
      fetch(VACATIONS_URL, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          action: 'update',
          windowId: window.id,
          scopes: ['training'],
          expectedRevision: baseSnapshot.revision,
          mutationId: `vacation-training-${Date.now()}`,
        }),
      }),
      fetch(VACATIONS_URL, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          action: 'update',
          windowId: window.id,
          scopes: ['meals'],
          expectedRevision: baseSnapshot.revision,
          mutationId: `vacation-meals-${Date.now()}`,
        }),
      }),
    ]);
    const statuses = [trainingResponse.status, mealsResponse.status].sort();
    expect(statuses).toEqual([200, 409]);
    const conflict = trainingResponse.status === 409
      ? (await trainingResponse.json()) as { error: { details: { currentRevision: number } } }
      : (await mealsResponse.json()) as { error: { details: { currentRevision: number } } };
    expect(conflict.error.details.currentRevision).toBe(baseSnapshot.revision + 1);

    const latest = await readSnapshot();
    expect(latest.revision).toBe(baseSnapshot.revision + 1);
    expect(latest.windows.find((item) => item.id === window.id)?.scopes).toHaveLength(1);
  });

  it('keeps workout instances intact, projects paused calendar entries, and blocks default starts', async () => {
    await cancelFutureWindows();
    const before = await readSnapshot();
    const awayDay = addDays(before.planningDate, 20);
    const workout = await createWorkoutOn(awayDay);
    const createdResponse = await fetch(VACATIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        action: 'create',
        expectedRevision: before.revision,
        mutationId: `vacation-training-only-${Date.now()}`,
        startDate: awayDay,
        lastAwayDate: awayDay,
        scopes: ['training'],
      }),
    });
    const vacation = (await createdResponse.json()) as ApiResponse<VacationSnapshot>;
    expect(createdResponse.status).toBe(200);

    const detailResponse = await fetch(`${WORKOUTS_URL}/${workout.id}`);
    const detail = (await detailResponse.json()) as ApiResponse<Workout>;
    expect(payload(detail, 'Workout detail')).toMatchObject({
      id: workout.id,
      scheduled_date: awayDay,
      status: 'pending',
      vacation_pause: { startDate: awayDay, scope: 'training' },
    });

    const calendarResponse = await fetch(
      `${TRAINING_URL}/calendar?from=${awayDay}&to=${awayDay}`
    );
    const calendar = (await calendarResponse.json()) as ApiResponse<{
      entries: Array<{ status: string; credit: number; adherence: string }>;
    }>;
    expect(payload(calendar, 'Training calendar').entries.find((entry) => entry.status === 'paused')).toMatchObject({
      status: 'paused',
      credit: 0,
      adherence: 'excluded',
    });

    const startResponse = await fetch(`${WORKOUTS_URL}/${workout.id}/start`, { method: 'PUT' });
    expect(startResponse.status).toBe(409);
    const optInResponse = await fetch(`${WORKOUTS_URL}/${workout.id}/start`, {
      method: 'PUT',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        allowPaused: true,
        expectedVacationRevision: payload(vacation, 'Vacation creation').revision,
      }),
    });
    expect(optInResponse.status).toBe(409);
    const afterStart = (await (await fetch(`${WORKOUTS_URL}/${workout.id}`)).json()) as ApiResponse<Workout>;
    expect(payload(afterStart, 'Workout after start rejection')).toMatchObject({ status: 'pending', scheduled_date: awayDay });
  });

  it('serializes concurrent vacation activation and exact workout start without corruption', async () => {
    await cancelFutureWindows();
    const before = await readSnapshot();
    const awayDay = addDays(before.planningDate, 25);
    const workout = await createWorkoutOn(awayDay);

    const [vacationResponse, startResponse] = await Promise.all([
      fetch(VACATIONS_URL, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          action: 'create',
          expectedRevision: before.revision,
          mutationId: `vacation-race-${Date.now()}`,
          startDate: awayDay,
          lastAwayDate: awayDay,
          scopes: ['training'],
        }),
      }),
      fetch(`${WORKOUTS_URL}/${workout.id}/start`, { method: 'PUT' }),
    ]);
    expect(vacationResponse.status).toBe(200);
    expect([200, 409]).toContain(startResponse.status);

    const detail = (await (await fetch(`${WORKOUTS_URL}/${workout.id}`)).json()) as ApiResponse<Workout>;
    const finalWorkout = payload(detail, 'Raced workout');
    expect(finalWorkout.id).toBe(workout.id);
    expect(finalWorkout.scheduled_date).toBe(awayDay);
    if (startResponse.status === 409) {
      expect(finalWorkout).toMatchObject({ status: 'pending' });
      expect(finalWorkout.vacation_pause).toBeDefined();
    } else {
      expect(finalWorkout.status).toBe('in_progress');
    }

    const scheduleResponse = await fetch(
      `${WORKOUTS_URL}/schedule?startDate=${awayDay}&endDate=${awayDay}`
    );
    const schedule = (await scheduleResponse.json()) as ApiResponse<Workout[]>;
    expect(payload(schedule, 'Raced workout schedule').filter((item) => item.id === workout.id)).toHaveLength(1);
  });
});
