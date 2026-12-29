import { z } from 'zod';
import { mealPlanWeekStartSchema } from './mealplan-week.schema.js';

export * from './mealplan-week.schema.js';

const mealTypeSchema = z.enum(['breakfast', 'lunch', 'dinner']);
export const mealTrackSchema = z.enum(['family', 'adult']);
const policyRevisionSchema = z.number().int().nonnegative();

export const mealPlanEntrySchema = z.object({
  day_index: z.number().int().min(0).max(6),
  meal_track: mealTrackSchema.default('family'),
  meal_type: mealTypeSchema,
  meal_id: z.string().nullable(),
  meal_name: z.string().nullable(),
}).strict();

export const critiqueOperationSchema = z.object({
  day_index: z.number().int().min(0).max(6),
  meal_track: mealTrackSchema.default('family'),
  meal_type: mealTypeSchema,
  new_meal_id: z.string().nullable(),
}).strict();

export const critiqueContextSchema = z.object({
  original_request: z.string().max(4000).optional(),
  interpretation: z.string().max(8000).optional(),
  calendar_context: z.string().max(8000).optional(),
  planning_week_start: z.string().date().optional(),
}).strict();

export const conversationMessageSchema = z.object({
  role: z.enum(['user', 'assistant']),
  content: z.string(),
  context: critiqueContextSchema.optional(),
  operations: z.array(critiqueOperationSchema).optional(),
  previous_assignments: z.array(mealPlanEntrySchema).optional(),
}).strict();

const mealSchema = z.object({
  id: z.string(),
  name: z.string(),
  meal_type: mealTypeSchema,
  audience: z.enum(['family', 'adult']).default('family'),
  effort: z.number().int().min(1).max(10),
  has_red_meat: z.boolean(),
  prep_ahead: z.boolean(),
  url: z.string().min(0).max(2000).nullable(),
  last_planned: z.string().nullable(),
  created_at: z.string(),
  updated_at: z.string(),
}).strict();

export const mealPlanSessionSchema = z.object({
  id: z.string(),
  week_start: mealPlanWeekStartSchema.optional(),
  policy_revision: policyRevisionSchema.optional(),
  plan: z.array(mealPlanEntrySchema),
  meals_snapshot: z.array(mealSchema),
  history: z.array(conversationMessageSchema),
  is_finalized: z.boolean(),
  created_at: z.string(),
  updated_at: z.string(),
}).strict();

export const createMealPlanSessionSchema = z.object({
  week_start: mealPlanWeekStartSchema.optional(),
  policy_revision: policyRevisionSchema.optional(),
  plan: z.array(mealPlanEntrySchema),
  meals_snapshot: z.array(mealSchema),
  history: z.array(conversationMessageSchema),
  is_finalized: z.boolean(),
}).strict();

export const updateMealPlanSessionSchema = z.object({
  plan: z.array(mealPlanEntrySchema).optional(),
  meals_snapshot: z.array(mealSchema).optional(),
  history: z.array(conversationMessageSchema).optional(),
  is_finalized: z.boolean().optional(),
}).strict();

export const applyOperationsResultSchema = z.object({
  updatedPlan: z.array(mealPlanEntrySchema),
  errors: z.array(z.string()),
}).strict();

export const critiqueInputSchema = z.object({
  critique: z.string().min(1).max(2000),
  context: critiqueContextSchema.optional(),
  policy_revision: policyRevisionSchema.optional(),
}).strict();

export const generateMealPlanInputSchema = z
  .object({
    week_start: mealPlanWeekStartSchema.optional(),
    policy_revision: policyRevisionSchema.optional(),
  })
  .strict()
  .optional()
  .default({});

export const mealPlanSessionQuerySchema = z
  .object({
    week_start: mealPlanWeekStartSchema.optional(),
  })
  .strict();

export const finalizeMealPlanInputSchema = z
  .object({
    policy_revision: policyRevisionSchema.optional(),
  })
  .strict()
  .optional()
  .default({});

export const critiqueOutcomeSchema = z.enum([
  'applied',
  'no_change_requested',
  'clarification_required',
  'insufficient_evidence',
  'infeasible',
  'validation_failed',
  'paused',
]);

export const critiqueResponseSchema = z.object({
  explanation: z.string().min(1).max(2000),
  operations: z.array(critiqueOperationSchema),
  outcome: critiqueOutcomeSchema.optional(),
}).strict();
