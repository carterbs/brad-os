import { adultBreakfastEnabled, mealPlanSlotEnabled } from './mealplan-features.service.js';
import type { Meal, MealType, MealTrack, MealPlanEntry } from '../shared.js';
import { countPrepAheadByTrack, findPrepAheadErrors, prepAheadLimit } from './mealplan-prep-policy.service.js';

/** Effort range per dinner day (day_index 0=Monday through 6=Sunday) */
interface EffortRange {
  min: number;
  max: number;
}

const DINNER_EFFORT_BY_DAY: Record<number, EffortRange | null> = {
  0: { min: 3, max: 5 },   // Monday
  1: { min: 3, max: 6 },   // Tuesday
  2: { min: 3, max: 6 },   // Wednesday
  3: { min: 3, max: 6 },   // Thursday
  4: null,                  // Friday (eating out)
  5: { min: 4, max: 8 },   // Saturday
  6: { min: 4, max: 10 },  // Sunday
};

interface MealPlanSlot {
  mealTrack: MealTrack;
  mealType: MealType;
}

const REQUIRED_SLOTS: MealPlanSlot[] = [
  { mealTrack: 'family', mealType: 'breakfast' },
  { mealTrack: 'adult', mealType: 'breakfast' },
  { mealTrack: 'family', mealType: 'lunch' },
  { mealTrack: 'family', mealType: 'dinner' },
];

const SLOT_ORDER: Record<MealTrack, Record<MealType, number>> = {
  family: {
    breakfast: 0,
    lunch: 2,
    dinner: 3,
  },
  adult: {
    breakfast: 1,
    lunch: 4,
    dinner: 5,
  },
};

const RECENCY_EXCLUSION_WEEKS = 3;
const MAX_RED_MEAT_DINNERS = 2;
const MAX_BREAKFAST_LUNCH_EFFORT = 2;

export class InsufficientMealsError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'InsufficientMealsError';
  }
}

export class MealPlanningPausedError extends Error {
  constructor() {
    super('Meal planning paused for this week');
    this.name = 'MealPlanningPausedError';
  }
}

function normalizedAwayDayIndices(
  awayDayIndices: ReadonlyArray<number>
): Set<number> {
  const away = new Set<number>();
  for (const dayIndex of awayDayIndices) {
    if (Number.isInteger(dayIndex) && dayIndex >= 0 && dayIndex <= 6) {
      away.add(dayIndex);
    }
  }
  return away;
}

function eligibleDayIndices(away: ReadonlySet<number>): number[] {
  return [0, 1, 2, 3, 4, 5, 6].filter((dayIndex) => !away.has(dayIndex));
}

/**
 * Shuffles an array in place using Fisher-Yates algorithm.
 * Returns the array for chaining.
 */
function shuffle<T>(array: T[]): T[] {
  for (let i = array.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    const temp = array[i];
    const swapVal = array[j];
    if (temp !== undefined && swapVal !== undefined) {
      array[i] = swapVal;
      array[j] = temp;
    }
  }
  return array;
}

/**
 * Returns the ordering key used when recency has to be relaxed.
 * Meals never planned before are preferred over every dated meal. Invalid
 * dates sort last, matching the recency filter's treatment of them as recent.
 */
function lastPlannedSortKey(meal: Meal): number {
  if (meal.last_planned === null) {
    return Number.NEGATIVE_INFINITY;
  }

  const timestamp = new Date(meal.last_planned).getTime();
  return Number.isNaN(timestamp) ? Number.POSITIVE_INFINITY : timestamp;
}

/**
 * Orders fallback candidates from least recently planned to most recently
 * planned. Shuffling first keeps candidates with the same recency randomized.
 */
function prioritizeByRecency(meals: Meal[]): Meal[] {
  return shuffle([...meals]).sort(
    (a, b) => lastPlannedSortKey(a) - lastPlannedSortKey(b)
  );
}

/**
 * Filters out meals planned within the recency window.
 */
function filterByRecency(meals: Meal[], now: Date): Meal[] {
  const cutoff = new Date(now);
  cutoff.setDate(cutoff.getDate() - RECENCY_EXCLUSION_WEEKS * 7);
  const cutoffTimestamp = cutoff.getTime();

  return meals.filter((meal) => {
    if (meal.last_planned === null) {
      return true;
    }
    const lastPlannedTime = new Date(meal.last_planned).getTime();
    return lastPlannedTime <= cutoffTimestamp;
  });
}

/**
 * Selects a meal from progressively relaxed candidate pools.
 * Returns the first match, or undefined if nothing works.
 */
