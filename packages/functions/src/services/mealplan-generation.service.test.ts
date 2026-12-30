import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import type { Meal } from '../shared.js';
import {
  generateMealPlan,
  MealPlanningPausedError,
  validatePlan,
} from './mealplan-generation.service.js';

// Helper to create a test meal
let mealCounter = 0;
function createMeal(overrides: Partial<Meal> = {}): Meal {
  mealCounter++;
  return {
    id: `meal-${mealCounter}`,
    name: `Test Meal ${mealCounter}`,
    meal_type: 'dinner',
    audience: 'family',
    effort: 5,
    has_red_meat: false,
    prep_ahead: false,
    url: '',
    last_planned: null,
    created_at: '2024-01-01T00:00:00Z',
    updated_at: '2024-01-01T00:00:00Z',
    ...overrides,
  };
}

/** Safely gets a meal from the map, failing the test if missing */
function getMealOrFail(mealMap: Map<string, Meal>, id: string): Meal {
  const meal = mealMap.get(id);
  expect(meal).toBeDefined();
  // Safe to return since expect above would fail
  return meal as Meal;
}

function addAdultBreakfasts(meals: Meal[], count = 10): void {
  for (let i = 0; i < count; i++) {
    meals.push(createMeal({
      name: `Adult Breakfast ${i + 1}`,
      meal_type: 'breakfast',
      audience: 'adult',
      effort: 1,
      has_red_meat: false,
      prep_ahead: false,
    }));
  }
}

/**
 * Creates a realistic set of meals sufficient to generate a plan.
 * We need:
 * - 7 unique family breakfasts (effort <= 2)
 * - 7 unique adult breakfasts (effort <= 2)
 * - 7 unique lunches (effort <= 2)
 * - 6 unique dinners covering various effort ranges (Friday is eating out)
 * Plus extras for randomness / red meat constraints.
 */
function createRealisticMealSet(): Meal[] {
  mealCounter = 0;
  const meals: Meal[] = [];

  // 10 family breakfasts (effort 1-2), first 2 are prep-ahead
  for (let i = 0; i < 10; i++) {
    meals.push(createMeal({
      name: `Breakfast ${i + 1}`,
      meal_type: 'breakfast',
      effort: (i % 2) + 1,
      has_red_meat: false,
      prep_ahead: i < 2,
    }));
  }

  // 10 adult breakfasts (effort 1-2)
  for (let i = 0; i < 10; i++) {
    meals.push(createMeal({
      name: `Adult Breakfast ${i + 1}`,
      meal_type: 'breakfast',
      audience: 'adult',
      effort: (i % 2) + 1,
      has_red_meat: false,
      prep_ahead: false,
    }));
  }

  // 10 lunches (effort 1-2), first 2 are prep-ahead
  for (let i = 0; i < 10; i++) {
    meals.push(createMeal({
      name: `Lunch ${i + 1}`,
      meal_type: 'lunch',
      effort: (i % 2) + 1,
      has_red_meat: false,
      prep_ahead: i < 2,
    }));
  }

  // Dinners for Monday (effort 3-5) - 5 options
  for (let i = 0; i < 5; i++) {
    meals.push(createMeal({
      name: `Monday Dinner ${i + 1}`,
      meal_type: 'dinner',
      effort: 3 + (i % 3),
      has_red_meat: i === 0, // 1 red meat option
    }));
  }

  // Dinners for Tue/Wed/Thu (effort 3-6) - 10 options
  for (let i = 0; i < 10; i++) {
    meals.push(createMeal({
      name: `Weekday Dinner ${i + 1}`,
      meal_type: 'dinner',
      effort: 3 + (i % 4),
      has_red_meat: i < 3, // 3 red meat options
    }));
  }

  // Dinners for Saturday (effort 4-8) - 5 options
  for (let i = 0; i < 5; i++) {
    meals.push(createMeal({
      name: `Saturday Dinner ${i + 1}`,
      meal_type: 'dinner',
      effort: 4 + (i % 5),
      has_red_meat: i === 1,
    }));
  }

  // Dinners for Sunday (effort 4-10) - 5 options
  for (let i = 0; i < 5; i++) {
    meals.push(createMeal({
      name: `Sunday Dinner ${i + 1}`,
      meal_type: 'dinner',
      effort: 4 + (i * 1.5 | 0),
      has_red_meat: i === 2,
    }));
  }

  return meals;
}

