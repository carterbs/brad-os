import type { Transaction } from 'firebase-admin/firestore';
import { describe, expect, it, vi } from 'vitest';
import type { MealPlanSession } from '../shared.js';
import type { VacationSnapshot } from '../types/vacation.js';
import {
  createMealPlanPolicyGuard,
  mealPlanPolicyMetadata,
  mealPlanWeekContext,
  pausedOperationDayIndices,
} from './mealplan-vacation.service.js';
import { readVacationSnapshot } from './vacation.service.js';

vi.mock('./vacation.service.js', async () => {
  const actual = await vi.importActual<typeof import('./vacation.service.js')>(
    './vacation.service.js'
  );
  return {
    ...actual,
    readVacationSnapshot: vi.fn(),
  };
});

const mockReadVacationSnapshot = vi.mocked(readVacationSnapshot);

function snapshot(overrides: Partial<VacationSnapshot> = {}): VacationSnapshot {
  return {
    revision: 3,
    planningDate: '2027-01-20',
    planningTimeZone: 'America/New_York',
    verifiedAt: '2027-01-20T12:00:00.000Z',
    windows: [
      {
        id: 'training-only',
        startDate: '2027-01-16',
        lastAwayDate: '2027-01-20',
        scopes: ['training'],
      },
      {
        id: 'meal-trip',
        startDate: '2027-01-21',
        lastAwayDate: '2027-01-22',
        scopes: ['meals'],
      },
    ],
    ...overrides,
  };
}

function session(overrides: Partial<MealPlanSession> = {}): MealPlanSession {
  return {
    id: 'session-1',
    plan: [],
    meals_snapshot: [],
    history: [],
    is_finalized: false,
    created_at: '2027-01-18T12:00:00.000Z',
    updated_at: '2027-01-18T12:00:00.000Z',
    ...overrides,
  };
}

describe('meal plan vacation policy adapter', () => {
  it('derives the planning week and meals-scoped away indices from the verified policy snapshot', () => {
    expect(mealPlanWeekContext(snapshot())).toEqual({
      planningWeekStart: '2027-01-18',
      weekStart: '2027-01-18',
      awayDayIndices: [3, 4],
    });
    expect(
      mealPlanWeekContext(
        snapshot({
          windows: [
            {
              id: 'meal-week',
              startDate: '2027-01-18',
              lastAwayDate: '2027-01-24',
              scopes: ['meals'],
            },
          ],
        }),
        '2027-01-25'
      )
    ).toEqual({
      planningWeekStart: '2027-01-18',
      weekStart: '2027-01-25',
      awayDayIndices: [],
    });
  });

  it('returns current revision and away metadata for dated sessions without guessing legacy weeks', () => {
    expect(
      mealPlanPolicyMetadata(session({ week_start: '2027-01-18' }), snapshot())
    ).toEqual({
      week_start: '2027-01-18',
      policy_revision: 3,
      away_day_indices: [3, 4],
    });
    expect(mealPlanPolicyMetadata(session(), snapshot())).toEqual({
      policy_revision: 3,
      away_day_indices: [],
    });
  });

  it('identifies only operations targeting away dates, deduplicated and sorted', () => {
    expect(
      pausedOperationDayIndices(
        [
          { day_index: 4 },
          { day_index: 0 },
          { day_index: 3 },
          { day_index: 3 },
        ],
        [3, 4]
      )
    ).toEqual([3, 4]);
    expect(pausedOperationDayIndices([{ day_index: 0 }], [])).toEqual([]);
  });

  it('builds a transaction guard that reads the current revision inside the Firestore transaction', async () => {
    mockReadVacationSnapshot.mockResolvedValue(snapshot({ revision: 7 }));
    const transaction = { id: 'transaction' } as unknown as Transaction;
    const guard = createMealPlanPolicyGuard(7);

    expect(guard.expectedRevision).toBe(7);
    expect(await guard.readRevision(transaction)).toBe(7);
    expect(mockReadVacationSnapshot).toHaveBeenCalledWith({ transaction });
  });
});
