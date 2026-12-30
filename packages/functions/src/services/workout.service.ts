import type { Firestore, Transaction } from 'firebase-admin/firestore';
import type {
  Workout,
  WorkoutSet,
  WarmupSet,
  ExerciseProgression,
  PreviousWeekPerformance,
  DynamicProgressionResult,
  WorkoutWithExercises,
  WorkoutExerciseWithSets,
  VacationSnapshot,
  VacationStartOptions,
  WorkoutServiceOptions,
} from '../shared.js';
import { ConflictError, NotFoundError, ValidationError } from '../types/errors.js';
import {
  WorkoutRepository,
  WorkoutSetRepository,
  PlanDayRepository,
  PlanDayExerciseRepository,
  ExerciseRepository,
} from '../repositories/index.js';
import { DynamicProgressionService } from './dynamic-progression.service.js';
import {
  readVacationSnapshot,
  trainingPauseForDate,
} from './vacation.service.js';

function isValidLocalDate(value: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
  const parsed = new Date(`${value}T00:00:00.000Z`);
  return Number.isFinite(parsed.getTime()) && parsed.toISOString().slice(0, 10) === value;
}

export class WorkoutService {
  private workoutRepo: WorkoutRepository;
  private workoutSetRepo: WorkoutSetRepository;
  private planDayRepo: PlanDayRepository;
  private planDayExerciseRepo: PlanDayExerciseRepository;
  private exerciseRepo: ExerciseRepository;
  private progressionService: DynamicProgressionService;
  private now: () => Date;
  private loadVacation: (transaction?: Transaction) => Promise<VacationSnapshot>;

  constructor(db: Firestore, options: WorkoutServiceOptions = {}) {
    this.workoutRepo = new WorkoutRepository(db);
    this.workoutSetRepo = new WorkoutSetRepository(db);
    this.planDayRepo = new PlanDayRepository(db);
    this.planDayExerciseRepo = new PlanDayExerciseRepository(db);
    this.exerciseRepo = new ExerciseRepository(db);
    this.progressionService = new DynamicProgressionService();
    this.now = options.now ?? (() => new Date());
    this.loadVacation = options.readVacation ?? ((transaction) =>
      readVacationSnapshot({
        db,
        now: this.now(),
        ...(transaction === undefined ? {} : { transaction }),
      })
    );
  }

  private withVacationPause<T extends Workout>(workout: T, snapshot: VacationSnapshot): T {
    if (workout.status !== 'pending') return workout;
    const pause = trainingPauseForDate(snapshot, workout.scheduled_date.slice(0, 10));
    if (pause === null) return workout;
    return { ...workout, vacation_pause: pause };
  }

  private assertStartable(workout: Workout): void {
    if (workout.status === 'in_progress') {
      throw new ValidationError('Workout is already in progress');
    }
    if (workout.status === 'completed') {
      throw new ValidationError('Cannot start a completed workout');
    }
    if (workout.status === 'skipped') {
      throw new ValidationError('Cannot start a skipped workout');
    }
  }

  private assertVacationStartAllowed(
    workout: Workout,
    snapshot: VacationSnapshot,
    options: VacationStartOptions
  ): void {
    const pause = trainingPauseForDate(snapshot, workout.scheduled_date.slice(0, 10));
    if (
      options.expectedVacationRevision !== undefined &&
      options.expectedVacationRevision !== snapshot.revision
    ) {
      throw new ConflictError('Vacation policy changed; refresh before starting this workout.', {
        currentRevision: snapshot.revision,
      });
    }
    if (pause === null) return;
    if (workout.scheduled_date.slice(0, 10) > snapshot.planningDate) {
      throw new ConflictError('Future workouts cannot be started during vacation.', {
        vacationPause: pause,
        currentRevision: snapshot.revision,
      });
    }
    if (options.allowPaused !== true) {
      throw new ConflictError('Workout is paused for vacation; confirm Train anyway to start.', {
        vacationPause: pause,
        currentRevision: snapshot.revision,
      });
    }
  }

  /**
   * Get a workout by ID with all sets grouped by exercise
   */
  async getById(id: string): Promise<WorkoutWithExercises | null> {
    const workout = await this.workoutRepo.findById(id);
    if (!workout) {
      return null;
    }

    const built = await this.buildWorkoutWithExercises(workout);
    if (built.status !== 'pending') return built;
    try {
      return this.withVacationPause(built, await this.loadVacation());
    } catch {
      return built;
    }
  }

