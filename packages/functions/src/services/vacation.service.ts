import { randomUUID } from 'node:crypto';
import type { Firestore, Transaction } from 'firebase-admin/firestore';
import { getFirestoreDb } from '../firebase.js';
import { IntervalsCalendarRepository } from '../repositories/intervals-calendar.repository.js';
import { TrainingRepository } from '../repositories/training.repository.js';
import {
  DEFAULT_VACATION_USER_ID as DEFAULT_USER_ID,
  VacationRepository,
} from '../repositories/vacation.repository.js';
import { WorkoutRepository } from '../repositories/workout.repository.js';
import type {
  VacationAuditRecord,
  VacationChangeCommand,
  VacationChangePlan,
  VacationMealsPreview,
  VacationMutationCommand,
  VacationPause,
  VacationPhase,
  VacationPlanContext,
  VacationPolicyRecord,
  VacationPolicyStore,
  VacationPolicyWindow,
  VacationPreview,
  VacationPreviewSources,
  VacationProjectionContext,
  VacationRideCoverage,
  VacationScope,
  VacationServiceOptions,
  VacationSnapshot,
  VacationTrainingPause,
  VacationWeekMask,
  VacationWindow,
} from '../shared.js';
import type { Workout } from '../types/database.js';
import { ConflictError, NotFoundError, ValidationError } from '../types/errors.js';
import type { IntervalsCalendarCache, IntervalsPlannedRide } from '../types/intervals-calendar.js';

export const DEFAULT_VACATION_TIME_ZONE = 'America/New_York';
export const DEFAULT_VACATION_USER_ID = DEFAULT_USER_ID;

const datePattern = /^\d{4}-\d{2}-\d{2}$/u;
const scopeOrder: readonly VacationScope[] = ['training', 'meals'];
const unchangedItems = [
  'Stored meal plans',
  'Progression targets',
  'Actual records and imports',
  'Existing streak credits',
  'Intervals.icu calendar',
];

export function vacationPlanningTimeZone(): string {
  const configured = process.env['TRAINING_TIME_ZONE']?.trim();
  return configured === undefined || configured === '' ? DEFAULT_VACATION_TIME_ZONE : configured;
}

export function isValidVacationDate(value: string): boolean {
  if (!datePattern.test(value)) return false;
  const parsed = new Date(`${value}T00:00:00.000Z`);
  return Number.isFinite(parsed.getTime()) && parsed.toISOString().slice(0, 10) === value;
}

function validTimeZone(value: string): boolean {
  try {
    planningFormatter(value).format(0);
    return true;
  } catch {
    return false;
  }
}

export function offsetCalendarDay(day: string, by: number): string {
  const [year, month, date] = day.split('-').map(Number);
  if (year === undefined || month === undefined || date === undefined) {
    throw new ValidationError('Vacation dates must use valid YYYY-MM-DD calendar dates');
  }
  return new Date(Date.UTC(year, month - 1, date + by)).toISOString().slice(0, 10);
}

function dateAsUtc(day: string): number {
  const [year, month, date] = day.split('-').map(Number);
  if (year === undefined || month === undefined || date === undefined) return Number.NaN;
  return Date.UTC(year, month - 1, date);
}

export function inclusiveCalendarDays(startDate: string, lastAwayDate: string): number {
  if (startDate > lastAwayDate) return 0;
  let days = 0;
  for (let day = startDate; day <= lastAwayDate; day = offsetCalendarDay(day, 1)) {
    days += 1;
  }
  return days;
}

interface ZonedParts {
  year: number;
  month: number;
  day: number;
  hour: number;
  minute: number;
  second: number;
}

// Reuse only the formatter. Every instant still gets its own local parts and DST offset.
const MAX_PLANNING_FORMATTERS = 8;
const planningFormatters = new Map<string, Intl.DateTimeFormat>();

function planningFormatter(timeZone: string): Intl.DateTimeFormat {
  const existing = planningFormatters.get(timeZone);
  if (existing !== undefined) return existing;

  const formatter = new Intl.DateTimeFormat('en-CA', {
    timeZone,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    second: '2-digit',
    hourCycle: 'h23',
  });
  if (planningFormatters.size >= MAX_PLANNING_FORMATTERS) {
    const oldest = planningFormatters.keys().next().value;
    if (oldest !== undefined) planningFormatters.delete(oldest);
  }
  planningFormatters.set(timeZone, formatter);
  return formatter;
}

