import { getFirestoreDb, type Firestore } from '../firebase.js';
import {
  MesocycleRepository,
  WorkoutRepository,
  StretchSessionRepository,
  PlanDayRepository,
  MeditationSessionRepository,
  CyclingActivityRepository,
} from '../repositories/index.js';
import { IntervalsCalendarRepository } from '../repositories/intervals-calendar.repository.js';
import { TrainingRepository } from '../repositories/training.repository.js';
import type {
  IntervalsPlannedRide,
  IntervalsCalendarCache,
  IntervalsCalendarState,
} from '../types/intervals-calendar.js';
import type {
  TrainingPlan,
  Session,
  TrainingHistory,
} from '../types/training.js';
import {
  calculateTraining,
  dayAt,
  deadline,
  offsetDay,
  matchRides,
} from './training.service.js';
import {
  planningDateInZone,
  readVacationProjectionContext,
} from './vacation.service.js';

const owner = 'default-user';
async function rideData(
  db: Firestore,
  user: string,
  zone: string | Promise<string>,
  calendar?: Promise<IntervalsCalendarState>
): Promise<{ plans: TrainingPlan[]; sessions: Session[] }> {
  const [history, stored, rides, timeZone] = await Promise.all([
    new TrainingRepository(db).history(user),
    calendar ?? new IntervalsCalendarRepository(db).read(user),
    new CyclingActivityRepository(db).findAllByUser(user),
    zone,
  ]);
  const byId = new Map(
    [...(stored.cache?.events ?? []), ...history].map((event) => [
      event.providerId,
      event,
    ])
  );
  const external = new Map<string, string>();
  // Legacy imports can have several document IDs for one Strava activity.
  // Prefer the same representative even if Firestore returns ties in another order.
  const aliases = new Map<string, string>();
  const byStravaId = new Map<number, string>();
  const sessions: Session[] = [];
  for (const r of rides.sort((a, b) => a.id.localeCompare(b.id))) {
    if (r.durationMinutes <= 0) continue;
    const previous =
      r.stravaId === undefined ? undefined : byStravaId.get(r.stravaId);
    const id = previous ?? 'ride-' + r.id;
    aliases.set(r.id, id);
    if (r.stravaId !== undefined) {
      byStravaId.set(r.stravaId, id);
      external.set(String(r.stravaId), id);
    }
    const intervals = r.sourceIdentities?.['intervals'];
    if (intervals !== undefined) external.set(intervals, id);
    if (previous !== undefined) continue;
    sessions.push({
      id,
      kind: 'ride',
      name: r.name ?? 'Ride',
      date: dayAt(new Date(r.date), timeZone),
      time: r.date,
      minutes: r.durationMinutes,
    });
  }
  const plans = Array.from(byId.values(), (p): TrainingPlan => {
    const confirmation = stored.confirmations[p.providerId];
    const confirmedId =
      confirmation?.eventDate === p.date
        ? aliases.get(confirmation.activityId)
        : external.get(p.pairedActivityId ?? '');
    return {
      id: p.providerId,
      kind: 'ride',
      name: p.title,
      date: p.date,
      minutes: p.durationMinutes,
      confirmedId,
    };
  });
  return { plans, sessions };
}

export async function archiveCalendar(
  user: string,
  cache: IntervalsCalendarCache
): Promise<void> {
  await new TrainingRepository(getFirestoreDb()).archive(
    user,
    cache,
    dayAt(new Date(cache.fetchedAt))
  );
}

export async function autoLink(
  user: string,
  events: IntervalsPlannedRide[]
): Promise<IntervalsPlannedRide[]> {
  const now = new Date();
  const db = getFirestoreDb();
  const vacation = await readVacationProjectionContext({ db, userId: user, now });
  const timeZone = vacation.snapshot.planningTimeZone;
  if (!events.some((e) => e.date <= dayAt(now, timeZone))) return events;
  const { plans, sessions } = await rideData(db, user, timeZone);
  const matches = matchRides(
    plans,
    sessions,
    vacation.snapshot,
    vacation.activatedAtByWindow
  );
  return events.map((event) => {
    const activity = matches.get(event.providerId);
    return activity === undefined
      ? event
      : { ...event, confirmedActivityId: activity.id.slice(5) };
  });
}