  /**
   * Continue the exact in-progress workout first, then return an outstanding
   * workout scheduled for the supplied BradOS local date. Future pending lifts
   * are exposed separately by getScheduledWorkouts so they cannot look due now.
   */
  async getTodaysWorkout(localDate?: string): Promise<WorkoutWithExercises | null> {
    if (localDate !== undefined && !isValidLocalDate(localDate)) {
      throw new ValidationError('Workout date must use YYYY-MM-DD.');
    }

    const inProgress = (await this.workoutRepo.findByStatus('in_progress'))
      .sort((left, right) => {
        const startedAt = (left.started_at ?? '').localeCompare(right.started_at ?? '');
        return startedAt !== 0 ? startedAt : left.id.localeCompare(right.id);
      });
    const continuation = inProgress[0];
    if (continuation !== undefined) {
      return this.buildWorkoutWithExercises(continuation);
    }

    const snapshot = await this.loadVacation();
    const planningDate =
      snapshot.revision > 0 || localDate === undefined
        ? snapshot.planningDate
        : localDate;
    if (!isValidLocalDate(planningDate)) {
      throw new ValidationError('Workout date must use YYYY-MM-DD.');
    }
    if (trainingPauseForDate(snapshot, planningDate) !== null) {
      return null;
    }

    const todayWorkout = (await this.workoutRepo.findByDate(planningDate))
      .filter((workout) => workout.status === 'pending')
      .sort((left, right) => left.id.localeCompare(right.id))[0];
    return todayWorkout === undefined ? null : this.buildWorkoutWithExercises(todayWorkout);
  }

  /** Return exact outstanding workout identities scheduled inside local date bounds. */
  async getScheduledWorkouts(startDate: string, endDate: string): Promise<Workout[]> {
    if (!isValidLocalDate(startDate) || !isValidLocalDate(endDate) || startDate > endDate) {
      throw new ValidationError('Workout schedule dates must use an ordered YYYY-MM-DD range.');
    }
    const [pending, inProgress, snapshot] = await Promise.all([
      this.workoutRepo.findByStatus('pending'),
      this.workoutRepo.findByStatus('in_progress'),
      this.loadVacation(),
    ]);
    const workouts = new Map<string, Workout>();
    for (const workout of [...pending.map((item) => this.withVacationPause(item, snapshot)), ...inProgress]) {
      if (workout.scheduled_date >= startDate && workout.scheduled_date <= endDate) {
        workouts.set(workout.id, workout);
      }
    }
    return [...workouts.values()].sort(
      (left, right) => left.scheduled_date.localeCompare(right.scheduled_date) || left.id.localeCompare(right.id)
    );
  }

  /**
   * Start a workout (mark as in_progress)
   * Applies dynamic progression from previous week to update targets
   */
  async start(id: string, options: VacationStartOptions = {}): Promise<Workout> {
    const workout = await this.workoutRepo.findById(id);
    if (!workout) {
      throw new NotFoundError('Workout', id);
    }

    if (workout.offline !== undefined) {
      throw new ConflictError('Workout is managed by an offline session', {
        reason: 'offline_session_conflict',
        attemptId: workout.offline.attemptId,
        status: workout.offline.status,
      });
    }

    this.assertStartable(workout);
    const snapshot = await this.loadVacation();
    this.assertVacationStartAllowed(workout, snapshot, options);

    // Apply dynamic progression and persist targets to DB before starting
    await this.persistDynamicProgressionToSets(workout);

    const updated = await this.workoutRepo.startAtomically(
      id,
      this.now().toISOString(),
      async (transaction, current) => {
        this.assertStartable(current);
        this.assertVacationStartAllowed(current, await this.loadVacation(transaction), options);
      }
    );

    if (!updated) {
      throw new Error(`Failed to update workout with id ${id}`);
    }

    return updated;
  }

