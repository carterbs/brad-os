import type { Firestore, Transaction } from 'firebase-admin/firestore';
import { describe, expect, it, vi } from 'vitest';
import { planDayDefinitionSchema } from '../schemas/plan.schema.js';
import { readPlanRows, savePlanDay } from './plan-day-definition.service.js';

vi.mock('../firebase.js', () => ({ getCollectionName: (name: string) => name }));

describe('readPlanRows', () => {
  it('propagates the parent failure when the exercise read rejects first', async () => {
    const failure = new Error('parent unavailable');
    const parent = Promise.resolve().then(async () => {
      await Promise.resolve();
      throw failure;
    });

    await expect(readPlanRows('PlanDay', 'day', parent, async () => {
      throw new Error('exercises unavailable');
    })).rejects.toBe(failure);
  });
});

function row(id: string, fields: Record<string, unknown>) {
  return { id, ref: { id }, exists: true, get: (key: string) => fields[key] };
}

function fixture() {
  const tx = {
    get: vi.fn()
      .mockResolvedValueOnce({ exists: true })
      .mockResolvedValueOnce(row('day', { plan_id: 'plan', name: 'Old' }))
      .mockResolvedValueOnce({ docs: [] }),
    getAll: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    set: vi.fn(),
    delete: vi.fn(),
  };
  const where = vi.fn();
  const db = {
    collection: () => ({ doc: (id: string) => ({ id }), where }),
    runTransaction: (callback: (transaction: Transaction) => Promise<unknown>) =>
      callback(tx as unknown as Transaction),
  } as unknown as Firestore;
  return { db, tx, where };
}

function workout(week: number, status = 'pending') {
  return row(`w${week}`, {
    plan_day_id: 'day', status, week_number: week, scheduled_date: '2031-01-01',
  });
}

describe('savePlanDay transactional reads', () => {
  it('checks all exercises in one batch and rejects the first missing id before writing', async () => {
    const { db, tx } = fixture();
    const definition = planDayDefinitionSchema.parse({
      name: 'Pull', day_of_week: 3, sort_order: 0,
      exercises: [{ exercise_id: 'a' }, { exercise_id: 'z' }, { exercise_id: 'b' }],
    });
    tx.getAll.mockResolvedValue([
      row('a', { weight_increment: 2 }),
      { id: 'z', exists: false },
      { id: 'b', exists: false },
    ]);

    await expect(savePlanDay(db, 'plan', 'day', definition, '2030-01-01'))
      .rejects.toThrow('Exercise with id z not found');
    expect(tx.getAll).toHaveBeenCalledTimes(1);
    expect(tx.getAll).toHaveBeenCalledWith({ id: 'a' }, { id: 'z' }, { id: 'b' });
    expect(tx.set).not.toHaveBeenCalled();
    expect(tx.delete).not.toHaveBeenCalled();
  });

  it('reports the first missing exercise before trying a later invalid reference', async () => {
    const { db, tx } = fixture();
    const definition = planDayDefinitionSchema.parse({
      name: 'Pull', day_of_week: 3, sort_order: 0,
      exercises: [{ exercise_id: 'missing' }, { exercise_id: 'x'.repeat(1501) }],
    });
    tx.get.mockResolvedValueOnce({ exists: false });

    await expect(savePlanDay(db, 'plan', 'day', definition, '2030-01-01'))
      .rejects.toThrow('Exercise with id missing not found');
    expect(tx.getAll).not.toHaveBeenCalled();
    expect(tx.set).not.toHaveBeenCalled();
  });

  it('groups pending sets by week across batches and excludes started workouts', async () => {
    const { db, tx, where } = fixture();
    const pending = Array.from({ length: 31 }, (_, i) => workout(i + 1));
    const ids = pending.map(({ id }) => id);
    const sets = pending.map(({ id }) => row(`set-${id}`, { workout_id: id, status: 'pending' }));
    tx.get
      .mockResolvedValueOnce({ docs: [row('block', { status: 'active', duration_weeks: 32 })] })
      .mockResolvedValueOnce({ docs: [workout(32, 'in_progress'), ...pending] })
      .mockResolvedValueOnce({ docs: sets.slice(0, 30).reverse() })
      .mockResolvedValueOnce({ docs: sets.slice(30) })
      .mockResolvedValueOnce({ docs: pending });

    const result = await savePlanDay(db, 'plan', 'day', null, '2030-01-01');

    expect(result.workout_ids).toEqual(ids);
    expect(tx.getAll).not.toHaveBeenCalled();
    expect(where).toHaveBeenCalledWith('workout_id', 'in', ids.slice(0, 30));
    expect(where).toHaveBeenCalledWith('workout_id', 'in', ids.slice(30));
    expect(tx.delete.mock.calls.map(([ref]) => ref.id))
      .toEqual(['day', ...ids.flatMap((id) => [id, `set-${id}`])]);
  });

  it('rejects logged sets in a pending workout before any write', async () => {
    const { db, tx } = fixture();
    tx.get
      .mockResolvedValueOnce({ docs: [row('block', { status: 'active', duration_weeks: 2 })] })
      .mockResolvedValueOnce({ docs: [workout(1), workout(2)] })
      .mockResolvedValueOnce({ docs: [
        row('set1', { workout_id: 'w1', status: 'pending' }),
        row('set2', { workout_id: 'w2', status: 'pending', actual_weight: 0 }),
      ] });

    await expect(savePlanDay(db, 'plan', 'day', null, '2030-01-01'))
      .rejects.toThrow('A pending session already contains logged sets');
    expect(tx.delete).not.toHaveBeenCalled();
    expect(tx.update).not.toHaveBeenCalled();
  });
});