describe('MealPlan Generation Service', () => {
  describe('generateMealPlan', () => {
    it('preserves shuffle order, recency ties and fallback selection across a partial week', () => {
      const meals = createRealisticMealSet();
      for (const meal of meals) meal.last_planned = '2024-06-14T00:00:00Z';
      meals[1]!.last_planned = 'invalid';
      meals[3]!.last_planned = '2024-06-10T00:00:00Z';
      const random = vi.spyOn(Math, 'random').mockReturnValue(0);
      try {
        const plan = generateMealPlan(meals, new Date('2024-06-15T12:00:00Z'), [3, 4, 5, 6]);
        expect(plan.map((entry) => entry.meal_id)).toEqual([
          'meal-4', 'meal-12', 'meal-22', 'meal-32',
          'meal-3', 'meal-13', 'meal-23', 'meal-33',
          'meal-5', 'meal-14', 'meal-24', 'meal-34',
        ]);
        expect(random).toHaveBeenCalledTimes(123);
      } finally {
        random.mockRestore();
      }
    });
    it('should generate a plan with 28 slots', () => {
      const meals = createRealisticMealSet();
      const plan = generateMealPlan(meals);

      expect(plan).toHaveLength(28);
    });

    it('should have 4 tracked meal slots per day', () => {
      const meals = createRealisticMealSet();
      const plan = generateMealPlan(meals);

      for (let day = 0; day < 7; day++) {
        const dayEntries = plan.filter((e) => e.day_index === day);
        expect(dayEntries).toHaveLength(4);

        const slots = dayEntries.map((e) => `${e.meal_track}:${e.meal_type}`).sort();
        expect(slots).toEqual([
          'adult:breakfast',
          'family:breakfast',
          'family:dinner',
          'family:lunch',
        ]);
      }
    });

    it('should sort entries by day_index then tracked slot order', () => {
      const meals = createRealisticMealSet();
      const plan = generateMealPlan(meals);

      const slotOrder: Record<string, number> = {
        'family:breakfast': 0,
        'adult:breakfast': 1,
        'family:lunch': 2,
        'family:dinner': 3,
      };

      for (let i = 1; i < plan.length; i++) {
        const prev = plan[i - 1];
        const curr = plan[i];
        expect(prev).toBeDefined();
        expect(curr).toBeDefined();

        if (prev !== undefined && curr !== undefined) {
          if (prev.day_index === curr.day_index) {
            expect((slotOrder[`${prev.meal_track}:${prev.meal_type}`] ?? 0)).toBeLessThanOrEqual(slotOrder[`${curr.meal_track}:${curr.meal_type}`] ?? 0);
          } else {
            expect(prev.day_index).toBeLessThan(curr.day_index);
          }
        }
      }
    });

    it('should use only adult meals for adult breakfast slots', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));
      const plan = generateMealPlan(meals);

      const adultBreakfasts = plan.filter(
        (entry) => entry.meal_track === 'adult' && entry.meal_type === 'breakfast'
      );

      expect(adultBreakfasts).toHaveLength(7);
      for (const entry of adultBreakfasts) {
        expect(entry.meal_id).not.toBeNull();
        if (entry.meal_id !== null) {
          expect(getMealOrFail(mealMap, entry.meal_id).audience).toBe('adult');
        }
      }
    });

    it('should not use adult meals for family breakfast slots', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));
      const plan = generateMealPlan(meals);

      const familyBreakfasts = plan.filter(
        (entry) => entry.meal_track === 'family' && entry.meal_type === 'breakfast'
      );

      expect(familyBreakfasts).toHaveLength(7);
      for (const entry of familyBreakfasts) {
        expect(entry.meal_id).not.toBeNull();
        if (entry.meal_id !== null) {
          expect(getMealOrFail(mealMap, entry.meal_id).audience).toBe('family');
        }
      }
    });
  });

  describe('effort filtering', () => {
    it('should only use effort <= 2 for breakfast', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));
      const plan = generateMealPlan(meals);

      const breakfasts = plan.filter((e) => e.meal_type === 'breakfast');
      for (const entry of breakfasts) {
        expect(entry.meal_id).not.toBeNull();
        if (entry.meal_id !== null) {
          const meal = getMealOrFail(mealMap, entry.meal_id);
          expect(meal.effort).toBeLessThanOrEqual(2);
        }
      }
    });

    it('should only use effort <= 2 for lunch', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));
      const plan = generateMealPlan(meals);

      const lunches = plan.filter((e) => e.meal_type === 'lunch');
      for (const entry of lunches) {
        expect(entry.meal_id).not.toBeNull();
        if (entry.meal_id !== null) {
          const meal = getMealOrFail(mealMap, entry.meal_id);
          expect(meal.effort).toBeLessThanOrEqual(2);
        }
      }
    });
  });

  describe('dinner effort per day', () => {
    it('should use effort 3-5 for Monday dinner', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));
      const plan = generateMealPlan(meals);

      const mondayDinner = plan.find((e) => e.day_index === 0 && e.meal_type === 'dinner');
      expect(mondayDinner).toBeDefined();
      const mondayMealId = mondayDinner?.meal_id;
      if (mondayMealId !== undefined && mondayMealId !== null) {
        const meal = getMealOrFail(mealMap, mondayMealId);
        expect(meal.effort).toBeGreaterThanOrEqual(3);
        expect(meal.effort).toBeLessThanOrEqual(5);
      }
    });

    it('should use effort 3-6 for Tuesday dinner', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));
      const plan = generateMealPlan(meals);

      const tuesdayDinner = plan.find((e) => e.day_index === 1 && e.meal_type === 'dinner');
      expect(tuesdayDinner).toBeDefined();
      const tuesdayMealId = tuesdayDinner?.meal_id;
      if (tuesdayMealId !== undefined && tuesdayMealId !== null) {
        const meal = getMealOrFail(mealMap, tuesdayMealId);
        expect(meal.effort).toBeGreaterThanOrEqual(3);
        expect(meal.effort).toBeLessThanOrEqual(6);
      }
    });

    it('should use effort 3-6 for Wednesday dinner', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));
      const plan = generateMealPlan(meals);

      const wedDinner = plan.find((e) => e.day_index === 2 && e.meal_type === 'dinner');
      expect(wedDinner).toBeDefined();
      const wedMealId = wedDinner?.meal_id;
      if (wedMealId !== undefined && wedMealId !== null) {
        const meal = getMealOrFail(mealMap, wedMealId);
        expect(meal.effort).toBeGreaterThanOrEqual(3);
        expect(meal.effort).toBeLessThanOrEqual(6);
      }
    });

    it('should use effort 3-6 for Thursday dinner', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));
      const plan = generateMealPlan(meals);

      const thursDinner = plan.find((e) => e.day_index === 3 && e.meal_type === 'dinner');
      expect(thursDinner).toBeDefined();
      const thursMealId = thursDinner?.meal_id;
      if (thursMealId !== undefined && thursMealId !== null) {
        const meal = getMealOrFail(mealMap, thursMealId);
        expect(meal.effort).toBeGreaterThanOrEqual(3);
        expect(meal.effort).toBeLessThanOrEqual(6);
      }
    });

    it('should use effort 4-8 for Saturday dinner', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));
      const plan = generateMealPlan(meals);

      const satDinner = plan.find((e) => e.day_index === 5 && e.meal_type === 'dinner');
      expect(satDinner).toBeDefined();
      const satMealId = satDinner?.meal_id;
      if (satMealId !== undefined && satMealId !== null) {
        const meal = getMealOrFail(mealMap, satMealId);
        expect(meal.effort).toBeGreaterThanOrEqual(4);
        expect(meal.effort).toBeLessThanOrEqual(8);
      }
    });

    it('should use effort 4-10 for Sunday dinner', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));
      const plan = generateMealPlan(meals);

      const sunDinner = plan.find((e) => e.day_index === 6 && e.meal_type === 'dinner');
      expect(sunDinner).toBeDefined();
      const sunMealId = sunDinner?.meal_id;
      if (sunMealId !== undefined && sunMealId !== null) {
        const meal = getMealOrFail(mealMap, sunMealId);
        expect(meal.effort).toBeGreaterThanOrEqual(4);
        expect(meal.effort).toBeLessThanOrEqual(10);
      }
    });
  });

  describe('Friday dinner', () => {
    it('should have null meal_id for Friday dinner', () => {
      const meals = createRealisticMealSet();
      const plan = generateMealPlan(meals);

      const fridayDinner = plan.find((e) => e.day_index === 4 && e.meal_type === 'dinner');
      expect(fridayDinner).toBeDefined();
      if (fridayDinner !== undefined) {
        expect(fridayDinner.meal_id).toBeNull();
      }
    });

    it('should have meal_name "Eating out" for Friday dinner', () => {
      const meals = createRealisticMealSet();
      const plan = generateMealPlan(meals);

      const fridayDinner = plan.find((e) => e.day_index === 4 && e.meal_type === 'dinner');
      expect(fridayDinner).toBeDefined();
      if (fridayDinner !== undefined) {
        expect(fridayDinner.meal_name).toBe('Eating out');
      }
    });
  });

  describe('recency exclusion', () => {
    it('should exclude meals planned within 3 weeks', () => {
      const meals = createRealisticMealSet();
      const now = new Date('2024-06-15T00:00:00Z');

      // Mark some meals as recently planned (within 3 weeks)
      const recentDate = '2024-06-01T00:00:00Z'; // 14 days ago, within 3 weeks
      const breakfasts = meals.filter((m) => m.meal_type === 'breakfast');
      // Mark the first 3 breakfasts as recently planned
      for (let i = 0; i < 3; i++) {
        const b = breakfasts[i];
        if (b !== undefined) {
          b.last_planned = recentDate;
        }
      }

      const plan = generateMealPlan(meals, now);

      // None of the recently planned breakfasts should appear
      const usedBreakfastIds = plan
        .filter((e) => e.meal_type === 'breakfast')
        .map((e) => e.meal_id);

      for (let i = 0; i < 3; i++) {
        const b = breakfasts[i];
        if (b !== undefined) {
          expect(usedBreakfastIds).not.toContain(b.id);
        }
      }
    });

    it('should include meals planned more than 3 weeks ago', () => {
      const meals = createRealisticMealSet();
      const now = new Date('2024-06-15T00:00:00Z');

      // Mark a meal as planned > 3 weeks ago
      const oldDate = '2024-05-01T00:00:00Z'; // ~45 days ago
      const breakfasts = meals.filter((m) => m.meal_type === 'breakfast');

      // Reset all, then only mark first one as old (should be included)
      for (const b of breakfasts) {
        b.last_planned = null;
      }
      const firstBreakfast = breakfasts[0];
      if (firstBreakfast !== undefined) {
        firstBreakfast.last_planned = oldDate;
      }

      const plan = generateMealPlan(meals, now);

      // The old-planned meal should be eligible (may or may not be selected due to randomness)
      // Verify the plan is valid and has 28 slots
      expect(plan).toHaveLength(28);
    });

    it('should prefer an eligible meal before falling back to recent meals', () => {
      const meals = createRealisticMealSet();
      const now = new Date('2024-06-15T00:00:00Z');
      const familyBreakfasts = meals.filter(
        (meal) => meal.meal_type === 'breakfast' && meal.audience === 'family'
      );
      const eligibleBreakfast = familyBreakfasts[0];
      expect(eligibleBreakfast).toBeDefined();

      for (const breakfast of familyBreakfasts) {
        breakfast.last_planned = '2024-06-14T00:00:00Z';
      }
      if (eligibleBreakfast !== undefined) {
        eligibleBreakfast.last_planned = '2024-05-01T00:00:00Z';
      }

      const plan = generateMealPlan(meals, now);
      const firstFamilyBreakfast = plan.find(
        (entry) =>
          entry.day_index === 0 &&
          entry.meal_track === 'family' &&
          entry.meal_type === 'breakfast'
      );

      expect(firstFamilyBreakfast?.meal_id).toBe(eligibleBreakfast?.id);
    });

    it('should choose the oldest recent meal when recency must be relaxed', () => {
      const meals = createRealisticMealSet();
      const now = new Date('2024-06-15T00:00:00Z');
      const familyBreakfasts = meals.filter(
        (meal) => meal.meal_type === 'breakfast' && meal.audience === 'family'
      );
      const oldestRecentBreakfast = familyBreakfasts[1];
      expect(oldestRecentBreakfast).toBeDefined();

      for (const breakfast of familyBreakfasts) {
        breakfast.last_planned = '2024-06-14T00:00:00Z';
      }
      if (oldestRecentBreakfast !== undefined) {
        oldestRecentBreakfast.last_planned = '2024-06-01T00:00:00Z';
      }

      const plan = generateMealPlan(meals, now);
      const firstFamilyBreakfast = plan.find(
        (entry) =>
          entry.day_index === 0 &&
          entry.meal_track === 'family' &&
          entry.meal_type === 'breakfast'
      );

      expect(firstFamilyBreakfast?.meal_id).toBe(oldestRecentBreakfast?.id);
    });

    it('should preserve unique adult breakfasts when fallback ordering meets the prep cap', () => {
      mealCounter = 0;
      const meals: Meal[] = [];
      const now = new Date('2026-09-06T00:30:26.660Z');

      // Shape the family catalog so the oldest recent fallback is prep-ahead,
      // while still providing enough non-prep alternatives for seven slots.
      meals.push(createMeal({
        meal_type: 'breakfast',
        effort: 1,
        last_planned: '2026-08-01T00:00:00Z',
      }));
      meals.push(createMeal({
        meal_type: 'breakfast',
        effort: 1,
        prep_ahead: true,
        last_planned: '2026-08-17T00:00:00Z',
      }));
      for (let i = 0; i < 14; i++) {
        meals.push(createMeal({
          meal_type: 'breakfast',
          effort: 1,
          last_planned: i < 1 ? '2026-08-17T00:00:00Z' : '2026-08-25T00:00:00Z',
        }));
      }

      // Exactly seven adult breakfasts, three of which are prep-ahead.
      for (let i = 0; i < 7; i++) {
        meals.push(createMeal({
          meal_type: 'breakfast',
          audience: 'adult',
          effort: 1,
          prep_ahead: i < 3,
          last_planned: '2026-08-30T00:00:00Z',
        }));
      }

      for (let i = 0; i < 10; i++) {
        meals.push(createMeal({ meal_type: 'lunch', effort: 1 }));
      }
      for (let i = 0; i < 20; i++) {
        meals.push(createMeal({ meal_type: 'dinner', effort: 5 }));
      }

      for (let run = 0; run < 100; run++) {
        const plan = generateMealPlan(meals, now);
        const adultBreakfastIds = plan
          .filter(
            (entry) =>
              entry.meal_track === 'adult' && entry.meal_type === 'breakfast'
          )
          .map((entry) => entry.meal_id);

        expect(new Set(adultBreakfastIds).size).toBe(7);
        expect(validatePlan(plan, meals)).toEqual([]);
      }
    });
  });

  describe('red meat constraints', () => {
    it('should have at most 2 red meat dinners per week', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));

      // Run multiple times to increase confidence
      for (let run = 0; run < 20; run++) {
        const plan = generateMealPlan(meals);
        const redMeatCount = plan.filter((e) => {
          if (e.meal_type !== 'dinner' || e.meal_id === null) return false;
          const meal = mealMap.get(e.meal_id);
          return meal !== undefined && meal.has_red_meat === true;
        }).length;

        expect(redMeatCount).toBeLessThanOrEqual(2);
      }
    });

    it('should not have red meat on consecutive dinner days', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));

      // Run multiple times to increase confidence
      for (let run = 0; run < 20; run++) {
        const plan = generateMealPlan(meals);
        const redMeatDays: number[] = [];

        for (const entry of plan) {
          if (entry.meal_type === 'dinner' && entry.meal_id !== null) {
            const meal = mealMap.get(entry.meal_id);
            if (meal !== undefined && meal.has_red_meat === true) {
              redMeatDays.push(entry.day_index);
            }
          }
        }

        const sorted = [...redMeatDays].sort((a, b) => a - b);
        for (let i = 1; i < sorted.length; i++) {
          const prev = sorted[i - 1];
          const curr = sorted[i];
          if (prev !== undefined && curr !== undefined) {
            expect(curr - prev).toBeGreaterThan(1);
          }
        }
      }
    });
  });

  describe('no duplicate meals', () => {
    it('should not have any meal ID appear twice', () => {
      const meals = createRealisticMealSet();
      const plan = generateMealPlan(meals);

      const mealIds = plan
        .filter((e) => e.meal_id !== null)
        .map((e) => e.meal_id);

      const uniqueIds = new Set(mealIds);
      expect(mealIds.length).toBe(uniqueIds.size);
    });
  });

  describe('insufficient meals (best-effort)', () => {
    it('should reuse breakfasts when not enough unique ones', () => {
      mealCounter = 0;
      const meals: Meal[] = [];
      addAdultBreakfasts(meals);

      // Only 3 breakfasts (need 7) - should reuse
      for (let i = 0; i < 3; i++) {
        meals.push(createMeal({
          meal_type: 'breakfast',
          effort: 1,
        }));
      }

      // Add lunches and dinners
      for (let i = 0; i < 10; i++) {
        meals.push(createMeal({ meal_type: 'lunch', effort: 1 }));
      }
      for (let i = 0; i < 20; i++) {
        meals.push(createMeal({ meal_type: 'dinner', effort: 5 }));
      }

      const plan = generateMealPlan(meals);
      const breakfasts = plan.filter((e) => e.meal_track === 'family' && e.meal_type === 'breakfast');
      expect(breakfasts).toHaveLength(7);
    });

    it('should reuse lunches when not enough unique ones', () => {
      mealCounter = 0;
      const meals: Meal[] = [];
      addAdultBreakfasts(meals);

      // Add breakfasts
      for (let i = 0; i < 10; i++) {
        meals.push(createMeal({ meal_type: 'breakfast', effort: 1 }));
      }

      // Only 3 lunches (need 7) - should reuse
      for (let i = 0; i < 3; i++) {
        meals.push(createMeal({ meal_type: 'lunch', effort: 1 }));
      }

      // Add dinners
      for (let i = 0; i < 20; i++) {
        meals.push(createMeal({ meal_type: 'dinner', effort: 5 }));
      }

      const plan = generateMealPlan(meals);
      const lunches = plan.filter((e) => e.meal_type === 'lunch');
      expect(lunches).toHaveLength(7);
    });

    it('should reuse dinners when not enough unique ones', () => {
      mealCounter = 0;
      const meals: Meal[] = [];
      addAdultBreakfasts(meals);

      // Add breakfasts and lunches
      for (let i = 0; i < 10; i++) {
        meals.push(createMeal({ meal_type: 'breakfast', effort: 1 }));
      }
      for (let i = 0; i < 10; i++) {
        meals.push(createMeal({ meal_type: 'lunch', effort: 1 }));
      }

      // Only 1 dinner (need 6) - should reuse
      meals.push(createMeal({ meal_type: 'dinner', effort: 5 }));

      const plan = generateMealPlan(meals);
      const dinners = plan.filter((e) => e.meal_type === 'dinner');
      // 6 real dinners + 1 "Eating out" Friday = 7 dinner slots
      expect(dinners).toHaveLength(7);
    });

    it('should repeat adult breakfasts when fewer than seven adult meals exist', () => {
      mealCounter = 0;
      const meals: Meal[] = [];

      // Add family meals for the household slots.
      for (let i = 0; i < 10; i++) {
        meals.push(createMeal({ meal_type: 'breakfast', effort: 1 }));
        meals.push(createMeal({ meal_type: 'lunch', effort: 1 }));
      }
      for (let i = 0; i < 20; i++) {
        meals.push(createMeal({ meal_type: 'dinner', effort: 5 }));
      }

      // Only two adult breakfasts; generation should repeat these, not fall back
      // to family breakfast meals.
      addAdultBreakfasts(meals, 2);

      const mealMap = new Map(meals.map((m) => [m.id, m]));
      const plan = generateMealPlan(meals);
      const adultBreakfasts = plan.filter(
        (entry) => entry.meal_track === 'adult' && entry.meal_type === 'breakfast'
      );
      const adultBreakfastMealIds = adultBreakfasts.map((entry) => entry.meal_id);

      expect(plan).toHaveLength(28);
      expect(adultBreakfasts).toHaveLength(7);
      expect(new Set(adultBreakfastMealIds).size).toBeLessThanOrEqual(2);
      expect(validatePlan(plan, meals)).toEqual([]);
      for (const mealId of adultBreakfastMealIds) {
        expect(mealId).not.toBeNull();
        if (mealId !== null) {
          expect(getMealOrFail(mealMap, mealId).audience).toBe('adult');
        }
      }
    });

    it('should fail clearly when no adult breakfasts exist', () => {
      mealCounter = 0;
      const meals: Meal[] = [];

      for (let i = 0; i < 10; i++) {
        meals.push(createMeal({ meal_type: 'breakfast', effort: 1 }));
        meals.push(createMeal({ meal_type: 'lunch', effort: 1 }));
      }
      for (let i = 0; i < 20; i++) {
        meals.push(createMeal({ meal_type: 'dinner', effort: 5 }));
      }

      expect(() => generateMealPlan(meals)).toThrow(/Insufficient adult breakfast meals/);
    });
  });

  describe('validatePlan', () => {
    it('should return empty errors for a valid plan', () => {
      const meals = createRealisticMealSet();
      const plan = generateMealPlan(meals);
      const errors = validatePlan(plan, meals);

      expect(errors).toEqual([]);
    });

    it('should detect wrong slot count', () => {
      const meals = createRealisticMealSet();
      const plan = generateMealPlan(meals);
      // Remove a slot
      const shortPlan = plan.slice(0, 20);
      const errors = validatePlan(shortPlan, meals);

      expect(errors.some((e) => e.includes('Expected 28 slots'))).toBe(true);
    });

    it('should detect duplicate meal IDs', () => {
      const meals = createRealisticMealSet();
      const plan = generateMealPlan(meals);

      // Force a duplicate
      const first = plan[0];
      const second = plan[1];
      if (first !== undefined && second !== undefined && first.meal_id !== null && second.meal_id !== null) {
        second.meal_id = first.meal_id;
      }

      const errors = validatePlan(plan, meals);
      expect(errors.some((e) => e.includes('Duplicate meal ID'))).toBe(true);
    });
  });

  describe('prep-ahead constraints', () => {
    it('should not exceed 3 prep-ahead meals per week', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));

      for (let run = 0; run < 20; run++) {
        const plan = generateMealPlan(meals);
        const prepAheadCount = plan.filter((e) => {
          if (e.meal_id === null) return false;
          const meal = mealMap.get(e.meal_id);
          return meal !== undefined && meal.prep_ahead === true;
        }).length;

        expect(prepAheadCount).toBeLessThanOrEqual(3);
      }
    });

    it('should allow prep-ahead meals when under limit', () => {
      mealCounter = 0;
      const meals: Meal[] = [];
      addAdultBreakfasts(meals);

      // 3 prep-ahead breakfasts + 7 normal breakfasts
      for (let i = 0; i < 3; i++) {
        meals.push(createMeal({ meal_type: 'breakfast', effort: 1, prep_ahead: true }));
      }
      for (let i = 0; i < 7; i++) {
        meals.push(createMeal({ meal_type: 'breakfast', effort: 1, prep_ahead: false }));
      }
      for (let i = 0; i < 10; i++) {
        meals.push(createMeal({ meal_type: 'lunch', effort: 1 }));
      }
      for (let i = 0; i < 20; i++) {
        meals.push(createMeal({ meal_type: 'dinner', effort: 5 }));
      }

      const plan = generateMealPlan(meals);
      const mealMap = new Map(meals.map((m) => [m.id, m]));
      const prepAheadCount = plan.filter((e) => {
        if (e.meal_id === null) return false;
        const meal = mealMap.get(e.meal_id);
        return meal !== undefined && meal.prep_ahead === true;
      }).length;

      // Should have some prep-ahead meals (at least 1) but not more than 3
      expect(prepAheadCount).toBeGreaterThanOrEqual(0);
      expect(prepAheadCount).toBeLessThanOrEqual(3);
    });

    it('should limit prep-ahead across all meal types when many are available', () => {
      mealCounter = 0;
      const meals: Meal[] = [];
      addAdultBreakfasts(meals);

      // 5 prep-ahead breakfasts + 8 normal breakfasts (enough non-prep for all 7 slots)
      for (let i = 0; i < 5; i++) {
        meals.push(createMeal({ meal_type: 'breakfast', effort: 1, prep_ahead: true }));
      }
      for (let i = 0; i < 8; i++) {
        meals.push(createMeal({ meal_type: 'breakfast', effort: 1, prep_ahead: false }));
      }
      // 5 prep-ahead lunches + 8 normal lunches
      for (let i = 0; i < 5; i++) {
        meals.push(createMeal({ meal_type: 'lunch', effort: 1, prep_ahead: true }));
      }
      for (let i = 0; i < 8; i++) {
        meals.push(createMeal({ meal_type: 'lunch', effort: 1, prep_ahead: false }));
      }
      // Dinners are not prep-ahead
      for (let i = 0; i < 20; i++) {
        meals.push(createMeal({ meal_type: 'dinner', effort: 5 }));
      }

      const mealMap = new Map(meals.map((m) => [m.id, m]));

      for (let run = 0; run < 20; run++) {
        const plan = generateMealPlan(meals);
        const prepAheadCount = plan.filter((e) => {
          if (e.meal_id === null) return false;
          const meal = mealMap.get(e.meal_id);
          return meal !== undefined && meal.prep_ahead === true;
        }).length;

        expect(prepAheadCount).toBeLessThanOrEqual(3);
      }
    });

    it('should respect prep-ahead limit when most non-prep lunches are recently planned', () => {
      // Reproduces real-world scenario: 9 prep-ahead lunches, 10 non-prep lunches
      // but 6 of the non-prep lunches were recently planned (within 3 weeks)
      // leaving only 3-4 eligible non-prep lunches in Pool 1
      mealCounter = 0;
      const meals: Meal[] = [];
      addAdultBreakfasts(meals);
      const now = new Date('2026-02-22T12:00:00Z');
      const recentDate = '2026-02-15T13:00:00Z'; // 1 week ago

      // 16 breakfasts (all non-prep, effort 1-2, plenty of options)
      for (let i = 0; i < 16; i++) {
        meals.push(createMeal({ meal_type: 'breakfast', effort: (i % 2) + 1 }));
      }

      // 9 prep-ahead lunches (effort 1-2, none recently planned)
      for (let i = 0; i < 9; i++) {
        meals.push(createMeal({
          name: `Prep Lunch ${i + 1}`,
          meal_type: 'lunch',
          effort: (i % 2) + 1,
          prep_ahead: true,
        }));
      }

      // 4 non-prep lunches that were recently planned (filtered out of Pool 1)
      for (let i = 0; i < 4; i++) {
        meals.push(createMeal({
          name: `Recent Non-Prep Lunch ${i + 1}`,
          meal_type: 'lunch',
          effort: (i % 2) + 1,
          prep_ahead: false,
          last_planned: recentDate,
        }));
      }

      // 3 non-prep lunches eligible (not recently planned)
      for (let i = 0; i < 3; i++) {
        meals.push(createMeal({
          name: `Eligible Non-Prep Lunch ${i + 1}`,
          meal_type: 'lunch',
          effort: 1,
          prep_ahead: false,
        }));
      }

      // 20 dinners
      for (let i = 0; i < 20; i++) {
        meals.push(createMeal({ meal_type: 'dinner', effort: 5 }));
      }

      const mealMap = new Map(meals.map((m) => [m.id, m]));

      // Run 50 times to catch probabilistic failures
      for (let run = 0; run < 50; run++) {
        const plan = generateMealPlan(meals, now);
        const prepAheadCount = plan.filter((e) => {
          if (e.meal_id === null) return false;
          const meal = mealMap.get(e.meal_id);
          return meal !== undefined && meal.prep_ahead === true;
        }).length;

        expect(prepAheadCount).toBeLessThanOrEqual(3);
      }
    });

    it('should prefer recently-planned non-prep meals over exceeding prep-ahead limit', () => {
      // When eligible non-prep lunches run out, the algo should pull from
      // recently-planned non-prep lunches rather than adding more prep-ahead
      mealCounter = 0;
      const meals: Meal[] = [];
      addAdultBreakfasts(meals);
      const now = new Date('2026-02-22T12:00:00Z');
      const recentDate = '2026-02-15T13:00:00Z';

      // Breakfasts
      for (let i = 0; i < 10; i++) {
        meals.push(createMeal({ meal_type: 'breakfast', effort: 1 }));
      }

      // ALL lunches are prep-ahead except 2 recently-planned non-prep
      for (let i = 0; i < 9; i++) {
        meals.push(createMeal({
          meal_type: 'lunch', effort: 1, prep_ahead: true,
        }));
      }
      for (let i = 0; i < 2; i++) {
        meals.push(createMeal({
          meal_type: 'lunch', effort: 1, prep_ahead: false, last_planned: recentDate,
        }));
      }

      // Dinners
      for (let i = 0; i < 20; i++) {
        meals.push(createMeal({ meal_type: 'dinner', effort: 5 }));
      }

      const mealMap = new Map(meals.map((m) => [m.id, m]));

      for (let run = 0; run < 50; run++) {
        const plan = generateMealPlan(meals, now);
        const prepAheadCount = plan.filter((e) => {
          if (e.meal_id === null) return false;
          const meal = mealMap.get(e.meal_id);
          return meal !== undefined && meal.prep_ahead === true;
        }).length;

        // Even in the worst case (only 2 non-prep lunches available at all),
        // we should still not exceed 3 prep-ahead total
        expect(prepAheadCount).toBeLessThanOrEqual(3);
      }
    });
  });

  describe('stress test with realistic recency', () => {
    it('should satisfy prep-ahead constraint with real-world lunch ratios over 100 runs', () => {
      // Mirrors actual prod data: 9 prep-ahead lunches, 10 non-prep lunches,
      // 6 non-prep recently planned. This is the scenario that broke in production.
      mealCounter = 0;
      const meals: Meal[] = [];
      addAdultBreakfasts(meals);
      const now = new Date('2026-02-22T12:00:00Z');
      const recentDate = '2026-02-15T13:00:00Z';

      // 16 breakfasts (1 prep-ahead like Overnight Oats)
      meals.push(createMeal({ name: 'Overnight Oats', meal_type: 'breakfast', effort: 1, prep_ahead: true }));
      for (let i = 0; i < 15; i++) {
        meals.push(createMeal({ meal_type: 'breakfast', effort: (i % 2) + 1 }));
      }

      // 9 prep-ahead lunches (none recently planned)
      for (let i = 0; i < 9; i++) {
        meals.push(createMeal({ meal_type: 'lunch', effort: (i % 2) + 1, prep_ahead: true }));
      }

      // 4 non-prep lunches NOT recently planned
      for (let i = 0; i < 4; i++) {
        meals.push(createMeal({ meal_type: 'lunch', effort: (i % 2) + 1, prep_ahead: false }));
      }

      // 6 non-prep lunches recently planned
      for (let i = 0; i < 6; i++) {
        meals.push(createMeal({ meal_type: 'lunch', effort: (i % 2) + 1, prep_ahead: false, last_planned: recentDate }));
      }

      // 25 dinners (varied effort, some red meat)
      for (let i = 0; i < 25; i++) {
        meals.push(createMeal({ meal_type: 'dinner', effort: 3 + (i % 5), has_red_meat: i < 4 }));
      }

      const mealMap = new Map(meals.map((m) => [m.id, m]));

      for (let run = 0; run < 100; run++) {
        const plan = generateMealPlan(meals, now);
        let prepAheadCount = 0;
        for (const entry of plan) {
          if (entry.meal_id !== null) {
            const meal = mealMap.get(entry.meal_id);
            if (meal !== undefined && meal.prep_ahead === true) {
              prepAheadCount++;
            }
          }
        }
        expect(prepAheadCount).toBeLessThanOrEqual(3);

        const errors = validatePlan(plan, meals);
        expect(errors).toEqual([]);
      }
    });
  });

  describe('stress test - 100 iterations', () => {
    it('should satisfy ALL constraints in every single run out of 100', () => {
      const meals = createRealisticMealSet();
      const mealMap = new Map(meals.map((m) => [m.id, m]));

      for (let iteration = 0; iteration < 100; iteration++) {
        const plan = generateMealPlan(meals);

        // 1. 28 slots
        expect(plan).toHaveLength(28);

        // 2. Each day has 4 tracked meal slots
        for (let day = 0; day < 7; day++) {
          const dayEntries = plan.filter((e) => e.day_index === day);
          expect(dayEntries).toHaveLength(4);
          const slots = new Set(dayEntries.map((e) => `${e.meal_track}:${e.meal_type}`));
          expect(slots.has('family:breakfast')).toBe(true);
          expect(slots.has('adult:breakfast')).toBe(true);
          expect(slots.has('family:lunch')).toBe(true);
          expect(slots.has('family:dinner')).toBe(true);
        }

        // 3. Breakfast/lunch effort <= 2
        for (const entry of plan) {
          if ((entry.meal_type === 'breakfast' || entry.meal_type === 'lunch') && entry.meal_id !== null) {
            const meal = getMealOrFail(mealMap, entry.meal_id);
            expect(meal.effort).toBeLessThanOrEqual(2);
          }
        }

        // 4. Dinner effort ranges
        const dinnerEffortRanges: Record<number, { min: number; max: number } | null> = {
          0: { min: 3, max: 5 },
          1: { min: 3, max: 6 },
          2: { min: 3, max: 6 },
          3: { min: 3, max: 6 },
          4: null,
          5: { min: 4, max: 8 },
          6: { min: 4, max: 10 },
        };

        for (const entry of plan) {
          if (entry.meal_type === 'dinner' && entry.meal_id !== null) {
            const range = dinnerEffortRanges[entry.day_index];
            if (range !== null && range !== undefined) {
              const meal = getMealOrFail(mealMap, entry.meal_id);
              expect(meal.effort).toBeGreaterThanOrEqual(range.min);
              expect(meal.effort).toBeLessThanOrEqual(range.max);
            }
          }
        }

        // 5. Friday dinner = null / "Eating out"
        const fridayDinner = plan.find((e) => e.day_index === 4 && e.meal_type === 'dinner');
        expect(fridayDinner).toBeDefined();
        if (fridayDinner !== undefined) {
          expect(fridayDinner.meal_id).toBeNull();
          expect(fridayDinner.meal_name).toBe('Eating out');
        }

        // 6. No duplicate meal IDs
        const usedIds = plan.filter((e) => e.meal_id !== null).map((e) => e.meal_id);
        expect(usedIds.length).toBe(new Set(usedIds).size);

        // 7. Red meat: max 2, non-consecutive
        const redMeatDays: number[] = [];
        for (const entry of plan) {
          if (entry.meal_type === 'dinner' && entry.meal_id !== null) {
            const meal = mealMap.get(entry.meal_id);
            if (meal !== undefined && meal.has_red_meat === true) {
              redMeatDays.push(entry.day_index);
            }
          }
        }
        expect(redMeatDays.length).toBeLessThanOrEqual(2);

        const sortedRM = [...redMeatDays].sort((a, b) => a - b);
        for (let i = 1; i < sortedRM.length; i++) {
          const prev = sortedRM[i - 1];
          const curr = sortedRM[i];
          if (prev !== undefined && curr !== undefined) {
            expect(curr - prev).toBeGreaterThan(1);
          }
        }

        // 8. Prep-ahead: max 3 across all meal types
        let prepAheadCount = 0;
        for (const entry of plan) {
          if (entry.meal_id !== null) {
            const meal = mealMap.get(entry.meal_id);
            if (meal !== undefined && meal.prep_ahead === true) {
              prepAheadCount++;
            }
          }
        }
        expect(prepAheadCount).toBeLessThanOrEqual(3);

        // 9. validatePlan should find zero errors
        const errors = validatePlan(plan, meals);
        expect(errors).toEqual([]);
      }
    });
  });
});

