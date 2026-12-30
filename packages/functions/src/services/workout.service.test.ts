import { describe, it, expect, vi, beforeEach } from 'vitest';
import type { Firestore } from 'firebase-admin/firestore';
import type { VacationSnapshot } from '../types/vacation.js';
import { WorkoutService } from './workout.service.js';
import { WorkoutRepository } from '../repositories/workout.repository.js';
import { WorkoutSetRepository } from '../repositories/workout-set.repository.js';
import { PlanDayRepository } from '../repositories/plan-day.repository.js';
import { PlanDayExerciseRepository } from '../repositories/plan-day-exercise.repository.js';
import { ExerciseRepository } from '../repositories/exercise.repository.js';
import {
  createMockWorkoutRepository,
  createMockWorkoutSetRepository,
  createMockPlanDayRepository,
  createMockPlanDayExerciseRepository,
  createMockExerciseRepository,
  createWorkout,
  createPlanDay,
  createPlanDayExercise,
  createExercise,
  createWorkoutSet,
} from '../__tests__/utils/index.js';

// Mock all repositories
vi.mock('../repositories/workout.repository.js');
vi.mock('../repositories/workout-set.repository.js');
vi.mock('../repositories/plan-day.repository.js');
vi.mock('../repositories/plan-day-exercise.repository.js');
vi.mock('../repositories/exercise.repository.js');

