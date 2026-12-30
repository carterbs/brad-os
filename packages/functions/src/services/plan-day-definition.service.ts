import type {
  DocumentReference,
  Firestore,
  Transaction,
  QueryDocumentSnapshot,
} from 'firebase-admin/firestore';
import { getCollectionName } from '../firebase.js';
import type { PlanDayDefinition } from '../schemas/plan.schema.js';
import { ConflictError, NotFoundError, ValidationError } from '../types/errors.js';
import {
  calculateProgression,
  calculateScheduledDate,
} from './lifting-schedule.js';

type Lift = PlanDayDefinition['exercises'][number];
type Row = QueryDocumentSnapshot;
const FIRESTORE_IN_LIMIT = 30;

/** Read ordered plan children alongside their parent, retaining the parent's error priority. */
export async function readPlanRows<Parent extends { id: string }, Item>(
  resource: 'Plan' | 'PlanDay',
  id: string,
  parent: Promise<Parent | null>,
  readRows: (documentId: string) => Promise<Item[]>,
  matches?: (value: Parent) => boolean
): Promise<[Parent, Item[]]> {
  const checked = parent.then((value) => {
    if (value === null || (matches && !matches(value))) {
      throw new NotFoundError(resource, id);
    }
    return value;
  });

  // A legacy relative path can resolve to a different document ID.
  if (id.includes('/')) {
    const value = await checked;
    return [value, await readRows(value.id)];
  }
  try {
    return await Promise.all([checked, readRows(id)]);
  } catch (error) {
    // A fast child query failure must not override a missing or mismatched parent.
    await checked;
    throw error;
  }
}

// A later invalid path must not mask an earlier missing exercise. For unusual
// IDs leave validation and lookup to Firestore, in the original plan order.
export function canBatchExerciseId(id: string): boolean {
  return /^[a-zA-Z0-9_-]{1,1500}$/.test(id) && !/^__.*__$/.test(id);
}

interface Session {
  blockId: string;
  durationWeeks: number;
  ref: DocumentReference;
  week: number;
  date: string;
  existing: boolean;
  sets: Row[];
}

function rewriteSets(
  tx: Transaction,
  session: Session,
  lifts: Lift[],
  previous: Map<string, Row>,
  increments: Map<string, number>,
  db: Firestore
): void {
  const remaining = new Set(session.sets);
  for (const lift of lifts) {
    const old = previous.get(lift.exercise_id);
    const existing = session.sets.filter(
      (row) => row.get('exercise_id') === lift.exercise_id
    );
    // Preserve session-specific adjustments when a template edit only renames or reorders a day.
    if (
      old &&
      session.existing &&
      ['sets', 'reps', 'weight'].every(
        (key) => old.get(key) === lift[key as keyof Lift]
      )
    ) {
      existing.forEach((row) => remaining.delete(row));
      continue;
    }
    const targets = calculateProgression(
      lift.reps,
      lift.weight,
      lift.sets,
      increments.get(lift.exercise_id) ?? 0,
      session.week,
      session.week === session.durationWeeks
    );
    for (let n = 1; n <= targets.setCount; n++) {
      const row = existing.find((item) => item.get('set_number') === n);
      const targetsData = {
        target_reps: targets.targetReps,
        target_weight: targets.targetWeight,
      };
      if (row) {
        remaining.delete(row);
        tx.update(row.ref, targetsData);
      } else {
        tx.create(db.collection(getCollectionName('workout_sets')).doc(), {
          workout_id: session.ref.id,
          exercise_id: lift.exercise_id,
          set_number: n,
          ...targetsData,
          status: 'pending',
          actual_weight: null,
          actual_reps: null,
        });
      }
    }
  }
  remaining.forEach((row) => tx.delete(row.ref));
}

