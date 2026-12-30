import { createHash } from 'node:crypto';
import type { Firestore } from 'firebase-admin/firestore';
import {
  OFFLINE_WORKOUT_PROTOCOL_VERSION,
  offlineWorkoutOperationsResponseSchema,
  offlineWorkoutPackageSchema,
  offlineWorkoutReceiptSchema,
  type OfflineWorkoutEffect,
  type OfflineWorkoutOperation,
  type OfflineWorkoutOperationsResponse,
  type OfflineWorkoutPackage,
  type OfflineWorkoutReceipt,
  type OfflineWorkoutReceiptQuery,
  type OfflineWorkoutScope,
  type OfflineWorkoutScopeInput,
  type OfflineWorkoutSetMapping,
  type PrepareOfflineWorkoutRequest,
  type StoredWorkoutOfflineAttempt,
  type StoredWorkoutOfflineEffect,
  type StoredWorkoutOfflineOperation,
  type Workout,
  type WorkoutOfflineState,
  type WorkoutOfflineTransaction,
  type WorkoutSet,
  type WorkoutWithExercises,
} from '../shared.js';
import type {
  OfflineWorkoutOperationOutcome,
  WorkoutOfflineRepositoryPort,
} from '../shared.js';
import { ConflictError, NotFoundError, ValidationError } from '../types/errors.js';
import { getEnvironment } from '../firebase.js';
import { WorkoutOfflineRepository } from '../repositories/workout-offline.repository.js';
import { readVacationSnapshotInTransaction, trainingPauseForDate } from './vacation.service.js';
import { WorkoutService } from './workout.service.js';

type StartOperation = Extract<OfflineWorkoutOperation, { kind: 'start' }>;
type LogSetOperation = Extract<OfflineWorkoutOperation, { kind: 'logSet' }>;
type SkipSetOperation = Extract<OfflineWorkoutOperation, { kind: 'skipSet' }>;
type CorrectSetOperation = Extract<OfflineWorkoutOperation, { kind: 'correctSet' }>;
type UnlogSetOperation = Extract<OfflineWorkoutOperation, { kind: 'unlogSet' }>;
type AddSetOperation = Extract<OfflineWorkoutOperation, { kind: 'addSet' }>;
type RemoveSetOperation = Extract<OfflineWorkoutOperation, { kind: 'removeSet' }>;
type ReorderExercisesOperation = Extract<OfflineWorkoutOperation, { kind: 'reorderExercises' }>;
type CompleteOperation = Extract<OfflineWorkoutOperation, { kind: 'complete' }>;

type ReceiptExtras = Partial<
  Pick<
    OfflineWorkoutReceipt,
    | 'mapping'
    | 'removedSetId'
    | 'completedAt'
    | 'effects'
    | 'remainingPendingSetIds'
    | 'acceptedOperationIds'
  >
>;

type AttemptChanges = Partial<
  Pick<
    StoredWorkoutOfflineAttempt,
    | 'status'
    | 'completedAt'
    | 'completedOperationId'
    | 'effectIds'
    | 'exerciseOrder'
    | 'mappings'
    | 'removedSetIds'
  >
>;

const COMPLETION_EFFECT_KINDS: StoredWorkoutOfflineEffect['kind'][] = [
  'canonical_completion',
  'progression',
  'history',
  'streaks',
];

function canonicalize(value: unknown): unknown {
  if (Array.isArray(value)) {
    return value.map((entry) => canonicalize(entry));
  }
  if (value !== null && typeof value === 'object') {
    const source = value as Record<string, unknown>;
    const sorted: Record<string, unknown> = {};
    for (const key of Object.keys(source).sort()) {
      const entry = source[key];
      if (entry !== undefined) {
        sorted[key] = canonicalize(entry);
      }
    }
    return sorted;
  }
  return value;
}

function hashCanonical(value: unknown): string {
  return createHash('sha256')
    .update(JSON.stringify(canonicalize(value)))
    .digest('hex');
}

function normalizeScope(scope: OfflineWorkoutScopeInput): OfflineWorkoutScope {
  return {
    installationId: scope.installationId,
    environment: scope.environment,
    pairingId: scope.pairingId ?? null,
  };
}

function scopesEqual(left: OfflineWorkoutScope, right: OfflineWorkoutScope): boolean {
  return (
    left.installationId === right.installationId &&
    left.environment === right.environment &&
    left.pairingId === right.pairingId
  );
}

function packageSourceCore(pkg: OfflineWorkoutPackage): Record<string, unknown> {
  return {
    protocolVersion: pkg.protocolVersion,
    schemaVersion: pkg.schemaVersion,
    revision: pkg.revision,
    workoutId: pkg.workoutId,
    status: pkg.status,
    mesocycleId: pkg.mesocycleId,
    planDayId: pkg.planDayId,
    weekNumber: pkg.weekNumber,
    durationWeeks: pkg.durationWeeks ?? null,
    scheduledDate: pkg.scheduledDate,
    planDayName: pkg.planDayName,
    exercises: pkg.exercises.map((exercise) => ({
      ...exercise,
      sets: exercise.sets.map((set) => ({
        ...set,
        actualWeight: set.actualWeight ?? null,
        actualReps: set.actualReps ?? null,
      })),
    })),
  };
}

function computeSourceRevision(pkg: OfflineWorkoutPackage): string {
  return hashCanonical(packageSourceCore(pkg));
}

function computePackageId(pkg: OfflineWorkoutPackage): string {
  return hashCanonical({
    ...packageSourceCore(pkg),
    sourceRevision: pkg.sourceRevision,
    timeZone: pkg.timeZone ?? null,
    generatedAt: canonicalIsoInstant(pkg.generatedAt),
    expiresAt: canonicalIsoInstant(pkg.expiresAt),
  });
}

function canonicalIsoInstant(value: string): string {
  const milliseconds = Date.parse(value);
  return Number.isFinite(milliseconds) ? new Date(milliseconds).toISOString() : value;
}

function computeOperationPayloadHash(operation: OfflineWorkoutOperation): string {
  let payload: unknown = operation.payload;
  if (operation.kind === 'start') {
    payload = {
      ...operation.payload,
      startedAt: canonicalIsoInstant(operation.payload.startedAt),
      package: {
        ...operation.payload.package,
        durationWeeks: operation.payload.package.durationWeeks ?? null,
        timeZone: operation.payload.package.timeZone ?? null,
        generatedAt: canonicalIsoInstant(operation.payload.package.generatedAt),
        expiresAt: canonicalIsoInstant(operation.payload.package.expiresAt),
        exercises: operation.payload.package.exercises.map((exercise) => ({
          ...exercise,
          sets: exercise.sets.map((set) => ({
            ...set,
            actualWeight: set.actualWeight ?? null,
            actualReps: set.actualReps ?? null,
          })),
        })),
      },
    };
  } else if (operation.kind === 'logSet' || operation.kind === 'correctSet') {
    payload = {
      ...operation.payload,
      ...(operation.payload.recordedAt === undefined
        ? {}
        : { recordedAt: canonicalIsoInstant(operation.payload.recordedAt) }),
    };
  } else if (operation.kind === 'complete') {
    payload = {
      ...operation.payload,
      completedAt: canonicalIsoInstant(operation.payload.completedAt),
    };
  }
  return hashCanonical({
    protocolVersion: operation.protocolVersion,
    workoutId: operation.workoutId,
    attemptId: operation.attemptId,
    scope: normalizeScope(operation.scope),
    writerId: operation.writerId,
    writerGeneration: operation.writerGeneration,
    localSequence: operation.localSequence,
    expectedRevision: operation.expectedRevision,
    causalParentIds: operation.causalParentIds ?? [],
    occurredAt:
      operation.occurredAt === undefined ? null : canonicalIsoInstant(operation.occurredAt),
    kind: operation.kind,
    payload,
  });
}

