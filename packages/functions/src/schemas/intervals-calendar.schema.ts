import { z } from 'zod';

export const confirmIntervalsRideSchema = z.object({
  activityId: z.string().trim().min(1).max(200),
}).strict();

export type ConfirmIntervalsRideInput = z.infer<typeof confirmIntervalsRideSchema>;
