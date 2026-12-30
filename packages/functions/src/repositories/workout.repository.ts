import { ConflictError, NotFoundError } from '../types/errors.js';
import { planDaySnapshotSchema } from '../schemas/workout.schema.js';
import { workoutOfflineStateSchema } from '../schemas/workout-offline.schema.js';
import {
  GrpcStatus,
  type DocumentSnapshot,
  type Firestore,
  type Transaction,
} from 'firebase-admin/firestore';
import type {
  Workout,
  CreateWorkoutDTO,
  UpdateWorkoutDTO,
  WorkoutStatus,
} from '../shared.js';
import { BaseRepository } from './base.repository.js';
import {
  isRecord,
  readEnum,
  readNumber,
  readString,
} from './firestore-type-guards.js';

export function parseWorkoutEntity(
  id: string,
  data: Record<string, unknown>
): Workout | null {
  const mesocycleId = readString(data, 'mesocycle_id');
  const planDayId = readString(data, 'plan_day_id');
  const weekNumber = readNumber(data, 'week_number');
  const scheduledDate = readString(data, 'scheduled_date');
  const status = readEnum(
    data,
    'status',
    ['pending', 'in_progress', 'completed', 'skipped'] as const
  );
  const rawStartedAt = data['started_at'];
  const rawCompletedAt = data['completed_at'];
  const startedAt =
    rawStartedAt === undefined || rawStartedAt === null
      ? null
      : readString(data, 'started_at');
  const completedAt =
    rawCompletedAt === undefined || rawCompletedAt === null
      ? null
      : readString(data, 'completed_at');

  if (
    mesocycleId === null ||
    planDayId === null ||
    weekNumber === null ||
    scheduledDate === null ||
    status === null ||
    (rawStartedAt !== undefined && rawStartedAt !== null && startedAt === null) ||
    (rawCompletedAt !== undefined && rawCompletedAt !== null && completedAt === null)
  ) {
    return null;
  }

  const snapshot = data['plan_day_snapshot'] === undefined
    ? undefined
    : planDaySnapshotSchema.safeParse(data['plan_day_snapshot']);
  const offline = data['offline'] === undefined
    ? undefined
    : workoutOfflineStateSchema.safeParse(data['offline']);
  return {
    id,
    ...(snapshot?.success === true ? { plan_day_snapshot: snapshot.data } : {}),
    mesocycle_id: mesocycleId,
    plan_day_id: planDayId,
    ...(typeof data['duration_weeks'] === 'number' ? { duration_weeks: data['duration_weeks'] } : {}),
    week_number: weekNumber,
    scheduled_date: scheduledDate,
    status,
    started_at: startedAt,
    completed_at: completedAt,
    ...(offline?.success === true ? { offline: offline.data } : {}),
  };
}

/**
 * Convert a local date boundary to a UTC timestamp.
 * @param localDate - Local date in YYYY-MM-DD format
 * @param isEndOfDay - If true, returns end of day (23:59:59.999), otherwise start of day (00:00:00.000)
 * @param timezoneOffsetMinutes - Timezone offset in minutes from Date.getTimezoneOffset()
 *                                 (positive for west of UTC, negative for east)
 * @returns UTC timestamp in ISO format
 */
function localDateToUtcBoundary(
  localDate: string,
  isEndOfDay: boolean,
  timezoneOffsetMinutes: number
): string {
  const parts = localDate.split('-').map(Number);
  const year = parts[0] ?? 0;
  const month = parts[1] ?? 1;
  const day = parts[2] ?? 1;

  const localMs = Date.UTC(
    year,
    month - 1,
    day,
    isEndOfDay ? 23 : 0,
    isEndOfDay ? 59 : 0,
    isEndOfDay ? 59 : 0,
    isEndOfDay ? 999 : 0
  );

  const utcMs = localMs + timezoneOffsetMinutes * 60 * 1000;
  return new Date(utcMs).toISOString();
}

const workoutSnapshot = Symbol('workoutSnapshot');

interface VersionedWorkout {
  readonly workout: Workout;
  readonly [workoutSnapshot]: DocumentSnapshot;
}

export class WorkoutRepository extends BaseRepository<
  Workout,
  CreateWorkoutDTO,
  UpdateWorkoutDTO & Record<string, unknown>
