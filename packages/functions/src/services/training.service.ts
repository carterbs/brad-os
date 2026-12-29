import { createHash } from 'node:crypto';
import type {
  HistoryInput,
  TrainingPlan,
  Session,
  TrainingEntry,
  TrainingHistory,
  Kind,
} from '../types/training.js';
import type { VacationSnapshot } from '../types/vacation.js';
import {
  offsetCalendarDay,
  planningDateInZone,
  trainingPauseForDate,
  vacationPlanningTimeZone,
} from './vacation.service.js';

export const trainingZone = vacationPlanningTimeZone();
const localDay = new Intl.DateTimeFormat('sv-SE', { timeZone: trainingZone });
const hour = new Intl.DateTimeFormat('en-GB', {
  hour: '2-digit',
  hourCycle: 'h23',
  timeZone: trainingZone,
});

export function dayAt(instant: Date, timeZone: string = trainingZone): string {
  return timeZone === trainingZone
    ? localDay.format(instant)
    : new Intl.DateTimeFormat('sv-SE', { timeZone }).format(instant);
}
export function offsetDay(day: string, by: number): string {
  return offsetCalendarDay(day, by);
}
export function deadline(now: Date, timeZone: string = trainingZone): string {
  const localHour = timeZone === trainingZone
    ? Number(hour.format(now))
    : Number(
        new Intl.DateTimeFormat('en-GB', {
          hour: '2-digit',
          hourCycle: 'h23',
          timeZone,
        }).format(now)
      );
  return offsetDay(planningDateInZone(now, timeZone), localHour >= 6 ? -2 : -3);
}
function normalized(title: string): string {
  return title
    .toLowerCase()
    .replace(/^(zwift|trainerroad|garmin|wahoo)\s*[-:–]\s*/u, '')
    .replace(/[^\p{L}\p{N}]/gu, '');
}
function eligible(p: TrainingPlan, r: Session): boolean {
  return r.date === p.date || r.date === offsetDay(p.date, 1);
}
function rank(p: TrainingPlan, r: Session): number {
  if (p.confirmedId === r.id) return 0;
  const title = normalized(p.name);
  const sameName =
    title.length > 0 && title !== 'plannedride' && title === normalized(r.name);
  const close =
    p.minutes !== undefined &&
    r.minutes !== undefined &&
    p.minutes > 0 &&
    Math.abs(p.minutes - r.minutes) <= p.minutes * 0.15;
  return (sameName ? 2 : close ? 4 : 10) + Number(p.date !== r.date);
}