  /**
   * Get previous week performance data for each exercise.
   */
  private async getPreviousWeekPerformance(
    workout: Workout
  ): Promise<Map<string, PreviousWeekPerformance>> {
    const performanceByExercise = new Map<string, PreviousWeekPerformance>();

    // Week 1 has no previous week data
    if (workout.week_number <= 1) {
      return performanceByExercise;
    }

    // Get the immediately previous week's workout
    const previousWorkout = await this.workoutRepo.findPreviousWeekWorkout(
      workout.mesocycle_id,
      workout.plan_day_id,
      workout.week_number
    );

    if (!previousWorkout || previousWorkout.status === 'skipped') {
      return performanceByExercise;
    }

    const previousSets = await this.workoutSetRepo.findByWorkoutId(previousWorkout.id);
    const planDayExercises = await this.planDayExerciseRepo.findByPlanDayId(
      workout.plan_day_id
    );

    // Build a map of plan day exercise configs for minReps lookup
    const pdeMap = new Map(planDayExercises.map((pde) => [pde.exercise_id, pde]));

    // Group completed sets by exercise
    const setsByExercise = new Map<
      string,
      Array<{
        actualWeight: number;
        actualReps: number;
        targetWeight: number;
        targetReps: number;
      }>
    >();

    for (const set of previousSets) {
      if (
        set.status !== 'completed' ||
        set.actual_weight === null ||
        set.actual_reps === null
      ) {
        continue;
      }

      const existing = setsByExercise.get(set.exercise_id) ?? [];
      existing.push({
        actualWeight: set.actual_weight,
        actualReps: set.actual_reps,
        targetWeight: set.target_weight,
        targetReps: set.target_reps,
      });
      setsByExercise.set(set.exercise_id, existing);
    }

    // Build performance history for consecutive failure calculation
    const performanceHistory = await this.getPerformanceHistory(workout, 5);

    // Build PreviousWeekPerformance for each exercise
    for (const [exerciseId, sets] of setsByExercise) {
      const pde = pdeMap.get(exerciseId);
      if (!pde) continue;

      const firstSet = sets[0];
      if (!firstSet) continue;

      // Get history for this specific exercise
      const exerciseHistory = performanceHistory.get(exerciseId) ?? [];

      const perf = this.progressionService.buildPreviousWeekPerformance(
        exerciseId,
        previousWorkout.week_number,
        firstSet.targetWeight,
        firstSet.targetReps,
        sets.map((s) => ({ actualWeight: s.actualWeight, actualReps: s.actualReps })),
        pde.min_reps ?? 8,
        exerciseHistory
      );

      if (perf) {
        performanceByExercise.set(exerciseId, perf);
      }
    }

    return performanceByExercise;
  }

  /**
   * Get performance history for consecutive failure calculation.
   */
  private async getPerformanceHistory(
    workout: Workout,
    limit: number
  ): Promise<Map<string, PreviousWeekPerformance[]>> {
    const historyByExercise = new Map<string, PreviousWeekPerformance[]>();

    // Start from week before the previous week
    for (
      let week = workout.week_number - 2;
      week >= 1 && workout.week_number - week <= limit;
      week--
    ) {
      const historicalWorkout = await this.workoutRepo.findPreviousWeekWorkout(
        workout.mesocycle_id,
        workout.plan_day_id,
        week + 1
      );

      if (!historicalWorkout || historicalWorkout.status === 'skipped') {
        continue;
      }

      const sets = await this.workoutSetRepo.findByWorkoutId(historicalWorkout.id);
      const planDayExercises = await this.planDayExerciseRepo.findByPlanDayId(
        workout.plan_day_id
      );
      const pdeMap = new Map(planDayExercises.map((pde) => [pde.exercise_id, pde]));

      // Group by exercise
      const setsByExercise = new Map<
        string,
        Array<{ actualWeight: number; actualReps: number; targetWeight: number; targetReps: number }>
      >();

      for (const set of sets) {
        if (
          set.status !== 'completed' ||
          set.actual_weight === null ||
          set.actual_reps === null
        ) {
          continue;
        }

        const existing = setsByExercise.get(set.exercise_id) ?? [];
        existing.push({
          actualWeight: set.actual_weight,
          actualReps: set.actual_reps,
          targetWeight: set.target_weight,
          targetReps: set.target_reps,
        });
        setsByExercise.set(set.exercise_id, existing);
      }

      for (const [exerciseId, exerciseSets] of setsByExercise) {
        const pde = pdeMap.get(exerciseId);
        if (!pde) continue;

        const firstSet = exerciseSets[0];
        if (!firstSet) continue;

        // Find best set
        let bestSet = firstSet;
        for (const s of exerciseSets) {
          if (
            s.actualWeight > bestSet.actualWeight ||
            (s.actualWeight === bestSet.actualWeight &&
              s.actualReps > bestSet.actualReps)
          ) {
            bestSet = s;
          }
        }

        const perf: PreviousWeekPerformance = {
          exerciseId,
          weekNumber: historicalWorkout.week_number,
          targetWeight: bestSet.targetWeight,
          targetReps: bestSet.targetReps,
          actualWeight: bestSet.actualWeight,
          actualReps: bestSet.actualReps,
          hitTarget: bestSet.actualReps >= bestSet.targetReps,
          consecutiveFailures: 0,
        };

        const existing = historyByExercise.get(exerciseId) ?? [];
        existing.push(perf);
        historyByExercise.set(exerciseId, existing);
      }
    }

    return historyByExercise;
  }