function conflictCodeForReason(reason: string): string {
  switch (reason) {
    case 'stale_revision':
      return 'staleRevision';
    case 'payload_mismatch':
    case 'duplicate_sequence':
      return 'duplicateOperationMismatch';
    case 'scope_mismatch':
      return 'unauthorizedScope';
    case 'stale_generation':
      return 'notWriter';
    case 'missing_start':
    case 'missing_prerequisite':
      return 'missingPrerequisite';
    case 'sequence_gap':
      return 'nonMonotonicSequence';
    case 'attempt_already_started':
      return 'divergentAttempts';
    case 'attempt_completed':
      return 'attemptCompleted';
    case 'remaining_sets_not_confirmed':
      return 'remainingSetsUnconfirmed';
    case 'set_completed':
      return 'cannotRemovePerformedSet';
    case 'set_not_found':
    case 'set_removed':
    case 'set_already_removed':
      return 'unknownSet';
    case 'set_already_logged':
      return 'competingSetValues';
    case 'client_set_already_mapped':
    case 'invalid_set_number':
      return 'duplicateSet';
    case 'workout_not_owned':
      return 'custodyConflict';
    case 'completion_effect_exists':
      return 'receiptMismatch';
    case 'package_identity_mismatch':
    case 'package_status_conflict':
    case 'workout_not_pending':
    case 'workout_modified':
      return 'stalePackage';
    case 'package_not_startable':
      return 'invalidPackage';
    case 'set_skipped':
    case 'set_not_completed':
    case 'set_not_pending':
      return 'invalidSetState';
    default:
      return 'invalidOperation';
  }
}

function sortedStrings(values: string[]): string[] {
  return [...values].sort((left, right) => left.localeCompare(right));
}

function setsById(sets: WorkoutSet[]): Map<string, WorkoutSet> {
  return new Map(sets.map((set): [string, WorkoutSet] => [set.id, set]));
}

function currentSetIdsByExercise(sets: WorkoutSet[]): Map<string, string[]> {
  const result = new Map<string, string[]>();
  for (const set of sets) {
    const existing = result.get(set.exercise_id) ?? [];
    existing.push(set.id);
    result.set(set.exercise_id, existing);
  }
  for (const [exerciseId, ids] of result) {
    result.set(exerciseId, sortedStrings(ids));
  }
  return result;
}

export class WorkoutOfflineService {
  private readonly repository: WorkoutOfflineRepositoryPort;
  private readonly workoutService: { getById(id: string): Promise<WorkoutWithExercises | null> };

  constructor(
    db: Firestore,
    options: {
      repository?: WorkoutOfflineRepositoryPort;
      workoutService?: { getById(id: string): Promise<WorkoutWithExercises | null> };
    } = {}
  ) {
    this.repository = options.repository ?? new WorkoutOfflineRepository(db, async (transaction, date, startedAt) => {
      const policy = await readVacationSnapshotInTransaction(transaction, { db, now: startedAt });
      if (!trainingPauseForDate(policy, date)) return null;
      return { planningDate: policy.planningDate, revision: policy.revision };
    });
    this.workoutService = options.workoutService ?? new WorkoutService(db);
  }

  async prepare(
    workoutId: string,
    request: PrepareOfflineWorkoutRequest = {}
  ): Promise<OfflineWorkoutPackage> {
    const workout = await this.workoutService.getById(workoutId);
    if (workout === null) {
      throw new NotFoundError('Workout', workoutId);
    }
    if (workout.status === 'completed' || workout.status === 'skipped') {
      throw new ConflictError('Workout is not available for offline preparation', {
        reason: 'workout_not_preparable',
        status: workout.status,
      });
    }

    const exercises = workout.exercises.map((exercise, index) => ({
      exerciseId: exercise.exercise_id,
      exerciseName: exercise.exercise_name,
      order: index,
      restSeconds: exercise.rest_seconds,
      warmupSets: exercise.warmup_sets.map((warmup) => ({
        warmupNumber: warmup.warmup_number,
        targetWeight: warmup.target_weight,
        targetReps: warmup.target_reps,
      })),
      sets: exercise.sets.map((set) => ({
        setId: set.id,
        setNumber: set.set_number,
        targetWeight: set.target_weight,
        targetReps: set.target_reps,
        status: set.status,
        actualWeight: set.actual_weight,
        actualReps: set.actual_reps,
      })),
    }));

    if (exercises.length === 0 || exercises.some((exercise) => exercise.sets.length === 0)) {
      throw new ConflictError('Workout is not ready for offline preparation', {
        reason: 'incomplete_workout',
      });
    }

    const generatedAt = new Date();
    const generatedAtIso = generatedAt.toISOString();
    const expiresAtIso = new Date(generatedAt.getTime() + 14 * 24 * 60 * 60 * 1000).toISOString();
    const status: 'pending' | 'in_progress' =
      workout.status === 'in_progress' ? 'in_progress' : 'pending';
    const sourceCore = {
      protocolVersion: OFFLINE_WORKOUT_PROTOCOL_VERSION,
      schemaVersion: 1 as const,
      revision: workout.offline?.revision ?? 0,
      workoutId: workout.id,
      status,
      mesocycleId: workout.mesocycle_id,
      planDayId: workout.plan_day_id,
      weekNumber: workout.week_number,
      durationWeeks: workout.duration_weeks ?? null,
      scheduledDate: workout.scheduled_date,
      planDayName: workout.plan_day_name,
      exercises,
    };
    const sourceRevision = hashCanonical(sourceCore);
    const timeZone = request.timeZone ?? null;
    const packageId = hashCanonical({
      ...sourceCore,
      sourceRevision,
      timeZone,
      generatedAt: generatedAtIso,
      expiresAt: expiresAtIso,
    });

    const pkg = offlineWorkoutPackageSchema.parse({
      ...sourceCore,
      packageId,
      sourceRevision,
      generatedAt: generatedAtIso,
      expiresAt: expiresAtIso,
      timeZone,
    });
    this.assertPackageIntegrity(pkg);
    return pkg;
  }

