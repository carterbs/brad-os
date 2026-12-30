import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Firestore } from 'firebase-admin/firestore';
import { ConflictError } from '../types/errors.js';
import type {
  IntervalsCalendarCache,
  IntervalsCalendarRepositoryProtocol,
  IntervalsCalendarState,
} from '../types/intervals-calendar.js';
import {
  IntervalsCalendarService,
  validateIntervalsCalendarRange,
} from './intervals-calendar.service.js';
import { runWithEnvironment } from '../runtime/environment-context.js';

class MemoryIntervalsRepository implements IntervalsCalendarRepositoryProtocol {
  state: IntervalsCalendarState = { cache: null, confirmations: {} };

  async read(): Promise<IntervalsCalendarState> {
    return structuredClone(this.state);
  }

  async saveSnapshot(_userId: string, cache: IntervalsCalendarCache): Promise<void> {
    this.state.cache = structuredClone(cache);
  }

  async confirm(
    _userId: string,
    eventId: string,
    eventDate: string,
    activityId: string,
    confirmedAt: string
  ): Promise<void> {
    const duplicate = Object.entries(this.state.confirmations).some(
      ([otherEventId, confirmation]) => otherEventId !== eventId && confirmation.activityId === activityId
    );
    if (duplicate) throw new ConflictError('A recorded ride can confirm only one planned ride.');
    this.state.confirmations[eventId] = { activityId, eventDate, confirmedAt };
  }

  async clearConfirmation(_userId: string, eventId: string): Promise<void> {
    delete this.state.confirmations[eventId];
  }
}

function providerEvent(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    id: 707,
    uid: 'stable-provider-uid',
    category: 'WORKOUT',
    type: 'Ride',
    start_date_local: '2026-12-25T00:00:00',
    name: 'Holiday ride',
    moving_time: 3600,
    description: 'Not returned to the app',
    ...overrides,
  };
}

function response(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json' },
  });
}

const mockFetch = vi.fn<Parameters<typeof fetch>, ReturnType<typeof fetch>>;

function createService(options: {
  repository?: MemoryIntervalsRepository;
  fetcher?: typeof fetch;
  now?: () => Date;
  findActivities?: (userId: string, activityIds: string[]) => Promise<Array<{ id: string } | null>>;
} = {}): { service: IntervalsCalendarService; repository: MemoryIntervalsRepository } {
  const repository = options.repository ?? new MemoryIntervalsRepository();
  const service = new IntervalsCalendarService({} as Firestore, {
    repository,
    fetcher: options.fetcher ?? (async () => response([providerEvent()])),
    now: options.now ?? (() => new Date('2026-12-24T12:00:00.000Z')),
    findActivities: options.findActivities ?? (async (_userId, ids) => ids.map((id) => ({ id }))),
  });
  return { service, repository };
}

async function inProd<T>(operation: () => Promise<T>): Promise<T> {
  return await runWithEnvironment('prod', operation);
}

