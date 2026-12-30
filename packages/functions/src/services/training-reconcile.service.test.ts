import { expect, it, vi } from 'vitest';
import { deadline } from './training.service.js';
import { reconcileTraining } from './training-reconcile.service.js';
const mocks = vi.hoisted(() => ({
  calendar: vi.fn(),
  integrations: vi.fn(async () => ({
    verifiedThrough: '2026-06-18',
    calendar: { cache: null, confirmations: {} },
  })),
  tokens: vi.fn(async (): Promise<{ accessToken: string } | null> => ({ accessToken: 'fake' })),
  ftp: vi.fn(async () => null),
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
    historyIntegrations = mocks.integrations;
  },
}));
vi.mock('./firestore-cycling.service.js', () => ({
  getStravaTokens: mocks.tokens,
  getCurrentFTP: mocks.ftp,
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
  const calendar = { cache: null, confirmations: {} };
  mocks.integrations.mockClear().mockResolvedValueOnce({ verifiedThrough: '', calendar });
  mocks.calendar.mockClear();
  mocks.calendar.mockResolvedValue({ status: 'connected', isStale: false });
  mocks.fetch.mockResolvedValue([]);
  await reconcileTraining(new Date('2026-06-21T10:00:00Z'));
  expect(mocks.integrations).toHaveBeenCalledTimes(1);
  expect(mocks.integrations).toHaveBeenCalledWith('default-user');
  expect(mocks.calendar).toHaveBeenCalledTimes(7);
  expect(mocks.calendar).toHaveBeenCalledWith(
    'default-user',
    '2025-12-18',
    '2026-01-17',
    true,
    calendar
  );
  // Every later slice must read back the latest state after the prior writes.
  for (const call of mocks.calendar.mock.calls.slice(1)) expect(call[4]).toBeUndefined();
  expect(mocks.calendar).toHaveBeenLastCalledWith(
    'default-user',
    '2026-06-22',
    '2026-07-05',
    true,
    undefined
  );
});

it('does not read FTP or saved rides until Strava credentials are available', async () => {
  mocks.ftp.mockClear();
  mocks.stored.mockClear();
  mocks.fetch.mockClear();
  mocks.mark.mockClear();
  mocks.calendar.mockResolvedValue({ status: 'connected', isStale: false });
  mocks.tokens.mockResolvedValueOnce(null);

  await expect(reconcileTraining(new Date('2026-06-21T10:00:00Z')))
    .rejects.toThrow('Strava sync unavailable');
  expect(mocks.ftp).not.toHaveBeenCalled();
  expect(mocks.stored).not.toHaveBeenCalled();
  expect(mocks.fetch).not.toHaveBeenCalled();
  expect(mocks.mark).not.toHaveBeenCalled();
});

it('reads FTP and saved rides together but keeps FTP failures first', async () => {
  mocks.fetch.mockClear();
  mocks.mark.mockClear();
  mocks.calendar.mockResolvedValue({ status: 'connected', isStale: false });
  mocks.stored.mockClear().mockRejectedValueOnce(new Error('rides unavailable'));
  mocks.ftp.mockImplementationOnce(async () => {
    await Promise.resolve();
    expect(mocks.stored).toHaveBeenCalledWith('default-user');
    throw new Error('FTP unavailable');
  });

  await expect(reconcileTraining(new Date('2026-06-21T10:00:00Z')))
    .rejects.toThrow('FTP unavailable');
  expect(mocks.fetch).not.toHaveBeenCalled();
  expect(mocks.mark).not.toHaveBeenCalled();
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

it('keeps duplicate order and delegates conflicting facts to the import transaction', async () => {
  const date = '2026-06-19T16:00:00Z';
  const record = { stravaId: 17, date, durationMinutes: 30 };
  mocks.stored.mockResolvedValue([
    { ...record, id: 'z' },
    { ...record, id: 'b', stravaId: 91 },
    { ...record, id: 'a' },
    { ...record, id: 'c', stravaId: 91, durationMinutes: 31 },
  ]);
  mocks.calendar.mockResolvedValue({ status: 'connected', isStale: false });
  mocks.fetch
    .mockResolvedValueOnce([{ id: 17, name: 'Tempo', start_date: date, moving_time: 1800 }])
    .mockResolvedValueOnce([{ id: 91, name: 'Tempo', start_date: date, moving_time: 1800 }])
    .mockResolvedValue([]);
  mocks.update.mockClear().mockResolvedValue(true);
  mocks.create.mockClear();

  await reconcileTraining(new Date('2026-06-21T10:00:00Z'));

  expect(mocks.update.mock.calls.map((call) => call[1])).toEqual(['z', 'a']);
  expect(mocks.create).toHaveBeenCalledTimes(1);
});
