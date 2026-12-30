import { activeMealPlan, activeMealPlanSession, activePlanningMeals, mealPlanFeatureFlags, preserveDisabledEntries } from '../services/mealplan-features.service.js';
import { type Request, type Response, type NextFunction } from 'express';
import { isDeepStrictEqual } from 'node:util';
import { info } from 'firebase-functions/logger';
import {
  errorHandler,
  NotFoundError,
  AppError,
} from '../middleware/error-handler.js';
import { createBaseApp } from '../middleware/create-resource-router.js';
import { asyncHandler } from '../middleware/async-handler.js';
import { validate } from '../middleware/validate.js';
import { MealRepository } from '../repositories/meal.repository.js';
import { MealPlanSessionRepository } from '../repositories/mealplan-session.repository.js';
import { RecipeRepository } from '../repositories/recipe.repository.js';
import { IngredientRepository } from '../repositories/ingredient.repository.js';
import { getFirestoreDb } from '../firebase.js';
import {
  generateMealPlan,
  InsufficientMealsError,
  MealPlanningPausedError,
} from '../services/mealplan-generation.service.js';
import { processCritique } from '../services/mealplan-critique.service.js';
import { applyOperations } from '../services/mealplan-operations.service.js';
import {
  getUniquePlannedMealIds,
  reconcileMealLastPlanned,
  reconcileMealLastPlannedForPlanChange,
} from '../services/mealplan-recency.service.js';
import { buildShoppingList } from '../services/shopping-list.service.js';
import {
  critiqueInputSchema,
  finalizeMealPlanInputSchema,
  generateMealPlanInputSchema,
  mealPlanSessionQuerySchema,
  MealPlanPolicyConflictError,
  type ConversationMessage,
  type CritiqueResponse,
  type MealPlanSession,
  type MealPlanPolicyMetadata,
  type VacationSnapshot,
} from '../shared.js';
import { readVacationSnapshot } from '../services/vacation.service.js';
import {
  createMealPlanPolicyGuard,
  mealPlanPolicyMetadata,
  mealPlanWeekContext,
  pausedOperationDayIndices,
} from '../services/mealplan-vacation.service.js';

const app = createBaseApp('mealplans');
app.use((_req, res, next) => {
  res.set('Cache-Control', 'private, no-store');
  next();
});

// Lazy repository initialization
let mealRepo: MealRepository | null = null;
let sessionRepo: MealPlanSessionRepository | null = null;
let recipeRepo: RecipeRepository | null = null;
let ingredientRepo: IngredientRepository | null = null;

function getMealRepo(): MealRepository {
  if (mealRepo === null) {
    mealRepo = new MealRepository(getFirestoreDb());
  }
  return mealRepo;
}

function getSessionRepo(): MealPlanSessionRepository {
  if (sessionRepo === null) {
    sessionRepo = new MealPlanSessionRepository(getFirestoreDb());
  }
  return sessionRepo;
}

function getRecipeRepo(): RecipeRepository {
  if (recipeRepo === null) {
    recipeRepo = new RecipeRepository(getFirestoreDb());
  }
  return recipeRepo;
}

function getIngredientRepo(): IngredientRepository {
  if (ingredientRepo === null) {
    ingredientRepo = new IngredientRepository(getFirestoreDb());
  }
  return ingredientRepo;
}

function buildAssistantHistory(session: MealPlanSession, response: CritiqueResponse): ConversationMessage {
  const previousAssignments = session.plan.filter((entry) => response.operations.some((operation) =>
    operation.day_index === entry.day_index
    && (operation.meal_track ?? 'family') === entry.meal_track
    && operation.meal_type === entry.meal_type
    && operation.new_meal_id !== entry.meal_id
  )).map((entry) => ({ ...entry }));
  return {
    role: 'assistant',
    content: response.explanation,
    operations: response.operations,
    ...(previousAssignments.length === 0 ? {} : { previous_assignments: previousAssignments }),
  };
}

function getCritiqueApiKey(): string {
  const apiKey = process.env['TYPESAFE_API_KEY']?.trim() ?? '';
  if (apiKey === '') {
    throw new AppError(500, 'MISSING_API_KEY', 'TypeSafe API key is not configured');
  }
  return apiKey;
}

function vacationPolicyConflict(
  snapshot: VacationSnapshot,
  weekStart?: string,
  awayDayIndices: number[] = [],
  currentRevision: number = snapshot.revision
): AppError {
  return new AppError(
    409,
    'VACATION_POLICY_CONFLICT',
    'Vacation policy changed. Reload the meal plan and vacation state before retrying.',
    {
      policy_revision: currentRevision,
      ...(weekStart === undefined
        ? {}
        : { week_start: weekStart, away_day_indices: awayDayIndices }),
    }
  );
}

