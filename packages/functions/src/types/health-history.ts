/**
 * Apple Health history types.
 *
 * Stored under the environment-partitioned single-owner document (default-user)
 * with narrow, metric-specific collections.
 * Field names carry units and timestamps remain UTC instants.
 */

export const HEALTH_HISTORY_SCHEMA_VERSION = 1;

export type HealthHistoryGroup =
  | 'dailyMovement'
  | 'workouts'
  | 'measurements'
  | 'overnightVitals';

export const HEALTH_HISTORY_GROUPS: readonly HealthHistoryGroup[] = [
  'dailyMovement',
  'workouts',
  'measurements',
  'overnightVitals',
];

export type HealthHistoryAvailability =
  | 'full'
  | 'partial'
  | 'none'
  | 'unsupported'
  | 'error';

export type HealthCoverageState = 'full' | 'partial' | 'none';

export type WorkoutActivityType =
  | 'walking'
  | 'hiking'
  | 'running'
  | 'cycling'
  | 'swimming'
  | 'strength'
  | 'yoga'
  | 'other';

export type WorkoutEnvironment = 'indoor' | 'outdoor' | 'unknown';

export type DiscreteMeasurementType =
  | 'bodyFatPercentage'
  | 'leanBodyMassKg'
  | 'vo2Max'
  | 'heartRateRecoveryOneMinute';

export const DISCRETE_MEASUREMENT_TYPES: readonly DiscreteMeasurementType[] = [
  'bodyFatPercentage',
  'leanBodyMassKg',
  'vo2Max',
  'heartRateRecoveryOneMinute',
];

export interface DailyMovementRecord {
  date: string;
  reportingTimeZone: string;
  steps: number | null;
  walkingMinutes: number | null;
  coverage: HealthCoverageState;
  reducerVersion: string;
  computedAt: string;
}

export interface ImportedWorkoutCanonicalMatch {
  provider: 'brados' | 'strava';
  canonicalId: string;
  canonicalType: 'lift' | 'ride';
  confidence: 'high' | 'medium' | 'low';
}

export interface ImportedWorkoutRecord {
  sampleId: string;
  activityType: WorkoutActivityType;
  startAt: string;
  endAt: string;
  durationSeconds: number;
  distanceMeters: number | null;
  environment: WorkoutEnvironment;
  sourceBundle: string | null;
  sourceName: string | null;
  externalId: string | null;
  canonicalMatch: ImportedWorkoutCanonicalMatch | null;
  reducerVersion: string;
  computedAt: string;
}

export interface DiscreteMeasurementContext {
  vo2MaxMethod?: string | null;
  derived?: boolean;
  pairedWeightSampleId?: string | null;
  derivedFromWeightSampleId?: string | null;
  workoutSampleId?: string | null;
  deviceRevision?: string | null;
}

export interface DiscreteMeasurementRecord {
  recordType: DiscreteMeasurementType;
  sampleId: string;
  startAt: string;
  endAt: string;
  sourceName: string | null;
  sourceBundle: string | null;
  fatPercentagePoints: number | null;
  leanMassKg: number | null;
  vo2MaxMlKgMin: number | null;
  heartRateRecoveryBpm: number | null;
  context: DiscreteMeasurementContext | null;
  computedAt: string;
}

export interface OvernightVitalsRecord {
  wakeDate: string;
  reportingTimeZone: string;
  sleepStartAt: string | null;
  sleepEndAt: string | null;
  respiratoryRateMedianBreathsPerMin: number | null;
  respiratoryRateSampleCount: number | null;
  wristTemperatureCelsius: number | null;
  sourceName: string | null;
  sourceBundle: string | null;
  wristTemperatureDeviceRevision: string | null;
  reducerVersion: string;
  computedAt: string;
}

