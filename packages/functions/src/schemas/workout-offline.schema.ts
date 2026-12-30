import { z } from 'zod';

export const OFFLINE_WORKOUT_PROTOCOL_VERSION = 1 as const;

const ianaTimeZoneSchema = z
  .string()
  .trim()
  .min(1)
  .max(64)
  .refine((value): boolean => {
    try {
      new Intl.DateTimeFormat('en-US', { timeZone: value });
      return true;
    } catch {
      return false;
    }
  }, 'Invalid IANA time zone');

const dateStringSchema = z.string().regex(/^\d{4}-\d{2}-\d{2}$/);
const isoDateTimeSchema = z.string().datetime({ offset: true });

export const offlineWorkoutScopeInputSchema = z
  .object({
    installationId: z.string().min(1).max(128),
    environment: z.enum(['dev', 'prod']),
    pairingId: z.string().min(1).max(128).nullable().optional(),
  })
  .strict();

export const offlineWorkoutScopeSchema = z
  .object({
    installationId: z.string().min(1).max(128),
    environment: z.enum(['dev', 'prod']),
    pairingId: z.string().min(1).max(128).nullable(),
  })
  .strict();

export const offlineWorkoutWarmupSchema = z
  .object({
    warmupNumber: z.number().int().positive(),
    targetWeight: z.number().finite().nonnegative(),
    targetReps: z.number().int().positive(),
  })
  .strict();

export const offlineWorkoutSetSchema = z
  .object({
    setId: z.string().min(1).max(128),
    setNumber: z.number().int().positive(),
    targetWeight: z.number().finite().nonnegative(),
    targetReps: z.number().int().positive(),
    status: z.enum(['pending', 'completed', 'skipped']),
    actualWeight: z.number().finite().nonnegative().nullable().optional(),
    actualReps: z.number().int().nonnegative().nullable().optional(),
  })
  .strict();

export const offlineWorkoutExerciseSchema = z
  .object({
    exerciseId: z.string().min(1).max(128),
    exerciseName: z.string().min(1).max(200),
    order: z.number().int().nonnegative().max(1000),
    restSeconds: z.number().int().nonnegative().max(3600),
    warmupSets: z.array(offlineWorkoutWarmupSchema).max(20),
    sets: z.array(offlineWorkoutSetSchema).min(1).max(200),
  })
  .strict();

export const offlineWorkoutPackageSchema = z
  .object({
    protocolVersion: z.literal(OFFLINE_WORKOUT_PROTOCOL_VERSION),
    schemaVersion: z.literal(1),
    packageId: z.string().min(8).max(128),
    sourceRevision: z.string().min(8).max(128),
    generatedAt: isoDateTimeSchema,
    expiresAt: isoDateTimeSchema,
    revision: z.number().int().nonnegative(),
    workoutId: z.string().min(1).max(128),
    status: z.enum(['pending', 'in_progress']),
    mesocycleId: z.string().min(1).max(128),
    planDayId: z.string().min(1).max(128),
    weekNumber: z.number().int().positive(),
    durationWeeks: z.number().int().positive().nullable().optional(),
    scheduledDate: dateStringSchema,
    timeZone: ianaTimeZoneSchema.nullable().optional(),
    planDayName: z.string().min(1).max(200),
    exercises: z.array(offlineWorkoutExerciseSchema).min(1).max(100),
  })
  .strict();

export const offlineWorkoutOperationKindSchema = z.enum([
  'start',
  'logSet',
  'skipSet',
  'correctSet',
  'unlogSet',
  'addSet',
  'removeSet',
  'reorderExercises',
  'complete',
]);

export const startOfflineWorkoutPayloadSchema = z
  .object({
    package: offlineWorkoutPackageSchema,
    startedAt: isoDateTimeSchema,
    confirmedVacationRevision: z.number().int().nonnegative().optional(),
  })
  .strict();

export const logOfflineWorkoutSetPayloadSchema = z
  .object({
    setId: z.string().min(1).max(128),
    actualReps: z.number().int().nonnegative(),
    actualWeight: z.number().finite().nonnegative(),
    recordedAt: isoDateTimeSchema.optional(),
  })
  .strict();

export const skipOfflineWorkoutSetPayloadSchema = z
  .object({
    setId: z.string().min(1).max(128),
  })
  .strict();

