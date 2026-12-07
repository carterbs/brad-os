import { z } from 'zod';

export const mesocycleStatusSchema = z.enum([
  'active',
  'completed',
  'cancelled',
]);

// ISO 8601 date format: YYYY-MM-DD
const dateStringSchema = z.string().regex(/^\d{4}-\d{2}-\d{2}$/);

export const createMesocycleSchema = z.object({
  plan_id: z.string().min(1),
  start_date: dateStringSchema,
  duration_weeks: z.number().int().positive().safe().optional(),
}).refine(({ start_date, duration_weeks }) => {
  // Every generated date must fit the four-digit year accepted by the calendar API.
  const start = Date.parse(start_date + 'T00:00:00Z');
  const lastWeek = start + ((duration_weeks ?? 7) - 1) * 604_800_000;
  return Number.isFinite(start) && new Date(start).toISOString().slice(0, 10) === start_date
    && lastWeek <= Date.UTC(9999, 11, 25);
}, { message: 'The block must fit within the supported calendar dates' });

export const updateMesocycleSchema = z.object({
  current_week: z.number().int().positive().optional(),
  status: mesocycleStatusSchema.optional(),
});

export type CreateMesocycleInput = z.infer<typeof createMesocycleSchema>;
export type UpdateMesocycleInput = z.infer<typeof updateMesocycleSchema>;

// DTO aliases (canonical — replaces manual interfaces in types/database.ts)
export type CreateMesocycleDTO = CreateMesocycleInput;
export type UpdateMesocycleDTO = UpdateMesocycleInput;
