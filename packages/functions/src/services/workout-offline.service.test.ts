import { describe, expect, it, vi } from 'vitest';
import type { Firestore } from 'firebase-admin/firestore';
import {
  type OfflineWorkoutOperation,
  type OfflineWorkoutPackage,
  type OfflineWorkoutScopeInput,
  type StoredWorkoutOfflineAttempt,
  type StoredWorkoutOfflineEffect,
  type StoredWorkoutOfflineOperation,
  type Workout,
  type WorkoutOfflineRepositoryPort,
  type WorkoutOfflineTransaction,
  type WorkoutSet,
  type WorkoutWithExercises,
} from '../shared.js';
import { ConflictError, NotFoundError } from '../types/errors.js';
import { runWithEnvironment } from '../runtime/environment-context.js';
import { WorkoutOfflineService } from './workout-offline.service.js';

const WORKOUT_ID = 'workout-1';
const EXERCISE_ID = 'exercise-1';
const SET_ID = 'set-1';
const ATTEMPT_ID = 'attempt-1';
const INSTALLATION_ID = 'installation-1';
const PAIRING_ID = 'pairing-1';

interface StoreSnapshot {
  operations: Map<string, StoredWorkoutOfflineOperation>;
  attempts: Map<string, StoredWorkoutOfflineAttempt>;
  workouts: Map<string, Workout>;
  sets: Map<string, WorkoutSet>;
  effects: Map<string, StoredWorkoutOfflineEffect>;
  setCounter: number;
}

class FakeOfflineStore implements WorkoutOfflineRepositoryPort {
  operations = new Map<string, StoredWorkoutOfflineOperation>();
  attempts = new Map<string, StoredWorkoutOfflineAttempt>();
  workouts = new Map<string, Workout>();
  sets = new Map<string, WorkoutSet>();
  effects = new Map<string, StoredWorkoutOfflineEffect>();
  setCounter = 0;
  attemptReads = 0;
  pause: { revision: number; planningDate: string } | null = null;

  seedWorkout(workout: Workout): void {
    this.workouts.set(workout.id, structuredClone(workout));
  }

  seedSet(set: WorkoutSet): void {
    this.sets.set(set.id, structuredClone(set));
  }

  async getOperation(operationId: string): Promise<StoredWorkoutOfflineOperation | null> {
    const operation = this.operations.get(operationId);
    return operation === undefined ? null : structuredClone(operation);
  }

  async runTransaction<T>(
    callback: (transaction: WorkoutOfflineTransaction) => Promise<T>
  ): Promise<T> {
    const snapshot = this.snapshot();
    try {
      return await callback(this.createTransaction());
    } catch (error) {
      this.restore(snapshot);
      throw error;
    }
  }

  private snapshot(): StoreSnapshot {
    return {
      operations: this.cloneMap(this.operations),
      attempts: this.cloneMap(this.attempts),
      workouts: this.cloneMap(this.workouts),
      sets: this.cloneMap(this.sets),
      effects: this.cloneMap(this.effects),
      setCounter: this.setCounter,
    };
  }

  private restore(snapshot: StoreSnapshot): void {
    this.operations = snapshot.operations;
    this.attempts = snapshot.attempts;
    this.workouts = snapshot.workouts;
    this.sets = snapshot.sets;
    this.effects = snapshot.effects;
    this.setCounter = snapshot.setCounter;
  }

  private cloneMap<T>(source: Map<string, T>): Map<string, T> {
    return new Map(
      [...source.entries()].map(([key, value]): [string, T] => [key, structuredClone(value)])
    );
  }

