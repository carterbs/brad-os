/**
 * Integration Tests for Mesocycles API
 *
 * These tests run against the standalone API backed by the Firestore emulator.
 * Run with: npm run test:integration:emulator
 */

import { describe, it, expect, beforeAll, afterEach } from 'vitest';
import { type ApiResponse } from '../utils/index.js';
import { HEALTH_URL, integrationApiUrl } from './api-config.js';

const MESOCYCLES_URL = integrationApiUrl('mesocycles');
const PLANS_URL = integrationApiUrl('plans');
const EXERCISES_URL = integrationApiUrl('exercises');

interface Mesocycle {
  id: string;
  plan_id: string;
  start_date: string;
  end_date: string;
  current_week: number;
  status: 'active' | 'completed' | 'cancelled';
  created_at: string;
  updated_at: string;
}

interface MesocycleWithDetails extends Mesocycle {
  plan_name: string;
  weeks: Array<{
    week_number: number;
    is_deload: boolean;
    workouts: Array<{
      id: string;
      status: string;
      scheduled_date: string;
    }>;
  }>;
}

interface Plan {
  id: string;
  name: string;
  duration_weeks: number;
}

interface PlanDay {
  id: string;
  plan_id: string;
}

interface ApiError {
  success: boolean;
  error: {
    code: string;
    message: string;
  };
}

// Track created resources for cleanup
const createdPlans: string[] = [];
const createdExercises: string[] = [];
const createdMesocycles: string[] = [];

async function checkApiRunning(): Promise<boolean> {
  try {
    const response = await fetch(HEALTH_URL);
    return response.ok;
  } catch {
    return false;
  }
}

function getTestStartDate(): string {
  const date = new Date();
  date.setDate(date.getDate() + 7); // Start a week from now
  const dateStr = date.toISOString().split('T')[0];
  if (dateStr === undefined || dateStr === '') {
    throw new Error('Failed to generate date string');
  }
  return dateStr;
}

async function createTestExercise(): Promise<string> {
  const response = await fetch(EXERCISES_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      name: `Test Exercise ${Date.now()}`,
      weight_increment: 5,
    }),
  });
  const result = (await response.json()) as ApiResponse<{ id: string }>;
  createdExercises.push(result.data.id);
  return result.data.id;
}

async function createTestPlanWithDays(): Promise<{
  planId: string;
  dayId: string;
}> {
  // Create exercise first
  const exerciseId = await createTestExercise();

  // Create plan
  const planResponse = await fetch(PLANS_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      name: `Test Plan ${Date.now()}`,
      duration_weeks: 6,
    }),
  });
  const planResult = (await planResponse.json()) as ApiResponse<Plan>;
  const planId = planResult.data.id;
  createdPlans.push(planId);

  // Create plan day
  const dayResponse = await fetch(`${PLANS_URL}/${planId}/days`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      day_of_week: 1,
      name: 'Monday',
      sort_order: 0,
    }),
  });
  const dayResult = (await dayResponse.json()) as ApiResponse<PlanDay>;
  const dayId = dayResult.data.id;

  // Add exercise to day
  await fetch(`${PLANS_URL}/${planId}/days/${dayId}/exercises`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      exercise_id: exerciseId,
      sets: 3,
      reps: 10,
      weight: 50,
      rest_seconds: 90,
      sort_order: 0,
    }),
  });

  return { planId, dayId };
}

async function cleanup(): Promise<void> {
  // Cancel any active mesocycles first
  for (const id of createdMesocycles) {
    try {
      await fetch(`${MESOCYCLES_URL}/${id}/cancel`, { method: 'PUT' });
    } catch {
      // Ignore errors during cleanup
    }
  }
  createdMesocycles.length = 0;

  // Delete plans
  for (const id of createdPlans) {
    try {
      await fetch(`${PLANS_URL}/${id}`, { method: 'DELETE' });
    } catch {
      // Ignore errors during cleanup
    }
  }
  createdPlans.length = 0;

  // Delete exercises
  for (const id of createdExercises) {
    try {
      await fetch(`${EXERCISES_URL}/${id}`, { method: 'DELETE' });
    } catch {
      // Ignore errors during cleanup
    }
  }
  createdExercises.length = 0;
}

