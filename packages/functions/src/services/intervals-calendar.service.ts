import type { Firestore } from 'firebase-admin/firestore';
import type {
  IntervalsCalendarCache,
  IntervalsCalendarRepositoryProtocol,
  IntervalsCalendarStatus,
  IntervalsPlannedRide,
  IntervalsPlannedRidesResponse,
} from '../types/intervals-calendar.js';
import { AppError, NotFoundError, ValidationError } from '../types/errors.js';
import { CyclingActivityRepository } from '../repositories/cycling-activity.repository.js';
import {
  IntervalsCalendarRepository,
} from '../repositories/intervals-calendar.repository.js';
import { getRequestEnvironment } from '../runtime/environment-context.js';

const PROVIDER_URL = 'https://intervals.icu/api/v1/athlete/0/events';
const FRESH_CACHE_MS = 5 * 60 * 1000;
const MAX_STALE_CACHE_MS = 24 * 60 * 60 * 1000;
const REQUEST_TIMEOUT_MS = 8_000;
const MAX_RANGE_DAYS = 30;
const RIDE_TYPES = new Set([
  'Ride',
  'VirtualRide',
  'EBikeRide',
  'EMountainBikeRide',
  'GravelRide',
  'TrackRide',
  'MountainBikeRide',
  'Cyclocross',
]);

interface ProviderEvent {
  id?: unknown;
  category?: unknown;
  type?: unknown;
  start_date_local?: unknown;
  name?: unknown;
  moving_time?: unknown;
  paired_activity_id?: unknown;
}

interface Dependencies {
  archive?: (user: string, cache: IntervalsCalendarCache) => Promise<void>;
  autoLink?: (user: string, events: IntervalsPlannedRide[]) => Promise<IntervalsPlannedRide[]>;
  fetcher: typeof fetch;
  now: () => Date;
  repository: IntervalsCalendarRepositoryProtocol;
  findActivity: (userId: string, activityId: string) => Promise<{ id: string } | null>;
}

function validLocalDate(value: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
  const parsed = new Date(`${value}T00:00:00.000Z`);
  return Number.isFinite(parsed.getTime()) && parsed.toISOString().slice(0, 10) === value;
}

export function validateIntervalsCalendarRange(startDate: string, endDate: string): void {
  if (!validLocalDate(startDate) || !validLocalDate(endDate)) {
    throw new ValidationError('Calendar dates must use YYYY-MM-DD local dates.');
  }
  const days = (Date.parse(`${endDate}T00:00:00.000Z`) - Date.parse(`${startDate}T00:00:00.000Z`)) / 86_400_000;
  if (days < 0 || days > MAX_RANGE_DAYS) {
    throw new ValidationError(`Calendar range must be between 0 and ${MAX_RANGE_DAYS} days.`);
  }
}

function normalizedProviderEvent(event: ProviderEvent): IntervalsPlannedRide | null {
  if (
    typeof event.id !== 'number' ||
    !Number.isSafeInteger(event.id) ||
    event.id <= 0 ||
    event.category !== 'WORKOUT' ||
    typeof event.type !== 'string' ||
    !RIDE_TYPES.has(event.type) ||
    typeof event.start_date_local !== 'string'
  ) {
    return null;
  }
  const date = event.start_date_local.slice(0, 10);
  if (!validLocalDate(date)) return null;
  const title = typeof event.name === 'string' ? event.name.trim().slice(0, 120) : '';
  const durationMinutes =
    typeof event.moving_time === 'number' && Number.isFinite(event.moving_time) && event.moving_time > 0
      ? Math.max(1, Math.round(event.moving_time / 60))
      : undefined;
  return {
    providerId: String(event.id),
    date,
    title: title || 'Planned ride',
    activityType: event.type,
    ...(typeof event.paired_activity_id === 'string' || Number.isSafeInteger(event.paired_activity_id)
      ? { pairedActivityId: String(event.paired_activity_id) }
      : {}),
    ...(durationMinutes === undefined ? {} : { durationMinutes }),
  };
}

function incompleteEvent(value: unknown): boolean {
  if (value === null || typeof value !== 'object') return true;
  const event: ProviderEvent = value;
  if (typeof event.category !== 'string') return true;
  if (event.category !== 'WORKOUT') return false;
  if (typeof event.type !== 'string') return true;
  return RIDE_TYPES.has(event.type) && normalizedProviderEvent(event) === null;
}