  /**
   * Calculate dynamic progression targets for each exercise in a workout.
   */
  private async calculateDynamicTargets(
    workout: Workout
  ): Promise<Map<string, DynamicProgressionResult>> {
    const targetsByExercise = new Map<string, DynamicProgressionResult>();

    const planDayExercises = await this.planDayExerciseRepo.findByPlanDayId(
      workout.plan_day_id
    );
    const previousPerformance = await this.getPreviousWeekPerformance(workout);
    const isDeloadWeek = workout.week_number === (workout.duration_weeks ?? 7);

    for (const pde of planDayExercises) {
      const exercise = await this.exerciseRepo.findById(pde.exercise_id);
      if (!exercise) continue;

      const progression: ExerciseProgression = {
        exerciseId: pde.exercise_id,
        planExerciseId: pde.id,
        baseWeight: pde.weight,
        baseReps: pde.reps,
        baseSets: pde.sets,
        weightIncrement: exercise.weight_increment,
        minReps: pde.min_reps ?? 8,
        maxReps: pde.max_reps ?? 12,
      };

      const prevPerf = previousPerformance.get(pde.exercise_id) ?? null;

      const result = this.progressionService.calculateNextWeekTargets(
        progression,
        prevPerf,
        isDeloadWeek
      );

      targetsByExercise.set(pde.exercise_id, result);
    }

    return targetsByExercise;
  }

  /**
   * Persist dynamic progression targets to current workout's sets.
   */
  private async persistDynamicProgressionToSets(workout: Workout): Promise<void> {
    const dynamicTargets = await this.calculateDynamicTargets(workout);
    if (dynamicTargets.size === 0) {
      return;
    }

    const currentSets = await this.workoutSetRepo.findByWorkoutId(workout.id);

    for (const set of currentSets) {
      if (set.status !== 'pending') {
        continue;
      }

      const targets = dynamicTargets.get(set.exercise_id);
      if (!targets) {
        continue;
      }

      // Update the set with dynamic targets
      if (
        targets.targetWeight !== set.target_weight ||
        targets.targetReps !== set.target_reps
      ) {
        await this.workoutSetRepo.update(set.id, {
          target_weight: targets.targetWeight,
          target_reps: targets.targetReps,
        });
      }
    }
  }

  /**
   * Complete a workout
   */
  async complete(id: string): Promise<Workout> {
    const workout = await this.workoutRepo.findById(id);
    if (!workout) {
      throw new NotFoundError('Workout', id);
    }

    if (workout.offline !== undefined) {
      throw new ConflictError('Workout is managed by an offline session', {
        reason: 'offline_session_conflict',
        attemptId: workout.offline.attemptId,
        status: workout.offline.status,
      });
    }

    if (workout.status === 'pending') {
      throw new ValidationError('Cannot complete a workout that has not been started');
    }

    if (workout.status === 'completed') {
      throw new ValidationError('Workout is already completed');
    }

    if (workout.status === 'skipped') {
      throw new ValidationError('Cannot complete a skipped workout');
    }

    const updated = await this.workoutRepo.update(id, {
      status: 'completed',
      completed_at: new Date().toISOString(),
    });

    if (!updated) {
      throw new Error(`Failed to update workout with id ${id}`);
    }

    return updated;
  }

  /**
   * Skip a workout
   */
  async skip(id: string): Promise<Workout> {
    const workout = await this.workoutRepo.findById(id);
    if (!workout) {
      throw new NotFoundError('Workout', id);
    }

    if (workout.offline !== undefined) {
      throw new ConflictError('Workout is managed by an offline session', {
        reason: 'offline_session_conflict',
        attemptId: workout.offline.attemptId,
        status: workout.offline.status,
      });
    }

    if (workout.status === 'completed') {
      throw new ValidationError('Cannot skip a completed workout');
    }

    if (workout.status === 'skipped') {
      throw new ValidationError('Workout is already skipped');
    }

    // Mark all pending sets as skipped
    const sets = await this.workoutSetRepo.findByWorkoutId(id);
    for (const set of sets) {
      if (set.status === 'pending') {
        await this.workoutSetRepo.update(set.id, { status: 'skipped' });
      }
    }

    const updated = await this.workoutRepo.update(id, { status: 'skipped' });

    if (!updated) {
      throw new Error(`Failed to update workout with id ${id}`);
    }

    return updated;
  }

