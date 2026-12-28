import { z } from 'zod';

/**
 * Cycling Schemas
 *
 * Zod validation schemas for cycling-related API inputs.
 */

export const ftpSourceSchema = z.enum(['manual', 'test']);

// --- FTP Entry Schema ---

/**
 * Schema for creating a new FTP entry.
 */
export const createFTPEntrySchema = z.object({
  value: z.number().int().positive().max(500), // FTP in watts, reasonable max
  date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/, 'Date must be in YYYY-MM-DD format'),
  source: ftpSourceSchema,
});

export type CreateFTPEntryInput = z.infer<typeof createFTPEntrySchema>;

// --- Weight Goal Schema ---

/**
 * Schema for creating a weight goal.
 */
export const createWeightGoalSchema = z.object({
  targetWeightLbs: z.number().positive().max(500),
  targetDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/, 'Date must be in YYYY-MM-DD format'),
  startWeightLbs: z.number().positive().max(500),
  startDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/, 'Date must be in YYYY-MM-DD format'),
});

export type CreateWeightGoalInput = z.infer<typeof createWeightGoalSchema>;

// --- Strava Integration Schemas ---

/**
 * Schema for Strava OAuth callback.
 */
export const stravaCallbackSchema = z.object({
  code: z.string().min(1),
  state: z.string().optional(),
  scope: z.string().optional(),
});

export type StravaCallbackInput = z.infer<typeof stravaCallbackSchema>;

/**
 * Schema for syncing Strava tokens from the iOS app to Firestore.
 * Called after the iOS app completes Strava OAuth.
 */
export const syncStravaTokensSchema = z.object({
  accessToken: z.string().min(1),
  refreshToken: z.string().min(1),
  expiresAt: z.number().int().positive(),
  athleteId: z.number().int().positive(),
});

export type SyncStravaTokensInput = z.infer<typeof syncStravaTokensSchema>;

/**
 * Schema for Strava webhook subscription validation.
 * Used when Strava verifies the webhook endpoint.
 */
export const stravaWebhookValidationSchema = z.object({
  'hub.mode': z.literal('subscribe'),
  'hub.challenge': z.string().min(1),
  'hub.verify_token': z.string().min(1),
});

export type StravaWebhookValidationInput = z.infer<typeof stravaWebhookValidationSchema>;

/**
 * Schema for Strava webhook event payload.
 * Sent when activities are created, updated, or deleted.
 */
export const stravaWebhookEventSchema = z.object({
  aspect_type: z.enum(['create', 'update', 'delete']),
  event_time: z.number().int().positive(),
  object_id: z.number().int().positive(),
  object_type: z.enum(['activity', 'athlete']),
  owner_id: z.number().int().positive(),
  subscription_id: z.number().int().positive(),
  updates: z.record(z.string(), z.unknown()).optional(),
});

export type StravaWebhookEventInput = z.infer<typeof stravaWebhookEventSchema>;

/**
 * Combined Strava webhook schema - can be either validation or event.
 */
export const stravaWebhookSchema = z.union([
  stravaWebhookValidationSchema,
  stravaWebhookEventSchema,
]);

export type StravaWebhookInput = z.infer<typeof stravaWebhookSchema>;

// --- VO2 Max Schemas ---

/**
 * Schema for triggering VO2 max calculation.
 */
export const calculateVO2MaxSchema = z.object({
  weightKg: z.number().positive().max(300),
});

export type CalculateVO2MaxInput = z.infer<typeof calculateVO2MaxSchema>;

// --- Cycling Profile Schema ---

/**
 * Schema for updating the cycling profile.
 */
export const updateCyclingProfileSchema = z.object({
  weightKg: z.number().positive().max(300),
  maxHR: z.number().int().positive().max(250).optional(),
  restingHR: z.number().int().positive().max(150).optional(),
});

export type UpdateCyclingProfileInput = z.infer<typeof updateCyclingProfileSchema>;

// --- Cycling Activity Creation Schema ---

const cyclingActivityTypeSchema = z.enum([
  'vo2max',
  'threshold',
  'fun',
  'recovery',
  'unknown',
]);

const cyclingActivitySourceSchema = z.string().regex(
  /^[a-z0-9][a-z0-9_-]{0,63}$/,
  'Source must be a lowercase provider name'
);

export const cyclingActivityIdentityEvidenceSchema = z.object({
  startTime: z.string().datetime({ offset: true }).optional(),
  elapsedSeconds: z.number().int().positive().optional(),
  distanceMeters: z.number().positive().optional(),
  totalWorkKilojoules: z.number().positive().optional(),
});

const cyclingActivityBaseSchema = z.object({
  name: z.string().max(256).optional(),
  stravaId: z.number().int().positive().optional(),
  sourceRecordId: z.string().min(1).optional(),
  userId: z.string().min(1).optional(),
  date: z.string().min(1),
  durationMinutes: z.number().positive(),
  distanceMeters: z.number().nonnegative().optional(),
  avgPower: z.number().min(0),
  normalizedPower: z.number().min(0),
  maxPower: z.number().min(0),
  avgHeartRate: z.number().min(0),
  maxHeartRate: z.number().min(0),
  tss: z.number().min(0),
  intensityFactor: z.number().min(0),
  type: cyclingActivityTypeSchema,
  source: cyclingActivitySourceSchema,
  identityEvidence: cyclingActivityIdentityEvidenceSchema.optional(),
  ef: z.number().positive().optional(),
  peak5MinPower: z.number().positive().optional(),
  peak20MinPower: z.number().positive().optional(),
  hrCompleteness: z.number().min(0).max(100).optional(),
  createdAt: z.string().min(1).optional(),
});

/**
 * Schema for creating a cycling activity.
 * Validates the body of POST /cycling/activities.
 */
export const createCyclingActivitySchema = cyclingActivityBaseSchema.superRefine(
  (activity, context) => {
    const hasStravaIdentity = activity.source === 'strava' && activity.stravaId !== undefined;
    if (activity.sourceRecordId === undefined && !hasStravaIdentity) {
      context.addIssue({
        code: 'custom',
        path: ['sourceRecordId'],
        message: 'A source record ID is required for imported activities',
      });
    }
    if (activity.source === 'strava' && activity.stravaId === undefined) {
      context.addIssue({
        code: 'custom',
        path: ['stravaId'],
        message: 'Strava activities must retain their legacy Strava ID',
      });
    }
    if (
      activity.source === 'strava' &&
      activity.stravaId !== undefined &&
      activity.sourceRecordId !== undefined &&
      activity.sourceRecordId !== String(activity.stravaId)
    ) {
      context.addIssue({
        code: 'custom',
        path: ['sourceRecordId'],
        message: 'Strava source record ID must match the legacy Strava ID',
      });
    }
  }
);

export const cyclingActivityDocSchema = cyclingActivityBaseSchema.extend({
  type: cyclingActivityTypeSchema
    .or(z.literal('virtual'))
    .transform((value) => (value === 'virtual' ? 'unknown' : value)),
  userId: z.string(),
  createdAt: z.string(),
  sourceIdentities: z.record(z.string(), z.string().min(1)).optional(),
});

export type CreateCyclingActivityInput = z.infer<typeof createCyclingActivitySchema>;
