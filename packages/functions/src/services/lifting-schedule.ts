import type { DayOfWeek } from '../shared.js';

/**
 * Calculate scheduled date for a workout
 */
export function calculateScheduledDate(
  startDate: Date,
  weekNumber: number,
  dayOfWeek: DayOfWeek
): string {
  // Clone start date
  const date = new Date(startDate);

  // Calculate offset from start date's day of week to target day
  const startDayOfWeek = date.getDay();
  const dayOffset = dayOfWeek - startDayOfWeek;

  // Calculate the date
  const daysToAdd = (weekNumber - 1) * 7 + dayOffset;
  date.setDate(date.getDate() + daysToAdd);

  // Format as YYYY-MM-DD in local timezone
  const year = date.getFullYear();
  const month = String(date.getMonth() + 1).padStart(2, '0');
  const day = String(date.getDate()).padStart(2, '0');
  return `${year}-${month}-${day}`;
}

/**
 * Calculate progressive overload values for a week
 */
export function calculateProgression(
  baseReps: number,
  baseWeight: number,
  baseSets: number,
  weightIncrement: number,
  weekNumber: number,
  isDeload: boolean
): { targetReps: number; targetWeight: number; setCount: number } {
  if (isDeload) {
    return {
      targetReps: baseReps,
      targetWeight: baseWeight,
      setCount: Math.ceil(baseSets / 2),
    };
  }

  const weightIncreases = Math.floor(weekNumber / 2);
  const targetWeight = baseWeight + weightIncrement * weightIncreases;

  let targetReps = baseReps;
  if (weekNumber > 1 && weekNumber % 2 === 1) {
    targetReps = baseReps + 1;
  }

  return {
    targetReps,
    targetWeight,
    setCount: baseSets,
  };
}
