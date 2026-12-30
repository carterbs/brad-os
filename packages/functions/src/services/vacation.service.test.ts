import type { Transaction } from 'firebase-admin/firestore';
import { describe, expect, it, vi } from 'vitest';
import type {
  VacationChangeCommand,
  VacationPolicyRecord,
  VacationSnapshot,
  VacationWindow,
} from '../types/vacation.js';
import type { VacationRepository } from '../repositories/vacation.repository.js';
import {
  inclusiveCalendarDays,
  isPaused,
  mealWeekMask,
  mutateVacation,
  offsetCalendarDay,
  planVacationChange,
  planningDateInZone,
  previewVacationChange,
  readVacationProjectionContext,
  readVacationSnapshot,
  startOfPlanningDay,
  trainingEligibility,
  vacationPauseForDate,
  vacationPhase,
  weekStartForDate,
} from './vacation.service.js';

const zone = 'America/New_York';
const now = new Date('2027-01-15T15:00:00.000Z');

function context(overrides: Partial<{
  planningDate: string;
  planningTimeZone: string;
  now: string;
  newWindowId: () => string;
}> = {}) {
  return {
    planningDate: '2027-01-15',
    planningTimeZone: zone,
    now: now.toISOString(),
    newWindowId: () => 'window-new',
    ...overrides,
  };
}

function window(overrides: Partial<VacationWindow> = {}): VacationWindow {
  return {
    id: 'window-1',
    startDate: '2027-01-16',
    lastAwayDate: '2027-01-24',
    scopes: ['training', 'meals'],
    ...overrides,
  };
}

function snapshot(windows: VacationWindow[] = [window()], revision = 3): VacationSnapshot {
  return {
    revision,
    planningDate: '2027-01-20',
    planningTimeZone: zone,
    verifiedAt: now.toISOString(),
    windows,
  };
}

function createCommand(overrides: Partial<VacationChangeCommand> = {}): VacationChangeCommand {
  return {
    action: 'create',
    startDate: '2027-01-16',
    lastAwayDate: '2027-01-24',
    scopes: ['meals', 'training'],
    ...overrides,
  };
}

function fakeRepository(initial: VacationSnapshot | VacationPolicyRecord | null = null) {
  const repository = {
    read: vi.fn().mockResolvedValue(initial),
    readInTransaction: vi.fn().mockResolvedValue(initial),
    readReceiptInTransaction: vi.fn().mockResolvedValue(null),
    runTransaction: vi.fn(async (callback: (transaction: Transaction) => Promise<unknown>) =>
      callback({} as Transaction)
    ),
    lockWorkoutsInRange: vi.fn().mockResolvedValue(undefined),
    writePolicy: vi.fn(),
    writeReceipt: vi.fn(),
    writeAudit: vi.fn(),
  };
  return repository;
}

function policy(
  windows: VacationWindow[],
  revision = 3,
  activatedAt = '2027-01-10T15:00:00.000Z'
): VacationPolicyRecord {
  return {
    revision,
    planningTimeZone: zone,
    windows: windows.map((item) => ({ ...item, activatedAt })),
    createdAt: activatedAt,
    updatedAt: activatedAt,
  };
}

