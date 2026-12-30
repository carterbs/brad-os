import { beforeEach, describe, it, expect, vi } from 'vitest';
import {
  createMockPlanDayRepository,
  createMockMesocycleRepository,
  createMockPlanRepository,
  createMockWorkoutRepository,
  createMockWorkoutSetRepository,
} from '../__tests__/utils/index.js';

const mockWorkoutRepo = createMockWorkoutRepository();
const mockPlanDayRepo = createMockPlanDayRepository();
const mockWorkoutSetRepo = createMockWorkoutSetRepository();
const mockMesocycleRepo = createMockMesocycleRepository();
const mockPlanRepo = createMockPlanRepository();
const vacationState = vi.hoisted(() => ({
  snapshot: {
    revision: 0,
    planningDate: '2026-02-10',
    planningTimeZone: 'America/New_York',
    verifiedAt: '2026-02-10T12:00:00.000Z',
    windows: [] as Array<{ id: string; startDate: string; lastAwayDate: string; scopes: Array<'training' | 'meals'> }>,
  },
}));

// Mock modules — getters return our mock objects
vi.mock('../repositories/index.js', () => ({
  getWorkoutRepository: (): typeof mockWorkoutRepo => mockWorkoutRepo,
  getPlanRepository: (): typeof mockPlanRepo => mockPlanRepo,
  getMesocycleRepository: (): typeof mockMesocycleRepo => mockMesocycleRepo,
  getPlanDayRepository: (): typeof mockPlanDayRepo => mockPlanDayRepo,
  getWorkoutSetRepository: (): typeof mockWorkoutSetRepo => mockWorkoutSetRepo,
}));

vi.mock('../firebase.js', () => ({
  getFirestoreDb: vi.fn(),
}));
vi.mock('./vacation.service.js', async (importOriginal) => {
  const actual = await importOriginal<typeof import('./vacation.service.js')>();
  return { ...actual, readVacationSnapshot: async () => vacationState.snapshot };
});

// Import AFTER all vi.mock() calls
import { buildLiftingContext, buildLiftingSchedule, buildMesocycleContext } from './lifting-context.service.js';
import {
  createWorkout,
  createWorkoutSet,
  createPlanDay,
  createPlan,
  createMesocycle,
} from '../__tests__/utils/fixtures.js';

function mockPlanDay(id: string, name: string): void {
  mockPlanDayRepo.findByIds.mockResolvedValue(new Map([[id, createPlanDay({ id, name })]]));
}

beforeEach(() => {
  mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([]);
  mockWorkoutRepo.findByDate.mockResolvedValue([]);
  mockPlanDayRepo.findByIds.mockResolvedValue(new Map());
  mockWorkoutSetRepo.findByWorkoutIds.mockResolvedValue(new Map());
  vacationState.snapshot = {
    revision: 0,
    planningDate: '2026-02-10',
    planningTimeZone: 'America/New_York',
    verifiedAt: '2026-02-10T12:00:00.000Z',
    windows: [],
  };
});