function selectFromPools(pools: Meal[][], usedMealIds: Set<string>): Meal | undefined {
  for (const [poolIndex, pool] of pools.entries()) {
    // Prefer unused meals
    const unused = pool.filter((m) => !usedMealIds.has(m.id));
    // The first pool is recency-eligible; later pools relax recency and
    // therefore prefer the least recently planned unused candidate.
    const ordered = poolIndex === 0 ? shuffle(unused) : prioritizeByRecency(unused);
    if (ordered.length > 0 && ordered[0] !== undefined) {
      return ordered[0];
    }
  }
  // Last resort: allow reuse from the last (most relaxed) pool
  const lastPool = pools[pools.length - 1];
  if (lastPool !== undefined && lastPool.length > 0) {
    const ordered = prioritizeByRecency(lastPool);
    return ordered[0];
  }
  return undefined;
}

/**
 * Generates a complete 7-day meal plan using best-effort constraint satisfaction.
 *
 * Constraints (applied in priority order, relaxed as needed):
 * 1. Eligible days (Mon=0 .. Sun=6, excluding away dates) x 3 slots, or 4 with adult breakfast enabled
 * 2. Family/adult slots only use meals with the matching audience
 * 3. Breakfast/lunch: prefer effort <= 2, fall back to any effort
 * 3. Dinner effort varies by day (see DINNER_EFFORT_BY_DAY), relaxed if needed
 * 4. Friday dinner is always "Eating out" (null meal)
 * 5. Prefer meals not planned within 3 weeks, fall back to recent meals
 * 6. Red meat: prefer non-consecutive AND max 2/week, relaxed if needed
 * 7. Prep-ahead: max 3/week per audience track across its meal types
 * 8. Prefer no repeated meals, allow reuse as last resort
 */