function sanitizedMessage(status: Exclude<IntervalsCalendarStatus, 'connected'>): string {
  switch (status) {
    case 'not_configured':
      return 'Intervals.icu is not configured. Store the API key in server Secret Manager and bind its numeric version.';
    case 'unauthorized':
      return 'Intervals.icu rejected the server API key. Rotate the key in Secret Manager and update its numeric version binding.';
    case 'forbidden':
      return 'Intervals.icu denied calendar access. Check the API key and account permissions in Developer Settings.';
    case 'unavailable':
      return 'Intervals.icu calendar is temporarily unavailable. Check the connection and refresh.';
  }
}

function keyForEnvironment(): string | null {
  const name = getRequestEnvironment() === 'dev' ? 'INTERVALS_API_KEY_DEV' : 'INTERVALS_API_KEY';
  const key = process.env[name]?.trim();
  return key === undefined || key.length === 0 ? null : key;
}

function cacheCovers(cache: IntervalsCalendarCache, startDate: string, endDate: string): boolean {
  return cache.startDate <= startDate && cache.endDate >= endDate;
}

export class IntervalsCalendarService {
  private readonly dependencies: Dependencies;

  constructor(db: Firestore, dependencies: Partial<Dependencies> = {}) {
    const activities = new CyclingActivityRepository(db);
    this.dependencies = {
      archive: dependencies.archive,
      autoLink: dependencies.autoLink,
      fetcher: dependencies.fetcher ?? fetch,
      now: dependencies.now ?? (() => new Date()),
      repository: dependencies.repository ?? new IntervalsCalendarRepository(db),
      findActivity: dependencies.findActivity ?? (async (userId, activityId) => {
        const activity = await activities.findById(userId, activityId);
        return activity === null ? null : { id: activity.id };
      }),
    };
  }

  async getPlannedRides(
    userId: string,
    startDate: string,
    endDate: string,
    forceRefresh = false
  ): Promise<IntervalsPlannedRidesResponse> {
    validateIntervalsCalendarRange(startDate, endDate);
    const stored = await this.dependencies.repository.read(userId);
    const now = this.dependencies.now();
    const cache = stored.cache;
    const cacheDate = cache === null ? Number.NaN : Date.parse(cache.fetchedAt);
    const cacheAge = Number.isFinite(cacheDate) ? now.getTime() - cacheDate : Number.POSITIVE_INFINITY;
    const matchingCache = cache !== null && cacheCovers(cache, startDate, endDate);
    const key = keyForEnvironment();

    if (!forceRefresh && key !== null && matchingCache && cacheAge >= 0 && cacheAge <= FRESH_CACHE_MS) {
      return await this.responseFromCache('connected', cache, stored.confirmations, false, 'Intervals.icu calendar is up to date.', userId);
    }
    if (key === null) {
      return await this.fallback('not_configured', cache, matchingCache, cacheAge, stored.confirmations, userId);
    }

    const url = new URL(PROVIDER_URL);
    url.searchParams.set('oldest', startDate);
    url.searchParams.set('newest', endDate);
    url.searchParams.set('category', 'WORKOUT');
    url.searchParams.set('limit', '100');
    url.searchParams.set('fields', 'id,category,type,start_date_local,name,moving_time,paired_activity_id');
    try {
      const response = await this.dependencies.fetcher(url, {
        method: 'GET',
        headers: {
          accept: 'application/json',
          authorization: `Basic ${Buffer.from(`API_KEY:${key}`).toString('base64')}`,
          'user-agent': 'BradOS personal calendar read-only',
        },
        signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
      });
      if (!response.ok) {
        const status: Exclude<IntervalsCalendarStatus, 'connected'> =
          response.status === 401 ? 'unauthorized' : response.status === 403 ? 'forbidden' : 'unavailable';
        return await this.fallback(status, cache, matchingCache, cacheAge, stored.confirmations, userId);
      }
      const raw: unknown = await response.json();
      if (!Array.isArray(raw) || raw.length >= 100 || raw.some(incompleteEvent)) {
        return await this.fallback('unavailable', cache, matchingCache, cacheAge, stored.confirmations, userId);
      }
      const events = raw
        .filter((event): event is ProviderEvent => typeof event === 'object' && event !== null)
        .map(normalizedProviderEvent)
        .filter((event): event is IntervalsPlannedRide => event !== null)
        .filter((event) => event.date >= startDate && event.date <= endDate)
        .sort((left, right) => left.date.localeCompare(right.date) || left.providerId.localeCompare(right.providerId));
      if (new Set(events.map((event) => event.providerId)).size !== events.length) {
        return await this.fallback('unavailable', cache, matchingCache, cacheAge, stored.confirmations, userId);
      }
      const freshCache: IntervalsCalendarCache = {
        startDate,
        endDate,
        fetchedAt: now.toISOString(),
        events,
      };
      await this.dependencies.archive?.(userId, freshCache);
      await this.dependencies.repository.saveSnapshot(userId, freshCache);
      if (cache !== null) {
        const currentProviderIds = new Set(events.map((event) => event.providerId));
        for (const previousEvent of cache.events) {
          const wasInRequestedRange = previousEvent.date >= startDate && previousEvent.date <= endDate;
          if (wasInRequestedRange && !currentProviderIds.has(previousEvent.providerId)) {
            await this.dependencies.repository.clearConfirmation(userId, previousEvent.providerId);
          }
        }
      }
      return await this.responseFromCache('connected', freshCache, stored.confirmations, false, 'Intervals.icu calendar is up to date.', userId);
    } catch {
      return await this.fallback('unavailable', cache, matchingCache, cacheAge, stored.confirmations, userId);
    }
  }