describe('buildLiftingContext', () => {

  it('should return empty array when no completed workouts', async () => {
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([]);
    const result = await buildLiftingContext(0);
    expect(result).toEqual([]);
    expect(mockPlanDayRepo.findByIds).not.toHaveBeenCalled();
    expect(mockWorkoutSetRepo.findByWorkoutIds).not.toHaveBeenCalled();
  });

  it('should pass timezoneOffset to findCompletedInDateRange', async () => {
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([]);
    await buildLiftingContext(-300);
    expect(mockWorkoutRepo.findCompletedInDateRange).toHaveBeenCalledWith(
      expect.any(String),
      expect.any(String),
      -300,
    );
  });

  it('should query a 7-day date range', async () => {
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([]);
    await buildLiftingContext(0);
    const [startDate, endDate] = mockWorkoutRepo.findCompletedInDateRange.mock.calls[0] as [string, string, number];
    // Parse YYYY-MM-DD strings and verify 7-day gap
    const start = new Date(startDate);
    const end = new Date(endDate);
    const diffDays = Math.round((end.getTime() - start.getTime()) / (1000 * 60 * 60 * 24));
    expect(diffDays).toBe(7);
  });

  it('uses the current plan day name for coach history even with a workout snapshot', async () => {
    const workout = createWorkout({
      id: 'w-1',
      plan_day_id: 'pd-1',
      plan_day_snapshot: { name: 'Old Plan Name', exercises: [] },
      status: 'completed' as const,
      started_at: '2026-02-20T10:00:00Z',
      completed_at: '2026-02-20T11:00:00Z',
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([workout]);
    mockPlanDay('pd-1', 'Leg Day');

    const result = await buildLiftingContext(0);

    expect(result).toHaveLength(1);
    expect(result[0]?.workoutDayName).toBe('Leg Day');
    expect(result[0]?.isLowerBody).toBe(true);
  });

  it.each([
    ['Leg Day', true],
    ['Lower Body', true],
    ['Squat Focus', true],
    ['Deadlift Day', true],
    ['Push Day', false],
    ['Pull Day', false],
    ['Upper Body', false],
  ])('should detect isLowerBody=%s for plan day name "%s"', async (name, expected) => {
    const workout = createWorkout({
      id: 'w-x',
      plan_day_id: 'pd-x',
      status: 'completed' as const,
      started_at: '2026-02-20T10:00:00Z',
      completed_at: '2026-02-20T10:30:00Z',
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([workout]);
    mockPlanDay('pd-x', name);

    const result = await buildLiftingContext(0);
    expect(result[0]?.isLowerBody).toBe(expected);
  });

  it('should default workoutDayName to "Workout" when plan_day_id is missing', async () => {
    const workout = createWorkout({
      id: 'w-2',
      plan_day_id: '',   // falsy
      status: 'completed' as const,
      started_at: '2026-02-20T10:00:00Z',
      completed_at: '2026-02-20T10:45:00Z',
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([workout]);

    const result = await buildLiftingContext(0);
    expect(mockPlanDayRepo.findByIds).toHaveBeenCalledWith([]);
    expect(result[0]?.workoutDayName).toBe('Workout');
    expect(result[0]?.isLowerBody).toBe(false);
  });

  it('should count completed sets and calculate total volume', async () => {
    const workout = createWorkout({
      id: 'w-3',
      plan_day_id: 'pd-3',
      status: 'completed' as const,
      started_at: '2026-02-20T10:00:00Z',
      completed_at: '2026-02-20T11:00:00Z',
    });
    const sets = [
      createWorkoutSet({ workout_id: 'w-3', status: 'completed' as const, actual_weight: 135, actual_reps: 10 }),
      createWorkoutSet({ workout_id: 'w-3', status: 'completed' as const, actual_weight: 135, actual_reps: 8 }),
      createWorkoutSet({ workout_id: 'w-3', status: 'pending' as const, actual_weight: null, actual_reps: null }),
    ];
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([workout]);
    mockPlanDay('pd-3', 'Push Day');
    mockWorkoutSetRepo.findByWorkoutIds.mockResolvedValue(new Map([[workout.id, sets]]));

    const result = await buildLiftingContext(0);
    expect(result[0]?.setsCompleted).toBe(2);
    expect(result[0]?.totalVolume).toBe(135 * 10 + 135 * 8); // 2430
  });

  it('should not add to volume when actual_weight or actual_reps is null', async () => {
    const workout = createWorkout({
      id: 'w-4',
      plan_day_id: 'pd-4',
      status: 'completed' as const,
      started_at: '2026-02-20T10:00:00Z',
      completed_at: '2026-02-20T10:30:00Z',
    });
    const sets = [
      createWorkoutSet({ workout_id: 'w-4', status: 'completed' as const, actual_weight: 100, actual_reps: null }),
      createWorkoutSet({ workout_id: 'w-4', status: 'completed' as const, actual_weight: null, actual_reps: 10 }),
    ];
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([workout]);
    mockPlanDay('pd-4', 'Pull Day');
    mockWorkoutSetRepo.findByWorkoutIds.mockResolvedValue(new Map([[workout.id, sets]]));

    const result = await buildLiftingContext(0);
    expect(result[0]?.setsCompleted).toBe(2);
    expect(result[0]?.totalVolume).toBe(0);
  });

  it('should calculate durationMinutes from started_at and completed_at', async () => {
    const workout = createWorkout({
      id: 'w-5',
      plan_day_id: 'pd-5',
      status: 'completed' as const,
      started_at: '2026-02-20T10:00:00Z',
      completed_at: '2026-02-20T10:45:00Z', // 45 minutes later
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([workout]);
    mockPlanDay('pd-5', 'Push');

    const result = await buildLiftingContext(0);
    expect(result[0]?.durationMinutes).toBe(45);
  });

  it('should set durationMinutes to 0 when timestamps are null', async () => {
    const workout = createWorkout({
      id: 'w-6',
      plan_day_id: 'pd-6',
      status: 'completed' as const,
      started_at: null,
      completed_at: null,
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([workout]);
    mockPlanDay('pd-6', 'Pull');

    const result = await buildLiftingContext(0);
    expect(result[0]?.durationMinutes).toBe(0);
  });

  it('should use completed_at as summary date, falling back to scheduled_date', async () => {
    const workout = createWorkout({
      id: 'w-7',
      plan_day_id: '',
      status: 'completed' as const,
      scheduled_date: '2026-02-19',
      started_at: null,
      completed_at: null,
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([workout]);

    const result = await buildLiftingContext(0);
    expect(result[0]?.date).toBe('2026-02-19'); // falls back to scheduled_date
  });

  it('should set avgHeartRate, maxHeartRate, activeCalories to 0', async () => {
    const workout = createWorkout({
      id: 'w-8',
      plan_day_id: 'pd-8',
      status: 'completed' as const,
      started_at: '2026-02-20T10:00:00Z',
      completed_at: '2026-02-20T11:00:00Z',
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([workout]);
    mockPlanDay('pd-8', 'Push');

    const result = await buildLiftingContext(0);
    expect(result[0]?.avgHeartRate).toBe(0);
    expect(result[0]?.maxHeartRate).toBe(0);
    expect(result[0]?.activeCalories).toBe(0);
  });

  it('should build summaries for multiple completed workouts', async () => {
    const legacyKey = 'archive/days/pd-a';
    const workouts = [
      createWorkout({ id: 'w-a', plan_day_id: 'pd-a', status: 'completed' as const, started_at: '2026-02-19T10:00:00Z', completed_at: '2026-02-19T11:00:00Z' }),
      createWorkout({ id: 'w-b', plan_day_id: legacyKey, status: 'completed' as const, started_at: '2026-02-20T10:00:00Z', completed_at: '2026-02-20T10:30:00Z' }),
    ];
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue(workouts);
    mockPlanDayRepo.findByIds.mockResolvedValue(new Map([
      [legacyKey, createPlanDay({ id: 'pd-a', name: 'Leg Day' })],
      ['pd-a', createPlanDay({ id: 'pd-a', name: 'Push Day' })],
    ]));
    mockWorkoutSetRepo.findByWorkoutIds.mockResolvedValue(new Map([
      ['w-b', [createWorkoutSet({ workout_id: 'w-b', status: 'completed' })]],
    ]));

    const result = await buildLiftingContext(0);
    expect(mockPlanDayRepo.findByIds).toHaveBeenCalledTimes(1);
    expect(mockPlanDayRepo.findByIds).toHaveBeenCalledWith(['pd-a', legacyKey]);
    expect(mockWorkoutSetRepo.findByWorkoutIds).toHaveBeenCalledTimes(1);
    expect(mockWorkoutSetRepo.findByWorkoutIds).toHaveBeenCalledWith(['w-a', 'w-b']);
    expect(result).toHaveLength(2);
    expect(result[0]?.setsCompleted).toBe(0);
    expect(result[1]?.setsCompleted).toBe(1);
    expect(result[0]?.workoutDayName).toBe('Push Day');
    expect(result[1]?.workoutDayName).toBe('Leg Day');
    expect(result[1]?.isLowerBody).toBe(true);
  });
});

describe('buildLiftingSchedule', () => {

  it('should return all-false schedule when no workouts exist', async () => {
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([]);
    mockWorkoutRepo.findByDate.mockResolvedValue([]);

    const result = await buildLiftingSchedule();

    expect(result.yesterday).toEqual({ completed: false });
    expect(result.today).toEqual({ planned: false });
    expect(result.tomorrow).toEqual({ planned: false });
  });

  it('reuses the shared planning date and workouts, batching only selected plan days', async () => {
    const yesterday = createWorkout({ plan_day_id: 'a', status: 'completed' });
    const today = createWorkout({ plan_day_id: 'b', status: 'in_progress' });
    const tomorrow = createWorkout({ plan_day_id: 'c', status: 'pending' });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([yesterday]);
    mockWorkoutRepo.findByDate.mockResolvedValue([tomorrow]);
    mockPlanDayRepo.findByIds.mockResolvedValue(new Map([
      ['b', createPlanDay({ id: 'b', name: 'Legs' })],
      ['a', createPlanDay({ id: 'a', name: 'Push' })],
    ]));

    const result = await buildLiftingSchedule({
      vacation: vacationState.snapshot,
      scheduledToday: [today, createWorkout({ plan_day_id: 'unused' })],
    });

    expect(mockWorkoutRepo.findByDate).toHaveBeenCalledTimes(1);
    expect(mockWorkoutRepo.findByDate).toHaveBeenCalledWith('2026-02-11');
    expect(mockPlanDayRepo.findByIds).toHaveBeenCalledTimes(1);
    expect(mockPlanDayRepo.findByIds).toHaveBeenCalledWith(['a', 'b', 'c']);
    expect(result).toEqual({
      yesterday: { completed: true, workoutName: 'Push', isLowerBody: false },
      today: { planned: true, workoutName: 'Legs', isLowerBody: true },
      tomorrow: { planned: true, workoutName: 'Workout', isLowerBody: false },
    });
  });

  it('should show yesterday as completed with workout name', async () => {
    const yesterdayWorkout = createWorkout({
      id: 'w-y', plan_day_id: 'pd-y', status: 'completed' as const,
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([yesterdayWorkout]);
    mockWorkoutRepo.findByDate.mockResolvedValue([]);
    mockPlanDay('pd-y', 'Push Day');

    const result = await buildLiftingSchedule();

    expect(result.yesterday.completed).toBe(true);
    expect(result.yesterday.workoutName).toBe('Push Day');
    expect(result.yesterday.isLowerBody).toBe(false);
  });

  it('should show today as planned for pending workout', async () => {
    const todayWorkout = createWorkout({
      id: 'w-t', plan_day_id: 'pd-t', status: 'pending' as const,
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([]);
    mockWorkoutRepo.findByDate.mockResolvedValue([todayWorkout]);
    mockPlanDay('pd-t', 'Squat Day');

    const result = await buildLiftingSchedule();

    expect(result.today.planned).toBe(true);
    expect(result.today.workoutName).toBe('Squat Day');
    expect(result.today.isLowerBody).toBe(true);
  });

  it('should not show today as planned if workout is completed or skipped', async () => {
    const completedWorkout = createWorkout({
      id: 'w-tc', plan_day_id: 'pd-tc', status: 'completed' as const,
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([]);
    mockWorkoutRepo.findByDate.mockResolvedValue([completedWorkout]);

    const result = await buildLiftingSchedule();

    expect(result.today.planned).toBe(false);
  });

  it('should not show a paused pending workout as planned today or tomorrow', async () => {
    vacationState.snapshot = {
      ...vacationState.snapshot,
      revision: 2,
      windows: [
        { id: 'vacation-1', startDate: '2026-02-10', lastAwayDate: '2026-02-11', scopes: ['training'] },
      ],
    };
    const todayWorkout = createWorkout({ id: 'w-paused', plan_day_id: 'pd', status: 'pending' as const });
    mockWorkoutRepo.findByDate.mockResolvedValue([todayWorkout]);

    const result = await buildLiftingSchedule();

    expect(result.today.planned).toBe(false);
    expect(result.tomorrow.planned).toBe(false);
  });

  it('should show tomorrow as planned for pending workout', async () => {
    const tomorrowWorkout = createWorkout({
      id: 'w-tm', plan_day_id: 'pd-tm', status: 'pending' as const,
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([]);
    // findByDate is called twice: once for today, once for tomorrow
    mockWorkoutRepo.findByDate
      .mockResolvedValueOnce([])            // today
      .mockResolvedValueOnce([tomorrowWorkout]); // tomorrow
    mockPlanDay('pd-tm', 'Deadlift Day');

    const result = await buildLiftingSchedule();

    expect(result.tomorrow.planned).toBe(true);
    expect(result.tomorrow.workoutName).toBe('Deadlift Day');
    expect(result.tomorrow.isLowerBody).toBe(true);
  });

  it('should not show tomorrow as planned if workout is in_progress', async () => {
    const inProgressWorkout = createWorkout({
      id: 'w-ip', plan_day_id: 'pd-ip', status: 'in_progress' as const,
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([]);
    mockWorkoutRepo.findByDate
      .mockResolvedValueOnce([])
      .mockResolvedValueOnce([inProgressWorkout]);

    const result = await buildLiftingSchedule();

    expect(result.tomorrow.planned).toBe(false);
  });

  it('should default workout name to "Workout" when plan day not found', async () => {
    const workout = createWorkout({
      id: 'w-nf', plan_day_id: 'pd-missing', status: 'completed' as const,
    });
    mockWorkoutRepo.findCompletedInDateRange.mockResolvedValue([workout]);
    mockWorkoutRepo.findByDate.mockResolvedValue([]);
    mockPlanDayRepo.findByIds.mockResolvedValue(new Map());

    const result = await buildLiftingSchedule();

    expect(result.yesterday.workoutName).toBe('Workout');
    expect(result.yesterday.isLowerBody).toBe(false);
  });
});

describe('buildMesocycleContext', () => {
  it('should return undefined when no active mesocycle', async () => {
    mockMesocycleRepo.findActive.mockResolvedValue([]);
    expect(await buildMesocycleContext()).toBeUndefined();
    expect(mockPlanRepo.findById).not.toHaveBeenCalled();
  });

  it('uses the first active mesocycle and plan name without loading workouts or sets', async () => {
    mockMesocycleRepo.findActive.mockResolvedValue([
      createMesocycle({ current_week: 3, plan_id: 'first' }),
      createMesocycle({ current_week: 5, plan_id: 'second' }),
    ]);
    mockPlanRepo.findById.mockResolvedValue(createPlan({ id: 'first', name: 'PPL Program' }));

    expect(await buildMesocycleContext()).toEqual({
      currentWeek: 3,
      isDeloadWeek: false,
      planName: 'PPL Program',
    });
    expect(mockPlanRepo.findById).toHaveBeenCalledWith('first');
    expect(mockWorkoutRepo.findByMesocycleId).not.toHaveBeenCalled();
    expect(mockWorkoutSetRepo.findByWorkoutIds).not.toHaveBeenCalled();
  });

  it.each([
    [7, 7, true],
    [1, 7, false],
    [5, 5, true],
  ])('handles week %i of %i with a missing plan', async (week, duration, deload) => {
    mockMesocycleRepo.findActive.mockResolvedValue([
      createMesocycle({ current_week: week, duration_weeks: duration }),
    ]);
    mockPlanRepo.findById.mockResolvedValue(null);
    expect(await buildMesocycleContext()).toEqual({
      currentWeek: week,
      isDeloadWeek: deload,
      planName: 'Unknown',
    });
  });
});
