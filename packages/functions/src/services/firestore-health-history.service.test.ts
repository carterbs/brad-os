import { describe, expect, it, vi } from 'vitest';
import { createUserScopedFirestoreMocks } from '../test-utils/index.js';

const { mockDb, mockQueryChain, mockDocRef } = createUserScopedFirestoreMocks();
const runTransaction = vi.fn();
const getAll = vi.fn();

vi.mock('../firebase.js', () => ({
  getFirestoreDb: () => ({ ...mockDb, runTransaction, getAll }),
  getCollectionName: (name: string) => name,
}));

import { deleteHealthHistoryData } from './firestore-health-history.service.js';

describe('deleteHealthHistoryData', () => {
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
