import { z } from 'zod';
import { HEALTH_HISTORY_SCHEMA_VERSION } from '../types/health-history.js';

const datePattern = /^\d{4}-\d{2}-\d{2}$/;
const uuidPattern =
  /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;
const requestIdPattern = /^[A-Za-z0-9_-]{8,80}$/;
const externalIdPattern = /^[A-Za-z0-9._:-]{1,128}$/;
const labelPattern = /^[A-Za-z0-9._ -]{0,128}$/;
const revisionPattern = /^[A-Za-z0-9._:-]{1,64}$/;

export function isRealDateString(value: string): boolean {
  if (!datePattern.test(value)) return false;
  const [yearText, monthText, dayText] = value.split('-');
  const year = Number(yearText);
  const month = Number(monthText);
  const day = Number(dayText);
  if (!Number.isInteger(year) || !Number.isInteger(month) || !Number.isInteger(day)) {
    return false;
  }
  if (year < 1900 || year > 2200 || month < 1 || month > 12 || day < 1 || day > 31) {
    return false;
  }
  const check = new Date(Date.UTC(year, month - 1, day));
  return (
    check.getUTCFullYear() === year &&
    check.getUTCMonth() === month - 1 &&
    check.getUTCDate() === day
  );
}

export function isRealTimeZone(value: string): boolean {
  if (value.length === 0 || value.length > 64) return false;
  try {
    new Intl.DateTimeFormat('en-US', { timeZone: value }).format(new Date(0));
    return true;
  } catch {
    return false;
  }
}

export function isValidInstant(value: string): boolean {
  if (value.length > 40) return false;
  if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|[+-]\d{2}:\d{2})$/.test(value)) {
    return false;
  }
  const parsed = Date.parse(value);
  return Number.isFinite(parsed);
}

const dateSchema = z.string().refine(isRealDateString, {
  message: 'Date must be a real calendar date in YYYY-MM-DD format',
});

const timeZoneSchema = z.string().refine(isRealTimeZone, {
  message: 'Reporting time zone must be a valid IANA time zone',
});

const instantSchema = z.string().refine(isValidInstant, {
  message: 'Timestamp must be a valid ISO 8601 instant',
});

const uuidSchema = z.string().regex(uuidPattern, 'Must be a HealthKit UUID');

const boundedLabelSchema = z
  .string()
  .regex(labelPattern, 'Label contains unsupported characters')
  .nullable();

const coverageSchema = z.enum(['full', 'partial', 'none']);

const reducerVersionSchema = z.string().regex(revisionPattern, 'Invalid reducer version');

export const dailyMovementSchema = z.object({
  date: dateSchema,
  reportingTimeZone: timeZoneSchema,
  steps: z.number().int().min(0).max(10_000_000).finite().nullable(),
  walkingMinutes: z.number().min(0).max(1440).finite().nullable(),
  coverage: coverageSchema,
  reducerVersion: reducerVersionSchema,
  computedAt: instantSchema,
});

export const workoutFixtureSchema = z.object({
  sampleId: uuidSchema,
  activityType: z.enum([
    'walking',
    'hiking',
    'running',
    'cycling',
    'swimming',
    'strength',
    'yoga',
    'other',
  ]),
  startAt: instantSchema,
  endAt: instantSchema,
  durationSeconds: z.number().min(0).max(604_800).finite(),
  distanceMeters: z.number().min(0).max(10_000_000).finite().nullable(),
  environment: z.enum(['indoor', 'outdoor', 'unknown']),
  sourceBundle: boundedLabelSchema,
  sourceName: boundedLabelSchema,
  externalId: z
    .string()
    .regex(externalIdPattern, 'External ID is not allowlisted')
    .nullable(),
  canonicalMatch: z
    .object({
      provider: z.enum(['brados', 'strava']),
      canonicalId: z.string().min(1).max(128),
      canonicalType: z.enum(['lift', 'ride']),
      confidence: z.enum(['high', 'medium', 'low']),
    })
    .nullable(),
  reducerVersion: reducerVersionSchema,
  computedAt: instantSchema,
});

export const measurementContextSchema = z
  .object({
    vo2MaxMethod: z.string().regex(labelPattern).nullable().optional(),
    derived: z.boolean().optional(),
    pairedWeightSampleId: uuidSchema.nullable().optional(),
    derivedFromWeightSampleId: uuidSchema.nullable().optional(),
    workoutSampleId: uuidSchema.nullable().optional(),
    deviceRevision: z.string().regex(revisionPattern).nullable().optional(),
  })
  .strict();

