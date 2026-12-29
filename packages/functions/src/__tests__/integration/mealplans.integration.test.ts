/**
 * Integration Tests for dated meal plan planning and vacation masking.
 *
 * These tests run against the standalone API backed by the Firestore emulator.
 * Run with: npm run test:integration:emulator
 */

import { afterEach, beforeAll, describe, expect, it } from 'vitest';
import type { ApiResponse } from '../utils/index.js';
import { HEALTH_URL, integrationApiUrl } from './api-config.js';

const MEALS_URL = integrationApiUrl('meals');
const MEALPLANS_URL = integrationApiUrl('mealplans');
const VACATIONS_URL = integrationApiUrl('vacations');

const PARTIAL_WEEK_START = '2035-01-01';
const FULL_AWAY_WEEK_START = '2035-01-08';

interface MealPlanEntry {
  day_index: number;
  meal_track: 'family' | 'adult';
  meal_type: 'breakfast' | 'lunch' | 'dinner';
  meal_id: string | null;
  meal_name: string | null;
}

interface MealPlanSession {
  id: string;
  week_start?: string;
  policy_revision?: number;
  plan: MealPlanEntry[];
  is_finalized: boolean;
}

interface VacationSnapshot {
  revision: number;
  planningDate: string;
  windows: Array<{
    id: string;
    startDate: string;
    lastAwayDate: string;
    scopes: string[];
  }>;
}

interface GenerateData {
  session_id: string;
  week_start: string;
  policy_revision: number;
  away_day_indices: number[];
  feature_flags: { adult_breakfast_enabled: boolean };
  plan: MealPlanEntry[];
}

interface MealPlanMetadata {
  week_start?: string;
  policy_revision: number;
  away_day_indices: number[];
}

async function checkApiRunning(): Promise<boolean> {
  try {
    const response = await fetch(HEALTH_URL);
    return response.ok;
  } catch {
    return false;
  }
}

async function readVacationSnapshot(): Promise<VacationSnapshot> {
  const response = await fetch(VACATIONS_URL);
  expect(response.status).toBe(200);
  const body = (await response.json()) as ApiResponse<VacationSnapshot>;
  return body.data;
}

async function mutateVacation(
  payload: Record<string, unknown>
): Promise<VacationSnapshot> {
  const response = await fetch(VACATIONS_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(payload),
  });
  expect(response.status).toBe(200);
  const body = (await response.json()) as ApiResponse<VacationSnapshot>;
  return body.data;
}