  async executeOperations(
    workoutId: string,
    operations: OfflineWorkoutOperation[]
  ): Promise<OfflineWorkoutOperationsResponse> {
    const environment = getEnvironment();
    for (const operation of operations) {
      if (operation.workoutId !== workoutId) {
        throw new ValidationError('Operation workoutId must match route workout id');
      }
      if (operation.scope.environment !== environment) {
        const conflictResponse: OfflineWorkoutOperationsResponse = {
          protocolVersion: OFFLINE_WORKOUT_PROTOCOL_VERSION,
          workoutId,
          attemptId: null,
          serverRevision: 0,
          results: [
            {
              operationId: operation.operationId,
              status: 'conflict',
              error: {
                code: conflictCodeForReason('scope_mismatch'),
                message: 'Operation scope environment does not match request environment',
                reason: 'scope_mismatch',
              },
            },
          ],
        };
        throw new ConflictError(
          'Operation scope environment does not match request environment',
          conflictResponse
        );
      }
      if (operation.kind === 'start') {
        const existing = await this.repository.getOperation(operation.operationId);
        if (existing === null) {
          this.assertPackageIntegrity(operation.payload.package);
          if (operation.payload.package.workoutId !== workoutId) {
            throw new ValidationError('Offline package workoutId must match route workout id');
          }
        }
      }
    }

    const outcomes: OfflineWorkoutOperationOutcome[] = [];
    let attemptId: string | null = null;
    let serverRevision = 0;
    for (const operation of operations) {
      const outcome = await this.repository.runTransaction(async (transaction) => {
        // Both paths read the operation and workout. Only lock the attempt after
        // deciding whether a missing workout represents a replay or a new request.
        const { operation: existing, workout } = await transaction.getOperationAndWorkout(
          operation.operationId, workoutId
        );
        if (existing !== null) {
          return this.replayOrConflict(transaction, workoutId, operation, existing, workout);
        }
        if (workout === null) throw new NotFoundError('Workout', workoutId);
        return this.applyNewOperation(transaction, workout, operation);
      });
      outcomes.push(outcome);
      attemptId = outcome.attemptId ?? attemptId;
      serverRevision = outcome.serverRevision;
      if (outcome.result.status !== 'accepted' && outcome.result.status !== 'replayed') {
        break;
      }
    }

    const response = offlineWorkoutOperationsResponseSchema.parse({
      protocolVersion: OFFLINE_WORKOUT_PROTOCOL_VERSION,
      workoutId,
      attemptId,
      serverRevision,
      results: outcomes.map((outcome) => outcome.result),
    });
    const hasFailure = outcomes.some(
      (outcome) =>
        outcome.result.status !== 'accepted' && outcome.result.status !== 'replayed'
    );
    if (hasFailure) {
      throw new ConflictError('Offline workout operations could not be fully applied', response);
    }
    return response;
  }

  async getOperationReceipt(
    workoutId: string,
    operationId: string,
    query: OfflineWorkoutReceiptQuery
  ): Promise<OfflineWorkoutReceipt> {
    const record = await this.repository.getOperation(operationId);
    if (record === null || record.workoutId !== workoutId) {
      throw new NotFoundError('OfflineWorkoutOperation', operationId);
    }

    const environment = getEnvironment();
    if (record.scope.environment !== environment) {
      throw new ConflictError('Operation receipt belongs to a different API environment', {
        reason: 'scope_mismatch',
        operationId,
      });
    }
    if (query.environment !== undefined && query.environment !== environment) {
      throw new ConflictError('Receipt lookup environment does not match the request environment', {
        reason: 'scope_mismatch',
        operationId,
      });
    }
    if (
      query.installationId !== undefined &&
      query.installationId !== record.scope.installationId
    ) {
      throw new ConflictError('Receipt lookup installation does not match the operation scope', {
        reason: 'scope_mismatch',
        operationId,
      });
    }
    if (query.pairingId !== undefined && query.pairingId !== record.scope.pairingId) {
      throw new ConflictError('Receipt lookup pairing does not match the operation scope', {
        reason: 'scope_mismatch',
        operationId,
      });
    }
    return record.receipt;
  }

  private async replayOrConflict(
    transaction: WorkoutOfflineTransaction,
    workoutId: string,
    operation: OfflineWorkoutOperation,
    existing: StoredWorkoutOfflineOperation,
    workout: Workout | null
  ): Promise<OfflineWorkoutOperationOutcome> {
    const scope = normalizeScope(operation.scope);
    const payloadHash = computeOperationPayloadHash(operation);
    const attempt = await transaction.getAttempt(operation.attemptId);
    const serverRevision =
      workout?.offline?.revision ?? attempt?.revision ?? existing.receipt.revision;
    const attemptId = workout?.offline?.attemptId ?? attempt?.attemptId ?? existing.attemptId;

    if (existing.workoutId !== workoutId) {
      return this.conflictOutcome(
        operation.operationId,
        'operation_workout_mismatch',
        'Operation belongs to a different workout',
        serverRevision,
        attemptId
      );
    }
    if (!scopesEqual(existing.scope, scope)) {
      return this.conflictOutcome(
        operation.operationId,
        'scope_mismatch',
        'Operation scope does not match the accepted operation',
        serverRevision,
        attemptId
      );
    }
    if (existing.payloadHash !== payloadHash) {
      return this.conflictOutcome(
        operation.operationId,
        'payload_mismatch',
        'Operation ID was already accepted with different content',
        serverRevision,
        attemptId
      );
    }

    return {
      result: {
        operationId: operation.operationId,
        status: 'replayed',
        receipt: existing.receipt,
      },
      serverRevision,
      attemptId: existing.attemptId,
    };
  }

  private async applyNewOperation(
    transaction: WorkoutOfflineTransaction,
    workout: Workout,
    operation: OfflineWorkoutOperation
  ): Promise<OfflineWorkoutOperationOutcome> {
    const attempt = await transaction.getAttempt(operation.attemptId);
    const scope = normalizeScope(operation.scope);
    const payloadHash = computeOperationPayloadHash(operation);

    if (operation.kind === 'start') {
      return this.applyStart(transaction, workout, attempt, operation, scope, payloadHash);
    }
    return this.applyExistingAttempt(
      transaction,
      workout,
      attempt,
      operation,
      scope,
      payloadHash
    );
  }