describe('WorkoutService', () => {
  let service: WorkoutService;
  let mockWorkoutRepo: ReturnType<typeof createMockWorkoutRepository>;
  let mockWorkoutSetRepo: ReturnType<typeof createMockWorkoutSetRepository>;
  let mockPlanDayRepo: ReturnType<typeof createMockPlanDayRepository>;
  let mockPlanDayExerciseRepo: ReturnType<typeof createMockPlanDayExerciseRepository>;
  let mockExerciseRepo: ReturnType<typeof createMockExerciseRepository>;
  let currentVacation: VacationSnapshot;
  let readVacation: () => Promise<VacationSnapshot>;
  let vacationReads = 0;
  const fixedNow = new Date('2026-12-24T15:00:00.000Z');

  // Shared default overrides matching original inline factory/fixture defaults
  const workoutDefaults = {
    id: 'workout-1',
    mesocycle_id: 'meso-1',
    plan_day_id: 'plan-day-1',
    week_number: 1,
    scheduled_date: '2024-01-15',
    status: 'pending' as const,
    started_at: null,
    completed_at: null,
  };

  const workoutSetDefaults = {
    id: 'set-1',
    workout_id: 'workout-1',
    exercise_id: 'exercise-1',
    set_number: 1,
    target_reps: 8,
    target_weight: 100,
    actual_reps: null,
    actual_weight: null,
    status: 'pending' as const,
  };

  // Fixtures
  const mockPlanDay = createPlanDay({
    id: 'plan-day-1',
    plan_id: 'plan-1',
    day_of_week: 1,
    name: 'Push Day',
    sort_order: 0,
  });

  const mockExercise = createExercise({
    id: 'exercise-1',
    name: 'Bench Press',
    weight_increment: 5,
    is_custom: false,
    created_at: '2024-01-01T00:00:00Z',
    updated_at: '2024-01-01T00:00:00Z',
  });

  const mockPlanDayExercise = createPlanDayExercise({
    id: 'pde-1',
    plan_day_id: 'plan-day-1',
    exercise_id: 'exercise-1',
    sets: 3,
    reps: 8,
    weight: 100,
    rest_seconds: 90,
    sort_order: 0,
    min_reps: 8,
    max_reps: 12,
  });

  beforeEach(() => {
    currentVacation = {
      revision: 0,
      planningDate: '2026-12-24',
      planningTimeZone: 'America/New_York',
      verifiedAt: fixedNow.toISOString(),
      windows: [],
    };
    vacationReads = 0;
    readVacation = async () => {
      vacationReads += 1;
      return currentVacation;
    };

    mockWorkoutRepo = createMockWorkoutRepository();
    mockWorkoutSetRepo = createMockWorkoutSetRepository();
    mockPlanDayRepo = createMockPlanDayRepository();
    mockPlanDayExerciseRepo = createMockPlanDayExerciseRepository();
    mockExerciseRepo = createMockExerciseRepository();
    mockExerciseRepo.findByIds.mockResolvedValue(new Map());

    // Configure mock constructors
    vi.mocked(WorkoutRepository).mockImplementation(() => mockWorkoutRepo as unknown as WorkoutRepository);
    vi.mocked(WorkoutSetRepository).mockImplementation(() => mockWorkoutSetRepo as unknown as WorkoutSetRepository);
    vi.mocked(PlanDayRepository).mockImplementation(() => mockPlanDayRepo as unknown as PlanDayRepository);
    vi.mocked(PlanDayExerciseRepository).mockImplementation(() => mockPlanDayExerciseRepo as unknown as PlanDayExerciseRepository);
    vi.mocked(ExerciseRepository).mockImplementation(() => mockExerciseRepo as unknown as ExerciseRepository);

    service = new WorkoutService({} as Firestore, {
      now: () => fixedNow,
      readVacation,
    });
  });

  describe('getById', () => {
    it('should return null if workout is not found', async () => {
      mockWorkoutRepo.findById.mockResolvedValue(null);

      const result = await service.getById('non-existent');

      expect(result).toBeNull();
      expect(mockWorkoutRepo.findById).toHaveBeenCalledWith('non-existent');
    });

    it('should return workout with exercises grouped', async () => {
      const workout = createWorkout(workoutDefaults);
      const sets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', set_number: 2 }),
      ];

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([mockPlanDayExercise]);
      mockWorkoutSetRepo.findByWorkoutId.mockResolvedValue(sets);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([[mockExercise.id, mockExercise]]));

      const result = await service.getById('workout-1');

      expect(result).not.toBeNull();
      expect(result?.id).toBe('workout-1');
      expect(result?.plan_day_name).toBe('Push Day');
      expect(result?.exercises).toHaveLength(1);
      expect(result?.exercises[0]?.exercise_name).toBe('Bench Press');
      expect(result?.exercises[0]?.sets).toHaveLength(2);
      expect(mockPlanDayExerciseRepo.findByPlanDayId).toHaveBeenCalledTimes(1);
      expect(mockExerciseRepo.findByIds).toHaveBeenCalledTimes(1);
      expect(mockExerciseRepo.findByIds).toHaveBeenCalledWith(['exercise-1']);
    });

    it('uses recent performance first for pending targets and keeps recorded sets for removed exercises', async () => {
      const workout = createWorkout({ ...workoutDefaults, week_number: 5 });
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([mockPlanDayExercise]);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([[mockExercise.id, mockExercise]]));
      mockWorkoutRepo.findPreviousWeekWorkout.mockResolvedValue(
        createWorkout({ id: 'week-4', week_number: 4, status: 'completed' })
      );
      mockWorkoutRepo.findFirstForWeeks.mockResolvedValue(new Map([
        [1, createWorkout({ id: 'week-1', week_number: 1, status: 'skipped' })],
        [2, createWorkout({ id: 'week-2', week_number: 2, status: 'completed' })],
        [3, createWorkout({ id: 'week-3', week_number: 3, status: 'completed' })],
      ]));
      const priorSet = createWorkoutSet({
        ...workoutSetDefaults,
        status: 'completed',
        actual_weight: 110,
        actual_reps: 7,
      });
      mockWorkoutSetRepo.findByWorkoutId.mockImplementation(async (id: string) => {
        switch (id) {
          case 'workout-1':
            return [
              createWorkoutSet(workoutSetDefaults),
              createWorkoutSet({ ...workoutSetDefaults, id: 'removed-set', exercise_id: 'removed-exercise' }),
            ];
          default:
            return [{ ...priorSet, workout_id: id }];
        }
      });
      mockWorkoutSetRepo.findByWorkoutIds.mockResolvedValue(new Map([
        ['week-2', [{ ...priorSet, workout_id: 'week-2' }]],
        ['week-3', [{ ...priorSet, workout_id: 'week-3', actual_reps: 8 }]],
      ]));

      const result = await service.getById('workout-1');

      expect(result?.exercises[0]?.sets[0]?.target_weight).toBe(110);
      expect(result?.exercises[1]).toMatchObject({
        exercise_name: 'removed-exercise',
        rest_seconds: 60,
        sets: [{ id: 'removed-set' }],
      });
      expect(mockPlanDayExerciseRepo.findByPlanDayId).toHaveBeenCalledTimes(1);
      expect(mockPlanDayExerciseRepo.findByPlanDayId).toHaveBeenCalledWith('plan-day-1');
      expect(mockExerciseRepo.findByIds).toHaveBeenCalledTimes(1);
      expect(mockExerciseRepo.findByIds).toHaveBeenCalledWith(['exercise-1', 'removed-exercise']);
      expect(mockWorkoutSetRepo.findByWorkoutId).not.toHaveBeenCalledWith('week-1');
      expect(mockWorkoutRepo.findPreviousWeekWorkout).toHaveBeenCalledTimes(1);
      expect(mockWorkoutRepo.findFirstForWeeks).toHaveBeenCalledWith('meso-1', 'plan-day-1', [3, 2, 1]);
      expect(mockWorkoutSetRepo.findByWorkoutIds).toHaveBeenCalledWith(['week-3', 'week-2'], new Set(['exercise-1']));
    });

    it.each([105, 110])('skips older history if the best set hit minimum despite a miss at %i', async (weight) => {
      mockWorkoutRepo.findById.mockResolvedValue(createWorkout({ ...workoutDefaults, week_number: 5 }));
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([mockPlanDayExercise]);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([[mockExercise.id, mockExercise]]));
      mockWorkoutRepo.findPreviousWeekWorkout.mockResolvedValue(
        createWorkout({ id: 'week-4', week_number: 4, status: 'completed' })
      );
      const miss = createWorkoutSet({
        ...workoutSetDefaults, workout_id: 'week-4', status: 'completed', actual_weight: weight, actual_reps: 7,
      });
      mockWorkoutSetRepo.findByWorkoutId
        .mockResolvedValueOnce([createWorkoutSet(workoutSetDefaults)])
        .mockResolvedValueOnce([
          miss,
          { ...miss, id: 'second', set_number: 2, actual_weight: 110, actual_reps: 8, target_reps: 10 },
        ]);
      mockWorkoutRepo.findFirstForWeeks.mockResolvedValue(new Map());
      mockWorkoutSetRepo.findByWorkoutIds.mockResolvedValue(new Map());

      const result = await service.getById('workout-1');

      // First set supplies the target, best set supplies the actuals.
      expect(result?.exercises[0]?.sets[0]).toMatchObject({ target_weight: 110, target_reps: 9 });
      expect(mockWorkoutRepo.findFirstForWeeks).not.toHaveBeenCalled();
      expect(mockWorkoutSetRepo.findByWorkoutIds).not.toHaveBeenCalled();
    });

    it('does not load previous sets for a pending workout with only recorded or absent sets', async () => {
      mockWorkoutRepo.findById.mockResolvedValue(createWorkout({ ...workoutDefaults, week_number: 5 }));
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([
        mockPlanDayExercise, { ...mockPlanDayExercise, id: 'pde-2', exercise_id: 'exercise-2' },
      ]);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([
        [mockExercise.id, mockExercise], ['exercise-2', { ...mockExercise, id: 'exercise-2' }],
      ]));
      mockWorkoutRepo.findPreviousWeekWorkout.mockResolvedValue(
        createWorkout({ id: 'week-4', week_number: 4, status: 'completed' })
      );
      const recorded = createWorkoutSet({
        ...workoutSetDefaults, status: 'completed', actual_weight: 110, actual_reps: 8,
      });
      mockWorkoutSetRepo.findByWorkoutId.mockResolvedValue([recorded]);

      const result = await service.getById('workout-1');

      expect(result?.exercises.map((exercise) => exercise.sets)).toEqual([[recorded], []]);
      expect(mockWorkoutSetRepo.findByWorkoutId).toHaveBeenCalledTimes(1);
      expect(mockWorkoutSetRepo.findByWorkoutId).toHaveBeenCalledWith('workout-1');
    });

    it.each([
      { reps: 8, duration: 7, weight: 110, targetReps: 9 },
      { reps: 7, duration: 5, weight: 92.5, targetReps: 8 },
    ])('skips earlier history when last week met minimum reps or this week is deload ($duration weeks)', async ({
      reps, duration, weight, targetReps,
    }) => {
      mockWorkoutRepo.findById.mockResolvedValue(
        createWorkout({ ...workoutDefaults, week_number: 5, duration_weeks: duration })
      );
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([mockPlanDayExercise]);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([[mockExercise.id, mockExercise]]));
      mockWorkoutRepo.findPreviousWeekWorkout.mockResolvedValue(
        createWorkout({ id: 'week-4', week_number: 4, status: 'completed' })
      );
      mockWorkoutSetRepo.findByWorkoutId
        .mockResolvedValueOnce([createWorkoutSet(workoutSetDefaults)])
        .mockResolvedValueOnce([createWorkoutSet({
          ...workoutSetDefaults, workout_id: 'week-4', status: 'completed', actual_weight: 110, actual_reps: reps,
        })]);

      const result = await service.getById('workout-1');

      expect(result?.exercises[0]?.sets[0]).toMatchObject({ target_weight: weight, target_reps: targetReps });
      expect(mockWorkoutRepo.findPreviousWeekWorkout).toHaveBeenCalledTimes(1);
      expect(mockWorkoutRepo.findFirstForWeeks).not.toHaveBeenCalled();
      expect(mockWorkoutSetRepo.findByWorkoutIds).not.toHaveBeenCalled();
    });

    it('loads history only for the lift whose heaviest set missed, even with a missing week in between', async () => {
      mockWorkoutRepo.findById.mockResolvedValue(createWorkout({ ...workoutDefaults, week_number: 6 }));
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([
        mockPlanDayExercise, { ...mockPlanDayExercise, id: 'pde-2', exercise_id: 'exercise-2', min_reps: 6 },
      ]);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([
        [mockExercise.id, mockExercise], ['exercise-2', { ...mockExercise, id: 'exercise-2' }],
      ]));
      mockWorkoutRepo.findPreviousWeekWorkout.mockResolvedValue(
        createWorkout({ id: 'week-5', week_number: 5, status: 'completed' })
      );
      const failedSet = createWorkoutSet({
        ...workoutSetDefaults, status: 'completed', actual_weight: 110, actual_reps: 7,
      });
      mockWorkoutSetRepo.findByWorkoutId
        .mockResolvedValueOnce([
          createWorkoutSet(workoutSetDefaults),
          createWorkoutSet({ ...workoutSetDefaults, id: 'other', exercise_id: 'exercise-2' }),
        ])
        .mockResolvedValueOnce([
          { ...failedSet, workout_id: 'week-5', actual_weight: 105, actual_reps: 12 },
          { ...failedSet, workout_id: 'week-5', id: 'heaviest', set_number: 2 },
          { ...failedSet, workout_id: 'week-5', id: 'other-previous', exercise_id: 'exercise-2' },
        ]);
      mockWorkoutRepo.findFirstForWeeks.mockResolvedValue(new Map([
        [3, createWorkout({ id: 'week-3', week_number: 3, status: 'completed' })],
      ]));
      mockWorkoutSetRepo.findByWorkoutIds.mockResolvedValue(new Map([
        ['week-3', [{ ...failedSet, workout_id: 'week-3' }]],
      ]));

      const result = await service.getById('workout-1');

      expect(result?.exercises[0]?.sets[0]).toMatchObject({ target_weight: 105, target_reps: 8 });
      expect(result?.exercises[1]?.sets[0]).toMatchObject({ target_weight: 110, target_reps: 8 });
      expect(mockWorkoutRepo.findFirstForWeeks).toHaveBeenCalledWith('meso-1', 'plan-day-1', [4, 3, 2, 1]);
      expect(mockWorkoutSetRepo.findByWorkoutIds).toHaveBeenCalledWith(['week-3'], new Set(['exercise-1']));
    });

    it('should sort sets by set_number within each exercise', async () => {
      const workout = createWorkout(workoutDefaults);
      const sets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-3', set_number: 3 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', set_number: 2 }),
      ];

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([mockPlanDayExercise]);
      mockWorkoutSetRepo.findByWorkoutId.mockResolvedValue(sets);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([[mockExercise.id, mockExercise]]));

      const result = await service.getById('workout-1');

      expect(result?.exercises[0]?.sets[0]?.set_number).toBe(1);
      expect(result?.exercises[0]?.sets[1]?.set_number).toBe(2);
      expect(result?.exercises[0]?.sets[2]?.set_number).toBe(3);
    });

    it('should count completed sets correctly', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'in_progress' });
      const sets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1, status: 'completed', actual_reps: 8, actual_weight: 100 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', set_number: 2, status: 'completed', actual_reps: 8, actual_weight: 100 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-3', set_number: 3, status: 'pending' }),
      ];

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([mockPlanDayExercise]);
      mockWorkoutSetRepo.findByWorkoutId.mockResolvedValue(sets);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([[mockExercise.id, mockExercise]]));

      const result = await service.getById('workout-1');

      expect(result?.exercises[0]?.completed_sets).toBe(2);
      expect(result?.exercises[0]?.total_sets).toBe(3);
    });
  });

  describe('getTodaysWorkout', () => {
    it('returns null when there is no in-progress or pending workout on the local date', async () => {
      mockWorkoutRepo.findByStatus.mockResolvedValue([]);
      mockWorkoutRepo.findByDate.mockResolvedValue([]);

      const result = await service.getTodaysWorkout('2026-12-24');

      expect(result).toBeNull();
      expect(mockWorkoutRepo.findByDate).toHaveBeenCalledWith('2026-12-24');
    });

    it('returns the pending workout scheduled for the supplied local date with exercises', async () => {
      const workout = createWorkout({ ...workoutDefaults, scheduled_date: '2026-12-24' });
      const sets = [createWorkoutSet(workoutSetDefaults)];

      mockWorkoutRepo.findByStatus.mockResolvedValue([]);
      mockWorkoutRepo.findByDate.mockResolvedValue([workout]);
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([mockPlanDayExercise]);
      mockWorkoutSetRepo.findByWorkoutId.mockResolvedValue(sets);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([[mockExercise.id, mockExercise]]));

      const result = await service.getTodaysWorkout('2026-12-24');

      expect(result?.id).toBe('workout-1');
      expect(result?.exercises).toHaveLength(1);
    });

    it("does not return a future pending workout as today's workout", async () => {
      mockWorkoutRepo.findByStatus.mockResolvedValue([]);
      mockWorkoutRepo.findByDate.mockResolvedValue([]);

      const result = await service.getTodaysWorkout('2026-12-24');

      expect(result).toBeNull();
      expect(mockWorkoutRepo.findByDate).toHaveBeenCalledWith('2026-12-24');
    });

    it('rejects impossible local dates before querying a workout identity', async () => {
      await expect(service.getTodaysWorkout('2026-02-30')).rejects.toThrow('Workout date must use YYYY-MM-DD.');
      expect(mockWorkoutRepo.findByDate).not.toHaveBeenCalled();
      expect(mockWorkoutRepo.findByStatus).not.toHaveBeenCalled();
    });

    it('prioritizes the exact in-progress workout over a pending workout today', async () => {
      const inProgressWorkout = createWorkout({
        ...workoutDefaults,
        id: 'workout-in-progress',
        scheduled_date: '2026-12-22',
        status: 'in_progress',
        started_at: '2026-12-22T10:00:00Z',
      });
      const sets = [createWorkoutSet({ ...workoutSetDefaults, workout_id: 'workout-in-progress' })];

      mockWorkoutRepo.findByStatus.mockResolvedValue([inProgressWorkout]);
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([mockPlanDayExercise]);
      mockWorkoutSetRepo.findByWorkoutId.mockResolvedValue(sets);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([[mockExercise.id, mockExercise]]));

      const result = await service.getTodaysWorkout('2026-12-24');

      expect(result?.id).toBe('workout-in-progress');
      expect(result?.status).toBe('in_progress');
      expect(mockWorkoutRepo.findByDate).not.toHaveBeenCalled();
      expect(vacationReads).toBe(0);
    });

    it('excludes paused pending work from the default today selection', async () => {
      const pausedWorkout = createWorkout({ ...workoutDefaults, id: 'paused-today', scheduled_date: '2026-12-24' });
      currentVacation = {
        ...currentVacation,
        revision: 4,
        windows: [
          {
            id: 'vacation-1',
            startDate: '2026-12-24',
            lastAwayDate: '2026-12-26',
            scopes: ['training'],
          },
        ],
      };
      mockWorkoutRepo.findByStatus.mockResolvedValue([]);
      mockWorkoutRepo.findByDate.mockResolvedValue([pausedWorkout]);

      const result = await service.getTodaysWorkout('2026-12-24');

      expect(result).toBeNull();
      expect(mockWorkoutRepo.findByDate).not.toHaveBeenCalled();
    });

    it('uses the verified planning date instead of a client local date while a policy exists', async () => {
      currentVacation = {
        ...currentVacation,
        revision: 5,
        planningDate: '2026-12-24',
        windows: [
          {
            id: 'vacation-5',
            startDate: '2026-12-24',
            lastAwayDate: '2026-12-26',
            scopes: ['training'],
          },
        ],
      };
      mockWorkoutRepo.findByStatus.mockResolvedValue([]);

      const result = await service.getTodaysWorkout('2026-12-27');

      expect(result).toBeNull();
      expect(mockWorkoutRepo.findByDate).not.toHaveBeenCalled();
    });
  });

  describe('getScheduledWorkouts', () => {
    it('returns exact pending and in-progress identities inside inclusive local date bounds', async () => {
      const pendingToday = createWorkout({ ...workoutDefaults, id: 'today', scheduled_date: '2026-12-24' });
      const pendingNext = createWorkout({ ...workoutDefaults, id: 'tomorrow', scheduled_date: '2026-12-25' });
      const outside = createWorkout({ ...workoutDefaults, id: 'later', scheduled_date: '2027-01-10' });
      const inProgress = createWorkout({ ...workoutDefaults, id: 'active', status: 'in_progress', scheduled_date: '2026-12-23' });
      const activeToday = createWorkout({ ...inProgress, id: 'continuation', scheduled_date: '2026-12-24' });
      mockWorkoutRepo.findOutstanding.mockResolvedValue([pendingNext, pendingToday, outside, inProgress, activeToday]);

      const result = await service.getScheduledWorkouts('2026-12-24', '2026-12-25');

      expect(mockWorkoutRepo.findOutstanding).toHaveBeenCalledWith({ startDate: '2026-12-24', endDate: '2026-12-25' });
      expect(result.map(({ id }) => id)).toEqual(['continuation', 'today', 'tomorrow']);
    });

    it('keeps paused pending candidates visible with explicit pause metadata', async () => {
      const paused = createWorkout({ ...workoutDefaults, id: 'paused', scheduled_date: '2026-12-24' });
      currentVacation = {
        ...currentVacation,
        revision: 5,
        windows: [
          {
            id: 'vacation-2',
            startDate: '2026-12-24',
            lastAwayDate: '2026-12-26',
            scopes: ['training'],
          },
        ],
      };
      mockWorkoutRepo.findOutstanding.mockResolvedValue([paused]);

      const result = await service.getScheduledWorkouts('2026-12-24', '2026-12-26');

      expect(result).toHaveLength(1);
      expect(result[0]).toMatchObject({
        id: 'paused',
        status: 'pending',
        vacation_pause: {
          windowId: 'vacation-2',
          revision: 5,
          scope: 'training',
        },
      });
    });

    it('rejects impossible schedule boundaries', async () => {
      await expect(service.getScheduledWorkouts('2026-02-30', '2026-03-02')).rejects.toThrow(
        'Workout schedule dates must use an ordered YYYY-MM-DD range.'
      );
      expect(mockWorkoutRepo.findOutstanding).not.toHaveBeenCalled();
      expect(mockWorkoutRepo.findByStatus).not.toHaveBeenCalled();
    });
  });

  describe('start', () => {
    it('should throw error if workout not found', async () => {
      mockWorkoutRepo.findById.mockResolvedValue(null);

      await expect(service.start('non-existent')).rejects.toThrow(
        'Workout with id non-existent not found'
      );
    });

    it('should throw error if workout is already in progress', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'in_progress' });
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(service.start('workout-1')).rejects.toThrow(
        'Workout is already in progress'
      );
    });

    it('should throw error if workout is completed', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'completed' });
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(service.start('workout-1')).rejects.toThrow(
        'Cannot start a completed workout'
      );
    });

    it('should throw error if workout is skipped', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'skipped' });
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(service.start('workout-1')).rejects.toThrow(
        'Cannot start a skipped workout'
      );
    });

    it('should transition pending workout to in_progress', async () => {
      const workout = createWorkout(workoutDefaults);
      const updatedWorkout = createWorkout({
        ...workoutDefaults,
        status: 'in_progress',
        started_at: '2024-01-15T10:00:00Z',
      });

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findVersionedByWorkoutId.mockResolvedValue([]);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([]);
      mockWorkoutRepo.startAtomically.mockResolvedValue(updatedWorkout);

      const result = await service.start('workout-1');

      expect(result.status).toBe('in_progress');
      expect(mockWorkoutRepo.startAtomically).toHaveBeenCalledWith(
        'workout-1',
        expect.any(String) as unknown as string,
        expect.any(Function) as unknown as () => Promise<void>
      );
    });

    it('should set started_at timestamp when starting', async () => {
      const workout = createWorkout(workoutDefaults);
      const updatedWorkout = createWorkout({
        ...workoutDefaults,
        status: 'in_progress',
        started_at: '2024-01-15T10:00:00Z',
      });

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findVersionedByWorkoutId.mockResolvedValue([]);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([]);
      mockWorkoutRepo.startAtomically.mockResolvedValue(updatedWorkout);

      await service.start('workout-1');

      const updateCalls = mockWorkoutRepo.startAtomically.mock.calls as [string, string, () => Promise<void>][];
      expect(updateCalls.length).toBeGreaterThan(0);
      const firstCall = updateCalls[0];
      if (!firstCall) throw new Error('Expected first call');
      expect(typeof firstCall[1]).toBe('string');
    });

    it('should apply dynamic progression to pending sets', async () => {
      const workout = createWorkout({ ...workoutDefaults, week_number: 2 });
      const previousWorkout = createWorkout({
        ...workoutDefaults,
        id: 'prev-workout',
        week_number: 1,
        status: 'completed',
      });
      const previousSets = [
        createWorkoutSet({
          ...workoutSetDefaults,
          workout_id: 'prev-workout',
          status: 'completed',
          actual_reps: 10,
          actual_weight: 100,
        }),
      ];
      const current = { set: createWorkoutSet(workoutSetDefaults), updateTime: 'v1' };
      const updatedWorkout = createWorkout({
        ...workoutDefaults,
        status: 'in_progress',
        started_at: '2024-01-15T10:00:00Z',
      });

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutRepo.findPreviousWeekWorkout.mockResolvedValue(previousWorkout);
      mockWorkoutSetRepo.findByWorkoutId.mockResolvedValue(previousSets);
      mockWorkoutSetRepo.findVersionedByWorkoutId.mockResolvedValue([current]);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([mockPlanDayExercise]);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([[mockExercise.id, mockExercise]]));
      mockWorkoutRepo.startAtomically.mockResolvedValue(updatedWorkout);

      await service.start('workout-1');

      expect(mockWorkoutSetRepo.updateKnownSet).toHaveBeenCalledWith(current, {
        target_weight: 100, target_reps: 9,
      });
      expect(mockWorkoutRepo.startAtomically).toHaveBeenCalled();
    });

    it('should throw error if update fails', async () => {
      const workout = createWorkout(workoutDefaults);

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findVersionedByWorkoutId.mockResolvedValue([]);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([]);
      mockWorkoutRepo.startAtomically.mockResolvedValue(null);

      await expect(service.start('workout-1')).rejects.toThrow(
        'Failed to update workout with id workout-1'
      );
    });

    it('requires explicit opt-in for an exact paused workout on the planning date', async () => {
      const pausedWorkout = createWorkout({
        ...workoutDefaults,
        scheduled_date: '2026-12-24',
      });
      currentVacation = {
        ...currentVacation,
        revision: 7,
        windows: [
          { id: 'vacation-3', startDate: '2026-12-24', lastAwayDate: '2026-12-26', scopes: ['training'] },
        ],
      };
      mockWorkoutRepo.findById.mockResolvedValue(pausedWorkout);

      await expect(service.start('workout-1')).rejects.toMatchObject({
        statusCode: 409,
        details: { currentRevision: 7 },
      });
      expect(mockWorkoutRepo.startAtomically).not.toHaveBeenCalled();

      mockWorkoutSetRepo.findVersionedByWorkoutId.mockResolvedValue([]);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([]);
      mockWorkoutRepo.startAtomically.mockResolvedValue({
        ...pausedWorkout,
        status: 'in_progress',
        started_at: fixedNow.toISOString(),
      });
      const result = await service.start('workout-1', {
        allowPaused: true,
        expectedVacationRevision: 7,
      });
      expect(result.status).toBe('in_progress');
      expect(mockWorkoutRepo.startAtomically).toHaveBeenCalledOnce();
    });

    it('rejects starting a future workout even with paused opt-in', async () => {
      const futureWorkout = createWorkout({ ...workoutDefaults, scheduled_date: '2026-12-25' });
      currentVacation = {
        ...currentVacation,
        revision: 2,
        windows: [
          { id: 'vacation-4', startDate: '2026-12-25', lastAwayDate: '2026-12-27', scopes: ['training'] },
        ],
      };
      mockWorkoutRepo.findById.mockResolvedValue(futureWorkout);

      await expect(service.start('workout-1', { allowPaused: true })).rejects.toMatchObject({
        statusCode: 409,
      });
      expect(mockWorkoutRepo.startAtomically).not.toHaveBeenCalled();
    });

    it('rechecks the vacation revision inside the start transaction', async () => {
      const workout = createWorkout({ ...workoutDefaults, scheduled_date: '2026-12-24' });
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findVersionedByWorkoutId.mockResolvedValue([]);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([]);
      mockWorkoutRepo.startAtomically.mockImplementation(
        async (
          _id: string,
          _startedAt: string,
          guard: (transaction: unknown, current: typeof workout) => Promise<void>
        ) => {
          currentVacation = {
            ...currentVacation,
            revision: 8,
            windows: [
              { id: 'vacation-race', startDate: '2026-12-24', lastAwayDate: '2026-12-25', scopes: ['training'] },
            ],
          };
          await guard({}, workout);
          return workout;
        }
      );

      await expect(service.start('workout-1')).rejects.toMatchObject({
        statusCode: 409,
        details: { currentRevision: 8 },
      });
      expect(mockWorkoutRepo.startAtomically).toHaveBeenCalledOnce();
    });
  });

  describe('complete', () => {
    it('should throw error if workout not found', async () => {
      mockWorkoutRepo.findVersionedById.mockResolvedValue(null);

      await expect(service.complete('non-existent')).rejects.toThrow(
        'Workout with id non-existent not found'
      );
    });

    it('should throw error if workout is pending', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'pending' });
      mockWorkoutRepo.findVersionedById.mockResolvedValue({ workout, snapshot: 'validated' });

      await expect(service.complete('workout-1')).rejects.toThrow(
        'Cannot complete a workout that has not been started'
      );
    });

    it('should throw error if workout is already completed', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'completed' });
      mockWorkoutRepo.findVersionedById.mockResolvedValue({ workout, snapshot: 'validated' });

      await expect(service.complete('workout-1')).rejects.toThrow(
        'Workout is already completed'
      );
    });

    it('should throw error if workout is skipped', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'skipped' });
      mockWorkoutRepo.findVersionedById.mockResolvedValue({ workout, snapshot: 'validated' });

      await expect(service.complete('workout-1')).rejects.toThrow(
        'Cannot complete a skipped workout'
      );
    });

    it('should transition in_progress workout to completed', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'in_progress', started_at: '2024-01-15T10:00:00Z' });
      const completedWorkout = createWorkout({
        ...workoutDefaults,
        status: 'completed',
        started_at: '2024-01-15T10:00:00Z',
        completed_at: '2024-01-15T11:00:00Z',
      });

      mockWorkoutRepo.findVersionedById.mockResolvedValue({ workout, snapshot: 'validated' });
      mockWorkoutRepo.update.mockResolvedValue(completedWorkout);

      const result = await service.complete('workout-1');

      expect(result.status).toBe('completed');
      expect(mockWorkoutRepo.update).toHaveBeenCalledWith('workout-1', expect.objectContaining({
        status: 'completed',
        completed_at: expect.any(String) as unknown as string,
      }), expect.objectContaining({ snapshot: 'validated' }));
    });

    it('should set completed_at timestamp', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'in_progress', started_at: '2024-01-15T10:00:00Z' });
      const completedWorkout = createWorkout({
        ...workoutDefaults,
        status: 'completed',
        completed_at: '2024-01-15T11:00:00Z',
      });

      mockWorkoutRepo.findVersionedById.mockResolvedValue({ workout, snapshot: 'validated' });
      mockWorkoutRepo.update.mockResolvedValue(completedWorkout);

      await service.complete('workout-1');

      const updateCalls = mockWorkoutRepo.update.mock.calls as [string, { completed_at?: string }][];
      expect(updateCalls.length).toBeGreaterThan(0);
      const firstCall = updateCalls[0];
      if (!firstCall) throw new Error('Expected first call');
      const updateData = firstCall[1];
      expect(updateData).toHaveProperty('completed_at');
      expect(typeof updateData.completed_at).toBe('string');
    });

    it('should throw error if update fails', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'in_progress', started_at: '2024-01-15T10:00:00Z' });

      mockWorkoutRepo.findVersionedById.mockResolvedValue({ workout, snapshot: 'validated' });
      mockWorkoutRepo.update.mockResolvedValue(null);

      await expect(service.complete('workout-1')).rejects.toThrow(
        'Failed to update workout with id workout-1'
      );
    });
  });

  describe('skip', () => {
    it('should throw error if workout not found', async () => {
      mockWorkoutRepo.findById.mockResolvedValue(null);

      await expect(service.skip('non-existent')).rejects.toThrow(
        'Workout with id non-existent not found'
      );
    });

    it('should throw error if workout is completed', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'completed' });
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(service.skip('workout-1')).rejects.toThrow(
        'Cannot skip a completed workout'
      );
    });

    it('should throw error if workout is already skipped', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'skipped' });
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(service.skip('workout-1')).rejects.toThrow(
        'Workout is already skipped'
      );
    });

    it('should transition pending workout to skipped', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'pending' });
      const skippedWorkout = createWorkout({ ...workoutDefaults, status: 'skipped' });

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findVersionedByWorkoutId.mockResolvedValue([]);
      mockWorkoutRepo.update.mockResolvedValue(skippedWorkout);

      const result = await service.skip('workout-1');

      expect(result.status).toBe('skipped');
      expect(mockWorkoutRepo.update).toHaveBeenCalledWith('workout-1', { status: 'skipped' });
    });

    it('should transition in_progress workout to skipped', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'in_progress', started_at: '2024-01-15T10:00:00Z' });
      const skippedWorkout = createWorkout({ ...workoutDefaults, status: 'skipped' });

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findVersionedByWorkoutId.mockResolvedValue([]);
      mockWorkoutRepo.update.mockResolvedValue(skippedWorkout);

      const result = await service.skip('workout-1');

      expect(result.status).toBe('skipped');
    });

    it('should mark all pending sets as skipped', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'pending' });
      const pendingSets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', status: 'pending' }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', status: 'pending' }),
      ];
      const skippedWorkout = createWorkout({ ...workoutDefaults, status: 'skipped' });

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      const versions = pendingSets.map((set) => ({ set, updateTime: 'v1' }));
      mockWorkoutSetRepo.findVersionedByWorkoutId.mockResolvedValue(versions);
      mockWorkoutRepo.update.mockResolvedValue(skippedWorkout);

      await service.skip('workout-1');

      expect(mockWorkoutSetRepo.updateKnownSet).toHaveBeenCalledTimes(2);
      expect(mockWorkoutSetRepo.updateKnownSet).toHaveBeenNthCalledWith(1, versions[0], { status: 'skipped' });
      expect(mockWorkoutSetRepo.updateKnownSet).toHaveBeenNthCalledWith(2, versions[1], { status: 'skipped' });
    });

    it('should not modify already completed sets when skipping', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'in_progress', started_at: '2024-01-15T10:00:00Z' });
      const mixedSets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', status: 'completed', actual_reps: 8, actual_weight: 100 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', status: 'pending' }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-3', status: 'pending' }),
      ];
      const skippedWorkout = createWorkout({ ...workoutDefaults, status: 'skipped' });

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      const versions = mixedSets.map((set) => ({ set, updateTime: 'v1' }));
      mockWorkoutSetRepo.findVersionedByWorkoutId.mockResolvedValue(versions);
      mockWorkoutRepo.update.mockResolvedValue(skippedWorkout);

      await service.skip('workout-1');

      expect(mockWorkoutSetRepo.updateKnownSet).toHaveBeenCalledTimes(2);
      expect(mockWorkoutSetRepo.updateKnownSet).not.toHaveBeenCalledWith(versions[0], expect.anything());
    });

    it('stops skipping sets on the first write error before changing workout status', async () => {
      mockWorkoutRepo.findById.mockResolvedValue(createWorkout(workoutDefaults));
      const rows = ['a', 'b', 'c'].map((id) => ({
        set: createWorkoutSet({ ...workoutSetDefaults, id }), updateTime: 'v1',
      }));
      mockWorkoutSetRepo.findVersionedByWorkoutId.mockResolvedValue(rows);
      mockWorkoutSetRepo.updateKnownSet
        .mockResolvedValueOnce(undefined)
        .mockRejectedValueOnce(new Error('failed set update'));

      await expect(service.skip('workout-1')).rejects.toThrow('failed set update');

      expect(mockWorkoutSetRepo.updateKnownSet).toHaveBeenCalledTimes(2);
      expect(mockWorkoutRepo.update).not.toHaveBeenCalled();
    });

    it('should throw error if update fails', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'pending' });

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findVersionedByWorkoutId.mockResolvedValue([]);
      mockWorkoutRepo.update.mockResolvedValue(null);

      await expect(service.skip('workout-1')).rejects.toThrow(
        'Failed to update workout with id workout-1'
      );
    });
  });

  describe('calculateWarmupSets', () => {
    it('should return 2 warmup sets at 40% and 60% of working weight', () => {
      const result = WorkoutService.calculateWarmupSets(100, 8);

      expect(result).toHaveLength(2);
      expect(result[0]).toEqual({ warmup_number: 1, target_weight: 40, target_reps: 8 });
      expect(result[1]).toEqual({ warmup_number: 2, target_weight: 60, target_reps: 8 });
    });

    it('should round warmup weights to nearest 2.5 lbs', () => {
      // 135 * 0.4 = 54 → 54/2.5 = 21.6 → round(21.6) = 22 → 22*2.5 = 55
      // 135 * 0.6 = 81 → 81/2.5 = 32.4 → round(32.4) = 32 → 32*2.5 = 80
      const result = WorkoutService.calculateWarmupSets(135, 10);

      expect(result[0]?.target_weight).toBe(55);
      expect(result[1]?.target_weight).toBe(80);
    });

    it('should return empty array when working weight is 20 or less', () => {
      expect(WorkoutService.calculateWarmupSets(20, 8)).toEqual([]);
      expect(WorkoutService.calculateWarmupSets(15, 8)).toEqual([]);
      expect(WorkoutService.calculateWarmupSets(0, 8)).toEqual([]);
    });

    it('should return warmup sets when working weight is just above threshold', () => {
      const result = WorkoutService.calculateWarmupSets(25, 8);

      expect(result).toHaveLength(2);
      expect(result[0]?.target_weight).toBe(10);
      expect(result[1]?.target_weight).toBe(15);
    });

    it('should use target reps from working set', () => {
      const result = WorkoutService.calculateWarmupSets(200, 12);

      expect(result[0]?.target_reps).toBe(12);
      expect(result[1]?.target_reps).toBe(12);
    });

    it('should handle non-round working weights', () => {
      // 67.5 * 0.4 = 27 → rounds to 27.5
      // 67.5 * 0.6 = 40.5 → rounds to 40
      const result = WorkoutService.calculateWarmupSets(67.5, 8);

      expect(result[0]?.target_weight).toBe(27.5);
      expect(result[1]?.target_weight).toBe(40);
    });
  });

  describe('warmup sets in getById response', () => {
    it('should include warmup_sets on each exercise', async () => {
      const workout = createWorkout(workoutDefaults);
      const sets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1, target_weight: 100 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', set_number: 2, target_weight: 100 }),
      ];

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([mockPlanDayExercise]);
      mockWorkoutSetRepo.findByWorkoutId.mockResolvedValue(sets);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([[mockExercise.id, mockExercise]]));

      const result = await service.getById('workout-1');

      expect(result?.exercises[0]?.warmup_sets).toHaveLength(2);
      expect(result?.exercises[0]?.warmup_sets[0]?.target_weight).toBe(40);
      expect(result?.exercises[0]?.warmup_sets[1]?.target_weight).toBe(60);
    });

    it('should not include warmup_sets for low-weight exercises', async () => {
      // Use in_progress to avoid dynamic progression overriding target_weight
      const workout = createWorkout({ ...workoutDefaults, status: 'in_progress' });
      const sets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1, target_weight: 15 }),
      ];

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([mockPlanDayExercise]);
      mockWorkoutSetRepo.findByWorkoutId.mockResolvedValue(sets);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([[mockExercise.id, mockExercise]]));

      const result = await service.getById('workout-1');

      expect(result?.exercises[0]?.warmup_sets).toEqual([]);
    });

    it('should not count warmup sets in total_sets or completed_sets', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'in_progress' });
      const sets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1, status: 'completed', actual_reps: 8, actual_weight: 100 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', set_number: 2, status: 'pending' }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-3', set_number: 3, status: 'pending' }),
      ];

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([mockPlanDayExercise]);
      mockWorkoutSetRepo.findByWorkoutId.mockResolvedValue(sets);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([[mockExercise.id, mockExercise]]));

      const result = await service.getById('workout-1');

      // total_sets and completed_sets should only count working sets
      expect(result?.exercises[0]?.total_sets).toBe(3);
      expect(result?.exercises[0]?.completed_sets).toBe(1);
      // warmup_sets is a separate array
      expect(result?.exercises[0]?.warmup_sets).toHaveLength(2);
    });
  });

  describe('offline fencing and session-local order', () => {
    const offline = {
      attemptId: 'attempt-1',
      writerId: 'phone-1',
      writerGeneration: 1,
      revision: 2,
      status: 'active' as const,
      packageId: 'a'.repeat(64),
      startedAt: '2026-12-29T12:05:00.000Z',
      exerciseOrder: ['exercise-2', 'exercise-1'],
    };

    it('rejects legacy start, complete, and skip while an offline session exists', async () => {
      const workout = createWorkout({
        ...workoutDefaults,
        status: 'in_progress',
        offline,
      });
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutRepo.findVersionedById.mockResolvedValue({ workout, snapshot: 'checked' });

      await expect(service.start('workout-1')).rejects.toThrow(
        'Workout is managed by an offline session'
      );
      await expect(service.complete('workout-1')).rejects.toThrow(
        'Workout is managed by an offline session'
      );
      await expect(service.skip('workout-1')).rejects.toThrow(
        'Workout is managed by an offline session'
      );
      expect(mockWorkoutRepo.update).not.toHaveBeenCalled();
      expect(mockWorkoutSetRepo.update).not.toHaveBeenCalled();
      expect(mockWorkoutSetRepo.updateKnownSet).not.toHaveBeenCalled();
    });

    it('orders exercises using the session-local offline order', async () => {
      const workout = createWorkout({
        ...workoutDefaults,
        status: 'in_progress',
        offline,
      });
      const secondExercise = createExercise({ id: 'exercise-2', name: 'Row' });
      const secondPlanDayExercise = createPlanDayExercise({
        ...mockPlanDayExercise,
        id: 'pde-2',
        exercise_id: 'exercise-2',
        sort_order: 1,
      });
      const sets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', exercise_id: 'exercise-1' }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', exercise_id: 'exercise-2' }),
      ];
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockPlanDayRepo.findById.mockResolvedValue(mockPlanDay);
      mockPlanDayExerciseRepo.findByPlanDayId.mockResolvedValue([
        mockPlanDayExercise,
        secondPlanDayExercise,
      ]);
      mockWorkoutSetRepo.findByWorkoutId.mockResolvedValue(sets);
      mockExerciseRepo.findByIds.mockResolvedValue(new Map([
        [mockExercise.id, mockExercise],
        [secondExercise.id, secondExercise],
      ]));

      const result = await service.getById('workout-1');

      expect(result?.exercises.map((exercise) => exercise.exercise_id)).toEqual([
        'exercise-2',
        'exercise-1',
      ]);
    });
  });
});