  private createTransaction(): WorkoutOfflineTransaction {
    return {
      getTrainingPause: async () => this.pause,
      getOperationAndWorkout: async (operationId, workoutId) => {
        const operation = this.operations.get(operationId);
        const workout = this.workouts.get(workoutId);
        return {
          operation: operation === undefined ? null : structuredClone(operation),
          workout: workout === undefined ? null : structuredClone(workout),
        };
      },
      getAttempt: async (attemptId: string): Promise<StoredWorkoutOfflineAttempt | null> => {
        this.attemptReads++;
        const attempt = this.attempts.get(attemptId);
        return attempt === undefined ? null : structuredClone(attempt);
      },
      getSet: async (setId: string): Promise<WorkoutSet | null> => {
        const set = this.sets.get(setId);
        return set === undefined ? null : structuredClone(set);
      },
      getSetsForWorkout: async (workoutId: string): Promise<WorkoutSet[]> => {
        return [...this.sets.values()]
          .filter((set) => set.workout_id === workoutId)
          .sort((left, right) => left.set_number - right.set_number)
          .map((set) => structuredClone(set));
      },
      getEffect: async (effectId: string): Promise<StoredWorkoutOfflineEffect | null> => {
        const effect = this.effects.get(effectId);
        return effect === undefined ? null : structuredClone(effect);
      },
      createSet: (data: Omit<WorkoutSet, 'id'>): string => {
        this.setCounter += 1;
        const id = `set-extra-${this.setCounter}`;
        this.sets.set(id, { ...structuredClone(data), id });
        return id;
      },
      setOperation: (record: StoredWorkoutOfflineOperation): void => {
        this.operations.set(record.operationId, structuredClone(record));
      },
      setAttempt: (record: StoredWorkoutOfflineAttempt): void => {
        this.attempts.set(record.attemptId, structuredClone(record));
      },
      updateWorkout: (workoutId: string, data: Record<string, unknown>): void => {
        const existing = this.workouts.get(workoutId);
        if (existing === undefined) return;
        this.workouts.set(workoutId, {
          ...existing,
          ...structuredClone(data),
        } as Workout);
      },
      updateSet: (setId: string, data: Record<string, unknown>): void => {
        const existing = this.sets.get(setId);
        if (existing === undefined) return;
        this.sets.set(setId, {
          ...existing,
          ...structuredClone(data),
        } as WorkoutSet);
      },
      deleteSet: (setId: string): void => {
        this.sets.delete(setId);
      },
      setEffect: (record: StoredWorkoutOfflineEffect): void => {
        this.effects.set(record.effectId, structuredClone(record));
      },
    };
  }
}

function createWorkoutWithExercises(
  overrides: Partial<WorkoutWithExercises> = {}
): WorkoutWithExercises {
  return {
    id: WORKOUT_ID,
    mesocycle_id: 'meso-1',
    plan_day_id: 'plan-day-1',
    week_number: 1,
    scheduled_date: '2026-12-29',
    status: 'pending' as const,
    started_at: null,
    completed_at: null,
    duration_weeks: 7,
    plan_day_name: 'Upper A',
    exercises: [
      {
        exercise_id: EXERCISE_ID,
        exercise_name: 'Bench Press',
        rest_seconds: 90,
        total_sets: 1,
        completed_sets: 0,
        warmup_sets: [
          { warmup_number: 1, target_weight: 40, target_reps: 10 },
        ],
        sets: [
          {
            id: SET_ID,
            workout_id: WORKOUT_ID,
            exercise_id: EXERCISE_ID,
            set_number: 1,
            target_reps: 10,
            target_weight: 100,
            actual_reps: null,
            actual_weight: null,
            status: 'pending' as const,
          },
        ],
      },
    ],
    ...overrides,
  };
}

function workoutRecord(overrides: Partial<Workout> = {}): Workout {
  const prepared = createWorkoutWithExercises();
  return {
    id: prepared.id,
    mesocycle_id: prepared.mesocycle_id,
    plan_day_id: prepared.plan_day_id,
    week_number: prepared.week_number,
    scheduled_date: prepared.scheduled_date,
    status: prepared.status,
    started_at: prepared.started_at,
    completed_at: prepared.completed_at,
    duration_weeks: prepared.duration_weeks,
    ...overrides,
  };
}

function workoutSetRecord(overrides: Partial<WorkoutSet> = {}): WorkoutSet {
  return {
    id: SET_ID,
    workout_id: WORKOUT_ID,
    exercise_id: EXERCISE_ID,
    set_number: 1,
    target_reps: 10,
    target_weight: 100,
    actual_reps: null,
    actual_weight: null,
    status: 'pending' as const,
    ...overrides,
  };
}

