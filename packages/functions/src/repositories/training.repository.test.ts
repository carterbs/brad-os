import { it, expect, vi } from 'vitest';
import type { Firestore } from 'firebase-admin/firestore';
import { TrainingRepository } from './training.repository.js';
import {
  createMockDoc,
  createMockQuerySnapshot,
  createUserScopedFirestoreMocks,
} from '../test-utils/index.js';
vi.mock('../firebase.js', () => ({
  getCollectionName: (name: string) => 'dev_' + name,
}));

it('batches the owner’s calendar and verification, preserving parser defaults', async () => {
  const { mockDb, mockCollection, mockUsersCollection, mockDocRef } = createUserScopedFirestoreMocks();
  mockCollection.doc = vi.fn((id = '') => ({ ...mockDocRef, id })) as typeof mockCollection.doc;
  const confirmation = { activityId: 'a', eventDate: '2026-06-20', confirmedAt: '2026-06-20T12:00:00Z' };
  const cache = {
    startDate: '2026-06-20', endDate: '2026-06-22', fetchedAt: confirmation.confirmedAt, events: [],
  };
  const getAll = vi.fn().mockResolvedValueOnce([
    createMockDoc('intervalsCalendar', {
      plannedRidesCache: cache,
      confirmedPlannedRides: { valid: confirmation, invalid: { activityId: 'b' } },
    }),
    { get: (field: string) => field === 'verifiedThrough' ? '2026-06-19' : undefined },
  ]).mockResolvedValueOnce([
    createMockDoc('intervalsCalendar', null),
    { get: () => undefined },
  ]);
  const repo = new TrainingRepository({ ...mockDb, getAll } as Firestore);
  expect(await repo.historyIntegrations('default-user')).toEqual({
    calendar: { cache, confirmations: { valid: confirmation } },
    verifiedThrough: '2026-06-19',
  });
  expect(getAll).toHaveBeenCalledTimes(1);
  expect(getAll).toHaveBeenCalledWith(
    expect.objectContaining({ id: 'intervalsCalendar' }),
    expect.objectContaining({ id: 'training' })
  );
  expect(mockDb.collection).toHaveBeenCalledWith('dev_users');
  expect(mockUsersCollection.doc).toHaveBeenCalledWith('default-user');
  expect(await repo.historyIntegrations('default-user')).toEqual({
    calendar: { cache: null, confirmations: {} }, verifiedThrough: '',
  });
});

it('keeps past obligations, cancels future plans only, and never moves verification backwards', async () => {
  const old = {
    providerId: '1',
    date: '2026-06-17',
    title: 'Tempo',
    activityType: 'Ride',
  };
  const upcoming = { ...old, providerId: '2', date: '2026-06-22' };
  const docs = [old, upcoming].map((data) => ({
    id: data.providerId,
    data: () => data,
  }));
  const ref = {
    collection: vi.fn().mockReturnThis(),
    doc: vi.fn().mockReturnThis(),
    where: vi.fn().mockReturnThis(),
    get: vi.fn(async () => ({ docs, get: () => '2026-06-17' })),
  };
  const tx = { ...ref, set: vi.fn() };
  const db = {
    ...ref,
    runTransaction: async (op: (txn: typeof tx) => Promise<void>) => op(tx),
  } as unknown as Firestore;
  const repo = new TrainingRepository(db);
  expect(await repo.history('default-user')).toEqual([old, upcoming]);
  await repo.archive(
    'default-user',
    {
      events: [],
      startDate: '2026-06-15',
      endDate: '2026-06-24',
      fetchedAt: '2026-06-20T14:00:00Z',
    },
    '2026-06-20'
  );
  expect(tx.set).toHaveBeenCalledTimes(2);
  expect(tx.set.mock.calls[0]?.[1]).toMatchObject({
    providerId: '2',
    cancelled: true,
  });
  expect(await repo.verifiedThrough()).toBe('2026-06-17');
  await repo.markVerified('2026-06-16');
  expect(tx.set).toHaveBeenCalledTimes(2);
  await repo.markVerified('2026-06-19');
  expect(tx.set.mock.calls[2]?.[1]).toEqual({ verifiedThrough: '2026-06-19' });
});

it('batches only missing plan IDs and preserves moved, newer and unchanged plans', async () => {
  const fetchedAt = '2026-06-20T14:00:00Z';
  const existing = {
    providerId: '1',
    date: '2026-06-22',
    title: 'Tempo',
    activityType: 'Ride',
  };
  const moved = { ...existing, providerId: '2' };
  const newer = { ...existing, providerId: '3' };
  const added = { ...existing, providerId: '4' };
  const { mockDb, mockCollection, mockDocRef } = createUserScopedFirestoreMocks();
  mockCollection.doc = vi.fn((id = '') => ({
    ...mockDocRef,
    id,
  })) as typeof mockCollection.doc;
  const missing = [
    createMockDoc('2', { ...moved, date: '2026-07-05' }),
    createMockDoc('3', { ...newer, date: '2026-07-06', observedAt: '2026-06-21T14:00:00Z' }),
    createMockDoc('4', null),
  ];
  const tx = {
    get: vi.fn(({ id }: { id?: string }) =>
      id === undefined
        ? createMockQuerySnapshot([{ id: '1', data: existing }])
        : missing.find((doc) => doc.id === id)
    ),
    getAll: vi.fn().mockResolvedValue(missing),
    set: vi.fn(),
  };
  const db = {
    ...mockDb,
    runTransaction: async (op: (txn: typeof tx) => Promise<void>) => op(tx),
  } as unknown as Firestore;
  await new TrainingRepository(db).archive(
    'default-user',
    {
      events: [existing, moved, newer, added],
      startDate: '2026-06-20',
      endDate: '2026-06-24',
      fetchedAt,
    },
    '2026-06-20'
  );

  expect(tx.set.mock.calls.map(([ref, data]) => [ref.id, data])).toEqual([
    ['2', { ...moved, observedAt: fetchedAt }],
    [fetchedAt, { ...moved, observedAt: fetchedAt }],
    ['4', { ...added, observedAt: fetchedAt }],
    [fetchedAt, { ...added, observedAt: fetchedAt }],
  ]);
  expect(tx.get).toHaveBeenCalledTimes(1);
  expect(tx.getAll).toHaveBeenCalledTimes(1);
  expect(tx.getAll).toHaveBeenCalledWith(
    expect.objectContaining({ id: '2' }),
    expect.objectContaining({ id: '3' }),
    expect.objectContaining({ id: '4' })
  );
});