function assertRequestedPolicyRevision(
  snapshot: VacationSnapshot,
  requestedRevision: number | undefined,
  weekStart?: string,
  awayDayIndices: number[] = []
): void {
  if (requestedRevision !== undefined && requestedRevision !== snapshot.revision) {
    throw vacationPolicyConflict(snapshot, weekStart, awayDayIndices);
  }
}

function mealPlanResponseData(
  session: MealPlanSession,
  snapshot: VacationSnapshot
): MealPlanSession & { feature_flags: ReturnType<typeof mealPlanFeatureFlags> } & MealPlanPolicyMetadata {
  return {
    ...activeMealPlanSession(session),
    feature_flags: mealPlanFeatureFlags(),
    ...mealPlanPolicyMetadata(session, snapshot),
  };
}

function rethrowPolicyConflict(
  error: unknown,
  snapshot: VacationSnapshot,
  weekStart?: string,
  awayDayIndices: number[] = []
): never {
  if (error instanceof MealPlanPolicyConflictError) {
    throw vacationPolicyConflict(
      snapshot,
      weekStart,
      awayDayIndices,
      error.currentRevision
    );
  }
  throw error;
}

function isFullyAwayMealWeek(session: MealPlanSession, awayDayIndices: number[]): boolean {
  return session.week_start !== undefined && awayDayIndices.length === 7;
}

// POST /mealplans/generate
app.post(
  '/generate',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const input = generateMealPlanInputSchema.parse(req.body ?? {});
    const snapshot = await readVacationSnapshot();
    const week = mealPlanWeekContext(snapshot, input.week_start);
    assertRequestedPolicyRevision(
      snapshot,
      input.policy_revision,
      week.weekStart,
      week.awayDayIndices
    );
    if (week.weekStart < week.planningWeekStart) {
      throw new AppError(
        400,
        'WEEK_IN_PAST',
        'Meal plan week must be the current or a future planning week.',
        {
          week_start: week.weekStart,
          planning_week_start: week.planningWeekStart,
          policy_revision: snapshot.revision,
        }
      );
    }
    if (week.awayDayIndices.length === 7) {
      throw new AppError(
        422,
        'MEAL_PLANNING_PAUSED',
        'Meal planning paused for this week',
        {
          week_start: week.weekStart,
          policy_revision: snapshot.revision,
          away_day_indices: week.awayDayIndices,
        }
      );
    }

    const meals = await getMealRepo().findAll();

    try {
      const plan = generateMealPlan(meals, undefined, week.awayDayIndices);

      const session = await getSessionRepo().create(
        {
          week_start: week.weekStart,
          policy_revision: snapshot.revision,
          plan,
          meals_snapshot: activePlanningMeals(meals),
          history: [],
          is_finalized: false,
        },
        createMealPlanPolicyGuard(snapshot.revision)
      );

      res.status(201).json({
        success: true,
        data: {
          session_id: session.id,
          week_start: week.weekStart,
          policy_revision: snapshot.revision,
          away_day_indices: week.awayDayIndices,
          feature_flags: mealPlanFeatureFlags(),
          plan: activeMealPlan(session.plan),
        },
      });
    } catch (error) {
      if (error instanceof InsufficientMealsError) {
        throw new AppError(422, 'INSUFFICIENT_MEALS', error.message);
      }
      if (error instanceof MealPlanningPausedError) {
        throw new AppError(
          422,
          'MEAL_PLANNING_PAUSED',
          'Meal planning paused for this week',
          {
            week_start: week.weekStart,
            policy_revision: snapshot.revision,
            away_day_indices: week.awayDayIndices,
          }
        );
      }
      rethrowPolicyConflict(error, snapshot, week.weekStart, week.awayDayIndices);
    }
  })
);

// GET /mealplans/latest
app.get(
  '/latest',
  asyncHandler(async (req: Request, res: Response, _next: NextFunction) => {
    const query = mealPlanSessionQuerySchema.parse(req.query);
    const readStart = Date.now();
    const latest = query.week_start === undefined
      ? await getSessionRepo().findLatest()
      : await getSessionRepo().findLatestForWeek(query.week_start);
    info('mealplans:latest_read', {
      elapsed_ms: Date.now() - readStart,
      found: latest !== null,
      sessionId: latest?.id,
    });
    if (
      latest === null ||
      (query.week_start !== undefined && latest.week_start !== query.week_start)
    ) {
      res.json({ success: true, data: null });
      return;
    }
    const snapshot = await readVacationSnapshot();
    res.json({ success: true, data: mealPlanResponseData(latest, snapshot) });
  })
);