function makeOperation(
  kind: OfflineWorkoutOperation['kind'],
  payload: Record<string, unknown>,
  overrides: Partial<{
    operationId: string;
    attemptId: string;
    localSequence: number;
    expectedRevision: number;
    writerId: string;
    writerGeneration: number;
    scope: OfflineWorkoutScopeInput;
    causalParentIds: string[];
    workoutId: string;
  }> = {}
): OfflineWorkoutOperation {
  return {
    protocolVersion: 1,
    operationId: overrides.operationId ?? `operation-${kind}`,
    workoutId: overrides.workoutId ?? WORKOUT_ID,
    attemptId: overrides.attemptId ?? ATTEMPT_ID,
    scope: overrides.scope ?? {
      installationId: INSTALLATION_ID,
      environment: 'dev',
      pairingId: PAIRING_ID,
    },
    writerId: overrides.writerId ?? 'phone-1',
    writerGeneration: overrides.writerGeneration ?? 1,
    localSequence: overrides.localSequence ?? 1,
    expectedRevision: overrides.expectedRevision ?? 0,
    ...(overrides.causalParentIds === undefined
      ? {}
      : { causalParentIds: overrides.causalParentIds }),
    kind,
    payload,
  } as OfflineWorkoutOperation;
}

function startOperation(
  pkg: OfflineWorkoutPackage,
  overrides: Partial<{
    operationId: string;
    localSequence: number;
    expectedRevision: number;
    scope: OfflineWorkoutScopeInput;
  }> = {}
): OfflineWorkoutOperation {
  return makeOperation(
    'start',
    { package: pkg, startedAt: '2026-12-29T12:05:00.000Z' },
    {
      operationId: overrides.operationId ?? 'operation-start',
      localSequence: overrides.localSequence ?? 1,
      expectedRevision: overrides.expectedRevision ?? 0,
      ...(overrides.scope === undefined ? {} : { scope: overrides.scope }),
    }
  );
}

function logOperation(
  overrides: Partial<{
    operationId: string;
    localSequence: number;
    expectedRevision: number;
    actualReps: number;
    actualWeight: number;
    writerId: string;
    writerGeneration: number;
    scope: OfflineWorkoutScopeInput;
  }> = {}
): OfflineWorkoutOperation {
  return makeOperation(
    'logSet',
    {
      setId: SET_ID,
      actualReps: overrides.actualReps ?? 10,
      actualWeight: overrides.actualWeight ?? 102.5,
    },
    {
      operationId: overrides.operationId ?? 'operation-log',
      localSequence: overrides.localSequence ?? 2,
      expectedRevision: overrides.expectedRevision ?? 1,
      ...(overrides.writerGeneration === undefined
        ? {}
        : { writerGeneration: overrides.writerGeneration }),
      ...(overrides.writerId === undefined ? {} : { writerId: overrides.writerId }),
      ...(overrides.scope === undefined ? {} : { scope: overrides.scope }),
    }
  );
}

function completeOperation(
  overrides: Partial<{
    operationId: string;
    localSequence: number;
    expectedRevision: number;
    confirmedRemainingSets: boolean;
  }> = {}
): OfflineWorkoutOperation {
  return makeOperation(
    'complete',
    {
      completedAt: '2026-12-29T12:45:00.000Z',
      ...(overrides.confirmedRemainingSets === undefined
        ? {}
        : { confirmedRemainingSets: overrides.confirmedRemainingSets }),
    },
    {
      operationId: overrides.operationId ?? 'operation-complete',
      localSequence: overrides.localSequence ?? 3,
      expectedRevision: overrides.expectedRevision ?? 2,
    }
  );
}

async function expectConflict(
  promise: Promise<unknown>,
  reason: string
): Promise<ConflictError> {
  try {
    await promise;
  } catch (error) {
    expect(error).toBeInstanceOf(ConflictError);
    const conflict = error as ConflictError;
    expect(conflict.statusCode).toBe(409);
    const details = conflict.details as {
      results?: Array<{ error?: { reason?: string } }>;
      reason?: string;
    } | undefined;
    const actualReason = details?.results?.find((result) => result.error !== undefined)?.error?.reason
      ?? details?.reason;
    expect(actualReason).toBe(reason);
    return conflict;
  }
  throw new Error(`Expected conflict with reason ${reason}`);
}