  private async applyStart(
    transaction: WorkoutOfflineTransaction,
    workout: Workout,
    attempt: StoredWorkoutOfflineAttempt | null,
    operation: StartOperation,
    scope: OfflineWorkoutScope,
    payloadHash: string
  ): Promise<OfflineWorkoutOperationOutcome> {
    const currentRevision = workout.offline?.revision ?? 0;
    const currentAttemptId = workout.offline?.attemptId ?? null;
    if (attempt !== null || workout.offline !== undefined) {
      return this.conflictOutcome(
        operation.operationId,
        'attempt_already_started',
        'Workout already has an offline attempt',
        currentRevision,
        currentAttemptId
      );
    }
    if (workout.status !== 'pending') {
      return this.conflictOutcome(
        operation.operationId,
        'workout_not_pending',
        'Only an unstarted workout can start offline',
        currentRevision,
        currentAttemptId
      );
    }

    // Only a deliberate start can override a pause. Evaluate the date at the
    // original start instant, even when the device reconnects after the trip.
    const scheduled = workout.scheduled_date.slice(0, 10);
    const pause = await transaction.getTrainingPause(scheduled, new Date(operation.payload.startedAt));
    if (pause && (scheduled > pause.planningDate || operation.payload.confirmedVacationRevision !== pause.revision)) {
      return this.conflictOutcome(
        operation.operationId,
        'stale_revision',
        'Workout paused for vacation. Review this saved attempt before syncing.',
        currentRevision,
        currentAttemptId
      );
    }
    const pkg = operation.payload.package;
    this.assertPackageIntegrity(pkg);
    if (operation.expectedRevision !== currentRevision || pkg.revision !== currentRevision) {
      return this.conflictOutcome(
        operation.operationId,
        'stale_revision',
        'Prepared package revision does not match the workout revision',
        currentRevision,
        currentAttemptId
      );
    }
    if (operation.localSequence !== 1) {
      return this.pendingDependencyOutcome(
        operation.operationId,
        'sequence_gap',
        'Start must be the first local operation',
        currentRevision,
        currentAttemptId
      );
    }
    if ((operation.causalParentIds ?? []).length > 0) {
      return this.pendingDependencyOutcome(
        operation.operationId,
        'missing_prerequisite',
        'Start cannot depend on another operation',
        currentRevision,
        currentAttemptId
      );
    }

    const sets = await transaction.getSetsForWorkout(workout.id);
    const packageIssue = this.validatePackageAgainstWorkout(pkg, workout, sets);
    if (packageIssue !== null) {
      return this.conflictOutcome(
        operation.operationId,
        packageIssue.reason,
        packageIssue.message,
        currentRevision,
        currentAttemptId
      );
    }

    const serverReceivedAt = new Date().toISOString();
    const nextRevision = currentRevision + 1;
    const exerciseOrder = pkg.exercises.map((exercise) => exercise.exerciseId);
    const offline: WorkoutOfflineState = {
      attemptId: operation.attemptId,
      writerId: operation.writerId,
      writerGeneration: operation.writerGeneration,
      revision: nextRevision,
      status: 'active',
      packageId: pkg.packageId,
      startedAt: operation.payload.startedAt,
      exerciseOrder,
    };
    const receipt = this.buildReceipt(
      operation,
      scope,
      payloadHash,
      nextRevision,
      serverReceivedAt,
      'in_progress'
    );
    const nextAttempt: StoredWorkoutOfflineAttempt = {
      attemptId: operation.attemptId,
      workoutId: workout.id,
      scope,
      writerId: operation.writerId,
      writerGeneration: operation.writerGeneration,
      packageId: pkg.packageId,
      package: pkg,
      status: 'active',
      revision: nextRevision,
      lastLocalSequence: operation.localSequence,
      startedAt: operation.payload.startedAt,
      completedAt: null,
      mappings: {},
      removedSetIds: [],
      acceptedOperationIds: [operation.operationId],
      startOperationId: operation.operationId,
      completedOperationId: null,
      effectIds: [],
      exerciseOrder,
      updatedAt: serverReceivedAt,
    };

    transaction.updateWorkout(workout.id, {
      status: 'in_progress',
      started_at: operation.payload.startedAt,
      offline,
    });
    const currentSets = setsById(sets);
    for (const exercise of pkg.exercises) {
      for (const packageSet of exercise.sets) {
        const currentSet = currentSets.get(packageSet.setId);
        if (currentSet === undefined) continue;
        if (
          currentSet.target_weight !== packageSet.targetWeight ||
          currentSet.target_reps !== packageSet.targetReps ||
          currentSet.set_number !== packageSet.setNumber
        ) {
          transaction.updateSet(currentSet.id, {
            target_weight: packageSet.targetWeight,
            target_reps: packageSet.targetReps,
            set_number: packageSet.setNumber,
          });
        }
      }
    }
    this.persistAccepted(
      transaction,
      operation,
      scope,
      payloadHash,
      receipt,
      nextAttempt,
      serverReceivedAt
    );
    return this.acceptedOutcome(receipt);
  }