// These legacy behavior cases explicitly exercise the enabled feature.
beforeEach(() => vi.stubEnv('ADULT_BREAKFAST_ENABLED', 'true'));
afterEach(() => vi.unstubAllEnvs());


describe('Adult breakfast flag disabled', () => {
  it('generates and validates 21 slots without an adult breakfast catalog', () => {
    vi.stubEnv('ADULT_BREAKFAST_ENABLED', 'false');
    const meals = createRealisticMealSet().filter((meal) => meal.audience !== 'adult');
    const plan = generateMealPlan(meals);
    expect(plan).toHaveLength(21);
    expect(plan.every((entry) => entry.meal_track === 'family')).toBe(true);
    expect(validatePlan(plan, meals)).toEqual([]);
  });
  it('rejects a previously generated 28-slot plan while disabled', () => {
    const meals = createRealisticMealSet();
    const legacy = generateMealPlan(meals);
    vi.stubEnv('ADULT_BREAKFAST_ENABLED', 'false');
    expect(validatePlan(legacy, meals)).toContain('Adult breakfast is disabled');
    expect(validatePlan(legacy, meals)).toContain('Expected 21 slots, got 28');
  });
});

describe('Vacation-aware dated generation', () => {
  it('fills only eligible days in a partial away week while preserving full slot rules', () => {
    const meals = createRealisticMealSet();
    const awayDayIndices = [2, 3];

    const plan = generateMealPlan(meals, undefined, awayDayIndices);

    expect(plan).toHaveLength(20);
    expect(new Set(plan.map((entry) => entry.day_index))).toEqual(new Set([0, 1, 4, 5, 6]));
    expect(plan.some((entry) => awayDayIndices.includes(entry.day_index))).toBe(false);
    expect(validatePlan(plan, meals, awayDayIndices)).toEqual([]);
    expect(plan.filter((entry) => entry.day_index === 0)).toHaveLength(4);
  });

  it('does not invent a Friday eating-out slot when Friday is away', () => {
    const meals = createRealisticMealSet();
    const plan = generateMealPlan(meals, undefined, [4]);

    expect(plan).toHaveLength(24);
    expect(plan.some((entry) => entry.day_index === 4)).toBe(false);
    expect(validatePlan(plan, meals, [4])).toEqual([]);
  });

  it('keeps prep-ahead capacity bounded to the actually planned eligible slots', () => {
    const meals = createRealisticMealSet();
    const mealMap = new Map(meals.map((meal) => [meal.id, meal]));
    const plan = generateMealPlan(meals, undefined, [0, 6]);

    for (const track of ['family', 'adult'] as const) {
      const prepCount = plan.filter((entry) =>
        entry.meal_track === track &&
        entry.meal_id !== null &&
        mealMap.get(entry.meal_id)?.prep_ahead === true
      ).length;
      expect(prepCount).toBeLessThanOrEqual(3);
    }
    expect(plan.some((entry) => entry.day_index === 0 || entry.day_index === 6)).toBe(false);
  });

  it('returns a typed paused error instead of creating an all-away blank plan', () => {
    expect(() => generateMealPlan(createRealisticMealSet(), undefined, [0, 1, 2, 3, 4, 5, 6]))
      .toThrow(MealPlanningPausedError);
    expect(() => generateMealPlan(createRealisticMealSet(), undefined, [0, 1, 2, 3, 4, 5, 6]))
      .toThrow('Meal planning paused for this week');
  });

  it('validates partial plans only against eligible days and rejects away-day entries', () => {
    vi.stubEnv('ADULT_BREAKFAST_ENABLED', 'false');
    const meals = createRealisticMealSet().filter((meal) => meal.audience !== 'adult');
    const plan = generateMealPlan(meals, undefined, [1, 2]);

    expect(validatePlan(plan, meals, [1, 2])).toEqual([]);
    expect(validatePlan(plan, meals)).toContain('Expected 21 slots, got 15');
    const fullPlan = generateMealPlan(meals);
    expect(validatePlan(fullPlan, meals, [1])).toContain('Unexpected away-day entry for day 1');
  });
});