export const correctOfflineWorkoutSetPayloadSchema = z
  .object({
    setId: z.string().min(1).max(128),
    actualReps: z.number().int().nonnegative(),
    actualWeight: z.number().finite().nonnegative(),
    recordedAt: isoDateTimeSchema.optional(),
  })
  .strict();

export const unlogOfflineWorkoutSetPayloadSchema = z
  .object({
    setId: z.string().min(1).max(128),
  })
  .strict();

export const addOfflineWorkoutSetPayloadSchema = z
  .object({
    clientSetId: z.string().min(1).max(128),
    exerciseId: z.string().min(1).max(128),
    setNumber: z.number().int().positive().optional(),
    targetReps: z.number().int().positive(),
    targetWeight: z.number().finite().nonnegative(),
  })
  .strict();

export const removeOfflineWorkoutSetPayloadSchema = z
  .object({
    setId: z.string().min(1).max(128),
  })
  .strict();

export const reorderOfflineWorkoutExercisesPayloadSchema = z
  .object({
    exerciseOrder: z.array(z.string().min(1).max(128)).min(1).max(100),
  })
  .strict();

export const completeOfflineWorkoutPayloadSchema = z
  .object({
    completedAt: isoDateTimeSchema,
    confirmedRemainingSets: z.boolean().default(false),
  })
  .strict();

const offlineWorkoutOperationBaseSchema = z
  .object({
    protocolVersion: z.literal(OFFLINE_WORKOUT_PROTOCOL_VERSION),
    operationId: z.string().min(1).max(128),
    workoutId: z.string().min(1).max(128),
    attemptId: z.string().min(1).max(128),
    scope: offlineWorkoutScopeInputSchema,
    writerId: z.string().min(1).max(128),
    writerGeneration: z.number().int().positive(),
    localSequence: z.number().int().positive(),
    expectedRevision: z.number().int().nonnegative(),
    causalParentIds: z.array(z.string().min(1).max(128)).max(64).optional(),
    occurredAt: isoDateTimeSchema.optional(),
  })
  .strict();

const startOfflineWorkoutOperationSchema = offlineWorkoutOperationBaseSchema
  .extend({
    kind: z.literal('start'),
    payload: startOfflineWorkoutPayloadSchema,
  })
  .strict();

const logOfflineWorkoutSetOperationSchema = offlineWorkoutOperationBaseSchema
  .extend({
    kind: z.literal('logSet'),
    payload: logOfflineWorkoutSetPayloadSchema,
  })
  .strict();

const skipOfflineWorkoutSetOperationSchema = offlineWorkoutOperationBaseSchema
  .extend({
    kind: z.literal('skipSet'),
    payload: skipOfflineWorkoutSetPayloadSchema,
  })
  .strict();

const correctOfflineWorkoutSetOperationSchema = offlineWorkoutOperationBaseSchema
  .extend({
    kind: z.literal('correctSet'),
    payload: correctOfflineWorkoutSetPayloadSchema,
  })
  .strict();

const unlogOfflineWorkoutSetOperationSchema = offlineWorkoutOperationBaseSchema
  .extend({
    kind: z.literal('unlogSet'),
    payload: unlogOfflineWorkoutSetPayloadSchema,
  })
  .strict();

const addOfflineWorkoutSetOperationSchema = offlineWorkoutOperationBaseSchema
  .extend({
    kind: z.literal('addSet'),
    payload: addOfflineWorkoutSetPayloadSchema,
  })
  .strict();

const removeOfflineWorkoutSetOperationSchema = offlineWorkoutOperationBaseSchema
  .extend({
    kind: z.literal('removeSet'),
    payload: removeOfflineWorkoutSetPayloadSchema,
  })
  .strict();

const reorderOfflineWorkoutExercisesOperationSchema = offlineWorkoutOperationBaseSchema
  .extend({
    kind: z.literal('reorderExercises'),
    payload: reorderOfflineWorkoutExercisesPayloadSchema,
  })
  .strict();

const completeOfflineWorkoutOperationSchema = offlineWorkoutOperationBaseSchema
  .extend({
    kind: z.literal('complete'),
    payload: completeOfflineWorkoutPayloadSchema,
  })
  .strict();

export const offlineWorkoutOperationSchema = z.discriminatedUnion('kind', [
  startOfflineWorkoutOperationSchema,
  logOfflineWorkoutSetOperationSchema,
  skipOfflineWorkoutSetOperationSchema,
  correctOfflineWorkoutSetOperationSchema,
  unlogOfflineWorkoutSetOperationSchema,
  addOfflineWorkoutSetOperationSchema,
  removeOfflineWorkoutSetOperationSchema,
  reorderOfflineWorkoutExercisesOperationSchema,
  completeOfflineWorkoutOperationSchema,
]);

