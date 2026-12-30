import {
  GrpcStatus,
  type Firestore,
  type QueryDocumentSnapshot,
  type Timestamp,
} from 'firebase-admin/firestore';
import type {
  WorkoutSet,
  CreateWorkoutSetDTO,
  UpdateWorkoutSetDTO,
  WorkoutSetStatus,
  CompletedSetRow,
  PreviousExerciseSession,
} from '../shared.js';
import { BaseRepository } from './base.repository.js';
import { getCollectionName } from '../firebase.js';
import {
  isRecord,
  readEnum,
  readNumber,
  readString,
} from './firestore-type-guards.js';

export function parseWorkoutSetEntity(
  id: string,
  data: Record<string, unknown>
): WorkoutSet | null {
  const workoutId = readString(data, 'workout_id');
  const exerciseId = readString(data, 'exercise_id');
  const setNumber = readNumber(data, 'set_number');
  const targetReps = readNumber(data, 'target_reps');
  const targetWeight = readNumber(data, 'target_weight');
  const status = readEnum(data, 'status', ['pending', 'completed', 'skipped'] as const);
  const rawActualReps = data['actual_reps'];
  const rawActualWeight = data['actual_weight'];

  const actualReps =
    rawActualReps === null ? null : readNumber(data, 'actual_reps');
  const actualWeight =
    rawActualWeight === null ? null : readNumber(data, 'actual_weight');

  if (
    workoutId === null ||
    exerciseId === null ||
    setNumber === null ||
    targetReps === null ||
    targetWeight === null ||
    status === null ||
    (rawActualReps !== null && actualReps === null) ||
    (rawActualWeight !== null && actualWeight === null)
  ) {
    return null;
  }

  return {
    id,
    workout_id: workoutId,
    exercise_id: exerciseId,
    set_number: setNumber,
    target_reps: targetReps,
    target_weight: targetWeight,
    actual_reps: actualReps,
    actual_weight: actualWeight,
    status,
  };
}

type CorrectCompletedSetResult =
  | { kind: 'updated'; set: WorkoutSet }
  | { kind: 'set_not_found' }
  | { kind: 'workout_not_found'; workoutId: string }
  | { kind: 'set_not_completed' }
  | { kind: 'workout_not_completed' };

type CompletedSetWithValues = Omit<WorkoutSet, 'actual_reps' | 'actual_weight'> & {
  actual_reps: number;
  actual_weight: number;
};

const FIRESTORE_IN_LIMIT = 30;
const FIRESTORE_INDEXED_VALUE_BYTES = 1500;

interface VersionedWorkoutSet {
  set: WorkoutSet;
  updateTime: Timestamp;
}

// A caller-provided document path can differ from the snapshot's leaf ID.
type LocatedWorkoutSet = VersionedWorkoutSet & { path: string };

export class WorkoutSetRepository extends BaseRepository<
  WorkoutSet,
  CreateWorkoutSetDTO,
  UpdateWorkoutSetDTO & Record<string, unknown>
