import { z } from 'zod';

export const workoutStatusSchema = z.enum([
  'pending',
  'in_progress',
  'completed',
  'skipped',
]);

export const workoutSetStatusSchema = z.enum([
  'pending',
  'completed',
  'skipped',
]);

// ISO 8601 date format: YYYY-MM-DD
const dateStringSchema = z.string().regex(/^\d{4}-\d{2}-\d{2}$/);

// ISO 8601 datetime format
const dateTimeStringSchema = z.string().datetime().nullable();

export const planDaySnapshotSchema = z.object({
  name: z.string(),
  exercises: z.array(z.object({ exercise_id: z.string(), rest_seconds: z.number() })),
});
export type PlanDaySnapshot = z.infer<typeof planDaySnapshotSchema>;

export const createWorkoutSchema = z.object({
  mesocycle_id: z.string().min(1),
  plan_day_id: z.string().min(1),
  week_number: z.number().int().positive(),
  scheduled_date: dateStringSchema,
});

export const rescheduleWorkoutSchema = z.object({
  scheduled_date: z.string().date(),
}).strict();

export const updateWorkoutSchema = z.object({
  status: workoutStatusSchema.optional(),
  started_at: dateTimeStringSchema.optional(),
  completed_at: dateTimeStringSchema.optional(),
});

export const createWorkoutSetSchema = z.object({
  workout_id: z.string().min(1),
  exercise_id: z.string().min(1),
  set_number: z.number().int().positive(),
  target_reps: z.number().int().positive(),
  target_weight: z.number().nonnegative(),
});

export const updateWorkoutSetSchema = z.object({
  actual_reps: z.number().int().nonnegative().nullable().optional(),
  actual_weight: z.number().nonnegative().nullable().optional(),
  status: workoutSetStatusSchema.optional(),
  target_reps: z.number().int().positive().optional(),
  target_weight: z.number().nonnegative().optional(),
});

export const logWorkoutSetSchema = z.object({
  actual_reps: z.number().int().nonnegative(),
  actual_weight: z.number().nonnegative(),
});

export const correctCompletedWorkoutSetSchema = z.object({
  actual_reps: z.number().int().nonnegative(),
  actual_weight: z.number().nonnegative().finite(),
}).strict();

export type CreateWorkoutInput = z.infer<typeof createWorkoutSchema>;
export type UpdateWorkoutInput = z.infer<typeof updateWorkoutSchema>;
export type CreateWorkoutSetInput = z.infer<typeof createWorkoutSetSchema>;
export type UpdateWorkoutSetInput = z.infer<typeof updateWorkoutSetSchema>;
export type LogWorkoutSetInput = z.infer<typeof logWorkoutSetSchema>;
export type CorrectCompletedWorkoutSetInput = z.infer<typeof correctCompletedWorkoutSetSchema>;

// DTO aliases (canonical — replaces manual interfaces in types/database.ts)
export type CreateWorkoutDTO = CreateWorkoutInput;
export type UpdateWorkoutDTO = UpdateWorkoutInput;
export type CreateWorkoutSetDTO = CreateWorkoutSetInput;
export type UpdateWorkoutSetDTO = UpdateWorkoutSetInput;
