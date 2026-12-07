import type {
  ExerciseProgression,
  WeekTargets,
  CompletionStatus,
} from '../shared.js';

/**
 * Service for calculating progressive overload targets for exercises
 * across a mesocycle, with deload targets for the final week.
 *
 * Progression pattern:
 * - Week 0: Base weight/reps
 * - Week 1: +1 rep (same weight)
 * - Week 2: +weight, reset reps to base
 * - Week 3: +1 rep
 * - Week 4: +weight, reset reps
 * - Week 5: +1 rep
 * - Week 6 (Deload): 85% weight, 50% sets, same reps as week 5
 */
export class ProgressionService {
  private readonly DELOAD_WEIGHT_FACTOR = 0.85;
  private readonly DELOAD_VOLUME_FACTOR = 0.5;
  private readonly WEIGHT_ROUNDING_INCREMENT = 2.5;

  /**
   * Calculate target weight, reps, and sets for a given week.
   *
   * @param exercise - The exercise with base values and weight increment
   * @param weekNumber - Zero-based week index
   * @param previousWeekCompleted - Whether all sets were completed in the previous week
   * @returns WeekTargets with calculated values
   */
  calculateTargetsForWeek(
    exercise: ExerciseProgression,
    weekNumber: number,
    previousWeekCompleted: boolean,
    deloadWeek = 6
  ): WeekTargets {
    // Week 0 is always the baseline
    if (weekNumber === 0 && deloadWeek !== 0) {
      return this.createWeekTargets(
        exercise,
        exercise.baseWeight,
        exercise.baseReps,
        exercise.baseSets,
        0,
        false
      );
    }

    // Calculate what the targets WOULD be if all previous weeks were completed
    const idealTargets = this.calculateIdealTargetsForWeek(
      exercise,
      weekNumber
    );

    // The final week is a deload even after an incomplete week.
    if (weekNumber === deloadWeek) {
      const priorTargets = previousWeekCompleted
        ? this.calculateIdealTargetsForWeek(exercise, Math.max(0, deloadWeek - 1))
        : this.calculateIdealTargetsForWeek(exercise, Math.max(0, deloadWeek - 2));

      const deloadWeight = this.roundToNearest(
        priorTargets.weight * this.DELOAD_WEIGHT_FACTOR,
        this.WEIGHT_ROUNDING_INCREMENT
      );
      const deloadSets = Math.max(
        1,
        Math.ceil(exercise.baseSets * this.DELOAD_VOLUME_FACTOR)
      );

      return this.createWeekTargets(
        exercise,
        deloadWeight,
        priorTargets.reps,
        deloadSets,
        weekNumber,
        true
      );
    }

    // If previous week was not completed, don't progress
    if (!previousWeekCompleted) {
      const previousIdealTargets = this.calculateIdealTargetsForWeek(
        exercise,
        weekNumber - 1
      );
      return this.createWeekTargets(
        exercise,
        previousIdealTargets.weight,
        previousIdealTargets.reps,
        previousIdealTargets.sets,
        weekNumber,
        false
      );
    }

    return this.createWeekTargets(
      exercise,
      idealTargets.weight,
      idealTargets.reps,
      idealTargets.sets,
      weekNumber,
      false
    );
  }

  /**
   * Calculate progression history based on actual completion data.
   */
  calculateProgressionHistory(
    exercise: ExerciseProgression,
    completionHistory: CompletionStatus[],
    durationWeeks = 7
  ): WeekTargets[] {
    const targets: WeekTargets[] = [];

    for (let week = 0; week < durationWeeks; week++) {
      const previousWeek = completionHistory.find(
        (c) => c.weekNumber === week - 1
      );
      const previousCompleted =
        week === 0 ? true : (previousWeek?.allSetsCompleted ?? true);

      targets.push(
        this.calculateTargetsForWeek(exercise, week, previousCompleted, durationWeeks - 1)
      );
    }

    return targets;
  }

  /**
   * Calculate ideal targets assuming all previous weeks were completed.
   */
  private calculateIdealTargetsForWeek(
    exercise: ExerciseProgression,
    weekNumber: number
  ): { weight: number; reps: number; sets: number } {
    const { baseWeight, baseReps, baseSets, weightIncrement } = exercise;

    return {
      weight: baseWeight + Math.floor(weekNumber / 2) * weightIncrement,
      reps: baseReps + weekNumber % 2,
      sets: baseSets,
    };
  }

  private createWeekTargets(
    exercise: ExerciseProgression,
    weight: number,
    reps: number,
    sets: number,
    weekNumber: number,
    isDeload: boolean
  ): WeekTargets {
    return {
      exerciseId: exercise.exerciseId,
      planExerciseId: exercise.planExerciseId,
      targetWeight: weight,
      targetReps: reps,
      targetSets: sets,
      weekNumber,
      isDeload,
    };
  }

  private roundToNearest(value: number, increment: number): number {
    return Math.round(value / increment) * increment;
  }
}