function zonedParts(instant: Date, timeZone: string): ZonedParts {
  const formatter = planningFormatter(timeZone);
  const values = new Map(
    formatter
      .formatToParts(instant)
      .filter((part) => part.type !== 'literal')
      .map((part) => [part.type, Number(part.value)])
  );
  return {
    year: values.get('year') ?? 0,
    month: values.get('month') ?? 0,
    day: values.get('day') ?? 0,
    hour: values.get('hour') ?? 0,
    minute: values.get('minute') ?? 0,
    second: values.get('second') ?? 0,
  };
}

export function planningDateInZone(instant: Date, timeZone: string): string {
  const parts = zonedParts(instant, timeZone);
  return `${String(parts.year).padStart(4, '0')}-${String(parts.month).padStart(2, '0')}-${String(parts.day).padStart(2, '0')}`;
}

export function startOfPlanningDay(day: string, timeZone: string): Date {
  if (!isValidVacationDate(day)) {
    throw new ValidationError('Vacation dates must use valid YYYY-MM-DD calendar dates');
  }
  if (!validTimeZone(timeZone)) {
    throw new ValidationError('Vacation planning time zone is invalid');
  }
  const target = dateAsUtc(day);
  let guess = target;
  for (let attempt = 0; attempt < 4; attempt += 1) {
    const parts = zonedParts(new Date(guess), timeZone);
    const observed = Date.UTC(
      parts.year,
      parts.month - 1,
      parts.day,
      parts.hour,
      parts.minute,
      parts.second
    );
    const next = target - (observed - guess);
    if (next === guess) return new Date(next);
    guess = next;
  }
  return new Date(guess);
}

function normalizeWindow(window: VacationWindow): VacationWindow {
  return {
    id: window.id,
    startDate: window.startDate,
    lastAwayDate: window.lastAwayDate,
    scopes: mergeScopes(window.scopes),
  };
}

function mergeScopes(scopes: readonly VacationScope[]): VacationScope[] {
  if (scopes.length === 0) {
    throw new ValidationError('At least one vacation scope is required');
  }
  if (scopes.some((scope) => !scopeOrder.includes(scope))) {
    throw new ValidationError('Vacation scopes must be training and/or meals');
  }
  if (new Set(scopes).size !== scopes.length) {
    throw new ValidationError('Vacation scopes must not contain duplicates');
  }
  return scopeOrder.filter((scope) => scopes.includes(scope));
}

function sortWindows(windows: readonly VacationWindow[]): VacationWindow[] {
  return [...windows].sort(
    (left, right) => left.startDate.localeCompare(right.startDate) || left.id.localeCompare(right.id)
  );
}

function windowsOverlap(left: VacationWindow, right: VacationWindow): boolean {
  return left.startDate <= right.lastAwayDate && right.startDate <= left.lastAwayDate;
}

function assertNoOverlaps(windows: readonly VacationWindow[]): void {
  const sorted = sortWindows(windows);
  for (let index = 1; index < sorted.length; index += 1) {
    const previous = sorted[index - 1];
    const current = sorted[index];
    if (previous !== undefined && current !== undefined && windowsOverlap(previous, current)) {
      throw new ValidationError(
        'Vacation window overlaps an existing vacation; edit the existing window instead.'
      );
    }
  }
}

function assertDateRange(startDate: string, lastAwayDate: string, allowPastStart: boolean, planningDate: string): void {
  if (!isValidVacationDate(startDate) || !isValidVacationDate(lastAwayDate)) {
    throw new ValidationError('Vacation dates must use valid YYYY-MM-DD calendar dates');
  }
  if (startDate > lastAwayDate) {
    throw new ValidationError('Vacation dates must be ordered with startDate on or before lastAwayDate');
  }
  if (!allowPastStart && startDate < planningDate) {
    throw new ValidationError('Vacation cannot start before the planning date');
  }
}

function uniqueWindowId(windows: readonly VacationWindow[], factory: () => string): string {
  const existing = new Set(windows.map((item) => item.id));
  for (let attempt = 0; attempt < 5; attempt += 1) {
    const candidate = factory();
    if (candidate.length > 0 && !existing.has(candidate)) return candidate;
  }
  return `${factory()}-${windows.length + 1}`;
}

function replaceWindow(
  windows: readonly VacationWindow[],
  targetId: string,
  replacements: readonly VacationWindow[]
): VacationWindow[] {
  return sortWindows([
    ...windows.filter((item) => item.id !== targetId),
    ...replacements,
  ]);
}