async function startMesocycle(id: string): Promise<Mesocycle> {
  const response = await fetch(`${MESOCYCLES_URL}/${id}/start`, {
    method: 'PUT',
  });
  if (!response.ok) {
    throw new Error(`Failed to start mesocycle ${id}: ${response.status}`);
  }
  const result = (await response.json()) as ApiResponse<Mesocycle>;
  return result.data;
}

describe('Mesocycles API (Integration)', () => {
  beforeAll(async () => {
    const isRunning = await checkApiRunning();
    if (!isRunning) {
      throw new Error(
        'Standalone integration API is not running.\n' +
          'Run the suite with: npm run test:integration:emulator'
      );
    }
  });

  afterEach(async () => {
    await cleanup();
  });

  it('atomically edits a day in a four-week block and preserves started workouts', async () => {
    const { planId, dayId } = await createTestPlanWithDays();
    const resource = `${PLANS_URL}/${planId}/days/${dayId}/definition`;
    const headers = { 'Content-Type': 'application/json' };
    const original = await (await fetch(resource)).json() as ApiResponse<Record<string, unknown>>;
    const rejected = await fetch(resource, { method: 'PUT', headers,
      body: JSON.stringify({ ...original.data, exercises: [{ exercise_id: 'missing-exercise' }] }) });
    expect(rejected.status).toBe(404);
    expect(await (await fetch(resource)).json()).toEqual(original);

    const creation = await fetch(MESOCYCLES_URL, { method: 'POST', headers, body: JSON.stringify({
      plan_id: planId, start_date: getTestStartDate(), duration_weeks: 4,
    }) });
    expect(creation.status).toBe(201);
    const { data: block } = await creation.json() as ApiResponse<Mesocycle>;
    createdMesocycles.push(block.id);
    expect((await fetch(`${MESOCYCLES_URL}/${block.id}/start`, { method: 'PUT' })).status).toBe(200);
    const details = await (await fetch(`${MESOCYCLES_URL}/${block.id}`)).json() as ApiResponse<MesocycleWithDetails>;
    expect(details.data.weeks.map((week) => week.is_deload)).toEqual([false, false, false, true]);
    const sessions = details.data.weeks.map((week) => week.workouts[0].id);
    const movedUrl = integrationApiUrl(`workouts/${sessions[1]}`);
    const move = (url: string, date: string): Promise<Response> => fetch(`${url}/reschedule`, {
      method: 'PUT', headers, body: JSON.stringify({ scheduled_date: date }),
    });
    const beforeMove = (await (await fetch(movedUrl)).json() as ApiResponse<Record<string, unknown>>).data;
    expect((await move(movedUrl, '2032-02-30')).status).toBe(400);
    expect((await move(integrationApiUrl('workouts/missing-workout'), '2032-02-29')).status).toBe(404);
    for (let attempt = 0; attempt < 2; attempt++) {
      expect((await move(movedUrl, '2032-02-29')).status).toBe(200);
      const saved = await (await fetch(movedUrl)).json() as ApiResponse<Record<string, unknown>>;
      expect(saved.data).toEqual({ ...beforeMove, scheduled_date: '2032-02-29' });
    }
    const movedBlock = await (await fetch(`${MESOCYCLES_URL}/${block.id}`)).json() as ApiResponse<MesocycleWithDetails>;
    expect(movedBlock.data.weeks[1].workouts[0]).toMatchObject({
      id: sessions[1], scheduled_date: '2032-02-29', day_of_week: 0,
    });
    expect(movedBlock.data.weeks[0]).toEqual(details.data.weeks[0]);
    const started = integrationApiUrl(`workouts/${sessions[0]}`);
    expect((await fetch(`${started}/start`, { method: 'PUT' })).status).toBe(200);
    expect((await move(started, '2032-03-01')).status).toBe(409);
    const before = await (await fetch(started)).json() as ApiResponse<{ exercises: unknown[] }>;
    const replacement = await createTestExercise();
    const result = await fetch(resource, { method: 'PUT', headers,
      body: JSON.stringify({ ...original.data, exercises: [{ exercise_id: replacement, sets: 3 }] }) });
    expect(result.status).toBe(200);
    expect((await result.json() as ApiResponse<{ workout_ids: string[] }>).data.workout_ids).toEqual(sessions.slice(1));
    expect((await (await fetch(movedUrl)).json() as ApiResponse<{ scheduled_date: string }>).data.scheduled_date).toBe('2032-02-29');
    const after = await (await fetch(started)).json() as ApiResponse<{ exercises: unknown[] }>;
    expect(after.data.exercises).toEqual(before.data.exercises);
    const last = await (await fetch(integrationApiUrl(`workouts/${sessions[3]}`))).json() as
      ApiResponse<{ exercises: { exercise_id: string; total_sets: number }[] }>;
    expect(last.data.exercises).toMatchObject([{ exercise_id: replacement, total_sets: 2 }]);
  });

  it('should list all mesocycles', async () => {
    const response = await fetch(MESOCYCLES_URL);
    expect(response.status).toBe(200);

    const result = (await response.json()) as ApiResponse<Mesocycle[]>;
    expect(result.success).toBe(true);
    expect(Array.isArray(result.data)).toBe(true);
  });

  it('should create a mesocycle', async () => {
    const { planId } = await createTestPlanWithDays();
    const startDate = getTestStartDate();

    const response = await fetch(MESOCYCLES_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        plan_id: planId,
        start_date: startDate,
      }),
    });

    expect(response.status).toBe(201);
    const result = (await response.json()) as ApiResponse<Mesocycle>;
    expect(result.success).toBe(true);
    expect(result.data.plan_id).toBe(planId);
    expect(result.data.start_date).toBe(startDate);
    expect(result.data.status).toBe('pending');
    expect(result.data.current_week).toBe(1);

    createdMesocycles.push(result.data.id);
  });

  it('should get mesocycle by id with details', async () => {
    const { planId } = await createTestPlanWithDays();
    const startDate = getTestStartDate();

    // Create mesocycle
    const createResponse = await fetch(MESOCYCLES_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        plan_id: planId,
        start_date: startDate,
      }),
    });
    const createResult =
      (await createResponse.json()) as ApiResponse<Mesocycle>;
    const mesocycleId = createResult.data.id;
    createdMesocycles.push(mesocycleId);

    // Get by ID
    const getResponse = await fetch(`${MESOCYCLES_URL}/${mesocycleId}`);
    expect(getResponse.status).toBe(200);

    const getResult =
      (await getResponse.json()) as ApiResponse<MesocycleWithDetails>;
    expect(getResult.success).toBe(true);
    expect(getResult.data.id).toBe(mesocycleId);
    expect(getResult.data.plan_name).toBeDefined();
    expect(getResult.data.weeks).toBeDefined();
    expect(Array.isArray(getResult.data.weeks)).toBe(true);
  });

  it('should get active mesocycle', async () => {
    const { planId } = await createTestPlanWithDays();
    const startDate = getTestStartDate();

    // Create active mesocycle
    const createResponse = await fetch(MESOCYCLES_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        plan_id: planId,
        start_date: startDate,
      }),
    });
    const createResult =
      (await createResponse.json()) as ApiResponse<Mesocycle>;
    createdMesocycles.push(createResult.data.id);
    await startMesocycle(createResult.data.id);

    // Get active
    const activeResponse = await fetch(`${MESOCYCLES_URL}/active`);
    expect(activeResponse.status).toBe(200);

    const activeResult =
      (await activeResponse.json()) as ApiResponse<MesocycleWithDetails | null>;
    expect(activeResult.success).toBe(true);
    // Should have an active mesocycle (may be the one we just created or a pre-existing one)
    if (activeResult.data !== null) {
      expect(activeResult.data.status).toBe('active');
    }
  });

  it('should complete a mesocycle', async () => {
    const { planId } = await createTestPlanWithDays();
    const startDate = getTestStartDate();

    // Create mesocycle
    const createResponse = await fetch(MESOCYCLES_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        plan_id: planId,
        start_date: startDate,
      }),
    });
    const createResult =
      (await createResponse.json()) as ApiResponse<Mesocycle>;
    const mesocycleId = createResult.data.id;
    createdMesocycles.push(mesocycleId);
    await startMesocycle(mesocycleId);

    // Complete
    const completeResponse = await fetch(
      `${MESOCYCLES_URL}/${mesocycleId}/complete`,
      {
        method: 'PUT',
      }
    );
    expect(completeResponse.status).toBe(200);

    const completeResult =
      (await completeResponse.json()) as ApiResponse<Mesocycle>;
    expect(completeResult.success).toBe(true);
    expect(completeResult.data.status).toBe('completed');
  });

  it('should cancel a mesocycle', async () => {
    const { planId } = await createTestPlanWithDays();
    const startDate = getTestStartDate();

    // Create mesocycle
    const createResponse = await fetch(MESOCYCLES_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        plan_id: planId,
        start_date: startDate,
      }),
    });
    const createResult =
      (await createResponse.json()) as ApiResponse<Mesocycle>;
    const mesocycleId = createResult.data.id;
    createdMesocycles.push(mesocycleId);
    await startMesocycle(mesocycleId);

    // Cancel
    const cancelResponse = await fetch(
      `${MESOCYCLES_URL}/${mesocycleId}/cancel`,
      {
        method: 'PUT',
      }
    );
    expect(cancelResponse.status).toBe(200);

    const cancelResult =
      (await cancelResponse.json()) as ApiResponse<Mesocycle>;
    expect(cancelResult.success).toBe(true);
    expect(cancelResult.data.status).toBe('cancelled');
  });

  it('should return 404 for non-existent mesocycle', async () => {
    const response = await fetch(`${MESOCYCLES_URL}/non-existent-id`);
    expect(response.status).toBe(404);

    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('NOT_FOUND');
  });

  it('should return 404 when creating mesocycle with non-existent plan', async () => {
    const response = await fetch(MESOCYCLES_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        plan_id: 'non-existent-plan-id',
        start_date: getTestStartDate(),
      }),
    });

    expect(response.status).toBe(404);
    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('NOT_FOUND');
  });

  it('should prevent completing a non-active mesocycle', async () => {
    const { planId } = await createTestPlanWithDays();
    const startDate = getTestStartDate();

    // Create and cancel mesocycle
    const createResponse = await fetch(MESOCYCLES_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        plan_id: planId,
        start_date: startDate,
      }),
    });
    const createResult =
      (await createResponse.json()) as ApiResponse<Mesocycle>;
    const mesocycleId = createResult.data.id;
    createdMesocycles.push(mesocycleId);

    // Start and then cancel first
    await startMesocycle(mesocycleId);
    await fetch(`${MESOCYCLES_URL}/${mesocycleId}/cancel`, { method: 'PUT' });

    // Try to complete cancelled mesocycle
    const completeResponse = await fetch(
      `${MESOCYCLES_URL}/${mesocycleId}/complete`,
      {
        method: 'PUT',
      }
    );
    expect(completeResponse.status).toBe(400);

    const result = (await completeResponse.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });

  it('should validate mesocycle creation with invalid date format', async () => {
    const { planId } = await createTestPlanWithDays();

    const response = await fetch(MESOCYCLES_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        plan_id: planId,
        start_date: 'invalid-date',
      }),
    });

    expect(response.status).toBe(400);
    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });
});