// GET /mealplans/:sessionId/shopping-list
app.get(
  '/:sessionId/shopping-list',
  asyncHandler(async (req: Request, res: Response, next: NextFunction) => {
    const sessionId = req.params['sessionId'] ?? '';
    const session = await getSessionRepo().findById(sessionId);
    if (session === null) {
      next(new NotFoundError('MealPlanSession', sessionId));
      return;
    }

    const snapshot = await readVacationSnapshot();
    const metadata = mealPlanPolicyMetadata(session, snapshot);
    const awayDays = new Set(metadata.away_day_indices);

    const plan = session.plan.filter((entry) => !awayDays.has(entry.day_index));
    const recipes = await getRecipeRepo().findByMealIds(getUniquePlannedMealIds(plan));
    const ingredients = await getIngredientRepo().findForRecipes(recipes);
    const shoppingList = buildShoppingList(plan, recipes, ingredients);

    res.json({
      success: true,
      data: {
        session_id: sessionId,
        ...metadata,
        plan_scope: metadata.away_day_indices.length > 0 ? 'eligible_dates' : 'saved_plan',
        ...shoppingList,
      },
    });
  })
);

// GET /mealplans/:sessionId
app.get(
  '/:sessionId',
  asyncHandler(async (req: Request, res: Response, next: NextFunction) => {
    const sessionId = req.params['sessionId'] ?? '';
    const session = await getSessionRepo().findById(sessionId);
    if (session === null) {
      next(new NotFoundError('MealPlanSession', sessionId));
      return;
    }
    const snapshot = await readVacationSnapshot();
    res.json({ success: true, data: mealPlanResponseData(session, snapshot) });
  })
);

// DELETE /mealplans/:sessionId
app.delete(
  '/:sessionId',
  asyncHandler(async (req: Request, res: Response, next: NextFunction) => {
    const sessionId = req.params['sessionId'] ?? '';
    const session = await getSessionRepo().findById(sessionId);
    if (session === null) {
      next(new NotFoundError('MealPlanSession', sessionId));
      return;
    }

    const wasFinalized = session.is_finalized;
    const affectedMealIds = getUniquePlannedMealIds(session.plan);
    const deleted = await getSessionRepo().delete(sessionId);
    if (!deleted) {
      next(new NotFoundError('MealPlanSession', sessionId));
      return;
    }

    if (wasFinalized) {
      await reconcileMealLastPlanned(
        getMealRepo(),
        getSessionRepo(),
        affectedMealIds
      );
    }

    res.json({
      success: true,
      data: {
        deleted: true,
        was_finalized: wasFinalized,
        recency_reconciled: wasFinalized,
      },
    });
  })
);