  private async applyExistingAttempt(
    transaction: WorkoutOfflineTransaction,
    workout: Workout,
    attempt: StoredWorkoutOfflineAttempt | null,
    operation: Exclude<OfflineWorkoutOperation, { kind: 'start' }>,
    scope: OfflineWorkoutScope,
    payloadHash: string
  ): Promise<OfflineWorkoutOperationOutcome> {
    const currentRevision = workout.offline?.revision ?? 0;
    const currentAttemptId = workout.offline?.attemptId ?? null;
    if (attempt === null) {
      return this.conflictOutcome(
        operation.operationId,
        'missing_start',
        'Offline start operation has not been accepted',
        currentRevision,
        currentAttemptId
      );
    }
    if (attempt.workoutId !== workout.id) {
      return this.conflictOutcome(
        operation.operationId,
        'attempt_workout_mismatch',
        'Attempt belongs to a different workout',
        currentRevision,
        currentAttemptId
      );
    }
    if (attempt.status !== 'active') {
      return this.conflictOutcome(
        operation.operationId,
        'attempt_completed',
        'Offline attempt is already completed',
        currentRevision,
        currentAttemptId
      );
    }
    if (!scopesEqual(attempt.scope, scope)) {
      return this.conflictOutcome(
        operation.operationId,
        'scope_mismatch',
        'Operation scope does not match the attempt scope',
        currentRevision,
        currentAttemptId
      );
    }
    const isHandoff = operation.writerGeneration > attempt.writerGeneration;
    if (
      operation.writerGeneration < attempt.writerGeneration ||
      (!isHandoff && operation.writerId !== attempt.writerId)
    ) {
      return this.conflictOutcome(
        operation.operationId,
        'stale_generation',
        'Operation writer generation is no longer active',
        currentRevision,
        currentAttemptId
      );
    }
    if (
      workout.offline === undefined ||
      workout.offline.attemptId !== attempt.attemptId ||
      workout.offline.writerId !== attempt.writerId ||
      workout.offline.writerGeneration !== attempt.writerGeneration ||
      workout.offline.packageId !== attempt.packageId ||
      workout.offline.status !== 'active' ||
      workout.status !== 'in_progress' ||
      workout.offline.revision !== attempt.revision
    ) {
      return this.conflictOutcome(
        operation.operationId,
        'workout_not_owned',
        'Workout offline state does not match the active attempt',
        currentRevision,
        currentAttemptId
      );
    }
    if (operation.expectedRevision !== attempt.revision) {
      return this.conflictOutcome(
        operation.operationId,
        'stale_revision',
        'Operation expected revision does not match the accepted attempt revision',
        currentRevision,
        currentAttemptId
      );
    }

    const expectedSequence = attempt.lastLocalSequence + 1;
    if (operation.localSequence < expectedSequence) {
      return this.conflictOutcome(
        operation.operationId,
        'duplicate_sequence',
        'Operation local sequence was already accepted',
        currentRevision,
        currentAttemptId
      );
    }
    if (operation.localSequence > expectedSequence) {
      return this.pendingDependencyOutcome(
        operation.operationId,
        'sequence_gap',
        'A prior local operation has not been accepted',
        currentRevision,
        currentAttemptId
      );
    }
    for (const parentId of operation.causalParentIds ?? []) {
      if (!attempt.acceptedOperationIds.includes(parentId)) {
        return this.pendingDependencyOutcome(
          operation.operationId,
          'missing_prerequisite',
          'Causal parent operation has not been accepted',
          currentRevision,
          currentAttemptId
        );
      }
    }

    const serverReceivedAt = new Date().toISOString();
    const nextRevision = attempt.revision + 1;
    const operationId = operation.operationId;
    const effectiveAttempt: StoredWorkoutOfflineAttempt = isHandoff
      ? {
          ...attempt,
          writerId: operation.writerId,
          writerGeneration: operation.writerGeneration,
        }
      : attempt;
    const effectiveWorkout: Workout =
      isHandoff && workout.offline !== undefined
        ? {
            ...workout,
            offline: {
              ...workout.offline,
              writerId: operation.writerId,
              writerGeneration: operation.writerGeneration,
            },
          }
        : workout;
    switch (operation.kind) {
      case 'logSet':
        return this.applyLogSet(
          transaction,
          effectiveWorkout,
          effectiveAttempt,
          operation,
          scope,
          payloadHash,
          serverReceivedAt,
          nextRevision
        );
      case 'skipSet':
        return this.applySkipSet(
          transaction,
          effectiveWorkout,
          effectiveAttempt,
          operation,
          scope,
          payloadHash,
          serverReceivedAt,
          nextRevision
        );
      case 'correctSet':
        return this.applyCorrectSet(
          transaction,
          effectiveWorkout,
          effectiveAttempt,
          operation,
          scope,
          payloadHash,
          serverReceivedAt,
          nextRevision
        );
      case 'unlogSet':
        return this.applyUnlogSet(
          transaction,
          effectiveWorkout,
          effectiveAttempt,
          operation,
          scope,
          payloadHash,
          serverReceivedAt,
          nextRevision
        );
      case 'addSet':
        return this.applyAddSet(
          transaction,
          effectiveWorkout,
          effectiveAttempt,
          operation,
          scope,
          payloadHash,
          serverReceivedAt,
          nextRevision
        );
      case 'removeSet':
        return this.applyRemoveSet(
          transaction,
          effectiveWorkout,
          effectiveAttempt,
          operation,
          scope,
          payloadHash,
          serverReceivedAt,
          nextRevision
        );
      case 'reorderExercises':
        return this.applyReorderExercises(
          transaction,
          effectiveWorkout,
          effectiveAttempt,
          operation,
          scope,
          payloadHash,
          serverReceivedAt,
          nextRevision
        );
      case 'complete':
        return this.applyComplete(
          transaction,
          effectiveWorkout,
          effectiveAttempt,
          operation,
          scope,
          payloadHash,
          serverReceivedAt,
          nextRevision
        );
      default:
        return this.conflictOutcome(
          operationId,
          'unsupported_operation',
          'Unsupported offline operation kind',
          currentRevision,
          currentAttemptId
        );
    }
  }

  private async applyLogSet(
    transaction: WorkoutOfflineTransaction,
    workout: Workout,
    attempt: StoredWorkoutOfflineAttempt,
    operation: LogSetOperation,
    scope: OfflineWorkoutScope,
    payloadHash: string,
    serverReceivedAt: string,
    nextRevision: number
  ): Promise<OfflineWorkoutOperationOutcome> {
    const set = await transaction.getSet(operation.payload.setId);
    const conflict = this.validateMutableSet(attempt, set, workout.id, operation.payload.setId);
    if (conflict !== null) {
      return this.conflictOutcome(
        operation.operationId,
        conflict.reason,
        conflict.message,
        attempt.revision,
        attempt.attemptId
      );
    }
    if (set === null) {
      return this.conflictOutcome(
        operation.operationId,
        'set_not_found',
        'Workout set was not found',
        attempt.revision,
        attempt.attemptId
      );
    }
    if (set.status === 'completed') {
      return this.conflictOutcome(
        operation.operationId,
        'set_already_logged',
        'Workout set already has recorded values',
        attempt.revision,
        attempt.attemptId
      );
    }
    if (set.status === 'skipped') {
      return this.conflictOutcome(
        operation.operationId,
        'set_skipped',
        'Skipped set must be unlogged before logging',
        attempt.revision,
        attempt.attemptId
      );
    }

    const receipt = this.buildReceipt(
      operation,
      scope,
      payloadHash,
      nextRevision,
      serverReceivedAt,
      'in_progress'
    );
    transaction.updateSet(set.id, {
      actual_reps: operation.payload.actualReps,
      actual_weight: operation.payload.actualWeight,
      status: 'completed',
    });
    transaction.updateWorkout(workout.id, {
      offline: this.nextOfflineState(workout, nextRevision),
    });
    this.persistAccepted(
      transaction,
      operation,
      scope,
      payloadHash,
      receipt,
      this.nextAttempt(attempt, operation, nextRevision, serverReceivedAt),
      serverReceivedAt
    );
    return this.acceptedOutcome(receipt);
  }

  private async applySkipSet(
    transaction: WorkoutOfflineTransaction,
    workout: Workout,
    attempt: StoredWorkoutOfflineAttempt,
    operation: SkipSetOperation,
    scope: OfflineWorkoutScope,
    payloadHash: string,
    serverReceivedAt: string,
    nextRevision: number
  ): Promise<OfflineWorkoutOperationOutcome> {
    const set = await transaction.getSet(operation.payload.setId);
    const conflict = this.validateMutableSet(attempt, set, workout.id, operation.payload.setId);
    if (conflict !== null || set === null) {
      return this.conflictOutcome(
        operation.operationId,
        conflict?.reason ?? 'set_not_found',
        conflict?.message ?? 'Workout set was not found',
        attempt.revision,
        attempt.attemptId
      );
    }
    if (set.status !== 'pending') {
      return this.conflictOutcome(
        operation.operationId,
        'set_not_pending',
        'Only a pending set can be skipped',
        attempt.revision,
        attempt.attemptId
      );
    }
    const receipt = this.buildReceipt(
      operation,
      scope,
      payloadHash,
      nextRevision,
      serverReceivedAt,
      'in_progress'
    );
    transaction.updateSet(set.id, {
      actual_reps: null,
      actual_weight: null,
      status: 'skipped',
    });
    transaction.updateWorkout(workout.id, {
      offline: this.nextOfflineState(workout, nextRevision),
    });
    this.persistAccepted(
      transaction,
      operation,
      scope,
      payloadHash,
      receipt,
      this.nextAttempt(attempt, operation, nextRevision, serverReceivedAt),
      serverReceivedAt
    );
    return this.acceptedOutcome(receipt);
  }