describe('IntervalsCalendarService', () => {
  beforeEach(() => {
    vi.stubEnv('INTERVALS_API_KEY', 'synthetic-api-key');
    vi.stubEnv('INTERVALS_API_KEY_DEV', 'synthetic-dev-key');
  });

  afterEach(() => {
    vi.unstubAllEnvs();
  });

  it('requests one bounded, read-only calendar snapshot and returns verified event fields', async () => {
    const fetcher = mockFetch(async () => response([
      providerEvent(),
      providerEvent({ id: 708, category: 'ACTIVITY', start_date_local: '2026-12-24T14:00:00' }),
      providerEvent({ id: 709, type: 'Run' }),
      providerEvent({ id: 710, start_date_local: '2027-01-10T00:00:00' }),
    ]));
    const { service } = createService({ fetcher });

    const result = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));

    expect(result.status).toBe('connected');
    expect(result.events).toEqual([{
      providerId: '707',
      date: '2026-12-25',
      title: 'Holiday ride',
      activityType: 'Ride',
      durationMinutes: 60,
    }]);
    expect(fetcher).toHaveBeenCalledTimes(1);
    const [url, init] = fetcher.mock.calls[0] ?? [];
    expect(String(url)).toContain('oldest=2026-12-24');
    expect(String(url)).toContain('newest=2027-01-06');
    expect(String(url)).toContain('category=WORKOUT');
    expect(init?.method).toBe('GET');
    expect(new Headers(init?.headers).get('authorization')).toMatch(/^Basic /);
    expect(JSON.stringify(result)).not.toContain('synthetic-api-key');
    expect(JSON.stringify(result)).not.toContain('Not returned to the app');
  });

  it('rejects incomplete or duplicate ride data before replacing the schedule', async () => {
    for (const body of [[providerEvent({ id: null })], [providerEvent(), providerEvent()], Array(100).fill(providerEvent())]) {
      const { service, repository } = createService({ fetcher: async () => response(body) });
      const result = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));
      expect(result.status).toBe('unavailable');
      expect(repository.state.cache).toBeNull();
    }
  });

  it('uses the reconciliation batch for one refresh then reads fresh confirmations again', async () => {
    const { service, repository } = createService();
    const read = vi.spyOn(repository, 'read');
    const confirmedAt = '2026-12-24T12:00:00.000Z';
    const initial = {
      cache: null,
      confirmations: { '707': { activityId: 'ride-1', eventDate: '2026-12-25', confirmedAt } },
    };
    const first = await inProd(() =>
      service.getPlannedRides('user-1', '2026-12-24', '2027-01-06', true, initial));
    expect(read).not.toHaveBeenCalled();
    expect(first.events[0]?.confirmedActivityId).toBe('ride-1');

    repository.state.confirmations['707'] = { ...initial.confirmations['707'], activityId: 'ride-2' };
    const later = await inProd(() =>
      service.getPlannedRides('user-1', '2026-12-24', '2027-01-06', true));
    expect(read).toHaveBeenCalledTimes(1);
    expect(later.events[0]?.confirmedActivityId).toBe('ride-2');
  });

  it('keeps local date bounds stable across midnight and daylight-saving dates', async () => {
    const fetcher = mockFetch(async () => response([]));
    const { service } = createService({ fetcher });

    await inProd(() => service.getPlannedRides('default-user', '2026-03-08', '2026-03-21', true));

    expect(String(fetcher.mock.calls[0]?.[0])).toContain('oldest=2026-03-08');
    expect(String(fetcher.mock.calls[0]?.[0])).toContain('newest=2026-03-21');
    expect(() => validateIntervalsCalendarRange('2026-03-09', '2026-03-08')).toThrow();
    expect(() => validateIntervalsCalendarRange('2026-02-30', '2026-03-01')).toThrow();
    expect(() => validateIntervalsCalendarRange('2026-01-01', '2026-02-01')).toThrow();
  });

  it('distinguishes an absent key from unauthorized and forbidden keys', async () => {
    const fetcher = mockFetch(async () => response({}, 401));
    const { service } = createService({ fetcher });

    vi.stubEnv('INTERVALS_API_KEY', '   ');
    const absent = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));
    expect(absent.status).toBe('not_configured');
    expect(fetcher).not.toHaveBeenCalled();

    vi.stubEnv('INTERVALS_API_KEY', 'synthetic-api-key');
    const unauthorized = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));
    expect(unauthorized.status).toBe('unauthorized');
    expect(unauthorized.message).toContain('Rotate the key');

    fetcher.mockResolvedValueOnce(response({}, 403));
    const forbidden = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));
    expect(forbidden.status).toBe('forbidden');
    expect(forbidden.message).toContain('permissions');
  });

  it('returns a fresh cache without another provider call and marks an expired fallback stale', async () => {
    let now = new Date('2026-12-24T12:00:00.000Z');
    const fetcher = mockFetch(async () => response([providerEvent()]));
    const { service } = createService({ fetcher, now: () => now });
    const first = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));
    expect(first.status).toBe('connected');
    await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06'));
    expect(fetcher).toHaveBeenCalledTimes(1);

    now = new Date('2026-12-24T12:06:00.000Z');
    fetcher.mockRejectedValueOnce(new TypeError('connection failed'));
    const stale = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06'));
    expect(stale.status).toBe('unavailable');
    expect(stale.isStale).toBe(true);
    expect(stale.events[0]?.providerId).toBe('707');
    expect(stale.lastSuccessfulAt).toBe('2026-12-24T12:00:00.000Z');

    now = new Date('2026-12-26T13:00:00.000Z');
    fetcher.mockRejectedValueOnce(new TypeError('connection failed'));
    const expired = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06'));
    expect(expired.status).toBe('unavailable');
    expect(expired.events).toEqual([]);
  });

  it('does not let a same-day ride satisfy a plan until the exact canonical activity is confirmed', async () => {
    const { service, repository } = createService();
    const initial = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));
    expect(initial.events[0]?.confirmedActivityId).toBeUndefined();

    const confirmed = await inProd(() => service.confirmRide('default-user', '707', 'canonical-ride-1', '2026-12-24', '2027-01-06'));

    expect(confirmed.confirmedActivityId).toBe('canonical-ride-1');
    expect(repository.state.confirmations['707']?.activityId).toBe('canonical-ride-1');
    const refreshed = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06'));
    expect(refreshed.events[0]?.confirmedActivityId).toBe('canonical-ride-1');
  });

  it('batches confirmed rides in order without reading across a moved-event write', async () => {
    const findActivities = vi.fn(async (_user: string, ids: string[]) =>
      ids.map((id) => id === 'missing' ? null : { id })
    );
    const { repository, service } = createService({ findActivities });
    const clear = vi.spyOn(repository, 'clearConfirmation');
    const date = '2026-12-25';
    const confirmedAt = '2026-12-24T12:00:00.000Z';
    repository.state = {
      cache: {
        startDate: '2026-12-24', endDate: '2027-01-06', fetchedAt: confirmedAt,
        events: ['1', '2', '3', '4', '5'].map((providerId) =>
          ({ date, providerId, activityType: 'Ride', title: 'Ride' })
        ),
      },
      confirmations: {
        '1': { eventDate: date, activityId: 'ride-1', confirmedAt },
        '3': { eventDate: date, activityId: 'missing', confirmedAt },
        '4': { eventDate: '2026-12-26', activityId: 'moved', confirmedAt },
        '5': { eventDate: date, activityId: 'ride-5', confirmedAt },
      },
    };

    const result = await inProd(() => service.getPlannedRides('user-1', '2026-12-24', '2027-01-06'));
    expect(result.events.map((event) => event.confirmedActivityId))
      .toEqual(['ride-1', undefined, undefined, undefined, 'ride-5']);
    expect(findActivities.mock.calls).toEqual([
      ['user-1', ['ride-1', 'missing']], ['user-1', ['ride-5']],
    ]);
    expect(clear).toHaveBeenCalledWith('user-1', '4');
    const clearOrder = clear.mock.invocationCallOrder[0]!;
    expect(findActivities.mock.invocationCallOrder[0]).toBeLessThan(clearOrder);
    expect(findActivities.mock.invocationCallOrder[1]).toBeGreaterThan(clearOrder);
  });

  it('keeps unmatched and delayed rides pending and rejects a second event linked to one canonical ride', async () => {
    const fetcher = mockFetch(async () => response([
      providerEvent({ id: 707 }),
      providerEvent({ id: 708, start_date_local: '2026-12-26T00:00:00' }),
    ]));
    const { service } = createService({ fetcher });
    await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));
    await inProd(() => service.confirmRide('default-user', '707', 'canonical-ride-1', '2026-12-24', '2027-01-06'));

    await expect(inProd(() => service.confirmRide('default-user', '708', 'canonical-ride-1', '2026-12-24', '2027-01-06')))
      .rejects.toThrow('A recorded ride can confirm only one planned ride.');
    const pending = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06'));
    expect(pending.events.find((event) => event.providerId === '708')?.confirmedActivityId).toBeUndefined();
  });

  it('replaces moved and deleted events after an authoritative successful refresh', async () => {
    const fetcher = mockFetch()
      .mockResolvedValueOnce(response([providerEvent()]))
      .mockResolvedValueOnce(response([providerEvent()]))
      .mockResolvedValueOnce(response([providerEvent({ start_date_local: '2026-12-27T00:00:00' })]))
      .mockResolvedValueOnce(response([]));
    const { service, repository } = createService({ fetcher });
    await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));
    await inProd(() => service.confirmRide('default-user', '707', 'canonical-ride-1', '2026-12-24', '2027-01-06'));

    const moved = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));
    expect(moved.events).toEqual([expect.objectContaining({ providerId: '707', date: '2026-12-27' })]);
    expect(moved.events[0]?.confirmedActivityId).toBeUndefined();
    expect(repository.state.confirmations['707']).toBeUndefined();

    const deleted = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));
    expect(deleted.events).toEqual([]);
  });

  it('clears a local completion link when its provider event is deleted', async () => {
    const fetcher = mockFetch()
      .mockResolvedValueOnce(response([providerEvent()]))
      .mockResolvedValueOnce(response([providerEvent()]))
      .mockResolvedValueOnce(response([]));
    const { service, repository } = createService({ fetcher });
    await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));
    await inProd(() => service.confirmRide('default-user', '707', 'canonical-ride-1', '2026-12-24', '2027-01-06'));
    expect(repository.state.confirmations['707']?.activityId).toBe('canonical-ride-1');

    const refreshed = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));

    expect(refreshed.events).toEqual([]);
    expect(repository.state.confirmations['707']).toBeUndefined();
  });

  it('isolates development and production keys and caches', async () => {
    const fetcher = mockFetch(async (_url, init) => {
      const authorization = new Headers(init?.headers).get('authorization');
      const devAuthorization = `Basic ${Buffer.from('API_KEY:dev-key').toString('base64')}`;
      return response([providerEvent({ id: authorization === devAuthorization ? 708 : 707 })]);
    });
    const { service } = createService({ fetcher });
    vi.stubEnv('INTERVALS_API_KEY', 'prod-key');
    vi.stubEnv('INTERVALS_API_KEY_DEV', 'dev-key');

    const development = await runWithEnvironment('dev', () => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));
    const production = await inProd(() => service.getPlannedRides('default-user', '2026-12-24', '2027-01-06', true));

    expect(development.events[0]?.providerId).toBe('708');
    expect(production.events[0]?.providerId).toBe('707');
    expect(fetcher).toHaveBeenCalledTimes(2);
  });
});