async function upcomingSessions(
  db: Firestore,
  tx: Transaction,
  planId: string,
  dayId: string,
  definition: PlanDayDefinition | null,
  creating: boolean,
  today: string
): Promise<Session[]> {
  const blocks = await tx.get(
    db
      .collection(getCollectionName('mesocycles'))
      .where('plan_id', '==', planId)
  );
  const block = blocks.docs.find((row) => row.get('status') === 'active');
  if (!block) return [];
  const workouts = db.collection(getCollectionName('workouts'));
  const rows = await tx.get(workouts.where('mesocycle_id', '==', block.id));
  const byWeek = new Map(
    rows.docs
      .filter((row) => row.get('plan_day_id') === dayId)
      .map((row) => [Number(row.get('week_number')), row])
  );
  const sessions: Session[] = [];
  const durationWeeks = Number(block.get('duration_weeks') ?? 7);
  for (let week = 1; week <= durationWeeks; week++) {
    const row = byWeek.get(week);
    if (!row && !creating) continue;
    if (
      row &&
      (row.get('status') !== 'pending' ||
        String(row.get('scheduled_date')) < today)
    )
      continue;
    const date = definition && row?.get('schedule_overridden') !== true
      ? calculateScheduledDate(
          new Date(String(block.get('start_date')) + 'T00:00:00'),
          week,
          definition.day_of_week
        )
      : String(row?.get('scheduled_date'));
    if (date < today) continue;
    sessions.push({
      durationWeeks,
      blockId: block.id,
      ref: row?.ref ?? workouts.doc(),
      existing: !!row,
      week,
      date,
      sets: [],
    });
  }

  // Keep raw rows in this transaction. Malformed or logged sets must still block edits.
  const existing = new Map(sessions.filter((s) => s.existing).map((s) => [s.ref.id, s]));
  const ids = [...existing.keys()];
  for (let i = 0; i < ids.length; i += FIRESTORE_IN_LIMIT) {
    const sets = await tx.get(
      db.collection(getCollectionName('workout_sets'))
        .where('workout_id', 'in', ids.slice(i, i + FIRESTORE_IN_LIMIT))
    );
    for (const set of sets.docs) {
      if (
        set.get('status') !== 'pending' ||
        set.get('actual_reps') != null ||
        set.get('actual_weight') != null
      ) {
        throw new ConflictError('A pending session already contains logged sets');
      }
      existing.get(String(set.get('workout_id')))?.sets.push(set);
    }
  }
  return sessions;
}

export async function savePlanDay(
  db: Firestore,
  planId: string,
  dayId: string | undefined,
  definition: PlanDayDefinition | null,
  today: string
): Promise<{ id: string; workout_ids: string[] }> {
  const days = db.collection(getCollectionName('plan_days'));
  const day = dayId === undefined ? days.doc() : days.doc(dayId);
  const entries = db.collection(getCollectionName('plan_day_exercises'));
  return db.runTransaction(async (tx) => {
    if (
      !(await tx.get(db.collection(getCollectionName('plans')).doc(planId)))
        .exists
    )
      throw new NotFoundError('Plan', planId);
    const oldDay = dayId ? await tx.get(day) : undefined;
    if (oldDay && oldDay.get('plan_id') !== planId)
      throw new NotFoundError('PlanDay', day.id);
    const previousRows = await tx.get(
      entries.where('plan_day_id', '==', day.id)
    );
    const previous = new Map(
      previousRows.docs.map((row) => [String(row.get('exercise_id')), row])
    );
    const lifts = definition?.exercises ?? [];
    const increments = new Map<string, number>();
    if (lifts.length > 0) {
      const collection = db.collection(getCollectionName('exercises'));
      const batched = lifts.every((lift) => canBatchExerciseId(lift.exercise_id))
        ? await tx.getAll(...lifts.map((lift) => collection.doc(lift.exercise_id)))
        : null;
      // getAll returns snapshots in request order, including missing documents.
      for (const [index, lift] of lifts.entries()) {
        const exercise = batched?.[index] ?? await tx.get(collection.doc(lift.exercise_id));
        if (!exercise.exists) throw new NotFoundError('Exercise', lift.exercise_id);
        increments.set(exercise.id, Number(exercise.get('weight_increment')));
      }
    }
    const sessions = await upcomingSessions(
      db,
      tx,
      planId,
      day.id,
      definition,
      !dayId,
      today
    );
    if (oldDay) {
      // Older sessions might predate template snapshots. Freeze their presentation before
      // the shared day changes, including sessions in previous blocks using this plan.
      const allWorkouts = await tx.get(
        db
          .collection(getCollectionName('workouts'))
          .where('plan_day_id', '==', day.id)
      );
      const changing = new Set(sessions.map((session) => session.ref.id));
      const snapshot = {
        name: String(oldDay.get('name')),
        exercises: [...previousRows.docs]
          .sort(
            (a, b) => Number(a.get('sort_order')) - Number(b.get('sort_order'))
          )
          .map((row) => ({
            exercise_id: String(row.get('exercise_id')),
            rest_seconds: Number(row.get('rest_seconds') ?? 60),
          })),
      };
      for (const row of allWorkouts.docs) {
        if (!changing.has(row.id) && !row.get('plan_day_snapshot'))
          tx.update(row.ref, { plan_day_snapshot: snapshot });
      }
    }
    if (definition) {
      const { exercises, ...metadata } = definition;
      tx.set(day, { ...metadata, plan_id: planId });
      exercises.forEach((lift, index) =>
        tx.set(previous.get(lift.exercise_id)?.ref ?? entries.doc(), {
          ...lift,
          plan_day_id: day.id,
          sort_order: index,
        })
      );
    } else {
      tx.delete(day);
    }
    for (const row of previousRows.docs) {
      if (!increments.has(String(row.get('exercise_id')))) tx.delete(row.ref);
    }
    for (const session of sessions) {
      if (!definition) tx.delete(session.ref);
      else if (session.existing)
        tx.update(session.ref, { scheduled_date: session.date });
      else
        tx.create(session.ref, {
          mesocycle_id: session.blockId,
          plan_day_id: day.id,
          week_number: session.week,
          duration_weeks: session.durationWeeks,
          scheduled_date: session.date,
          status: 'pending',
          started_at: null,
          completed_at: null,
        });
      rewriteSets(tx, session, lifts, previous, increments, db);
    }
    return {
      id: day.id,
      workout_ids: sessions.map((session) => session.ref.id),
    };
  });
}