  private async applyCorrectSet(
    transaction: WorkoutOfflineTransaction,
    workout: Workout,
    attempt: StoredWorkoutOfflineAttempt,
    operation: CorrectSetOperation,
    scope: OfflineWorkoutScope,
    payloadHash: string,
    serverReceivedAt: string,
    nextRevision: number
  ): Promise<OfflineWorkoutOperationOutcome> {
    const set = await transaction.getSet(operation.payload.setId);
    const conflict = this.validateMutableSet(attempt, set, workout.id, operation.payload.setId);
    if (conflict !== null || set === null) {
      return this.conflictOutcome(
        operation.operationId,
        conflict?.reason ?? 'set_not_found',
        conflict?.message ?? 'Workout set was not found',
        attempt.revision,
        attempt.attemptId
      );
    }
    if (set.status !== 'completed') {
      return this.conflictOutcome(
        operation.operationId,
        'set_not_completed',
        'Only a completed set can be corrected',
        attempt.revision,
        attempt.attemptId
      );
    }
    const receipt = this.buildReceipt(
      operation,
      scope,
      payloadHash,
      nextRevision,
      serverReceivedAt,
      'in_progress'
    );
    transaction.updateSet(set.id, {
      actual_reps: operation.payload.actualReps,
      actual_weight: operation.payload.actualWeight,
    });
    transaction.updateWorkout(workout.id, {
      offline: this.nextOfflineState(workout, nextRevision),
    });
    this.persistAccepted(
      transaction,
      operation,
      scope,
      payloadHash,
      receipt,
      this.nextAttempt(attempt, operation, nextRevision, serverReceivedAt),
      serverReceivedAt
    );
    return this.acceptedOutcome(receipt);
  }

  private async applyUnlogSet(
    transaction: WorkoutOfflineTransaction,
    workout: Workout,
    attempt: StoredWorkoutOfflineAttempt,
    operation: UnlogSetOperation,
    scope: OfflineWorkoutScope,
    payloadHash: string,
    serverReceivedAt: string,
    nextRevision: number
  ): Promise<OfflineWorkoutOperationOutcome> {
    const set = await transaction.getSet(operation.payload.setId);
    const conflict = this.validateMutableSet(attempt, set, workout.id, operation.payload.setId);
    if (conflict !== null || set === null) {
      return this.conflictOutcome(
        operation.operationId,
        conflict?.reason ?? 'set_not_found',
        conflict?.message ?? 'Workout set was not found',
        attempt.revision,
        attempt.attemptId
      );
    }
    if (set.status !== 'completed') {
      return this.conflictOutcome(
        operation.operationId,
        'set_not_completed',
        'Only a completed set can be unlogged',
        attempt.revision,
        attempt.attemptId
      );
    }
    const receipt = this.buildReceipt(
      operation,
      scope,
      payloadHash,
      nextRevision,
      serverReceivedAt,
      'in_progress'
    );
    transaction.updateSet(set.id, {
      actual_reps: null,
      actual_weight: null,
      status: 'pending',
    });
    transaction.updateWorkout(workout.id, {
      offline: this.nextOfflineState(workout, nextRevision),
    });
    this.persistAccepted(
      transaction,
      operation,
      scope,
      payloadHash,
      receipt,
      this.nextAttempt(attempt, operation, nextRevision, serverReceivedAt),
      serverReceivedAt
    );
    return this.acceptedOutcome(receipt);
  }

  private async applyAddSet(
    transaction: WorkoutOfflineTransaction,
    workout: Workout,
    attempt: StoredWorkoutOfflineAttempt,
    operation: AddSetOperation,
    scope: OfflineWorkoutScope,
    payloadHash: string,
    serverReceivedAt: string,
    nextRevision: number
  ): Promise<OfflineWorkoutOperationOutcome> {
    const sets = await transaction.getSetsForWorkout(workout.id);
    const exercise = attempt.package.exercises.find(
      (candidate) => candidate.exerciseId === operation.payload.exerciseId
    );
    if (exercise === undefined) {
      return this.conflictOutcome(
        operation.operationId,
        'exercise_not_found',
        'Exercise is not part of the prepared package',
        attempt.revision,
        attempt.attemptId
      );
    }
    if (attempt.mappings[operation.payload.clientSetId] !== undefined) {
      return this.conflictOutcome(
        operation.operationId,
        'client_set_already_mapped',
        'Client set ID is already mapped to a server set',
        attempt.revision,
        attempt.attemptId
      );
    }

    const exerciseSets = sets.filter(
      (set) => set.exercise_id === operation.payload.exerciseId
    );
    const maxSetNumber = exerciseSets.reduce(
      (maximum, set) => Math.max(maximum, set.set_number),
      0
    );
    if (operation.payload.setNumber !== undefined) {
      const numberAlreadyUsed = exerciseSets.some(
        (set) => set.set_number === operation.payload.setNumber
      );
      if (operation.payload.setNumber <= maxSetNumber || numberAlreadyUsed) {
        return this.conflictOutcome(
          operation.operationId,
          'invalid_set_number',
          'Session-only set number must be unused and greater than existing sets',
          attempt.revision,
          attempt.attemptId
        );
      }
    }
    const setNumber = operation.payload.setNumber ?? maxSetNumber + 1;
    const setId = transaction.createSet({
      workout_id: workout.id,
      exercise_id: operation.payload.exerciseId,
      set_number: setNumber,
      target_reps: operation.payload.targetReps,
      target_weight: operation.payload.targetWeight,
      actual_reps: null,
      actual_weight: null,
      status: 'pending',
    });
    const mapping: OfflineWorkoutSetMapping = {
      clientSetId: operation.payload.clientSetId,
      setId,
      setNumber,
      exerciseId: operation.payload.exerciseId,
    };
    const receipt = this.buildReceipt(
      operation,
      scope,
      payloadHash,
      nextRevision,
      serverReceivedAt,
      'in_progress',
      { mapping }
    );
    const nextAttempt = this.nextAttempt(attempt, operation, nextRevision, serverReceivedAt, {
      mappings: { ...attempt.mappings, [mapping.clientSetId]: mapping },
    });
    transaction.updateWorkout(workout.id, {
      offline: this.nextOfflineState(workout, nextRevision),
    });
    this.persistAccepted(
      transaction,
      operation,
      scope,
      payloadHash,
      receipt,
      nextAttempt,
      serverReceivedAt
    );
    return this.acceptedOutcome(receipt);
  }