function createHarness(workout: WorkoutWithExercises = createWorkoutWithExercises()) {
  const store = new FakeOfflineStore();
  store.seedWorkout(workoutRecord({
    id: workout.id,
    status: workout.status,
    started_at: workout.started_at,
    completed_at: workout.completed_at,
  }));
  for (const exercise of workout.exercises) {
    for (const set of exercise.sets) {
      store.seedSet(set);
    }
  }
  const getById = vi.fn(async (_id: string): Promise<WorkoutWithExercises | null> => workout);
  const service = new WorkoutOfflineService({} as Firestore, {
    repository: store,
    workoutService: { getById },
  });
  return { store, service, getById };
}

async function prepare(
  service: WorkoutOfflineService
): Promise<OfflineWorkoutPackage> {
  return service.prepare(WORKOUT_ID, { timeZone: 'America/New_York' });
}

describe('WorkoutOfflineService', () => {
  it('prepares an immutable package without writing workout state', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service, getById } = createHarness();
      const pkg = await prepare(service);

      expect(getById).toHaveBeenCalledWith(WORKOUT_ID);
      expect(pkg.workoutId).toBe(WORKOUT_ID);
      expect(pkg.revision).toBe(0);
      expect(pkg.exercises[0]?.sets[0]?.setId).toBe(SET_ID);
      expect(pkg.exercises[0]?.warmupSets[0]?.targetWeight).toBe(40);
      expect(pkg.packageId).not.toBe(pkg.sourceRevision);
      expect(store.workouts.get(WORKOUT_ID)?.status).toBe('pending');
      expect(store.sets.get(SET_ID)?.actual_reps).toBeNull();
      expect(store.operations.size).toBe(0);
      expect(store.attempts.size).toBe(0);
      expect(store.effects.size).toBe(0);
    });
  });

  it('rejects preparation for completed workouts and incomplete set snapshots', async () => {
    await runWithEnvironment('dev', async () => {
      const completedHarness = createHarness(
        createWorkoutWithExercises({ status: 'completed', completed_at: '2026-12-29T13:00:00.000Z' })
      );
      const incompleteHarness = createHarness(
        createWorkoutWithExercises({
          exercises: [
            {
              exercise_id: EXERCISE_ID,
              exercise_name: 'Bench Press',
              rest_seconds: 90,
              total_sets: 0,
              completed_sets: 0,
              warmup_sets: [],
              sets: [],
            },
          ],
        })
      );

      await expectConflict(prepare(completedHarness.service), 'workout_not_preparable');
      await expectConflict(prepare(incompleteHarness.service), 'incomplete_workout');
    });
  });

  it('requires explicit vacation consent and never starts a future paused workout', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service } = createHarness();
      const pkg = await prepare(service);
      store.pause = { revision: 5, planningDate: '2026-12-28' };
      const start = startOperation(pkg);
      if (start.kind !== 'start') throw new Error('Expected start fixture');
      const confirmed = { ...start, payload: { ...start.payload, confirmedVacationRevision: 5 } };
      await expectConflict(service.executeOperations(WORKOUT_ID, [confirmed]), 'stale_revision');
      store.pause.planningDate = '2026-12-29';
      await expectConflict(service.executeOperations(WORKOUT_ID, [start]), 'stale_revision');
      expect(store.workouts.get(WORKOUT_ID)?.status).toBe('pending');
      const result = await service.executeOperations(WORKOUT_ID, [confirmed]);
      expect(result.results[0]?.status).toBe('accepted');
    });
  });

  it('reconciles start, log, and complete once with durable effects and original timestamps', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service } = createHarness();
      const pkg = await prepare(service);

      const startResponse = await service.executeOperations(WORKOUT_ID, [startOperation(pkg)]);
      expect(startResponse.results[0]?.status).toBe('accepted');
      expect(startResponse.results[0]?.receipt?.revision).toBe(1);
      expect(store.workouts.get(WORKOUT_ID)?.status).toBe('in_progress');
      expect(store.workouts.get(WORKOUT_ID)?.started_at).toBe('2026-12-29T12:05:00.000Z');
      expect(store.attempts.get(ATTEMPT_ID)?.packageId).toBe(pkg.packageId);

      const logResponse = await service.executeOperations(WORKOUT_ID, [logOperation()]);
      expect(logResponse.results[0]?.receipt?.revision).toBe(2);
      expect(store.sets.get(SET_ID)?.status).toBe('completed');
      expect(store.sets.get(SET_ID)?.actual_reps).toBe(10);
      expect(store.sets.get(SET_ID)?.actual_weight).toBe(102.5);

      const completeResponse = await service.executeOperations(WORKOUT_ID, [completeOperation()]);
      const receipt = completeResponse.results[0]?.receipt;
      expect(completeResponse.results[0]?.status).toBe('accepted');
      expect(receipt?.revision).toBe(3);
      expect(receipt?.effects).toHaveLength(4);
      expect(receipt?.completedAt).toBe('2026-12-29T12:45:00.000Z');
      expect(store.workouts.get(WORKOUT_ID)?.status).toBe('completed');
      expect(store.workouts.get(WORKOUT_ID)?.completed_at).toBe('2026-12-29T12:45:00.000Z');
      expect(store.workouts.get(WORKOUT_ID)?.offline?.status).toBe('completed');
      expect(store.effects.size).toBe(4);
    });
  });

  it('returns exact prior receipts for identical replay and rejects changed payloads', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service } = createHarness();
      const pkg = await prepare(service);
      await service.executeOperations(WORKOUT_ID, [startOperation(pkg)]);
      const firstLog = await service.executeOperations(WORKOUT_ID, [logOperation()]);
      const firstReceipt = firstLog.results[0]?.receipt;

      const replay = await service.executeOperations(WORKOUT_ID, [logOperation()]);
      expect(replay.results[0]?.status).toBe('replayed');
      expect(replay.results[0]?.receipt).toEqual(firstReceipt);
      expect(store.operations.size).toBe(2);
      expect(store.sets.get(SET_ID)?.actual_reps).toBe(10);

      await service.executeOperations(WORKOUT_ID, [completeOperation()]);
      const startReplay = await service.executeOperations(WORKOUT_ID, [startOperation(pkg)]);
      expect(startReplay.results[0]?.status).toBe('replayed');
      expect(startReplay.results[0]?.receipt?.revision).toBe(1);
      expect(store.effects.size).toBe(4);

      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          logOperation({ operationId: 'operation-log', actualReps: 11 }),
        ]),
        'payload_mismatch'
      );
      expect(store.sets.get(SET_ID)?.actual_reps).toBe(10);
    });
  });

  it('rejects a missing workout before locking an attempt for a new operation', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service } = createHarness();
      store.workouts.clear();
      await expect(service.executeOperations(WORKOUT_ID, [logOperation()])).rejects.toBeInstanceOf(NotFoundError);
      expect(store.attemptReads).toBe(0);
      expect(store.operations.size).toBe(0);
    });
  });

  it('checks replay and conflict before rejecting a missing workout', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service } = createHarness();
      const start = startOperation(await prepare(service));
      const first = await service.executeOperations(WORKOUT_ID, [start, logOperation()]);
      store.workouts.clear();

      const replay = await service.executeOperations(WORKOUT_ID, [start]);
      expect(replay.results[0]).toMatchObject({ status: 'replayed', receipt: first.results[0]?.receipt });
      expect(replay.serverRevision).toBe(2);
      await expectConflict(
        service.executeOperations(WORKOUT_ID, [logOperation({ actualReps: 11 })]),
        'payload_mismatch'
      );
      expect(store.operations.size).toBe(2);
    });
  });

  it('fences stale revisions, sequence gaps, writer generations, and scope changes', async () => {
    await runWithEnvironment('dev', async () => {
      const { service } = createHarness();
      const pkg = await prepare(service);
      await service.executeOperations(WORKOUT_ID, [startOperation(pkg)]);

      await expectConflict(
        service.executeOperations(WORKOUT_ID, [logOperation({ expectedRevision: 0 })]),
        'stale_revision'
      );
      await expectConflict(
        service.executeOperations(WORKOUT_ID, [logOperation({ localSequence: 4 })]),
        'sequence_gap'
      );
      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          logOperation({ writerId: 'other-phone', writerGeneration: 1 }),
        ]),
        'stale_generation'
      );
      const handoff = await service.executeOperations(WORKOUT_ID, [
        logOperation({
          operationId: 'operation-handoff-log',
          writerId: 'watch-1',
          writerGeneration: 2,
        }),
      ]);
      expect(handoff.results[0]?.status).toBe('accepted');
      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          logOperation({
            operationId: 'operation-old-writer-log',
            localSequence: 3,
            expectedRevision: 2,
            writerId: 'phone-1',
            writerGeneration: 1,
          }),
        ]),
        'stale_generation'
      );
      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          logOperation({
            scope: {
              installationId: INSTALLATION_ID,
              environment: 'dev',
              pairingId: 'other-pairing',
            },
          }),
        ]),
        'scope_mismatch'
      );
      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          logOperation({
            scope: {
              installationId: INSTALLATION_ID,
              environment: 'prod',
              pairingId: PAIRING_ID,
            },
          }),
        ]),
        'scope_mismatch'
      );
    });
  });

  it('requires start before mutations and rejects a second start operation', async () => {
    await runWithEnvironment('dev', async () => {
      const { service } = createHarness();
      const pkg = await prepare(service);

      await expectConflict(
        service.executeOperations(WORKOUT_ID, [logOperation({ expectedRevision: 0 })]),
        'missing_start'
      );
      await service.executeOperations(WORKOUT_ID, [startOperation(pkg)]);
      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          startOperation(pkg, {
            operationId: 'operation-start-2',
            localSequence: 2,
            expectedRevision: 1,
          }),
        ]),
        'attempt_already_started'
      );
    });
  });

  it('accepts a stale package only when stable workout identities still match', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service } = createHarness();
      const pkg = await prepare(service);
      store.seedSet(workoutSetRecord({ target_weight: 110 }));

      const accepted = await service.executeOperations(WORKOUT_ID, [startOperation(pkg)]);
      expect(accepted.results[0]?.status).toBe('accepted');
      expect(store.sets.get(SET_ID)?.target_weight).toBe(100);

      const changedIdentityStore = new FakeOfflineStore();
      changedIdentityStore.seedWorkout(workoutRecord());
      changedIdentityStore.seedSet(workoutSetRecord({ id: 'set-2' }));
      const changedIdentityService = new WorkoutOfflineService({} as Firestore, {
        repository: changedIdentityStore,
        workoutService: { getById: vi.fn(async () => createWorkoutWithExercises()) },
      });
      await expectConflict(
        changedIdentityService.executeOperations(WORKOUT_ID, [startOperation(pkg)]),
        'package_identity_mismatch'
      );

      const legacyHarness = createHarness(
        createWorkoutWithExercises({ status: 'in_progress', started_at: '2026-12-29T11:00:00.000Z' })
      );
      await expectConflict(
        legacyHarness.service.executeOperations(WORKOUT_ID, [startOperation(pkg)]),
        'workout_not_pending'
      );
    });
  });

  it('maps session-only extra sets once and tombstones only unused pending sets', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service } = createHarness();
      const pkg = await prepare(service);
      await service.executeOperations(WORKOUT_ID, [startOperation(pkg)]);

      const add = makeOperation(
        'addSet',
        {
          clientSetId: 'client-set-1',
          exerciseId: EXERCISE_ID,
          targetReps: 10,
          targetWeight: 100,
        },
        { operationId: 'operation-add', localSequence: 2, expectedRevision: 1 }
      );
      const added = await service.executeOperations(WORKOUT_ID, [add]);
      const mapping = added.results[0]?.receipt?.mapping;
      expect(mapping?.setId).toBe('set-extra-1');
      expect(mapping?.setNumber).toBe(2);
      expect(store.sets.get('set-extra-1')?.set_number).toBe(2);

      const replay = await service.executeOperations(WORKOUT_ID, [add]);
      expect(replay.results[0]?.status).toBe('replayed');
      expect(replay.results[0]?.receipt?.mapping).toEqual(mapping);

      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          makeOperation(
            'addSet',
            {
              clientSetId: 'client-set-1',
              exerciseId: EXERCISE_ID,
              targetReps: 10,
              targetWeight: 100,
            },
            { operationId: 'operation-add-2', localSequence: 3, expectedRevision: 2 }
          ),
        ]),
        'client_set_already_mapped'
      );

      const remove = makeOperation(
        'removeSet',
        { setId: 'set-extra-1' },
        { operationId: 'operation-remove', localSequence: 3, expectedRevision: 2 }
      );
      const removed = await service.executeOperations(WORKOUT_ID, [remove]);
      expect(removed.results[0]?.receipt?.removedSetId).toBe('set-extra-1');
      expect(store.sets.has('set-extra-1')).toBe(false);

      await service.executeOperations(WORKOUT_ID, [
        logOperation({ operationId: 'operation-log', localSequence: 4, expectedRevision: 3 }),
      ]);
      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          makeOperation(
            'removeSet',
            { setId: SET_ID },
            { operationId: 'operation-remove-logged', localSequence: 5, expectedRevision: 4 }
          ),
        ]),
        'set_completed'
      );
    });
  });

  it('persists session-local exercise order and validates exact exercise identities', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service } = createHarness();
      const pkg = await prepare(service);
      await service.executeOperations(WORKOUT_ID, [startOperation(pkg)]);

      const reorder = makeOperation(
        'reorderExercises',
        { exerciseOrder: [EXERCISE_ID] },
        { operationId: 'operation-reorder', localSequence: 2, expectedRevision: 1 }
      );
      const reordered = await service.executeOperations(WORKOUT_ID, [reorder]);
      expect(reordered.results[0]?.status).toBe('accepted');
      expect(store.workouts.get(WORKOUT_ID)?.offline?.exerciseOrder).toEqual([EXERCISE_ID]);

      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          makeOperation(
            'reorderExercises',
            { exerciseOrder: ['other-exercise'] },
            { operationId: 'operation-reorder-2', localSequence: 3, expectedRevision: 2 }
          ),
        ]),
        'exercise_order_mismatch'
      );
    });
  });

  it('requires confirmation for remaining pending sets and locks the completed attempt', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service } = createHarness();
      const pkg = await prepare(service);
      await service.executeOperations(WORKOUT_ID, [startOperation(pkg)]);
      await service.executeOperations(WORKOUT_ID, [
        makeOperation(
          'addSet',
          {
            clientSetId: 'client-set-1',
            exerciseId: EXERCISE_ID,
            targetReps: 10,
            targetWeight: 100,
          },
          { operationId: 'operation-add', localSequence: 2, expectedRevision: 1 }
        ),
      ]);

      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          completeOperation({
            operationId: 'operation-complete-unconfirmed',
            localSequence: 3,
            expectedRevision: 2,
            confirmedRemainingSets: false,
          }),
        ]),
        'remaining_sets_not_confirmed'
      );

      const completed = await service.executeOperations(WORKOUT_ID, [
        completeOperation({
          operationId: 'operation-complete',
          localSequence: 3,
          expectedRevision: 2,
          confirmedRemainingSets: true,
        }),
      ]);
      expect(completed.results[0]?.receipt?.remainingPendingSetIds).toEqual([SET_ID, 'set-extra-1']);
      expect(store.effects.size).toBe(4);

      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          completeOperation({
            operationId: 'operation-complete-2',
            localSequence: 4,
            expectedRevision: 3,
          }),
        ]),
        'attempt_completed'
      );
    });
  });

  it('supports correction, skip, and unlog while active but rejects correction after completion', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service } = createHarness();
      const pkg = await prepare(service);
      await service.executeOperations(WORKOUT_ID, [startOperation(pkg)]);
      await service.executeOperations(WORKOUT_ID, [logOperation()]);

      await service.executeOperations(WORKOUT_ID, [
        makeOperation(
          'correctSet',
          { setId: SET_ID, actualReps: 12, actualWeight: 105 },
          { operationId: 'operation-correct', localSequence: 3, expectedRevision: 2 }
        ),
      ]);
      expect(store.sets.get(SET_ID)?.actual_reps).toBe(12);
      expect(store.sets.get(SET_ID)?.actual_weight).toBe(105);

      await service.executeOperations(WORKOUT_ID, [
        makeOperation(
          'unlogSet',
          { setId: SET_ID },
          { operationId: 'operation-unlog', localSequence: 4, expectedRevision: 3 }
        ),
      ]);
      expect(store.sets.get(SET_ID)?.status).toBe('pending');

      await service.executeOperations(WORKOUT_ID, [
        makeOperation(
          'skipSet',
          { setId: SET_ID },
          { operationId: 'operation-skip', localSequence: 5, expectedRevision: 4 }
        ),
      ]);
      expect(store.sets.get(SET_ID)?.status).toBe('skipped');
      expect(store.sets.get(SET_ID)?.actual_reps).toBeNull();

      await service.executeOperations(WORKOUT_ID, [
        completeOperation({
          operationId: 'operation-complete',
          localSequence: 6,
          expectedRevision: 5,
        }),
      ]);
      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          makeOperation(
            'correctSet',
            { setId: SET_ID, actualReps: 11, actualWeight: 104 },
            { operationId: 'operation-correct-late', localSequence: 7, expectedRevision: 6 }
          ),
        ]),
        'attempt_completed'
      );
    });
  });

  it('looks up receipts by operation and enforces optional scope filters', async () => {
    await runWithEnvironment('dev', async () => {
      const { service } = createHarness();
      const pkg = await prepare(service);
      const started = await service.executeOperations(WORKOUT_ID, [startOperation(pkg)]);
      const receipt = started.results[0]?.receipt;
      expect(receipt).toBeDefined();

      const found = await service.getOperationReceipt(WORKOUT_ID, 'operation-start', {
        installationId: INSTALLATION_ID,
        environment: 'dev',
        pairingId: PAIRING_ID,
      });
      expect(found).toEqual(receipt);

      await expect(
        service.getOperationReceipt('other-workout', 'operation-start', {})
      ).rejects.toBeInstanceOf(NotFoundError);
      await expect(
        service.getOperationReceipt(WORKOUT_ID, 'missing-operation', {})
      ).rejects.toBeInstanceOf(NotFoundError);
      await expectConflict(
        service.getOperationReceipt(WORKOUT_ID, 'operation-start', {
          installationId: INSTALLATION_ID,
          environment: 'dev',
          pairingId: 'other-pairing',
        }),
        'scope_mismatch'
      );
    });
  });

  it('keeps accepted results visible when a later batch operation conflicts', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service } = createHarness();
      const pkg = await prepare(service);
      await service.executeOperations(WORKOUT_ID, [startOperation(pkg)]);

      const conflict = await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          logOperation({ operationId: 'operation-log-batch', localSequence: 2, expectedRevision: 1 }),
          completeOperation({
            operationId: 'operation-complete-batch',
            localSequence: 3,
            expectedRevision: 1,
          }),
        ]),
        'stale_revision'
      );
      const details = conflict.details as {
        results: Array<{ status: string; receipt?: { operationId: string } }>;
      };
      expect(details.results).toHaveLength(2);
      expect(details.results[0]?.status).toBe('accepted');
      expect(details.results[0]?.receipt?.operationId).toBe('operation-log-batch');
      expect(details.results[1]?.status).toBe('conflict');
      expect(store.sets.get(SET_ID)?.status).toBe('completed');
    });
  });

  it('rejects a mismatched environment before committing any batch operation', async () => {
    await runWithEnvironment('dev', async () => {
      const { store, service } = createHarness();
      const pkg = await prepare(service);

      await expectConflict(
        service.executeOperations(WORKOUT_ID, [
          startOperation(pkg, {
            scope: {
              installationId: INSTALLATION_ID,
              environment: 'prod',
              pairingId: PAIRING_ID,
            },
          }),
        ]),
        'scope_mismatch'
      );
      expect(store.operations.size).toBe(0);
      expect(store.workouts.get(WORKOUT_ID)?.status).toBe('pending');
    });
  });
});