function planCreate(
  windows: readonly VacationWindow[],
  command: VacationChangeCommand,
  context: VacationPlanContext
): VacationChangePlan {
  if (command.startDate === undefined || command.lastAwayDate === undefined || command.scopes === undefined) {
    throw new ValidationError('Create requires startDate, lastAwayDate, and scopes');
  }
  const effectiveDate = command.effectiveDate ?? context.planningDate;
  if (!isValidVacationDate(effectiveDate) || effectiveDate < context.planningDate) {
    throw new ValidationError('Vacation changes cannot apply before the planning date');
  }
  assertDateRange(command.startDate, command.lastAwayDate, false, context.planningDate);
  const scopes = mergeScopes(command.scopes);
  const id = uniqueWindowId(windows, context.newWindowId ?? randomUUID);
  const next: VacationWindow = {
    id,
    startDate: command.startDate,
    lastAwayDate: command.lastAwayDate,
    scopes,
  };
  const windowsAfter = sortWindows([...windows, next]);
  assertNoOverlaps(windowsAfter);
  return {
    windowsBefore: sortWindows(windows),
    windowsAfter,
    targetWindow: next,
    effectiveDate,
  };
}

function planUpdate(
  windows: readonly VacationWindow[],
  target: VacationWindow,
  command: VacationChangeCommand,
  context: VacationPlanContext
): VacationChangePlan {
  const nextStart = command.startDate ?? target.startDate;
  const nextLast = command.lastAwayDate ?? target.lastAwayDate;
  const nextScopes = command.scopes === undefined
    ? target.scopes
    : mergeScopes(command.scopes);
  const active = target.startDate <= context.planningDate;
  if (active && nextStart !== target.startDate) {
    throw new ValidationError('Active vacation start date cannot be changed; prior away dates are preserved');
  }
  assertDateRange(nextStart, nextLast, active, context.planningDate);
  const effectiveDate = command.effectiveDate ?? (active ? offsetCalendarDay(context.planningDate, 1) : context.planningDate);
  if (!isValidVacationDate(effectiveDate) || effectiveDate < context.planningDate) {
    throw new ValidationError('Vacation changes cannot apply before the planning date');
  }
  if (effectiveDate > offsetCalendarDay(target.lastAwayDate, 1)) {
    throw new ValidationError('Vacation changes cannot apply after the existing window ends');
  }

  if (effectiveDate <= target.startDate) {
    const replacement: VacationWindow = {
      id: target.id,
      startDate: nextStart,
      lastAwayDate: nextLast,
      scopes: nextScopes,
    };
    const windowsAfter = replaceWindow(windows, target.id, [replacement]);
    assertNoOverlaps(windowsAfter);
    return {
      windowsBefore: sortWindows(windows),
      windowsAfter,
      targetWindow: replacement,
      effectiveDate,
    };
  }

  const prefixLast = offsetCalendarDay(effectiveDate, -1) < target.lastAwayDate
    ? offsetCalendarDay(effectiveDate, -1)
    : target.lastAwayDate;
  const prefix: VacationWindow = {
    id: target.id,
    startDate: target.startDate,
    lastAwayDate: prefixLast,
    scopes: target.scopes,
  };
  const futureStart = nextStart > effectiveDate ? nextStart : effectiveDate;
  const futureExists = futureStart <= nextLast;
  const scopesEqual =
    prefix.scopes.length === nextScopes.length &&
    prefix.scopes.every((scope, index) => scope === nextScopes[index]);
  const futureId = uniqueWindowId(windows, context.newWindowId ?? randomUUID);
  const future: VacationWindow | null = futureExists
    ? {
        id: prefix.scopes.length > 0 && scopesEqual && offsetCalendarDay(prefix.lastAwayDate, 1) === futureStart
          ? target.id
          : futureId,
        startDate: futureStart,
        lastAwayDate: nextLast,
        scopes: nextScopes,
      }
    : null;

  const replacements: VacationWindow[] = [];
  if (future !== null && future.id === target.id) {
    replacements.push({
      id: target.id,
      startDate: prefix.startDate,
      lastAwayDate: future.lastAwayDate,
      scopes: nextScopes,
    });
  } else {
    replacements.push(prefix);
    if (future !== null) replacements.push(future);
  }
  const windowsAfter = replaceWindow(windows, target.id, replacements);
  assertNoOverlaps(windowsAfter);
  const finalTarget = future !== null && future.id !== target.id
    ? future
    : replacements[0] ?? null;
  return {
    windowsBefore: sortWindows(windows),
    windowsAfter,
    targetWindow: finalTarget,
    effectiveDate,
  };
}

