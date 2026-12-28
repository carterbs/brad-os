import { z } from 'zod';

export const trainingRangeSchema = z
  .object({ from: z.string().date(), to: z.string().date() })
  .strict()
  .refine(
    ({ from, to }) =>
      from <= to && Date.parse(to) - Date.parse(from) <= 185 * 86400000
  );
export const summaryQuerySchema = z.object({}).strict();
