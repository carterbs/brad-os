import { z } from 'zod';
import type { Transaction } from 'firebase-admin/firestore';
import type { Meal } from './meal.js';

export type MealPlanEntry = z.infer<
  typeof import('../schemas/mealplan.schema.js').mealPlanEntrySchema
>;
export type ConversationMessage = z.infer<
  typeof import('../schemas/mealplan.schema.js').conversationMessageSchema
>;
export type CritiqueOperation = z.infer<
  typeof import('../schemas/mealplan.schema.js').critiqueOperationSchema
>;
export type MealPlanSession = z.infer<
  typeof import('../schemas/mealplan.schema.js').mealPlanSessionSchema
>;
export type CreateMealPlanSessionDTO = z.infer<
  typeof import('../schemas/mealplan.schema.js').createMealPlanSessionSchema
>;
export type UpdateMealPlanSessionDTO = z.infer<
  typeof import('../schemas/mealplan.schema.js').updateMealPlanSessionSchema
>;
export type CritiqueContext = z.infer<
  typeof import('../schemas/mealplan.schema.js').critiqueContextSchema
>;
export type CritiqueOutcome = z.infer<
  typeof import('../schemas/mealplan.schema.js').critiqueOutcomeSchema
>;
export type CritiqueResponse = z.infer<
  typeof import('../schemas/mealplan.schema.js').critiqueResponseSchema
>;
export type ApplyOperationsResult = z.infer<
  typeof import('../schemas/mealplan.schema.js').applyOperationsResultSchema
>;
export type GenerateMealPlanInput = z.infer<
  typeof import('../schemas/mealplan.schema.js').generateMealPlanInputSchema
>;
export type FinalizeMealPlanInput = z.infer<
  typeof import('../schemas/mealplan.schema.js').finalizeMealPlanInputSchema
>;

export class MealPlanPolicyConflictError extends Error {
  constructor(
    public readonly currentRevision?: number,
    message = 'Vacation policy changed while this meal plan operation was in progress'
  ) {
    super(message);
    this.name = 'MealPlanPolicyConflictError';
  }
}

export interface MealPlanPolicyTransactionGuard {
  expectedRevision: number;
  readRevision(transaction: Transaction): Promise<number>;
}

export interface MealPlanPolicyMetadata {
  week_start?: string;
  policy_revision: number;
  away_day_indices: number[];
}

export interface MealPlanWeekContext {
  planningWeekStart: string;
  weekStart: string;
  awayDayIndices: number[];
}

export interface MealPlanFinalizeOptions {
  awayDayIndices?: ReadonlyArray<number>;
  policyGuard?: MealPlanPolicyTransactionGuard;
}

export interface MealPlanRecencyMealRepository {
  updateLastPlanned(id: string, timestamp: string | null): Promise<Meal | null>;
  updateLastPlannedForMeals(updates: ReadonlyMap<string, string | null>): Promise<void>;
}

export interface MealPlanRecencySessionRepository {
  findFinalizedForRecency(mealIds: readonly string[]): Promise<MealPlanSession[]>;
}

export interface MealPlanRecencyReconciliationParams {
  previousPlan: ReadonlyArray<MealPlanEntry>;
  nextPlan: ReadonlyArray<MealPlanEntry>;
  sessionRepository: MealPlanRecencySessionRepository;
  mealRepository: MealPlanRecencyMealRepository;
}

export interface MealPlanRecencyReconciliationResult {
  affectedMealIds: string[];
}