  private async applyRemoveSet(
    transaction: WorkoutOfflineTransaction,
    workout: Workout,
    attempt: StoredWorkoutOfflineAttempt,
    operation: RemoveSetOperation,
    scope: OfflineWorkoutScope,
    payloadHash: string,
    serverReceivedAt: string,
    nextRevision: number
  ): Promise<OfflineWorkoutOperationOutcome> {
    const set = await transaction.getSet(operation.payload.setId);
    if (attempt.removedSetIds.includes(operation.payload.setId)) {
      return this.conflictOutcome(
        operation.operationId,
        'set_already_removed',
        'Workout set was already removed from this attempt',
        attempt.revision,
        attempt.attemptId
      );
    }
    if (set === null || set.workout_id !== workout.id) {
      return this.conflictOutcome(
        operation.operationId,
        'set_not_found',
        'Workout set was not found',
        attempt.revision,
        attempt.attemptId
      );
    }
    if (set.status === 'completed') {
      return this.conflictOutcome(
        operation.operationId,
        'set_completed',
        'Performed sets cannot be removed',
        attempt.revision,
        attempt.attemptId
      );
    }
    if (set.status !== 'pending') {
      return this.conflictOutcome(
        operation.operationId,
        'set_not_pending',
        'Only an unused pending set can be removed',
        attempt.revision,
        attempt.attemptId
      );
    }

    const receipt = this.buildReceipt(
      operation,
      scope,
      payloadHash,
      nextRevision,
      serverReceivedAt,
      'in_progress',
      { removedSetId: set.id }
    );
    transaction.deleteSet(set.id);
    transaction.updateWorkout(workout.id, {
      offline: this.nextOfflineState(workout, nextRevision),
    });
    const nextAttempt = this.nextAttempt(attempt, operation, nextRevision, serverReceivedAt, {
      removedSetIds: [...attempt.removedSetIds, set.id],
    });
    this.persistAccepted(
      transaction,
      operation,
      scope,
      payloadHash,
      receipt,
      nextAttempt,
      serverReceivedAt
    );
    return this.acceptedOutcome(receipt);
  }

  private async applyReorderExercises(
    transaction: WorkoutOfflineTransaction,
    workout: Workout,
    attempt: StoredWorkoutOfflineAttempt,
    operation: ReorderExercisesOperation,
    scope: OfflineWorkoutScope,
    payloadHash: string,
    serverReceivedAt: string,
    nextRevision: number
  ): Promise<OfflineWorkoutOperationOutcome> {
    const expected = attempt.package.exercises.map((exercise) => exercise.exerciseId);
    const requested = operation.payload.exerciseOrder;
    const requestedSet = new Set(requested);
    const validOrder =
      requested.length === expected.length &&
      requestedSet.size === requested.length &&
      requested.every((exerciseId) => expected.includes(exerciseId));
    if (!validOrder) {
      return this.conflictOutcome(
        operation.operationId,
        'exercise_order_mismatch',
        'Exercise order must contain each prepared exercise exactly once',
        attempt.revision,
        attempt.attemptId
      );
    }

    const receipt = this.buildReceipt(
      operation,
      scope,
      payloadHash,
      nextRevision,
      serverReceivedAt,
      'in_progress'
    );
    const nextAttempt = this.nextAttempt(attempt, operation, nextRevision, serverReceivedAt, {
      exerciseOrder: requested,
    });
    transaction.updateWorkout(workout.id, {
      offline: this.nextOfflineState(workout, nextRevision, { exerciseOrder: requested }),
    });
    this.persistAccepted(
      transaction,
      operation,
      scope,
      payloadHash,
      receipt,
      nextAttempt,
      serverReceivedAt
    );
    return this.acceptedOutcome(receipt);
  }

  private async applyComplete(
    transaction: WorkoutOfflineTransaction,
    workout: Workout,
    attempt: StoredWorkoutOfflineAttempt,
    operation: CompleteOperation,
    scope: OfflineWorkoutScope,
    payloadHash: string,
    serverReceivedAt: string,
    nextRevision: number
  ): Promise<OfflineWorkoutOperationOutcome> {
    const sets = await transaction.getSetsForWorkout(workout.id);
    const remainingPendingSetIds = sets
      .filter((set) => set.status === 'pending')
      .map((set) => set.id);
    if (
      operation.payload.confirmedRemainingSets !== true &&
      remainingPendingSetIds.length > 0
    ) {
      return this.conflictOutcome(
        operation.operationId,
        'remaining_sets_not_confirmed',
        'Remaining pending sets require explicit confirmation before completion',
        attempt.revision,
        attempt.attemptId
      );
    }
    if (Date.parse(operation.payload.completedAt) < Date.parse(attempt.startedAt)) {
      return this.conflictOutcome(
        operation.operationId,
        'invalid_completion_time',
        'Completion timestamp cannot precede the original start timestamp',
        attempt.revision,
        attempt.attemptId
      );
    }

    const effectRecords: StoredWorkoutOfflineEffect[] = [];
    for (const kind of COMPLETION_EFFECT_KINDS) {
      const effectId = `${workout.id}:${kind}`;
      const existing = await transaction.getEffect(effectId);
      if (existing !== null) {
        return this.conflictOutcome(
          operation.operationId,
          'completion_effect_exists',
          'Completion side effect already exists for this workout',
          attempt.revision,
          attempt.attemptId
        );
      }
      effectRecords.push({
        effectId,
        workoutId: workout.id,
        attemptId: attempt.attemptId,
        operationId: operation.operationId,
        kind,
        status: 'applied',
        appliedAt: serverReceivedAt,
      });
    }

    const effects: OfflineWorkoutEffect[] = effectRecords.map((effect) => ({
      effectId: effect.effectId,
      kind: effect.kind,
      status: effect.status,
    }));
    const receipt = this.buildReceipt(
      operation,
      scope,
      payloadHash,
      nextRevision,
      serverReceivedAt,
      'completed',
      {
        effects,
        remainingPendingSetIds,
        completedAt: operation.payload.completedAt,
        acceptedOperationIds: [...attempt.acceptedOperationIds, operation.operationId],
      }
    );
    const nextAttempt = this.nextAttempt(attempt, operation, nextRevision, serverReceivedAt, {
      status: 'completed',
      completedAt: operation.payload.completedAt,
      completedOperationId: operation.operationId,
      effectIds: effectRecords.map((effect) => effect.effectId),
    });
    const offline = this.nextOfflineState(workout, nextRevision, {
      status: 'completed',
      completedAt: operation.payload.completedAt,
    });
    transaction.updateWorkout(workout.id, {
      status: 'completed',
      completed_at: operation.payload.completedAt,
      offline,
    });
    for (const effect of effectRecords) {
      transaction.setEffect(effect);
    }
    this.persistAccepted(
      transaction,
      operation,
      scope,
      payloadHash,
      receipt,
      nextAttempt,
      serverReceivedAt
    );
    return this.acceptedOutcome(receipt);
  }