describe('vacation calendar policy', () => {
  it('reuses formatters across planning dates without mixing zones or DST offsets', () => {
    const instant = new Date('2027-03-14T05:30:00.000Z');
    const west = 'America/Los_Angeles';
    const east = 'Asia/Kathmandu';
    expect(planningDateInZone(instant, west)).toBe('2027-03-13');
    expect(planningDateInZone(instant, east)).toBe('2027-03-14');
    const OriginalFormatter = Intl.DateTimeFormat;
    const formatter = vi.spyOn(Intl, 'DateTimeFormat')
      .mockImplementation((...args) => Reflect.construct(OriginalFormatter, args));
    try {
      expect(startOfPlanningDay('2027-03-14', west).toISOString()).toBe('2027-03-14T08:00:00.000Z');
      expect(startOfPlanningDay('2027-03-14', east).toISOString()).toBe('2027-03-13T18:15:00.000Z');
      expect(startOfPlanningDay('2027-03-15', west).toISOString()).toBe('2027-03-15T07:00:00.000Z');
      expect(formatter).not.toHaveBeenCalled();
    } finally {
      formatter.mockRestore();
    }
  });

  it('keeps invalid time-zone errors distinct from invalid date errors', () => {
    expect(() => planningDateInZone(now, 'Invalid/Zone')).toThrow(RangeError);
    expect(() => startOfPlanningDay('2027-01-25', 'Invalid/Zone'))
      .toThrow('Vacation planning time zone is invalid');
    expect(() => startOfPlanningDay('broken-date', 'Invalid/Zone'))
      .toThrow('Vacation dates must use valid YYYY-MM-DD calendar dates');
  });

  it('derives the planning date in the home zone across travel and DST', () => {
    expect(planningDateInZone(new Date('2027-01-25T00:30:00.000Z'), zone)).toBe('2027-01-24');
    expect(planningDateInZone(new Date('2027-01-25T05:00:00.000Z'), zone)).toBe('2027-01-25');
    expect(startOfPlanningDay('2027-01-16', zone).toISOString()).toBe('2027-01-16T05:00:00.000Z');
    expect(startOfPlanningDay('2027-03-14', zone).toISOString()).toBe('2027-03-14T05:00:00.000Z');
    expect(startOfPlanningDay('2027-03-15', zone).toISOString()).toBe('2027-03-15T04:00:00.000Z');
    expect(startOfPlanningDay('2027-11-07', zone).toISOString()).toBe('2027-11-07T04:00:00.000Z');
    expect(startOfPlanningDay('2027-11-08', zone).toISOString()).toBe('2027-11-08T05:00:00.000Z');
    expect(startOfPlanningDay('2028-02-29', zone).toISOString()).toBe('2028-02-29T05:00:00.000Z');
    expect(offsetCalendarDay('2028-02-28', 1)).toBe('2028-02-29');
    expect(offsetCalendarDay('2028-02-29', 1)).toBe('2028-03-01');
    expect(inclusiveCalendarDays('2027-01-16', '2027-01-24')).toBe(9);
  });

  it('evaluates inclusive dates and separate scopes, then returns automatically', () => {
    const state = snapshot([
      window({ id: 'both', startDate: '2027-01-16', lastAwayDate: '2027-01-20' }),
      window({ id: 'meals-only', startDate: '2027-01-21', lastAwayDate: '2027-01-24', scopes: ['meals'] }),
    ]);

    expect(isPaused(state, '2027-01-15', 'training')).toBe(false);
    expect(isPaused(state, '2027-01-16', 'training')).toBe(true);
    expect(isPaused(state, '2027-01-20', 'meals')).toBe(true);
    expect(isPaused(state, '2027-01-21', 'training')).toBe(false);
    expect(isPaused(state, '2027-01-21', 'meals')).toBe(true);
    expect(isPaused(state, '2027-01-25', 'meals')).toBe(false);
    expect(vacationPhase(state, '2027-01-15')).toBe('upcoming');
    expect(vacationPhase(state, '2027-01-16')).toBe('active');
    expect(vacationPhase(state, '2027-01-24')).toBe('active');
    expect(vacationPhase(state, '2027-01-25')).toBe('returned');
    expect(vacationPhase(snapshot([]), '2027-01-15')).toBe('off');
  });

  it('exposes effective training eligibility and pause revision metadata', () => {
    const state = snapshot();
    expect(trainingEligibility(state, '2027-01-16')).toMatchObject({
      eligible: false,
      pause: {
        windowId: 'window-1',
        revision: 3,
        scope: 'training',
        activatedAt: '2027-01-16T05:00:00.000Z',
      },
    });
    expect(trainingEligibility(state, '2027-01-15')).toEqual({ eligible: true, pause: null });
    expect(vacationPauseForDate(state, '2027-01-16', 'meals')).toMatchObject({
      windowId: 'window-1',
      revision: 3,
      scope: 'meals',
    });
  });

  it('builds Monday meal masks with the authoritative policy revision', () => {
    const state = snapshot();
    expect(weekStartForDate('2027-01-16')).toBe('2027-01-11');
    expect(weekStartForDate('2027-01-18')).toBe('2027-01-18');
    expect(mealWeekMask(state, '2027-01-11')).toEqual({
      weekStart: '2027-01-11',
      policyRevision: 3,
      awayDayIndices: [5, 6],
    });
    expect(mealWeekMask(state, '2027-01-18')).toEqual({
      weekStart: '2027-01-18',
      policyRevision: 3,
      awayDayIndices: [0, 1, 2, 3, 4, 5, 6],
    });
    expect(mealWeekMask(state, '2027-01-25').awayDayIndices).toEqual([]);
  });

  it('plans create, same-day, adjacent, and scoped windows with calendar dates', () => {
    const created = planVacationChange([], createCommand(), context());
    expect(created.windowsAfter).toEqual([
      {
        id: 'window-new',
        startDate: '2027-01-16',
        lastAwayDate: '2027-01-24',
        scopes: ['training', 'meals'],
      },
    ]);
    expect(created.targetWindow?.id).toBe('window-new');

    const sameDay = planVacationChange(
      [],
      createCommand({ startDate: '2027-01-20', lastAwayDate: '2027-01-20' }),
      context()
    );
    expect(inclusiveCalendarDays('2027-01-20', '2027-01-20')).toBe(1);
    expect(sameDay.windowsAfter[0]?.lastAwayDate).toBe('2027-01-20');

    const adjacent = planVacationChange(
      [window({ lastAwayDate: '2027-01-24' })],
      createCommand({ startDate: '2027-01-25', lastAwayDate: '2027-01-26', scopes: ['training'] }),
      context({ newWindowId: () => 'window-2' })
    );
    expect(adjacent.windowsAfter.map((item) => item.id)).toEqual(['window-1', 'window-2']);
  });

  it('rejects reversed, past, empty-scope, and overlapping windows', () => {
    expect(() =>
      planVacationChange([], createCommand({ startDate: '2027-01-24', lastAwayDate: '2027-01-16' }), context())
    ).toThrow('Vacation dates must be ordered');
    expect(() =>
      planVacationChange([], createCommand({ startDate: '2027-01-14' }), context())
    ).toThrow('Vacation cannot start before the planning date');
    expect(() =>
      planVacationChange([], createCommand({ scopes: [] }), context())
    ).toThrow('At least one vacation scope is required');
    expect(() =>
      planVacationChange(
        [window()],
        createCommand({ startDate: '2027-01-20', lastAwayDate: '2027-01-22' }),
        context()
      )
    ).toThrow('overlaps an existing vacation');
  });

  it('splits active scope changes at the effective date while preserving earlier days', () => {
    const plan = planVacationChange(
      [window()],
      {
        action: 'update',
        windowId: 'window-1',
        scopes: ['meals'],
        effectiveDate: '2027-01-21',
      },
      context({ planningDate: '2027-01-20', newWindowId: () => 'window-future' })
    );

    expect(plan.windowsAfter).toEqual([
      { id: 'window-1', startDate: '2027-01-16', lastAwayDate: '2027-01-20', scopes: ['training', 'meals'] },
      { id: 'window-future', startDate: '2027-01-21', lastAwayDate: '2027-01-24', scopes: ['meals'] },
    ]);
    const state = snapshot(plan.windowsAfter);
    expect(isPaused(state, '2027-01-20', 'training')).toBe(true);
    expect(isPaused(state, '2027-01-21', 'training')).toBe(false);
    expect(isPaused(state, '2027-01-21', 'meals')).toBe(true);
  });

  it('extends and ends active windows only from the effective date', () => {
    const extended = planVacationChange(
      [window()],
      { action: 'update', windowId: 'window-1', lastAwayDate: '2027-01-27', effectiveDate: '2027-01-21' },
      context({ planningDate: '2027-01-20' })
    );
    expect(extended.windowsAfter).toHaveLength(1);
    expect(extended.windowsAfter[0]?.lastAwayDate).toBe('2027-01-27');
    expect(isPaused(snapshot(extended.windowsAfter), '2027-01-27', 'training')).toBe(true);

    const tomorrow = planVacationChange(
      [window()],
      { action: 'cancel', windowId: 'window-1' },
      context({ planningDate: '2027-01-20' })
    );
    expect(tomorrow.effectiveDate).toBe('2027-01-21');
    expect(tomorrow.windowsAfter).toEqual([
      { id: 'window-1', startDate: '2027-01-16', lastAwayDate: '2027-01-20', scopes: ['training', 'meals'] },
    ]);

    const today = planVacationChange(
      [window()],
      { action: 'cancel', windowId: 'window-1', effectiveDate: '2027-01-20' },
      context({ planningDate: '2027-01-20' })
    );
    expect(today.windowsAfter[0]?.lastAwayDate).toBe('2027-01-19');
  });

  it('removes future windows on cancel and rejects historic mutation', () => {
    const cancelled = planVacationChange(
      [window()],
      { action: 'cancel', windowId: 'window-1', effectiveDate: '2027-01-15' },
      context()
    );
    expect(cancelled.windowsAfter).toEqual([]);
    expect(cancelled.targetWindow).toBeNull();

    expect(() =>
      planVacationChange(
        [window({ startDate: '2026-12-01', lastAwayDate: '2026-12-05' })],
        { action: 'cancel', windowId: 'window-1' },
        context()
      )
    ).toThrow('Historic vacation windows cannot be changed');
  });
});

