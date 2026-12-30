/**
 * Lifting Context Service
 *
 * Shared helpers for building lifting workout context.
 *
 * Shared by the unified Today Coach.
 */

import {
  getWorkoutRepository,
  getMesocycleRepository,
  getPlanRepository,
  getPlanDayRepository,
  getWorkoutSetRepository,
} from '../repositories/index.js';
import {
  offsetCalendarDay,
  readVacationSnapshot,
  trainingPauseForDate,
} from './vacation.service.js';
import type {
  LiftingWorkoutSummary,
  LiftingScheduleContext,
  MesocycleContext,
  VacationSnapshot,
  Workout,
} from '../shared.js';

/**
 * Format a date as YYYY-MM-DD.
 */
function formatDate(date: Date): string {
  const year = date.getFullYear();
  const month = String(date.getMonth() + 1).padStart(2, '0');
  const day = String(date.getDate()).padStart(2, '0');
  return `${year}-${month}-${day}`;
}

/**
 * Detect if a workout name suggests lower body exercises.
 */
function isLowerBodyWorkout(planDayName: string): boolean {
  const lower = planDayName.toLowerCase();
  return (
    lower.includes('leg') ||
    lower.includes('lower') ||
    lower.includes('squat') ||
    lower.includes('deadlift')
  );
}

/**
 * Build lifting workout context from the last 7 days of completed workouts.
 */
export async function buildLiftingContext(timezoneOffset: number): Promise<LiftingWorkoutSummary[]> {
  const workoutRepo = getWorkoutRepository();
  const planDayRepo = getPlanDayRepository();
  const workoutSetRepo = getWorkoutSetRepository();

  const now = new Date();
  const sevenDaysAgo = new Date(now);
  sevenDaysAgo.setDate(now.getDate() - 7);

  const startDate = formatDate(sevenDaysAgo);
  const endDate = formatDate(now);

  const completedWorkouts = await workoutRepo.findCompletedInDateRange(
    startDate,
    endDate,
    timezoneOffset
  );

  if (completedWorkouts.length === 0) return [];
  const [planDays, setsByWorkout] = await Promise.all([
    planDayRepo.findByIds(completedWorkouts.map((workout) => workout.plan_day_id).filter(Boolean)),
    workoutSetRepo.findByWorkoutIds(completedWorkouts.map((workout) => workout.id)),
  ]);

  return completedWorkouts.map((workout): LiftingWorkoutSummary => {
    const workoutDayName = planDays.get(workout.plan_day_id)?.name ?? 'Workout';
    const sets = setsByWorkout.get(workout.id) ?? [];
    let setsCompleted = 0;
    let totalVolume = 0;

    for (const set of sets) {
      if (set.status === 'completed') {
        setsCompleted++;
        if (set.actual_weight !== null && set.actual_reps !== null) {
          totalVolume += set.actual_weight * set.actual_reps;
        }
      }
    }

    let durationMinutes = 0;
    if (workout.started_at !== null && workout.completed_at !== null) {
      const startMs = new Date(workout.started_at).getTime();
      const endMs = new Date(workout.completed_at).getTime();
      durationMinutes = Math.round((endMs - startMs) / (1000 * 60));
    }

    return {
      date: workout.completed_at ?? workout.scheduled_date,
      durationMinutes,
      avgHeartRate: 0,
      maxHeartRate: 0,
      activeCalories: 0,
      workoutDayName,
      setsCompleted,
      totalVolume,
      isLowerBody: isLowerBodyWorkout(workoutDayName),
    };
  });
}

/**
 * Build lifting schedule context for today/tomorrow/yesterday.
 */
export async function buildLiftingSchedule(
  today?: { vacation: VacationSnapshot; scheduledToday: Workout[] }
): Promise<LiftingScheduleContext> {
  const workoutRepo = getWorkoutRepository();
  const planDayRepo = getPlanDayRepository();
  const vacation = today?.vacation ?? await readVacationSnapshot();

  const todayStr = vacation.planningDate;
  const yesterdayStr = offsetCalendarDay(todayStr, -1);
  const tomorrowStr = offsetCalendarDay(todayStr, 1);

  const [yesterdayWorkouts, todayWorkouts, tomorrowWorkouts] = await Promise.all([
    workoutRepo.findCompletedInDateRange(yesterdayStr, yesterdayStr),
    today?.scheduledToday ?? workoutRepo.findByDate(todayStr),
    workoutRepo.findByDate(tomorrowStr),
  ]);
  const yesterday = yesterdayWorkouts[0];
  const todayPlanned = todayWorkouts.find(
    (w) =>
      w.status === 'in_progress' ||
      (w.status === 'pending' && trainingPauseForDate(vacation, todayStr) === null)
  );
  const tomorrowPlanned = tomorrowWorkouts.find(
    (w) => w.status === 'pending' && trainingPauseForDate(vacation, tomorrowStr) === null
  );

  const dayIds = [yesterday, todayPlanned, tomorrowPlanned]
    .flatMap((workout) => workout?.plan_day_id ? [workout.plan_day_id] : []);
  const planDays = await planDayRepo.findByIds(dayIds);

  function getWorkoutInfo(workout: Workout): { workoutName: string; isLowerBody: boolean } {
    const workoutName = planDays.get(workout.plan_day_id)?.name ?? 'Workout';
    return { workoutName, isLowerBody: isLowerBodyWorkout(workoutName) };
  }

  return {
    today: todayPlanned ? { planned: true, ...getWorkoutInfo(todayPlanned) } : { planned: false },
    tomorrow: tomorrowPlanned ? { planned: true, ...getWorkoutInfo(tomorrowPlanned) } : { planned: false },
    yesterday: yesterday ? { completed: true, ...getWorkoutInfo(yesterday) } : { completed: false },
  };
}

/**
 * Only the active week and plan name go to the coach. Avoid loading the whole
 * mesocycle's workouts, plan days and sets for the detailed week summaries.
 */
export async function buildMesocycleContext(): Promise<MesocycleContext | undefined> {
  const [active] = await getMesocycleRepository().findActive();
  if (!active) {
    return undefined;
  }
  const plan = await getPlanRepository().findById(active.plan_id);

  return {
    currentWeek: active.current_week,
    isDeloadWeek: active.current_week === (active.duration_weeks ?? 7),
    planName: plan?.name ?? 'Unknown',
  };
}