  private validatePackageAgainstWorkout(
    pkg: OfflineWorkoutPackage,
    workout: Workout,
    sets: WorkoutSet[]
  ): { reason: string; message: string } | null {
    if (pkg.status !== 'pending') {
      return {
        reason: 'package_status_conflict',
        message: 'Offline package is not a pending start package',
      };
    }
    if (
      pkg.workoutId !== workout.id ||
      pkg.scheduledDate !== workout.scheduled_date ||
      pkg.mesocycleId !== workout.mesocycle_id ||
      pkg.planDayId !== workout.plan_day_id ||
      pkg.weekNumber !== workout.week_number ||
      (pkg.durationWeeks ?? null) !== (workout.duration_weeks ?? null)
    ) {
      return {
        reason: 'package_identity_mismatch',
        message: 'Workout identity changed since the package was prepared',
      };
    }

    for (const set of sets) {
      if (
        set.workout_id !== workout.id ||
        set.status !== 'pending' ||
        set.actual_reps !== null ||
        set.actual_weight !== null
      ) {
        return {
          reason: 'workout_modified',
          message: 'Workout sets changed since the package was prepared',
        };
      }
    }
    for (const exercise of pkg.exercises) {
      for (const set of exercise.sets) {
        if (
          set.status !== 'pending' ||
          (set.actualReps ?? null) !== null ||
          (set.actualWeight ?? null) !== null
        ) {
          return {
            reason: 'package_not_startable',
            message: 'Prepared package contains non-pending set state',
          };
        }
      }
    }

    const current = currentSetIdsByExercise(sets);
    const prepared = new Map<string, string[]>();
    for (const exercise of pkg.exercises) {
      prepared.set(
        exercise.exerciseId,
        sortedStrings(exercise.sets.map((set) => set.setId))
      );
    }
    if (current.size !== prepared.size) {
      return {
        reason: 'package_identity_mismatch',
        message: 'Workout exercise or set identities changed since preparation',
      };
    }
    for (const [exerciseId, setIds] of prepared) {
      const currentIds = current.get(exerciseId);
      if (
        currentIds === undefined ||
        currentIds.length !== setIds.length ||
        currentIds.some((setId, index) => setId !== setIds[index])
      ) {
        return {
          reason: 'package_identity_mismatch',
          message: 'Workout exercise or set identities changed since preparation',
        };
      }
    }
    return null;
  }

  private assertPackageIntegrity(pkg: OfflineWorkoutPackage): void {
    if (pkg.sourceRevision !== computeSourceRevision(pkg) || pkg.packageId !== computePackageId(pkg)) {
      throw new ValidationError('Offline package integrity check failed');
    }
    const exerciseIds = new Set<string>();
    const setIds = new Set<string>();
    const exerciseOrders = new Set<number>();
    for (const exercise of pkg.exercises) {
      if (exerciseIds.has(exercise.exerciseId)) {
        throw new ValidationError('Offline package contains duplicate exercise identities');
      }
      if (exerciseOrders.has(exercise.order)) {
        throw new ValidationError('Offline package contains duplicate exercise order values');
      }
      exerciseIds.add(exercise.exerciseId);
      exerciseOrders.add(exercise.order);
      const setNumbers = new Set<number>();
      for (const set of exercise.sets) {
        if (setIds.has(set.setId)) {
          throw new ValidationError('Offline package contains duplicate set identities');
        }
        if (setNumbers.has(set.setNumber)) {
          throw new ValidationError('Offline package contains duplicate set numbers');
        }
        setIds.add(set.setId);
        setNumbers.add(set.setNumber);
      }
    }
  }

  private validateMutableSet(
    attempt: StoredWorkoutOfflineAttempt,
    set: WorkoutSet | null,
    workoutId: string,
    setId: string
  ): { reason: string; message: string } | null {
    if (attempt.removedSetIds.includes(setId)) {
      return { reason: 'set_removed', message: 'Workout set was removed from this attempt' };
    }
    if (set === null || set.workout_id !== workoutId) {
      return { reason: 'set_not_found', message: 'Workout set was not found' };
    }
    return null;
  }

  private buildReceipt(
    operation: OfflineWorkoutOperation,
    scope: OfflineWorkoutScope,
    payloadHash: string,
    revision: number,
    serverReceivedAt: string,
    workoutStatus: OfflineWorkoutReceipt['workoutStatus'],
    extras: ReceiptExtras = {}
  ): OfflineWorkoutReceipt {
    return offlineWorkoutReceiptSchema.parse({
      protocolVersion: OFFLINE_WORKOUT_PROTOCOL_VERSION,
      operationId: operation.operationId,
      workoutId: operation.workoutId,
      attemptId: operation.attemptId,
      kind: operation.kind,
      status: 'accepted',
      revision,
      serverReceivedAt,
      writerId: operation.writerId,
      writerGeneration: operation.writerGeneration,
      scope,
      payloadHash,
      workoutStatus,
      ...extras,
    });
  }

  private nextAttempt(
    attempt: StoredWorkoutOfflineAttempt,
    operation: OfflineWorkoutOperation,
    revision: number,
    serverReceivedAt: string,
    changes: AttemptChanges = {}
  ): StoredWorkoutOfflineAttempt {
    return {
      ...attempt,
      revision,
      lastLocalSequence: operation.localSequence,
      acceptedOperationIds: [...attempt.acceptedOperationIds, operation.operationId],
      updatedAt: serverReceivedAt,
      ...changes,
    };
  }

  private nextOfflineState(
    workout: Workout,
    revision: number,
    changes: Partial<WorkoutOfflineState> = {}
  ): WorkoutOfflineState {
    if (workout.offline === undefined) {
      throw new Error('Workout offline state is unavailable');
    }
    return {
      ...workout.offline,
      revision,
      ...changes,
    };
  }

  private persistAccepted(
    transaction: WorkoutOfflineTransaction,
    operation: OfflineWorkoutOperation,
    scope: OfflineWorkoutScope,
    payloadHash: string,
    receipt: OfflineWorkoutReceipt,
    attempt: StoredWorkoutOfflineAttempt,
    serverReceivedAt: string
  ): void {
    const record: StoredWorkoutOfflineOperation = {
      operationId: operation.operationId,
      workoutId: operation.workoutId,
      attemptId: operation.attemptId,
      kind: operation.kind,
      scope,
      writerId: operation.writerId,
      writerGeneration: operation.writerGeneration,
      localSequence: operation.localSequence,
      expectedRevision: operation.expectedRevision,
      causalParentIds: operation.causalParentIds ?? [],
      occurredAt: operation.occurredAt ?? null,
      payloadHash,
      receipt,
      committedAt: serverReceivedAt,
    };
    transaction.setAttempt(attempt);
    transaction.setOperation(record);
  }

  private acceptedOutcome(receipt: OfflineWorkoutReceipt): OfflineWorkoutOperationOutcome {
    return {
      result: {
        operationId: receipt.operationId,
        status: 'accepted',
        receipt,
      },
      serverRevision: receipt.revision,
      attemptId: receipt.attemptId,
    };
  }

  private conflictOutcome(
    operationId: string,
    reason: string,
    message: string,
    serverRevision: number,
    attemptId: string | null
  ): OfflineWorkoutOperationOutcome {
    return {
      result: {
        operationId,
        status: 'conflict',
        error: {
          code: conflictCodeForReason(reason),
          message,
          reason,
        },
      },
      serverRevision,
      attemptId,
    };
  }

  private pendingDependencyOutcome(
    operationId: string,
    reason: string,
    message: string,
    serverRevision: number,
    attemptId: string | null
  ): OfflineWorkoutOperationOutcome {
    return {
      result: {
        operationId,
        status: 'pending_dependency',
        error: {
          code: conflictCodeForReason(reason),
          message,
          reason,
        },
      },
      serverRevision,
      attemptId,
    };
  }
}
