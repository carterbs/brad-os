import '../__tests__/supertest-loopback.setup.js';
/*
 * Dated meal plan + vacation HTTP contract (locked by tests below):
 *
 * POST /mealplans/generate
 *   request:  { week_start?: "YYYY-MM-DD" (Monday), policy_revision?: integer }
 *   success:  { session_id, week_start, policy_revision, away_day_indices,
 *               feature_flags, plan }
 *   422 MEAL_PLANNING_PAUSED when all seven dates are away; no session or recency write.
 *   400 WEEK_IN_PAST when the requested Monday precedes the current planning week.
 *   409 VACATION_POLICY_CONFLICT when the supplied or transactional policy revision is stale.
 *
 * GET /mealplans/latest?week_start=YYYY-MM-DD
 *   Exact dated lookup. Legacy sessions without week_start are never returned for a
 *   dated query and are never date-guessed when read by session ID.
 *   data: session fields + { week_start?, policy_revision, away_day_indices, feature_flags }
 *
 * POST /mealplans/:sessionId/critique and /revise
 *   request:  { critique, context?, policy_revision? }
 *   200 data adds { week_start?, policy_revision, away_day_indices }. Operations
 *   targeting an away date return outcome "paused" with the saved plan unchanged.
 *   A fully away dated week returns outcome "paused" without calling the provider.
 *   409 VACATION_POLICY_CONFLICT when the policy revision is stale or changed atomically.
 *
 * POST /mealplans/:sessionId/finalize
 *   request:  { policy_revision? }
 *   success:  { finalized: true, week_start?, policy_revision, away_day_indices }
 *   422 MEAL_PLANNING_PAUSED when every date in the dated week is away.
 *   Reward/recency applies only to active meals on eligible (non-away) dates.
 */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import request from 'supertest';
import {
  MealPlanPolicyConflictError,
  type MealPlanSession,
  type MealPlanEntry,
  type CritiqueOperation,
  type VacationSnapshot,
} from '../shared.js';
import {
  type ApiResponse,
  createMeal,
  createMealPlanSession,
  createMealPlanEntry,
  createRecipe,
  createIngredient,
  createMockIngredientRepository,
  createMockMealRepository,
  createMockMealPlanSessionRepository,
  createMockRecipeRepository,
} from '../__tests__/utils/index.js';

interface GenerateResponse {
  session_id: string;
  plan: MealPlanEntry[];
  week_start?: string;
  policy_revision: number;
  away_day_indices: number[];
}

interface CritiqueResponseData {
  plan: MealPlanEntry[];
  explanation: string;
  operations: CritiqueOperation[];
  errors: string[];
  outcome?: string;
  week_start?: string;
  policy_revision: number;
  away_day_indices: number[];
}

interface ReviseResponseData extends CritiqueResponseData {
  recency_reconciled: boolean;
}

interface FinalizeResponseData {
  finalized: boolean;
  week_start?: string;
  policy_revision: number;
  away_day_indices: number[];
}

interface DeleteResponseData {
  deleted: boolean;
  was_finalized: boolean;
  recency_reconciled: boolean;
}

// Mock firebase before importing the handler
vi.mock('../firebase.js', () => ({
  getFirestoreDb: vi.fn(),
}));

// Mock app-check middleware
vi.mock('../middleware/app-check.js', () => ({
  requireAppCheck: (_req: unknown, _res: unknown, next: () => void): void =>
    next(),
}));

// Mock the repositories
const mockMealRepo = createMockMealRepository();
const mockSessionRepo = createMockMealPlanSessionRepository();
const mockRecipeRepo = createMockRecipeRepository();
const mockIngredientRepo = { ...createMockIngredientRepository(), findForRecipes: vi.fn() };

vi.mock('../repositories/meal.repository.js', () => ({
  MealRepository: vi.fn().mockImplementation(() => mockMealRepo),
}));

vi.mock('../repositories/mealplan-session.repository.js', () => ({
  MealPlanSessionRepository: vi.fn().mockImplementation(() => mockSessionRepo),
}));

vi.mock('../repositories/recipe.repository.js', () => ({
  RecipeRepository: vi.fn().mockImplementation(() => mockRecipeRepo),
}));

vi.mock('../repositories/ingredient.repository.js', () => ({
  IngredientRepository: vi.fn().mockImplementation(() => mockIngredientRepo),
}));

vi.mock('../services/vacation.service.js', async () => {
  const actual = await vi.importActual<
    typeof import('../services/vacation.service.js')
  >('../services/vacation.service.js');
  return {
    ...actual,
    readVacationSnapshot: vi.fn(),
  };
});

// Mock the generation service
vi.mock('../services/mealplan-generation.service.js', async () => {
  const actual = await vi.importActual<
    typeof import('../services/mealplan-generation.service.js')
  >('../services/mealplan-generation.service.js');
  return {
    ...actual,
    generateMealPlan: vi.fn(),
  };
});

// Mock the critique service
vi.mock('../services/mealplan-critique.service.js', () => ({
  processCritique: vi.fn(),
}));

// Mock the operations service
vi.mock('../services/mealplan-operations.service.js', () => ({
  applyOperations: vi.fn(),
}));

// Mock the recency service
vi.mock('../services/mealplan-recency.service.js', () => ({
  getUniquePlannedMealIds: vi.fn((plan: Array<{ meal_id: string | null }>) => {
    const mealIds = new Set<string>();
    for (const entry of plan) {
      if (entry.meal_id !== null) {
        mealIds.add(entry.meal_id);
      }
    }
    return [...mealIds];
  }),
  markPlanMealsLastPlanned: vi.fn().mockResolvedValue(undefined),
  reconcileMealLastPlanned: vi.fn().mockResolvedValue(undefined),
  reconcileMealLastPlannedForPlanChange: vi.fn(),
}));

vi.mock('../services/shopping-list.service.js', () => ({
  buildShoppingList: vi.fn(),
}));

import { mealplansApp } from './mealplans.js';
import { generateMealPlan } from '../services/mealplan-generation.service.js';
import { processCritique } from '../services/mealplan-critique.service.js';
import { applyOperations } from '../services/mealplan-operations.service.js';
import { buildShoppingList } from '../services/shopping-list.service.js';
import { AppError } from '../middleware/error-handler.js';
import {
  markPlanMealsLastPlanned,
  reconcileMealLastPlanned,
  reconcileMealLastPlannedForPlanChange,
} from '../services/mealplan-recency.service.js';
import { readVacationSnapshot } from '../services/vacation.service.js';

const mockGenerateMealPlan = vi.mocked(generateMealPlan);
const mockProcessCritique = vi.mocked(processCritique);
const mockApplyOperations = vi.mocked(applyOperations);
const mockBuildShoppingList = vi.mocked(buildShoppingList);
const mockMarkPlanMealsLastPlanned = vi.mocked(markPlanMealsLastPlanned);
const mockReconcileMealLastPlanned = vi.mocked(reconcileMealLastPlanned);
const mockReconcileMealLastPlannedForPlanChange = vi.mocked(
  reconcileMealLastPlannedForPlanChange
);
const mockReadVacationSnapshot = vi.mocked(readVacationSnapshot);

function createVacationSnapshot(
  overrides: Partial<VacationSnapshot> = {}
): VacationSnapshot {
  return {
    revision: 2,
    planningDate: '2026-09-21',
    planningTimeZone: 'America/New_York',
    verifiedAt: '2026-09-21T12:00:00.000Z',
    windows: [],
    ...overrides,
  };
}

// Helper to create test data
function createTestMeals(): import('../shared.js').Meal[] {
  return [
    createMeal({
      id: 'meal-1',
      name: 'Oatmeal',
      meal_type: 'breakfast',
      effort: 1,
      url: '',
    }),
    createMeal({
      id: 'meal-2',
      name: 'Chicken Stir Fry',
      meal_type: 'dinner',
      effort: 5,
      url: '',
    }),
  ];
}

function createTestPlan(): MealPlanEntry[] {
  return [
    createMealPlanEntry({
      day_index: 0,
      meal_type: 'breakfast',
      meal_id: 'meal-1',
      meal_name: 'Oatmeal',
    }),
    createMealPlanEntry({
      day_index: 0,
      meal_type: 'lunch',
      meal_id: 'meal-3',
      meal_name: 'Sandwich',
    }),
    createMealPlanEntry({
      day_index: 0,
      meal_type: 'dinner',
      meal_id: 'meal-2',
      meal_name: 'Chicken Stir Fry',
    }),
  ];
}