function planCancel(
  windows: readonly VacationWindow[],
  target: VacationWindow,
  command: VacationChangeCommand,
  context: VacationPlanContext
): VacationChangePlan {
  const active = target.startDate <= context.planningDate;
  const effectiveDate = command.effectiveDate ?? (active ? offsetCalendarDay(context.planningDate, 1) : context.planningDate);
  if (!isValidVacationDate(effectiveDate) || effectiveDate < context.planningDate) {
    throw new ValidationError('Vacation changes cannot apply before the planning date');
  }
  if (effectiveDate <= target.startDate) {
    return {
      windowsBefore: sortWindows(windows),
      windowsAfter: sortWindows(windows.filter((item) => item.id !== target.id)),
      targetWindow: null,
      effectiveDate,
    };
  }
  const prefixLast = offsetCalendarDay(effectiveDate, -1) < target.lastAwayDate
    ? offsetCalendarDay(effectiveDate, -1)
    : target.lastAwayDate;
  if (prefixLast < target.startDate) {
    return {
      windowsBefore: sortWindows(windows),
      windowsAfter: sortWindows(windows.filter((item) => item.id !== target.id)),
      targetWindow: null,
      effectiveDate,
    };
  }
  const prefix: VacationWindow = {
    id: target.id,
    startDate: target.startDate,
    lastAwayDate: prefixLast,
    scopes: target.scopes,
  };
  const windowsAfter = replaceWindow(windows, target.id, [prefix]);
  assertNoOverlaps(windowsAfter);
  return {
    windowsBefore: sortWindows(windows),
    windowsAfter,
    targetWindow: prefix,
    effectiveDate,
  };
}

export function planVacationChange(
  windows: readonly VacationWindow[],
  command: VacationChangeCommand,
  context: VacationPlanContext
): VacationChangePlan {
  if (!isValidVacationDate(context.planningDate)) {
    throw new ValidationError('Vacation dates must use valid YYYY-MM-DD calendar dates');
  }
  if (!validTimeZone(context.planningTimeZone)) {
    throw new ValidationError('Vacation planning time zone is invalid');
  }
  const normalized = sortWindows(windows.map((item) => normalizeWindow(item)));
  if (command.action === 'create') return planCreate(normalized, command, context);
  if (command.windowId === undefined) {
    throw new ValidationError('windowId is required to update or cancel a vacation');
  }
  const target = normalized.find((item) => item.id === command.windowId);
  if (target === undefined) throw new NotFoundError('Vacation window', command.windowId);
  if (target.lastAwayDate < context.planningDate) {
    throw new ValidationError('Historic vacation windows cannot be changed');
  }
  if (command.action === 'cancel') return planCancel(normalized, target, command, context);
  return planUpdate(normalized, target, command, context);
}

export function vacationPauseForDate(
  snapshot: VacationSnapshot | null | undefined,
  date: string,
  scope: VacationScope
): VacationPause | null {
  if (snapshot === null || snapshot === undefined || !isValidVacationDate(date)) return null;
  const window = snapshot.windows.find(
    (item) => item.startDate <= date && date <= item.lastAwayDate && item.scopes.includes(scope)
  );
  if (window === undefined) return null;
  return {
    windowId: window.id,
    revision: snapshot.revision,
    scope,
    startDate: window.startDate,
    lastAwayDate: window.lastAwayDate,
    activatedAt: startOfPlanningDay(window.startDate, snapshot.planningTimeZone).toISOString(),
  };
}

export function isPaused(
  snapshot: VacationSnapshot | null | undefined,
  date: string,
  scope: VacationScope
): boolean {
  return vacationPauseForDate(snapshot, date, scope) !== null;
}

export function trainingPauseForDate(
  snapshot: VacationSnapshot | null | undefined,
  date: string
): VacationTrainingPause | null {
  const pause = vacationPauseForDate(snapshot, date, 'training');
  return pause === null ? null : { ...pause, scope: 'training' };
}

export function trainingEligibility(
  snapshot: VacationSnapshot | null | undefined,
  date: string
): { eligible: boolean; pause: VacationTrainingPause | null } {
  const pause = trainingPauseForDate(snapshot, date);
  return { eligible: pause === null, pause };
}

