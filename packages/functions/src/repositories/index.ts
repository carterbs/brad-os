import type { Firestore } from 'firebase-admin/firestore';
import { getFirestoreDb } from '../firebase.js';
import { ExerciseRepository } from './exercise.repository.js';
import { PlanRepository } from './plan.repository.js';
import { PlanDayRepository } from './plan-day.repository.js';
import { PlanDayExerciseRepository } from './plan-day-exercise.repository.js';
import { MesocycleRepository } from './mesocycle.repository.js';
import { WorkoutRepository } from './workout.repository.js';
import { WorkoutSetRepository } from './workout-set.repository.js';
import { StretchSessionRepository } from './stretchSession.repository.js';
import { MeditationSessionRepository } from './meditationSession.repository.js';
import { BarcodeRepository } from './barcode.repository.js';
import { GuidedMeditationRepository } from './guided-meditation.repository.js';
import { CyclingActivityRepository } from './cycling-activity.repository.js';
import { VacationRepository } from './vacation.repository.js';

export { BaseRepository } from './base.repository.js';
export { ExerciseRepository } from './exercise.repository.js';
export { PlanRepository } from './plan.repository.js';
export { PlanDayRepository } from './plan-day.repository.js';
export { PlanDayExerciseRepository } from './plan-day-exercise.repository.js';
export { MesocycleRepository } from './mesocycle.repository.js';
export { WorkoutRepository } from './workout.repository.js';
export { WorkoutSetRepository } from './workout-set.repository.js';
export { WorkoutOfflineRepository } from './workout-offline.repository.js';
export { StretchSessionRepository } from './stretchSession.repository.js';
export { MeditationSessionRepository } from './meditationSession.repository.js';
export { BarcodeRepository } from './barcode.repository.js';
export { GuidedMeditationRepository } from './guided-meditation.repository.js';
export { CyclingActivityRepository } from './cycling-activity.repository.js';
export { VacationRepository } from './vacation.repository.js';
export type { CyclingActivityUpdate, CompletedSetRow } from '../shared.js';

// Singleton instances for use with the default database
let exerciseRepository: ExerciseRepository | null = null;
let planRepository: PlanRepository | null = null;
let planDayRepository: PlanDayRepository | null = null;
let planDayExerciseRepository: PlanDayExerciseRepository | null = null;
let mesocycleRepository: MesocycleRepository | null = null;
let workoutRepository: WorkoutRepository | null = null;
let workoutSetRepository: WorkoutSetRepository | null = null;
let stretchSessionRepository: StretchSessionRepository | null = null;
let meditationSessionRepository: MeditationSessionRepository | null = null;
let barcodeRepository: BarcodeRepository | null = null;
let guidedMeditationRepository: GuidedMeditationRepository | null = null;
let cyclingActivityRepository: CyclingActivityRepository | null = null;
let vacationRepository: VacationRepository | null = null;

// Reset all repository singletons (for testing)
export function resetRepositories(): void {
  exerciseRepository = null;
  planRepository = null;
  planDayRepository = null;
  planDayExerciseRepository = null;
  mesocycleRepository = null;
  workoutRepository = null;
  workoutSetRepository = null;
  stretchSessionRepository = null;
  meditationSessionRepository = null;
  barcodeRepository = null;
  guidedMeditationRepository = null;
  cyclingActivityRepository = null;
  vacationRepository = null;
}

export function getExerciseRepository(): ExerciseRepository {
  if (!exerciseRepository) {
    exerciseRepository = new ExerciseRepository(getFirestoreDb());
  }
  return exerciseRepository;
}

export function getPlanRepository(): PlanRepository {
  if (!planRepository) {
    planRepository = new PlanRepository(getFirestoreDb());
  }
  return planRepository;
}

export function getPlanDayRepository(): PlanDayRepository {
  if (!planDayRepository) {
    planDayRepository = new PlanDayRepository(getFirestoreDb());
  }
  return planDayRepository;
}

export function getPlanDayExerciseRepository(): PlanDayExerciseRepository {
  if (!planDayExerciseRepository) {
    planDayExerciseRepository = new PlanDayExerciseRepository(getFirestoreDb());
  }
  return planDayExerciseRepository;
}

export function getMesocycleRepository(): MesocycleRepository {
  if (!mesocycleRepository) {
    mesocycleRepository = new MesocycleRepository(getFirestoreDb());
  }
  return mesocycleRepository;
}

export function getWorkoutRepository(): WorkoutRepository {
  if (!workoutRepository) {
    workoutRepository = new WorkoutRepository(getFirestoreDb());
  }
  return workoutRepository;
}

export function getWorkoutSetRepository(): WorkoutSetRepository {
  if (!workoutSetRepository) {
    workoutSetRepository = new WorkoutSetRepository(getFirestoreDb());
  }
  return workoutSetRepository;
}

export function getStretchSessionRepository(): StretchSessionRepository {
  if (!stretchSessionRepository) {
    stretchSessionRepository = new StretchSessionRepository(getFirestoreDb());
  }
  return stretchSessionRepository;
}

export function getMeditationSessionRepository(): MeditationSessionRepository {
  if (!meditationSessionRepository) {
    meditationSessionRepository = new MeditationSessionRepository(getFirestoreDb());
  }
  return meditationSessionRepository;
}

export function getBarcodeRepository(): BarcodeRepository {
  if (!barcodeRepository) {
    barcodeRepository = new BarcodeRepository(getFirestoreDb());
  }
  return barcodeRepository;
}

export function getGuidedMeditationRepository(): GuidedMeditationRepository {
  if (!guidedMeditationRepository) {
    guidedMeditationRepository = new GuidedMeditationRepository(getFirestoreDb());
  }
  return guidedMeditationRepository;
}

export function getCyclingActivityRepository(): CyclingActivityRepository {
  if (!cyclingActivityRepository) {
    cyclingActivityRepository = new CyclingActivityRepository(getFirestoreDb());
  }
  return cyclingActivityRepository;
}

export function getVacationRepository(): VacationRepository {
  if (!vacationRepository) {
    vacationRepository = new VacationRepository(getFirestoreDb());
  }
  return vacationRepository;
}

// Helper to create repositories with a custom database (useful for testing)
export function createRepositories(db: Firestore): {
  exercise: ExerciseRepository;
  plan: PlanRepository;
  planDay: PlanDayRepository;
  planDayExercise: PlanDayExerciseRepository;
  mesocycle: MesocycleRepository;
  workout: WorkoutRepository;
  workoutSet: WorkoutSetRepository;
  stretchSession: StretchSessionRepository;
  meditationSession: MeditationSessionRepository;
  barcode: BarcodeRepository;
  guidedMeditation: GuidedMeditationRepository;
  cyclingActivity: CyclingActivityRepository;
  vacation: VacationRepository;
} {
  return {
    exercise: new ExerciseRepository(db),
    plan: new PlanRepository(db),
    planDay: new PlanDayRepository(db),
    planDayExercise: new PlanDayExerciseRepository(db),
    mesocycle: new MesocycleRepository(db),
    workout: new WorkoutRepository(db),
    workoutSet: new WorkoutSetRepository(db),
    stretchSession: new StretchSessionRepository(db),
    meditationSession: new MeditationSessionRepository(db),
    barcode: new BarcodeRepository(db),
    guidedMeditation: new GuidedMeditationRepository(db),
    cyclingActivity: new CyclingActivityRepository(db),
    vacation: new VacationRepository(db),
  };
}