> {
  protected override includeTimestampOnUpdate = false;

  constructor(db?: Firestore) {
    super('workout_sets', db);
  }

  async create(data: CreateWorkoutSetDTO): Promise<WorkoutSet> {
    const setData = {
      workout_id: data.workout_id,
      exercise_id: data.exercise_id,
      set_number: data.set_number,
      target_reps: data.target_reps,
      target_weight: data.target_weight,
      actual_reps: null,
      actual_weight: null,
      status: 'pending' as WorkoutSetStatus,
    };

    const docRef = await this.collection.add(setData);
    const workoutSet: WorkoutSet = {
      id: docRef.id,
      ...setData,
    };

    return workoutSet;
  }

  protected parseEntity(id: string, data: Record<string, unknown>): WorkoutSet | null {
    return parseWorkoutSetEntity(id, data);
  }

  protected parseCompletedSetRow(
    set: Omit<WorkoutSet, 'actual_reps' | 'actual_weight'> & {
      actual_reps: number;
      actual_weight: number;
    },
    workoutSummary: {
      scheduled_date: string;
      completed_at: string | null;
      week_number: number;
      mesocycle_id: string;
    }
  ): CompletedSetRow {
    return {
      workout_id: set.workout_id,
      exercise_id: set.exercise_id,
      set_number: set.set_number,
      actual_weight: set.actual_weight,
      actual_reps: set.actual_reps,
      scheduled_date: workoutSummary.scheduled_date,
      completed_at: workoutSummary.completed_at,
      week_number: workoutSummary.week_number,
      mesocycle_id: workoutSummary.mesocycle_id,
    };
  }

  protected parseCompletedWorkoutSummary(data: Record<string, unknown>): {
    scheduled_date: string;
    completed_at: string | null;
    week_number: number;
    mesocycle_id: string;
  } | null {
    const scheduledDate = readString(data, 'scheduled_date');
    const rawCompletedAt = data['completed_at'];
    const completedAt = rawCompletedAt === null ? null : readString(data, 'completed_at');
    const weekNumber = readNumber(data, 'week_number');
    const mesocycleId = readString(data, 'mesocycle_id');
    const status = readEnum(
      data,
      'status',
      ['pending', 'in_progress', 'completed', 'skipped'] as const
    );

    if (
      scheduledDate === null ||
      weekNumber === null ||
      mesocycleId === null ||
      status === null ||
      status !== 'completed' ||
      (rawCompletedAt !== null && completedAt === null)
    ) {
      return null;
    }

    return {
      scheduled_date: scheduledDate,
      completed_at: completedAt,
      week_number: weekNumber,
      mesocycle_id: mesocycleId,
    };
  }

  private hasLoggedWorkingSet(set: WorkoutSet): boolean {
    return set.status === 'completed' && set.actual_weight !== null && set.actual_reps !== null;
  }

  async correctCompletedSet(
    id: string,
    actualReps: number,
    actualWeight: number
  ): Promise<CorrectCompletedSetResult> {
    const setRef = this.collection.doc(id);
    const workoutsCollection = this.db.collection(getCollectionName('workouts'));

    return this.db.runTransaction(async (transaction): Promise<CorrectCompletedSetResult> => {
      const setSnapshot = await transaction.get(setRef);
      if (!setSnapshot.exists) {
        return { kind: 'set_not_found' };
      }

      const setData = setSnapshot.data();
      if (!isRecord(setData)) {
        return { kind: 'set_not_completed' };
      }
      const set = this.parseEntity(setSnapshot.id, setData);
      if (
        set === null ||
        set.status !== 'completed' ||
        set.actual_reps === null ||
        set.actual_weight === null
      ) {
        return { kind: 'set_not_completed' };
      }

      const workoutId = set.workout_id;
      const workoutRef = workoutsCollection.doc(workoutId);
      const workoutSnapshot = await transaction.get(workoutRef);
      if (!workoutSnapshot.exists) {
        return { kind: 'workout_not_found', workoutId };
      }
      const workoutData = workoutSnapshot.data();
      if (!isRecord(workoutData) || workoutData['status'] !== 'completed') {
        return { kind: 'workout_not_completed' };
      }

      transaction.update(setRef, {
        actual_reps: actualReps,
        actual_weight: actualWeight,
      });

      return {
        kind: 'updated',
        set: { ...set, actual_reps: actualReps, actual_weight: actualWeight },
      };
    });
  }

  async findVersionedById(path: string): Promise<LocatedWorkoutSet | null> {
    return this.withFirestoreSpan('read', async () => {
      const doc = await this.collection.doc(path).get();
      if (!doc.exists || doc.updateTime === undefined) return null;
      const set = this.docToEntity(doc);
      return set === null ? null : { set, path, updateTime: doc.updateTime };
    });
  }

  async findByWorkoutId(workoutId: string): Promise<WorkoutSet[]> {
    const rows = await this.findVersionedByWorkoutId(workoutId);
    return rows.map(({ set }) => set);
  }

  async findVersionedByWorkoutId(workoutId: string): Promise<VersionedWorkoutSet[]> {
    const snapshot = await this.collection
      .where('workout_id', '==', workoutId)
      .orderBy('exercise_id')
      .orderBy('set_number')
      .get();
    return this.parseVersionedSets(snapshot.docs);
  }

  async findByWorkoutIds(
    ids: readonly string[],
    exerciseIds?: ReadonlySet<string>
  ): Promise<Map<string, WorkoutSet[]>> {
    const workoutIds = [...new Set(ids)];
    const grouped = new Map<string, WorkoutSet[]>(workoutIds.map((id) => [id, []]));
    if (exerciseIds?.size === 0) return grouped;

    // A second IN multiplies disjunctions. Filter multiple lifts and strings
    // beyond Firestore's indexed byte limit in memory instead.
    const exerciseId = exerciseIds?.size === 1 ? [...exerciseIds][0] : undefined;
    const narrow = exerciseId !== undefined && Buffer.byteLength(exerciseId) <= FIRESTORE_INDEXED_VALUE_BYTES;
    const queries: Promise<void>[] = [];
    for (let i = 0; i < workoutIds.length; i += FIRESTORE_IN_LIMIT) {
      const chunk = workoutIds.slice(i, i + FIRESTORE_IN_LIMIT);
      queries.push(this.withFirestoreSpan('read', async () => {
        const batch = this.collection.where('workout_id', 'in', chunk);
        const query = narrow ? batch.where('exercise_id', '==', exerciseId) : batch.orderBy('exercise_id');
        // Each workout belongs to exactly one chunk, so Firestore's set order is preserved.
        const snapshot = await query.orderBy('set_number').get();
        for (const doc of snapshot.docs) {
          const set = this.docToEntity(doc);
          if (set === null || (exerciseIds !== undefined && !exerciseIds.has(set.exercise_id))) continue;
          grouped.get(set.workout_id)?.push(set);
        }
      }));
    }
    await Promise.all(queries);
    return grouped;
  }

  async findByWorkoutAndExercise(
    workoutId: string,
    exerciseId: string
  ): Promise<WorkoutSet[]> {
    const rows = await this.findVersionedByWorkoutAndExercise(workoutId, exerciseId);
    return rows.map(({ set }) => set);
  }

  async findVersionedByWorkoutAndExercise(
    workoutId: string,
    exerciseId: string
  ): Promise<VersionedWorkoutSet[]> {
    const snapshot = await this.collection
      .where('workout_id', '==', workoutId)
      .where('exercise_id', '==', exerciseId)
      .orderBy('set_number')
      .get();
    return this.parseVersionedSets(snapshot.docs);
  }

  private parseVersionedSets(docs: readonly QueryDocumentSnapshot[]): VersionedWorkoutSet[] {
    const rows: VersionedWorkoutSet[] = [];
    for (const doc of docs) {
      const set = this.docToEntity(doc);
      if (set !== null) rows.push({ set, updateTime: doc.updateTime });
    }
    return rows;
  }

  private isStaleVersion(error: unknown): boolean {
    return isRecord(error) &&
      (error['code'] === GrpcStatus.FAILED_PRECONDITION || error['code'] === GrpcStatus.NOT_FOUND);
  }

  /** For callers that already validated the set and do not return the updated entity. */
  async updateKnownSet({ set, updateTime }: VersionedWorkoutSet, data: UpdateWorkoutSetDTO): Promise<void> {
    await this.applyKnownUpdate(set.id, updateTime, data, false);
  }

  async updateKnownSetAndRead(row: LocatedWorkoutSet, data: UpdateWorkoutSetDTO): Promise<WorkoutSet | null> {
    return this.applyKnownUpdate(row.path, row.updateTime, data, true);
  }

  private async applyKnownUpdate(
    path: string,
    updateTime: Timestamp,
    data: UpdateWorkoutSetDTO,
    readBack: boolean
  ): Promise<WorkoutSet | null> {
    return this.withFirestoreSpan('update', async () => {
      const updates = this.buildUpdatePayload(data);
      if (Object.keys(updates).length > 0) {
        try {
          await this.collection.doc(path).update(updates, { lastUpdateTime: updateTime });
        } catch (error) {
          if (!this.isStaleVersion(error)) throw error;
          // A concurrent change invalidated the snapshot. Re-read and validate as usual.
          return this.update(path, data);
        }
      }
      return readBack ? this.findById(path) : null;
    });
  }

  async deleteKnownSet({ set, updateTime }: VersionedWorkoutSet): Promise<boolean> {
    return this.withFirestoreSpan('delete', async () => {
      try {
        await this.collection.doc(set.id).delete({ lastUpdateTime: updateTime });
        return true;
      } catch (error) {
        if (!this.isStaleVersion(error)) throw error;
        // A concurrent change invalidated the query snapshot. Re-read and validate as usual.
        return this.delete(set.id);
      }
    });
  }

  async findByStatus(status: WorkoutSetStatus): Promise<WorkoutSet[]> {
    const snapshot = await this.collection.where('status', '==', status).get();
    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((set): set is WorkoutSet => set !== null);
  }

  async findAll(): Promise<WorkoutSet[]> {
    const snapshot = await this.collection
      .orderBy('workout_id')
      .orderBy('exercise_id')
      .orderBy('set_number')
      .get();
    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((set): set is WorkoutSet => set !== null);
  }

  private async readWorkoutFields(
    workoutIds: string[],
    fieldMask: string[]
  ): Promise<Map<string, Record<string, unknown>>> {
    const workouts = new Map<string, Record<string, unknown>>();
    if (workoutIds.length === 0) return workouts;

    const collection = this.db.collection(getCollectionName('workouts'));
    const refs = workoutIds.map((id) => collection.doc(id));
    const docs = await this.withFirestoreSpan('read', () => this.db.getAll(...refs, { fieldMask }));
    // The SDK returns snapshots in input order, including missing documents.
    for (const [index, doc] of docs.entries()) {
      const id = workoutIds[index];
      const data = doc.data();
      if (id !== undefined && doc.exists && isRecord(data)) workouts.set(id, data);
    }
    return workouts;
  }

  async findPreviousLoggedSessionByExerciseId(
    exerciseId: string,
    excludedWorkoutId: string
  ): Promise<PreviousExerciseSession | null> {
    const sessions = await this.findPreviousLoggedSessionsByExerciseIds([exerciseId], excludedWorkoutId);
    return sessions.get(exerciseId) ?? null;
  }

  async findPreviousLoggedSessionsByExerciseIds(
    exerciseIds: readonly string[],
    excludedWorkoutId: string
  ): Promise<Map<string, PreviousExerciseSession | null>> {
    const ids = [...new Set(exerciseIds)];
    const byExercise = new Map(ids.map((id) => [id, new Map<string, WorkoutSet[]>()]));
    const workoutIds = new Set<string>();
    const queries: Promise<void>[] = [];
    for (let i = 0; i < ids.length; i += FIRESTORE_IN_LIMIT) {
      const chunk = ids.slice(i, i + FIRESTORE_IN_LIMIT);
      queries.push(this.withFirestoreSpan('read', async () => {
        const query = chunk.length === 1
          ? this.collection.where('exercise_id', '==', chunk[0])
          : this.collection.where('exercise_id', 'in', chunk);
        const snapshot = await query.get();
        for (const doc of snapshot.docs) {
          const set = this.docToEntity(doc);
          if (set === null || set.workout_id === excludedWorkoutId) continue;
          const byWorkout = byExercise.get(set.exercise_id);
          if (byWorkout === undefined) continue;
          const sets = byWorkout.get(set.workout_id) ?? [];
          sets.push(set);
          byWorkout.set(set.workout_id, sets);
          if (this.hasLoggedWorkingSet(set)) workoutIds.add(set.workout_id);
        }
      }));
    }
    await Promise.all(queries);
    const workouts = await this.readWorkoutFields(
      [...workoutIds],
      ['scheduled_date', 'completed_at', 'started_at']
    );
    const sessions = new Map<string, PreviousExerciseSession | null>();
    for (const [id, byWorkout] of byExercise) {
      sessions.set(id, this.latestLoggedSession(id, byWorkout, workouts));
    }
    return sessions;
  }

  private latestLoggedSession(
    exerciseId: string,
    setsByWorkout: Map<string, WorkoutSet[]>,
    workouts: Map<string, Record<string, unknown>>
  ): PreviousExerciseSession | null {
    let latest: Omit<PreviousExerciseSession, 'sets'> | null = null;
    for (const [workoutId, sets] of setsByWorkout) {
      // Another lift in the same workout may have qualified it for the shared read.
      const data = workouts.get(workoutId);
      if (data === undefined || !sets.some((set) => this.hasLoggedWorkingSet(set))) continue;
      const scheduledDate = readString(data, 'scheduled_date');
      if (scheduledDate === null) continue;
      const completedAt = readString(data, 'completed_at');
      const startedAt = readString(data, 'started_at');
      if (latest !== null) {
        const dateOrder = (completedAt ?? startedAt ?? scheduledDate).localeCompare(
          latest.completed_at ?? latest.started_at ?? latest.scheduled_date
        );
        if (dateOrder < 0 || (dateOrder === 0 && workoutId.localeCompare(latest.workout_id) <= 0)) continue;
      }
      latest = {
        exercise_id: exerciseId,
        workout_id: workoutId,
        completed_at: completedAt,
        started_at: startedAt,
        scheduled_date: scheduledDate,
      };
    }
    if (latest === null) return null;
    const sets = setsByWorkout.get(latest.workout_id) ?? [];
    return {
      ...latest,
      sets: sets.sort((left, right) => left.set_number - right.set_number).map((set) => {
        const recorded = this.hasLoggedWorkingSet(set);
        return {
          set_number: set.set_number,
          status: set.status,
          actual_weight: recorded ? set.actual_weight : null,
          actual_reps: recorded ? set.actual_reps : null,
        };
      }),
    };
  }

  async findCompletedByExerciseId(exerciseId: string): Promise<CompletedSetRow[]> {
    const setsSnapshot = await this.collection
      .where('exercise_id', '==', exerciseId)
      .where('status', '==', 'completed')
      .get();

    if (setsSnapshot.empty) {
      return [];
    }

    const completedSetRows: CompletedSetRow[] = [];
    const setResults = setsSnapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        const set = this.parseEntity(doc.id, data);
        if (set === null) {
          return null;
        }
        if (set.actual_weight === null || set.actual_reps === null) {
          return null;
        }
        return {
          ...set,
          actual_reps: set.actual_reps,
          actual_weight: set.actual_weight,
        };
      })
      .filter((set): set is CompletedSetWithValues => set !== null);

    if (setResults.length === 0) {
      return [];
    }

    const workouts = await this.readWorkoutFields(
      [...new Set(setResults.map((set) => set.workout_id))],
      ['scheduled_date', 'completed_at', 'week_number', 'mesocycle_id', 'status']
    );

    const workoutMap = new Map<
      string,
      {
        scheduled_date: string;
        completed_at: string | null;
        week_number: number;
        mesocycle_id: string;
      }
    >();

    for (const [workoutId, data] of workouts) {
      const workoutSummary = this.parseCompletedWorkoutSummary(data);
      if (workoutSummary !== null) {
        workoutMap.set(workoutId, workoutSummary);
      }
    }

    for (const set of setResults) {
      const workoutSummary = workoutMap.get(set.workout_id);
      if (workoutSummary === undefined) {
        continue;
      }

      completedSetRows.push(this.parseCompletedSetRow(set, workoutSummary));
    }

    completedSetRows.sort((a, b) => {
      if (a.completed_at !== null && b.completed_at !== null) {
        const cmp = a.completed_at.localeCompare(b.completed_at);
        if (cmp !== 0) {
          return cmp;
        }
      }

      const dateCmp = a.scheduled_date.localeCompare(b.scheduled_date);
      if (dateCmp !== 0) {
        return dateCmp;
      }
      return a.set_number - b.set_number;
    });

    return completedSetRows;
  }
}