export function generateMealPlan(
  meals: Meal[],
  now?: Date,
  awayDayIndices: ReadonlyArray<number> = []
): MealPlanEntry[] {
  const away = normalizedAwayDayIndices(awayDayIndices);
  if (away.size === 7) {
    throw new MealPlanningPausedError();
  }
  const days = eligibleDayIndices(away);
  const currentDate = now ?? new Date();
  const eligibleMeals = filterByRecency(meals, currentDate);
  const plan: MealPlanEntry[] = [];
  const usedMealIds = new Set<string>();
  const mealMap = new Map(meals.map((meal) => [meal.id, meal]));

  const redMeatDinnerDays: number[] = [];

  // Helper to filter by prep-ahead constraint
  const applyPrepAheadFilter = (m: Meal): boolean => {
    if (!m.prep_ahead) return true;
    return countPrepAheadByTrack(plan, mealMap)[m.audience] < prepAheadLimit();
  };

  // Step 1: Assign family breakfast, adult breakfast, and family lunch.
  for (const slot of REQUIRED_SLOTS.filter((s) => s.mealType !== 'dinner' && (s.mealTrack !== 'adult' || adultBreakfastEnabled()))) {
    for (const dayIndex of days) {
      // Build progressively relaxed candidate pools.
      // Key invariant: the LAST pool must be non-prep, because selectFromPools
      // reuses meals from the last pool when all options are exhausted.
      // This ensures we repeat a non-prep meal rather than exceed the prep-ahead limit.
      const typeMatch = (m: Meal): boolean =>
        m.meal_type === slot.mealType && m.audience === slot.mealTrack;
      const lowEffort = (m: Meal): boolean => m.effort <= MAX_BREAKFAST_LUNCH_EFFORT;
      const prepOk = (m: Meal): boolean => applyPrepAheadFilter(m);
      const notPrep = (m: Meal): boolean => !m.prep_ahead;

      const pools: Meal[][] = [
        // Pool 1: eligible (not recent) + low effort + prep-ahead limit
        eligibleMeals.filter((m) => typeMatch(m) && lowEffort(m) && prepOk(m)),
        // Pool 2: all meals + low effort + prep-ahead limit (relax recency)
        meals.filter((m) => typeMatch(m) && lowEffort(m) && prepOk(m)),
        // Pool 3: all meals + any effort + prep-ahead limit (relax effort)
        meals.filter((m) => typeMatch(m) && prepOk(m)),
        // Pool 4: all meals + low effort + non-prep only (hard exclude prep-ahead)
        meals.filter((m) => typeMatch(m) && lowEffort(m) && notPrep(m)),
        // Pool 5 (last): all meals + any effort + non-prep only
        // Being last means reuse will pick from here — repeating a non-prep meal
        // rather than overflowing prep-ahead
        meals.filter((m) => typeMatch(m) && notPrep(m)),
      ];

      const selected = selectFromPools(pools, usedMealIds);
      if (selected === undefined) {
        const prefix = slot.mealTrack === 'adult' ? 'adult ' : '';
        throw new InsufficientMealsError(
          `Insufficient ${prefix}${slot.mealType} meals: add at least one ${slot.mealTrack} ${slot.mealType} meal before generating a plan`
        );
      }

      usedMealIds.add(selected.id);
      plan.push({
        day_index: dayIndex,
        meal_track: slot.mealTrack,
        meal_type: slot.mealType,
        meal_id: selected.id,
        meal_name: selected.name,
      });
    }
  }

  // Step 2: Assign family dinners for each day
  for (const dayIndex of days) {
    if (dayIndex === 4) {
      plan.push({
        day_index: dayIndex,
        meal_track: 'family',
        meal_type: 'dinner',
        meal_id: null,
        meal_name: 'Eating out',
      });
      continue;
    }

    const effortRange = DINNER_EFFORT_BY_DAY[dayIndex];
    if (effortRange === null || effortRange === undefined) {
      continue;
    }

    // Helper to filter by red meat constraints
    const applyRedMeatFilter = (m: Meal): boolean => {
      if (!m.has_red_meat) return true;
      if (redMeatDinnerDays.length >= MAX_RED_MEAT_DINNERS) return false;
      for (const rmDay of redMeatDinnerDays) {
        if (Math.abs(rmDay - dayIndex) === 1) return false;
      }
      return true;
    };

    // Build progressively relaxed candidate pools.
    // Key invariant: the LAST pool must be non-prep for safe reuse.
    const isDinner = (m: Meal): boolean =>
      m.meal_type === 'dinner' && m.audience === 'family';
    const inRange = (m: Meal): boolean => m.effort >= effortRange.min && m.effort <= effortRange.max;
    const rmOk = (m: Meal): boolean => applyRedMeatFilter(m);
    const prepOk = (m: Meal): boolean => applyPrepAheadFilter(m);
    const notPrep = (m: Meal): boolean => !m.prep_ahead;

    const pools: Meal[][] = [
      // Pool 1: eligible + effort range + red meat ok + prep-ahead ok
      eligibleMeals.filter((m) => isDinner(m) && inRange(m) && rmOk(m) && prepOk(m)),
      // Pool 2: all meals + effort range + red meat ok + prep-ahead ok (relax recency)
      meals.filter((m) => isDinner(m) && inRange(m) && rmOk(m) && prepOk(m)),
      // Pool 3: all meals + effort range + prep-ahead ok (relax red meat)
      meals.filter((m) => isDinner(m) && inRange(m) && prepOk(m)),
      // Pool 4: all meals + effort range + non-prep only (hard exclude prep-ahead)
      meals.filter((m) => isDinner(m) && inRange(m) && notPrep(m)),
      // Pool 5 (last): all meals + any effort + non-prep only
      // Being last means reuse will pick from here — repeating a non-prep dinner
      // rather than overflowing prep-ahead
      meals.filter((m) => isDinner(m) && notPrep(m)),
    ];

    const selected = selectFromPools(pools, usedMealIds);
    if (selected === undefined) {
      throw new InsufficientMealsError(
        'Insufficient family dinner meals: add at least one family dinner meal before generating a plan'
      );
    }

    usedMealIds.add(selected.id);
    if (selected.has_red_meat && !redMeatDinnerDays.includes(dayIndex)) {
      redMeatDinnerDays.push(dayIndex);
    }
    plan.push({
      day_index: dayIndex,
      meal_track: 'family',
      meal_type: 'dinner',
      meal_id: selected.id,
      meal_name: selected.name,
    });
  }

  plan.sort((a, b) => {
    if (a.day_index !== b.day_index) {
      return a.day_index - b.day_index;
    }
    return (
      (SLOT_ORDER[a.meal_track][a.meal_type] ?? 0) -
      (SLOT_ORDER[b.meal_track][b.meal_type] ?? 0)
    );
  });

  return plan;
}

/**
 * Validates that a generated plan satisfies all constraints.
 * Used for testing and verification.
 */
