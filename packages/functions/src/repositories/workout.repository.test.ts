import { describe, it, expect, vi, beforeEach } from 'vitest';
import { planDaySnapshotSchema } from '../schemas/workout.schema.js';
import { workoutOfflineStateSchema } from '../schemas/workout-offline.schema.js';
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
const { WorkoutRepository } = await import('./workout.repository.js');

describe('WorkoutRepository', () => {
  let mockDb: Partial<Firestore>;
  let mockCollection: Partial<CollectionReference>;
  let mockDocRef: Partial<DocumentReference>;

  beforeEach(() => {
    const mocks = createFirestoreMocks();
    mockDb = mocks.mockDb;
    mockCollection = mocks.mockCollection;

    mockDocRef = mocks.mockDocRef;

  });

  describe('create', () => {
    it('should create workout with generated id and pending status', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      (mockCollection.add as ReturnType<typeof vi.fn>).mockResolvedValue({ id: 'workout-1' });

      const result = await repository.create({
        mesocycle_id: 'meso-1',
        plan_day_id: 'plan-day-1',
        week_number: 1,
        scheduled_date: '2024-01-15',
      });

      expect(mockCollection.add).toHaveBeenCalledWith({
        mesocycle_id: 'meso-1',
        plan_day_id: 'plan-day-1',
        week_number: 1,
        scheduled_date: '2024-01-15',
        status: 'pending',
        started_at: null,
        completed_at: null,
      });
      expect(result.id).toBe('workout-1');
      expect(result.status).toBe('pending');
    });

    it('should set started_at and completed_at to null on creation', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      (mockCollection.add as ReturnType<typeof vi.fn>).mockResolvedValue({ id: 'workout-2' });

      const result = await repository.create({
        mesocycle_id: 'meso-1',
        plan_day_id: 'plan-day-1',
        week_number: 2,
        scheduled_date: '2024-01-22',
      });

      expect(result.started_at).toBeNull();
      expect(result.completed_at).toBeNull();
    });
  });

  describe('findById', () => {
    it('skips validation for absent optional records but still rejects malformed records', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const workout = {
        mesocycle_id: 'meso-1', plan_day_id: 'day-1', week_number: 1,
        scheduled_date: '2024-01-15', status: 'pending',
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('w', workout))
        .mockResolvedValueOnce(createMockDoc('w', { ...workout, offline: {}, plan_day_snapshot: {} }));
      const snapshot = vi.spyOn(planDaySnapshotSchema, 'safeParse');
      const offline = vi.spyOn(workoutOfflineStateSchema, 'safeParse');
      try {
        const legacy = await repository.findById('w');
        expect(legacy).toMatchObject(workout);
        expect(snapshot).not.toHaveBeenCalled();
        expect(offline).not.toHaveBeenCalled();
        expect(await repository.findById('w')).toStrictEqual(legacy);
        expect(snapshot).toHaveBeenCalledTimes(1);
        expect(offline).toHaveBeenCalledTimes(1);
      } finally {
        snapshot.mockRestore();
        offline.mockRestore();
      }
    });

    it('should return workout when found', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const workoutData = {
        mesocycle_id: 'meso-1',
        plan_day_id: 'plan-day-1',
        week_number: 1,
        scheduled_date: '2024-01-15',
        status: 'pending',
        started_at: null,
        completed_at: null,
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('workout-1', workoutData));

      const result = await repository.findById('workout-1');

      expect(mockCollection.doc).toHaveBeenCalledWith('workout-1');
      expect(result).toEqual({
        id: 'workout-1',
        ...workoutData,
      });
    });

    it('should return null when workout not found', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('non-existent', null));

      const result = await repository.findById('non-existent');

      expect(result).toBeNull();
    });
  });

  describe('findByMesocycleId', () => {
    it('should return workouts for mesocycle ordered by scheduled_date', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const workouts = [
        { id: 'w-1', data: { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'completed', started_at: null, completed_at: null } },
        { id: 'w-2', data: { mesocycle_id: 'meso-1', plan_day_id: 'pd-2', week_number: 1, scheduled_date: '2024-01-17', status: 'pending', started_at: null, completed_at: null } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(workouts));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByMesocycleId('meso-1');

      expect(mockCollection.where).toHaveBeenCalledWith('mesocycle_id', '==', 'meso-1');
      expect(result).toHaveLength(2);
    });

    it('should return empty array when no workouts found', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const mockQuery = createMockQuery(createMockQuerySnapshot([]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByMesocycleId('meso-empty');

      expect(result).toEqual([]);
    });

    it('should skip malformed workouts when querying by mesocycle', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const workouts = [
        { id: 'w-valid', data: { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'completed', started_at: null, completed_at: null } },
        { id: 'w-invalid', data: { mesocycle_id: 'meso-1', plan_day_id: 'pd-2', week_number: 'bad', scheduled_date: '2024-01-16', status: 'completed', started_at: null, completed_at: null } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(workouts));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByMesocycleId('meso-1');

      expect(result).toHaveLength(1);
      expect(result[0]?.id).toBe('w-valid');
    });
  });

  describe('findByStatus', () => {
    it('should return workouts with pending status', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const workouts = [
        { id: 'w-1', data: { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'pending', started_at: null, completed_at: null } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(workouts));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByStatus('pending');

      expect(mockCollection.where).toHaveBeenCalledWith('status', '==', 'pending');
      expect(result).toHaveLength(1);
      expect(result[0]?.status).toBe('pending');
    });

    it('should return workouts with in_progress status', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const workouts = [
        { id: 'w-1', data: { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'in_progress', started_at: '2024-01-15T10:00:00Z', completed_at: null } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(workouts));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByStatus('in_progress');

      expect(result[0]?.status).toBe('in_progress');
    });

    it('should return workouts with completed status', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const workouts = [
        { id: 'w-1', data: { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'completed', started_at: '2024-01-15T10:00:00Z', completed_at: '2024-01-15T11:00:00Z' } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(workouts));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByStatus('completed');

      expect(result[0]?.status).toBe('completed');
    });
  });

  describe('findOutstanding', () => {
    it('uses one inclusive range query for pending and active workouts and skips malformed rows', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const data = { mesocycle_id: 'm', plan_day_id: 'day', week_number: 1 };
      const query = createMockQuery(createMockQuerySnapshot([
        { id: 'a', data: { ...data, scheduled_date: '2026-12-24', status: 'in_progress' } },
        { id: 'b', data: { ...data, scheduled_date: '2026-12-25', status: 'pending' } },
        { id: 'invalid', data: { scheduled_date: '2026-12-25', status: 'pending' } },
      ]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(query);

      const result = await repository.findOutstanding({ startDate: '2026-12-24', endDate: '2026-12-25' });

      expect(mockCollection.where).toHaveBeenCalledWith('status', 'in', ['pending', 'in_progress']);
      expect(query.where).toHaveBeenCalledWith('scheduled_date', '>=', '2026-12-24');
      expect(query.where).toHaveBeenCalledWith('scheduled_date', '<=', '2026-12-25');
      expect(query.get).toHaveBeenCalledTimes(1);
      expect(result.map((workout) => workout.id)).toEqual(['a', 'b']);
    });

    it('keeps all scheduled dates for vacation previews', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const query = createMockQuery(createMockQuerySnapshot([]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(query);

      expect(await repository.findOutstanding()).toEqual([]);
      expect(query.where).not.toHaveBeenCalled();
      expect(query.orderBy).toHaveBeenCalledWith('scheduled_date');
    });
  });

  describe('findByDate', () => {
    it('should return workouts for specific date', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const workouts = [
        { id: 'w-1', data: { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'pending', started_at: null, completed_at: null } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(workouts));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByDate('2024-01-15');

      expect(mockCollection.where).toHaveBeenCalledWith('scheduled_date', '==', '2024-01-15');
      expect(result).toHaveLength(1);
    });
  });

  describe('findPreviousWeekWorkout', () => {
    it('should return previous week workout for same plan day', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const workoutData = { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'completed', started_at: null, completed_at: null };

      const mockQuery = createMockQuery(createMockQuerySnapshot([{ id: 'w-prev', data: workoutData }]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findPreviousWeekWorkout('meso-1', 'pd-1', 2);

      expect(mockCollection.where).toHaveBeenCalledWith('mesocycle_id', '==', 'meso-1');
      expect(result).not.toBeNull();
      expect(result?.week_number).toBe(1);
    });

    it('should return null for week 1 (no previous week)', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);

      const result = await repository.findPreviousWeekWorkout('meso-1', 'pd-1', 1);

      expect(result).toBeNull();
      expect(mockCollection.where).not.toHaveBeenCalled();
    });

    it('should return null when no previous workout found', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const mockQuery = createMockQuery(createMockQuerySnapshot([]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findPreviousWeekWorkout('meso-1', 'pd-1', 3);

      expect(result).toBeNull();
    });
  });

  describe('findFirstForWeeks', () => {
    it('queries only requested weeks and uses the first matching document even if malformed', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const data = {
        mesocycle_id: 'meso-1', plan_day_id: 'pd-1', scheduled_date: '2024-01-15', status: 'completed',
      };
      const query = createMockQuery(createMockQuerySnapshot([
        { id: 'w-a', data: { ...data, week_number: 2, status: 'invalid' } },
        { id: 'w-b', data: { ...data, week_number: 2 } },
        { id: 'w-c', data: { ...data, week_number: 1 } },
        { id: 'w-d', data: { ...data, week_number: 1 } },
      ]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(query);

      const result = await repository.findFirstForWeeks('meso-1', 'pd-1', [3, 2, 1]);

      expect(mockCollection.where).toHaveBeenCalledWith('mesocycle_id', '==', 'meso-1');
      expect(query.where).toHaveBeenCalledWith('plan_day_id', '==', 'pd-1');
      expect(query.where).toHaveBeenCalledWith('week_number', 'in', [3, 2, 1]);
      expect(query.get).toHaveBeenCalledTimes(1);
      expect(result.has(3)).toBe(false);
      expect(result.get(2)).toBeNull();
      expect(result.get(1)?.id).toBe('w-c');
    });

    it('does not query an empty history window', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      await expect(repository.findFirstForWeeks('meso-1', 'pd-1', [])).resolves.toEqual(new Map());
      expect(mockCollection.where).not.toHaveBeenCalled();
    });
  });

  describe('findNextPending', () => {
    it('should return earliest pending workout', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const pendingWorkout = { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'pending', started_at: null, completed_at: null };

      const pendingQuery = createMockQuery(createMockQuerySnapshot([{ id: 'w-pending', data: pendingWorkout }]));
      const inProgressQuery = createMockQuery(createMockQuerySnapshot([]));

      (mockCollection.where as ReturnType<typeof vi.fn>)
        .mockReturnValueOnce(pendingQuery)
        .mockReturnValueOnce(inProgressQuery);

      const result = await repository.findNextPending();

      expect(result).not.toBeNull();
      expect(result?.status).toBe('pending');
    });

    it('should return in_progress workout if no pending workouts', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const inProgressWorkout = { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'in_progress', started_at: '2024-01-15T10:00:00Z', completed_at: null };

      const pendingQuery = createMockQuery(createMockQuerySnapshot([]));
      const inProgressQuery = createMockQuery(createMockQuerySnapshot([{ id: 'w-ip', data: inProgressWorkout }]));

      (mockCollection.where as ReturnType<typeof vi.fn>)
        .mockReturnValueOnce(pendingQuery)
        .mockReturnValueOnce(inProgressQuery);

      const result = await repository.findNextPending();

      expect(result).not.toBeNull();
      expect(result?.status).toBe('in_progress');
    });

    it('should return earlier dated workout when both pending and in_progress exist', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const pendingWorkout = { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 2, scheduled_date: '2024-01-22', status: 'pending', started_at: null, completed_at: null };
      const inProgressWorkout = { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'in_progress', started_at: '2024-01-15T10:00:00Z', completed_at: null };

      const pendingQuery = createMockQuery(createMockQuerySnapshot([{ id: 'w-pending', data: pendingWorkout }]));
      const inProgressQuery = createMockQuery(createMockQuerySnapshot([{ id: 'w-ip', data: inProgressWorkout }]));

      (mockCollection.where as ReturnType<typeof vi.fn>)
        .mockReturnValueOnce(pendingQuery)
        .mockReturnValueOnce(inProgressQuery);

      const result = await repository.findNextPending();

      expect(result).not.toBeNull();
      expect(result?.scheduled_date).toBe('2024-01-15'); // Earlier date
    });

    it('should return null when no pending or in_progress workouts', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);

      const pendingQuery = createMockQuery(createMockQuerySnapshot([]));
      const inProgressQuery = createMockQuery(createMockQuerySnapshot([]));

      (mockCollection.where as ReturnType<typeof vi.fn>)
        .mockReturnValueOnce(pendingQuery)
        .mockReturnValueOnce(inProgressQuery);

      const result = await repository.findNextPending();

      expect(result).toBeNull();
    });

    it('skips excluded paused pending rows and still prefers an in-progress continuation', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const paused = { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'pending', started_at: null, completed_at: null };
      const eligible = { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 2, scheduled_date: '2024-01-22', status: 'pending', started_at: null, completed_at: null };
      const active = { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 3, scheduled_date: '2024-01-29', status: 'in_progress', started_at: '2024-01-29T10:00:00Z', completed_at: null };
      const pendingQuery = createMockQuery(createMockQuerySnapshot([
        { id: 'paused', data: paused },
        { id: 'eligible', data: eligible },
      ]));
      const inProgressQuery = createMockQuery(createMockQuerySnapshot([{ id: 'active', data: active }]));
      (mockCollection.where as ReturnType<typeof vi.fn>)
        .mockReturnValueOnce(pendingQuery)
        .mockReturnValueOnce(inProgressQuery);

      const result = await repository.findNextPending({ exclude: (workout) => workout.id === 'paused' });

      expect(result?.id).toBe('active');
    });

    it('selects the next unpaused pending row when no continuation exists', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const paused = { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'pending', started_at: null, completed_at: null };
      const eligible = { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 2, scheduled_date: '2024-01-22', status: 'pending', started_at: null, completed_at: null };
      const pendingQuery = createMockQuery(createMockQuerySnapshot([
        { id: 'paused', data: paused },
        { id: 'eligible', data: eligible },
      ]));
      const inProgressQuery = createMockQuery(createMockQuerySnapshot([]));
      (mockCollection.where as ReturnType<typeof vi.fn>)
        .mockReturnValueOnce(pendingQuery)
        .mockReturnValueOnce(inProgressQuery);

      const result = await repository.findNextPending({ exclude: (workout) => workout.id === 'paused' });

      expect(result?.id).toBe('eligible');
    });
  });

  describe('startAtomically', () => {
    it('rechecks through the transaction guard before updating the workout', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const update = vi.fn();
      const transaction = {
        get: vi.fn().mockResolvedValue(createMockDoc('workout-1', {
          mesocycle_id: 'meso-1',
          plan_day_id: 'pd-1',
          week_number: 1,
          scheduled_date: '2024-01-15',
          status: 'pending',
          started_at: null,
          completed_at: null,
        })),
        update,
      };
      mockDb.runTransaction = vi.fn(async (callback: (tx: typeof transaction) => Promise<unknown>) =>
        callback(transaction)
      ) as unknown as Firestore['runTransaction'];
      const guard = vi.fn().mockResolvedValue(undefined);

      const result = await repository.startAtomically('workout-1', '2024-01-15T10:00:00.000Z', guard);

      expect(guard).toHaveBeenCalledOnce();
      expect(update).toHaveBeenCalledWith(expect.anything(), {
        status: 'in_progress',
        started_at: '2024-01-15T10:00:00.000Z',
      });
      expect(result).toMatchObject({ status: 'in_progress', started_at: '2024-01-15T10:00:00.000Z' });
    });

    it('does not write when the transaction guard rejects a race', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const update = vi.fn();
      const transaction = {
        get: vi.fn().mockResolvedValue(createMockDoc('workout-1', {
          mesocycle_id: 'meso-1',
          plan_day_id: 'pd-1',
          week_number: 1,
          scheduled_date: '2024-01-15',
          status: 'pending',
          started_at: null,
          completed_at: null,
        })),
        update,
      };
      mockDb.runTransaction = vi.fn(async (callback: (tx: typeof transaction) => Promise<unknown>) =>
        callback(transaction)
      ) as unknown as Firestore['runTransaction'];

      await expect(
        repository.startAtomically('workout-1', '2024-01-15T10:00:00.000Z', async () => {
          throw new Error('policy changed');
        })
      ).rejects.toThrow('policy changed');
      expect(update).not.toHaveBeenCalled();
    });
  });

  describe('findAll', () => {
    it('should return all workouts ordered by scheduled_date desc', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const workouts = [
        { id: 'w-2', data: { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 2, scheduled_date: '2024-01-22', status: 'pending', started_at: null, completed_at: null } },
        { id: 'w-1', data: { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'completed', started_at: null, completed_at: null } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(workouts));
      (mockCollection.orderBy as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findAll();

      expect(mockCollection.orderBy).toHaveBeenCalledWith('scheduled_date', 'desc');
      expect(result).toHaveLength(2);
    });
  });

  describe('findCompletedInDateRange', () => {
    it('should return completed workouts within date range', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const workouts = [
        { id: 'w-1', data: { mesocycle_id: 'meso-1', plan_day_id: 'pd-1', week_number: 1, scheduled_date: '2024-01-15', status: 'completed', started_at: '2024-01-15T10:00:00Z', completed_at: '2024-01-15T11:00:00Z' } },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(workouts));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findCompletedInDateRange('2024-01-01', '2024-01-31', 0);

      expect(mockCollection.where).toHaveBeenCalledWith('status', '==', 'completed');
      expect(result).toHaveLength(1);
    });

    it('should apply timezone offset to date boundaries', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const mockQuery = createMockQuery(createMockQuerySnapshot([]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      await repository.findCompletedInDateRange('2024-01-15', '2024-01-15', 300); // EST offset

      expect(mockCollection.where).toHaveBeenCalledWith('status', '==', 'completed');
    });
  });

  describe('update', () => {
    it('should update workout status', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const existingData = {
        mesocycle_id: 'meso-1',
        plan_day_id: 'pd-1',
        week_number: 1,
        scheduled_date: '2024-01-15',
        status: 'pending',
        started_at: null,
        completed_at: null,
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('workout-1', existingData))
        .mockResolvedValueOnce(createMockDoc('workout-1', { ...existingData, status: 'in_progress' }));

      const result = await repository.update('workout-1', { status: 'in_progress' });

      expect(mockDocRef.update).toHaveBeenCalledWith({
        status: 'in_progress',
      });
      expect(result?.status).toBe('in_progress');
    });

    it('should update started_at timestamp', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const existingData = {
        mesocycle_id: 'meso-1',
        plan_day_id: 'pd-1',
        week_number: 1,
        scheduled_date: '2024-01-15',
        status: 'pending',
        started_at: null,
        completed_at: null,
      };
      const startTime = '2024-01-15T10:00:00Z';

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('workout-1', existingData))
        .mockResolvedValueOnce(createMockDoc('workout-1', { ...existingData, started_at: startTime }));

      const result = await repository.update('workout-1', { started_at: startTime });

      expect(mockDocRef.update).toHaveBeenCalledWith({
        started_at: startTime,
      });
      expect(result?.started_at).toBe(startTime);
    });

    it('should update completed_at timestamp', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const existingData = {
        mesocycle_id: 'meso-1',
        plan_day_id: 'pd-1',
        week_number: 1,
        scheduled_date: '2024-01-15',
        status: 'in_progress',
        started_at: '2024-01-15T10:00:00Z',
        completed_at: null,
      };
      const completeTime = '2024-01-15T11:00:00Z';

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('workout-1', existingData))
        .mockResolvedValueOnce(createMockDoc('workout-1', { ...existingData, completed_at: completeTime }));

      const result = await repository.update('workout-1', { completed_at: completeTime });

      expect(mockDocRef.update).toHaveBeenCalledWith({
        completed_at: completeTime,
      });
      expect(result?.completed_at).toBe(completeTime);
    });

    it('should return null when updating non-existent workout', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('non-existent', null));

      const result = await repository.update('non-existent', { status: 'in_progress' });

      expect(mockDocRef.update).not.toHaveBeenCalled();
      expect(result).toBeNull();
    });

    it('should return existing workout when no updates provided', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const existingData = {
        mesocycle_id: 'meso-1',
        plan_day_id: 'pd-1',
        week_number: 1,
        scheduled_date: '2024-01-15',
        status: 'pending',
        started_at: null,
        completed_at: null,
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('workout-1', existingData));

      const result = await repository.update('workout-1', {});

      expect(mockDocRef.update).not.toHaveBeenCalled();
      expect(result).toEqual({ id: 'workout-1', ...existingData });
    });
  });

  describe('delete', () => {
    it('should delete existing workout and return true', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      const existingData = {
        mesocycle_id: 'meso-1',
        plan_day_id: 'pd-1',
        week_number: 1,
        scheduled_date: '2024-01-15',
        status: 'pending',
        started_at: null,
        completed_at: null,
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('workout-1', existingData));
      (mockDocRef.delete as ReturnType<typeof vi.fn>).mockResolvedValue(undefined);

      const result = await repository.delete('workout-1');

      expect(mockDocRef.delete).toHaveBeenCalled();
      expect(result).toBe(true);
    });

    it('should return false when deleting non-existent workout', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(createMockDoc('non-existent', null));

      const result = await repository.delete('non-existent');

      expect(mockDocRef.delete).not.toHaveBeenCalled();
      expect(result).toBe(false);
    });
  });

  describe('offline fencing', () => {
    const offline = {
      attemptId: 'attempt-1',
      writerId: 'phone-1',
      writerGeneration: 1,
      revision: 2,
      status: 'active' as const,
      packageId: 'a'.repeat(64),
      startedAt: '2026-12-29T12:05:00.000Z',
      exerciseOrder: ['exercise-1'],
    };
    const workoutData = {
      mesocycle_id: 'meso-1',
      plan_day_id: 'plan-day-1',
      week_number: 1,
      scheduled_date: '2026-12-29',
      status: 'in_progress',
      started_at: '2026-12-29T12:05:00.000Z',
      completed_at: null,
      offline,
    };

    const online = { ...workoutData, offline: undefined };
    const version = { isEqual: (other: unknown): boolean => other === version };
    function snapshot(
      data: typeof workoutData | typeof online | null,
      updateTime: object = version,
      sameDocument = true
    ): FirebaseFirestore.DocumentSnapshot {
      return {
        ...createMockDoc('w', data),
        ref: { isEqual: () => sameDocument },
        updateTime: data ? updateTime : undefined,
      } as unknown as FirebaseFirestore.DocumentSnapshot;
    }

    it('reuses a validated workout read and returns the actual stored result', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      vi.mocked(mockDocRef.get!).mockResolvedValueOnce(snapshot(online))
        .mockResolvedValueOnce(snapshot({ ...online, status: 'completed' }));
      const row = await repository.findVersionedById('parent/nested/w');
      const result = await repository.update('parent/nested/w', { status: 'completed' }, row);

      expect(mockDocRef.get).toHaveBeenCalledTimes(2);
      expect(mockDocRef.update).toHaveBeenCalledWith({ status: 'completed' }, { lastUpdateTime: version });
      expect(result?.status).toBe('completed');
      expect(mockCollection.doc).toHaveBeenCalledWith('parent/nested/w');
    });

    it('rechecks offline ownership if an update races with a new session', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      vi.mocked(mockDocRef.get!).mockResolvedValueOnce(snapshot(online))
        .mockResolvedValueOnce(snapshot(workoutData, {}));
      vi.mocked(mockDocRef.update!).mockRejectedValueOnce({ code: 9 });
      const row = await repository.findVersionedById('w');
      await expect(repository.update('w', { status: 'completed' }, row)).rejects.toThrow('Workout is managed');
      expect(mockDocRef.update).toHaveBeenCalledOnce();
    });

    it('does not apply a check to another workout or trust a caller-mutated offline flag', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      vi.mocked(mockDocRef.get!).mockResolvedValueOnce(snapshot(online, version, false))
        .mockResolvedValueOnce(snapshot(workoutData)).mockResolvedValueOnce(snapshot(workoutData));
      const other = await repository.findVersionedById('other');
      await expect(repository.update('w', { status: 'completed' }, other)).rejects.toThrow('Workout is managed');
      const same = await repository.findVersionedById('w');
      if (!same) throw new Error('Expected workout');
      delete same.workout.offline;
      await expect(repository.update('w', { status: 'completed' }, same)).rejects.toThrow('Workout is managed');
      expect(mockDocRef.update).not.toHaveBeenCalled();
    });

    it('keeps the original online update and final read after an intervening edit', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      vi.mocked(mockDocRef.get!).mockResolvedValueOnce(snapshot(online))
        .mockResolvedValueOnce(snapshot(online, {}))
        .mockResolvedValueOnce(snapshot({ ...online, scheduled_date: '2027-01-02', status: 'completed' }));
      vi.mocked(mockDocRef.update!).mockRejectedValueOnce({ code: 9 });
      const row = await repository.findVersionedById('w');
      const result = await repository.update('w', { status: 'completed' }, row);
      expect(mockDocRef.update).toHaveBeenCalledTimes(2);
      expect(mockDocRef.update).toHaveBeenLastCalledWith({ status: 'completed' });
      expect(result?.scheduled_date).toBe('2027-01-02');
    });

    it('returns missing if the document was deleted, and never retries an unrelated failure', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      vi.mocked(mockDocRef.get!).mockResolvedValueOnce(snapshot(online))
        .mockResolvedValueOnce(snapshot(null)).mockResolvedValueOnce(snapshot(online));
      const row = await repository.findVersionedById('w');
      vi.mocked(mockDocRef.update!).mockRejectedValueOnce({ code: 5 })
        .mockRejectedValueOnce({ code: 9 }).mockRejectedValueOnce({ code: 14 });
      const save = (): ReturnType<typeof repository.update> => repository.update('w', { status: 'completed' }, row);
      await expect(save()).resolves.toBeNull();
      await expect(save()).rejects.toEqual({ code: 9 });
      await expect(save()).rejects.toEqual({ code: 14 });
      expect(mockDocRef.update).toHaveBeenCalledTimes(3);
      expect(mockDocRef.get).toHaveBeenCalledTimes(3);
    });

    it('does not retry an acknowledged update when the readback fails', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      vi.mocked(mockDocRef.get!).mockResolvedValueOnce(snapshot(online)).mockRejectedValueOnce({ code: 9 });
      const row = await repository.findVersionedById('w');
      await expect(repository.update('w', { status: 'completed' }, row)).rejects.toEqual({ code: 9 });
      expect(mockDocRef.update).toHaveBeenCalledOnce();
    });

    it('preserves the second read of no-op updates and missing workouts', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      vi.mocked(mockDocRef.get!).mockResolvedValueOnce(snapshot(null))
        .mockResolvedValueOnce(snapshot(workoutData)).mockResolvedValueOnce(snapshot(online))
        .mockResolvedValueOnce(snapshot(workoutData));
      const row = await repository.findVersionedById('w');
      expect(row).toBeNull();
      await expect(repository.update('w', { status: 'completed' }, row)).rejects.toThrow('Workout is managed');
      const existing = await repository.findVersionedById('w');
      await expect(repository.update('w', {}, existing)).rejects.toThrow('Workout is managed');
      expect(mockDocRef.get).toHaveBeenCalledTimes(4);
    });

    it('parses additive offline state on workout reads', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('workout-1', workoutData)
      );

      const result = await repository.findById('workout-1');

      expect(result?.offline).toEqual(offline);
    });

    it('rejects legacy update, delete, and reschedule mutations for offline workouts', async () => {
      const repository = new WorkoutRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('workout-1', workoutData)
      );
      const transaction = {
        get: vi.fn().mockResolvedValue(createMockDoc('workout-1', workoutData)),
        update: vi.fn(),
      };
      (mockDb as Partial<Firestore>).runTransaction = vi.fn(
        async (callback: (tx: typeof transaction) => Promise<unknown>) => callback(transaction)
      ) as unknown as Firestore['runTransaction'];

      await expect(repository.update('workout-1', { status: 'completed' })).rejects.toThrow(
        'Workout is managed by an offline session'
      );
      await expect(repository.delete('workout-1')).rejects.toThrow(
        'Workout is managed by an offline session'
      );
      await expect(repository.reschedule('workout-1', '2026-12-30')).rejects.toThrow(
        'Workout is managed by an offline session'
      );
      expect(mockDocRef.update).not.toHaveBeenCalled();
      expect(mockDocRef.delete).not.toHaveBeenCalled();
    });
  });
});