function createTestSession(
  overrides: Partial<MealPlanSession> = {}
): MealPlanSession {
  return createMealPlanSession({
    id: 'session-1',
    plan: createTestPlan(),
    meals_snapshot: createTestMeals(),
    history: [],
    is_finalized: false,
    created_at: '2024-01-01T00:00:00Z',
    updated_at: '2024-01-01T00:00:00Z',
    ...overrides,
  });
}

describe('Mealplans Handler', () => {
  describe('adult breakfast disabled', () => {
    it('filters legacy session reads and preserves the stored session', async () => {
      vi.stubEnv('ADULT_BREAKFAST_ENABLED', 'false');
      const kid = createMealPlanEntry({ meal_type: 'breakfast', meal_track: 'family' });
      const adult = createMealPlanEntry({ meal_type: 'breakfast', meal_track: 'adult' });
      const session = createMealPlanSession({ plan: [kid, adult] });
      mockSessionRepo.findById.mockResolvedValue(session);
      mockSessionRepo.findLatest.mockResolvedValue(session);
      for (const path of ['/session-1', '/latest']) {
        const response = await request(mealplansApp).get(path);
        const body = response.body as ApiResponse<MealPlanSession & { feature_flags: { adult_breakfast_enabled: boolean } }>;
        expect(response.status).toBe(200);
        expect(body.data?.plan).toEqual([kid]);
        expect(body.data?.feature_flags.adult_breakfast_enabled).toBe(false);
      }
      expect(session.plan).toEqual([kid, adult]);
    });
    it('finalizes a legacy plan with only active meal recency IDs', async () => {
      vi.stubEnv('ADULT_BREAKFAST_ENABLED', 'false');
      const kid = createMealPlanEntry({ meal_type: 'breakfast', meal_track: 'family', meal_id: 'kid' });
      const adult = createMealPlanEntry({ meal_type: 'breakfast', meal_track: 'adult', meal_id: 'adult' });
      const session = createMealPlanSession({ plan: [kid, adult] });
      mockSessionRepo.findById.mockResolvedValue(session);
      mockSessionRepo.finalize.mockResolvedValue({ ...session, is_finalized: true });
      const response = await request(mealplansApp).post('/session-1/finalize').send();
      expect(response.status).toBe(200);
      expect(mockSessionRepo.finalize).toHaveBeenCalledWith(
        'session-1',
        session,
        ['kid'],
        expect.objectContaining({
          awayDayIndices: [],
          policyGuard: expect.objectContaining({ expectedRevision: 2 }),
        })
      );
      expect(session.plan).toEqual([kid, adult]);
    });
    it.each(['critique', 'revise'])('preserves disabled saved assignments on %s', async (endpoint) => {
      vi.stubEnv('ADULT_BREAKFAST_ENABLED', 'false');
      vi.stubEnv('TYPESAFE_API_KEY', 'test-typesafe-key');
      const kid = createMealPlanEntry({ meal_type: 'breakfast', meal_track: 'family' });
      const adult = createMealPlanEntry({ meal_type: 'breakfast', meal_track: 'adult' });
      const replacement = { ...kid, meal_id: 'new-kid', meal_name: 'New kid breakfast' };
      const session = createMealPlanSession({ plan: [kid, adult], is_finalized: endpoint === 'revise' });
      mockSessionRepo.findById.mockResolvedValue(session);
      mockProcessCritique.mockResolvedValue({ explanation: 'Changed kid breakfast', operations: [] });
      mockApplyOperations.mockReturnValue({ updatedPlan: [replacement], errors: [] });
      const response = await request(mealplansApp).post('/session-1/' + endpoint).send({ critique: 'Change kid breakfast' });
      const body = response.body as ApiResponse<CritiqueResponseData>;
      expect(response.status).toBe(200);
      expect(body.data?.plan).toEqual([replacement]);
      expect(mockProcessCritique.mock.calls[0]?.[0].plan).toEqual([kid]);
      expect(mockSessionRepo.applyCritiqueUpdates.mock.calls[0]?.[3]).toEqual([replacement, adult]);
      expect(mockSessionRepo.applyCritiqueUpdates.mock.calls[0]?.[4]).toEqual(session);
    });
  });
  beforeEach(() => {
    vi.stubEnv('ADULT_BREAKFAST_ENABLED', 'true');
    mockReadVacationSnapshot.mockResolvedValue(createVacationSnapshot());
    mockSessionRepo.applyCritiqueUpdates.mockResolvedValue(true);
    mockSessionRepo.finalize.mockResolvedValue(null);
  });
  afterEach(() => {
    vi.unstubAllEnvs();
  });

  describe('POST /mealplans/generate', () => {
    it('should return session with plan on successful generation', async () => {
      const meals = createTestMeals();
      const plan = createTestPlan();
      const session = createTestSession({ plan });

      mockMealRepo.findAll.mockResolvedValue(meals);
      mockGenerateMealPlan.mockReturnValue(plan);
      mockSessionRepo.create.mockResolvedValue(session);

      const response = await request(mealplansApp).post('/generate').send();

      const body = response.body as ApiResponse<GenerateResponse>;
      expect(response.status).toBe(201);
      expect(body.success).toBe(true);
      expect(body.data?.session_id).toBe('session-1');
      expect(body.data?.plan).toEqual(plan);
      expect(mockMealRepo.findAll).toHaveBeenCalledTimes(1);
      expect(mockGenerateMealPlan).toHaveBeenCalledWith(meals, undefined, []);
    });

    it('should return 422 when insufficient meals', async () => {
      const { InsufficientMealsError } =
        await import('../services/mealplan-generation.service.js');
      mockMealRepo.findAll.mockResolvedValue([]);
      mockGenerateMealPlan.mockImplementation(() => {
        throw new InsufficientMealsError('Not enough meals');
      });

      const response = await request(mealplansApp).post('/generate').send();

      const body = response.body as ApiResponse;
      expect(response.status).toBe(422);
      expect(body.success).toBe(false);
      expect(body.error?.code).toBe('INSUFFICIENT_MEALS');
    });
  });

  describe('GET /mealplans/latest', () => {
    it('should return the newest session', async () => {
      const latest = createTestSession({
        id: 'session-new',
        created_at: '2026-06-14T00:00:00.000Z',
      });
      mockSessionRepo.findLatest.mockResolvedValue(latest);

      const response = await request(mealplansApp).get('/latest');

      expect(response.status).toBe(200);
      expect(response.body).toEqual({
        success: true,
        data: {
          ...latest,
          feature_flags: { adult_breakfast_enabled: true },
          policy_revision: 2,
          away_day_indices: [],
        },
      });
      expect(mockSessionRepo.findLatest).toHaveBeenCalledTimes(1);
      expect(mockSessionRepo.findAll).not.toHaveBeenCalled();
    });

    it('should return null when there are no sessions', async () => {
      mockSessionRepo.findLatest.mockResolvedValue(null);

      const response = await request(mealplansApp).get('/latest');

      expect(response.status).toBe(200);
      expect(response.body).toEqual({ success: true, data: null });
      expect(mockSessionRepo.findLatest).toHaveBeenCalledTimes(1);
    });
  });

  describe('GET /mealplans/:sessionId', () => {
    it('should return session by id', async () => {
      const session = createTestSession();
      mockSessionRepo.findById.mockResolvedValue(session);

      const response = await request(mealplansApp).get('/session-1');

      expect(response.status).toBe(200);
      expect(response.body).toEqual({
        success: true,
        data: {
          ...session,
          feature_flags: { adult_breakfast_enabled: true },
          policy_revision: 2,
          away_day_indices: [],
        },
      });
      expect(mockSessionRepo.findById).toHaveBeenCalledWith('session-1');
    });

    it('should return 404 when session not found', async () => {
      mockSessionRepo.findById.mockResolvedValue(null);

      const response = await request(mealplansApp).get('/non-existent-id');

      expect(response.status).toBe(404);
      expect(response.body).toEqual({
        success: false,
        error: {
          code: 'NOT_FOUND',
          message: 'MealPlanSession with id non-existent-id not found',
        },
      });
    });
  });

  describe('POST /mealplans/:sessionId/critique', () => {
    beforeEach(() => {
      vi.stubEnv('TYPESAFE_API_KEY', 'test-typesafe-key');
    });

    it('should return updated plan on valid critique', async () => {
      const session = createTestSession();
      const updatedPlan: MealPlanEntry[] = [
        {
          day_index: 0,
          meal_type: 'breakfast',
          meal_id: 'meal-1',
          meal_name: 'Oatmeal',
        },
        {
          day_index: 0,
          meal_type: 'lunch',
          meal_id: 'meal-3',
          meal_name: 'Sandwich',
        },
        {
          day_index: 0,
          meal_type: 'dinner',
          meal_id: 'meal-2',
          meal_name: 'Chicken Stir Fry',
        },
      ];

      mockSessionRepo.findById.mockResolvedValue(session);
      mockProcessCritique.mockResolvedValue({
        explanation: 'Changed Monday dinner.',
        operations: [
          { day_index: 0, meal_type: 'dinner', new_meal_id: 'meal-2' },
        ],
      });
      mockApplyOperations.mockReturnValue({
        updatedPlan,
        errors: [],
      });
      mockSessionRepo.applyCritiqueUpdates.mockResolvedValue(true);

      const response = await request(mealplansApp)
        .post('/session-1/critique')
        .send({ critique: 'Change Monday dinner please' });

      const body = response.body as ApiResponse<CritiqueResponseData>;
      expect(response.status).toBe(200);
      expect(body.success).toBe(true);
      expect(body.data?.plan).toEqual(updatedPlan);
      expect(body.data?.explanation).toBe('Changed Monday dinner.');
      expect(body.data?.operations).toHaveLength(1);
      expect(body.data?.errors).toEqual([]);
    });

    it('should return 404 for non-existent session', async () => {
      mockSessionRepo.findById.mockResolvedValue(null);

      const response = await request(mealplansApp)
        .post('/non-existent/critique')
        .send({ critique: 'Change something' });

      expect(response.status).toBe(404);
    });

    it('should return 400 for finalized session', async () => {
      const session = createTestSession({ is_finalized: true });
      mockSessionRepo.findById.mockResolvedValue(session);

      const response = await request(mealplansApp)
        .post('/session-1/critique')
        .send({ critique: 'Change something' });

      const body = response.body as ApiResponse;
      expect(response.status).toBe(400);
      expect(body.error?.code).toBe('SESSION_FINALIZED');
      expect(body.error?.message).toContain('brados mealplan revise');
    });

    it('should return 400 when critique is empty string', async () => {
      const response = await request(mealplansApp)
        .post('/session-1/critique')
        .send({ critique: '' });

      expect(response.status).toBe(400);
    });

    it('should return 400 when critique field is missing', async () => {
      const response = await request(mealplansApp)
        .post('/session-1/critique')
        .send({});

      expect(response.status).toBe(400);
    });

    it('requires TypeSafe credentials even when OpenAI is configured', async () => {
      vi.stubEnv('TYPESAFE_API_KEY', '  ');
      vi.stubEnv('OPENAI_API_KEY', 'unused-openai-key');
      mockSessionRepo.findById.mockResolvedValue(createTestSession());

      const response = await request(mealplansApp)
        .post('/session-1/critique')
        .send({ critique: 'Change Monday dinner' });

      const body = response.body as ApiResponse;
      expect(response.status).toBe(500);
      expect(body.error?.code).toBe('MISSING_API_KEY');
      expect(body.error?.message).toContain('TypeSafe');
      expect(mockProcessCritique).not.toHaveBeenCalled();
      expect(mockSessionRepo.applyCritiqueUpdates).not.toHaveBeenCalled();
    });

    it('passes the trimmed TypeSafe key to the meal service', async () => {
      vi.stubEnv('TYPESAFE_API_KEY', '  typesafe-key  ');
      const session = createTestSession();
      mockSessionRepo.findById.mockResolvedValue(session);
      mockProcessCritique.mockResolvedValue({ explanation: 'No changes.', operations: [] });
      mockApplyOperations.mockReturnValue({ updatedPlan: session.plan, errors: [] });

      const response = await request(mealplansApp)
        .post('/session-1/critique')
        .send({ critique: 'Looks good' });

      expect(response.status).toBe(200);
      expect(mockProcessCritique).toHaveBeenCalledWith(session, 'Looks good', 'typesafe-key', undefined);
    });

    it('does not save a partial draft or its history when validation fails', async () => {
      const session = createTestSession();
      mockSessionRepo.findById.mockResolvedValue(session);
      mockProcessCritique.mockResolvedValue({
        explanation: 'Attempted change.',
        operations: [{ day_index: 0, meal_type: 'dinner', new_meal_id: null }],
      });
      mockApplyOperations.mockReturnValue({ updatedPlan: [], errors: ['Invalid change'] });

      const response = await request(mealplansApp)
        .post('/session-1/critique')
        .send({ critique: 'Change some meals' });

      const body = response.body as ApiResponse<CritiqueResponseData>;
      expect(response.status).toBe(200);
      expect(body.data?.plan).toEqual(session.plan);
      expect(body.data?.explanation).toContain('No changes were applied');
      expect(body.data?.errors).toEqual(['Invalid change']);
      expect(body.data?.outcome).toBe('validation_failed');
      expect(mockSessionRepo.applyCritiqueUpdates).not.toHaveBeenCalled();
    });

    it('exposes provider failure without saving an unverified plan', async () => {
      mockSessionRepo.findById.mockResolvedValue(createTestSession());
      mockProcessCritique.mockRejectedValue(new AppError(502, 'JEV_INVALID_RESPONSE', 'Invalid Jev response'));

      const response = await request(mealplansApp)
        .post('/session-1/critique')
        .send({ critique: 'Change Monday dinner' });

      const body = response.body as ApiResponse;
      expect(response.status).toBe(502);
      expect(body.error?.code).toBe('JEV_INVALID_RESPONSE');
      expect(mockSessionRepo.applyCritiqueUpdates).not.toHaveBeenCalled();
    });
  });

  describe('POST /mealplans/:sessionId/revise', () => {
    beforeEach(() => {
      vi.stubEnv('TYPESAFE_API_KEY', 'test-typesafe-key');
    });

    it('requires TypeSafe credentials for finalized revisions', async () => {
      vi.stubEnv('TYPESAFE_API_KEY', '');
      mockSessionRepo.findById.mockResolvedValue(createTestSession({ is_finalized: true }));

      const response = await request(mealplansApp)
        .post('/session-1/revise')
        .send({ critique: 'Change Monday dinner' });

      const body = response.body as ApiResponse;
      expect(response.status).toBe(500);
      expect(body.error?.code).toBe('MISSING_API_KEY');
      expect(mockProcessCritique).not.toHaveBeenCalled();
    });

    it('records clarification without reconciling recency for an unchanged finalized plan', async () => {
      const session = createTestSession({ is_finalized: true });
      mockSessionRepo.findById.mockResolvedValue(session);
      mockProcessCritique.mockResolvedValue({ explanation: 'Which day?', operations: [] });
      mockApplyOperations.mockReturnValue({ updatedPlan: session.plan, errors: [] });

      const response = await request(mealplansApp)
        .post('/session-1/revise')
        .send({ critique: 'Something different' });

      const body = response.body as ApiResponse<ReviseResponseData>;
      expect(response.status).toBe(200);
      expect(body.data?.plan).toEqual(session.plan);
      expect(body.data?.recency_reconciled).toBe(false);
      expect(mockSessionRepo.applyCritiqueUpdates).toHaveBeenCalledWith(
        'session-1',
        { role: 'user', content: 'Something different' },
        { role: 'assistant', content: 'Which day?', operations: [] },
        session.plan,
        session,
        expect.objectContaining({ expectedRevision: 2 })
      );
      expect(mockReconcileMealLastPlannedForPlanChange).not.toHaveBeenCalled();
      expect(mockSessionRepo.update).not.toHaveBeenCalled();
    });

    it('does not reconcile recency when returned operations leave the actual plan unchanged', async () => {
      const session = createTestSession({ is_finalized: true });
      mockSessionRepo.findById.mockResolvedValue(session);
      mockProcessCritique.mockResolvedValue({ explanation: 'Already assigned.', operations: [{ day_index: 0, meal_track: 'family', meal_type: 'dinner', new_meal_id: 'meal-2' }] });
      mockApplyOperations.mockReturnValue({ updatedPlan: session.plan.map((entry) => ({ ...entry })), errors: [] });
      const response = await request(mealplansApp).post('/session-1/revise').send({ critique: 'Keep Monday dinner' });
      const body = response.body as ApiResponse<ReviseResponseData>;
      expect(response.status).toBe(200);
      expect(body.data?.recency_reconciled).toBe(false);
      expect(mockReconcileMealLastPlannedForPlanChange).not.toHaveBeenCalled();
    });

    it('should revise a finalized session, append history, and reconcile recency', async () => {
      const session = createTestSession({ is_finalized: true });
      const updatedPlan: MealPlanEntry[] = [
        {
          day_index: 0,
          meal_type: 'breakfast',
          meal_id: 'meal-1',
          meal_name: 'Oatmeal',
        },
        {
          day_index: 0,
          meal_type: 'lunch',
          meal_id: 'meal-3',
          meal_name: 'Sandwich',
        },
        { day_index: 0, meal_type: 'dinner', meal_id: null, meal_name: null },
      ];
      const operations: CritiqueOperation[] = [
        { day_index: 0, meal_type: 'dinner', new_meal_id: null },
      ];

      mockSessionRepo.findById.mockResolvedValue(session);
      mockProcessCritique.mockResolvedValue({
        explanation: 'Removed Monday dinner.',
        operations,
      });
      mockApplyOperations.mockReturnValue({
        updatedPlan,
        errors: [],
      });
      mockSessionRepo.applyCritiqueUpdates.mockResolvedValue(true);
      mockReconcileMealLastPlannedForPlanChange.mockResolvedValue({
        affectedMealIds: ['meal-2'],
      });

      const response = await request(mealplansApp)
        .post('/session-1/revise')
        .send({ critique: 'Remove Monday dinner' });

      const body = response.body as ApiResponse<ReviseResponseData>;
      expect(response.status).toBe(200);
      expect(body.success).toBe(true);
      expect(body.data?.plan).toEqual(updatedPlan);
      expect(body.data?.explanation).toBe('Removed Monday dinner.');
      expect(body.data?.operations).toEqual(operations);
      expect(body.data?.errors).toEqual([]);
      expect(body.data?.recency_reconciled).toBe(true);
      expect(mockSessionRepo.applyCritiqueUpdates).toHaveBeenCalledWith(
        'session-1',
        { role: 'user', content: 'Remove Monday dinner' },
        { role: 'assistant', content: 'Removed Monday dinner.', operations, previous_assignments: session.plan.filter((entry) => entry.meal_type === 'dinner') },
        updatedPlan,
        session,
        expect.objectContaining({ expectedRevision: 2 })
      );
      expect(mockReconcileMealLastPlannedForPlanChange).toHaveBeenCalledWith({
        previousPlan: session.plan,
        nextPlan: updatedPlan,
        sessionRepository: mockSessionRepo,
        mealRepository: mockMealRepo,
      });
    });

    it('should reject draft sessions with guidance to use critique', async () => {
      const session = createTestSession({ is_finalized: false });
      mockSessionRepo.findById.mockResolvedValue(session);

      const response = await request(mealplansApp)
        .post('/session-1/revise')
        .send({ critique: 'Change Monday dinner' });

      const body = response.body as ApiResponse;
      expect(response.status).toBe(400);
      expect(body.error?.code).toBe('SESSION_NOT_FINALIZED');
      expect(body.error?.message).toContain('brados mealplan critique');
      expect(mockProcessCritique).not.toHaveBeenCalled();
    });

    it('should return 404 for non-existent session', async () => {
      mockSessionRepo.findById.mockResolvedValue(null);

      const response = await request(mealplansApp)
        .post('/non-existent/revise')
        .send({ critique: 'Change something' });

      expect(response.status).toBe(404);
      expect(mockProcessCritique).not.toHaveBeenCalled();
    });

    it('should not persist partial revisions when operations return errors', async () => {
      const session = createTestSession({ is_finalized: true });
      const updatedPlan: MealPlanEntry[] = [
        {
          day_index: 0,
          meal_type: 'breakfast',
          meal_id: 'meal-1',
          meal_name: 'Oatmeal',
        },
        {
          day_index: 0,
          meal_type: 'lunch',
          meal_id: 'meal-3',
          meal_name: 'Sandwich',
        },
        { day_index: 0, meal_type: 'dinner', meal_id: null, meal_name: null },
      ];
      const operations: CritiqueOperation[] = [
        { day_index: 0, meal_type: 'dinner', new_meal_id: null },
        { day_index: 2, meal_type: 'dinner', new_meal_id: 'missing-meal' },
      ];

      mockSessionRepo.findById.mockResolvedValue(session);
      mockProcessCritique.mockResolvedValue({
        explanation: 'Tried to revise dinner.',
        operations,
      });
      mockApplyOperations.mockReturnValue({
        updatedPlan,
        errors: ['Meal ID "missing-meal" not found in meals snapshot'],
      });

      const response = await request(mealplansApp)
        .post('/session-1/revise')
        .send({ critique: 'Change some dinners' });

      const body = response.body as ApiResponse<ReviseResponseData>;
      expect(response.status).toBe(200);
      expect(body.success).toBe(true);
      expect(body.data?.plan).toEqual(session.plan);
      expect(body.data?.errors).toEqual([
        'Meal ID "missing-meal" not found in meals snapshot',
      ]);
      expect(body.data?.recency_reconciled).toBe(false);
      expect(body.data?.outcome).toBe('validation_failed');
      expect(mockSessionRepo.applyCritiqueUpdates).not.toHaveBeenCalled();
      expect(mockReconcileMealLastPlannedForPlanChange).not.toHaveBeenCalled();
    });
  });

  describe.each(['critique', 'revise'])('POST /mealplans/:sessionId/%s contract', (endpoint) => {
    beforeEach(() => {
      vi.stubEnv('TYPESAFE_API_KEY', 'test-typesafe-key');
    });

    it('passes context through and returns the explicit outcome', async () => {
      const session = createTestSession({ is_finalized: endpoint === 'revise' });
      const context = { original_request: 'Plan this week', interpretation: 'Preserve breakfasts', calendar_context: 'Tuesday dinner out', planning_week_start: '2026-09-21' };
      mockSessionRepo.findById.mockResolvedValue(session);
      mockProcessCritique.mockResolvedValue({ explanation: 'Which dinner?', operations: [], outcome: 'clarification_required' });
      mockApplyOperations.mockReturnValue({ updatedPlan: session.plan, errors: [] });
      const response = await request(mealplansApp).post(`/session-1/${endpoint}`).send({ critique: 'Change dinner', context });
      const body = response.body as ApiResponse<CritiqueResponseData>;
      expect(response.status).toBe(200);
      expect(body.data?.outcome).toBe('clarification_required');
      expect(mockProcessCritique).toHaveBeenCalledWith(session, 'Change dinner', 'test-typesafe-key', context);
      expect(mockSessionRepo.applyCritiqueUpdates).toHaveBeenCalledWith(
        'session-1',
        { role: 'user', content: 'Change dinner', context },
        expect.anything(),
        session.plan,
        session,
        expect.objectContaining({ expectedRevision: 2 })
      );
    });

    it('stores original assignments for applied edits without treating every displacement as dislike', async () => {
      const session = createTestSession({ is_finalized: endpoint === 'revise' });
      const operations: CritiqueOperation[] = [{ day_index: 0, meal_track: 'family', meal_type: 'dinner', new_meal_id: null }];
      const updatedPlan = session.plan.map((entry) => entry.meal_type === 'dinner' ? { ...entry, meal_id: null, meal_name: null } : entry);
      mockSessionRepo.findById.mockResolvedValue(session);
      mockProcessCritique.mockResolvedValue({ explanation: 'Cleared dinner for your reservation', operations, outcome: 'applied' });
      mockApplyOperations.mockReturnValue({ updatedPlan, errors: [] });
      const response = await request(mealplansApp).post(`/session-1/${endpoint}`).send({ critique: 'Dinner out Monday; remove dinner' });
      expect(response.status).toBe(200);
      expect(mockSessionRepo.applyCritiqueUpdates).toHaveBeenCalledWith('session-1', { role: 'user', content: 'Dinner out Monday; remove dinner' }, {
        role: 'assistant', content: 'Cleared dinner for your reservation', operations,
        previous_assignments: session.plan.filter((entry) => entry.meal_type === 'dinner'),
      }, updatedPlan, session, expect.objectContaining({ expectedRevision: 2 }));
    });

    it('returns 409 and avoids recency writes if the loaded session became stale', async () => {
      const session = createTestSession({ is_finalized: endpoint === 'revise' });
      mockSessionRepo.findById.mockResolvedValue(session);
      mockProcessCritique.mockResolvedValue({ explanation: 'Updated dinner', operations: [{ day_index: 0, meal_track: 'family', meal_type: 'dinner', new_meal_id: null }], outcome: 'applied' });
      mockApplyOperations.mockReturnValue({ updatedPlan: [], errors: [] });
      mockSessionRepo.applyCritiqueUpdates.mockResolvedValue(false);
      const response = await request(mealplansApp).post(`/session-1/${endpoint}`).send({ critique: 'Remove dinner' });
      const body = response.body as ApiResponse;
      expect(response.status).toBe(409);
      expect(body.error?.code).toBe('SESSION_CONFLICT');
      expect(mockReconcileMealLastPlannedForPlanChange).not.toHaveBeenCalled();
    });

    it('uses TypeSafe credentials even when obsolete GPT selection remains configured', async () => {
      vi.stubEnv('MEALPLAN_CRITIQUE_PROVIDER', 'gpt');
      vi.stubEnv('TYPESAFE_API_KEY', '  typesafe-key  ');
      vi.stubEnv('OPENAI_API_KEY', '');
      const session = createTestSession({ is_finalized: endpoint === 'revise' });
      mockSessionRepo.findById.mockResolvedValue(session);
      mockProcessCritique.mockResolvedValue({ explanation: 'No changes', operations: [], outcome: 'no_change_requested' });
      mockApplyOperations.mockReturnValue({ updatedPlan: session.plan, errors: [] });
      const response = await request(mealplansApp).post(`/session-1/${endpoint}`).send({ critique: 'Looks good' });
      expect(response.status).toBe(200);
      expect(mockProcessCritique).toHaveBeenCalledWith(session, 'Looks good', 'typesafe-key', undefined);
    });

    it('cannot use OpenAI credentials in place of a missing TypeSafe key', async () => {
      vi.stubEnv('MEALPLAN_CRITIQUE_PROVIDER', 'gpt');
      vi.stubEnv('TYPESAFE_API_KEY', '  ');
      vi.stubEnv('OPENAI_API_KEY', 'configured-for-another-feature');
      mockSessionRepo.findById.mockResolvedValue(createTestSession({ is_finalized: endpoint === 'revise' }));
      const response = await request(mealplansApp).post(`/session-1/${endpoint}`).send({ critique: 'Looks good' });
      const body = response.body as ApiResponse;
      expect(response.status).toBe(500);
      expect(body.error?.code).toBe('MISSING_API_KEY');
      expect(body.error?.message).toContain('TypeSafe');
      expect(mockProcessCritique).not.toHaveBeenCalled();
    });
  });

  describe('POST /mealplans/:sessionId/finalize', () => {
    it('should finalize and update lastPlanned for all meals in plan', async () => {
      const session = createTestSession();
      const finalized = { ...session, is_finalized: true, updated_at: '2026-09-20T16:00:00.000Z' };
      mockSessionRepo.findById.mockResolvedValue(session);
      mockSessionRepo.finalize.mockResolvedValue(finalized);

      const response = await request(mealplansApp)
        .post('/session-1/finalize')
        .send();

      const body = response.body as ApiResponse<FinalizeResponseData>;
      expect(response.status).toBe(200);
      expect(body.success).toBe(true);
      expect(body.data?.finalized).toBe(true);

      expect(mockMarkPlanMealsLastPlanned).not.toHaveBeenCalled();
      expect(mockSessionRepo.finalize).toHaveBeenCalledWith(
        'session-1',
        session,
        [...new Set(session.plan.flatMap((entry) => entry.meal_id === null ? [] : [entry.meal_id]))],
        expect.objectContaining({
          awayDayIndices: [],
          policyGuard: expect.objectContaining({ expectedRevision: 2 }),
        })
      );
      expect(mockSessionRepo.update).not.toHaveBeenCalled();
    });

    it('delegates the exact snapshot including empty slots to atomic finalization', async () => {
      const plan: MealPlanEntry[] = [
        {
          day_index: 0,
          meal_type: 'breakfast',
          meal_id: 'meal-1',
          meal_name: 'Oatmeal',
        },
        { day_index: 0, meal_type: 'lunch', meal_id: null, meal_name: null },
        {
          day_index: 0,
          meal_type: 'dinner',
          meal_id: 'meal-2',
          meal_name: 'Chicken Stir Fry',
        },
      ];
      const session = createTestSession({ plan });
      mockSessionRepo.findById.mockResolvedValue(session);
      mockSessionRepo.finalize.mockResolvedValue({
        ...session,
        is_finalized: true,
      });

      const response = await request(mealplansApp)
        .post('/session-1/finalize')
        .send();

      expect(response.status).toBe(200);
      expect(mockSessionRepo.finalize).toHaveBeenCalledWith(
        'session-1',
        session,
        [...new Set(session.plan.flatMap((entry) => entry.meal_id === null ? [] : [entry.meal_id]))],
        expect.objectContaining({
          awayDayIndices: [],
          policyGuard: expect.objectContaining({ expectedRevision: 2 }),
        })
      );
      expect(mockMarkPlanMealsLastPlanned).not.toHaveBeenCalled();
    });

    it('should return 400 when already finalized', async () => {
      const session = createTestSession({ is_finalized: true });
      mockSessionRepo.findById.mockResolvedValue(session);

      const response = await request(mealplansApp)
        .post('/session-1/finalize')
        .send();

      const body = response.body as ApiResponse;
      expect(response.status).toBe(400);
      expect(body.error?.code).toBe('SESSION_FINALIZED');
      expect(mockSessionRepo.finalize).not.toHaveBeenCalled();
      expect(mockMarkPlanMealsLastPlanned).not.toHaveBeenCalled();
    });

    it('should return 404 for non-existent session', async () => {
      mockSessionRepo.findById.mockResolvedValue(null);

      const response = await request(mealplansApp)
        .post('/non-existent/finalize')
        .send();

      expect(response.status).toBe(404);
      expect(mockSessionRepo.finalize).not.toHaveBeenCalled();
      expect(mockMarkPlanMealsLastPlanned).not.toHaveBeenCalled();
    });

    it('rejects a stale finalization without writing any meal recency', async () => {
      const session = createTestSession();
      mockSessionRepo.findById.mockResolvedValue(session);
      mockSessionRepo.finalize.mockResolvedValue(null);
      const response = await request(mealplansApp).post('/session-1/finalize').send();
      const body = response.body as ApiResponse;
      expect(response.status).toBe(409);
      expect(body.error?.code).toBe('SESSION_CONFLICT');
      expect(mockSessionRepo.finalize).toHaveBeenCalledWith(
        'session-1',
        session,
        [...new Set(session.plan.flatMap((entry) => entry.meal_id === null ? [] : [entry.meal_id]))],
        expect.objectContaining({
          awayDayIndices: [],
          policyGuard: expect.objectContaining({ expectedRevision: 2 }),
        })
      );
      expect(mockMarkPlanMealsLastPlanned).not.toHaveBeenCalled();
      expect(mockSessionRepo.update).not.toHaveBeenCalled();
    });

    it('does not write meal recency if the finalization transaction fails', async () => {
      mockSessionRepo.findById.mockResolvedValue(createTestSession());
      mockSessionRepo.finalize.mockRejectedValueOnce(new Error('Transaction unavailable'));
      const response = await request(mealplansApp).post('/session-1/finalize').send();
      expect(response.status).toBe(500);
      expect(mockMarkPlanMealsLastPlanned).not.toHaveBeenCalled();
      expect(mockSessionRepo.update).not.toHaveBeenCalled();
    });
  });

  describe('dated meal plan identity and vacation policy', () => {
    it('defaults generation to the Monday of the authoritative planning date and records the policy revision', async () => {
      const meals = createTestMeals();
      const plan = createTestPlan();
      mockReadVacationSnapshot.mockResolvedValue(
        createVacationSnapshot({ revision: 5, planningDate: '2026-09-23' })
      );
      mockMealRepo.findAll.mockResolvedValue(meals);
      mockGenerateMealPlan.mockReturnValue(plan);
      mockSessionRepo.create.mockImplementation(async (data) =>
        createTestSession({
          ...data,
          id: 'session-1',
          created_at: '2026-09-23T12:00:00.000Z',
          updated_at: '2026-09-23T12:00:00.000Z',
        })
      );

      const response = await request(mealplansApp).post('/generate').send();

      const body = response.body as ApiResponse<GenerateResponse>;
      expect(response.status).toBe(201);
      expect(body.data).toEqual(
        expect.objectContaining({
          session_id: 'session-1',
          week_start: '2026-09-21',
          policy_revision: 5,
          away_day_indices: [],
        })
      );
      expect(mockGenerateMealPlan).toHaveBeenCalledWith(meals, undefined, []);
      expect(mockSessionRepo.create).toHaveBeenCalledWith(
        expect.objectContaining({
          week_start: '2026-09-21',
          policy_revision: 5,
        }),
        expect.objectContaining({ expectedRevision: 5 })
      );
    });

    it('masks meals-scoped away dates before generation while ignoring training-only windows', async () => {
      const meals = createTestMeals();
      const plan = createTestPlan();
      mockReadVacationSnapshot.mockResolvedValue(
        createVacationSnapshot({
          revision: 6,
          planningDate: '2026-09-21',
          windows: [
            {
              id: 'training-only',
              startDate: '2026-09-21',
              lastAwayDate: '2026-09-27',
              scopes: ['training'],
            },
            {
              id: 'meal-trip',
              startDate: '2026-09-23',
              lastAwayDate: '2026-09-24',
              scopes: ['meals'],
            },
          ],
        })
      );
      mockMealRepo.findAll.mockResolvedValue(meals);
      mockGenerateMealPlan.mockReturnValue(plan);
      mockSessionRepo.create.mockImplementation(async (data) =>
        createTestSession({ ...data, id: 'session-1' })
      );

      const response = await request(mealplansApp)
        .post('/generate')
        .send({ week_start: '2026-09-21', policy_revision: 6 });

      const body = response.body as ApiResponse<GenerateResponse>;
      expect(response.status).toBe(201);
      expect(mockGenerateMealPlan).toHaveBeenCalledWith(meals, undefined, [2, 3]);
      expect(body.data?.away_day_indices).toEqual([2, 3]);
      expect(body.data?.policy_revision).toBe(6);
      expect(mockSessionRepo.create).toHaveBeenCalledWith(
        expect.objectContaining({
          week_start: '2026-09-21',
          policy_revision: 6,
        }),
        expect.objectContaining({ expectedRevision: 6 })
      );
    });

    it('returns a typed paused response for an all-away week without generating or creating a session', async () => {
      mockReadVacationSnapshot.mockResolvedValue(
        createVacationSnapshot({
          revision: 6,
          planningDate: '2026-09-21',
          windows: [
            {
              id: 'meal-trip',
              startDate: '2026-09-21',
              lastAwayDate: '2026-09-27',
              scopes: ['meals'],
            },
          ],
        })
      );

      const response = await request(mealplansApp)
        .post('/generate')
        .send({ week_start: '2026-09-21', policy_revision: 6 });

      const body = response.body as ApiResponse;
      expect(response.status).toBe(422);
      expect(body.error?.code).toBe('MEAL_PLANNING_PAUSED');
      expect(body.error?.message).toBe('Meal planning paused for this week');
      expect(body.error?.details).toEqual({
        week_start: '2026-09-21',
        policy_revision: 6,
        away_day_indices: [0, 1, 2, 3, 4, 5, 6],
      });
      expect(mockGenerateMealPlan).not.toHaveBeenCalled();
      expect(mockSessionRepo.create).not.toHaveBeenCalled();
    });

    it('rejects a stale policy revision before generation', async () => {
      mockReadVacationSnapshot.mockResolvedValue(
        createVacationSnapshot({ revision: 7, planningDate: '2026-09-21' })
      );

      const response = await request(mealplansApp)
        .post('/generate')
        .send({ week_start: '2026-09-21', policy_revision: 6 });

      const body = response.body as ApiResponse;
      expect(response.status).toBe(409);
      expect(body.error?.code).toBe('VACATION_POLICY_CONFLICT');
      expect(body.error?.details).toEqual(
        expect.objectContaining({ policy_revision: 7 })
      );
      expect(mockMealRepo.findAll).not.toHaveBeenCalled();
      expect(mockSessionRepo.create).not.toHaveBeenCalled();
    });

    it('rejects a transaction race where the policy changes during session creation', async () => {
      mockReadVacationSnapshot.mockResolvedValue(
        createVacationSnapshot({ revision: 8, planningDate: '2026-09-21' })
      );
      mockMealRepo.findAll.mockResolvedValue(createTestMeals());
      mockGenerateMealPlan.mockReturnValue(createTestPlan());
      mockSessionRepo.create.mockRejectedValue(new MealPlanPolicyConflictError());

      const response = await request(mealplansApp)
        .post('/generate')
        .send({ week_start: '2026-09-21', policy_revision: 8 });

      const body = response.body as ApiResponse;
      expect(response.status).toBe(409);
      expect(body.error?.code).toBe('VACATION_POLICY_CONFLICT');
      expect(body.error?.details).toEqual(
        expect.objectContaining({ policy_revision: 8 })
      );
    });

    it('rejects non-Monday and already-ended weeks', async () => {
      mockReadVacationSnapshot.mockResolvedValue(
        createVacationSnapshot({ revision: 2, planningDate: '2026-09-28' })
      );

      const past = await request(mealplansApp)
        .post('/generate')
        .send({ week_start: '2026-09-21', policy_revision: 2 });
      const nonMonday = await request(mealplansApp)
        .post('/generate')
        .send({ week_start: '2026-09-29', policy_revision: 2 });

      expect(past.status).toBe(400);
      expect((past.body as ApiResponse).error?.code).toBe('WEEK_IN_PAST');
      expect(nonMonday.status).toBe(400);
      expect((nonMonday.body as ApiResponse).error?.code).toBe('VALIDATION_ERROR');
      expect(mockGenerateMealPlan).not.toHaveBeenCalled();
    });

    it('uses exact dated lookup for latest and returns the week mask', async () => {
      const dated = createTestSession({ week_start: '2026-09-21' });
      mockReadVacationSnapshot.mockResolvedValue(
        createVacationSnapshot({
          revision: 6,
          planningDate: '2026-09-24',
          windows: [
            {
              id: 'meal-trip',
              startDate: '2026-09-22',
              lastAwayDate: '2026-09-23',
              scopes: ['meals'],
            },
          ],
        })
      );
      mockSessionRepo.findLatestForWeek.mockResolvedValue(dated);

      const response = await request(mealplansApp).get(
        '/latest?week_start=2026-09-21'
      );

      expect(response.status).toBe(200);
      expect(mockSessionRepo.findLatestForWeek).toHaveBeenCalledWith('2026-09-21');
      expect(mockSessionRepo.findLatest).not.toHaveBeenCalled();
      expect(response.body).toEqual({
        success: true,
        data: {
          ...dated,
          feature_flags: { adult_breakfast_enabled: true },
          policy_revision: 6,
          away_day_indices: [1, 2],
        },
      });
    });

    it('returns no dated session when only a legacy latest exists and rejects a non-Monday query', async () => {
      mockSessionRepo.findLatestForWeek.mockResolvedValue(createTestSession());

      const dated = await request(mealplansApp).get(
        '/latest?week_start=2026-09-21'
      );
      const invalid = await request(mealplansApp).get(
        '/latest?week_start=2026-09-22'
      );

      expect(dated.status).toBe(200);
      expect(dated.body).toEqual({ success: true, data: null });
      expect(invalid.status).toBe(400);
      expect(mockSessionRepo.findLatest).not.toHaveBeenCalled();
    });

    it('never date-guesses a legacy session read by id', async () => {
      const legacy = createTestSession();
      mockReadVacationSnapshot.mockResolvedValue(
        createVacationSnapshot({
          revision: 6,
          planningDate: '2026-09-23',
          windows: [
            {
              id: 'meal-trip',
              startDate: '2026-09-22',
              lastAwayDate: '2026-09-27',
              scopes: ['meals'],
            },
          ],
        })
      );
      mockSessionRepo.findById.mockResolvedValue(legacy);

      const response = await request(mealplansApp).get('/session-1');

      const body = response.body as ApiResponse<MealPlanSession & {
        policy_revision: number;
        away_day_indices: number[];
        week_start?: string;
      }>;
      expect(response.status).toBe(200);
      expect(body.data?.week_start).toBeUndefined();
      expect(body.data?.away_day_indices).toEqual([]);
      expect(body.data?.policy_revision).toBe(6);
    });

    it.each(['critique', 'revise'])(
      '%s rejects a stale policy revision before invoking the provider',
      async (endpoint) => {
        vi.stubEnv('TYPESAFE_API_KEY', 'test-typesafe-key');
        mockReadVacationSnapshot.mockResolvedValue(
          createVacationSnapshot({ revision: 9, planningDate: '2026-09-23' })
        );
        mockSessionRepo.findById.mockResolvedValue(
          createTestSession({
            is_finalized: endpoint === 'revise',
            week_start: '2026-09-21',
          })
        );

        const response = await request(mealplansApp)
          .post(`/session-1/${endpoint}`)
          .send({ critique: 'Change Monday dinner', policy_revision: 8 });

        const body = response.body as ApiResponse;
        expect(response.status).toBe(409);
        expect(body.error?.code).toBe('VACATION_POLICY_CONFLICT');
        expect(body.error?.details).toEqual(
          expect.objectContaining({ policy_revision: 9 })
        );
        expect(mockProcessCritique).not.toHaveBeenCalled();
        expect(mockSessionRepo.applyCritiqueUpdates).not.toHaveBeenCalled();
      }
    );

    it.each(['critique', 'revise'])(
      '%s maps a transactional policy race to 409 without recency writes',
      async (endpoint) => {
        vi.stubEnv('TYPESAFE_API_KEY', 'test-typesafe-key');
        const session = createTestSession({
          is_finalized: endpoint === 'revise',
          week_start: '2026-09-21',
        });
        mockSessionRepo.findById.mockResolvedValue(session);
        mockProcessCritique.mockResolvedValue({
          explanation: 'Updated dinner.',
          operations: [],
          outcome: 'applied',
        });
        mockApplyOperations.mockReturnValue({ updatedPlan: session.plan, errors: [] });
        mockSessionRepo.applyCritiqueUpdates.mockRejectedValue(
          new MealPlanPolicyConflictError()
        );

        const response = await request(mealplansApp)
          .post(`/session-1/${endpoint}`)
          .send({ critique: 'Update dinner', policy_revision: 2 });

        const body = response.body as ApiResponse;
        expect(response.status).toBe(409);
        expect(body.error?.code).toBe('VACATION_POLICY_CONFLICT');
        expect(mockReconcileMealLastPlannedForPlanChange).not.toHaveBeenCalled();
      }
    );

    it.each(['critique', 'revise'])(
      '%s reports an away-day operation as paused without filling or persisting it',
      async (endpoint) => {
        vi.stubEnv('TYPESAFE_API_KEY', 'test-typesafe-key');
        const session = createTestSession({
          is_finalized: endpoint === 'revise',
          week_start: '2026-09-21',
        });
        mockReadVacationSnapshot.mockResolvedValue(
          createVacationSnapshot({
            revision: 6,
            planningDate: '2026-09-22',
            windows: [
              {
                id: 'meal-trip',
                startDate: '2026-09-22',
                lastAwayDate: '2026-09-22',
                scopes: ['meals'],
              },
            ],
          })
        );
        mockSessionRepo.findById.mockResolvedValue(session);
        mockProcessCritique.mockResolvedValue({
          explanation: 'Tried to replace Tuesday dinner.',
          operations: [
            {
              day_index: 1,
              meal_track: 'family',
              meal_type: 'dinner',
              new_meal_id: 'meal-2',
            },
          ],
          outcome: 'applied',
        });

        const response = await request(mealplansApp)
          .post(`/session-1/${endpoint}`)
          .send({ critique: 'Replace Tuesday dinner' });

        const body = response.body as ApiResponse<CritiqueResponseData>;
        expect(response.status).toBe(200);
        expect(body.data?.outcome).toBe('paused');
        expect(body.data?.away_day_indices).toEqual([1]);
        expect(body.data?.policy_revision).toBe(6);
        expect(body.data?.plan).toEqual(session.plan);
        expect(body.data?.errors).toEqual([]);
        expect(body.data?.explanation).toContain('paused');
        expect(mockApplyOperations).not.toHaveBeenCalled();
        expect(mockSessionRepo.applyCritiqueUpdates).not.toHaveBeenCalled();
        expect(mockReconcileMealLastPlannedForPlanChange).not.toHaveBeenCalled();
      }
    );

    it.each(['critique', 'revise'])(
      '%s returns paused for a fully away week before calling the provider',
      async (endpoint) => {
        vi.stubEnv('TYPESAFE_API_KEY', 'test-typesafe-key');
        const session = createTestSession({
          is_finalized: endpoint === 'revise',
          week_start: '2026-09-21',
        });
        mockReadVacationSnapshot.mockResolvedValue(
          createVacationSnapshot({
            revision: 6,
            planningDate: '2026-09-23',
            windows: [
              {
                id: 'meal-week',
                startDate: '2026-09-21',
                lastAwayDate: '2026-09-27',
                scopes: ['meals'],
              },
            ],
          })
        );
        mockSessionRepo.findById.mockResolvedValue(session);

        const response = await request(mealplansApp)
          .post(`/session-1/${endpoint}`)
          .send({ critique: 'Plan something for this week' });

        const body = response.body as ApiResponse<CritiqueResponseData>;
        expect(response.status).toBe(200);
        expect(body.data?.outcome).toBe('paused');
        expect(body.data?.plan).toEqual(session.plan);
        expect(body.data?.away_day_indices).toEqual([0, 1, 2, 3, 4, 5, 6]);
        expect(body.data?.policy_revision).toBe(6);
        expect(mockProcessCritique).not.toHaveBeenCalled();
        expect(mockSessionRepo.applyCritiqueUpdates).not.toHaveBeenCalled();
      }
    );

    it('rejects a stale finalize policy revision and a transactional policy race without recency writes', async () => {
      const session = createTestSession({ week_start: '2026-09-21' });
      mockReadVacationSnapshot.mockResolvedValue(
        createVacationSnapshot({ revision: 7, planningDate: '2026-09-23' })
      );
      mockSessionRepo.findById.mockResolvedValue(session);

      const stale = await request(mealplansApp)
        .post('/session-1/finalize')
        .send({ policy_revision: 6 });
      expect(stale.status).toBe(409);
      expect((stale.body as ApiResponse).error?.code).toBe('VACATION_POLICY_CONFLICT');
      expect(mockSessionRepo.finalize).not.toHaveBeenCalled();

      mockSessionRepo.finalize.mockRejectedValueOnce(
        new MealPlanPolicyConflictError()
      );
      const raced = await request(mealplansApp)
        .post('/session-1/finalize')
        .send({ policy_revision: 7 });
      expect(raced.status).toBe(409);
      expect((raced.body as ApiResponse).error?.code).toBe('VACATION_POLICY_CONFLICT');
      expect(mockMarkPlanMealsLastPlanned).not.toHaveBeenCalled();
    });

    it('passes the week mask and policy guard to atomic finalization', async () => {
      const session = createTestSession({
        week_start: '2026-09-21',
        plan: [
          createMealPlanEntry({ day_index: 0, meal_id: 'away', meal_name: 'Away dinner' }),
          createMealPlanEntry({ day_index: 2, meal_id: 'home', meal_name: 'Home dinner' }),
        ],
      });
      const finalized = { ...session, is_finalized: true };
      mockReadVacationSnapshot.mockResolvedValue(
        createVacationSnapshot({
          revision: 9,
          planningDate: '2026-09-21',
          windows: [
            {
              id: 'meal-trip',
              startDate: '2026-09-21',
              lastAwayDate: '2026-09-21',
              scopes: ['meals'],
            },
          ],
        })
      );
      mockSessionRepo.findById.mockResolvedValue(session);
      mockSessionRepo.finalize.mockResolvedValue(finalized);

      const response = await request(mealplansApp)
        .post('/session-1/finalize')
        .send({ policy_revision: 9 });

      const body = response.body as ApiResponse<FinalizeResponseData>;
      expect(response.status).toBe(200);
      expect(body.data).toEqual({
        finalized: true,
        week_start: '2026-09-21',
        policy_revision: 9,
        away_day_indices: [0],
      });
      expect(mockSessionRepo.finalize).toHaveBeenCalledWith(
        'session-1',
        session,
        ['away', 'home'],
        expect.objectContaining({
          awayDayIndices: [0],
          policyGuard: expect.objectContaining({ expectedRevision: 9 }),
        })
      );
      expect(mockMarkPlanMealsLastPlanned).not.toHaveBeenCalled();
    });

    it('rejects finalization when every date in the dated week is away', async () => {
      const session = createTestSession({ week_start: '2026-09-21' });
      mockReadVacationSnapshot.mockResolvedValue(
        createVacationSnapshot({
          revision: 6,
          planningDate: '2026-09-23',
          windows: [
            {
              id: 'meal-week',
              startDate: '2026-09-21',
              lastAwayDate: '2026-09-27',
              scopes: ['meals'],
            },
          ],
        })
      );
      mockSessionRepo.findById.mockResolvedValue(session);

      const response = await request(mealplansApp)
        .post('/session-1/finalize')
        .send({ policy_revision: 6 });

      const body = response.body as ApiResponse;
      expect(response.status).toBe(422);
      expect(body.error?.code).toBe('MEAL_PLANNING_PAUSED');
      expect(body.error?.message).toBe('Meal planning paused for this week');
      expect(mockSessionRepo.finalize).not.toHaveBeenCalled();
      expect(mockMarkPlanMealsLastPlanned).not.toHaveBeenCalled();
    });

    it('derives a shopping list only from eligible dates while preserving the saved plan', async () => {
      const away = createMealPlanEntry({
        day_index: 0,
        meal_id: 'away-meal',
        meal_name: 'Away dinner',
      });
      const home = createMealPlanEntry({
        day_index: 2,
        meal_id: 'home-meal',
        meal_name: 'Home dinner',
      });
      const session = createTestSession({
        week_start: '2026-09-21',
        plan: [away, home],
      });
      mockReadVacationSnapshot.mockResolvedValue(
        createVacationSnapshot({
          revision: 6,
          planningDate: '2026-09-21',
          windows: [
            {
              id: 'meal-trip',
              startDate: '2026-09-21',
              lastAwayDate: '2026-09-21',
              scopes: ['meals'],
            },
          ],
        })
      );
      mockSessionRepo.findById.mockResolvedValue(session);
      const recipes = [createRecipe({ meal_id: 'home-meal' })];
      const ingredients = [createIngredient({ id: 'ing-1' })];
      mockRecipeRepo.findByMealIds.mockResolvedValue(recipes);
      mockIngredientRepo.findForRecipes.mockResolvedValue(ingredients);
      mockBuildShoppingList.mockReturnValue({ sections: [] });

      const response = await request(mealplansApp).get('/session-1/shopping-list');

      expect(response.status).toBe(200);
      expect(mockRecipeRepo.findByMealIds).toHaveBeenCalledWith(['home-meal']);
      expect(mockIngredientRepo.findForRecipes).toHaveBeenCalledWith(recipes);
      expect(mockRecipeRepo.findAll).not.toHaveBeenCalled();
      expect(mockIngredientRepo.findAll).not.toHaveBeenCalled();
      expect(mockBuildShoppingList).toHaveBeenCalledWith([home], recipes, ingredients);
      expect(response.body).toEqual({
        success: true,
        data: {
          session_id: 'session-1',
          week_start: '2026-09-21',
          policy_revision: 6,
          away_day_indices: [0],
          plan_scope: 'eligible_dates',
          sections: [],
        },
      });
      expect(session.plan).toEqual([away, home]);
    });
  });

  describe('DELETE /mealplans/:sessionId', () => {
    it('should delete a draft session without recency side effects', async () => {
      const session = createTestSession({ is_finalized: false });
      mockSessionRepo.findById.mockResolvedValue(session);
      mockSessionRepo.delete.mockResolvedValue(true);

      const response = await request(mealplansApp).delete('/session-1').send();

      const body = response.body as ApiResponse<DeleteResponseData>;
      expect(response.status).toBe(200);
      expect(body.success).toBe(true);
      expect(body.data).toEqual({
        deleted: true,
        was_finalized: false,
        recency_reconciled: false,
      });
      expect(mockSessionRepo.delete).toHaveBeenCalledWith('session-1');
      expect(mockReconcileMealLastPlanned).not.toHaveBeenCalled();
    });

    it('should delete a finalized session and reconcile affected meal recency', async () => {
      const plan: MealPlanEntry[] = [
        createMealPlanEntry({ meal_id: 'meal-1', meal_name: 'Oatmeal' }),
        createMealPlanEntry({
          meal_id: 'meal-2',
          meal_name: 'Chicken Stir Fry',
        }),
      ];
      const session = createTestSession({ plan, is_finalized: true });
      mockSessionRepo.findById.mockResolvedValue(session);
      mockSessionRepo.delete.mockResolvedValue(true);

      const response = await request(mealplansApp).delete('/session-1').send();

      const body = response.body as ApiResponse<DeleteResponseData>;
      expect(response.status).toBe(200);
      expect(body.data).toEqual({
        deleted: true,
        was_finalized: true,
        recency_reconciled: true,
      });
      expect(mockReconcileMealLastPlanned).toHaveBeenCalledWith(
        mockMealRepo,
        mockSessionRepo,
        ['meal-1', 'meal-2']
      );
    });

    it('should make latest return the next newest session after deleting the newest draft', async () => {
      const newest = createTestSession({
        id: 'session-new',
        is_finalized: false,
      });
      const older = createTestSession({
        id: 'session-old',
        created_at: '2026-06-07T00:00:00.000Z',
      });
      mockSessionRepo.findById.mockResolvedValue(newest);
      mockSessionRepo.delete.mockResolvedValue(true);
      mockSessionRepo.findLatest.mockResolvedValue(older);

      const deleteResponse = await request(mealplansApp)
        .delete('/session-new')
        .send();
      const latestResponse = await request(mealplansApp).get('/latest');

      expect(deleteResponse.status).toBe(200);
      expect(latestResponse.status).toBe(200);
      expect(latestResponse.body).toEqual({
        success: true,
        data: {
          ...older,
          feature_flags: { adult_breakfast_enabled: true },
          policy_revision: 2,
          away_day_indices: [],
        },
      });
    });

    it('should make latest return null after deleting the only draft session', async () => {
      const session = createTestSession({
        id: 'session-only',
        is_finalized: false,
      });
      mockSessionRepo.findById.mockResolvedValue(session);
      mockSessionRepo.delete.mockResolvedValue(true);
      mockSessionRepo.findLatest.mockResolvedValue(null);

      const deleteResponse = await request(mealplansApp)
        .delete('/session-only')
        .send();
      const latestResponse = await request(mealplansApp).get('/latest');

      expect(deleteResponse.status).toBe(200);
      expect(latestResponse.status).toBe(200);
      expect(latestResponse.body).toEqual({ success: true, data: null });
    });

    it('should return 404 when deleting a missing session', async () => {
      mockSessionRepo.findById.mockResolvedValue(null);

      const response = await request(mealplansApp)
        .delete('/non-existent')
        .send();

      expect(response.status).toBe(404);
      expect(response.body).toEqual({
        success: false,
        error: {
          code: 'NOT_FOUND',
          message: 'MealPlanSession with id non-existent not found',
        },
      });
      expect(mockSessionRepo.delete).not.toHaveBeenCalled();
    });
  });
});
