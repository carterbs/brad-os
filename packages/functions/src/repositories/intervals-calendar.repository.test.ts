import { describe, expect, it, vi } from 'vitest';
import type { Firestore } from 'firebase-admin/firestore';
import { ConflictError } from '../types/errors.js';
import type { IntervalsCalendarCache } from '../types/intervals-calendar.js';
import { runWithEnvironment } from '../runtime/environment-context.js';
import { IntervalsCalendarRepository } from './intervals-calendar.repository.js';

function createRepositoryFixture(initialData: Record<string, unknown> = {}) {
  let storedData = initialData;
  const collectionNames: string[] = [];
  const snapshot = { data: () => storedData };
  const integrationDocument = {
    get: vi.fn(async () => snapshot),
    set: vi.fn(async (value: Record<string, unknown>) => {
      storedData = { ...storedData, ...value };
    }),
  };
  const transaction = {
    get: vi.fn(async () => snapshot),
    set: vi.fn((_reference: unknown, value: Record<string, unknown>) => {
      storedData = { ...storedData, ...value };
    }),
  };
  const integrationCollection = { doc: vi.fn(() => integrationDocument) };
  const userDocument = { collection: vi.fn(() => integrationCollection) };
  const usersCollection = { doc: vi.fn(() => userDocument) };
  const database = {
    collection: vi.fn((name: string) => {
      collectionNames.push(name);
      return usersCollection;
    }),
    runTransaction: vi.fn(async <T>(operation: (value: FirebaseFirestore.Transaction) => Promise<T>) =>
      await operation(transaction as unknown as FirebaseFirestore.Transaction)),
  } as unknown as Firestore;
  return {
    repository: new IntervalsCalendarRepository(database),
    collectionNames,
    integrationDocument,
    getStoredData: () => storedData,
  };
}

function cacheFixture(): IntervalsCalendarCache {
  return {
    startDate: '2026-12-24',
    endDate: '2027-01-06',
    fetchedAt: '2026-12-24T12:00:00.000Z',
    events: [{
      providerId: '707',
      date: '2026-12-25',
      title: 'Planned ride',
      activityType: 'Ride',
      durationMinutes: 45,
    }],
  };
}

describe('IntervalsCalendarRepository', () => {
  it('reads empty and valid state from the environment-specific user document', async () => {
    const empty = createRepositoryFixture();
    const missing = await runWithEnvironment('dev', () => empty.repository.read('default-user'));
    expect(missing).toEqual({ cache: null, confirmations: {} });
    expect(empty.collectionNames).toEqual(['dev_users']);

    const cache = cacheFixture();
    const populated = createRepositoryFixture({
      plannedRidesCache: cache,
      confirmedPlannedRides: {
        '707': { activityId: 'canonical-ride', eventDate: '2026-12-25', confirmedAt: '2026-12-25T10:00:00.000Z' },
      },
    });
    const state = await runWithEnvironment('prod', () => populated.repository.read('default-user'));
    expect(state).toEqual({
      cache,
      confirmations: {
        '707': { activityId: 'canonical-ride', eventDate: '2026-12-25', confirmedAt: '2026-12-25T10:00:00.000Z' },
      },
    });
    expect(populated.collectionNames).toEqual(['users']);
  });

  it('saves only sanitized cache summaries with merge semantics', async () => {
    const fixture = createRepositoryFixture({ other: 'preserved' });
    const cache = cacheFixture();

    await runWithEnvironment('dev', () => fixture.repository.saveSnapshot('default-user', cache));

    expect(fixture.integrationDocument.set).toHaveBeenCalledWith({ plannedRidesCache: cache }, { merge: true });
    expect(fixture.getStoredData()).toEqual({ other: 'preserved', plannedRidesCache: cache });
  });

  it('stores one canonical confirmation per planned event and rejects duplicate ride links', async () => {
    const fixture = createRepositoryFixture({
      confirmedPlannedRides: {
        '708': { activityId: 'canonical-ride', eventDate: '2026-12-26', confirmedAt: '2026-12-26T10:00:00.000Z' },
      },
    });

    await expect(runWithEnvironment('dev', () => fixture.repository.confirm(
      'default-user', '707', '2026-12-25', 'canonical-ride', '2026-12-25T11:00:00.000Z'
    ))).rejects.toBeInstanceOf(ConflictError);
    await runWithEnvironment('dev', () => fixture.repository.confirm(
      'default-user', '707', '2026-12-25', 'another-canonical-ride', '2026-12-25T11:00:00.000Z'
    ));

    expect(fixture.getStoredData()).toMatchObject({
      confirmedPlannedRides: {
        '707': { activityId: 'another-canonical-ride', eventDate: '2026-12-25' },
        '708': { activityId: 'canonical-ride', eventDate: '2026-12-26' },
      },
    });
  });

  it('clears an existing provider event confirmation without disturbing other links', async () => {
    const fixture = createRepositoryFixture({
      confirmedPlannedRides: {
        '707': { activityId: 'ride-1', eventDate: '2026-12-25', confirmedAt: '2026-12-25T10:00:00.000Z' },
        '708': { activityId: 'ride-2', eventDate: '2026-12-26', confirmedAt: '2026-12-26T10:00:00.000Z' },
      },
    });

    await runWithEnvironment('dev', () => fixture.repository.clearConfirmation('default-user', '707'));
    const state = await runWithEnvironment('dev', () => fixture.repository.read('default-user'));

    expect(state.confirmations).toEqual({
      '708': { activityId: 'ride-2', eventDate: '2026-12-26', confirmedAt: '2026-12-26T10:00:00.000Z' },
    });
  });
});
