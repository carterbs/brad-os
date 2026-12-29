import { z } from 'zod';

const dateSchema = z.string().date();

export const vacationScopeSchema = z.enum(['training', 'meals']);

const scopesSchema = z
  .array(vacationScopeSchema)
  .min(1)
  .max(2)
  .refine((scopes) => new Set(scopes).size === scopes.length, {
    message: 'Vacation scopes must not contain duplicates',
  });

const windowIdSchema = z.string().min(1).max(128);

const baseChangeFields = {
  action: z.enum(['create', 'update', 'cancel']),
  windowId: windowIdSchema.optional(),
  startDate: dateSchema.optional(),
  lastAwayDate: dateSchema.optional(),
  scopes: scopesSchema.optional(),
  effectiveDate: dateSchema.optional(),
};

export const vacationChangeSchema = z
  .object(baseChangeFields)
  .strict()
  .superRefine((value, context) => {
    if (value.action === 'create') {
      if (value.windowId !== undefined) {
        context.addIssue({
          code: z.ZodIssueCode.custom,
          path: ['windowId'],
          message: 'Create must not identify an existing window',
        });
      }
      for (const field of ['startDate', 'lastAwayDate', 'scopes'] as const) {
        if (value[field] === undefined) {
          context.addIssue({
            code: z.ZodIssueCode.custom,
            path: [field],
            message: `${field} is required to create a vacation`,
          });
        }
      }
      return;
    }

    if (value.windowId === undefined) {
      context.addIssue({
        code: z.ZodIssueCode.custom,
        path: ['windowId'],
        message: 'windowId is required to update or cancel a vacation',
      });
    }

    if (value.action === 'cancel') {
      for (const field of ['startDate', 'lastAwayDate', 'scopes'] as const) {
        if (value[field] !== undefined) {
          context.addIssue({
            code: z.ZodIssueCode.custom,
            path: [field],
            message: `${field} is not allowed when cancelling a vacation`,
          });
        }
      }
      return;
    }

    if (
      value.startDate === undefined &&
      value.lastAwayDate === undefined &&
      value.scopes === undefined
    ) {
      context.addIssue({
        code: z.ZodIssueCode.custom,
        message: 'Update must change dates or scopes',
      });
    }
  });

export const vacationPreviewSchema = vacationChangeSchema;

export const vacationMutationSchema = z
  .object({
    ...baseChangeFields,
    expectedRevision: z.number().int().nonnegative(),
    mutationId: z
      .string()
      .min(1)
      .max(128)
      .regex(/^[A-Za-z0-9_-]+$/u),
  })
  .strict()
  .superRefine((value, context) => {
    const parsed = vacationChangeSchema.safeParse({
      action: value.action,
      ...(value.windowId === undefined ? {} : { windowId: value.windowId }),
      ...(value.startDate === undefined ? {} : { startDate: value.startDate }),
      ...(value.lastAwayDate === undefined ? {} : { lastAwayDate: value.lastAwayDate }),
      ...(value.scopes === undefined ? {} : { scopes: value.scopes }),
      ...(value.effectiveDate === undefined ? {} : { effectiveDate: value.effectiveDate }),
    });
    if (!parsed.success) {
      for (const issue of parsed.error.issues) {
        context.addIssue({
          code: z.ZodIssueCode.custom,
          path: issue.path,
          message: issue.message,
        });
      }
    }
  });

export const startWorkoutSchema = z
  .object({
    allowPaused: z.boolean().optional(),
    expectedVacationRevision: z.number().int().nonnegative().optional(),
  })
  .strict();

export type VacationChangeInput = z.infer<typeof vacationChangeSchema>;
export type VacationPreviewInput = z.infer<typeof vacationPreviewSchema>;
export type VacationMutationInput = z.infer<typeof vacationMutationSchema>;
export type StartWorkoutInput = z.infer<typeof startWorkoutSchema>;
