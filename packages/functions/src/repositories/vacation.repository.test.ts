import type { Firestore, Transaction } from 'firebase-admin/firestore';
import { describe, expect, it, vi } from 'vitest';
import { runWithEnvironment } from '../runtime/environment-context.js';
import type {
  VacationMutationReceipt,
  VacationPolicyRecord,
} from '../shared.js';
import { AppError } from '../types/errors.js';
import { createMockDoc, createMockQuery, createMockQuerySnapshot } from '../test-utils/index.js';
import { VacationRepository } from './vacation.repository.js';

function createVacationDb() {
  const policyRef = {
    id: 'vacationPolicy',
    get: vi.fn(),
    collection: vi.fn(),
  };
  const receiptRef = { id: 'mutation-1', get: vi.fn(), set: vi.fn() };
  const auditRef = { id: '00000002', set: vi.fn() };
  const mutations = { doc: vi.fn(() => receiptRef) };
  const audit = { doc: vi.fn(() => auditRef) };
  policyRef.collection.mockImplementation((name: string) =>
    name === 'mutations' ? mutations : audit
  );
  const integrations = { doc: vi.fn(() => policyRef) };
  const user = { collection: vi.fn(() => integrations) };
  const users = { doc: vi.fn(() => user) };
  const workoutQuery = createMockQuery(createMockQuerySnapshot([]));
  workoutQuery.select = vi.fn().mockReturnThis();
  const workouts = workoutQuery;
  const db = {
    collection: vi.fn((name: string) => (name.endsWith('workouts') ? workouts : users)),
    runTransaction: vi.fn(),
  };
  return { db: db as unknown as Firestore, policyRef, receiptRef, auditRef, mutations, audit, integrations, user, users, workouts, workoutQuery };
}

const policy: VacationPolicyRecord = {
  revision: 1,
  planningTimeZone: 'America/New_York',
  windows: [
    {
      id: 'window-1',
      startDate: '2027-01-16',
      lastAwayDate: '2027-01-24',
      scopes: ['training', 'meals'],
      activatedAt: '2027-01-10T15:00:00.000Z',
    },
  ],
  createdAt: '2027-01-10T15:00:00.000Z',
  updatedAt: '2027-01-10T15:00:00.000Z',
};

const receipt: VacationMutationReceipt = {
  revision: 1,
  mutationId: 'mutation-1',
  action: 'create',
  fingerprint: '{}',
  snapshot: {
    revision: 1,
    planningDate: '2027-01-15',
    planningTimeZone: 'America/New_York',
    verifiedAt: '2027-01-15T15:00:00.000Z',
    windows: [{ id: 'window-1', startDate: '2027-01-16', lastAwayDate: '2027-01-24', scopes: ['training', 'meals'] }],
  },
};

describe('VacationRepository', () => {
  it('reads and writes the policy, receipt, and audit under the environment owner namespace', async () => {
    const mocks = createVacationDb();
    const repository = new VacationRepository(mocks.db);
    mocks.policyRef.get.mockResolvedValue(createMockDoc('vacationPolicy', policy as unknown as Record<string, unknown>));

    const dev = await runWithEnvironment('dev', () => repository.read('default-user'));
    const prod = await runWithEnvironment('prod', () => repository.read('default-user'));

    expect(dev).toEqual(policy);
    expect(prod).toEqual(policy);
    expect(mocks.db.collection).toHaveBeenNthCalledWith(1, 'dev_users');
    expect(mocks.db.collection).toHaveBeenNthCalledWith(2, 'users');
    expect(mocks.users.doc).toHaveBeenCalledWith('default-user');
    expect(mocks.user.collection).toHaveBeenCalledWith('integrations');
    expect(mocks.integrations.doc).toHaveBeenCalledWith('vacationPolicy');
  });

  it('rejects a corrupt persisted policy instead of projecting it as off', async () => {
    const mocks = createVacationDb();
    const repository = new VacationRepository(mocks.db);
    mocks.policyRef.get.mockResolvedValue(createMockDoc('vacationPolicy', { revision: 1, windows: [] }));

    await expect(runWithEnvironment('prod', () => repository.read())).rejects.toMatchObject({
      statusCode: 503,
      code: 'VACATION_UNAVAILABLE',
    });
  });

  it('reads policy and receipt inside a transaction', async () => {
    const mocks = createVacationDb();
    const repository = new VacationRepository(mocks.db);
    const transaction = {
      get: vi.fn(async (ref: unknown) => {
        if (ref === mocks.policyRef) return createMockDoc('vacationPolicy', policy as unknown as Record<string, unknown>);
        return createMockDoc('mutation-1', receipt as unknown as Record<string, unknown>);
      }),
    } as unknown as Transaction;

    expect(await runWithEnvironment('prod', () => repository.readInTransaction(transaction))).toEqual(policy);
    expect(
      await runWithEnvironment('prod', () =>
        repository.readReceiptInTransaction(transaction, 'default-user', 'mutation-1')
      )
    ).toEqual(receipt);
    expect(transaction.get).toHaveBeenCalledTimes(2);
  });

  it('writes all mutation documents atomically through the supplied transaction', () => {
    const mocks = createVacationDb();
    const repository = new VacationRepository(mocks.db);
    const transaction = { set: vi.fn() } as unknown as Transaction;

    runWithEnvironment('prod', () => {
      repository.writePolicy(transaction, 'default-user', policy);
      repository.writeReceipt(transaction, 'default-user', receipt);
      repository.writeAudit(transaction, 'default-user', {
        revision: 2,
        mutationId: 'mutation-1',
        action: 'update',
        at: '2027-01-15T15:00:00.000Z',
        effectiveDate: '2027-01-16',
        beforeWindows: [],
        afterWindows: [],
      });
    });

    expect(transaction.set).toHaveBeenCalledTimes(3);
    expect(mocks.policyRef.collection).toHaveBeenCalledWith('mutations');
    expect(mocks.mutations.doc).toHaveBeenCalledWith('mutation-1');
    expect(mocks.policyRef.collection).toHaveBeenCalledWith('audit');
    expect(mocks.audit.doc).toHaveBeenCalledWith('00000002');
  });

  it('locks the environment-scoped workout query before a vacation write', async () => {
    const mocks = createVacationDb();
    const repository = new VacationRepository(mocks.db);
    const transaction = { get: vi.fn().mockResolvedValue(createMockQuerySnapshot([])) } as unknown as Transaction;

    await runWithEnvironment('dev', () =>
      repository.lockWorkoutsInRange(transaction, '2027-01-16', '2027-01-24')
    );

    expect(mocks.db.collection).toHaveBeenCalledWith('dev_workouts');
    expect(mocks.workoutQuery.where).toHaveBeenCalledWith('scheduled_date', '>=', '2027-01-16');
    expect(mocks.workoutQuery.where).toHaveBeenCalledWith('scheduled_date', '<=', '2027-01-24');
    expect(mocks.workoutQuery.select).toHaveBeenCalledWith();
    expect(transaction.get).toHaveBeenCalledWith(mocks.workoutQuery);
  });

  it('propagates unavailable errors for malformed receipts rather than duplicating a mutation', async () => {
    const mocks = createVacationDb();
    const repository = new VacationRepository(mocks.db);
    const transaction = {
      get: vi.fn().mockResolvedValue(createMockDoc('mutation-1', { revision: 1 })),
    } as unknown as Transaction;

    await expect(
      runWithEnvironment('prod', () =>
        repository.readReceiptInTransaction(transaction, 'default-user', 'mutation-1')
      )
    ).rejects.toBeInstanceOf(AppError);
  });
});