export async function reorderPlanDayExercises(
  db: Firestore,
  planId: string,
  dayId: string,
  exerciseIds: string[],
  today: string
): Promise<{ id: string; workout_ids: string[] }> {
  const dayRef = db.collection(getCollectionName('plan_days')).doc(dayId);
  const entryCollection = db.collection(getCollectionName('plan_day_exercises'));

  return db.runTransaction(async (tx) => {
    const plan = await tx.get(db.collection(getCollectionName('plans')).doc(planId));
    if (!plan.exists) throw new NotFoundError('Plan', planId);

    const day = await tx.get(dayRef);
    if (!day.exists || day.get('plan_id') !== planId) {
      throw new NotFoundError('PlanDay', dayId);
    }

    const entries = await tx.get(entryCollection.where('plan_day_id', '==', dayId));
    const currentRows = [...entries.docs].sort(
      (left, right) => Number(left.get('sort_order')) - Number(right.get('sort_order'))
    );
    const currentIds = currentRows.map((row) => String(row.get('exercise_id')));
    const requestedIds = new Set(exerciseIds);
    if (
      requestedIds.size !== exerciseIds.length ||
      currentIds.length !== exerciseIds.length ||
      new Set(currentIds).size !== currentIds.length ||
      currentIds.some((id) => !requestedIds.has(id))
    ) {
      throw new ValidationError(
        'Exercise order must contain every current plan-day exercise exactly once'
      );
    }

    const definition: PlanDayDefinition = {
      name: String(day.get('name')),
      day_of_week: Number(day.get('day_of_week')) as PlanDayDefinition['day_of_week'],
      sort_order: Number(day.get('sort_order')),
      exercises: exerciseIds.map((exerciseId) => {
        const row = currentRows.find((item) => item.get('exercise_id') === exerciseId);
        if (!row) {
          throw new ValidationError(
            'Exercise order must contain every current plan-day exercise exactly once'
          );
        }
        return {
          exercise_id: exerciseId,
          sets: Number(row.get('sets')),
          reps: Number(row.get('reps')),
          weight: Number(row.get('weight')),
          rest_seconds: Number(row.get('rest_seconds') ?? 60),
          min_reps: Number(row.get('min_reps') ?? 8),
          max_reps: Number(row.get('max_reps') ?? 12),
        };
      }),
    };
    const sessions = await upcomingSessions(db, tx, planId, dayId, definition, false, today);
    const result = { id: dayId, workout_ids: sessions.map((session) => session.ref.id) };
    if (currentIds.every((id, index) => id === exerciseIds[index])) return result;

    const workouts = await tx.get(
      db.collection(getCollectionName('workouts')).where('plan_day_id', '==', dayId)
    );
    const changing = new Set(result.workout_ids);
    const snapshot = {
      name: String(day.get('name')),
      exercises: currentRows.map((row) => ({
        exercise_id: String(row.get('exercise_id')),
        rest_seconds: Number(row.get('rest_seconds') ?? 60),
      })),
    };
    for (const workout of workouts.docs) {
      if (!changing.has(workout.id) && !workout.get('plan_day_snapshot')) {
        tx.update(workout.ref, { plan_day_snapshot: snapshot });
      }
    }

    const rowsByExerciseId = new Map(
      currentRows.map((row) => [String(row.get('exercise_id')), row])
    );
    exerciseIds.forEach((exerciseId, sortOrder) => {
      const row = rowsByExerciseId.get(exerciseId);
      if (row) tx.update(row.ref, { sort_order: sortOrder });
    });

    return result;
  });
}
