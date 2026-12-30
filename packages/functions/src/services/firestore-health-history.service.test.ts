import { GrpcStatus, Timestamp } from 'firebase-admin/firestore';
import { describe, expect, it, vi, type Mock } from 'vitest';
import { createUserScopedFirestoreMocks } from '../test-utils/index.js';

const { mockDb, mockQueryChain, mockDocRef } = createUserScopedFirestoreMocks();
const runTransaction = vi.fn();
const getAll = vi.fn();

vi.mock('../firebase.js', () => ({
  getFirestoreDb: () => ({ ...mockDb, runTransaction, getAll }),
  getCollectionName: (name: string) => name,
}));

import { deleteHealthHistoryData, getHealthHistoryStatus } from './firestore-health-history.service.js';

describe('getHealthHistoryStatus', () => {
  it('returns the full group state and latest commit without fetching large request receipts', async () => {
    const groups = {
      workouts: { lastSuccessfulCommitAt: '2026-05-01', progress: 'cursor' },
      measurements: { lastSuccessfulCommitAt: '2026-06-01' },
    };
    const state = {
      generation: 5,
      reportingTimeZone: 'America/Chicago',
      enabled: true,
      deletionPending: false,
      disconnectedAt: null,
      groups,
    };
    getAll.mockResolvedValueOnce([{ exists: true, data: () => state }]);

    const result = await getHealthHistoryStatus('default-user');

    expect(getAll).toHaveBeenLastCalledWith(mockDocRef, { fieldMask: Object.keys(state) });
    expect(result).toEqual({
      ...state,
      configured: true,
      enrolled: true,
      schemaVersion: 1,
      lastSuccessfulCommitAt: '2026-06-01',
    });
  });
});

function fullPageFixture(): {
  transaction: { get: (ref: unknown) => Promise<unknown>; delete: Mock; set: Mock };
  stateDoc: { exists: boolean; data: () => Record<string, unknown> };
  readState: Mock;
  first: { ref: string }[];
  second: { id: string; ref: string; updateTime: Timestamp }[];
  page: { startAfter: Mock };
  next: Mock;
  readPage: Mock;
  commit: Mock;
} {
  const state = { generation: 2, reportingTimeZone: 'UTC', deletionPending: true, deletionToken: 'lease' };
  const stateDoc = { exists: true, data: () => state };
  const first = Array.from({ length: 400 }, (_, i) => ({ ref: `item-${i}` }));
  const second = Array.from({ length: 400 }, (_, i) => ({
    id: `next-${i}`, ref: `next-${i}`, updateTime: Timestamp.fromMillis(i + 1),
  }));
  const next = vi.fn().mockResolvedValue({ docs: [] });
  const page = { startAfter: vi.fn().mockReturnValue({ get: next }) };
  Object.assign(mockQueryChain, { select: vi.fn().mockReturnValue(page) });
  const readState = vi.fn().mockResolvedValue(stateDoc);
  const readPage = vi.fn().mockResolvedValueOnce({ docs: first }).mockResolvedValue({ docs: [] });
  const transaction = {
    get: (ref: unknown) => ref === mockDocRef ? readState() : readPage(ref),
    delete: vi.fn(),
    set: vi.fn(),
  };
  const commit = vi.fn();
  runTransaction
    .mockResolvedValueOnce({ generation: 2, token: 'lease' })
    .mockImplementation(async (callback: (tx: typeof transaction) => Promise<unknown>) => {
      const result = await callback(transaction);
      await commit();
      return result;
    });
  getAll.mockResolvedValueOnce([{
    exists: true,
    data: (): unknown => transaction.set.mock.calls.at(-1)?.[1] ?? state,
  }]);
  return { transaction, stateDoc, readState, first, second, page, next, readPage, commit };
}

