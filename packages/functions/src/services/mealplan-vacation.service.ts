import type { Firestore, Transaction } from 'firebase-admin/firestore';
import type {
  MealPlanPolicyMetadata,
  MealPlanPolicyTransactionGuard,
  MealPlanSession,
  MealPlanWeekContext,
} from '../shared.js';
import type { VacationSnapshot } from '../types/vacation.js';
import { addCivilDays, mondayForCivilDate } from '../schemas/mealplan-week.schema.js';
import { isPaused, readVacationSnapshot } from './vacation.service.js';

function mealWeekAwayDayIndices(
  snapshot: VacationSnapshot,
  weekStart: string
): number[] {
  const awayDayIndices: number[] = [];
  for (let dayIndex = 0; dayIndex < 7; dayIndex += 1) {
    if (isPaused(snapshot, addCivilDays(weekStart, dayIndex), 'meals')) {
      awayDayIndices.push(dayIndex);
    }
  }
  return awayDayIndices;
}

export function createMealPlanPolicyGuard(
  expectedRevision: number,
  db?: Firestore
): MealPlanPolicyTransactionGuard {
  return {
    expectedRevision,
    readRevision: async (transaction: Transaction): Promise<number> => {
      const current = await readVacationSnapshot({
        transaction,
        ...(db === undefined ? {} : { db }),
      });
      return current.revision;
    },
  };
}

export function mealPlanWeekContext(
  snapshot: VacationSnapshot,
  requestedWeekStart?: string
): MealPlanWeekContext {
  const planningWeekStart = mondayForCivilDate(snapshot.planningDate);
  const weekStart = requestedWeekStart ?? planningWeekStart;
  return {
    planningWeekStart,
    weekStart,
    awayDayIndices: mealWeekAwayDayIndices(snapshot, weekStart),
  };
}

export function mealPlanPolicyMetadata(
  session: MealPlanSession,
  snapshot: VacationSnapshot
): MealPlanPolicyMetadata {
  if (session.week_start === undefined) {
    return {
      policy_revision: snapshot.revision,
      away_day_indices: [],
    };
  }
  const weekStart = session.week_start;
  return {
    week_start: weekStart,
    policy_revision: snapshot.revision,
    away_day_indices: mealWeekAwayDayIndices(snapshot, weekStart),
  };
}

export function pausedOperationDayIndices(
  operations: ReadonlyArray<{ day_index: number }>,
  awayDayIndices: ReadonlyArray<number>
): number[] {
  const away = new Set(awayDayIndices);
  return [...new Set(
    operations
      .map((operation) => operation.day_index)
      .filter((dayIndex) => away.has(dayIndex))
  )].sort((left, right) => left - right);
}
