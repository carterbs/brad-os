import type {
  CollectionReference,
  DocumentData,
  Firestore,
  Transaction,
} from 'firebase-admin/firestore';
import {
  storedWorkoutOfflineAttemptSchema,
  storedWorkoutOfflineEffectSchema,
  storedWorkoutOfflineOperationSchema,
  type StoredWorkoutOfflineAttempt,
  type StoredWorkoutOfflineEffect,
  type StoredWorkoutOfflineOperation,
  type Workout,
  type WorkoutOfflineTransaction,
  type WorkoutOfflineRepositoryPort,
  type WorkoutSet,
} from '../shared.js';
import { getFirestoreDb, getCollectionName } from '../firebase.js';
import { isRecord } from './firestore-type-guards.js';
import { parseWorkoutEntity } from './workout.repository.js';
import { parseWorkoutSetEntity } from './workout-set.repository.js';

const OPERATIONS_COLLECTION = 'workout_offline_operations';
const ATTEMPTS_COLLECTION = 'workout_offline_attempts';
const EFFECTS_COLLECTION = 'workout_offline_effects';

export class WorkoutOfflineRepository implements WorkoutOfflineRepositoryPort {
  private readonly db: Firestore;

  constructor(
    db?: Firestore,
    private readonly readPause?: (
      transaction: Transaction, date: string, startedAt: Date
    ) => ReturnType<WorkoutOfflineTransaction['getTrainingPause']>
  ) {
    this.db = db ?? getFirestoreDb();
  }

  async getOperation(operationId: string): Promise<StoredWorkoutOfflineOperation | null> {
    const snapshot = await this.operationsCollection().doc(operationId).get();
    if (!snapshot.exists) {
      return null;
    }
    return parseStoredOperation(snapshot.data());
  }

  async runTransaction<T>(
    callback: (transaction: WorkoutOfflineTransaction) => Promise<T>
  ): Promise<T> {
    return this.db.runTransaction(async (transaction) =>
      callback(this.createTransaction(transaction))
    );
  }

  private createTransaction(transaction: Transaction): WorkoutOfflineTransaction {
    return {
      getTrainingPause: async (date, startedAt) => {
        if (!this.readPause) throw new Error('Training pause policy is unavailable');
        return this.readPause(transaction, date, startedAt);
      },
      getOperation: async (operationId: string): Promise<StoredWorkoutOfflineOperation | null> => {
        const snapshot = await transaction.get(this.operationsCollection().doc(operationId));
        return snapshot.exists ? parseStoredOperation(snapshot.data()) : null;
      },
      getAttempt: async (attemptId: string): Promise<StoredWorkoutOfflineAttempt | null> => {
        const snapshot = await transaction.get(this.attemptsCollection().doc(attemptId));
        if (!snapshot.exists || !isRecord(snapshot.data())) {
          return null;
        }
        const parsed = storedWorkoutOfflineAttemptSchema.safeParse(snapshot.data());
        return parsed.success ? parsed.data : null;
      },
      getWorkout: async (workoutId: string): Promise<Workout | null> => {
        const snapshot = await transaction.get(this.workoutsCollection().doc(workoutId));
        const data = snapshot.data();
        if (!snapshot.exists || !isRecord(data)) {
          return null;
        }
        return parseWorkoutEntity(snapshot.id, data);
      },
      getSet: async (setId: string): Promise<WorkoutSet | null> => {
        const snapshot = await transaction.get(this.setsCollection().doc(setId));
        const data = snapshot.data();
        if (!snapshot.exists || !isRecord(data)) {
          return null;
        }
        return parseWorkoutSetEntity(snapshot.id, data);
      },
      getSetsForWorkout: async (workoutId: string): Promise<WorkoutSet[]> => {
        const snapshot = await transaction.get(
          this.setsCollection()
            .where('workout_id', '==', workoutId)
            .orderBy('exercise_id')
            .orderBy('set_number')
        );
        return snapshot.docs
          .map((doc) => {
            const data = doc.data();
            return isRecord(data) ? parseWorkoutSetEntity(doc.id, data) : null;
          })
          .filter((set): set is WorkoutSet => set !== null);
      },
      getEffect: async (effectId: string): Promise<StoredWorkoutOfflineEffect | null> => {
        const snapshot = await transaction.get(this.effectsCollection().doc(effectId));
        if (!snapshot.exists || !isRecord(snapshot.data())) {
          return null;
        }
        const parsed = storedWorkoutOfflineEffectSchema.safeParse(snapshot.data());
        return parsed.success ? parsed.data : null;
      },
      createSet: (data: Omit<WorkoutSet, 'id'>): string => {
        const ref = this.setsCollection().doc();
        transaction.set(ref, { ...data });
        return ref.id;
      },
      setOperation: (record: StoredWorkoutOfflineOperation): void => {
        transaction.set(this.operationsCollection().doc(record.operationId), { ...record });
      },
      setAttempt: (record: StoredWorkoutOfflineAttempt): void => {
        transaction.set(this.attemptsCollection().doc(record.attemptId), { ...record });
      },
      updateWorkout: (workoutId: string, data: Record<string, unknown>): void => {
        transaction.update(this.workoutsCollection().doc(workoutId), { ...data });
      },
      updateSet: (setId: string, data: Record<string, unknown>): void => {
        transaction.update(this.setsCollection().doc(setId), { ...data });
      },
      deleteSet: (setId: string): void => {
        transaction.delete(this.setsCollection().doc(setId));
      },
      setEffect: (record: StoredWorkoutOfflineEffect): void => {
        transaction.set(this.effectsCollection().doc(record.effectId), { ...record });
      },
    };
  }

  private operationsCollection(): CollectionReference<DocumentData> {
    return this.db.collection(getCollectionName(OPERATIONS_COLLECTION));
  }

  private attemptsCollection(): CollectionReference<DocumentData> {
    return this.db.collection(getCollectionName(ATTEMPTS_COLLECTION));
  }

  private effectsCollection(): CollectionReference<DocumentData> {
    return this.db.collection(getCollectionName(EFFECTS_COLLECTION));
  }

  private workoutsCollection(): CollectionReference<DocumentData> {
    return this.db.collection(getCollectionName('workouts'));
  }

  private setsCollection(): CollectionReference<DocumentData> {
    return this.db.collection(getCollectionName('workout_sets'));
  }
}

function parseStoredOperation(data: DocumentData | undefined): StoredWorkoutOfflineOperation | null {
  if (!isRecord(data)) {
    return null;
  }
  const parsed = storedWorkoutOfflineOperationSchema.safeParse(data);
  return parsed.success ? parsed.data : null;
}
