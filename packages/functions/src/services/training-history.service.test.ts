import { beforeEach, expect, it, vi } from 'vitest';
import { autoLink, readTraining } from './training-history.service.js';
const mocks = vi.hoisted(() => ({
  history: vi.fn(),
  integrations: vi.fn(),
  calendar: vi.fn(),
  rides: vi.fn(),
  workouts: vi.fn(),
  vacation: vi.fn(),
  cycles: vi.fn(),
  stretches: vi.fn(),
}));
vi.mock('../firebase.js', () => ({ getFirestoreDb: () => ({}) }));
vi.mock('./vacation.service.js', async (importOriginal) => {
  const actual = await importOriginal<typeof import('./vacation.service.js')>();
  return { ...actual, readVacationProjectionContext: mocks.vacation };
});
vi.mock('../repositories/training.repository.js', () => ({
  TrainingRepository: class {
    history = mocks.history;
    historyIntegrations = mocks.integrations;
  },
}));
vi.mock('../repositories/intervals-calendar.repository.js', () => ({
  IntervalsCalendarRepository: class {
    read = mocks.calendar;
  },
}));
vi.mock('../repositories/index.js', () => {
  class Empty {
    findAll = async () => [];
    findInDateRange = async () => [];
  }
  class Workouts extends Empty {
    findAll = mocks.workouts;
  }
  return {
    WorkoutRepository: Workouts,
    MesocycleRepository: class extends Empty {
      findByStatus = mocks.cycles;
    },
    PlanDayRepository: Empty,
    StretchSessionRepository: class extends Empty {
      findInDateRange = mocks.stretches;
    },
    MeditationSessionRepository: Empty,
    CyclingActivityRepository: class {
      findAllByUser = mocks.rides;
    },
  };
});
beforeEach(() => {
  vi.clearAllMocks();
  mocks.calendar.mockResolvedValue({ cache: null, confirmations: {} });
  mocks.integrations.mockResolvedValue({
    calendar: { cache: null, confirmations: {} }, verifiedThrough: '2026-06-21',
  });
  mocks.cycles.mockResolvedValue([]);
  mocks.stretches.mockResolvedValue([]);
  mocks.workouts.mockReset();
  mocks.workouts.mockResolvedValue([]);
  mocks.vacation.mockReset();
  mocks.vacation.mockResolvedValue({
    snapshot: {
      revision: 0,
      planningDate: '2026-12-29',
      planningTimeZone: 'America/New_York',
      verifiedAt: '2026-12-29T15:00:00.000Z',
      windows: [],
    },
    activatedAtByWindow: {},
  });
});

it('starts independent history reads together but projects every date in the persisted zone', async () => {
  mocks.history.mockResolvedValue([]);
  mocks.rides.mockResolvedValue([
    { id: 'evening', date: '2026-06-24T05:30:00.000Z', durationMinutes: 30 },
  ]);
  mocks.stretches.mockResolvedValue([
    { id: 'stretch', completedAt: '2026-06-24T06:30:00.000Z', totalDurationSeconds: 180 },
  ]);
  mocks.vacation.mockResolvedValue({
    snapshot: { revision: 3, planningTimeZone: 'America/Los_Angeles', windows: [] },
    activatedAtByWindow: {},
  });
  mocks.cycles.mockResolvedValue([
    { id: 'cancelled', status: 'cancelled', updated_at: '2026-06-24T05:00:00.000Z' },
  ]);
  mocks.workouts.mockResolvedValue([
    { id: 'pending', mesocycle_id: 'cancelled', scheduled_date: '2026-06-23', status: 'pending' },
  ]);

  const calendar = readTraining({ from: '2026-06-23', to: '2026-06-23' });
  expect(mocks.vacation).toHaveBeenCalledOnce();
  expect(mocks.workouts).toHaveBeenCalledOnce();
  expect(mocks.cycles).toHaveBeenCalledWith('cancelled');
  expect(mocks.rides).toHaveBeenCalledOnce();
  expect(mocks.stretches).toHaveBeenCalledWith('2026-06-22', '2026-06-24');
  const result = await calendar;
  expect(mocks.integrations).toHaveBeenCalledOnce();
  expect(mocks.calendar).not.toHaveBeenCalled();
  expect(result.summary.verifiedThrough).toBe('2026-06-21');
  expect(result.entries).toMatchObject([
    { id: 'ride-evening', date: '2026-06-23' },
    { id: 'stretch-stretch', date: '2026-06-23' },
  ]);
  expect((await readTraining()).summary).toEqual(result.summary);
  expect(mocks.stretches).toHaveBeenCalledOnce();
});

it('preserves vacation error priority when another history read fails first', async () => {
  mocks.vacation.mockImplementationOnce(async () => {
    await Promise.resolve();
    throw new Error('Invalid policy');
  });
  mocks.integrations.mockRejectedValueOnce(new Error('Integration read failed'));
  mocks.history.mockResolvedValue([]);
  mocks.rides.mockResolvedValue([]);
  await expect(readTraining()).rejects.toThrow('Invalid policy');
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
  expect(mocks.calendar).toHaveBeenCalledWith('default-user');
  expect(mocks.integrations).not.toHaveBeenCalled();
  const history = await readTraining();
  expect(history.entries).toMatchObject([
    { status: 'fulfilled' },
    { id: 'ride-local', planId: '43', credit: 1 },
  ]);
  expect(history.summary.current).toBe(1);
  expect(mocks.rides).toHaveBeenCalledWith('default-user');
});

