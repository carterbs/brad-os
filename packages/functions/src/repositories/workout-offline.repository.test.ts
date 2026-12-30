import { describe, expect, it, vi, beforeEach } from 'vitest';
import type { Firestore, Transaction } from 'firebase-admin/firestore';
import {
  createMockDoc,
  createMockQuerySnapshot,
  createFirestoreMocks,
  setupFirebaseMock,
} from '../test-utils/index.js';
import type {
  OfflineWorkoutPackage,
  StoredWorkoutOfflineAttempt,
  StoredWorkoutOfflineEffect,
  StoredWorkoutOfflineOperation,
} from '../shared.js';

const firebaseTestDoubles = createFirestoreMocks();
setupFirebaseMock(firebaseTestDoubles);
const { WorkoutOfflineRepository } = await import('./workout-offline.repository.js');

const HASH = 'a'.repeat(64);

interface CollectionDouble {
  doc: ReturnType<typeof vi.fn>;
  where: ReturnType<typeof vi.fn>;
  orderBy: ReturnType<typeof vi.fn>;
  get: ReturnType<typeof vi.fn>;
}

function createCollectionDouble(): CollectionDouble {
  const doc = vi.fn() as ReturnType<typeof vi.fn>;
  doc.mockImplementation((id?: string) => ({ id: id ?? 'new-set' }));
  const collection: CollectionDouble = {
    doc,
    where: vi.fn(),
    orderBy: vi.fn(),
    get: vi.fn(),
  };
  collection.where.mockReturnValue(collection);
  collection.orderBy.mockReturnValue(collection);
  return collection;
}

function createPackage(): OfflineWorkoutPackage {
  return {
    protocolVersion: 1,
    schemaVersion: 1,
    packageId: HASH,
    sourceRevision: 'b'.repeat(64),
    generatedAt: '2026-12-29T12:00:00.000Z',
    expiresAt: '2027-01-12T12:00:00.000Z',
    revision: 0,
    workoutId: 'workout-1',
    status: 'pending',
    mesocycleId: 'meso-1',
    planDayId: 'plan-day-1',
    weekNumber: 1,
    durationWeeks: 7,
    scheduledDate: '2026-12-29',
    timeZone: 'America/New_York',
    planDayName: 'Upper A',
    exercises: [
      {
        exerciseId: 'exercise-1',
        exerciseName: 'Bench Press',
        order: 0,
        restSeconds: 90,
        warmupSets: [],
        sets: [
          {
            setId: 'set-1',
            setNumber: 1,
            targetWeight: 100,
            targetReps: 10,
            status: 'pending',
            actualWeight: null,
            actualReps: null,
          },
        ],
      },
    ],
  };
}

function createStoredOperation(): StoredWorkoutOfflineOperation {
  return {
    operationId: 'operation-start',
    workoutId: 'workout-1',
    attemptId: 'attempt-1',
    kind: 'start',
    scope: {
      installationId: 'installation-1',
      environment: 'dev',
      pairingId: 'pairing-1',
    },
    writerId: 'phone-1',
    writerGeneration: 1,
    localSequence: 1,
    expectedRevision: 0,
    causalParentIds: [],
    occurredAt: null,
    payloadHash: HASH,
    receipt: {
      protocolVersion: 1,
      operationId: 'operation-start',
      workoutId: 'workout-1',
      attemptId: 'attempt-1',
      kind: 'start',
      status: 'accepted',
      revision: 1,
      serverReceivedAt: '2026-12-29T12:05:01.000Z',
      writerId: 'phone-1',
      writerGeneration: 1,
      scope: {
        installationId: 'installation-1',
        environment: 'dev',
        pairingId: 'pairing-1',
      },
      payloadHash: HASH,
      workoutStatus: 'in_progress',
    },
    committedAt: '2026-12-29T12:05:01.000Z',
  };
}

function createStoredAttempt(): StoredWorkoutOfflineAttempt {
  return {
    attemptId: 'attempt-1',
    workoutId: 'workout-1',
    scope: {
      installationId: 'installation-1',
      environment: 'dev',
      pairingId: 'pairing-1',
    },
    writerId: 'phone-1',
    writerGeneration: 1,
    packageId: HASH,
    package: createPackage(),
    status: 'active',
    revision: 1,
    lastLocalSequence: 1,
    startedAt: '2026-12-29T12:05:00.000Z',
    completedAt: null,
    mappings: {},
    removedSetIds: [],
    acceptedOperationIds: ['operation-start'],
    startOperationId: 'operation-start',
    completedOperationId: null,
    effectIds: [],
    exerciseOrder: ['exercise-1'],
    updatedAt: '2026-12-29T12:05:01.000Z',
  };
}

