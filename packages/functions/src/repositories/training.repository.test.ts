import { it, expect, vi } from 'vitest';
import type { Firestore } from 'firebase-admin/firestore';
import { TrainingRepository } from './training.repository.js';
vi.mock('../firebase.js', () => ({
  getCollectionName: (name: string) => 'dev_' + name,
}));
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