> {
  protected override includeTimestampOnUpdate = false;

  constructor(db?: Firestore) {
    super('workouts', db);
  }

  async create(data: CreateWorkoutDTO & { duration_weeks?: number }): Promise<Workout> {
    const workoutData = {
      mesocycle_id: data.mesocycle_id,
      plan_day_id: data.plan_day_id,
      ...(data.duration_weeks === undefined ? {} : { duration_weeks: data.duration_weeks }),
      week_number: data.week_number,
      scheduled_date: data.scheduled_date,
      status: 'pending' as WorkoutStatus,
      started_at: null,
      completed_at: null,
    };

    const docRef = await this.collection.add(workoutData);
    const workout: Workout = {
      id: docRef.id,
      ...workoutData,
    };

    return workout;
  }

  protected parseEntity(id: string, data: Record<string, unknown>): Workout | null {
    return parseWorkoutEntity(id, data);
  }

  /** Only a full, parsed snapshot can be used for a guarded legacy update. */
  async findVersionedById(id: string): Promise<VersionedWorkout | null> {
    return this.withFirestoreSpan('read', async () => {
      const snapshot = await this.collection.doc(id).get();
      const workout = this.docToEntity(snapshot);
      return workout ? { workout, [workoutSnapshot]: snapshot } : null;
    });
  }

  private assertOnline(workout: Workout): void {
    if (workout.offline !== undefined) {
      throw new ConflictError('Workout is managed by an offline session', {
        reason: 'offline_session_conflict',
        attemptId: workout.offline.attemptId,
        status: workout.offline.status,
      });
    }
  }

  override async update(
    id: string,
    data: UpdateWorkoutDTO & Record<string, unknown>,
    checked?: VersionedWorkout | null
  ): Promise<Workout | null> {
    const ref = this.collection.doc(id);
    const snapshot = checked?.[workoutSnapshot];
    const updates = this.buildUpdatePayload(data);
    const empty = Object.keys(updates).length === 0;
    if (!snapshot?.updateTime || !snapshot.ref.isEqual(ref) || empty) {
      const existing = await this.findById(id);
      if (!existing) return null;
      this.assertOnline(existing);
      if (empty) return existing;
      await ref.update(updates);
      return this.findById(id);
    }

    // Revalidate the immutable snapshot, not the object returned to the caller.
    const initial = this.docToEntity(snapshot);
    if (!initial) return null;
    this.assertOnline(initial);
    try {
      await ref.update(updates, { lastUpdateTime: snapshot.updateTime });
    } catch (error) {
      if (!isRecord(error) ||
          (error['code'] !== GrpcStatus.FAILED_PRECONDITION && error['code'] !== GrpcStatus.NOT_FOUND)) {
        throw error;
      }
      // A racing writer may have handed the workout to an offline session.
      const fresh = await this.findVersionedById(id);
      if (!fresh) return null;
      const version = fresh[workoutSnapshot].updateTime;
      if (version && snapshot.updateTime.isEqual(version)) throw error;
      this.assertOnline(fresh.workout);
      await ref.update(updates);
    }
    return this.findById(id);
  }

  override async delete(id: string): Promise<boolean> {
    const existing = await this.findById(id);
    if (existing === null) {
      return false;
    }
    this.assertOnline(existing);
    await this.collection.doc(id).delete();
    return true;
  }

  async reschedule(id: string, scheduledDate: string): Promise<Workout> {
    const ref = this.collection.doc(id);
    return this.db.runTransaction(async (transaction) => {
      const workout = this.docToEntity(await transaction.get(ref));
      if (!workout) throw new NotFoundError('Workout', id);
      if (workout.offline !== undefined) {
        throw new ConflictError('Workout is managed by an offline session', {
          reason: 'offline_session_conflict',
          attemptId: workout.offline.attemptId,
          status: workout.offline.status,
        });
      }
      if (workout.status !== 'pending' || workout.started_at !== null) {
        throw new ConflictError('Only an unstarted workout can be rescheduled');
      }
      if (workout.scheduled_date !== scheduledDate) {
        transaction.update(ref, { scheduled_date: scheduledDate, schedule_overridden: true });
      }
      return { ...workout, scheduled_date: scheduledDate };
    });
  }

  async startAtomically(
    id: string,
    startedAt: string,
    guard: (transaction: Transaction, workout: Workout) => Promise<void>
  ): Promise<Workout> {
    const ref = this.collection.doc(id);
    return this.db.runTransaction(async (transaction) => {
      const workout = this.docToEntity(await transaction.get(ref));
      if (workout === null) throw new NotFoundError('Workout', id);
      await guard(transaction, workout);
      transaction.update(ref, { status: 'in_progress', started_at: startedAt });
      return { ...workout, status: 'in_progress', started_at: startedAt };
    });
  }

  async findByMesocycleId(mesocycleId: string): Promise<Workout[]> {
    const snapshot = await this.collection
      .where('mesocycle_id', '==', mesocycleId)
      .orderBy('scheduled_date')
      .get();
    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((workout): workout is Workout => workout !== null);
  }

  async findByStatus(status: WorkoutStatus): Promise<Workout[]> {
    const snapshot = await this.collection
      .where('status', '==', status)
      .orderBy('scheduled_date')
      .get();
    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((workout): workout is Workout => workout !== null);
  }

  async findOutstanding(range?: { startDate: string; endDate: string }): Promise<Workout[]> {
    let query = this.collection.where('status', 'in', ['pending', 'in_progress']);
    if (range !== undefined) {
      query = query
        .where('scheduled_date', '>=', range.startDate)
        .where('scheduled_date', '<=', range.endDate);
    }
    const snapshot = await query.orderBy('scheduled_date').get();
    return snapshot.docs
      .map((doc) => this.docToEntity(doc))
      .filter((workout): workout is Workout => workout !== null);
  }

  async findByDate(date: string): Promise<Workout[]> {
    const snapshot = await this.collection
      .where('scheduled_date', '==', date)
      .get();
    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((workout): workout is Workout => workout !== null);
  }

  async findByCompletedAtRange(startTimestamp: string, endTimestamp: string): Promise<Workout[]> {
    const snapshot = await this.collection
      .where('completed_at', '>=', startTimestamp)
      .where('completed_at', '<=', endTimestamp)
      .orderBy('completed_at', 'desc')
      .get();
    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((workout): workout is Workout => workout !== null);
  }

  async findPreviousWeekWorkout(
    mesocycleId: string,
    planDayId: string,
    currentWeekNumber: number
  ): Promise<Workout | null> {
    if (currentWeekNumber <= 1) {
      return null;
    }

    const snapshot = await this.collection
      .where('mesocycle_id', '==', mesocycleId)
      .where('plan_day_id', '==', planDayId)
      .where('week_number', '==', currentWeekNumber - 1)
      .limit(1)
      .get();

    if (snapshot.empty) {
      return null;
    }
    const doc = snapshot.docs[0];
    if (doc === undefined) {
      return null;
    }
    const data = doc.data();
    if (!isRecord(data)) {
      return null;
    }
    return this.parseEntity(doc.id, data);
  }

  /** Batch the short progression history window using the existing plan day index. */
  async findFirstForWeeks(
    mesocycleId: string,
    planDayId: string,
    weeks: readonly number[]
  ): Promise<Map<number, Workout | null>> {
    const results = new Map<number, Workout | null>();
    if (weeks.length === 0) return results;
    const snapshot = await this.collection
      .where('mesocycle_id', '==', mesocycleId)
      .where('plan_day_id', '==', planDayId)
      .where('week_number', 'in', weeks)
      .get();

    // As with a separate limit(1) for each week, the first document ID wins
    // even when that document fails validation.
    for (const doc of snapshot.docs) {
      const data = doc.data();
      if (!isRecord(data)) continue;
      const week = readNumber(data, 'week_number');
      if (week === null || results.has(week)) continue;
      results.set(week, this.parseEntity(doc.id, data));
    }
    return results;
  }

  async findNextPending(
    options: { exclude?: (workout: Workout) => boolean } = {}
  ): Promise<Workout | null> {
    const pendingSnapshot = await this.collection
      .where('status', '==', 'pending')
      .orderBy('scheduled_date')
      .limit(100)
      .get();

    const inProgressSnapshot = await this.collection
      .where('status', '==', 'in_progress')
      .orderBy('scheduled_date')
      .limit(1)
      .get();

    let pending: Workout | null = null;
    for (const doc of pendingSnapshot.docs) {
      const data = doc.data();
      if (!isRecord(data)) continue;
      const parsed = this.parseEntity(doc.id, data);
      if (parsed !== null && options.exclude?.(parsed) !== true) {
        pending = parsed;
        break;
      }
    }

    let inProgress: Workout | null = null;

    if (!inProgressSnapshot.empty) {
      const doc = inProgressSnapshot.docs[0];
      if (doc !== undefined) {
        const data = doc.data();
        if (isRecord(data)) {
          inProgress = this.parseEntity(doc.id, data);
        }
      }
    }

    if (inProgress !== null) return inProgress;
    return pending;
  }

  async findAll(): Promise<Workout[]> {
    const snapshot = await this.collection.orderBy('scheduled_date', 'desc').get();
    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((workout): workout is Workout => workout !== null);
  }

  async findCompletedInDateRange(
    startDate: string,
    endDate: string,
    timezoneOffset: number = 0
  ): Promise<Workout[]> {
    const startTimestamp = localDateToUtcBoundary(startDate, false, timezoneOffset);
    const endTimestamp = localDateToUtcBoundary(endDate, true, timezoneOffset);

    const snapshot = await this.collection
      .where('status', '==', 'completed')
      .where('completed_at', '>=', startTimestamp)
      .where('completed_at', '<=', endTimestamp)
      .orderBy('completed_at')
      .get();

    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((workout): workout is Workout => workout !== null);
  }
}