function createStoredEffect(): StoredWorkoutOfflineEffect {
  return {
    effectId: 'workout-1:progression',
    workoutId: 'workout-1',
    attemptId: 'attempt-1',
    operationId: 'operation-complete',
    kind: 'progression',
    status: 'applied',
    appliedAt: '2026-12-29T12:45:00.000Z',
  };
}

function createOfflineDbDouble(transaction?: Partial<Transaction>): {
  db: Partial<Firestore>;
  collections: Map<string, CollectionDouble>;
} {
  const collections = new Map<string, CollectionDouble>();
  const getCollection = (name: string): CollectionDouble => {
    const existing = collections.get(name);
    if (existing !== undefined) return existing;
    const created = createCollectionDouble();
    collections.set(name, created);
    return created;
  };
  const db: Partial<Firestore> = {
    collection: vi.fn((name: string) => getCollection(name)) as unknown as Firestore['collection'],
    runTransaction: vi.fn(async (callback: (tx: Transaction) => Promise<unknown>) =>
      callback((transaction ?? {}) as Transaction)
    ) as unknown as Firestore['runTransaction'],
  };
  return { db, collections };
}

describe('WorkoutOfflineRepository', () => {
  let mockDb: Partial<Firestore>;
  let collections: Map<string, CollectionDouble>;

  beforeEach(() => {
    const created = createOfflineDbDouble();
    mockDb = created.db;
    collections = created.collections;
  });

  it('reads and parses an operation receipt by operation id', async () => {
    const repository = new WorkoutOfflineRepository(mockDb as Firestore);
    const operations = collections.get('test_workout_offline_operations') ?? createCollectionDouble();
    collections.set('test_workout_offline_operations', operations);
    operations.doc.mockReturnValueOnce({
      get: vi.fn().mockResolvedValue(createMockDoc('operation-start', createStoredOperation())),
    });

    const result = await repository.getOperation('operation-start');

    expect(result?.receipt.operationId).toBe('operation-start');
    expect(result?.receipt.revision).toBe(1);
  });

  it('returns null for missing or corrupt stored operations', async () => {
    const repository = new WorkoutOfflineRepository(mockDb as Firestore);
    const operations = createCollectionDouble();
    operations.doc
      .mockReturnValueOnce({ get: vi.fn().mockResolvedValue(createMockDoc('missing', null)) })
      .mockReturnValueOnce({ get: vi.fn().mockResolvedValue(createMockDoc('corrupt', { operationId: 'corrupt' })) });
    (mockDb.collection as ReturnType<typeof vi.fn>).mockReturnValue(operations);

    expect(await repository.getOperation('missing')).toBeNull();
    expect(await repository.getOperation('corrupt')).toBeNull();
  });

  it('reads workout offline state and parses sets from a transaction query', async () => {
    const transaction = {
      get: vi.fn(),
      getAll: vi.fn(),
    };
    const created = createOfflineDbDouble(transaction as unknown as Partial<Transaction>);
    const repository = new WorkoutOfflineRepository(created.db as Firestore);
    const workoutSnapshot = createMockDoc('workout-1', {
      mesocycle_id: 'meso-1',
      plan_day_id: 'plan-day-1',
      week_number: 1,
      scheduled_date: '2026-12-29',
      status: 'in_progress',
      started_at: '2026-12-29T12:05:00.000Z',
      completed_at: null,
      offline: {
        attemptId: 'attempt-1',
        writerId: 'phone-1',
        writerGeneration: 1,
        revision: 2,
        status: 'active',
        packageId: HASH,
        startedAt: '2026-12-29T12:05:00.000Z',
        exerciseOrder: ['exercise-1'],
      },
    });
    const setsSnapshot = createMockQuerySnapshot([
      {
        id: 'set-1',
        data: {
          workout_id: 'workout-1',
          exercise_id: 'exercise-1',
          set_number: 1,
          target_reps: 10,
          target_weight: 100,
          actual_reps: null,
          actual_weight: null,
          status: 'pending',
        },
      },
    ]);
    transaction.getAll.mockResolvedValueOnce([
      createMockDoc('operation-start', { operationId: 'corrupt' }), workoutSnapshot,
    ]);
    transaction.get.mockResolvedValueOnce(setsSnapshot);

    const result = await repository.runTransaction(async (tx) => ({
      ...await tx.getOperationAndWorkout('operation-start', 'workout-1'),
      sets: await tx.getSetsForWorkout('workout-1'),
    }));

    expect(transaction.getAll).toHaveBeenCalledTimes(1);
    expect(transaction.getAll).toHaveBeenCalledWith({ id: 'operation-start' }, { id: 'workout-1' });
    expect(transaction.get).toHaveBeenCalledTimes(1);
    expect(result.operation).toBeNull();
    expect(result.workout?.offline?.revision).toBe(2);
    expect(result.workout?.offline?.exerciseOrder).toEqual(['exercise-1']);
    expect(result.sets).toHaveLength(1);
    expect(result.sets[0]?.id).toBe('set-1');
  });

  it('retains a valid operation even when the parent workout is malformed', async () => {
    const operation = createStoredOperation();
    const transaction = {
      getAll: vi.fn().mockResolvedValue([
        createMockDoc('operation-start', operation), createMockDoc('workout-1', { status: 'invalid' }),
      ]),
    };
    const created = createOfflineDbDouble(transaction);
    const repository = new WorkoutOfflineRepository(created.db as Firestore);
    const result = await repository.runTransaction((tx) =>
      tx.getOperationAndWorkout('operation-start', 'workout-1')
    );
    expect(result).toEqual({ operation, workout: null });
  });

  it('does not mistake a failed transaction read for a missing operation', async () => {
    const error = new Error('transaction failed');
    const transaction = { getAll: vi.fn().mockRejectedValue(error) };
    const created = createOfflineDbDouble(transaction);
    const repository = new WorkoutOfflineRepository(created.db as Firestore);
    await expect(repository.runTransaction((tx) =>
      tx.getOperationAndWorkout('operation-start', 'workout-1')
    )).rejects.toBe(error);
  });

  it('persists operation, attempt, workout, set, and effect writes in one transaction', async () => {
    const transaction = {
      getAll: vi.fn().mockResolvedValue([
        createMockDoc('operation-start', createStoredOperation()), createMockDoc('workout-1', null),
      ]),
      set: vi.fn(),
      update: vi.fn(),
      delete: vi.fn(),
    };
    const created = createOfflineDbDouble(transaction as unknown as Partial<Transaction>);
    const repository = new WorkoutOfflineRepository(created.db as Firestore);
    const operation = createStoredOperation();
    const attempt = createStoredAttempt();
    const effect = createStoredEffect();

    const newSetId = await repository.runTransaction(async (tx) => {
      const { operation: existing } = await tx.getOperationAndWorkout('operation-start', 'workout-1');
      expect(existing?.operationId).toBe('operation-start');
      tx.setOperation(operation);
      tx.setAttempt(attempt);
      tx.updateWorkout('workout-1', { status: 'in_progress' });
      tx.updateSet('set-1', { actual_reps: 10 });
      tx.deleteSet('set-1');
      tx.setEffect(effect);
      return tx.createSet({
        workout_id: 'workout-1',
        exercise_id: 'exercise-1',
        set_number: 2,
        target_reps: 10,
        target_weight: 100,
        actual_reps: null,
        actual_weight: null,
        status: 'pending',
      });
    });

    expect(newSetId).toBe('new-set');
    expect(transaction.set).toHaveBeenCalledTimes(4);
    expect(transaction.update).toHaveBeenCalledTimes(2);
    expect(transaction.delete).toHaveBeenCalledTimes(1);
    expect(transaction.set).toHaveBeenCalledWith(
      { id: 'operation-start' },
      expect.objectContaining({ operationId: 'operation-start' })
    );
    expect(transaction.set).toHaveBeenCalledWith(
      { id: 'attempt-1' },
      expect.objectContaining({ attemptId: 'attempt-1' })
    );
    expect(transaction.set).toHaveBeenCalledWith(
      { id: 'workout-1:progression' },
      expect.objectContaining({ effectId: 'workout-1:progression' })
    );
  });
});