export const prepareOfflineWorkoutRequestSchema = z.preprocess(
  (value) => value ?? {},
  z
    .object({
      protocolVersion: z.literal(OFFLINE_WORKOUT_PROTOCOL_VERSION).optional(),
      timeZone: ianaTimeZoneSchema.optional(),
    })
    .strict()
);

const submitOfflineWorkoutOperationsEnvelopeSchema = z
  .object({
    protocolVersion: z.literal(OFFLINE_WORKOUT_PROTOCOL_VERSION),
    operations: z.array(offlineWorkoutOperationSchema).min(1).max(100),
  })
  .strict();

export const submitOfflineWorkoutOperationsSchema = z.union([
  submitOfflineWorkoutOperationsEnvelopeSchema,
  z.array(offlineWorkoutOperationSchema).min(1).max(100),
]);

export const offlineWorkoutSetMappingSchema = z
  .object({
    clientSetId: z.string().min(1).max(128),
    setId: z.string().min(1).max(128),
    setNumber: z.number().int().positive(),
    exerciseId: z.string().min(1).max(128),
  })
  .strict();

export const offlineWorkoutEffectKindSchema = z.enum([
  'canonical_completion',
  'progression',
  'history',
  'streaks',
]);

export const offlineWorkoutEffectSchema = z
  .object({
    effectId: z.string().min(1).max(256),
    kind: offlineWorkoutEffectKindSchema,
    status: z.literal('applied'),
  })
  .strict();

export const offlineWorkoutReceiptSchema = z
  .object({
    protocolVersion: z.literal(OFFLINE_WORKOUT_PROTOCOL_VERSION),
    operationId: z.string().min(1).max(128),
    workoutId: z.string().min(1).max(128),
    attemptId: z.string().min(1).max(128),
    kind: offlineWorkoutOperationKindSchema,
    status: z.literal('accepted'),
    revision: z.number().int().nonnegative(),
    serverReceivedAt: isoDateTimeSchema,
    writerId: z.string().min(1).max(128),
    writerGeneration: z.number().int().positive(),
    scope: offlineWorkoutScopeSchema,
    payloadHash: z.string().min(8).max(128),
    workoutStatus: z.enum(['pending', 'in_progress', 'completed', 'skipped']),
    mapping: offlineWorkoutSetMappingSchema.optional(),
    removedSetId: z.string().min(1).max(128).optional(),
    completedAt: isoDateTimeSchema.optional(),
    effects: z.array(offlineWorkoutEffectSchema).optional(),
    remainingPendingSetIds: z.array(z.string().min(1).max(128)).optional(),
    acceptedOperationIds: z.array(z.string().min(1).max(128)).optional(),
  })
  .strict();

export const offlineWorkoutOperationResultSchema = z
  .object({
    operationId: z.string().min(1).max(128),
    status: z.enum(['accepted', 'replayed', 'conflict', 'rejected', 'pending_dependency']),
    receipt: offlineWorkoutReceiptSchema.optional(),
    error: z
      .object({
        code: z.string().min(1).max(64),
        message: z.string().min(1).max(500),
        reason: z.string().min(1).max(128).optional(),
        details: z.unknown().optional(),
      })
      .strict()
      .optional(),
  })
  .strict();

export const offlineWorkoutOperationsResponseSchema = z
  .object({
    protocolVersion: z.literal(OFFLINE_WORKOUT_PROTOCOL_VERSION),
    workoutId: z.string().min(1).max(128),
    attemptId: z.string().min(1).max(128).nullable(),
    serverRevision: z.number().int().nonnegative(),
    results: z.array(offlineWorkoutOperationResultSchema),
  })
  .strict();

export const offlineWorkoutReceiptQuerySchema = z
  .object({
    installationId: z.string().min(1).max(128).optional(),
    environment: z.enum(['dev', 'prod']).optional(),
    pairingId: z.string().min(1).max(128).optional(),
  })
  .strict();

export const workoutOfflineStateSchema = z
  .object({
    attemptId: z.string().min(1).max(128),
    writerId: z.string().min(1).max(128),
    writerGeneration: z.number().int().positive(),
    revision: z.number().int().nonnegative(),
    status: z.enum(['active', 'completed']),
    packageId: z.string().min(8).max(128),
    startedAt: isoDateTimeSchema,
    completedAt: isoDateTimeSchema.nullable().optional(),
    exerciseOrder: z.array(z.string().min(1).max(128)).max(100).optional(),
  });