// POST /mealplans/:sessionId/critique
app.post(
  '/:sessionId/critique',
  validate(critiqueInputSchema),
  asyncHandler(async (req: Request, res: Response, next: NextFunction) => {
    const requestStart = Date.now();
    const sessionId = req.params['sessionId'] ?? '';

    // Phase 1: Firestore read
    const firestoreReadStart = Date.now();
    const session = await getSessionRepo().findById(sessionId);
    const firestoreReadMs = Date.now() - firestoreReadStart;
    info('critique:firestore_read', {
      phase: 'firestore_read',
      elapsed_ms: firestoreReadMs,
      sessionId,
    });

    if (session === null) {
      next(new NotFoundError('MealPlanSession', sessionId));
      return;
    }

    if (session.is_finalized) {
      throw new AppError(
        400,
        'SESSION_FINALIZED',
        `Session is already finalized. Use /mealplans/${sessionId}/revise or brados mealplan revise instead.`
      );
    }

    const { critique, context, policy_revision } = critiqueInputSchema.parse(req.body);
    const snapshot = await readVacationSnapshot();
    const metadata = mealPlanPolicyMetadata(session, snapshot);
    assertRequestedPolicyRevision(
      snapshot,
      policy_revision,
      session.week_start,
      metadata.away_day_indices
    );
    if (isFullyAwayMealWeek(session, metadata.away_day_indices)) {
      res.json({
        success: true,
        data: {
          plan: activeMealPlan(session.plan),
          explanation: 'Meal planning is paused for this week; no changes were applied.',
          operations: [],
          errors: [],
          outcome: 'paused',
          ...metadata,
        },
      });
      return;
    }
    const apiKey = getCritiqueApiKey();

    // Phase 2: Jev evaluates bounded slot and candidate questions.
    const jevStart = Date.now();
    const critiqueResponse = await processCritique(activeMealPlanSession(session), critique, apiKey, context);
    const jevMs = Date.now() - jevStart;
    info('critique:jev_total', {
      phase: 'jev_total',
      elapsed_ms: jevMs,
    });

    const pausedDays = pausedOperationDayIndices(
      critiqueResponse.operations,
      metadata.away_day_indices
    );
    if (pausedDays.length > 0) {
      res.json({
        success: true,
        data: {
          plan: activeMealPlan(session.plan),
          explanation: 'Meal planning is paused for an away date; no changes were applied.',
          operations: critiqueResponse.operations,
          errors: [],
          outcome: 'paused',
          ...metadata,
        },
      });
      return;
    }

    // Phase 3: Apply operations
    const opsStart = Date.now();
    const { updatedPlan, errors: operationErrors } = applyOperations(
      session.plan,
      critiqueResponse.operations,
      session.meals_snapshot
    );
    const opsMs = Date.now() - opsStart;
    info('critique:apply_ops', {
      phase: 'apply_ops',
      elapsed_ms: opsMs,
      operation_count: critiqueResponse.operations.length,
    });

    if (operationErrors.length > 0) {
      res.json({
        success: true,
        data: {
          plan: activeMealPlan(session.plan),
          explanation: 'No changes were applied because the requested changes did not pass validation.',
          operations: critiqueResponse.operations,
          errors: operationErrors,
          outcome: 'validation_failed',
          ...metadata,
        },
      });
      return;
    }

    // Phase 4: Firestore write
    const firestoreWriteStart = Date.now();
    let saved = false;
    try {
      saved = await getSessionRepo().applyCritiqueUpdates(
        sessionId,
        { role: 'user', content: critique, ...(context === undefined ? {} : { context }) },
        buildAssistantHistory(session, critiqueResponse),
        preserveDisabledEntries(session.plan, updatedPlan),
        session,
        createMealPlanPolicyGuard(snapshot.revision)
      );
    } catch (error) {
      rethrowPolicyConflict(error, snapshot, session.week_start, metadata.away_day_indices);
    }
    if (!saved) {
      throw new AppError(409, 'SESSION_CONFLICT', 'This meal plan changed while the request was being evaluated. Reload the session and retry your feedback.');
    }
    const firestoreWriteMs = Date.now() - firestoreWriteStart;
    info('critique:firestore_write', {
      phase: 'firestore_write',
      elapsed_ms: firestoreWriteMs,
    });

    const totalMs = Date.now() - requestStart;
    info('critique:complete', {
      phase: 'total',
      total_ms: totalMs,
      firestore_read_ms: firestoreReadMs,
      jev_ms: jevMs,
      apply_ops_ms: opsMs,
      firestore_write_ms: firestoreWriteMs,
      sessionId,
    });

    res.json({
      success: true,
      data: {
        plan: activeMealPlan(updatedPlan),
        explanation: critiqueResponse.explanation,
        operations: critiqueResponse.operations,
        errors: operationErrors,
        outcome: critiqueResponse.outcome,
        ...metadata,
      },
    });
  })
);