const measurementBaseSchema = z.object({
  recordType: z.enum([
    'bodyFatPercentage',
    'leanBodyMassKg',
    'vo2Max',
    'heartRateRecoveryOneMinute',
  ]),
  sampleId: uuidSchema,
  startAt: instantSchema,
  endAt: instantSchema,
  sourceName: boundedLabelSchema,
  sourceBundle: boundedLabelSchema,
  fatPercentagePoints: z.number().min(0).max(75).finite().nullable(),
  leanMassKg: z.number().min(0).max(500).finite().nullable(),
  vo2MaxMlKgMin: z.number().min(0).max(150).finite().nullable(),
  heartRateRecoveryBpm: z.number().min(0).max(250).finite().nullable(),
  context: measurementContextSchema.nullable(),
  computedAt: instantSchema,
});

export const discreteMeasurementSchema = measurementBaseSchema.superRefine((value, ctx) => {
  if (Date.parse(value.endAt) < Date.parse(value.startAt)) {
    ctx.addIssue({
      code: z.ZodIssueCode.custom,
      path: ['endAt'],
      message: 'Measurement end must not precede start',
    });
  }
  const expectedField = {
    bodyFatPercentage: 'fatPercentagePoints',
    leanBodyMassKg: 'leanMassKg',
    vo2Max: 'vo2MaxMlKgMin',
    heartRateRecoveryOneMinute: 'heartRateRecoveryBpm',
  } as const;
  const required = expectedField[value.recordType];
  for (const field of [
    'fatPercentagePoints',
    'leanMassKg',
    'vo2MaxMlKgMin',
    'heartRateRecoveryBpm',
  ] as const) {
    if (field === required && value[field] === null) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        path: [field],
        message: `Value is required for ${value.recordType}`,
      });
    }
    if (field !== required && value[field] !== null) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        path: [field],
        message: `Unexpected value field for ${value.recordType}`,
      });
    }
  }
});

export const overnightVitalsSchema = z.object({
  wakeDate: dateSchema,
  reportingTimeZone: timeZoneSchema,
  sleepStartAt: instantSchema.nullable(),
  sleepEndAt: instantSchema.nullable(),
  respiratoryRateMedianBreathsPerMin: z.number().min(0).max(100).finite().nullable(),
  respiratoryRateSampleCount: z.number().int().min(0).max(10_000).nullable(),
  wristTemperatureCelsius: z.number().min(20).max(45).finite().nullable(),
  sourceName: boundedLabelSchema,
  sourceBundle: boundedLabelSchema,
  wristTemperatureDeviceRevision: z.string().regex(revisionPattern).nullable(),
  reducerVersion: reducerVersionSchema,
  computedAt: instantSchema,
});

const progressSchema = z.object({
  group: z.enum([
    'dailyMovement',
    'workouts',
    'measurements',
    'overnightVitals',
  ]),
  availability: z.enum(['full', 'partial', 'none', 'unsupported', 'error']),
  coverageStart: dateSchema.nullable(),
  coverageEnd: dateSchema.nullable(),
  reducerVersion: reducerVersionSchema.nullable(),
  progress: z.string().max(512).nullable(),
});

const deleteMeasurementSchema = z.object({
  recordType: z.enum([
    'bodyFatPercentage',
    'leanMassKg',
    'vo2Max',
    'heartRateRecoveryOneMinute',
  ]),
  sampleId: uuidSchema,
});

const MAX_BATCH_ROWS = 200;