export function vacationPhase(snapshot: VacationSnapshot, date: string): VacationPhase {
  if (snapshot.windows.length === 0) return 'off';
  if (snapshot.windows.some((item) => item.startDate <= date && date <= item.lastAwayDate)) {
    return 'active';
  }
  if (snapshot.windows.some((item) => item.startDate > date)) return 'upcoming';
  if (snapshot.windows.some((item) => item.lastAwayDate < date)) return 'returned';
  return 'off';
}

export function weekStartForDate(date: string): string {
  if (!isValidVacationDate(date)) {
    throw new ValidationError('Vacation dates must use valid YYYY-MM-DD calendar dates');
  }
  const weekday = new Date(`${date}T00:00:00.000Z`).getUTCDay();
  return offsetCalendarDay(date, -((weekday + 6) % 7));
}

export function mealWeekMask(snapshot: VacationSnapshot, weekStart: string): VacationWeekMask {
  const awayDayIndices: number[] = [];
  for (let index = 0; index < 7; index += 1) {
    if (isPaused(snapshot, offsetCalendarDay(weekStart, index), 'meals')) {
      awayDayIndices.push(index);
    }
  }
  return { weekStart, policyRevision: snapshot.revision, awayDayIndices };
}

function pausedDatesInRange(
  snapshot: VacationSnapshot,
  scope: VacationScope,
  fromDate: string,
  toDate: string
): string[] {
  if (fromDate > toDate) return [];
  const dates: string[] = [];
  for (let date = fromDate; date <= toDate; date = offsetCalendarDay(date, 1)) {
    if (isPaused(snapshot, date, scope)) dates.push(date);
  }
  return dates;
}

function changedDatesBetween(before: readonly string[], after: readonly string[]): string[] {
  const beforeSet = new Set(before);
  const afterSet = new Set(after);
  return [
    ...before.filter((date) => !afterSet.has(date)),
    ...after.filter((date) => !beforeSet.has(date)),
  ].sort();
}

function snapshotFromPolicy(
  policy: VacationPolicyRecord | null,
  now: Date,
  timeZone: string
): VacationSnapshot {
  return {
    revision: policy?.revision ?? 0,
    planningDate: planningDateInZone(now, timeZone),
    planningTimeZone: timeZone,
    verifiedAt: now.toISOString(),
    windows: policy === null
      ? []
      : sortWindows(
          policy.windows.map(({ id, startDate, lastAwayDate, scopes }) => ({
            id,
            startDate,
            lastAwayDate,
            scopes,
          }))
        ),
  };
}

function sameScopes(left: readonly VacationScope[], right: readonly VacationScope[]): boolean {
  return left.length === right.length && left.every((scope, index) => scope === right[index]);
}

function activationInstant(
  window: VacationWindow,
  planningDate: string,
  planningTimeZone: string,
  nowIso: string
): string {
  const startOfDay = startOfPlanningDay(window.startDate, planningTimeZone).toISOString();
  return window.startDate === planningDate && nowIso > startOfDay ? nowIso : startOfDay;
}

function policyWindows(
  windows: readonly VacationWindow[],
  existing: readonly VacationPolicyWindow[],
  planningDate: string,
  planningTimeZone: string,
  nowIso: string
): VacationPolicyWindow[] {
  const previousById = new Map(existing.map((item) => [item.id, item]));
  return windows.map((item) => {
    const previous = previousById.get(item.id);
    const activatedAt =
      previous !== undefined &&
      previous.activatedAt !== undefined &&
      previous.startDate === item.startDate &&
      sameScopes(previous.scopes, item.scopes)
        ? previous.activatedAt
        : activationInstant(item, planningDate, planningTimeZone, nowIso);
    return { ...item, activatedAt };
  });
}