export interface EnrollmentState {
  generation: number;
  reportingTimeZone: string;
  enabled: boolean;
  enrolledAt: string;
  updatedAt: string;
  disconnectedAt: string | null;
  deletionPending: boolean;
  deletionStartedAt: string | null;
  deletionCompletedAt: string | null;
}

export interface SyncGroupState {
  group: HealthHistoryGroup;
  availability: HealthHistoryAvailability;
  coverageStart: string | null;
  coverageEnd: string | null;
  lastSuccessfulCommitAt: string | null;
  reducerVersion: string | null;
  progress: string | null;
}

export interface BatchReceipt {
  requestId: string;
  sequence: number;
  committedAt: string;
  written: number;
  deleted: number;
}

export interface HealthHistorySyncStateDoc {
  generation: number;
  reportingTimeZone: string;
  enabled: boolean;
  enrolledAt: string;
  updatedAt: string;
  disconnectedAt: string | null;
  deletionPending: boolean;
  deletionStartedAt: string | null;
  deletionCompletedAt: string | null;
  receipts: BatchReceipt[];
  groups: Partial<Record<HealthHistoryGroup, SyncGroupState>>;
  /** Highest applied per-generation write sequence; prevents compacted replays. */
  lastAppliedSequence: number;
  /** Fencing token for an active deletion attempt. */
  deletionToken: string | null;
}

export interface HealthSyncStatusResponse {
  schemaVersion: number;
  configured: boolean;
  enrolled: boolean;
  enabled: boolean;
  generation: number;
  reportingTimeZone: string | null;
  lastSuccessfulCommitAt: string | null;
  deletionPending: boolean;
  disconnectedAt: string | null;
  groups: Partial<Record<HealthHistoryGroup, SyncGroupState>>;
}

export interface HealthHistoryPage<T> {
  items: T[];
  nextCursor: string | null;
}

export interface BatchProgressInput {
  group: HealthHistoryGroup;
  availability: HealthHistoryAvailability;
  coverageStart: string | null;
  coverageEnd: string | null;
  reducerVersion: string | null;
  progress: string | null;
}

export interface HealthHistoryBatchRequest {
  schemaVersion: number;
  generation: number;
  requestId: string;
  sequence: number;
  reportingTimeZone: string;
  progress?: BatchProgressInput;
  writes?: {
    dailyMovement?: DailyMovementRecord[];
    workouts?: ImportedWorkoutRecord[];
    measurements?: DiscreteMeasurementRecord[];
    overnightVitals?: OvernightVitalsRecord[];
  };
  deletes?: {
    dailyMovement?: string[];
    workouts?: string[];
    measurements?: Array<{
      recordType: DiscreteMeasurementType;
      sampleId: string;
    }>;
    overnightVitals?: string[];
  };
}

export interface HealthHistoryBatchResponse {
  committed: boolean;
  replayed: boolean;
  requestId: string;
  generation: number;
  committedAt: string;
  written: number;
  deleted: number;
  group: SyncGroupState | null;
}

export interface HealthHistoryEnrollmentResponse {
  generation: number;
  reportingTimeZone: string;
  enabled: boolean;
  enrolledAt: string;
}

export interface LegacyActivityProjection {
  id: string;
  kind: 'lift' | 'ride';
  provider: 'brados' | 'strava';
  name: string;
  startAt: string;
  endAt: string | null;
  durationMinutes: number | null;
  distanceMeters: number | null;
  stravaId: number | null;
  sourceIdentities: Record<string, string> | null;
}


export interface HealthHistoryDateRangeQuery {
  start?: string;
  end?: string;
  cursor?: string;
  limit?: number;
}

export interface HealthHistoryInstantRangeQuery {
  start?: string;
  end?: string;
  cursor?: string;
  limit?: number;
}

export interface HealthHistoryMeasurementRangeQuery
  extends HealthHistoryInstantRangeQuery {
  recordType?: string;
}

export interface DeleteHealthHistoryResult {
  deleted: number;
  deletionPending: boolean;
  status: HealthSyncStatusResponse;
}