describe('deleteHealthHistoryData', () => {
  it('rotates a pending lease, clears large receipts and retains the group state on a failed retry', async () => {
    const groups = { workouts: { lastSuccessfulCommitAt: '2026-05-01', progress: 'cursor' } };
    let state: Record<string, unknown> = {
      generation: 8,
      reportingTimeZone: 'UTC',
      deletionPending: true,
      deletionToken: 'old-token',
      receipts: Array.from({ length: 25 }, () => ({ requestId: 'x'.repeat(30_000) })),
      groups,
    };
    const stateDoc = { exists: true, data: () => state };
    Object.assign(mockQueryChain, { select: vi.fn().mockReturnValue({}) });
    const transaction = {
      get: vi.fn().mockResolvedValueOnce(stateDoc).mockResolvedValueOnce(stateDoc)
        .mockRejectedValueOnce(new Error('failed to read first page')),
      set: vi.fn((_ref: unknown, data: Record<string, unknown>) => { state = data; }),
    };
    runTransaction.mockImplementation((callback: (tx: typeof transaction) => Promise<unknown>) => callback(transaction));
    getAll.mockResolvedValueOnce([stateDoc]);

    const result = await deleteHealthHistoryData('default-user', 8);

    expect(transaction.get).toHaveBeenCalledTimes(3);
    expect(transaction.set).toHaveBeenCalledOnce();
    expect(state).toMatchObject({ receipts: [], deletionToken: expect.any(String), groups });
    expect(state['deletionToken']).not.toBe('old-token');
    expect(result).toMatchObject({
      deletionPending: true,
      deleted: 0,
      status: { generation: 8, enabled: false, deletionPending: true, groups },
    });
  });

  it('overlaps the next reference read with a full page commit, never the writes', async () => {
    const { transaction, first, second, page, next, readPage, commit } = fullPageFixture();
    next.mockResolvedValueOnce({ docs: second });

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({
      deleted: 800,
      deletionPending: false,
      status: { generation: 3, deletionPending: false },
    });
    expect(page.startAfter.mock.calls).toEqual([[first.at(-1)], [second.at(-1)]]);
    expect(next.mock.invocationCallOrder[0]).toBeLessThan(commit.mock.invocationCallOrder[0]);
    expect(transaction.delete.mock.invocationCallOrder[400]).toBeGreaterThan(commit.mock.invocationCallOrder[0]);
    expect(transaction.delete.mock.calls.slice(400)).toEqual(
      second.map((item) => [item.ref, { lastUpdateTime: item.updateTime }])
    );
    expect(readPage).toHaveBeenCalledTimes(5);
  });

  it('waits for a slow prefetch outside the next lease transaction', async () => {
    const { readState, next, second, commit } = fullPageFixture();
    const resolved = vi.fn();
    next.mockImplementationOnce(async () => {
      await new Promise<void>((resolve) => { setImmediate(resolve); });
      resolved();
      return { docs: second };
    });

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 800, deletionPending: false });
    expect(commit.mock.invocationCallOrder[0]).toBeLessThan(resolved.mock.invocationCallOrder[0]);
    expect(resolved.mock.invocationCallOrder[0]).toBeLessThan(readState.mock.invocationCallOrder[1]);
  });

  it.each([0, 1])('rereads from the head when the cursor returned %i rows, including earlier inserts', async (size) => {
    const { transaction, next, second, page, readPage, commit } = fullPageFixture();
    const tail = second.slice(0, size);
    next.mockResolvedValueOnce({ docs: tail });
    const inserted = { ref: 'before-the-cursor' };
    readPage.mockResolvedValueOnce({ docs: [inserted, ...tail] });

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 401 + size, deletionPending: false });
    expect(readPage).toHaveBeenCalledTimes(5);
    expect(readPage.mock.calls[1]).toEqual([page]);
    expect(readPage.mock.invocationCallOrder[1]).toBeGreaterThan(commit.mock.invocationCallOrder[0]);
    expect(readPage.mock.invocationCallOrder[1]).toBeLessThan(commit.mock.invocationCallOrder[1]);
    expect(transaction.delete.mock.calls.slice(400)).toEqual([[inserted.ref], ...tail.map(({ ref }) => [ref])]);
    expect(commit).toHaveBeenCalledTimes(6);
  });

  it('continues when a short prefetch has become a full page at the head', async () => {
    const { transaction, second, page, next, readPage } = fullPageFixture();
    next.mockResolvedValueOnce({ docs: second.slice(1) });
    readPage.mockResolvedValueOnce({ docs: second }).mockResolvedValueOnce({ docs: [{ ref: 'tail' }] });

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 801, deletionPending: false });
    expect(page.startAfter).toHaveBeenLastCalledWith(second.at(-1));
    expect(transaction.delete.mock.calls.slice(400)).toEqual([...second.map(({ ref }) => [ref]), ['tail']]);
  });

  it('keeps earlier commits pending if the authoritative head query fails', async () => {
    const { transaction, next, second, readPage } = fullPageFixture();
    next.mockResolvedValueOnce({ docs: second.slice(0, 1) });
    readPage.mockRejectedValueOnce({ code: GrpcStatus.FAILED_PRECONDITION });

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 400, deletionPending: true });
    expect(readPage).toHaveBeenCalledTimes(2);
    expect(transaction.delete).toHaveBeenCalledTimes(400);
    expect(transaction.set).not.toHaveBeenCalled();
  });

  it.each([
    { deletionToken: 'other' },
    { generation: 3 },
    { generation: '2' },
    { reportingTimeZone: null },
    { deletionPending: false },
  ])(
    'discards the next page if the lease changes before its transaction (%j)', async (change) => {
      const { transaction, stateDoc, readState, next, second } = fullPageFixture();
      next.mockResolvedValueOnce({ docs: second });
      readState.mockResolvedValueOnce(stateDoc).mockResolvedValueOnce({
        exists: true, data: () => ({ ...stateDoc.data(), ...change }),
      });

      const result = await deleteHealthHistoryData('default-user', 1);

      expect(next).toHaveBeenCalledOnce();
      expect(result).toMatchObject({ deleted: 400, deletionPending: true });
      expect(transaction.delete).toHaveBeenCalledTimes(400);
      expect(transaction.set).not.toHaveBeenCalled();
    }
  );

  it('counts only earlier committed pages when the following read fails', async () => {
    const { transaction, next } = fullPageFixture();
    next.mockRejectedValueOnce({ code: GrpcStatus.FAILED_PRECONDITION });

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 400, deletionPending: true });
    expect(transaction.delete).toHaveBeenCalledTimes(400);
    expect(transaction.set).not.toHaveBeenCalled();
  });

  it('never deletes a following page if a full page commit fails', async () => {
    const { transaction, next, commit } = fullPageFixture();
    next.mockRejectedValueOnce(new Error('unused read failed'));
    commit.mockRejectedValueOnce(new Error('commit failed'));

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 0, deletionPending: true });
    expect(transaction.delete).toHaveBeenCalledTimes(400);
    expect(transaction.set).not.toHaveBeenCalled();
  });

  it('queries the current rows in the transaction on a retry, even if the earlier read succeeded', async () => {
    const { transaction, readPage, commit, next, second } = fullPageFixture();
    next.mockResolvedValueOnce({ docs: second });
    readPage.mockResolvedValueOnce({ docs: [{ ref: 'current' }] });
    runTransaction.mockImplementation(async (callback: (tx: typeof transaction) => Promise<unknown>) => {
      if (commit.mock.calls.length === 1) await callback(transaction);
      const result = await callback(transaction);
      await commit();
      return result;
    });

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 401, deletionPending: false });
    expect(transaction.delete.mock.calls.slice(400)).toEqual([
      ...second.map((item) => [item.ref, { lastUpdateTime: item.updateTime }]), ['current'],
    ]);
    expect(readPage).toHaveBeenCalledTimes(5);
  });

  it('discards speculative reads from retried full pages and counts only the winning attempt', async () => {
    const { transaction, next, readPage, commit, page, second } = fullPageFixture();
    const replacement = Array.from({ length: 400 }, (_, i) => ({ ref: `replacement-${i}` }));
    next.mockResolvedValueOnce({ docs: second })
      .mockResolvedValueOnce({ docs: second })
      .mockResolvedValueOnce({ docs: [{ ref: 'final', updateTime: 'v3' }] });
    readPage.mockResolvedValueOnce({ docs: replacement }).mockResolvedValueOnce({ docs: [{ ref: 'final' }] });
    runTransaction.mockImplementation(async (callback: (tx: typeof transaction) => Promise<unknown>) => {
      if (commit.mock.calls.length === 1) await callback(transaction);
      const result = await callback(transaction);
      await commit();
      return result;
    });

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 801, deletionPending: false });
    expect(page.startAfter).toHaveBeenLastCalledWith(replacement.at(-1));
    expect(transaction.delete.mock.calls.slice(400, 800)).toEqual(
      second.map((item) => [item.ref, { lastUpdateTime: item.updateTime }])
    );
    expect(transaction.delete.mock.calls.slice(800)).toEqual([
      ...replacement.map((item) => [item.ref]), ['final'],
    ]);
  });

  it('retries a failed speculative read by querying the page in the transaction', async () => {
    const { transaction, next, readPage } = fullPageFixture();
    next.mockRejectedValueOnce({ code: GrpcStatus.ABORTED });
    readPage.mockResolvedValueOnce({ docs: [{ ref: 'fresh' }] });
    runTransaction.mockImplementation(async (callback: (tx: typeof transaction) => Promise<unknown>) => {
      try {
        return await callback(transaction);
      } catch (error) {
        expect(error).toEqual({ code: GrpcStatus.ABORTED });
        return callback(transaction);
      }
    });

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 401, deletionPending: false });
    expect(next).toHaveBeenCalledOnce();
    expect(transaction.delete.mock.calls.slice(400)).toEqual([['fresh']]);
  });

  it.each([GrpcStatus.FAILED_PRECONDITION, GrpcStatus.NOT_FOUND])(
    'rechecks the lease and rereads the entire page atomically on a stale delete (%i)', async (code) => {
      const { transaction, readPage, readState, commit, next, second } = fullPageFixture();
      next.mockResolvedValueOnce({ docs: second });
      commit.mockResolvedValueOnce(undefined).mockRejectedValueOnce({ code });
      readPage.mockResolvedValueOnce({ docs: [{ ref: 'new-1' }, { ref: 'new-2' }] });

      const result = await deleteHealthHistoryData('default-user', 1);

      expect(result).toMatchObject({ deleted: 402, deletionPending: false });
      expect(transaction.delete.mock.calls.slice(400)).toEqual([
        ...second.map((item) => [item.ref, { lastUpdateTime: item.updateTime }]), ['new-1'], ['new-2'],
      ]);
      expect(readState).toHaveBeenCalledTimes(7);
    }
  );

  it('stops at the previous committed count on an unrelated write failure', async () => {
    const { transaction, readPage, commit, next, second } = fullPageFixture();
    next.mockResolvedValueOnce({ docs: second });
    commit.mockResolvedValueOnce(undefined).mockRejectedValueOnce({ code: GrpcStatus.PERMISSION_DENIED });

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 400, deletionPending: true });
    expect(readPage).toHaveBeenCalledOnce();
    expect(transaction.set).not.toHaveBeenCalled();
  });

  it.each([false, true])('only retries a version conflict if the row changed (%s)', async (changed) => {
    const { transaction, readPage, next, commit, second } = fullPageFixture();
    next.mockResolvedValueOnce({ docs: second });
    readPage.mockResolvedValueOnce({ docs: second.map((item, index) => ({
      ...item,
      updateTime: Timestamp.fromMillis(changed && index === 399 ? 999 : index + 1),
    })) });
    commit.mockResolvedValueOnce(undefined).mockRejectedValueOnce({ code: GrpcStatus.FAILED_PRECONDITION });

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: changed ? 800 : 400, deletionPending: !changed });
    expect(transaction.delete).toHaveBeenCalledTimes(changed ? 1200 : 800);
    expect(transaction.set).toHaveBeenCalledTimes(changed ? 1 : 0);
  });

  it('cannot delete a new generation when rechecking a stale page', async () => {
    const { transaction, readPage, readState, stateDoc, commit, next, second } = fullPageFixture();
    next.mockResolvedValueOnce({ docs: second });
    commit.mockResolvedValueOnce(undefined).mockRejectedValueOnce({ code: GrpcStatus.FAILED_PRECONDITION });
    readState.mockResolvedValueOnce(stateDoc).mockResolvedValueOnce(stateDoc).mockResolvedValueOnce({
      exists: true, data: () => ({ ...stateDoc.data(), generation: 3, deletionPending: false }),
    });

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 400, deletionPending: true });
    expect(readPage).toHaveBeenCalledOnce();
    expect(transaction.delete).toHaveBeenCalledTimes(800);
    expect(transaction.set).not.toHaveBeenCalled();
  });

  it('reports the latest status without finalizing over a replacement lease', async () => {
    const { transaction, readState, stateDoc, next } = fullPageFixture();
    const replacement = { exists: true, data: () => ({
      ...stateDoc.data(), generation: 4, deletionPending: false, deletionToken: null, enabled: true,
    }) };
    next.mockResolvedValueOnce({ docs: [] });
    for (let i = 0; i < 5; i++) readState.mockResolvedValueOnce(stateDoc);
    readState.mockResolvedValueOnce(replacement);
    getAll.mockReset().mockResolvedValueOnce([replacement]);

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({
      deleted: 400,
      deletionPending: true,
      status: { generation: 4, deletionPending: false, enabled: true },
    });
    expect(transaction.set).not.toHaveBeenCalled();
  });

  it('moves to the next collection after a short page and checks the fence before finalizing', async () => {
    const state = { generation: 2, reportingTimeZone: 'UTC', deletionPending: true, deletionToken: 'lease' };
    const stateDoc = { exists: true, data: () => state };
    const page = { name: 'page' };
    Object.assign(mockQueryChain, { select: vi.fn().mockReturnValue(page) });
    const transaction = {
      get: vi.fn((ref: unknown) => Promise.resolve(ref === mockDocRef
        ? stateDoc
        : { empty: false, docs: [{ ref: 'item' }] })),
      delete: vi.fn(),
      set: vi.fn(),
    };
    runTransaction
      .mockResolvedValueOnce({ generation: 2, token: 'lease' })
      .mockImplementation((callback: (tx: typeof transaction) => Promise<unknown>) => {
        if (transaction.delete.mock.calls.length > 4) throw new Error('redundant page');
        return callback(transaction);
      });
    getAll.mockResolvedValueOnce([{ exists: true, data: () => ({ ...state, generation: 3, deletionPending: false }) }]);

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 4, deletionPending: false });
    expect(transaction.get.mock.calls.filter(([ref]) => ref === page)).toHaveLength(4);
    expect(transaction.get.mock.calls.filter(([ref]) => ref === mockDocRef)).toHaveLength(5);
    expect(transaction.set).toHaveBeenCalledWith(mockDocRef, expect.objectContaining({ generation: 3, deletionPending: false }));
  });

  it('reads only document references and checks the deletion lease before each page', async () => {
    const state = {
      generation: 2,
      reportingTimeZone: 'UTC',
      deletionPending: true,
      deletionToken: 'lease',
    };
    const fenced = { exists: true, data: () => ({ ...state, deletionToken: 'new-lease' }) };
    const page = { name: 'references only' };
    const select = vi.fn().mockReturnValue(page);
    Object.assign(mockQueryChain, { select });
    const transaction = {
      get: vi.fn()
        .mockResolvedValueOnce({ exists: true, data: () => state })
        .mockResolvedValueOnce({ empty: false, docs: [{ ref: 'ref1' }, { ref: 'ref2' }] })
        .mockResolvedValueOnce(fenced),
      delete: vi.fn(),
    };
    runTransaction
      .mockResolvedValueOnce({ generation: state.generation, token: state.deletionToken })
      .mockImplementation((callback: (tx: typeof transaction) => Promise<unknown>) => callback(transaction));
    getAll.mockResolvedValueOnce([fenced]);

    const result = await deleteHealthHistoryData('default-user', 1);

    expect(result).toMatchObject({ deleted: 2, deletionPending: true, status: { generation: 2 } });
    expect(mockQueryChain.limit).toHaveBeenCalledWith(400);
    expect(select.mock.calls).toEqual([[]]);
    expect(transaction.get.mock.calls).toEqual([[mockDocRef], [page], [mockDocRef]]);
    expect(transaction.delete.mock.calls).toEqual([['ref1'], ['ref2']]);
  });
});
