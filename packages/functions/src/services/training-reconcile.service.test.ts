import { expect, it, vi } from 'vitest';
import { deadline } from './training.service.js';
import { reconcileTraining } from './training-reconcile.service.js';
const mocks = vi.hoisted(() => ({
  calendar: vi.fn(),
  verified: vi.fn(async () => '2026-06-18'),
  mark: vi.fn(),
  stored: vi.fn(),
  update: vi.fn(),
  create: vi.fn(),
  fetch: vi.fn(),
}));
vi.mock('../firebase.js', () => ({ getFirestoreDb: () => ({}) }));
vi.mock('./index.js', () => ({
  getIntervalsCalendarService: () => ({ getPlannedRides: mocks.calendar }),
}));
vi.mock('../repositories/training.repository.js', () => ({
  TrainingRepository: class {
    markVerified = mocks.mark;
    verifiedThrough = mocks.verified;
  },
}));
vi.mock('./firestore-cycling.service.js', () => ({
  getStravaTokens: async () => ({ accessToken: 'fake' }),
  getCurrentFTP: async () => null,
  getCyclingActivities: mocks.stored,
  updateCyclingActivity: mocks.update,
  createCyclingActivity: mocks.create,
}));
vi.mock('./strava.service.js', () => ({
  areTokensExpired: () => false,
  fetchStravaActivities: mocks.fetch,
  filterCyclingActivities: (items: unknown[]) => items,
  processStravaActivity: vi.fn(),
}));
it('closes Friday at Sunday 6am local only after both sources succeed', async () => {
  const now = new Date('2026-06-21T10:00:00Z');
  expect(deadline(new Date('2026-06-21T09:59:59Z'))).toBe('2026-06-18');
  expect(deadline(now)).toBe('2026-06-19');
  mocks.stored.mockResolvedValue([]);
  mocks.calendar
    .mockResolvedValueOnce({ status: 'unavailable', isStale: true })
    .mockResolvedValue({ status: 'connected', isStale: false });
  await expect(reconcileTraining(now)).rejects.toThrow();
  mocks.fetch.mockRejectedValueOnce(new Error('offline')).mockResolvedValue([]);
  await expect(reconcileTraining(now)).rejects.toThrow();
  expect(mocks.mark).not.toHaveBeenCalled();
  await reconcileTraining(now);
  expect(mocks.mark).toHaveBeenCalledWith('2026-06-19');
});

it('fills six months of bounded snapshots at first use', async () => {
  mocks.stored.mockResolvedValue([]);
  mocks.verified.mockResolvedValueOnce('');
  mocks.calendar.mockResolvedValue({ status: 'connected', isStale: false });
  mocks.fetch.mockResolvedValue([]);
  await reconcileTraining(new Date('2026-06-21T10:00:00Z'));
  expect(mocks.calendar).toHaveBeenCalledWith(
    'default-user',
    '2025-12-18',
    '2026-01-17',
    true
  );
  expect(mocks.calendar).toHaveBeenLastCalledWith(
    'default-user',
    '2026-06-22',
    '2026-07-05',
    true
  );
});

it('updates only titles on matching legacy copies and never reimports a duplicate', async () => {
  const date = '2026-06-19T16:00:00Z';
  const record = { stravaId: 91, date, durationMinutes: 30 };
  mocks.stored.mockResolvedValue([
    { ...record, id: 'a' },
    { ...record, id: 'b' },
  ]);
  mocks.calendar.mockResolvedValue({ status: 'connected', isStale: false });
  mocks.fetch
    .mockResolvedValueOnce([
      { id: 91, name: 'Tempo', start_date: date, moving_time: 1800 },
    ])
    .mockResolvedValue([]);
  mocks.update.mockResolvedValue(true);
  await reconcileTraining(new Date('2026-06-21T10:00:00Z'));
  expect(mocks.create).not.toHaveBeenCalled();
  for (const id of ['a', 'b'])
    expect(mocks.update).toHaveBeenCalledWith('default-user', id, {
      name: 'Tempo',
    });
});

it('leaves verification alone when a record vanishes during the refresh', async () => {
  const date = '2026-06-19T16:00:00Z';
  mocks.stored.mockResolvedValue([
    { id: 'a', stravaId: 91, date, durationMinutes: 30 },
  ]);
  mocks.calendar.mockResolvedValue({ status: 'connected', isStale: false });
  mocks.fetch.mockResolvedValueOnce([
    { id: 91, name: 'Tempo', start_date: date, moving_time: 1800 },
  ]);
  mocks.update.mockResolvedValueOnce(false);
  mocks.mark.mockClear();
  await expect(
    reconcileTraining(new Date('2026-06-21T10:00:00Z'))
  ).rejects.toThrow('Ride changed');
  expect(mocks.mark).not.toHaveBeenCalled();
});