export const storedWorkoutOfflineOperationSchema = z
  .object({
    operationId: z.string().min(1).max(128),
    workoutId: z.string().min(1).max(128),
    attemptId: z.string().min(1).max(128),
    kind: offlineWorkoutOperationKindSchema,
    scope: offlineWorkoutScopeSchema,
    writerId: z.string().min(1).max(128),
    writerGeneration: z.number().int().positive(),
    localSequence: z.number().int().positive(),
    expectedRevision: z.number().int().nonnegative(),
    causalParentIds: z.array(z.string().min(1).max(128)).max(64),
    occurredAt: isoDateTimeSchema.nullable(),
    payloadHash: z.string().min(8).max(128),
    receipt: offlineWorkoutReceiptSchema,
    committedAt: isoDateTimeSchema,
  });

export const storedWorkoutOfflineAttemptSchema = z
  .object({
    attemptId: z.string().min(1).max(128),
    workoutId: z.string().min(1).max(128),
    scope: offlineWorkoutScopeSchema,
    writerId: z.string().min(1).max(128),
    writerGeneration: z.number().int().positive(),
    packageId: z.string().min(8).max(128),
    package: offlineWorkoutPackageSchema,
    status: z.enum(['active', 'completed']),
    revision: z.number().int().nonnegative(),
    lastLocalSequence: z.number().int().nonnegative(),
    startedAt: isoDateTimeSchema,
    completedAt: isoDateTimeSchema.nullable(),
    mappings: z.record(z.string(), offlineWorkoutSetMappingSchema),
    removedSetIds: z.array(z.string().min(1).max(128)),
    acceptedOperationIds: z.array(z.string().min(1).max(128)),
    startOperationId: z.string().min(1).max(128),
    completedOperationId: z.string().min(1).max(128).nullable(),
    effectIds: z.array(z.string().min(1).max(256)),
    exerciseOrder: z.array(z.string().min(1).max(128)).nullable(),
    updatedAt: isoDateTimeSchema,
  });

export const storedWorkoutOfflineEffectSchema = z
  .object({
    effectId: z.string().min(1).max(256),
    workoutId: z.string().min(1).max(128),
    attemptId: z.string().min(1).max(128),
    operationId: z.string().min(1).max(128),
    kind: offlineWorkoutEffectKindSchema,
    status: z.literal('applied'),
    appliedAt: isoDateTimeSchema,
  });

export type OfflineWorkoutScopeInput = z.infer<typeof offlineWorkoutScopeInputSchema>;
export type OfflineWorkoutScope = z.infer<typeof offlineWorkoutScopeSchema>;
export type OfflineWorkoutPackage = z.infer<typeof offlineWorkoutPackageSchema>;
export type OfflineWorkoutOperation = z.infer<typeof offlineWorkoutOperationSchema>;
export type OfflineWorkoutOperationKind = z.infer<typeof offlineWorkoutOperationKindSchema>;
export type OfflineWorkoutSetMapping = z.infer<typeof offlineWorkoutSetMappingSchema>;
export type OfflineWorkoutEffect = z.infer<typeof offlineWorkoutEffectSchema>;
export type OfflineWorkoutReceipt = z.infer<typeof offlineWorkoutReceiptSchema>;
export type OfflineWorkoutOperationResult = z.infer<typeof offlineWorkoutOperationResultSchema>;
export type OfflineWorkoutOperationsResponse = z.infer<typeof offlineWorkoutOperationsResponseSchema>;
export type PrepareOfflineWorkoutRequest = z.infer<typeof prepareOfflineWorkoutRequestSchema>;
export type SubmitOfflineWorkoutOperationsInput = z.infer<typeof submitOfflineWorkoutOperationsSchema>;
export type OfflineWorkoutReceiptQuery = z.infer<typeof offlineWorkoutReceiptQuerySchema>;
export type WorkoutOfflineState = z.infer<typeof workoutOfflineStateSchema>;
export type StoredWorkoutOfflineOperation = z.infer<typeof storedWorkoutOfflineOperationSchema>;
export type StoredWorkoutOfflineAttempt = z.infer<typeof storedWorkoutOfflineAttemptSchema>;
export type StoredWorkoutOfflineEffect = z.infer<typeof storedWorkoutOfflineEffectSchema>;