describe('vacation mutation service', () => {
  it('returns the current verified snapshot when no policy exists', async () => {
    const repository = fakeRepository(null);
    const result = await readVacationSnapshot({
      repository: repository as unknown as VacationRepository,
      now,
    });
    expect(result).toEqual({
      revision: 0,
      planningDate: '2027-01-15',
      planningTimeZone: zone,
      verifiedAt: now.toISOString(),
      windows: [],
    });
  });

  it('returns the saved activation instants separately from the public snapshot shape', async () => {
    const repository = fakeRepository(null);
    repository.read.mockResolvedValue(policy([window()], 3, '2027-01-16T16:00:00.000Z'));

    const result = await readVacationProjectionContext({
      repository: repository as unknown as VacationRepository,
      now: new Date('2027-01-18T15:00:00.000Z'),
    });

    expect(result.snapshot.windows).toEqual([window()]);
    expect(result.activatedAtByWindow).toEqual({ 'window-1': '2027-01-16T16:00:00.000Z' });
    expect('activatedAt' in (result.snapshot.windows[0] ?? {})).toBe(false);
  });

  it('previews affected unresolved lifts, covered rides, in-progress continuation and meal masks', async () => {
    const repository = fakeRepository(null);
    const listWorkouts = vi.fn().mockResolvedValue({
      pending: [
        {
          id: 'lift-away-1',
          mesocycle_id: 'm',
          plan_day_id: 'd',
          week_number: 1,
          scheduled_date: '2027-01-16',
          status: 'pending',
          started_at: null,
          completed_at: null,
        },
        {
          id: 'lift-away-2',
          mesocycle_id: 'm',
          plan_day_id: 'd',
          week_number: 1,
          scheduled_date: '2027-01-18',
          status: 'pending',
          started_at: null,
          completed_at: null,
        },
      ],
      inProgress: [
        {
          id: 'active-lift',
          mesocycle_id: 'm',
          plan_day_id: 'd',
          week_number: 1,
          scheduled_date: '2027-01-15',
          status: 'in_progress',
          started_at: '2027-01-15T15:00:00.000Z',
          completed_at: null,
        },
      ],
    });
    const readRides = vi.fn().mockResolvedValue({
      events: [
        { providerId: 'ride-1', date: '2027-01-16', title: 'Threshold', activityType: 'Ride' },
        { providerId: 'ride-2', date: '2027-01-18', title: 'Endurance', activityType: 'Ride' },
        { providerId: 'outside', date: '2027-01-25', title: 'Outside', activityType: 'Ride' },
      ],
      cache: {
        startDate: '2027-01-15',
        endDate: '2027-01-25',
        fetchedAt: '2027-01-15T14:00:00.000Z',
        events: [],
      },
      verifiedThrough: '',
    });

    const result = await previewVacationChange(createCommand(), {
      repository: repository as unknown as VacationRepository,
      now,
      newWindowId: () => 'window-1',
      previewSources: { listWorkouts, readRides },
    });

    expect(result).toMatchObject({
      revision: 0,
      days: 9,
      returnDate: '2027-01-25',
      phaseBefore: 'off',
      phaseAfter: 'upcoming',
      targetWindow: { id: 'window-1' },
      training: {
        liftCoverage: 'complete',
        liftIds: ['lift-away-1', 'lift-away-2'],
        rideIds: ['ride-1', 'ride-2'],
        inProgressWorkoutIds: ['active-lift'],
        rideCoverage: { status: 'complete', unknownDates: [] },
      },
      meals: {
        weeks: [
          { weekStart: '2027-01-11', awayDayIndices: [5, 6] },
          { weekStart: '2027-01-18', awayDayIndices: [0, 1, 2, 3, 4, 5, 6] },
        ],
      },
    });
    expect(result.training.changedDates).toHaveLength(9);
    expect(result.meals.changedDates).toHaveLength(9);
    expect(repository.writePolicy).not.toHaveBeenCalled();
    expect(repository.writeReceipt).not.toHaveBeenCalled();
  });

  it('reports partial ride coverage instead of treating unknown dates as no commitments', async () => {
    const repository = fakeRepository(null);
    const result = await previewVacationChange(createCommand(), {
      repository: repository as unknown as VacationRepository,
      now,
      newWindowId: () => 'window-1',
      previewSources: {
        listWorkouts: async () => ({ pending: [], inProgress: [] }),
        readRides: async () => ({
          events: [
            { providerId: 'covered-ride', date: '2027-01-16', title: 'Threshold', activityType: 'Ride' },
            { providerId: 'unknown-ride', date: '2027-01-20', title: 'Tempo', activityType: 'Ride' },
          ],
          cache: {
            startDate: '2027-01-16',
            endDate: '2027-01-17',
            fetchedAt: '2027-01-15T14:00:00.000Z',
            events: [],
          },
          verifiedThrough: '',
        }),
      },
    });

    expect(result.training.rideCoverage.status).toBe('partial');
    expect(result.training.rideCoverage.unknownDates).toEqual([
      '2027-01-18',
      '2027-01-19',
      '2027-01-20',
      '2027-01-21',
      '2027-01-22',
      '2027-01-23',
      '2027-01-24',
    ]);
    expect(result.training.rideIds).toEqual(['covered-ride']);
  });

  it('marks failed count sources as unknown rather than empty commitments', async () => {
    const repository = fakeRepository(null);
    const result = await previewVacationChange(createCommand(), {
      repository: repository as unknown as VacationRepository,
      now,
      newWindowId: () => 'window-1',
      previewSources: {
        listWorkouts: async () => {
          throw new Error('workout read failed');
        },
        readRides: async () => {
          throw new Error('provider read failed');
        },
      },
    });

    expect(result.training.liftCoverage).toBe('unknown');
    expect(result.training.rideCoverage.status).toBe('unknown');
    expect(result.training.rideCoverage.unknownDates).toHaveLength(9);
    expect(result.training.liftIds).toEqual([]);
    expect(result.training.rideIds).toEqual([]);
  });

  it('persists policy, receipt, audit, and workout locks in one transaction', async () => {
    const repository = fakeRepository(null);
    const result = await mutateVacation(
      {
        action: 'create',
        expectedRevision: 0,
        mutationId: 'mutation-1',
        startDate: '2027-01-16',
        lastAwayDate: '2027-01-24',
        scopes: ['training', 'meals'],
      },
      {
        repository: repository as unknown as VacationRepository,
        now,
        newWindowId: () => 'window-1',
      }
    );

    expect(result.revision).toBe(1);
    expect(result.windows).toEqual([window()]);
    expect(repository.lockWorkoutsInRange).toHaveBeenCalledWith(expect.anything(), '2027-01-16', '2027-01-24');
    expect(repository.writePolicy).toHaveBeenCalledOnce();
    expect(repository.writePolicy.mock.calls[0]?.[2]).toMatchObject({
      windows: [{ id: 'window-1', activatedAt: '2027-01-16T05:00:00.000Z' }],
    });
    expect(repository.writeReceipt).toHaveBeenCalledWith(
      expect.anything(),
      'default-user',
      expect.objectContaining({ revision: 1, mutationId: 'mutation-1' })
    );
    expect(repository.writeAudit).toHaveBeenCalledOnce();
  });

  it('records the actual save instant when a vacation starts on the planning date', async () => {
    const repository = fakeRepository(null);
    await mutateVacation(
      {
        action: 'create',
        expectedRevision: 0,
        mutationId: 'mutation-today',
        startDate: '2027-01-15',
        lastAwayDate: '2027-01-15',
        scopes: ['training'],
      },
      {
        repository: repository as unknown as VacationRepository,
        now,
        newWindowId: () => 'window-today',
      }
    );

    expect(repository.writePolicy.mock.calls[0]?.[2]).toMatchObject({
      windows: [{ id: 'window-today', activatedAt: now.toISOString() }],
    });
  });

  it('replays the original receipt for a duplicate mutation id without writing twice', async () => {
    const repository = fakeRepository(null);
    const saved = {
      ...snapshot([window()], 1),
      planningDate: '2027-01-15',
      verifiedAt: now.toISOString(),
    };
    repository.readReceiptInTransaction.mockResolvedValue({
      revision: 1,
      mutationId: 'mutation-1',
      action: 'create',
      fingerprint: JSON.stringify({
        action: 'create',
        startDate: '2027-01-16',
        lastAwayDate: '2027-01-24',
        scopes: ['training', 'meals'],
      }),
      snapshot: saved,
    });

    const result = await mutateVacation(
      {
        action: 'create',
        expectedRevision: 0,
        mutationId: 'mutation-1',
        startDate: '2027-01-16',
        lastAwayDate: '2027-01-24',
        scopes: ['meals', 'training'],
      },
      { repository: repository as unknown as VacationRepository, now }
    );

    expect(result).toEqual(saved);
    expect(repository.writePolicy).not.toHaveBeenCalled();
    expect(repository.writeReceipt).not.toHaveBeenCalled();
  });

  it('rejects a reused mutation id when the request payload differs', async () => {
    const repository = fakeRepository(null);
    repository.readReceiptInTransaction.mockResolvedValue({
      revision: 1,
      mutationId: 'mutation-1',
      action: 'create',
      fingerprint: JSON.stringify({
        action: 'create',
        startDate: '2027-01-16',
        lastAwayDate: '2027-01-24',
        scopes: ['training', 'meals'],
      }),
      snapshot: snapshot([window()], 1),
    });

    await expect(
      mutateVacation(
        {
          action: 'create',
          expectedRevision: 0,
          mutationId: 'mutation-1',
          startDate: '2027-01-16',
          lastAwayDate: '2027-01-24',
          scopes: ['training'],
        },
        { repository: repository as unknown as VacationRepository, now }
      )
    ).rejects.toMatchObject({ statusCode: 409, code: 'CONFLICT' });
    expect(repository.writePolicy).not.toHaveBeenCalled();
    expect(repository.writeReceipt).not.toHaveBeenCalled();
  });

  it('preserves the same-day activation instant when an active window is extended', async () => {
    const todayWindow = window({ startDate: '2027-01-15', lastAwayDate: '2027-01-15' });
    const repository = fakeRepository(policy([todayWindow], 3, now.toISOString()));

    await mutateVacation(
      {
        action: 'update',
        windowId: 'window-1',
        lastAwayDate: '2027-01-16',
        expectedRevision: 3,
        mutationId: 'mutation-extend-today',
      },
      { repository: repository as unknown as VacationRepository, now }
    );

    expect(repository.writePolicy.mock.calls[0]?.[2]).toMatchObject({
      windows: [
        {
          id: 'window-1',
          startDate: '2027-01-15',
          lastAwayDate: '2027-01-16',
          activatedAt: now.toISOString(),
        },
      ],
    });
  });

  it('rejects a stale revision with the latest verified snapshot in details', async () => {
    const current = snapshot([window()], 3);
    const repository = fakeRepository(current);

    await expect(
      mutateVacation(
        {
          action: 'update',
          windowId: 'window-1',
          scopes: ['training'],
          expectedRevision: 2,
          mutationId: 'mutation-stale',
        },
        { repository: repository as unknown as VacationRepository, now }
      )
    ).rejects.toMatchObject({
      statusCode: 409,
      code: 'CONFLICT',
      details: { currentRevision: 3, snapshot: { revision: 3 } },
    });
    expect(repository.writePolicy).not.toHaveBeenCalled();
  });
});
