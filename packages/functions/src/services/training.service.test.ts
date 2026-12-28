import { describe, expect, it } from 'vitest';
import { calculateTraining, dayAt, matchRides } from './training.service.js';
import type { Session, TrainingPlan } from '../types/training.js';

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
  verifiedThrough = fri
) {
  return calculateTraining({
    plans,
    sessions,
    today: sun,
    verifiedThrough,
    closedThrough: fri,
  });
}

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
});
