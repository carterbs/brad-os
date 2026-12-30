import type { Workout, WorkoutSet } from './database.js';

type StoredWorkoutOfflineOperation =
  import('../schemas/workout-offline.schema.js').StoredWorkoutOfflineOperation;
type StoredWorkoutOfflineAttempt =
  import('../schemas/workout-offline.schema.js').StoredWorkoutOfflineAttempt;
type StoredWorkoutOfflineEffect =
  import('../schemas/workout-offline.schema.js').StoredWorkoutOfflineEffect;
type OfflineWorkoutOperationResult =
  import('../schemas/workout-offline.schema.js').OfflineWorkoutOperationResult;

export interface WorkoutOfflineTransaction {
  getTrainingPause(date: string, startedAt: Date): Promise<{ revision: number; planningDate: string } | null>;
  getOperationAndWorkout(operationId: string, workoutId: string): Promise<{
    operation: StoredWorkoutOfflineOperation | null;
    workout: Workout | null;
  }>;
  getAttempt(attemptId: string): Promise<StoredWorkoutOfflineAttempt | null>;
  getSet(setId: string): Promise<WorkoutSet | null>;
  getSetsForWorkout(workoutId: string): Promise<WorkoutSet[]>;
  getEffect(effectId: string): Promise<StoredWorkoutOfflineEffect | null>;
  createSet(data: Omit<WorkoutSet, 'id'>): string;
  setOperation(record: StoredWorkoutOfflineOperation): void;
  setAttempt(record: StoredWorkoutOfflineAttempt): void;
  updateWorkout(workoutId: string, data: Record<string, unknown>): void;
  updateSet(setId: string, data: Record<string, unknown>): void;
  deleteSet(setId: string): void;
  setEffect(record: StoredWorkoutOfflineEffect): void;
}

export interface WorkoutOfflineRepositoryPort {
  getOperation(operationId: string): Promise<StoredWorkoutOfflineOperation | null>;
  runTransaction<T>(
    callback: (transaction: WorkoutOfflineTransaction) => Promise<T>
  ): Promise<T>;
}

export interface OfflineWorkoutOperationOutcome {
  result: OfflineWorkoutOperationResult;
  serverRevision: number;
  attemptId: string | null;
}