function defaultPreviewSources(db: Firestore, userId: string): VacationPreviewSources {
  return {
    listWorkouts: async () => {
      const workouts = await new WorkoutRepository(db).findOutstanding();
      return {
        pending: workouts.filter((workout) => workout.status === 'pending'),
        inProgress: workouts.filter((workout) => workout.status === 'in_progress'),
      };
    },
    readRides: async () => {
      const training = new TrainingRepository(db);
      const intervals = new IntervalsCalendarRepository(db);
      const [historyResult, cacheResult, verifiedResult] = await Promise.allSettled([
        training.history(userId),
        intervals.read(userId),
        training.verifiedThrough(),
      ]);
      const cache = cacheResult.status === 'fulfilled' ? cacheResult.value.cache : null;
      const history = historyResult.status === 'fulfilled' ? historyResult.value : [];
      if (historyResult.status === 'rejected' && cacheResult.status === 'rejected') {
        throw historyResult.reason;
      }
      const events = new Map<string, IntervalsPlannedRide>();
      for (const event of [...(cache?.events ?? []), ...history]) {
        events.set(event.providerId, event);
      }
      return {
        events: [...events.values()],
        cache,
        verifiedThrough: verifiedResult.status === 'fulfilled' ? verifiedResult.value : '',
      };
    },
  };
}

function futureLastDate(windows: readonly VacationWindow[], planningDate: string): string | null {
  const future = windows.filter((item) => item.lastAwayDate >= planningDate);
  if (future.length === 0) return null;
  return future.reduce(
    (latest, item) => (item.lastAwayDate > latest ? item.lastAwayDate : latest),
    future[0]?.lastAwayDate ?? planningDate
  );
}

function previewRideCoverage(
  changedDates: readonly string[],
  cache: IntervalsCalendarCache | null,
  verifiedThrough: string,
  now: Date,
  failed: boolean
): VacationRideCoverage {
  const fetchedMs = cache === null ? Number.NaN : Date.parse(cache.fetchedAt);
  const age = now.getTime() - fetchedMs;
  const cacheFresh = cache !== null && Number.isFinite(fetchedMs) && age >= 0 && age <= 24 * 60 * 60 * 1000;
  const unknownDates = changedDates.filter((date) => {
    const verified = verifiedThrough !== '' && date <= verifiedThrough;
    const cached = cacheFresh && cache !== null && date >= cache.startDate && date <= cache.endDate;
    return !verified && !cached;
  });
  const coveredEnd = [
    cacheFresh && cache !== null ? cache.endDate : null,
    verifiedThrough === '' ? null : verifiedThrough,
  ].filter((value): value is string => value !== null).sort().at(-1) ?? null;
  const status: VacationRideCoverage['status'] = failed
    ? 'unknown'
    : changedDates.length === 0 || unknownDates.length === 0
      ? 'complete'
      : unknownDates.length === changedDates.length
        ? 'unknown'
        : 'partial';
  return {
    status,
    coveredFrom: cacheFresh && cache !== null ? cache.startDate : null,
    coveredThrough: coveredEnd,
    unknownDates,
    verifiedThrough: verifiedThrough === '' ? null : verifiedThrough,
    cacheFetchedAt: cache?.fetchedAt ?? null,
  };
}

function mealPreview(
  dates: readonly string[],
  snapshotAfter: VacationSnapshot
): VacationMealsPreview['weeks'] {
  const weeks = [...new Set(dates.map(weekStartForDate))].sort();
  return weeks.map((weekStart) => ({
    weekStart,
    awayDayIndices: mealWeekMask(snapshotAfter, weekStart).awayDayIndices,
  }));
}

export function requestFingerprint(command: VacationMutationCommand): string {
  return JSON.stringify({
    action: command.action,
    ...(command.windowId === undefined ? {} : { windowId: command.windowId }),
    ...(command.startDate === undefined ? {} : { startDate: command.startDate }),
    ...(command.lastAwayDate === undefined ? {} : { lastAwayDate: command.lastAwayDate }),
    ...(command.scopes === undefined ? {} : { scopes: mergeScopes(command.scopes) }),
    ...(command.effectiveDate === undefined ? {} : { effectiveDate: command.effectiveDate }),
  });
}

function lockRangeForPlan(
  before: readonly VacationWindow[],
  after: readonly VacationWindow[],
  planningDate: string
): { fromDate: string; toDate: string } | null {
  const windows = [...before, ...after].filter((item) => item.lastAwayDate >= planningDate);
  if (windows.length === 0) return null;
  let fromDate = windows[0]?.startDate ?? planningDate;
  let toDate = windows[0]?.lastAwayDate ?? planningDate;
  for (const item of windows.slice(1)) {
    const start = item.startDate < planningDate ? planningDate : item.startDate;
    if (start < fromDate) fromDate = start;
    if (item.lastAwayDate > toDate) toDate = item.lastAwayDate;
  }
  if (fromDate < planningDate) fromDate = planningDate;
  return { fromDate, toDate };
}