export function validatePlan(
  plan: MealPlanEntry[],
  meals: Meal[],
  awayDayIndices: ReadonlyArray<number> = []
): string[] {
  const away = normalizedAwayDayIndices(awayDayIndices);
  const days = eligibleDayIndices(away);
  const errors: string[] = [];
  const mealMap = new Map<string, Meal>();
  for (const meal of meals) {
    mealMap.set(meal.id, meal);
  }

  // Check the active slot matrix.
  const slotsPerDay = adultBreakfastEnabled() ? 4 : 3;
  const expectedSlots = slotsPerDay * days.length;
  if (plan.length !== expectedSlots) {
    errors.push(`Expected ${expectedSlots} slots, got ${plan.length}`);
  }

  const reportedAwayDays = new Set<number>();
  for (const entry of plan) {
    if (away.has(entry.day_index) && !reportedAwayDays.has(entry.day_index)) {
      reportedAwayDays.add(entry.day_index);
      errors.push(`Unexpected away-day entry for day ${entry.day_index}`);
    }
  }

  // Check each day has the canonical slot matrix
  for (const day of days) {
    for (const slot of REQUIRED_SLOTS.filter((slot) => slot.mealTrack !== 'adult' || adultBreakfastEnabled())) {
      const entry = plan.find((e) =>
        e.day_index === day &&
        e.meal_track === slot.mealTrack &&
        e.meal_type === slot.mealType
      );
      if (!entry) {
        errors.push(`Missing ${slot.mealTrack} ${slot.mealType} for day ${day}`);
      }
    }
  }

  if (plan.some((entry) => !mealPlanSlotEnabled(entry))) errors.push('Adult breakfast is disabled');

  // Check no duplicate meal IDs, except adult breakfasts may repeat when fewer
  // than seven adult breakfast meals exist.
  const entriesByMealId = new Map<string, MealPlanEntry[]>();
  for (const entry of plan) {
    if (entry.meal_id !== null) {
      const existing = entriesByMealId.get(entry.meal_id) ?? [];
      existing.push(entry);
      entriesByMealId.set(entry.meal_id, existing);
    }
  }
  const adultBreakfastCount = meals.filter(
    (meal) => meal.meal_type === 'breakfast' && meal.audience === 'adult'
  ).length;
  for (const [mealId, entries] of entriesByMealId) {
    if (entries.length <= 1) {
      continue;
    }
    const allowedAdultBreakfastRepeat =
      adultBreakfastCount < 7 &&
      entries.every(
        (entry) =>
          entry.meal_track === 'adult' && entry.meal_type === 'breakfast'
      );
    if (!allowedAdultBreakfastRepeat) {
      errors.push(`Duplicate meal ID: ${mealId}`);
    }
  }

  // Check breakfast/lunch effort
  for (const entry of plan) {
    if (entry.meal_type === 'breakfast' || entry.meal_type === 'lunch') {
      if (entry.meal_id !== null) {
        const meal = mealMap.get(entry.meal_id);
        if (meal && meal.effort > MAX_BREAKFAST_LUNCH_EFFORT) {
          errors.push(`${entry.meal_type} on day ${entry.day_index} has effort ${meal.effort} (max ${MAX_BREAKFAST_LUNCH_EFFORT})`);
        }
      }
    }
  }

  // Check dinner effort ranges
  for (const entry of plan) {
    if (entry.meal_type === 'dinner' && entry.meal_id !== null) {
      const range = DINNER_EFFORT_BY_DAY[entry.day_index];
      if (range !== null && range !== undefined) {
        const meal = mealMap.get(entry.meal_id);
        if (meal && (meal.effort < range.min || meal.effort > range.max)) {
          errors.push(`Dinner on day ${entry.day_index} has effort ${meal.effort} (expected ${range.min}-${range.max})`);
        }
      }
    }
  }

  // Check Friday dinner
  if (!away.has(4)) {
    const fridayDinner = plan.find((e) => e.day_index === 4 && e.meal_type === 'dinner');
    if (fridayDinner) {
      if (fridayDinner.meal_id !== null) {
        errors.push('Friday dinner should have null meal_id');
      }
      if (fridayDinner.meal_name !== 'Eating out') {
        errors.push(`Friday dinner meal_name should be "Eating out", got "${fridayDinner.meal_name ?? 'null'}"`);
      }
    }
  }

  // Check red meat constraints
  const redMeatDinnerDays: number[] = [];
  for (const entry of plan) {
    if (entry.meal_type === 'dinner' && entry.meal_id !== null) {
      const meal = mealMap.get(entry.meal_id);
      if (meal !== undefined && meal.has_red_meat === true) {
        redMeatDinnerDays.push(entry.day_index);
      }
    }
  }

  if (redMeatDinnerDays.length > MAX_RED_MEAT_DINNERS) {
    errors.push(`Too many red meat dinners: ${redMeatDinnerDays.length} (max ${MAX_RED_MEAT_DINNERS})`);
  }

  // Check non-consecutive red meat
  const sortedRMDays = [...redMeatDinnerDays].sort((a, b) => a - b);
  for (let i = 1; i < sortedRMDays.length; i++) {
    const prev = sortedRMDays[i - 1];
    const curr = sortedRMDays[i];
    if (prev !== undefined && curr !== undefined && curr - prev === 1) {
      errors.push(`Consecutive red meat dinners on days ${prev} and ${curr}`);
    }
  }

  // New plans receive the normal independent family/adult budgets, no legacy allowance.
  errors.push(...findPrepAheadErrors([], plan, mealMap));

  return errors;
}