async function recovery(
  db: Firestore,
  range: { from: string; to: string },
  zone: Promise<string>
): Promise<Session[]> {
  const bounds = [offsetDay(range.from, -1), offsetDay(range.to, 1)] as const;
  const [stretches, meditations, timeZone] = await Promise.all([
    new StretchSessionRepository(db).findInDateRange(...bounds),
    new MeditationSessionRepository(db).findInDateRange(...bounds),
    zone,
  ]);
  return [
    ...stretches.map(
      (x): Session => ({
        id: 'stretch-' + x.id,
        kind: 'stretch',
        name: 'Stretching',
        time: x.completedAt,
        date: dayAt(new Date(x.completedAt), timeZone),
        minutes: Math.round(x.totalDurationSeconds / 60),
      })
    ),
    ...meditations.map(
      (x): Session => ({
        id: 'meditation-' + x.id,
        kind: 'meditation',
        name: 'Meditation',
        time: x.completedAt,
        date: dayAt(new Date(x.completedAt), timeZone),
        minutes: Math.round(x.actualDurationSeconds / 60),
      })
    ),
  ];
}

export async function readTraining(range?: {
  from: string;
  to: string;
}): Promise<TrainingHistory> {
  const db = getFirestoreDb();
  const now = new Date();
  // The policy determines local dates, but none of the Firestore queries depend on it.
  const policy = readVacationProjectionContext({ db, userId: owner, now });
  const zone = policy.then(({ snapshot }) => snapshot.planningTimeZone);
  const integrations = new TrainingRepository(db).historyIntegrations(owner);
  const [vacation, workouts, cycles, days, { plans, sessions }, { verifiedThrough }, other] =
    await Promise.all([
      policy,
      new WorkoutRepository(db).findAll(),
      new MesocycleRepository(db).findByStatus('cancelled'),
      new PlanDayRepository(db).findAll(),
      rideData(db, owner, zone, integrations.then(({ calendar }) => calendar)),
      integrations,
      range ? recovery(db, range, zone) : [],
    ]).catch(async (error: unknown) => {
      // A policy failure still takes precedence over any history read failure.
      await policy;
      throw error;
    });
  const timeZone = vacation.snapshot.planningTimeZone;
  const names = new Map(days.map((d) => [d.id, d.name]));
  const cancelled = new Map(
    cycles.map((c) => [c.id, dayAt(new Date(c.updated_at), timeZone)])
  );
  for (const w of workouts) {
    const stop = cancelled.get(w.mesocycle_id);
    if (stop && stop <= w.scheduled_date && w.status !== 'completed') continue;
    const plan: TrainingPlan = {
      id: 'lift-' + w.id,
      kind: 'lift',
      name: w.plan_day_snapshot?.name ?? names.get(w.plan_day_id) ?? 'Lift',
      date: w.scheduled_date.slice(0, 10),
      skipped: w.status === 'skipped',
      ...(w.started_at === null ? {} : { startedAt: w.started_at }),
    };
    plans.push(plan);
    if (w.status !== 'completed') continue;
    const time = w.completed_at;
    const minutes =
      time && w.started_at
        ? Math.round((Date.parse(time) - Date.parse(w.started_at)) / 60000)
        : undefined;
    sessions.push({
      id: plan.id,
      kind: 'lift',
      name: plan.name,
      time: time ?? undefined,
      minutes,
      date: time ? dayAt(new Date(time), timeZone) : plan.date,
    });
  }
  const history = calculateTraining({
    plans,
    sessions,
    today: planningDateInZone(now, timeZone),
    closedThrough: deadline(now, timeZone),
    verifiedThrough,
    vacation: vacation.snapshot,
    vacationActivations: vacation.activatedAtByWindow,
    timeZone,
  });
  for (const item of other)
    history.entries.push({
      ...item,
      status: 'completed',
      adherence: 'excluded',
      credit: 0,
      reason: 'Calendar only',
    });
  history.entries.sort(
    (a, b) =>
      a.date.localeCompare(b.date) ||
      (a.time ?? 'Z').localeCompare(b.time ?? 'Z')
  );
  return history;
}