// POST /mealplans/:sessionId/revise
app.post(
  '/:sessionId/revise',
  validate(critiqueInputSchema),
  asyncHandler(async (req: Request, res: Response, next: NextFunction) => {
    const sessionId = req.params['sessionId'] ?? '';
    const session = await getSessionRepo().findById(sessionId);
    if (session === null) {
      next(new NotFoundError('MealPlanSession', sessionId));
      return;
    }

    if (!session.is_finalized) {
      throw new AppError(
        400,
        'SESSION_NOT_FINALIZED',
        `Session is still a draft. Use /mealplans/${sessionId}/critique or brados mealplan critique instead.`
      );
    }

    const { critique, context, policy_revision } = critiqueInputSchema.parse(req.body);
    const snapshot = await readVacationSnapshot();
    const metadata = mealPlanPolicyMetadata(session, snapshot);
    assertRequestedPolicyRevision(
      snapshot,
      policy_revision,
      session.week_start,
      metadata.away_day_indices
    );
    if (isFullyAwayMealWeek(session, metadata.away_day_indices)) {
      res.json({
        success: true,
        data: {
          plan: activeMealPlan(session.plan),
          explanation: 'Meal planning is paused for this week; no changes were applied.',
          operations: [],
          errors: [],
          outcome: 'paused',
          recency_reconciled: false,
          ...metadata,
        },
      });
      return;
    }
    const apiKey = getCritiqueApiKey();

    const critiqueResponse = await processCritique(activeMealPlanSession(session), critique, apiKey, context);
    const pausedDays = pausedOperationDayIndices(
      critiqueResponse.operations,
      metadata.away_day_indices
    );
    if (pausedDays.length > 0) {
      res.json({
        success: true,
        data: {
          plan: activeMealPlan(session.plan),
          explanation: 'Meal planning is paused for an away date; no changes were applied.',
          operations: critiqueResponse.operations,
          errors: [],
          outcome: 'paused',
          recency_reconciled: false,
          ...metadata,
        },
      });
      return;
    }
    const { updatedPlan, errors: operationErrors } = applyOperations(
      session.plan,
      critiqueResponse.operations,
      session.meals_snapshot
    );

    if (operationErrors.length > 0) {
      res.json({
        success: true,
        data: {
          plan: activeMealPlan(session.plan),
          explanation: 'No changes were applied because the requested changes did not pass validation.',
          operations: critiqueResponse.operations,
          errors: operationErrors,
          outcome: 'validation_failed',
          recency_reconciled: false,
          ...metadata,
        },
      });
      return;
    }

    let saved = false;
    try {
      saved = await getSessionRepo().applyCritiqueUpdates(
        sessionId,
        { role: 'user', content: critique, ...(context === undefined ? {} : { context }) },
        buildAssistantHistory(session, critiqueResponse),
        preserveDisabledEntries(session.plan, updatedPlan),
        session,
        createMealPlanPolicyGuard(snapshot.revision)
      );
    } catch (error) {
      rethrowPolicyConflict(error, snapshot, session.week_start, metadata.away_day_indices);
    }
    if (!saved) {
      throw new AppError(409, 'SESSION_CONFLICT', 'This meal plan changed while the request was being evaluated. Reload the session and retry your feedback.');
    }

    const planChanged = !isDeepStrictEqual(session.plan, updatedPlan);
    if (planChanged) {
      await reconcileMealLastPlannedForPlanChange({
        previousPlan: session.plan,
        nextPlan: updatedPlan,
        sessionRepository: getSessionRepo(),
        mealRepository: getMealRepo(),
      });
    }

    res.json({
      success: true,
      data: {
        plan: activeMealPlan(updatedPlan),
        explanation: critiqueResponse.explanation,
        operations: critiqueResponse.operations,
        errors: operationErrors,
        outcome: critiqueResponse.outcome,
        recency_reconciled: planChanged,
        ...metadata,
      },
    });
  })
);

// POST /mealplans/:sessionId/finalize
app.post(
  '/:sessionId/finalize',
  asyncHandler(async (req: Request, res: Response, next: NextFunction) => {
    const sessionId = req.params['sessionId'] ?? '';
    const input = finalizeMealPlanInputSchema.parse(req.body ?? {});
    const session = await getSessionRepo().findById(sessionId);
    if (session === null) {
      next(new NotFoundError('MealPlanSession', sessionId));
      return;
    }

    if (session.is_finalized) {
      throw new AppError(
        400,
        'SESSION_FINALIZED',
        'Session is already finalized'
      );
    }

    const snapshot = await readVacationSnapshot();
    const metadata = mealPlanPolicyMetadata(session, snapshot);
    assertRequestedPolicyRevision(
      snapshot,
      input.policy_revision,
      session.week_start,
      metadata.away_day_indices
    );
    if (isFullyAwayMealWeek(session, metadata.away_day_indices)) {
      throw new AppError(
        422,
        'MEAL_PLANNING_PAUSED',
        'Meal planning paused for this week',
        {
          week_start: session.week_start,
          policy_revision: snapshot.revision,
          away_day_indices: metadata.away_day_indices,
        }
      );
    }

    let finalized: MealPlanSession | null = null;
    try {
      finalized = await getSessionRepo().finalize(
        sessionId,
        session,
        getUniquePlannedMealIds(activeMealPlan(session.plan)),
        {
          awayDayIndices: metadata.away_day_indices,
          policyGuard: createMealPlanPolicyGuard(snapshot.revision),
        }
      );
    } catch (error) {
      rethrowPolicyConflict(error, snapshot, session.week_start, metadata.away_day_indices);
    }
    if (finalized === null) {
      throw new AppError(409, 'SESSION_CONFLICT', 'This meal plan changed before it could be finalized. Reload the session and review the updated plan.');
    }
    res.json({ success: true, data: { finalized: true, ...metadata } });
  })
);

// Error handler must be last
app.use(errorHandler);

export const mealplansApp = app;
