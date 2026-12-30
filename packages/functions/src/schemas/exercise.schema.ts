import { z, type ZodType, type ZodTypeDef } from 'zod';

export const equipmentSetupLimits = {
  maxEquipmentLabelLength: 80,
  maxCueCount: 8,
  maxCueIdLength: 64,
  maxCueLabelLength: 40,
  maxCueValueLength: 160,
} as const;

function hasDisallowedControlCharacters(value: string): boolean {
  for (const character of value) {
    const codePoint = character.codePointAt(0) ?? 0;
    if ((codePoint < 0x20 && codePoint !== 0x0a && codePoint !== 0x09) || codePoint === 0x7f) {
      return true;
    }
  }
  return false;
}

function trimmedPlainText(maxLength: number, label: string): ZodType<string, ZodTypeDef, string> {
  return z
    .string()
    .transform((value) => value.trim())
    .refine((value) => value.length <= maxLength, {
      message: `${label} must be ${maxLength} characters or less`,
    })
    .refine((value) => !hasDisallowedControlCharacters(value), {
      message: 'Use plain text without control characters',
    });
}

const equipmentLabelInputSchema = z.preprocess((value) => {
  if (typeof value !== 'string') {
    return value;
  }
  const trimmed = value.trim();
  return trimmed.length === 0 ? null : trimmed;
}, z
  .string()
  .max(equipmentSetupLimits.maxEquipmentLabelLength, {
    message: `Equipment name must be ${equipmentSetupLimits.maxEquipmentLabelLength} characters or less`,
  })
  .refine((value) => !hasDisallowedControlCharacters(value), {
    message: 'Use plain text without control characters',
  })
  .nullable());

const equipmentSetupCueInputSchema = z.object({
  id: trimmedPlainText(equipmentSetupLimits.maxCueIdLength, 'Cue id'),
  label: trimmedPlainText(equipmentSetupLimits.maxCueLabelLength, 'Cue label'),
  value: trimmedPlainText(equipmentSetupLimits.maxCueValueLength, 'Cue value'),
}).strict();

const equipmentSetupCuesInputSchema = z
  .array(equipmentSetupCueInputSchema)
  .max(equipmentSetupLimits.maxCueCount, {
    message: `Use ${equipmentSetupLimits.maxCueCount} cues or fewer`,
  })
  .superRefine((cues, context) => {
    const seenIds = new Set<string>();
    cues.forEach((cue, index) => {
      if (cue.id.length === 0) {
        context.addIssue({
          code: z.ZodIssueCode.custom,
          path: [index, 'id'],
          message: 'Cue id is required',
        });
      }
      if (seenIds.has(cue.id)) {
        context.addIssue({
          code: z.ZodIssueCode.custom,
          path: [index, 'id'],
          message: 'Cue identifiers must be unique',
        });
      }
      seenIds.add(cue.id);
      if (cue.label.length === 0 && cue.value.length === 0) {
        return;
      }
      if (cue.label.length === 0) {
        context.addIssue({
          code: z.ZodIssueCode.custom,
          path: [index, 'label'],
          message: 'Cue label is required when a value is present',
        });
      }
      if (cue.value.length === 0) {
        context.addIssue({
          code: z.ZodIssueCode.custom,
          path: [index, 'value'],
          message: 'Cue value is required when a label is present',
        });
      }
    });
  })
  .transform((cues) => cues.filter((cue) => cue.label.length > 0 || cue.value.length > 0));

export const equipmentSetupCueSchema = z.object({
  id: trimmedPlainText(equipmentSetupLimits.maxCueIdLength, 'Cue id').pipe(z.string().min(1)),
  label: trimmedPlainText(equipmentSetupLimits.maxCueLabelLength, 'Cue label').pipe(z.string().min(1)),
  value: trimmedPlainText(equipmentSetupLimits.maxCueValueLength, 'Cue value').pipe(z.string().min(1)),
}).strict();

export const equipmentSetupSchema = z.object({
  schema_version: z.literal(1),
  revision: z.number().int().positive(),
  equipment_label: equipmentLabelInputSchema,
  cues: z.array(equipmentSetupCueSchema).max(equipmentSetupLimits.maxCueCount),
  updated_at: z.string().datetime({ offset: true }),
}).strict();

export const updateEquipmentSetupSchema = z
  .object({
    expected_revision: z.number().int().nonnegative(),
    equipment_label: equipmentLabelInputSchema.optional(),
    cues: equipmentSetupCuesInputSchema.nullable().optional(),
  })
  .strict()
  .refine((data) => data.equipment_label !== undefined || data.cues !== undefined, {
    message: 'Provide equipment_label or cues to update',
    path: ['equipment_label'],
  });

export const clearEquipmentSetupQuerySchema = z.object({
  expected_revision: z.coerce.number().int().nonnegative(),
}).strict();

const historyDocumentId = z.string().refine(
  (id) => id.trim().length > 0 && !id.includes('/') && Buffer.byteLength(id) <= 1500,
  'Expected a nonblank document ID of at most 1500 bytes'
);

export const previousExerciseSessionsSchema = z.object({
  exercise_ids: z.array(historyDocumentId).min(1).max(100),
  exclude_workout_id: historyDocumentId,
}).strict();

export const createExerciseSchema = z.object({
  name: z.string().min(1).max(100),
  weight_increment: z.number().positive().default(5.0),
  is_custom: z.boolean().default(true),
});

export const updateExerciseSchema = z.object({
  name: z.string().min(1).max(100).optional(),
  weight_increment: z.number().positive().optional(),
});

export type CreateExerciseInput = z.infer<typeof createExerciseSchema>;
export type UpdateExerciseInput = z.infer<typeof updateExerciseSchema>;
export type EquipmentSetupCue = z.infer<typeof equipmentSetupCueSchema>;
export type EquipmentSetup = z.infer<typeof equipmentSetupSchema>;
export type UpdateEquipmentSetupInput = z.infer<typeof updateEquipmentSetupSchema>;
export type ClearEquipmentSetupQuery = z.infer<typeof clearEquipmentSetupQuerySchema>;

// DTO aliases (canonical — replaces manual interfaces in types/database.ts)
export type CreateExerciseDTO = CreateExerciseInput;
export type UpdateExerciseDTO = UpdateExerciseInput;
export type UpdateEquipmentSetupDTO = UpdateEquipmentSetupInput;
