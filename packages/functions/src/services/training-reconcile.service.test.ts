import { expect, it, vi } from 'vitest';
import { deadline } from './training.service.js';
import { reconcileTraining } from './training-reconcile.service.js';
const mocks = vi.hoisted(() => ({
  calendar: vi.fn(),
  verified: vi.fn(async () => '2026-06-18'),
  mark: vi.fn(),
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
  getCyclingActivities: async () => [],
}));
vi.mock('./strava.service.js', () => ({
  areTokensExpired: () => false,
  fetchStravaActivities: mocks.fetch,
  filterCyclingActivities: () => [],
}));
it('closes Friday at Sunday 6am local only after both sources succeed', async () => {
  const now = new Date('2026-06-21T10:00:00Z');
  expect(deadline(new Date('2026-06-21T09:59:59Z'))).toBe('2026-06-18');
  expect(deadline(now)).toBe('2026-06-19');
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
  mocks.verified.mockResolvedValueOnce('');
  mocks.calendar.mockResolvedValue({ status: 'connected', isStale: false });
  mocks.fetch.mockResolvedValue([]);
  await reconcileTraining(new Date('2026-06-21T10:00:00Z'));
  expect(mocks.calendar).toHaveBeenCalledWith('default-user', '2025-12-18', '2026-01-17', true);
  expect(mocks.calendar).toHaveBeenLastCalledWith('default-user', '2026-06-22', '2026-07-05', true);
});