  async confirmRide(
    userId: string,
    providerId: string,
    activityId: string,
    startDate: string,
    endDate: string
  ): Promise<IntervalsPlannedRide> {
    if (!/^\d{1,12}$/.test(providerId) || activityId.trim().length === 0) {
      throw new ValidationError('A provider event ID and canonical ride ID are required.');
    }
    const response = await this.getPlannedRides(userId, startDate, endDate, true);
    if (response.status !== 'connected' || response.isStale) {
      throw new AppError(503, 'INTERVALS_UNAVAILABLE', 'Refresh the Intervals.icu calendar before confirming a ride.');
    }
    const event = response.events.find((candidate) => candidate.providerId === providerId);
    if (event === undefined) throw new NotFoundError('Planned ride', providerId);
    const activity = await this.dependencies.findActivity(userId, activityId);
    if (activity === null) throw new NotFoundError('Cycling activity', activityId);
    const now = this.dependencies.now().toISOString();
    const stored = await this.dependencies.repository.read(userId);
    const existing = stored.confirmations[providerId];
    if (existing?.activityId !== activityId || existing.eventDate !== event.date) {
      await this.dependencies.repository.confirm(userId, providerId, event.date, activityId, now);
    }
    return { ...event, confirmedActivityId: activityId };
  }

  private async fallback(
    status: Exclude<IntervalsCalendarStatus, 'connected'>,
    cache: IntervalsCalendarCache | null,
    matchingCache: boolean,
    cacheAge: number,
    confirmations: Record<string, { activityId: string; eventDate: string; confirmedAt: string }>,
    userId: string
  ): Promise<IntervalsPlannedRidesResponse> {
    const usableCache = matchingCache && cache !== null && cacheAge >= 0 && cacheAge <= MAX_STALE_CACHE_MS;
    const response = usableCache
      ? await this.responseFromCache(status, cache, confirmations, true, sanitizedMessage(status), userId)
      : {
          status,
          events: [],
          lastSuccessfulAt: null,
          isStale: true,
          message: sanitizedMessage(status),
        };
    return response;
  }

  private async responseFromCache(
    status: IntervalsCalendarStatus,
    cache: IntervalsCalendarCache,
    confirmations: Record<string, { activityId: string; eventDate: string; confirmedAt: string }>,
    isStale: boolean,
    message: string,
    userId: string
  ): Promise<IntervalsPlannedRidesResponse> {
    const events: IntervalsPlannedRide[] = [];
    for (const event of cache.events) {
      const confirmation = confirmations[event.providerId];
      if (confirmation === undefined || confirmation.eventDate !== event.date) {
        if (confirmation !== undefined && confirmation.eventDate !== event.date) {
          await this.dependencies.repository.clearConfirmation(userId, event.providerId);
        }
        events.push(event);
        continue;
      }
      const activity = await this.dependencies.findActivity(userId, confirmation.activityId);
      events.push(activity === null ? event : { ...event, confirmedActivityId: activity.id });
    }
    return {
      status,
      events: (await this.dependencies.autoLink?.(userId, events)) ?? events,
      lastSuccessfulAt: cache.fetchedAt,
      isStale,
      message,
    };
  }
}