function repositoryFor(options: VacationServiceOptions): VacationPolicyStore {
  return options.repository ?? new VacationRepository(options.db ?? getFirestoreDb());
}

export async function readVacationSnapshot(
  options: VacationServiceOptions = {}
): Promise<VacationSnapshot> {
  return (await readVacationProjectionContext(options)).snapshot;
}

export async function readVacationProjectionContext(
  options: VacationServiceOptions = {}
): Promise<VacationProjectionContext> {
  const repository = repositoryFor(options);
  const userId = options.userId ?? DEFAULT_VACATION_USER_ID;
  const now = options.now ?? new Date();
  const policy = options.transaction === undefined
    ? await repository.read(userId)
    : await repository.readInTransaction(options.transaction, userId);
  const zone = policy?.planningTimeZone ?? vacationPlanningTimeZone();
  const snapshot = snapshotFromPolicy(policy, now, zone);
  const activatedAtByWindow: Record<string, string> = {};
  for (const window of policy?.windows ?? []) {
    if (window.activatedAt !== undefined) {
      activatedAtByWindow[window.id] = window.activatedAt;
    }
  }
  return { snapshot, activatedAtByWindow };
}

export async function readVacationSnapshotInTransaction(
  transaction: Transaction,
  options: Omit<VacationServiceOptions, 'transaction'> = {}
): Promise<VacationSnapshot> {
  return readVacationSnapshot({ ...options, transaction });
}

export async function previewVacationChange(
  command: VacationChangeCommand,
  options: VacationServiceOptions = {}
): Promise<VacationPreview> {
  const repository = repositoryFor(options);
  const userId = options.userId ?? DEFAULT_VACATION_USER_ID;
  const now = options.now ?? new Date();
  const policy = await repository.read(userId);
  const zone = policy?.planningTimeZone ?? vacationPlanningTimeZone();
  const planningDate = planningDateInZone(now, zone);
  const beforeSnapshot = snapshotFromPolicy(policy, now, zone);
  const plan = planVacationChange(policy?.windows ?? [], command, {
    planningDate,
    planningTimeZone: zone,
    now: now.toISOString(),
    ...(options.newWindowId === undefined ? {} : { newWindowId: options.newWindowId }),
  });
  const afterSnapshot: VacationSnapshot = { ...beforeSnapshot, windows: plan.windowsAfter };
  const lastDate = futureLastDate([...plan.windowsBefore, ...plan.windowsAfter], planningDate);
  const rangeEnd = lastDate ?? planningDate;
  const trainingBefore = lastDate === null
    ? []
    : pausedDatesInRange(beforeSnapshot, 'training', planningDate, rangeEnd);
  const trainingAfter = lastDate === null
    ? []
    : pausedDatesInRange(afterSnapshot, 'training', planningDate, rangeEnd);
  const mealBefore = lastDate === null
    ? []
    : pausedDatesInRange(beforeSnapshot, 'meals', planningDate, rangeEnd);
  const mealAfter = lastDate === null
    ? []
    : pausedDatesInRange(afterSnapshot, 'meals', planningDate, rangeEnd);
  const changedTraining = changedDatesBetween(trainingBefore, trainingAfter);
  const changedMeals = changedDatesBetween(mealBefore, mealAfter);

  const sources = options.previewSources ?? defaultPreviewSources(options.db ?? getFirestoreDb(), userId);
  let liftCoverage: 'complete' | 'unknown' = 'complete';
  let pending: Workout[] = [];
  let inProgress: Workout[] = [];
  try {
    const workouts = await sources.listWorkouts();
    pending = workouts.pending;
    inProgress = workouts.inProgress;
  } catch {
    liftCoverage = 'unknown';
  }
  const changedTrainingSet = new Set(changedTraining);
  const liftIds = pending
    .filter(
      (workout) =>
        workout.status === 'pending' &&
        workout.started_at === null &&
        changedTrainingSet.has(workout.scheduled_date.slice(0, 10))
    )
    .map((workout) => workout.id)
    .sort();
  const inProgressWorkoutIds = inProgress.map((workout) => workout.id).sort();
  let rideIds: string[] = [];
  let coverage: VacationRideCoverage;
  try {
    const rides = await sources.readRides();
    coverage = previewRideCoverage(changedTraining, rides.cache, rides.verifiedThrough, now, false);
    const unknown = new Set(coverage.unknownDates);
    rideIds = rides.events
      .filter((event) => changedTrainingSet.has(event.date) && !unknown.has(event.date))
      .map((event) => event.providerId)
      .sort();
  } catch {
    coverage = previewRideCoverage(changedTraining, null, '', now, true);
  }

  return {
    action: command.action,
    revision: beforeSnapshot.revision,
    planningDate,
    planningTimeZone: zone,
    verifiedAt: now.toISOString(),
    effectiveDate: plan.effectiveDate,
    days: plan.targetWindow === null
      ? 0
      : inclusiveCalendarDays(plan.targetWindow.startDate, plan.targetWindow.lastAwayDate),
    returnDate: plan.targetWindow === null ? null : offsetCalendarDay(plan.targetWindow.lastAwayDate, 1),
    phaseBefore: vacationPhase(beforeSnapshot, planningDate),
    phaseAfter: vacationPhase(afterSnapshot, planningDate),
    windowsBefore: plan.windowsBefore,
    windowsAfter: plan.windowsAfter,
    targetWindow: plan.targetWindow,
    training: {
      changedDates: changedTraining,
      pausedDatesBefore: trainingBefore,
      pausedDatesAfter: trainingAfter,
      liftCoverage,
      liftIds,
      rideIds,
      inProgressWorkoutIds,
      rideCoverage: coverage,
    },
    meals: {
      changedDates: changedMeals,
      pausedDatesBefore: mealBefore,
      pausedDatesAfter: mealAfter,
      weeks: mealPreview(changedMeals, afterSnapshot),
    },
    unchanged: unchangedItems,
  };
}

