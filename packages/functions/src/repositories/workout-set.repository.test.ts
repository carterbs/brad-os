import { describe, it, expect, vi, beforeEach } from 'vitest';
import { GrpcStatus, Timestamp } from 'firebase-admin/firestore';
import type { Firestore, CollectionReference, DocumentReference } from 'firebase-admin/firestore';
import {
  createMockDoc,
  createMockQuerySnapshot,
  createMockQuery,
  createFirestoreMocks,
  setupFirebaseMock,
} from '../test-utils/index.js';

const firebaseTestDoubles = createFirestoreMocks();
setupFirebaseMock(firebaseTestDoubles);
const { WorkoutSetRepository } = await import('./workout-set.repository.js');

describe('WorkoutSetRepository', () => {
  let mockDb: Partial<Firestore>;
  let mockCollection: Partial<CollectionReference>;
  let mockDocRef: Partial<DocumentReference>;
  let mockWorkoutsCollection: Partial<CollectionReference>;

  const mockWorkouts = (
    workoutDataById: Record<string, Record<string, unknown> | null>
  ): void => {
    mockDb.getAll = vi.fn().mockImplementation((...refs: Array<{ id: string }>) =>
      Promise.resolve(refs.slice(0, -1).map(({ id }) => createMockDoc(id, workoutDataById[id] ?? null)))
    );
  };

  beforeEach(() => {
    const mocks = createFirestoreMocks();
    mockDocRef = mocks.mockDocRef;
    mockCollection = mocks.mockCollection;

    mockWorkoutsCollection = {
      doc: vi.fn().mockImplementation((id: string) => ({ id })),
    };

    mockDb = {
      getAll: vi.fn(),
      collection: vi.fn().mockImplementation((name: string) => {
        if (name.includes('workouts')) {
          return mockWorkoutsCollection;
        }
        return mockCollection;
      }),
    };
    mocks.mockDb = mockDb;

  });

  describe('create', () => {
    it('should create workout set with generated id and pending status', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      (mockCollection.add as ReturnType<typeof vi.fn>).mockResolvedValue({ id: 'set-1' });

      const result = await repository.create({
        workout_id: 'workout-1',
        exercise_id: 'exercise-1',
        set_number: 1,
        target_reps: 10,
        target_weight: 100,
      });

      expect(mockCollection.add).toHaveBeenCalledWith({
        workout_id: 'workout-1',
        exercise_id: 'exercise-1',
        set_number: 1,
        target_reps: 10,
        target_weight: 100,
        actual_reps: null,
        actual_weight: null,
        status: 'pending',
      });
      expect(result.id).toBe('set-1');
      expect(result.status).toBe('pending');
    });

    it('should set actual_reps and actual_weight to null on creation', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      (mockCollection.add as ReturnType<typeof vi.fn>).mockResolvedValue({ id: 'set-2' });

      const result = await repository.create({
        workout_id: 'workout-1',
        exercise_id: 'exercise-1',
        set_number: 2,
        target_reps: 8,
        target_weight: 135,
      });

      expect(result.actual_reps).toBeNull();
      expect(result.actual_weight).toBeNull();
    });

    it('should preserve set_number from input', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      (mockCollection.add as ReturnType<typeof vi.fn>).mockResolvedValue({ id: 'set-3' });

      const result = await repository.create({
        workout_id: 'workout-1',
        exercise_id: 'exercise-1',
        set_number: 3,
        target_reps: 12,
        target_weight: 80,
      });

      expect(result.set_number).toBe(3);
    });
  });

  describe('findById', () => {
    it('should return workout set when found', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const setData = {
        workout_id: 'workout-1',
        exercise_id: 'exercise-1',
        set_number: 1,
        target_reps: 10,
        target_weight: 100,
        actual_reps: null,
        actual_weight: null,
        status: 'pending',
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('set-1', setData));

      const result = await repository.findById('set-1');

      expect(mockCollection.doc).toHaveBeenCalledWith('set-1');
      expect(result).toEqual({
        id: 'set-1',
        ...setData,
      });
    });

    it('should return null when workout set not found', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('non-existent', null));

      const result = await repository.findById('non-existent');

      expect(result).toBeNull();
    });
  });

  describe('findByWorkoutId', () => {
    it('should return sets for workout ordered by exercise_id and set_number', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const sets = [
        { id: 's-1', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100, actual_reps: null, actual_weight: null, status: 'pending' } },
        { id: 's-2', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 2, target_reps: 10, target_weight: 100, actual_reps: null, actual_weight: null, status: 'pending' } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(sets));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByWorkoutId('w-1');

      expect(mockCollection.where).toHaveBeenCalledWith('workout_id', '==', 'w-1');
      expect(result).toHaveLength(2);
    });

    it('should return empty array when no sets found', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const mockQuery = createMockQuery(createMockQuerySnapshot([]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByWorkoutId('w-empty');

      expect(result).toEqual([]);
    });
  });

  describe('findByWorkoutIds', () => {
    it('deduplicates ids, chunks queries and preserves set order within each workout', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const ids = Array.from({ length: 31 }, (_, i) => `w-${i}`);
      const set = {
        exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100,
        actual_reps: null, actual_weight: null, status: 'pending',
      };
      const first = createMockQuery(createMockQuerySnapshot([
        { id: 'a', data: { ...set, workout_id: 'w-1' } },
        { id: 'b', data: { ...set, workout_id: 'w-0' } },
        { id: 'bad', data: { ...set, workout_id: 'w-1', set_number: 'two' } },
        { id: 'c', data: { ...set, workout_id: 'w-1', set_number: 2 } },
      ]));
      const last = createMockQuery(createMockQuerySnapshot([
        { id: 'd', data: { ...set, workout_id: 'w-30' } },
      ]));
      (mockCollection.where as ReturnType<typeof vi.fn>)
        .mockReturnValueOnce(first)
        .mockReturnValueOnce(last);

      const result = await repository.findByWorkoutIds([...ids, 'w-0']);

      expect(mockCollection.where).toHaveBeenCalledTimes(2);
      expect(mockCollection.where).toHaveBeenNthCalledWith(1, 'workout_id', 'in', ids.slice(0, 30));
      expect(mockCollection.where).toHaveBeenNthCalledWith(2, 'workout_id', 'in', ['w-30']);
      for (const query of [first, last]) {
        expect(query.orderBy).toHaveBeenNthCalledWith(1, 'exercise_id');
        expect(query.orderBy).toHaveBeenNthCalledWith(2, 'set_number');
      }
      expect([...result.keys()]).toEqual(ids);
      expect(result.get('w-0')?.map((row) => row.id)).toEqual(['b']);
      expect(result.get('w-1')?.map((row) => row.id)).toEqual(['a', 'c']);
      expect(result.get('w-2')).toEqual([]);
      expect(result.get('w-30')?.map((row) => row.id)).toEqual(['d']);
    });

    it('narrows a single-lift history batch by equality without changing set order', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const set = {
        workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100,
        actual_reps: 7, actual_weight: 100, status: 'completed',
      };
      const query = createMockQuery(createMockQuerySnapshot([
        { id: 'a', data: set },
        { id: 'bad', data: { ...set, actual_reps: 'eight' } },
        { id: 'b', data: { ...set, set_number: 2 } },
        { id: 'c', data: { ...set, workout_id: 'w-2', exercise_id: 'ex-2' } },
      ]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(query);

      const result = await repository.findByWorkoutIds(['w-2', 'w-1'], new Set(['ex-1']));

      expect(mockCollection.where).toHaveBeenCalledWith('workout_id', 'in', ['w-2', 'w-1']);
      expect(query.where).toHaveBeenCalledWith('exercise_id', '==', 'ex-1');
      expect(query.orderBy).toHaveBeenCalledTimes(1);
      expect(query.orderBy).toHaveBeenCalledWith('set_number');
      expect(query.get).toHaveBeenCalledTimes(1);
      expect(result.get('w-1')?.map((row) => row.id)).toEqual(['a', 'b']);
      expect(result.get('w-2')).toEqual([]);
    });

    it.each([2, 3, 8])('filters %i lifts in memory without multiplying Firestore disjunctions', async (count) => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const set = {
        workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100,
        actual_reps: 7, actual_weight: 100, status: 'completed',
      };
      const query = createMockQuery(createMockQuerySnapshot([
        { id: 'a', data: set },
        { id: 'b', data: { ...set, exercise_id: 'other' } },
      ]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(query);
      const exerciseIds = new Set(Array.from({ length: count }, (_, i) => `ex-${i}`));

      const result = await repository.findByWorkoutIds(['w-1', 'w-2', 'w-3', 'w-4'], exerciseIds);

      expect(query.where).not.toHaveBeenCalled();
      expect(query.orderBy).toHaveBeenNthCalledWith(1, 'exercise_id');
      expect(query.orderBy).toHaveBeenNthCalledWith(2, 'set_number');
      expect(query.get).toHaveBeenCalledTimes(1);
      expect(result.get('w-1')?.map((row) => row.id)).toEqual(['a']);
      expect(result.get('w-2')).toEqual([]);
    });

    it.each([
      { count: 30, length: 750, narrowed: true },
      { count: 1, length: 751, narrowed: false },
    ])('bounds compound query expansion and indexed exercise ID bytes ($count workouts, $length characters)', async ({
      count, length, narrowed,
    }) => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const query = createMockQuery(createMockQuerySnapshot([]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(query);
      const workoutIds = Array.from({ length: count }, (_, i) => `w-${i}`);
      const exerciseId = 'é'.repeat(length);

      await repository.findByWorkoutIds(workoutIds, new Set([exerciseId]));

      expect(query.where).toHaveBeenCalledTimes(narrowed ? 1 : 0);
      expect(query.get).toHaveBeenCalledTimes(1);
    });

    it('skips Firestore for empty input', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      await expect(repository.findByWorkoutIds([])).resolves.toEqual(new Map());
      await expect(repository.findByWorkoutIds(['w-1'], new Set())).resolves.toEqual(new Map([['w-1', []]]));
      expect(mockCollection.where).not.toHaveBeenCalled();
    });
  });

  describe('findByWorkoutAndExercise', () => {
    it('should return sets for specific workout and exercise', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const sets = [
        { id: 's-1', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100, actual_reps: null, actual_weight: null, status: 'pending' } },
        { id: 's-2', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 2, target_reps: 10, target_weight: 100, actual_reps: null, actual_weight: null, status: 'pending' } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(sets));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByWorkoutAndExercise('w-1', 'ex-1');

      expect(mockCollection.where).toHaveBeenCalledWith('workout_id', '==', 'w-1');
      expect(result).toHaveLength(2);
    });
  });

  describe('findByStatus', () => {
    it('should return sets with pending status', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const sets = [
        { id: 's-1', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100, actual_reps: null, actual_weight: null, status: 'pending' } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(sets));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByStatus('pending');

      expect(mockCollection.where).toHaveBeenCalledWith('status', '==', 'pending');
      expect(result).toHaveLength(1);
    });

    it('should return sets with completed status', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const sets = [
        { id: 's-1', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100, actual_reps: 10, actual_weight: 100, status: 'completed' } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(sets));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByStatus('completed');

      expect(result[0]?.status).toBe('completed');
    });

    it('should return sets with skipped status', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const sets = [
        { id: 's-1', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100, actual_reps: null, actual_weight: null, status: 'skipped' } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(sets));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByStatus('skipped');

      expect(result[0]?.status).toBe('skipped');
    });
  });

  describe('findAll', () => {
    it('should return all sets ordered by workout_id, exercise_id, set_number', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const sets = [
        { id: 's-1', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100, actual_reps: null, actual_weight: null, status: 'pending' } },
        { id: 's-2', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 2, target_reps: 10, target_weight: 100, actual_reps: null, actual_weight: null, status: 'pending' } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(sets));
      (mockCollection.orderBy as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findAll();

      expect(mockCollection.orderBy).toHaveBeenCalledWith('workout_id');
      expect(result).toHaveLength(2);
    });
  });

  describe('correctCompletedSet', () => {
    it('atomically updates only actual values on a completed set and workout', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const transaction = {
        get: vi.fn()
          .mockResolvedValueOnce(createMockDoc('set-1', {
            workout_id: 'w-1',
            exercise_id: 'ex-1',
            set_number: 1,
            target_reps: 10,
            target_weight: 50,
            actual_reps: 9,
            actual_weight: 50,
            status: 'completed',
          }))
          .mockResolvedValueOnce(createMockDoc('w-1', { status: 'completed' })),
        update: vi.fn(),
      };
      const runTransaction = vi.fn(async <T>(
        callback: (value: typeof transaction) => Promise<T>
      ): Promise<T> => callback(transaction));
      mockDb.runTransaction = runTransaction as unknown as Firestore['runTransaction'];

      const result = await repository.correctCompletedSet('set-1', 12, 50.5);

      expect(result).toMatchObject({
        kind: 'updated',
        set: { id: 'set-1', workout_id: 'w-1', status: 'completed', actual_reps: 12, actual_weight: 50.5 },
      });
      expect(transaction.update).toHaveBeenCalledWith(mockDocRef, {
        actual_reps: 12,
        actual_weight: 50.5,
      });
      expect(transaction.update).toHaveBeenCalledTimes(1);
      expect(runTransaction).toHaveBeenCalledTimes(1);
    });

    it('leaves a pending set unchanged', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const transaction = {
        get: vi.fn()
          .mockResolvedValueOnce(createMockDoc('set-1', {
            workout_id: 'w-1',
            exercise_id: 'ex-1',
            set_number: 1,
            target_reps: 10,
            target_weight: 50,
            actual_reps: null,
            actual_weight: null,
            status: 'pending',
          }))
          .mockResolvedValueOnce(createMockDoc('w-1', { status: 'completed' })),
        update: vi.fn(),
      };
      mockDb.runTransaction = vi.fn(async <T>(
        callback: (value: typeof transaction) => Promise<T>
      ): Promise<T> => callback(transaction)) as unknown as Firestore['runTransaction'];

      const result = await repository.correctCompletedSet('set-1', 12, 50.5);

      expect(result).toEqual({ kind: 'set_not_completed' });
      expect(transaction.update).not.toHaveBeenCalled();
    });
  });

  describe('update', () => {
    it('should update actual_reps', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const existingData = {
        workout_id: 'w-1',
        exercise_id: 'ex-1',
        set_number: 1,
        target_reps: 10,
        target_weight: 100,
        actual_reps: null,
        actual_weight: null,
        status: 'pending',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('set-1', existingData))
        .mockResolvedValueOnce(createMockDoc('set-1', { ...existingData, actual_reps: 10 }));

      const result = await repository.update('set-1', { actual_reps: 10 });

      expect(mockDocRef.update).toHaveBeenCalledWith({
        actual_reps: 10,
      });
      expect(result?.actual_reps).toBe(10);
    });

    it('should update actual_weight', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const existingData = {
        workout_id: 'w-1',
        exercise_id: 'ex-1',
        set_number: 1,
        target_reps: 10,
        target_weight: 100,
        actual_reps: null,
        actual_weight: null,
        status: 'pending',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('set-1', existingData))
        .mockResolvedValueOnce(createMockDoc('set-1', { ...existingData, actual_weight: 105 }));

      const result = await repository.update('set-1', { actual_weight: 105 });

      expect(mockDocRef.update).toHaveBeenCalledWith({
        actual_weight: 105,
      });
      expect(result?.actual_weight).toBe(105);
    });

    it('should update status', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const existingData = {
        workout_id: 'w-1',
        exercise_id: 'ex-1',
        set_number: 1,
        target_reps: 10,
        target_weight: 100,
        actual_reps: null,
        actual_weight: null,
        status: 'pending',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('set-1', existingData))
        .mockResolvedValueOnce(createMockDoc('set-1', { ...existingData, status: 'completed' }));

      const result = await repository.update('set-1', { status: 'completed' });

      expect(mockDocRef.update).toHaveBeenCalledWith({
        status: 'completed',
      });
      expect(result?.status).toBe('completed');
    });

    it('should update target_reps', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const existingData = {
        workout_id: 'w-1',
        exercise_id: 'ex-1',
        set_number: 1,
        target_reps: 10,
        target_weight: 100,
        actual_reps: null,
        actual_weight: null,
        status: 'pending',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('set-1', existingData))
        .mockResolvedValueOnce(createMockDoc('set-1', { ...existingData, target_reps: 12 }));

      const result = await repository.update('set-1', { target_reps: 12 });

      expect(mockDocRef.update).toHaveBeenCalledWith({
        target_reps: 12,
      });
      expect(result?.target_reps).toBe(12);
    });

    it('should update target_weight', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const existingData = {
        workout_id: 'w-1',
        exercise_id: 'ex-1',
        set_number: 1,
        target_reps: 10,
        target_weight: 100,
        actual_reps: null,
        actual_weight: null,
        status: 'pending',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('set-1', existingData))
        .mockResolvedValueOnce(createMockDoc('set-1', { ...existingData, target_weight: 110 }));

      const result = await repository.update('set-1', { target_weight: 110 });

      expect(mockDocRef.update).toHaveBeenCalledWith({
        target_weight: 110,
      });
      expect(result?.target_weight).toBe(110);
    });

    it('should update multiple fields at once', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const existingData = {
        workout_id: 'w-1',
        exercise_id: 'ex-1',
        set_number: 1,
        target_reps: 10,
        target_weight: 100,
        actual_reps: null,
        actual_weight: null,
        status: 'pending',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('set-1', existingData))
        .mockResolvedValueOnce(createMockDoc('set-1', { ...existingData, actual_reps: 10, actual_weight: 100, status: 'completed' }));

      const result = await repository.update('set-1', {
        actual_reps: 10,
        actual_weight: 100,
        status: 'completed',
      });

      expect(mockDocRef.update).toHaveBeenCalledWith({
        actual_reps: 10,
        actual_weight: 100,
        status: 'completed',
      });
      expect(result?.actual_reps).toBe(10);
      expect(result?.actual_weight).toBe(100);
      expect(result?.status).toBe('completed');
    });

    it('should return null when updating non-existent set', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('non-existent', null));

      const result = await repository.update('non-existent', { actual_reps: 10 });

      expect(mockDocRef.update).not.toHaveBeenCalled();
      expect(result).toBeNull();
    });

    it('should return existing set when no updates provided', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const existingData = {
        workout_id: 'w-1',
        exercise_id: 'ex-1',
        set_number: 1,
        target_reps: 10,
        target_weight: 100,
        actual_reps: null,
        actual_weight: null,
        status: 'pending',
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('set-1', existingData));

      const result = await repository.update('set-1', {});

      expect(mockDocRef.update).not.toHaveBeenCalled();
      expect(result).toEqual({ id: 'set-1', ...existingData });
    });
  });

  describe('updateKnownSet', () => {
    const updateTime = Timestamp.fromMillis(1234);
    const data = {
      workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1,
      target_reps: 10, target_weight: 100, actual_reps: null, actual_weight: null,
      status: 'pending' as const,
    };
    const versioned = { set: { id: 'set-1', ...data }, updateTime };
    const patch = { status: 'skipped' as const };

    it('uses the original path for a versioned update and returns only the final stored set', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const path = 'parent/nested/set-1';
      const final = { ...data, ...patch, target_weight: 115 };
      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce({ ...createMockDoc('set-1', data), updateTime })
        .mockResolvedValueOnce(createMockDoc('set-1', final));
      const row = await repository.findVersionedById(path);
      if (!row) throw new Error('Missing versioned set');
      const result = await repository.updateKnownSetAndRead(row, patch);

      expect(mockDocRef.update).toHaveBeenCalledWith(patch, { lastUpdateTime: updateTime });
      expect(mockDocRef.get).toHaveBeenCalledTimes(2);
      expect(vi.mocked(mockCollection.doc!).mock.calls).toEqual([[path], [path], [path]]);
      expect(result).toEqual({ id: 'set-1', ...final });
    });

    it('returns the original update fallback result once when the version changed', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const path = '/set-1/';
      const final = { ...data, ...patch, target_reps: 12 };
      (mockDocRef.update as ReturnType<typeof vi.fn>)
        .mockRejectedValueOnce({ code: GrpcStatus.FAILED_PRECONDITION });
      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('set-1', data))
        .mockResolvedValueOnce(createMockDoc('set-1', final));
      const result = await repository.updateKnownSetAndRead({ ...versioned, path }, patch);

      expect(result).toEqual({ id: 'set-1', ...final });
      expect(mockDocRef.get).toHaveBeenCalledTimes(2);
      expect(mockDocRef.update).toHaveBeenLastCalledWith(patch);
      expect(vi.mocked(mockCollection.doc!).mock.calls).toEqual([[path], [path], [path], [path]]);
    });

    it.each([null, {}])('omits a missing or malformed set (%j)', async (current) => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValue({ ...createMockDoc('set-1', current), updateTime });
      expect(await repository.findVersionedById('set-1')).toBeNull();
      expect(mockDocRef.update).not.toHaveBeenCalled();
    });

    it('updates the validated version without fetching the set again', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const query = createMockQuery({ empty: false, docs: [
        { ...createMockDoc('set-1', data), updateTime },
        { ...createMockDoc('invalid', {}), updateTime },
      ] });
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(query);

      const rows = await repository.findVersionedByWorkoutId('w-1');
      expect(rows).toEqual([versioned]);
      await repository.updateKnownSet(versioned, { ...patch, actual_reps: undefined });

      expect(mockCollection.doc).toHaveBeenCalledWith('set-1');
      expect(mockDocRef.update).toHaveBeenCalledWith(patch, { lastUpdateTime: updateTime });
      expect(mockDocRef.get).not.toHaveBeenCalled();
    });

    it.each([
      [GrpcStatus.FAILED_PRECONDITION, {}, false],
      [GrpcStatus.FAILED_PRECONDITION, { ...data, target_reps: 12 }, true],
      [GrpcStatus.NOT_FOUND, null, false],
    ] as const)('revalidates before retrying a stale set (code %i)', async (code, current, shouldWrite) => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      (mockDocRef.update as ReturnType<typeof vi.fn>).mockRejectedValueOnce({ code });
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('set-1', current));

      await repository.updateKnownSet(versioned, patch);

      expect(mockDocRef.get).toHaveBeenCalledTimes(shouldWrite ? 2 : 1);
      expect(mockDocRef.update).toHaveBeenCalledTimes(shouldWrite ? 2 : 1);
      if (shouldWrite) expect(mockDocRef.update).toHaveBeenLastCalledWith(patch);
    });

    it('does not retry unrelated write failures', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const error = { code: GrpcStatus.PERMISSION_DENIED };
      (mockDocRef.update as ReturnType<typeof vi.fn>).mockRejectedValueOnce(error);
      await expect(repository.updateKnownSet(versioned, patch)).rejects.toBe(error);
      expect(mockDocRef.get).not.toHaveBeenCalled();
    });
  });

  describe('deleteKnownSet', () => {
    const updateTime = Timestamp.fromMillis(1234);
    const data = {
      workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1,
      target_reps: 10, target_weight: 100, actual_reps: null, actual_weight: null,
      status: 'pending' as const,
    };
    const versioned = { set: { id: 'set-1', ...data }, updateTime };

    it('deletes the exact version just read without another existence check', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const query = createMockQuery({ empty: false, docs: [
        { ...createMockDoc('set-1', data), updateTime },
        { ...createMockDoc('malformed', {}), updateTime },
      ] });
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(query);

      const rows = await repository.findVersionedByWorkoutAndExercise('w-1', 'ex-1');
      expect(rows).toEqual([versioned]);
      expect(await repository.deleteKnownSet(rows[0]!)).toBe(true);
      expect(mockDocRef.delete).toHaveBeenCalledWith({ lastUpdateTime: updateTime });
      expect(mockDocRef.get).not.toHaveBeenCalled();
    });

    it.each([
      [GrpcStatus.FAILED_PRECONDITION, {}, false],
      [GrpcStatus.FAILED_PRECONDITION, data, true],
      [GrpcStatus.NOT_FOUND, null, false],
    ] as const)('revalidates changed or missing sets (code %i)', async (code, current, deleted) => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      (mockDocRef.delete as ReturnType<typeof vi.fn>).mockRejectedValueOnce({ code });
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('set-1', current));

      expect(await repository.deleteKnownSet(versioned)).toBe(deleted);
      expect(mockDocRef.get).toHaveBeenCalledTimes(1);
      expect(mockDocRef.delete).toHaveBeenCalledTimes(deleted ? 2 : 1);
    });

    it('propagates unrelated storage errors without retrying', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const error = { code: GrpcStatus.PERMISSION_DENIED };
      (mockDocRef.delete as ReturnType<typeof vi.fn>).mockRejectedValueOnce(error);
      await expect(repository.deleteKnownSet(versioned)).rejects.toBe(error);
      expect(mockDocRef.get).not.toHaveBeenCalled();
    });
  });

  describe('delete', () => {
    it('should delete existing set and return true', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const existingData = {
        workout_id: 'w-1',
        exercise_id: 'ex-1',
        set_number: 1,
        target_reps: 10,
        target_weight: 100,
        actual_reps: null,
        actual_weight: null,
        status: 'pending',
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('set-1', existingData));
      (mockDocRef.delete as ReturnType<typeof vi.fn>).mockResolvedValue(undefined);

      const result = await repository.delete('set-1');

      expect(mockDocRef.delete).toHaveBeenCalled();
      expect(result).toBe(true);
    });

    it('should return false when deleting non-existent set', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('non-existent', null));

      const result = await repository.delete('non-existent');

      expect(mockDocRef.delete).not.toHaveBeenCalled();
      expect(result).toBe(false);
    });
  });

  describe('previous logged exercise sessions', () => {
    const makeSet = (
      id: string,
      workoutId: string,
      setNumber: number,
      overrides: Partial<{
        exercise_id: string;
        status: 'pending' | 'completed' | 'skipped';
        actual_weight: number | null;
        actual_reps: number | null;
      }> = {}
    ): { id: string; data: Record<string, unknown> } => ({
      id,
      data: {
        workout_id: workoutId,
        exercise_id: overrides.exercise_id ?? 'ex-1',
        set_number: setNumber,
        target_reps: 10,
        target_weight: 135,
        status: overrides.status ?? 'pending',
        actual_weight: overrides.actual_weight ?? null,
        actual_reps: overrides.actual_reps ?? null,
      },
    });

    const mockSets = (sets: Array<{ id: string; data: Record<string, unknown> }>): void => {
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(
        createMockQuery(createMockQuerySnapshot(sets))
      );
    };

    it('reads one set query and one parent batch, qualifying each lift independently', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const logged = { status: 'completed', actual_weight: 0, actual_reps: 4 } as const;
      const query = createMockQuery(createMockQuerySnapshot([
        makeSet('a', 'current', 1, logged),
        makeSet('b', 'recent', 2, { status: 'skipped' }),
        makeSet('c', 'recent', 1, logged),
        makeSet('d', 'recent', 1, { exercise_id: 'ex-2', status: 'skipped' }),
        makeSet('e', 'old', 1, logged),
        makeSet('f', 'old', 1, { ...logged, exercise_id: 'ex-2', actual_weight: 42.5 }),
        makeSet('g', 'old', 1, { exercise_id: 'ex-3', status: 'pending' }),
      ]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(query);
      mockWorkouts({
        recent: { scheduled_date: '2024-02-02', started_at: '2024-02-03T09:00:00Z' },
        old: { scheduled_date: '2024-02-01', completed_at: '2024-02-01T09:00:00Z' },
      });

      const sessions = await repository.findPreviousLoggedSessionsByExerciseIds(
        ['ex-2', 'ex-1', 'ex-3', 'ex-1', 'new'], 'current'
      );

      expect(mockCollection.where).toHaveBeenCalledWith('exercise_id', 'in', ['ex-2', 'ex-1', 'ex-3', 'new']);
      expect(query.get).toHaveBeenCalledTimes(1);
      expect(mockDb.getAll).toHaveBeenCalledTimes(1);
      expect(mockDb.getAll).toHaveBeenCalledWith(
        { id: 'recent' }, { id: 'old' }, { fieldMask: ['scheduled_date', 'completed_at', 'started_at'] }
      );
      expect([...sessions.keys()]).toEqual(['ex-2', 'ex-1', 'ex-3', 'new']);
      expect(sessions.get('ex-2')).toMatchObject({
        exercise_id: 'ex-2', workout_id: 'old',
        sets: [{ set_number: 1, status: 'completed', actual_weight: 42.5, actual_reps: 4 }],
      });
      expect(sessions.get('ex-1')).toMatchObject({
        exercise_id: 'ex-1', workout_id: 'recent', completed_at: null, started_at: '2024-02-03T09:00:00Z',
        sets: [
          { set_number: 1, status: 'completed', actual_weight: 0, actual_reps: 4 },
          { set_number: 2, status: 'skipped', actual_weight: null, actual_reps: null },
        ],
      });
      expect(sessions.get('ex-3')).toBeNull();
      expect(sessions.get('new')).toBeNull();
    });

    it('splits large batches by the Firestore limit and shares parent reads across chunks', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const ids = Array.from({ length: 100 }, (_, i) => `ex-${i}`);
      (mockCollection.where as ReturnType<typeof vi.fn>).mockImplementation(
        (_field: string, _operator: string, chunk: string[]) => createMockQuery(createMockQuerySnapshot(
          chunk.map((exerciseId) => makeSet(exerciseId, 'prior', 1, {
            exercise_id: exerciseId, status: 'completed', actual_weight: 5, actual_reps: 6,
          }))
        ))
      );
      mockWorkouts({ prior: { scheduled_date: '2024-04-01' } });

      const sessions = await repository.findPreviousLoggedSessionsByExerciseIds(ids, 'current');

      expect(mockCollection.where).toHaveBeenCalledTimes(4);
      expect(mockCollection.where).toHaveBeenNthCalledWith(1, 'exercise_id', 'in', ids.slice(0, 30));
      expect(mockCollection.where).toHaveBeenNthCalledWith(4, 'exercise_id', 'in', ids.slice(90));
      expect(mockDb.getAll).toHaveBeenCalledTimes(1);
      expect(mockWorkoutsCollection.doc).toHaveBeenCalledTimes(1);
      expect([...sessions.values()].map((session) => session?.exercise_id)).toEqual(ids);
    });

    it('chooses the newest qualifying logged session and returns its complete ordered working sets', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      mockSets([
        makeSet('s-current', 'w-current', 1, { status: 'completed', actual_weight: 999, actual_reps: 1 }),
        makeSet('s-skipped-1', 'w-all-skipped', 1, { status: 'skipped' }),
        makeSet('s-skipped-2', 'w-all-skipped', 2, { status: 'pending' }),
        makeSet('s-unfinished-4', 'w-unfinished', 4, { status: 'completed', actual_weight: 112.5, actual_reps: 6 }),
        makeSet('s-unfinished-2', 'w-unfinished', 2, { status: 'pending' }),
        makeSet('s-unfinished-1', 'w-unfinished', 1, { status: 'completed', actual_weight: 0, actual_reps: 5 }),
        makeSet('s-unfinished-3', 'w-unfinished', 3, { status: 'skipped' }),
        makeSet('s-old-2', 'w-old', 2, { status: 'completed', actual_weight: 100, actual_reps: 8 }),
      ]);
      mockWorkouts({
        'w-current': { scheduled_date: '2024-03-10', completed_at: '2024-03-10T09:00:00Z', week_number: 1, mesocycle_id: 'm-1', status: 'completed' },
        'w-all-skipped': { scheduled_date: '2024-03-05', completed_at: '2024-03-05T09:00:00Z', week_number: 1, mesocycle_id: 'm-1', status: 'completed' },
        'w-unfinished': { scheduled_date: '2024-03-02', started_at: '2024-03-02T08:00:00Z', completed_at: null, week_number: 1, mesocycle_id: 'm-1', status: 'in_progress' },
        'w-old': { scheduled_date: '2024-01-01', completed_at: '2024-01-01T09:00:00Z', week_number: 1, mesocycle_id: 'm-1', status: 'completed' },
      });

      const result = await repository.findPreviousLoggedSessionByExerciseId('ex-1', 'w-current');

      expect(mockCollection.where).toHaveBeenCalledWith('exercise_id', '==', 'ex-1');
      expect(mockDb.getAll).toHaveBeenCalledTimes(1);
      expect(mockDb.getAll).toHaveBeenCalledWith(
        { id: 'w-unfinished' }, { id: 'w-old' },
        { fieldMask: ['scheduled_date', 'completed_at', 'started_at'] }
      );
      expect(result).toEqual({
        exercise_id: 'ex-1',
        workout_id: 'w-unfinished',
        completed_at: null,
        started_at: '2024-03-02T08:00:00Z',
        scheduled_date: '2024-03-02',
        sets: [
          { set_number: 1, status: 'completed', actual_weight: 0, actual_reps: 5 },
          { set_number: 2, status: 'pending', actual_weight: null, actual_reps: null },
          { set_number: 3, status: 'skipped', actual_weight: null, actual_reps: null },
          { set_number: 4, status: 'completed', actual_weight: 112.5, actual_reps: 6 },
        ],
      });
    });

    it('rejects groups whose sets lack a completed actual weight and reps', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      mockSets([
        makeSet('s-no-weight', 'w-no-weight', 1, { status: 'completed', actual_weight: null, actual_reps: 8 }),
        makeSet('s-no-reps', 'w-no-reps', 1, { status: 'completed', actual_weight: 100, actual_reps: null }),
        makeSet('s-pending-values', 'w-pending-values', 1, { status: 'pending', actual_weight: 100, actual_reps: 8 }),
        makeSet('s-skipped-values', 'w-skipped-values', 1, { status: 'skipped', actual_weight: 100, actual_reps: 8 }),
        makeSet('s-valid', 'w-valid', 1, { status: 'completed', actual_weight: 100, actual_reps: 8 }),
      ]);
      mockWorkouts({
        'w-no-weight': { scheduled_date: '2024-04-05', completed_at: '2024-04-05T09:00:00Z', week_number: 1, mesocycle_id: 'm-1', status: 'completed' },
        'w-no-reps': { scheduled_date: '2024-04-04', completed_at: '2024-04-04T09:00:00Z', week_number: 1, mesocycle_id: 'm-1', status: 'completed' },
        'w-pending-values': { scheduled_date: '2024-04-03', completed_at: '2024-04-03T09:00:00Z', week_number: 1, mesocycle_id: 'm-1', status: 'completed' },
        'w-skipped-values': { scheduled_date: '2024-04-02', completed_at: '2024-04-02T09:00:00Z', week_number: 1, mesocycle_id: 'm-1', status: 'completed' },
        'w-valid': { scheduled_date: '2024-04-01', completed_at: '2024-04-01T09:00:00Z', week_number: 1, mesocycle_id: 'm-1', status: 'completed' },
      });

      const result = await repository.findPreviousLoggedSessionByExerciseId('ex-1', 'w-current');

      expect(result?.workout_id).toBe('w-valid');
      expect(result?.sets).toEqual([
        { set_number: 1, status: 'completed', actual_weight: 100, actual_reps: 8 },
      ]);
      expect(mockWorkoutsCollection.doc).not.toHaveBeenCalledWith('w-no-weight');
      expect(mockWorkoutsCollection.doc).not.toHaveBeenCalledWith('w-no-reps');
      expect(mockWorkoutsCollection.doc).not.toHaveBeenCalledWith('w-pending-values');
      expect(mockWorkoutsCollection.doc).not.toHaveBeenCalledWith('w-skipped-values');
    });

    it('excludes the active workout and unlogged groups before reading parent workouts', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      mockSets([
        makeSet('s-current', 'w-current', 1, { status: 'completed', actual_weight: 999, actual_reps: 1 }),
        makeSet('s-skipped', 'w-skipped-only', 1, { status: 'skipped' }),
        makeSet('s-pending', 'w-skipped-only', 2, { status: 'pending' }),
      ]);
      mockWorkouts({});

      const result = await repository.findPreviousLoggedSessionByExerciseId('ex-1', 'w-current');

      expect(result).toBeNull();
      expect(mockWorkoutsCollection.doc).not.toHaveBeenCalled();
      expect(mockDb.getAll).not.toHaveBeenCalled();
    });

    it('omits orphaned sets without a parent workout and falls back to an older qualifying session', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      mockSets([
        makeSet('s-orphan', 'w-orphan', 1, { status: 'completed', actual_weight: 150, actual_reps: 5 }),
        makeSet('s-valid-old', 'w-old', 1, { status: 'completed', actual_weight: 100, actual_reps: 8 }),
      ]);
      mockWorkouts({
        'w-orphan': null,
        'w-old': { scheduled_date: '2024-01-15', completed_at: '2024-01-15T09:00:00Z', week_number: 1, mesocycle_id: 'm-1', status: 'completed' },
      });

      const result = await repository.findPreviousLoggedSessionByExerciseId('ex-1', 'w-current');

      expect(result?.workout_id).toBe('w-old');
      expect(result?.sets).toEqual([
        { set_number: 1, status: 'completed', actual_weight: 100, actual_reps: 8 },
      ]);
    });

    it('ranks completion timestamp ahead of start and scheduled dates', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      mockSets([
        makeSet('s-completed', 'w-completed', 1, { status: 'completed', actual_weight: 100, actual_reps: 8 }),
        makeSet('s-started', 'w-started', 1, { status: 'completed', actual_weight: 110, actual_reps: 8 }),
        makeSet('s-scheduled', 'w-scheduled', 1, { status: 'completed', actual_weight: 120, actual_reps: 8 }),
      ]);
      mockWorkouts({
        'w-completed': { scheduled_date: '2024-01-01', started_at: '2024-01-02T01:00:00Z', completed_at: '2024-01-05T01:00:00Z', status: 'completed' },
        'w-started': { scheduled_date: '2024-01-01', started_at: '2024-01-04T01:00:00Z', completed_at: null, status: 'in_progress' },
        'w-scheduled': { scheduled_date: '2024-01-03', status: 'pending' },
      });

      const result = await repository.findPreviousLoggedSessionByExerciseId('ex-1', 'w-current');

      expect(result?.workout_id).toBe('w-completed');
      expect(result?.completed_at).toBe('2024-01-05T01:00:00Z');
    });

    it('falls back to the start timestamp before the scheduled date', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      mockSets([
        makeSet('s-started', 'w-started', 1, { status: 'completed', actual_weight: 110, actual_reps: 8 }),
        makeSet('s-scheduled', 'w-scheduled', 1, { status: 'completed', actual_weight: 120, actual_reps: 8 }),
      ]);
      mockWorkouts({
        'w-started': { scheduled_date: '2024-01-01', started_at: '2024-02-02T01:00:00Z', completed_at: null, status: 'in_progress' },
        'w-scheduled': { scheduled_date: '2024-01-15', status: 'completed' },
      });

      const result = await repository.findPreviousLoggedSessionByExerciseId('ex-1', 'w-current');

      expect(result?.workout_id).toBe('w-started');
      expect(result?.completed_at).toBeNull();
      expect(result?.started_at).toBe('2024-02-02T01:00:00Z');
    });

    it('uses the scheduled date for legacy skipped workouts without optional timestamps', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      mockSets([
        makeSet('s-legacy', 'w-legacy', 1, { status: 'completed', actual_weight: 0, actual_reps: 8 }),
        makeSet('s-older', 'w-older', 1, { status: 'completed', actual_weight: 100, actual_reps: 8 }),
      ]);
      mockWorkouts({
        'w-legacy': { scheduled_date: '2024-04-10', status: 'skipped' },
        'w-older': { scheduled_date: '2024-04-01', completed_at: '2024-04-01T09:00:00Z', status: 'completed' },
      });

      const result = await repository.findPreviousLoggedSessionByExerciseId('ex-1', 'w-current');

      expect(result).toEqual({
        exercise_id: 'ex-1',
        workout_id: 'w-legacy',
        completed_at: null,
        started_at: null,
        scheduled_date: '2024-04-10',
        sets: [
          { set_number: 1, status: 'completed', actual_weight: 0, actual_reps: 8 },
        ],
      });
    });

    it('resolves equal effective dates deterministically by workout id', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      mockSets([
        makeSet('s-a', 'w-a', 1, { status: 'completed', actual_weight: 100, actual_reps: 8 }),
        makeSet('s-b', 'w-b', 1, { status: 'completed', actual_weight: 110, actual_reps: 8 }),
      ]);
      mockWorkouts({
        'w-a': { scheduled_date: '2024-05-01', completed_at: '2024-05-01T09:00:00Z', status: 'completed' },
        'w-b': { scheduled_date: '2024-05-01', completed_at: '2024-05-01T09:00:00Z', status: 'completed' },
      });

      const result = await repository.findPreviousLoggedSessionByExerciseId('ex-1', 'w-current');

      expect(result?.workout_id).toBe('w-b');
      expect(result?.sets).toEqual([
        { set_number: 1, status: 'completed', actual_weight: 110, actual_reps: 8 },
      ]);
    });

    it('returns null when no exercise sets exist', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      mockSets([]);

      await expect(repository.findPreviousLoggedSessionByExerciseId('ex-empty', 'w-current'))
        .resolves.toBeNull();
    });
  });

  describe('findCompletedByExerciseId', () => {
    it('batches distinct parents, skips orphans and malformed workouts, and keeps chronological order', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const data = {
        exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100,
        actual_reps: 10, actual_weight: 100, status: 'completed',
      };
      const sets = [
        { id: 's-1', data: { ...data, workout_id: 'new', set_number: 2 } },
        { id: 's-2', data: { ...data, workout_id: 'missing' } },
        { id: 's-3', data: { ...data, workout_id: 'bad' } },
        { id: 's-4', data: { ...data, workout_id: 'old' } },
        { id: 's-5', data: { ...data, workout_id: 'new' } },
      ];
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(createMockQuery(createMockQuerySnapshot(sets)));
      const workout = { completed_at: null, status: 'completed', week_number: 1, mesocycle_id: 'm-1' };
      mockWorkouts({
        old: { ...workout, scheduled_date: '2024-01-01' },
        bad: { ...workout, scheduled_date: 100 },
        new: { ...workout, scheduled_date: '2024-01-02' },
      });

      const rows = await repository.findCompletedByExerciseId('ex-1');

      expect(mockDb.getAll).toHaveBeenCalledTimes(1);
      expect(mockDb.getAll).toHaveBeenCalledWith(
        { id: 'new' }, { id: 'missing' }, { id: 'bad' }, { id: 'old' },
        { fieldMask: ['scheduled_date', 'completed_at', 'week_number', 'mesocycle_id', 'status'] }
      );
      expect(rows.map((row) => [row.workout_id, row.set_number])).toEqual([
        ['old', 1], ['new', 1], ['new', 2],
      ]);
    });

    it('should return completed sets for exercise with workout details', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const sets = [
        { id: 's-1', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100, actual_reps: 10, actual_weight: 100, status: 'completed' } },
      ];

      const workoutData = {
        scheduled_date: '2024-01-15',
        completed_at: '2024-01-15T11:00:00Z',
        week_number: 1,
        mesocycle_id: 'meso-1',
        status: 'completed',
      };

      const mockQuery = createMockQuery(createMockQuerySnapshot(sets));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      mockWorkouts({ 'w-1': workoutData });

      const result = await repository.findCompletedByExerciseId('ex-1');

      expect(mockCollection.where).toHaveBeenCalledWith('exercise_id', '==', 'ex-1');
      expect(result).toHaveLength(1);
      expect(result[0]?.scheduled_date).toBe('2024-01-15');
      expect(result[0]?.mesocycle_id).toBe('meso-1');
    });

    it('should return empty array when no completed sets', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const mockQuery = createMockQuery(createMockQuerySnapshot([]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findCompletedByExerciseId('ex-empty');

      expect(result).toEqual([]);
    });

    it('should skip malformed set payloads when building completed exercise history', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const sets = [
        { id: 's-valid', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100, actual_reps: 10, actual_weight: 100, status: 'completed' } },
        { id: 's-bad', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 'bad', target_reps: 10, target_weight: 100, actual_reps: 10, actual_weight: 100, status: 'completed' } },
      ];
      const workoutData = {
        scheduled_date: '2024-01-15',
        completed_at: '2024-01-15T11:00:00Z',
        week_number: 1,
        mesocycle_id: 'meso-1',
        status: 'completed',
      };

      const mockQuery = createMockQuery(createMockQuerySnapshot(sets));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      mockWorkouts({ 'w-1': workoutData });

      const result = await repository.findCompletedByExerciseId('ex-1');

      expect(result).toHaveLength(1);
      expect(result[0]?.set_number).toBe(1);
    });

    it('should filter out sets with null actual values', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const sets = [
        { id: 's-1', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100, actual_reps: null, actual_weight: null, status: 'completed' } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(sets));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findCompletedByExerciseId('ex-1');

      expect(result).toEqual([]);
    });

    it('should only include sets from completed workouts', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const sets = [
        { id: 's-1', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100, actual_reps: 10, actual_weight: 100, status: 'completed' } },
      ];

      const workoutData = {
        scheduled_date: '2024-01-15',
        completed_at: null,
        week_number: 1,
        mesocycle_id: 'meso-1',
        status: 'in_progress', // Not completed
      };

      const mockQuery = createMockQuery(createMockQuerySnapshot(sets));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      mockWorkouts({ 'w-1': workoutData });

      const result = await repository.findCompletedByExerciseId('ex-1');

      // Should be empty because workout is not completed
      expect(result).toEqual([]);
    });

    it('should sort results by completed_at, scheduled_date, set_number', async () => {
      const repository = new WorkoutSetRepository(mockDb as Firestore);
      const sets = [
        { id: 's-2', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 2, target_reps: 10, target_weight: 100, actual_reps: 10, actual_weight: 100, status: 'completed' } },
        { id: 's-1', data: { workout_id: 'w-1', exercise_id: 'ex-1', set_number: 1, target_reps: 10, target_weight: 100, actual_reps: 10, actual_weight: 100, status: 'completed' } },
      ];

      const workoutData = {
        scheduled_date: '2024-01-15',
        completed_at: '2024-01-15T11:00:00Z',
        week_number: 1,
        mesocycle_id: 'meso-1',
        status: 'completed',
      };

      const mockQuery = createMockQuery(createMockQuerySnapshot(sets));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      mockWorkouts({ 'w-1': workoutData });

      const result = await repository.findCompletedByExerciseId('ex-1');

      expect(result).toHaveLength(2);
      expect(result[0]?.set_number).toBe(1);
      expect(result[1]?.set_number).toBe(2);
    });
  });
});