  /**
   * Build a workout with exercises grouped
   */
  private async buildWorkoutWithExercises(
    workout: Workout
  ): Promise<WorkoutWithExercises> {
    const planDay = await this.planDayRepo.findById(workout.plan_day_id);
    const planDayExercises = await this.planDayExerciseRepo.findByPlanDayId(
      workout.plan_day_id
    );
    const sets = await this.workoutSetRepo.findByWorkoutId(workout.id);

    // Calculate dynamic targets for preview (only for pending workouts)
    const dynamicTargets =
      workout.status === 'pending'
        ? await this.calculateDynamicTargets(workout)
        : new Map<string, DynamicProgressionResult>();

    // Group sets by exercise and apply dynamic progression adjustments
    const setsByExercise = new Map<string, WorkoutSet[]>();
    for (const set of sets) {
      // For pending sets in pending workouts, adjust targets with dynamic progression
      let adjustedSet = set;
      if (set.status === 'pending' && workout.status === 'pending') {
        const targets = dynamicTargets.get(set.exercise_id);
        if (targets) {
          if (
            targets.targetWeight !== set.target_weight ||
            targets.targetReps !== set.target_reps
          ) {
            adjustedSet = {
              ...set,
              target_weight: targets.targetWeight,
              target_reps: targets.targetReps,
            };
          }
        }
      }
      const existing = setsByExercise.get(adjustedSet.exercise_id) ?? [];
      existing.push(adjustedSet);
      setsByExercise.set(adjustedSet.exercise_id, existing);
    }

    // Build exercises array in plan order
    const exercises: WorkoutExerciseWithSets[] = [];

    // Sort plan day exercises by sort_order
    const sortedPlanDayExercises = [...planDayExercises].sort(
      (a, b) => a.sort_order - b.sort_order
    );

    // Recorded sets remain visible when a lift or its template has since been removed.
    const dayExercises = workout.plan_day_snapshot?.exercises ?? sortedPlanDayExercises;
    const ordered = new Map(dayExercises.map((pde) => [pde.exercise_id, pde.rest_seconds]));
    for (const exerciseId of setsByExercise.keys()) {
      if (!ordered.has(exerciseId)) ordered.set(exerciseId, 60);
    }
    let orderedEntries = [...ordered.entries()];
    const offlineOrder = workout.offline?.exerciseOrder;
    if (offlineOrder !== undefined) {
      const ranks = new Map(offlineOrder.map((exerciseId, index) => [exerciseId, index]));
      orderedEntries = [...orderedEntries].sort((left, right) => {
        const leftRank = ranks.get(left[0]) ?? Number.MAX_SAFE_INTEGER;
        const rightRank = ranks.get(right[0]) ?? Number.MAX_SAFE_INTEGER;
        return leftRank === rightRank ? 0 : leftRank - rightRank;
      });
    }
    for (const [exerciseId, restSeconds] of orderedEntries) {
      const exercise = await this.exerciseRepo.findById(exerciseId);
      if (!setsByExercise.has(exerciseId) && (!exercise || workout.status !== 'pending')) continue;

      const exerciseSets = setsByExercise.get(exerciseId) ?? [];
      // Sort sets by set_number
      exerciseSets.sort((a, b) => a.set_number - b.set_number);

      const completedSets = exerciseSets.filter(
        (s) => s.status === 'completed'
      ).length;

      const firstSet = exerciseSets[0];
      const warmupSets = firstSet
        ? WorkoutService.calculateWarmupSets(firstSet.target_weight, firstSet.target_reps)
        : [];

      exercises.push({
        exercise_id: exerciseId,
        exercise_name: exercise?.name ?? exerciseId,
        sets: exerciseSets,
        total_sets: exerciseSets.length,
        completed_sets: completedSets,
        rest_seconds: restSeconds,
        warmup_sets: warmupSets,
      });
    }

    return {
      ...workout,
      plan_day_name: workout.plan_day_snapshot?.name ?? planDay?.name ?? 'Unknown',
      exercises,
    };
  }

  /**
   * Calculate warm-up sets for an exercise.
   * Returns 2 warm-up sets at 40% and 60% of working weight.
   * Skips warm-ups if working weight is too low (≤ 20 lbs).
   */
  static calculateWarmupSets(workingWeight: number, targetReps: number): WarmupSet[] {
    if (workingWeight <= 20) {
      return [];
    }

    const WARMUP_PERCENTAGES = [0.4, 0.6];
    const ROUNDING_INCREMENT = 2.5;

    return WARMUP_PERCENTAGES.map((pct, index) => ({
      warmup_number: index + 1,
      target_weight: Math.round((workingWeight * pct) / ROUNDING_INCREMENT) * ROUNDING_INCREMENT,
      target_reps: targetReps,
    }));
  }
}