describe('Meal Plans API (Integration)', () => {
  const createdMealIds: string[] = [];
  const createdSessionIds: string[] = [];
  const createdWindowIds: string[] = [];
  const mutationPrefix = `mealplan-it-${Date.now()}`;

  beforeAll(async () => {
    if (!(await checkApiRunning())) {
      throw new Error(
        'Standalone integration API is not running.\n' +
          'Run the suite with: npm run test:integration:emulator'
      );
    }
  });

  afterEach(async () => {
    for (const sessionId of createdSessionIds.splice(0)) {
      await fetch(`${MEALPLANS_URL}/${sessionId}`, { method: 'DELETE' }).catch(() => undefined);
    }
    for (const mealId of createdMealIds.splice(0)) {
      await fetch(`${MEALS_URL}/${mealId}`, { method: 'DELETE' }).catch(() => undefined);
    }
    for (const windowId of createdWindowIds.splice(0)) {
      try {
        const snapshot = await readVacationSnapshot();
        if (!snapshot.windows.some((window) => window.id === windowId)) continue;
        await mutateVacation({
          action: 'cancel',
          windowId,
          expectedRevision: snapshot.revision,
          mutationId: `${mutationPrefix}-cancel-${windowId}`,
        });
      } catch {
        // Preserve the original test failure when cleanup cannot reach the API.
      }
    }
  });

  async function createMeal(payload: Record<string, unknown>): Promise<string> {
    const response = await fetch(MEALS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        effort: 1,
        has_red_meat: false,
        prep_ahead: false,
        url: 'https://example.com/meal',
        ...payload,
      }),
    });
    expect(response.status).toBe(201);
    const body = (await response.json()) as ApiResponse<{ id: string }>;
    createdMealIds.push(body.data.id);
    return body.data.id;
  }

  it('generates only eligible dates, preserves finalized data, and rejects stale policy mutations', async () => {
    await createMeal({ name: 'Family Oats', meal_type: 'breakfast', audience: 'family' });
    await createMeal({ name: 'Adult Oats', meal_type: 'breakfast', audience: 'adult' });
    await createMeal({ name: 'Sandwich', meal_type: 'lunch', audience: 'family' });
    await createMeal({ name: 'Easy Dinner', meal_type: 'dinner', audience: 'family', effort: 5 });

    const current = await readVacationSnapshot();
    const partialSnapshot = await mutateVacation({
      action: 'create',
      startDate: '2035-01-03',
      lastAwayDate: '2035-01-04',
      scopes: ['meals'],
      expectedRevision: current.revision,
      mutationId: `${mutationPrefix}-create-partial`,
    });
    const partialWindow = partialSnapshot.windows.find(
      (window) => window.startDate === '2035-01-03' && window.lastAwayDate === '2035-01-04'
    );
    if (partialWindow === undefined) throw new Error('Partial vacation window was not saved');
    createdWindowIds.push(partialWindow.id);

    const staleGenerate = await fetch(`${MEALPLANS_URL}/generate`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        week_start: PARTIAL_WEEK_START,
        policy_revision: partialSnapshot.revision - 1,
      }),
    });
    expect(staleGenerate.status).toBe(409);
    expect(((await staleGenerate.json()) as ApiResponse).error?.code).toBe(
      'VACATION_POLICY_CONFLICT'
    );

    const generate = await fetch(`${MEALPLANS_URL}/generate`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        week_start: PARTIAL_WEEK_START,
        policy_revision: partialSnapshot.revision,
      }),
    });
    expect(generate.status).toBe(201);
    const generated = (await generate.json()) as ApiResponse<GenerateData>;
    createdSessionIds.push(generated.data.session_id);
    expect(generated.data.week_start).toBe(PARTIAL_WEEK_START);
    expect(generated.data.policy_revision).toBe(partialSnapshot.revision);
    expect(generated.data.away_day_indices).toEqual([2, 3]);
    expect(generated.data.plan).toHaveLength(
      generated.data.feature_flags.adult_breakfast_enabled ? 20 : 15
    );
    expect(generated.data.plan.some((entry) => entry.day_index === 2 || entry.day_index === 3))
      .toBe(false);
    for (const dayIndex of [0, 1, 4, 5, 6]) {
      const dayEntries = generated.data.plan.filter((entry) => entry.day_index === dayIndex);
      expect(dayEntries).toHaveLength(
        generated.data.feature_flags.adult_breakfast_enabled ? 4 : 3
      );
    }

    const latest = await fetch(
      `${MEALPLANS_URL}/latest?week_start=${PARTIAL_WEEK_START}`
    );
    expect(latest.status).toBe(200);
    const latestBody = (await latest.json()) as ApiResponse<
      MealPlanSession & MealPlanMetadata
    >;
    expect(latestBody.data.id).toBe(generated.data.session_id);
    expect(latestBody.data.week_start).toBe(PARTIAL_WEEK_START);
    expect(latestBody.data.away_day_indices).toEqual([2, 3]);

    const staleFinalize = await fetch(
      `${MEALPLANS_URL}/${generated.data.session_id}/finalize`,
      {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ policy_revision: partialSnapshot.revision - 1 }),
      }
    );
    expect(staleFinalize.status).toBe(409);
    expect(((await staleFinalize.json()) as ApiResponse).error?.code).toBe(
      'VACATION_POLICY_CONFLICT'
    );

    const finalize = await fetch(
      `${MEALPLANS_URL}/${generated.data.session_id}/finalize`,
      {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ policy_revision: partialSnapshot.revision }),
      }
    );
    expect(finalize.status).toBe(200);
    const finalizedBody = (await finalize.json()) as ApiResponse<
      { finalized: boolean } & MealPlanMetadata
    >;
    expect(finalizedBody.data.finalized).toBe(true);
    expect(finalizedBody.data.away_day_indices).toEqual([2, 3]);

    const saved = await fetch(`${MEALPLANS_URL}/${generated.data.session_id}`);
    const savedBody = (await saved.json()) as ApiResponse<
      MealPlanSession & MealPlanMetadata
    >;
    expect(savedBody.data.is_finalized).toBe(true);
    expect(savedBody.data.plan).toEqual(generated.data.plan);
    expect(savedBody.data.away_day_indices).toEqual([2, 3]);
  });

  it('returns a typed paused response for a fully away week without creating a session', async () => {
    const current = await readVacationSnapshot();
    const fullWeekSnapshot = await mutateVacation({
      action: 'create',
      startDate: FULL_AWAY_WEEK_START,
      lastAwayDate: '2035-01-14',
      scopes: ['meals'],
      expectedRevision: current.revision,
      mutationId: `${mutationPrefix}-create-full-week`,
    });
    const fullWindow = fullWeekSnapshot.windows.find(
      (window) => window.startDate === FULL_AWAY_WEEK_START
    );
    if (fullWindow === undefined) throw new Error('Full-away vacation window was not saved');
    createdWindowIds.push(fullWindow.id);

    const response = await fetch(`${MEALPLANS_URL}/generate`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        week_start: FULL_AWAY_WEEK_START,
        policy_revision: fullWeekSnapshot.revision,
      }),
    });
    expect(response.status).toBe(422);
    const body = (await response.json()) as ApiResponse;
    expect(body.error?.code).toBe('MEAL_PLANNING_PAUSED');
    expect(body.error?.message).toBe('Meal planning paused for this week');
    expect(body.error?.details).toEqual({
      week_start: FULL_AWAY_WEEK_START,
      policy_revision: fullWeekSnapshot.revision,
      away_day_indices: [0, 1, 2, 3, 4, 5, 6],
    });

    const latest = await fetch(
      `${MEALPLANS_URL}/latest?week_start=${FULL_AWAY_WEEK_START}`
    );
    expect(latest.status).toBe(200);
    expect(await latest.json()).toEqual({ success: true, data: null });
  });
});
