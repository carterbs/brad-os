import { describe, expect, it } from 'vitest';
import { calculateTraining, dayAt, matchRides } from './training.service.js';
import type { Session, TrainingPlan } from '../types/training.js';
import type { VacationSnapshot } from '../types/vacation.js';

const fri = '2026-06-19';
const sat = '2026-06-20';
const sun = '2026-06-21';
const plan: TrainingPlan = {
  id: 'p',
  kind: 'ride',
  name: 'Threshold 4x8',
  date: fri,
  minutes: 45,
};
const ride: Session = {
  id: 'r',
  kind: 'ride',
  name: 'Zwift - Threshold 4x8',
  date: sat,
  minutes: 45,
};
const lift: Session = {
  id: 'l',
  kind: 'lift',
  name: 'Lower',
  date: '2026-06-18',
};
function score(
  sessions: Session[],
  plans: TrainingPlan[] = [plan],
  verifiedThrough = fri,
  vacation: VacationSnapshot | null = null
) {
  return calculateTraining({
    plans,
    sessions,
    today: sun,
    verifiedThrough,
    closedThrough: fri,
    vacation,
  });
}

const vacation: VacationSnapshot = {
  revision: 4,
  planningDate: '2027-01-24',
  planningTimeZone: 'America/New_York',
  verifiedAt: '2027-01-24T15:00:00.000Z',
  windows: [
    {
      id: 'vacation-1',
      startDate: '2027-01-16',
      lastAwayDate: '2027-01-24',
      scopes: ['training', 'meals'],
    },
  ],
};