// A pair must be the unique best remaining match in both directions.
export function matchRides(
  plans: TrainingPlan[],
  rides: Session[],
  vacation?: VacationSnapshot | null,
  vacationActivations?: Record<string, string>
): Map<string, Session> {
  const matches = new Map<string, Session>();
  const used = new Set<string>();
  const byDay = new Map<string, Session[]>();
  const byId = new Map<string, Session>();
  for (const ride of rides) {
    if (ride.kind !== 'ride') continue;
    byId.set(ride.id, ride);
    const sameDay = byDay.get(ride.date) ?? [];
    sameDay.push(ride);
    byDay.set(ride.date, sameDay);
  }
  const sortedPlans = [...plans].sort((left, right) => left.id.localeCompare(right.id));
  for (const plan of sortedPlans) {
    if (plan.confirmedId === undefined) continue;
    const ride = byId.get(plan.confirmedId);
    if (ride !== undefined && !used.has(ride.id)) {
      matches.set(plan.id, ride);
      used.add(ride.id);
    }
  }
  const activationMsByPlan = new Map<string, number>();
  const candidatePlans: TrainingPlan[] = [];
  for (const plan of sortedPlans) {
    if (plan.kind !== 'ride' || matches.has(plan.id)) continue;
    const pause = trainingPauseForDate(vacation, plan.date);
    if (pause === null) {
      candidatePlans.push(plan);
      continue;
    }
    const activationMs = Date.parse(
      vacationActivations?.[pause.windowId] ?? pause.activatedAt
    );
    if (!Number.isFinite(activationMs)) continue;
    const startedMs =
      plan.startedAt === undefined ? Number.NaN : Date.parse(plan.startedAt);
    if (Number.isFinite(startedMs) && startedMs >= activationMs) continue;
    activationMsByPlan.set(plan.id, activationMs);
    candidatePlans.push(plan);
  }
  const candidates = candidatePlans.flatMap((p) => {
    const activationMs = activationMsByPlan.get(p.id) ?? Number.NaN;
    const startedMs =
      p.startedAt === undefined ? Number.NaN : Date.parse(p.startedAt);
    return [...(byDay.get(p.date) ?? []), ...(byDay.get(offsetDay(p.date, 1)) ?? [])]
      .filter((ride) => {
        if (used.has(ride.id)) return false;
        if (!Number.isFinite(activationMs)) return true;
        if (Number.isFinite(startedMs)) return true;
        const timeMs = ride.time === undefined ? Number.NaN : Date.parse(ride.time);
        return Number.isFinite(timeMs) && timeMs < activationMs;
      })
      .map((r) => ({ p, r, score: rank(p, r) }));
  });
  for (const score of [0, 2, 3, 4, 5]) {
    const open = candidates.filter(
      (c) => !matches.has(c.p.id) && !used.has(c.r.id) && c.score <= score
    );
    for (const c of open) {
      if (open.some((o) => o !== c && (o.p.id === c.p.id || o.r.id === c.r.id)))
        continue;
      matches.set(c.p.id, c.r);
      used.add(c.r.id);
    }
  }
  return matches;
}

function project(input: HistoryInput): TrainingEntry[] {
  const { today, closedThrough, verifiedThrough, plans } = input;
  const sessions = new Map(input.sessions.map((item) => [item.id, item]));
  const matches = matchRides(
    plans,
    Array.from(sessions.values()),
    input.vacation,
    input.vacationActivations
  );
  const entries: TrainingEntry[] = [];
  for (const p of plans) {
    const { startedAt: planStartedAt, ...plan } = p;
    const r = p.kind === 'ride' ? matches.get(p.id) : sessions.get(p.id);
    const link = { planId: p.id, scheduledDate: p.date };
    const pauseCandidate = trainingPauseForDate(input.vacation, p.date);
    const pause =
      pauseCandidate === null
        ? null
        : {
            ...pauseCandidate,
            ...(input.vacationActivations?.[pauseCandidate.windowId] === undefined
              ? {}
              : { activatedAt: input.vacationActivations[pauseCandidate.windowId] }),
          };
    const activatedMs = pause === null ? Number.NaN : Date.parse(pause.activatedAt);
    const startedMs = planStartedAt === undefined ? Number.NaN : Date.parse(planStartedAt);
    const completedMs = r?.time === undefined ? Number.NaN : Date.parse(r.time);
    const preActivation =
      (Number.isFinite(startedMs) && startedMs < activatedMs) ||
      (!Number.isFinite(startedMs) && Number.isFinite(completedMs) && completedMs < activatedMs);
    const paused = pause !== null && p.skipped !== true && !preActivation;
    if (paused) {
      if (r !== undefined && eligible(p, r)) {
        sessions.delete(r.id);
        entries.push({
          ...r,
          ...link,
          status: 'completed',
          adherence: 'excluded',
          credit: 1,
          reason: 'Voluntary session during vacation',
        });
      }
      entries.push({
        ...plan,
        ...link,
        id: 'plan-' + p.id,
        credit: 0,
        status: 'paused',
        adherence: 'excluded',
        reason: 'Paused for vacation',
        vacationPause: pause,
      });
      continue;
    }
    if (r !== undefined && eligible(p, r)) {
      sessions.delete(r.id);
      entries.push({
        ...r,
        ...link,
        credit: 1,
        status: 'completed',
        adherence: 'completed',
        reason: r.date === p.date ? 'Scheduled' : 'Completed the following day',
      });
      if (r.date !== p.date) {
        entries.push({
          ...plan,
          ...link,
          id: 'plan-' + p.id,
          credit: 0,
          status: 'fulfilled',
          adherence: 'excluded',
          reason: 'Completed ' + r.date,
        });
      }
      continue;
    }
    const expired = p.date <= closedThrough;
    const waiting = p.kind === 'ride' && p.date > verifiedThrough;
    const missed = p.skipped === true || (expired && !waiting);
    const pending = !missed && p.date < today;
    entries.push({
      ...plan,
      ...link,
      id: 'plan-' + p.id,
      credit: 0,
      status: missed ? 'missed' : pending ? 'pending' : 'planned',
      adherence: missed ? 'missed' : 'excluded',
      reason: missed
        ? 'Missed'
        : expired
          ? 'Sync delayed'
          : pending
            ? 'Awaiting completion'
            : 'Planned',
    });
  }
  for (const r of sessions.values()) {
    const training = r.kind === 'ride' || r.kind === 'lift';
    entries.push({
      ...r,
      status: 'completed',
      adherence: 'excluded',
      credit: training ? 1 : 0,
      reason: training ? 'Extra session' : 'Calendar only',
    });
  }
  return entries;
}