it('credits a repeated Strava ID once, ignores empty recordings and preserves distinct rides', async () => {
  const ride = {
    date: '2025-06-19T11:00:00Z',
    name: 'Tempo',
    durationMinutes: 30,
  };
  mocks.history.mockResolvedValue([]);
  mocks.rides.mockResolvedValue([
    { ...ride, id: 'a', stravaId: 91 },
    { ...ride, id: 'b', stravaId: 91 },
    { ...ride, id: 'c', stravaId: 92, durationMinutes: 0 },
    { ...ride, id: 'd', stravaId: 93 },
    { ...ride, id: 'e' },
  ]);
  const history = await readTraining();
  expect(history.entries.map((e) => e.id)).toEqual([
    'ride-a',
    'ride-d',
    'ride-e',
  ]);
  expect(history.summary.current).toBe(3);
});

it('projects pending native lifts inside a persisted vacation as paused', async () => {
  mocks.history.mockResolvedValue([]);
  mocks.rides.mockResolvedValue([]);
  mocks.workouts.mockResolvedValue([
    {
      id: 'away-lift',
      mesocycle_id: 'meso',
      plan_day_id: 'day',
      week_number: 2,
      scheduled_date: '2025-06-24',
      status: 'pending',
      started_at: null,
      completed_at: null,
    },
  ]);
  mocks.vacation.mockResolvedValue({
    snapshot: {
      revision: 5,
      planningDate: '2026-12-29',
      planningTimeZone: 'America/New_York',
      verifiedAt: '2026-12-29T15:00:00.000Z',
      windows: [
        {
          id: 'vacation-5',
          startDate: '2025-06-20',
          lastAwayDate: '2025-06-27',
          scopes: ['training'],
        },
      ],
    },
    activatedAtByWindow: { 'vacation-5': '2025-06-20T04:00:00.000Z' },
  });

  const history = await readTraining();
  expect(history.entries).toMatchObject([
    {
      id: 'plan-lift-away-lift',
      status: 'paused',
      credit: 0,
      adherence: 'excluded',
      vacationPause: { windowId: 'vacation-5', revision: 5, scope: 'training' },
    },
  ]);
  expect(history.summary).toMatchObject({ paused: 1, pending: 0, percent: null });
});

it('auto-links eligible unpaused rides before leaving a paused ride unmatched', async () => {
  mocks.history.mockResolvedValue([
    { providerId: 'eligible', date: '2025-06-23', title: 'Threshold', activityType: 'Ride' },
    { providerId: 'paused', date: '2025-06-24', title: 'Threshold', activityType: 'Ride' },
  ]);
  mocks.rides.mockResolvedValue([
    { id: 'local', date: '2025-06-24T15:00:00.000Z', name: 'Threshold', durationMinutes: 45 },
  ]);
  mocks.vacation.mockResolvedValue({
    snapshot: {
      revision: 2,
      planningDate: '2026-12-29',
      planningTimeZone: 'America/New_York',
      verifiedAt: '2026-12-29T15:00:00.000Z',
      windows: [
        {
          id: 'vacation-2',
          startDate: '2025-06-24',
          lastAwayDate: '2025-06-27',
          scopes: ['training'],
        },
      ],
    },
    activatedAtByWindow: { 'vacation-2': '2025-06-24T04:00:00.000Z' },
  });

  const linked = await autoLink('default-user', [
    { providerId: 'eligible', date: '2025-06-23', title: 'Threshold', activityType: 'Ride' },
    { providerId: 'paused', date: '2025-06-24', title: 'Threshold', activityType: 'Ride' },
  ]);
  expect(linked).toEqual([
    expect.objectContaining({ providerId: 'eligible', confirmedActivityId: 'local' }),
    expect.not.objectContaining({ confirmedActivityId: expect.anything() }),
  ]);
});

it('derives activity civil dates in the stored planning time zone', async () => {
  mocks.history.mockResolvedValue([]);
  mocks.rides.mockResolvedValue([
    {
      id: 'late-ride',
      date: '2026-06-24T05:30:00.000Z',
      name: 'Late ride',
      durationMinutes: 30,
    },
  ]);
  mocks.vacation.mockResolvedValue({
    snapshot: {
      revision: 3,
      planningDate: '2026-06-24',
      planningTimeZone: 'America/Los_Angeles',
      verifiedAt: '2026-06-24T15:00:00.000Z',
      windows: [],
    },
    activatedAtByWindow: {},
  });

  const history = await readTraining();

  expect(
    history.entries.find((entry) => entry.id === 'ride-late-ride')?.date
  ).toBe('2026-06-23');
  expect(history.summary.timeZone).toBe('America/Los_Angeles');
});
