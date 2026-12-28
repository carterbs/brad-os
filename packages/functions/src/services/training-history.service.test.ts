import { expect, it, vi } from 'vitest';
import { autoLink, readTraining } from './training-history.service.js';
const mocks = vi.hoisted(() => ({ history: vi.fn(), rides: vi.fn() }));
vi.mock('../firebase.js', () => ({ getFirestoreDb: () => ({}) }));
vi.mock('../repositories/training.repository.js', () => ({
  TrainingRepository: class {
    history = mocks.history;
    verifiedThrough = async () => '2026-06-21';
  },
}));
vi.mock('../repositories/intervals-calendar.repository.js', () => ({
  IntervalsCalendarRepository: class {
    read = async () => ({ cache: null, confirmations: {} });
  },
}));
vi.mock('../repositories/index.js', () => {
  class Empty {
    findAll = async () => [];
    findInDateRange = async () => [];
  }
  return {
    WorkoutRepository: Empty,
    MesocycleRepository: Empty,
    PlanDayRepository: Empty,
    StretchSessionRepository: Empty,
    MeditationSessionRepository: Empty,
    CyclingActivityRepository: class {
      findAllByUser = mocks.rides;
    },
  };
});
it('links a stored ride to exactly the same event on Today and in history', async () => {
  const events = [
    {
      providerId: '43',
      date: '2025-06-19',
      title: 'Threshold',
      activityType: 'Ride',
    },
  ];
  mocks.history.mockResolvedValue(events);
  mocks.rides.mockResolvedValue([
    {
      id: 'local',
      date: '2025-06-20T08:00:00Z',
      name: 'Threshold',
      durationMinutes: 25,
    },
  ]);
  expect(await autoLink('default-user', events)).toMatchObject([
    { confirmedActivityId: 'local' },
  ]);
  const history = await readTraining();
  expect(history.entries).toMatchObject([
    { status: 'fulfilled' },
    { id: 'ride-local', planId: '43', credit: 1 },
  ]);
  expect(history.summary.current).toBe(1);
  expect(mocks.rides).toHaveBeenCalledWith('default-user');
});