export function calculateTraining(input: HistoryInput): TrainingHistory {
  const entries = project(input);
  const { today, verifiedThrough } = input;
  const start = offsetDay(today, -27);
  let current = 0,
    best = 0,
    completed = 0,
    resolved = 0,
    pending = 0,
    paused = 0,
    todayCredit = 0;
  let blocked = false;
  const order = (a: TrainingEntry): string =>
    a.status === 'paused' || (a.status === 'completed' && a.adherence === 'excluded')
      ? a.date
      : a.scheduledDate ?? a.date;
  entries.sort(
    (a, b) =>
      order(a).localeCompare(order(b)) ||
      (a.time ?? 'Z').localeCompare(b.time ?? 'Z') ||
      a.id.localeCompare(b.id)
  );
  for (const e of entries) {
    const day = order(e);
    if (day > today) continue;
    if (e.date === today) todayCredit += e.credit;
    if (day >= start && e.adherence !== 'excluded') {
      resolved++;
      if (e.adherence === 'completed') completed++;
    }
    if (e.status === 'missed') {
      current = 0;
      blocked = false;
    } else if (e.status === 'paused') {
      paused++;
    } else if (e.status === 'pending') {
      pending++;
      blocked = true;
    } else if (!blocked) {
      current += e.credit;
      best = Math.max(best, current);
    }
  }
  const coverageStart =
    entries.find((e) => e.scheduledDate !== undefined)?.scheduledDate ?? null;
  entries.sort(
    (a, b) =>
      a.date.localeCompare(b.date) ||
      (a.time ?? 'Z').localeCompare(b.time ?? 'Z') ||
      a.id.localeCompare(b.id)
  );
  const revision = createHash('sha256')
    .update(JSON.stringify([today, verifiedThrough, entries]))
    .digest('hex');
  return {
    entries,
    summary: {
      today,
      current,
      best,
      completed,
      resolved,
      pending,
      paused,
      todayCredit,
      percent: resolved === 0 ? null : Math.round((completed * 100) / resolved),
      coverageStart,
      timeZone: input.timeZone ?? trainingZone,
      verifiedThrough: verifiedThrough || null,
      revision,
      delayed: entries.some((e) => e.reason === 'Sync delayed'),
    },
  };
}

export function totals(
  entries: TrainingEntry[],
  byWeek: boolean
): Record<string, Record<Kind, number>> {
  const result: Record<string, Record<Kind, number>> = {};
  for (const e of entries) {
    if (e.status !== 'completed') continue;
    const key = byWeek
      ? offsetDay(e.date, -((new Date(e.date).getUTCDay() + 6) % 7))
      : e.date.slice(0, 7);
    const count = (result[key] ??= {
      lift: 0,
      ride: 0,
      stretch: 0,
      meditation: 0,
    });
    count[e.kind]++;
  }
  return result;
}