export const healthHistoryBatchSchema = z
  .object({
    schemaVersion: z.literal(HEALTH_HISTORY_SCHEMA_VERSION),
    generation: z.number().int().min(1).max(1_000_000),
    requestId: z.string().regex(requestIdPattern, 'Invalid request ID'),
    reportingTimeZone: timeZoneSchema,
    progress: progressSchema.optional(),
    writes: z
      .object({
        dailyMovement: z.array(dailyMovementSchema).max(MAX_BATCH_ROWS).optional(),
        workouts: z.array(workoutFixtureSchema).max(MAX_BATCH_ROWS).optional(),
        measurements: z.array(discreteMeasurementSchema).max(MAX_BATCH_ROWS).optional(),
        overnightVitals: z.array(overnightVitalsSchema).max(MAX_BATCH_ROWS).optional(),
      })
      .strict()
      .optional(),
    deletes: z
      .object({
        dailyMovement: z.array(dateSchema).max(MAX_BATCH_ROWS).optional(),
        workouts: z.array(uuidSchema).max(MAX_BATCH_ROWS).optional(),
        measurements: z.array(deleteMeasurementSchema).max(MAX_BATCH_ROWS).optional(),
        overnightVitals: z.array(dateSchema).max(MAX_BATCH_ROWS).optional(),
      })
      .strict()
      .optional(),
  })
  .strict()
  .superRefine((value, ctx) => {
    let operations = 0;
    if (value.writes) {
      operations += (value.writes.dailyMovement?.length ?? 0);
      operations += (value.writes.workouts?.length ?? 0);
      operations += (value.writes.measurements?.length ?? 0);
      operations += (value.writes.overnightVitals?.length ?? 0);
    }
    if (value.deletes) {
      operations += (value.deletes.dailyMovement?.length ?? 0);
      operations += (value.deletes.workouts?.length ?? 0);
      operations += (value.deletes.measurements?.length ?? 0);
      operations += (value.deletes.overnightVitals?.length ?? 0);
    }
    if (operations === 0 && value.progress === undefined) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        message: 'Batch must contain writes, deletes, or progress',
      });
    }
    if (operations > MAX_BATCH_ROWS) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        message: `Batch exceeds ${MAX_BATCH_ROWS} operations`,
      });
    }
    if (value.writes && value.deletes) {
      // Allow mixed batches; deterministic order deletes then writes within one transaction.
      operations += 0;
    }
    if (value.progress !== undefined) {
      const { coverageStart, coverageEnd } = value.progress;
      if (
        coverageStart !== null &&
        coverageEnd !== null &&
        coverageStart > coverageEnd
      ) {
        ctx.addIssue({
          code: z.ZodIssueCode.custom,
          path: ['progress'],
          message: 'Coverage start must not be after coverage end',
        });
      }
    }
    if (value.writes) {
      for (const item of value.writes.workouts ?? []) {
        if (Date.parse(item.endAt) < Date.parse(item.startAt)) {
          ctx.addIssue({
            code: z.ZodIssueCode.custom,
            path: ['writes', 'workouts'],
            message: 'Workout end must not precede start',
          });
        }
      }
      for (const item of value.writes.overnightVitals ?? []) {
        if (
          item.sleepStartAt !== null &&
          item.sleepEndAt !== null &&
          Date.parse(item.sleepEndAt) < Date.parse(item.sleepStartAt)
        ) {
          ctx.addIssue({
            code: z.ZodIssueCode.custom,
            path: ['writes', 'overnightVitals'],
            message: 'Overnight window end must not precede start',
          });
        }
      }
    }
  });

export const enrollHealthHistorySchema = z
  .object({
    reportingTimeZone: timeZoneSchema,
  })
  .strict();

export const disconnectHealthHistorySchema = z
  .object({
    generation: z.number().int().min(1).max(1_000_000),
  })
  .strict();

export const deleteHealthHistorySchema = z
  .object({
    generation: z.number().int().min(1).max(1_000_000),
  })
  .strict();

const dataStatusItemSchema = z.enum([
  'bodyFatPercentage',
  'leanMassKg',
  'vo2Max',
  'heartRateRecoveryOneMinute',
]);

const paginationQuerySchema = z.object({
  limit: z.coerce.number().int().min(1).max(200).optional(),
  cursor: z.string().max(512).optional(),
});

export const dailyMovementQuerySchema = paginationQuerySchema.extend({
  start: dateSchema.optional(),
  end: dateSchema.optional(),
});

export const overnightVitalsQuerySchema = paginationQuerySchema.extend({
  start: dateSchema.optional(),
  end: dateSchema.optional(),
});

export const workoutsQuerySchema = paginationQuerySchema.extend({
  start: instantSchema.optional(),
  end: instantSchema.optional(),
});

export const measurementsQuerySchema = paginationQuerySchema.extend({
  start: instantSchema.optional(),
  end: instantSchema.optional(),
  recordType: dataStatusItemSchema.optional(),
});

export const legacyActivitiesQuerySchema = z.object({
  start: dateSchema,
  end: dateSchema,
});

export { dateSchema, instantSchema, uuidSchema, timeZoneSchema };

export function countBatchOperations(
  input: z.infer<typeof healthHistoryBatchSchema>
): number {
  let count = 0;
  if (input.writes) {
    count += input.writes.dailyMovement?.length ?? 0;
    count += input.writes.workouts?.length ?? 0;
    count += input.writes.measurements?.length ?? 0;
    count += input.writes.overnightVitals?.length ?? 0;
  }
  if (input.deletes) {
    count += input.deletes.dailyMovement?.length ?? 0;
    count += input.deletes.workouts?.length ?? 0;
    count += input.deletes.measurements?.length ?? 0;
    count += input.deletes.overnightVitals?.length ?? 0;
  }
  return count;
}

export type HealthHistoryBatchInput = z.infer<typeof healthHistoryBatchSchema>;
export type EnrollHealthHistoryInput = z.infer<typeof enrollHealthHistorySchema>;
