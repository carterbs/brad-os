import type { Firestore, Transaction } from 'firebase-admin/firestore';
import type { Workout } from './database.js';
import type {
  IntervalsCalendarCache,
  IntervalsPlannedRide,
} from './intervals-calendar.js';

export type VacationScope = 'training' | 'meals';

export type VacationAction = 'create' | 'update' | 'cancel';

export type VacationPhase = 'off' | 'upcoming' | 'active' | 'returned';

export interface VacationWindow {
  id: string;
  startDate: string;
  lastAwayDate: string;
  scopes: VacationScope[];
}

export interface VacationSnapshot {
  revision: number;
  planningDate: string;
  planningTimeZone: string;
  verifiedAt: string;
  windows: VacationWindow[];
}

export interface VacationPolicyWindow extends VacationWindow {
  activatedAt?: string;
}

export interface VacationPolicyRecord {
  revision: number;
  planningTimeZone: string;
  windows: VacationPolicyWindow[];
  createdAt: string;
  updatedAt: string;
}

export interface VacationMutationReceipt {
  revision: number;
  mutationId: string;
  action: VacationAction;
  fingerprint: string;
  snapshot: VacationSnapshot;
}

export interface VacationAuditRecord {
  revision: number;
  mutationId: string;
  action: VacationAction;
  at: string;
  effectiveDate: string;
  beforeWindows: VacationWindow[];
  afterWindows: VacationWindow[];
}

export interface VacationPolicyStore {
  read(userId?: string): Promise<VacationPolicyRecord | null>;
  readInTransaction(
    transaction: Transaction,
    userId?: string
  ): Promise<VacationPolicyRecord | null>;
  readReceiptInTransaction(
    transaction: Transaction,
    userId: string,
    mutationId: string
  ): Promise<VacationMutationReceipt | null>;
  runTransaction<T>(
    callback: (transaction: Transaction) => Promise<T>
  ): Promise<T>;
  lockWorkoutsInRange(
    transaction: Transaction,
    fromDate: string,
    toDate: string
  ): Promise<void>;
  writePolicy(
    transaction: Transaction,
    userId: string,
    policy: VacationPolicyRecord
  ): void;
  writeReceipt(
    transaction: Transaction,
    userId: string,
    receipt: VacationMutationReceipt
  ): void;
  writeAudit(
    transaction: Transaction,
    userId: string,
    audit: VacationAuditRecord
  ): void;
}

export interface VacationPause {
  windowId: string;
  revision: number;
  scope: VacationScope;
  startDate: string;
  lastAwayDate: string;
  activatedAt: string;
}

export interface VacationWeekMask {
  weekStart: string;
  policyRevision: number;
  awayDayIndices: number[];
}

export interface VacationTrainingPause extends VacationPause {
  scope: 'training';
}

export interface WorkoutVacationPause {
  windowId: string;
  revision: number;
  scope: 'training';
  startDate: string;
  lastAwayDate: string;
  activatedAt: string;
}

export interface VacationRideCoverage {
  status: 'complete' | 'partial' | 'unknown';
  coveredFrom: string | null;
  coveredThrough: string | null;
  unknownDates: string[];
  verifiedThrough: string | null;
  cacheFetchedAt: string | null;
}

export interface VacationTrainingPreview {
  changedDates: string[];
  pausedDatesBefore: string[];
  pausedDatesAfter: string[];
  liftCoverage: 'complete' | 'unknown';
  liftIds: string[];
  rideIds: string[];
  inProgressWorkoutIds: string[];
  rideCoverage: VacationRideCoverage;
}

export interface VacationMealsPreview {
  changedDates: string[];
  pausedDatesBefore: string[];
  pausedDatesAfter: string[];
  weeks: Array<{
    weekStart: string;
    awayDayIndices: number[];
  }>;
}

export interface VacationPreview {
  action: VacationAction;
  revision: number;
  planningDate: string;
  planningTimeZone: string;
  verifiedAt: string;
  effectiveDate: string;
  days: number;
  returnDate: string | null;
  phaseBefore: VacationPhase;
  phaseAfter: VacationPhase;
  windowsBefore: VacationWindow[];
  windowsAfter: VacationWindow[];
  targetWindow: VacationWindow | null;
  training: VacationTrainingPreview;
  meals: VacationMealsPreview;
  unchanged: string[];
}

export interface VacationPlanContext {
  planningDate: string;
  planningTimeZone: string;
  now: string;
  newWindowId?: () => string;
}

export interface VacationChangePlan {
  windowsBefore: VacationWindow[];
  windowsAfter: VacationWindow[];
  targetWindow: VacationWindow | null;
  effectiveDate: string;
}

export interface VacationPreviewSources {
  listWorkouts: () => Promise<{ pending: Workout[]; inProgress: Workout[] }>;
  readRides: () => Promise<{
    events: IntervalsPlannedRide[];
    cache: IntervalsCalendarCache | null;
    verifiedThrough: string;
  }>;
}

export interface VacationProjectionContext {
  snapshot: VacationSnapshot;
  activatedAtByWindow: Record<string, string>;
}

export interface VacationServiceOptions {
  db?: Firestore;
  repository?: VacationPolicyStore;
  userId?: string;
  now?: Date;
  transaction?: Transaction;
  newWindowId?: () => string;
  previewSources?: VacationPreviewSources;
}

export interface VacationChangeCommand {
  action: VacationAction;
  windowId?: string;
  startDate?: string;
  lastAwayDate?: string;
  scopes?: VacationScope[];
  effectiveDate?: string;
}

export interface VacationMutationCommand extends VacationChangeCommand {
  expectedRevision: number;
  mutationId: string;
}

export interface VacationStartOptions {
  allowPaused?: boolean;
  expectedVacationRevision?: number;
}