export async function mutateVacation(
  command: VacationMutationCommand,
  options: VacationServiceOptions = {}
): Promise<VacationSnapshot> {
  const repository = repositoryFor(options);
  const userId = options.userId ?? DEFAULT_VACATION_USER_ID;
  const now = options.now ?? new Date();
  const nowIso = now.toISOString();
  const fingerprint = requestFingerprint(command);
  return repository.runTransaction(async (transaction) => {
    const current = await repository.readInTransaction(transaction, userId);
    const receipt = await repository.readReceiptInTransaction(transaction, userId, command.mutationId);
    if (receipt !== null) {
      if (receipt.fingerprint !== fingerprint) {
        throw new ConflictError('Mutation ID was already used for a different vacation request');
      }
      return receipt.snapshot;
    }
    const currentRevision = current?.revision ?? 0;
    const zone = current?.planningTimeZone ?? vacationPlanningTimeZone();
    if (command.expectedRevision !== currentRevision) {
      throw new ConflictError(
        'Vacation policy changed; review the latest verified revision before saving.',
        { currentRevision, snapshot: snapshotFromPolicy(current, now, zone) }
      );
    }
    const planningDate = planningDateInZone(now, zone);
    const plan = planVacationChange(current?.windows ?? [], command, {
      planningDate,
      planningTimeZone: zone,
      now: nowIso,
      ...(options.newWindowId === undefined ? {} : { newWindowId: options.newWindowId }),
    });
    const lockRange = lockRangeForPlan(plan.windowsBefore, plan.windowsAfter, planningDate);
    if (lockRange !== null) {
      await repository.lockWorkoutsInRange(transaction, lockRange.fromDate, lockRange.toDate);
    }
    const nextRevision = currentRevision + 1;
    const policy: VacationPolicyRecord = {
      revision: nextRevision,
      planningTimeZone: zone,
      windows: policyWindows(
        plan.windowsAfter,
        current?.windows ?? [],
        planningDate,
        zone,
        nowIso
      ),
      createdAt: current?.createdAt ?? nowIso,
      updatedAt: nowIso,
    };
    const snapshot: VacationSnapshot = {
      revision: nextRevision,
      planningDate,
      planningTimeZone: zone,
      verifiedAt: nowIso,
      windows: plan.windowsAfter,
    };
    repository.writePolicy(transaction, userId, policy);
    repository.writeReceipt(transaction, userId, {
      revision: nextRevision,
      mutationId: command.mutationId,
      action: command.action,
      fingerprint,
      snapshot,
    });
    const audit: VacationAuditRecord = {
      revision: nextRevision,
      mutationId: command.mutationId,
      action: command.action,
      at: nowIso,
      effectiveDate: plan.effectiveDate,
      beforeWindows: plan.windowsBefore,
      afterWindows: plan.windowsAfter,
    };
    repository.writeAudit(transaction, userId, audit);
    return snapshot;
  });
}