describe('Training history', () => {
  it('includes all activities and credits only lifts and rides', () => {
    const data = score(
      [
        lift,
        { ...ride, date: lift.date },
        { ...lift, id: 's', kind: 'stretch' },
        { ...lift, id: 'm', kind: 'meditation' },
      ],
      [lift]
    );
    expect(data.summary).toMatchObject({
      current: 2,
      best: 2,
      completed: 1,
      resolved: 1,
      percent: 100,
    });
    expect(data.entries.map((e) => e.credit).sort()).toEqual([0, 0, 1, 1]);
  });
  it('holds while offline, resets after verification, then repairs on late import', () => {
    expect(score([lift], [plan], '').summary).toMatchObject({
      current: 1,
      pending: 1,
      percent: null,
    });
    expect(score([lift]).summary).toMatchObject({
      current: 0,
      best: 1,
      percent: 0,
    });
    const result = score([lift, ride, ride]);
    expect(result.summary).toMatchObject({
      current: 2,
      best: 2,
      completed: 1,
      resolved: 1,
    });
    expect(result.entries.find((e) => e.id === ride.id)).toMatchObject({
      date: sat,
      scheduledDate: fri,
      credit: 1,
    });
    expect(score([lift, { ...ride, date: sun }]).summary).toMatchObject({
      current: 1,
      completed: 0,
      resolved: 1,
    });
  });
  it('matches unique names before duration and avoids ties and double spending', () => {
    const other = { ...plan, id: 'p2', name: 'Hill ride' };
    expect(matchRides([plan, other], [ride]).get('p')?.id).toBe('r');
    expect(
      matchRides([plan, other], [{ ...ride, name: 'Morning ride' }]).size
    ).toBe(0);
    expect(matchRides([plan], [{ ...ride, name: 'Morning ride' }]).size).toBe(
      1
    );
    expect(matchRides([plan], [ride, { ...ride, id: 't' }]).size).toBe(0);
    expect(
      matchRides([plan, { ...plan, date: sat, id: 'second' }], [ride]).get(
        'second'
      )?.id
    ).toBe('r');
    expect(
      matchRides([plan, { ...other, confirmedId: 'r' }], [ride]).get('p2')?.id
    ).toBe('r');
  });
  it('uses scheduled local dates across DST and a 28 day inclusive denominator', () => {
    expect(dayAt(new Date('2026-03-08T04:30:00Z'))).toBe('2026-03-07');
    expect(dayAt(new Date('2026-03-09T04:30:00Z'))).toBe('2026-03-09');
    const old = { ...plan, date: '2026-05-24', id: 'old' };
    expect(score([ride], [old, plan]).summary.percent).toBe(100);
    expect(
      score([ride], [{ ...old, date: '2026-05-25' }, plan]).summary.percent
    ).toBe(50);
  });
  it('holds at an unresolved gap without discarding later completions', () => {
    expect(
      score([lift, { ...lift, id: 'l2', date: sun }], [plan], '').summary
        .current
    ).toBe(1);
    expect(
      score([lift, { ...lift, id: 'l2', date: sun }, ride]).summary.current
    ).toBe(3);
  });

  it('projects paused plans as neutral with no denominator and preserves the prior streak after return', () => {
    const prior: TrainingPlan = {
      id: 'lift-prior',
      kind: 'lift',
      name: 'Upper',
      date: '2027-01-15',
    };
    const priorSession: Session = { ...prior, id: 'lift-prior', time: '2027-01-15T15:00:00.000Z' };
    const paused: TrainingPlan = {
      id: 'lift-away',
      kind: 'lift',
      name: 'Lower',
      date: '2027-01-18',
    };
    const result = calculateTraining({
      plans: [prior, paused],
      sessions: [priorSession],
      today: '2027-01-25',
      closedThrough: '2027-01-23',
      verifiedThrough: '2027-01-23',
      vacation,
    });

    expect(result.summary).toMatchObject({
      current: 1,
      completed: 1,
      resolved: 1,
      pending: 0,
      paused: 1,
      percent: 100,
    });
    expect(result.entries.find((entry) => entry.id === 'plan-lift-away')).toMatchObject({
      status: 'paused',
      adherence: 'excluded',
      credit: 0,
      reason: 'Paused for vacation',
      vacationPause: { windowId: 'vacation-1', revision: 4, scope: 'training' },
    });
  });

  it('returns a null adherence percent when every obligation is paused', () => {
    const paused: TrainingPlan = {
      id: 'lift-only',
      kind: 'lift',
      name: 'Lower',
      date: '2027-01-18',
    };
    const result = calculateTraining({
      plans: [paused],
      sessions: [],
      today: '2027-01-25',
      closedThrough: '2027-01-23',
      verifiedThrough: '2027-01-23',
      vacation,
    });
    expect(result.summary).toMatchObject({
      current: 0,
      completed: 0,
      resolved: 0,
      pending: 0,
      paused: 1,
      percent: null,
    });
  });

  it('keeps a voluntary paused lift and neutral obligation without double credit', () => {
    const paused: TrainingPlan = {
      id: 'lift-away',
      kind: 'lift',
      name: 'Lower',
      date: '2027-01-18',
    };
    const actual: Session = {
      id: 'lift-away',
      kind: 'lift',
      name: 'Lower',
      date: '2027-01-19',
      time: '2027-01-19T15:00:00.000Z',
    };
    const result = calculateTraining({
      plans: [paused],
      sessions: [actual],
      today: '2027-01-25',
      closedThrough: '2027-01-23',
      verifiedThrough: '2027-01-23',
      vacation,
    });

    const actualEntry = result.entries.find((entry) => entry.id === 'lift-away');
    const planEntry = result.entries.find((entry) => entry.id === 'plan-lift-away');
    expect(actualEntry).toMatchObject({
      status: 'completed',
      adherence: 'excluded',
      credit: 1,
      date: '2027-01-19',
    });
    expect(planEntry).toMatchObject({ status: 'paused', credit: 0, adherence: 'excluded' });
    expect(result.entries.reduce((sum, entry) => sum + entry.credit, 0)).toBe(1);
    expect(result.summary).toMatchObject({ resolved: 0, percent: null, current: 1 });
  });

  it('preserves a start before policy activation on the boundary day', () => {
    const preStarted: TrainingPlan = {
      id: 'lift-early',
      kind: 'lift',
      name: 'Upper',
      date: '2027-01-16',
      startedAt: '2027-01-16T04:30:00.000Z',
    };
    const completed: Session = {
      id: 'lift-early',
      kind: 'lift',
      name: 'Upper',
      date: '2027-01-16',
      time: '2027-01-16T06:00:00.000Z',
    };
    const result = calculateTraining({
      plans: [preStarted],
      sessions: [completed],
      today: '2027-01-16',
      closedThrough: '2027-01-14',
      verifiedThrough: '2027-01-16',
      vacation,
      vacationActivations: { 'vacation-1': '2027-01-16T05:00:00.000Z' },
    });
    expect(result.entries).toMatchObject([
      { id: 'lift-early', status: 'completed', adherence: 'completed', credit: 1 },
    ]);
    expect(result.entries.some((entry) => entry.status === 'paused')).toBe(false);
  });

  it('keeps a same-day ride completed before policy activation on the normal path', () => {
    const sameDay: TrainingPlan = {
      id: 'ride-today',
      kind: 'ride',
      name: 'Threshold',
      date: '2027-01-16',
    };
    const actual: Session = {
      id: 'ride-today-actual',
      kind: 'ride',
      name: 'Threshold',
      date: '2027-01-16',
      time: '2027-01-16T13:00:00.000Z',
    };
    const result = calculateTraining({
      plans: [sameDay],
      sessions: [actual],
      today: '2027-01-16',
      closedThrough: '2027-01-14',
      verifiedThrough: '2027-01-16',
      vacation,
      vacationActivations: { 'vacation-1': '2027-01-16T15:00:00.000Z' },
    });

    expect(result.entries).toMatchObject([
      {
        id: 'ride-today-actual',
        planId: 'ride-today',
        status: 'completed',
        adherence: 'completed',
        scheduledDate: '2027-01-16',
        credit: 1,
      },
    ]);
    expect(result.summary).toMatchObject({ completed: 1, resolved: 1, paused: 0, percent: 100 });
  });

  it('keeps a same-day ride completed after activation neutral', () => {
    const paused: TrainingPlan = {
      id: 'ride-late',
      kind: 'ride',
      name: 'Threshold',
      date: '2027-01-16',
    };
    const actual: Session = {
      id: 'ride-late-actual',
      kind: 'ride',
      name: 'Threshold',
      date: '2027-01-16',
      time: '2027-01-16T16:00:00.000Z',
    };
    const result = calculateTraining({
      plans: [paused],
      sessions: [actual],
      today: '2027-01-16',
      closedThrough: '2027-01-16',
      verifiedThrough: '2027-01-16',
      vacation,
      vacationActivations: { 'vacation-1': '2027-01-16T15:00:00.000Z' },
    });

    expect(result.entries.find((entry) => entry.id === 'plan-ride-late')).toMatchObject({
      status: 'paused',
      credit: 0,
      adherence: 'excluded',
    });
    expect(result.entries.find((entry) => entry.id === 'ride-late-actual')).toMatchObject({
      status: 'completed',
      adherence: 'excluded',
      credit: 1,
    });
    expect(result.entries.find((entry) => entry.id === 'ride-late-actual')?.planId).toBeUndefined();
    expect(result.summary).toMatchObject({ completed: 0, resolved: 0, paused: 1, percent: null });
  });

  it('does not let a paused ride steal a next-day ride from an eligible unpaused plan', () => {
    const eligible: TrainingPlan = {
      id: 'eligible',
      kind: 'ride',
      name: 'Threshold',
      date: '2027-01-15',
    };
    const paused: TrainingPlan = {
      id: 'paused',
      kind: 'ride',
      name: 'Threshold',
      date: '2027-01-16',
    };
    const actual: Session = {
      id: 'ride-actual',
      kind: 'ride',
      name: 'Threshold',
      date: '2027-01-16',
      time: '2027-01-16T15:00:00.000Z',
    };
    const result = calculateTraining({
      plans: [eligible, paused],
      sessions: [actual],
      today: '2027-01-18',
      closedThrough: '2027-01-16',
      verifiedThrough: '2027-01-16',
      vacation,
    });
    expect(result.entries.find((entry) => entry.id === 'ride-actual')).toMatchObject({
      planId: 'eligible',
      status: 'completed',
      scheduledDate: '2027-01-15',
      credit: 1,
    });
    expect(result.entries.find((entry) => entry.id === 'plan-eligible')).toMatchObject({
      status: 'fulfilled',
      credit: 0,
    });
    expect(result.entries.find((entry) => entry.id === 'plan-paused')).toMatchObject({
      status: 'paused',
      credit: 0,
      adherence: 'excluded',
    });
    expect(result.summary).toMatchObject({ completed: 1, resolved: 1, percent: 100 });
  });

  it('leaves an unconfirmed paused ride unmatched while a confirmed one stays neutral', () => {
    const paused: TrainingPlan = {
      id: 'paused',
      kind: 'ride',
      name: 'Threshold',
      date: '2027-01-16',
    };
    const actual: Session = {
      id: 'ride-actual',
      kind: 'ride',
      name: 'Threshold',
      date: '2027-01-16',
      time: '2027-01-16T15:00:00.000Z',
    };
    expect(matchRides([paused], [actual], vacation).size).toBe(0);
    const confirmed = matchRides([{ ...paused, confirmedId: 'ride-actual' }], [actual], vacation);
    expect(confirmed.get('paused')?.id).toBe('ride-actual');

    const result = calculateTraining({
      plans: [{ ...paused, confirmedId: 'ride-actual' }],
      sessions: [actual],
      today: '2027-01-25',
      closedThrough: '2027-01-23',
      verifiedThrough: '2027-01-23',
      vacation,
    });
    expect(result.entries.find((entry) => entry.status === 'paused')).toMatchObject({ credit: 0 });
    expect(result.entries.find((entry) => entry.id === 'ride-actual')).toMatchObject({
      credit: 1,
      adherence: 'excluded',
    });
  });

  it('recalculates pause membership from an authoritative provider date revision', () => {
    const beforeMove: TrainingPlan = {
      id: 'provider-move',
      kind: 'ride',
      name: 'Threshold',
      date: '2027-01-15',
    };
    const afterMove: TrainingPlan = { ...beforeMove, date: '2027-01-16' };
    const input = {
      sessions: [],
      today: '2027-01-25',
      closedThrough: '2027-01-23',
      verifiedThrough: '2027-01-23',
      vacation,
    };
    expect(
      calculateTraining({ ...input, plans: [beforeMove] }).entries.find(
        (entry) => entry.id === 'plan-provider-move'
      )?.status
    ).toBe('missed');
    expect(
      calculateTraining({ ...input, plans: [afterMove] }).entries.find(
        (entry) => entry.id === 'plan-provider-move'
      )?.status
    ).toBe('paused');
  });
});
