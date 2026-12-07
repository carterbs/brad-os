import { ConflictError, NotFoundError } from '../types/errors.js';
import { planDaySnapshotSchema } from '../schemas/workout.schema.js';
import type { Firestore } from 'firebase-admin/firestore';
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

    const snapshot = planDaySnapshotSchema.safeParse(data['plan_day_snapshot']);
    return {
      id,
      ...(snapshot.success ? { plan_day_snapshot: snapshot.data } : {}),
      mesocycle_id: mesocycleId,
      plan_day_id: planDayId,
      ...(typeof data['duration_weeks'] === 'number' ? { duration_weeks: data['duration_weeks'] } : {}),
      week_number: weekNumber,
      scheduled_date: scheduledDate,
      status,
      started_at: startedAt,
      completed_at: completedAt,
    };
  }

  async reschedule(id: string, scheduledDate: string): Promise<Workout> {
    const ref = this.collection.doc(id);
    return this.db.runTransaction(async (transaction) => {
      const workout = this.docToEntity(await transaction.get(ref));
      if (!workout) throw new NotFoundError('Workout', id);
      if (workout.status !== 'pending' || workout.started_at !== null) {
        throw new ConflictError('Only an unstarted workout can be rescheduled');
      }
      if (workout.scheduled_date !== scheduledDate) {
        transaction.update(ref, { scheduled_date: scheduledDate, schedule_overridden: true });
      }
      return { ...workout, scheduled_date: scheduledDate };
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

  async findNextPending(): Promise<Workout | null> {
    const pendingSnapshot = await this.collection
      .where('status', '==', 'pending')
      .orderBy('scheduled_date')
      .limit(1)
      .get();

    const inProgressSnapshot = await this.collection
      .where('status', '==', 'in_progress')
      .orderBy('scheduled_date')
      .limit(1)
      .get();

    const candidates: Workout[] = [];

    if (!pendingSnapshot.empty) {
      const doc = pendingSnapshot.docs[0];
      if (doc !== undefined) {
        const data = doc.data();
        if (isRecord(data)) {
          const parsed = this.parseEntity(doc.id, data);
          if (parsed !== null) {
            candidates.push(parsed);
          }
        }
      }
    }

    if (!inProgressSnapshot.empty) {
      const doc = inProgressSnapshot.docs[0];
      if (doc !== undefined) {
        const data = doc.data();
        if (isRecord(data)) {
          const parsed = this.parseEntity(doc.id, data);
          if (parsed !== null) {
            candidates.push(parsed);
          }
        }
      }
    }

    if (candidates.length === 0) {
      return null;
    }

    candidates.sort((a, b) => a.scheduled_date.localeCompare(b.scheduled_date));
    return candidates[0] ?? null;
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
