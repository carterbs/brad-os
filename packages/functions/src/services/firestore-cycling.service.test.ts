import { describe, it, expect, vi, beforeEach } from 'vitest';
import type { Firestore, Transaction } from 'firebase-admin/firestore';
import { createUserScopedFirestoreMocks } from '../test-utils/index.js';

vi.mock('node:crypto', async (importOriginal) => {
  const actual = await importOriginal<typeof import('node:crypto')>();
  return { ...actual, randomUUID: vi.fn(() => 'test-uuid-1234') };
});

const firestoreMocks = createUserScopedFirestoreMocks();
const {
  mockDb,
  mockUsersCollection,
  mockUserDoc,
  mockCollection,
  mockDocRef,
  mockQueryChain,
} = firestoreMocks;
const mockTransactionGet = vi.fn();
const mockTransactionGetAll = vi.fn();
const mockTransactionSet = vi.fn();
const mockTransactionDelete = vi.fn();
const mockGet = mockQueryChain.get;
const mockSet = mockDocRef.set as ReturnType<typeof vi.fn>;
const mockUserDocSet = mockUserDoc.set as ReturnType<typeof vi.fn>;
const mockDelete = mockDocRef.delete as ReturnType<typeof vi.fn>;
const mockUpdate = mockDocRef.update as ReturnType<typeof vi.fn>;
const mockOrderBy = mockQueryChain.orderBy;
const mockLimit = mockQueryChain.limit;
const mockWhere = mockQueryChain.where;

vi.mock('../firebase.js', () => ({
  getFirestoreDb: vi.fn(() => mockDb),
  getCollectionName: vi.fn((name: string) => name),
}));

vi.mock('firebase-functions/logger', () => ({
  info: vi.fn(),
}));

// Import after mocks
import {
  getCyclingActivities,
  getCyclingActivityById,
  getCyclingActivityWithStreams,
  getCyclingActivityByStravaId,
  createCyclingActivity,
  deleteCyclingActivity,
  saveActivityStreams,
  getActivityStreams,
  replaceCyclingActivityFromStrava,
  getCurrentFTP,
  getFTPHistory,
  createFTPEntry,
  getWeightGoal,
  setWeightGoal,
  getStravaTokens,
  setStravaTokens,
  getStravaSyncStatus,
  recordStravaSyncCompletion,
  getStravaSyncErrorMessage,
  deleteStravaTokens,
  setAthleteToUserMapping,
  getUserIdByAthleteId,
  saveVO2MaxEstimate,
  getLatestVO2Max,
  getVO2MaxHistory,
  getCyclingProfile,
  setCyclingProfile,
  updateCyclingActivity,
} from './firestore-cycling.service.js';
import * as repositories from '../repositories/index.js';

// ---------- Sample data ----------

const sampleActivity = {
  stravaId: 12345,
  userId: 'test-user',
  date: '2026-02-09',
  durationMinutes: 60,
  avgPower: 200,
  normalizedPower: 210,
  maxPower: 350,
  avgHeartRate: 150,
  maxHeartRate: 175,
  tss: 80,
  intensityFactor: 0.85,
  type: 'fun' as const,
  source: 'strava' as const,
  ef: 1.33,
  createdAt: '2026-02-09T12:00:00.000Z',
};

const sampleFTPEntry = {
  value: 280,
  date: '2026-02-01',
  source: 'test' as const,
};

const sampleStravaTokens = {
  accessToken: 'access-abc',
  refreshToken: 'refresh-xyz',
  expiresAt: 1700000000,
  athleteId: 99999,
};

function installSyncStatusTransaction(): {
  getStoredStatus: () => Record<string, unknown> | null;
  transactionSet: ReturnType<typeof vi.fn>;
} {
  let storedStatus: Record<string, unknown> | null = null;
  const transaction = {
    get: vi.fn(async () => ({
      exists: storedStatus !== null,
      data: (): Record<string, unknown> | undefined =>
        storedStatus ?? undefined,
    })),
    set: vi.fn((_reference: unknown, data: Record<string, unknown>) => {
      storedStatus = { ...(storedStatus ?? {}), ...data };
      return transaction;
    }),
  };
  Object.assign(mockDb, {
    runTransaction: vi.fn(
      async (operation: (value: typeof transaction) => Promise<unknown>) =>
        operation(transaction)
    ),
  });
  return {
    getStoredStatus: (): Record<string, unknown> | null => storedStatus,
    transactionSet: transaction.set,
  };
}

// ---------- Tests ----------

describe('Firestore Cycling Service', () => {
  beforeEach(() => {
    const transaction = {
      get: mockTransactionGet,
      getAll: mockTransactionGetAll,
      set: mockTransactionSet,
      delete: mockTransactionDelete,
    } as unknown as Transaction;
    mockDb.runTransaction = vi.fn(
      async <T>(operation: (value: Transaction) => Promise<T>): Promise<T> =>
        operation(transaction)
    ) as unknown as Firestore['runTransaction'];
    mockTransactionGet.mockReset();
    mockTransactionGetAll.mockReset();
    mockTransactionGet.mockResolvedValue({
      exists: false,
      empty: true,
      docs: [],
      data: (): undefined => undefined,
    });
    mockTransactionSet.mockReset();
    mockTransactionDelete.mockReset();
    mockUserDoc.collection.mockReturnValue(mockCollection);
    mockCollection.doc.mockReturnValue(mockDocRef);
    mockUsersCollection.doc.mockReturnValue(mockUserDoc);
    mockDocRef.collection.mockReturnValue(mockCollection);
    mockQueryChain.orderBy.mockReturnValue(mockQueryChain);
    mockQueryChain.limit.mockReturnValue(mockQueryChain);
    mockQueryChain.where.mockReturnValue(mockQueryChain);
    mockDocRef.get.mockReset();
    mockDocRef.set.mockReset();
    mockUserDocSet.mockReset();
    mockDocRef.delete.mockReset();
    mockDocRef.update.mockReset();
    mockSet.mockResolvedValue(undefined);
    mockDelete.mockResolvedValue(undefined);
    mockUpdate.mockResolvedValue(undefined);
  });

  // ============ getCyclingActivities ============

  describe('getCyclingActivities', () => {
    it('returns activities ordered by date', async () => {
      mockGet.mockResolvedValueOnce({
        empty: false,
        docs: [
          {
            id: 'act-1',
            data: (): Record<string, unknown> => ({
              ...sampleActivity,
              date: '2026-02-09',
            }),
          },
          {
            id: 'act-2',
            data: (): Record<string, unknown> => ({
              ...sampleActivity,
              date: '2026-02-08',
            }),
          },
        ],
      });

      const result = await getCyclingActivities('test-user');

      expect(mockCollection.orderBy).toHaveBeenCalledWith('date', 'desc');
      expect(result).toHaveLength(2);
      expect(result[0]?.id).toBe('act-1');
      expect(result[1]?.id).toBe('act-2');
    });

    it('applies limit when provided', async () => {
      mockGet.mockResolvedValueOnce({
        empty: false,
        docs: [
          { id: 'act-1', data: (): Record<string, unknown> => sampleActivity },
        ],
      });

      await getCyclingActivities('test-user', 5);

      expect(mockLimit).toHaveBeenCalledWith(5);
    });

    it('returns empty array when none exist', async () => {
      mockGet.mockResolvedValueOnce({ empty: true, docs: [] });

      const result = await getCyclingActivities('test-user');

      expect(result).toEqual([]);
    });
  });

  // ============ getCyclingActivityById ============

  describe('getCyclingActivityById', () => {
    it('returns activity when found', async () => {
      mockGet.mockResolvedValueOnce({
        exists: true,
        id: 'act-1',
        data: (): Record<string, unknown> => sampleActivity,
      });

      const result = await getCyclingActivityById('test-user', 'act-1');

      expect(result).not.toBeNull();
      expect(result?.id).toBe('act-1');
      expect(result?.stravaId).toBe(12345);
      expect(result?.avgPower).toBe(200);
    });

    it('returns null when not found', async () => {
      mockGet.mockResolvedValueOnce({
        exists: false,
        data: (): undefined => undefined,
      });

      const result = await getCyclingActivityById('test-user', 'nonexistent');

      expect(result).toBeNull();
    });
  });

  // ============ getCyclingActivityByStravaId ============

  describe('getCyclingActivityByStravaId', () => {
    it('returns activity by strava id', async () => {
      mockGet.mockResolvedValueOnce({
        empty: false,
        docs: [
          { id: 'act-1', data: (): Record<string, unknown> => sampleActivity },
        ],
      });

      const result = await getCyclingActivityByStravaId('test-user', 12345);

      expect(mockWhere).toHaveBeenCalledWith('stravaId', '==', 12345);
      expect(mockLimit).toHaveBeenCalledWith(1);
      expect(result).not.toBeNull();
      expect(result?.id).toBe('act-1');
      expect(result?.stravaId).toBe(12345);
    });

    it('returns null when not found', async () => {
      mockGet.mockResolvedValueOnce({ empty: true, docs: [] });

      const result = await getCyclingActivityByStravaId('test-user', 99999);

      expect(result).toBeNull();
    });
  });

  // ============ createCyclingActivity ============

  describe('createCyclingActivity', () => {
    it('creates with a stable import identity', async () => {
      const result = await createCyclingActivity('test-user', sampleActivity);

      expect(result.id).toMatch(/^import-[a-f0-9]{64}$/);
      expect(result.stravaId).toBe(12345);
      expect(result.date).toBe('2026-02-09');
      expect(result.ef).toBe(1.33);
      expect(result.sourceIdentities).toEqual({ strava: '12345' });
      expect(mockTransactionSet).toHaveBeenCalledTimes(2);
      expect(mockTransactionSet.mock.calls[0]?.[1]).toMatchObject({
        ef: 1.33,
        stravaId: 12345,
        sourceIdentities: { strava: '12345' },
      });
    });
  });

  // ============ deleteCyclingActivity ============

  describe('deleteCyclingActivity', () => {
    it('deletes activity, streams and import identity indexes', async () => {
      mockTransactionGetAll.mockResolvedValueOnce([{ exists: true }, { exists: true }]);
      mockTransactionGet.mockResolvedValueOnce({
        docs: [{ id: 'source-index', ref: { id: 'source-index' } }],
      });

      const result = await deleteCyclingActivity('test-user', 'act-1');

      expect(result).toBe(true);
      expect(mockTransactionDelete).toHaveBeenCalledTimes(3);
    });

    it('returns false when not found', async () => {
      mockTransactionGetAll.mockResolvedValueOnce([{ exists: false }, { exists: false }]);

      const result = await deleteCyclingActivity('test-user', 'nonexistent');

      expect(result).toBe(false);
      expect(mockTransactionDelete).not.toHaveBeenCalled();
    });
  });

  describe('getCyclingActivityWithStreams', () => {
    it('reads the scoped activity and stream together and validates both documents', async () => {
      const activity = { id: 'act-1', exists: true, data: () => sampleActivity };
      const stream = {
        activityId: 'act-1', stravaActivityId: 12345, sampleCount: 2,
        watts: [100, 200], createdAt: sampleActivity.createdAt,
      };
      const valid = { exists: true, data: () => stream };
      const malformed = { exists: true, data: () => ({}) };
      const getAll = vi.fn()
        .mockResolvedValueOnce([activity, valid])
        .mockResolvedValueOnce([activity, malformed])
        .mockResolvedValueOnce([malformed, valid])
        .mockResolvedValueOnce([{ exists: false }, valid]);
      Object.assign(mockDb, { getAll });

      const result = await getCyclingActivityWithStreams('test-user', 'act-1');
      expect(result?.activity.id).toBe('act-1');
      expect(result?.streams).toEqual(stream);
      expect(getAll).toHaveBeenCalledTimes(1);
      expect(getAll).toHaveBeenCalledWith(mockDocRef, mockDocRef);
      expect(mockUsersCollection.doc).toHaveBeenCalledWith('test-user');
      expect(mockDocRef.collection).toHaveBeenCalledWith('streams');
      expect(mockDocRef.get).not.toHaveBeenCalled();
      expect((await getCyclingActivityWithStreams('test-user', 'act-1'))?.streams).toBeNull();
      expect(await getCyclingActivityWithStreams('test-user', 'act-1')).toBeNull();
      expect(await getCyclingActivityWithStreams('test-user', 'act-1')).toBeNull();
    });
  });

  // ============ getCurrentFTP ============

  describe('getCurrentFTP', () => {
    it('returns latest FTP entry', async () => {
      const ftpData = {
        userId: 'test-user',
        value: 280,
        date: '2026-02-01',
        source: 'test',
      };

      mockGet.mockResolvedValueOnce({
        empty: false,
        docs: [{ id: 'ftp-1', data: (): Record<string, unknown> => ftpData }],
      });

      const result = await getCurrentFTP('test-user');

      expect(mockOrderBy).toHaveBeenCalledWith('date', 'desc');
      expect(mockLimit).toHaveBeenCalledWith(1);
      expect(result).not.toBeNull();
      expect(result?.id).toBe('ftp-1');
      expect(result?.value).toBe(280);
    });

    it('returns null when no FTP exists', async () => {
      mockGet.mockResolvedValueOnce({ empty: true, docs: [] });

      const result = await getCurrentFTP('test-user');

      expect(result).toBeNull();
    });
  });

  // ============ createFTPEntry ============

  describe('createFTPEntry', () => {
    it('creates with generated UUID', async () => {
      const result = await createFTPEntry('test-user', sampleFTPEntry);

      expect(result.id).toBe('test-uuid-1234');
      expect(result.userId).toBe('test-user');
      expect(result.value).toBe(280);
      expect(result.date).toBe('2026-02-01');
      expect(result.source).toBe('test');
      expect(mockSet).toHaveBeenCalledTimes(1);
    });
  });

  // ============ getStravaTokens ============

  describe('getStravaTokens', () => {
    it('returns tokens when found', async () => {
      mockGet.mockResolvedValueOnce({
        exists: true,
        data: (): Record<string, unknown> => sampleStravaTokens,
      });

      const result = await getStravaTokens('test-user');

      expect(result).not.toBeNull();
      expect(result?.accessToken).toBe('access-abc');
      expect(result?.refreshToken).toBe('refresh-xyz');
      expect(result?.expiresAt).toBe(1700000000);
      expect(result?.athleteId).toBe(99999);
    });

    it('returns null when not found', async () => {
      mockGet.mockResolvedValueOnce({
        exists: false,
        data: (): undefined => undefined,
      });

      const result = await getStravaTokens('test-user');

      expect(result).toBeNull();
    });
  });

  // ============ setStravaTokens ============

  describe('setStravaTokens', () => {
    it('saves tokens', async () => {
      await setStravaTokens('test-user', sampleStravaTokens);

      expect(mockSet).toHaveBeenCalledTimes(1);
      expect(mockSet).toHaveBeenCalledWith(
        expect.objectContaining({
          accessToken: 'access-abc',
          refreshToken: 'refresh-xyz',
          expiresAt: 1700000000,
          athleteId: 99999,
        })
      );
    });

    it('writes OAuth tokens to a document separate from durable sync status', async () => {
      const statusStore = installSyncStatusTransaction();
      await recordStravaSyncCompletion('test-user', {
        completedAt: '2026-12-01T10:00:00.000Z',
        outcome: 'success',
        imported: true,
        historyState: 'available',
      });

      await setStravaTokens('test-user', sampleStravaTokens);

      expect(mockCollection.doc).toHaveBeenCalledWith('stravaSyncStatus');
      expect(mockCollection.doc).toHaveBeenCalledWith('strava');
      expect(statusStore.getStoredStatus()).toMatchObject({
        lastSuccessfulImportAt: '2026-12-01T10:00:00.000Z',
      });
      expect(mockSet).toHaveBeenCalledWith(
        expect.objectContaining({ accessToken: 'access-abc' })
      );
      expect(mockSet.mock.calls[0]?.[0]).not.toHaveProperty('lastAttemptAt');
    });
  });

  describe('Strava sync status', () => {
    it('keeps failed attempts while retaining the previous import time and clears the error after retry', async () => {
      const statusStore = installSyncStatusTransaction();
      const sensitiveValue = 'fixture-sensitive-upstream-value';

      await recordStravaSyncCompletion('test-user', {
        completedAt: '2026-12-01T10:00:00.000Z',
        outcome: 'success',
        imported: true,
        historyState: 'available',
      });
      await recordStravaSyncCompletion('test-user', {
        completedAt: '2026-12-02T10:00:00.000Z',
        outcome: 'failure',
        errorCode: 'failed',
      });

      expect(statusStore.getStoredStatus()).toMatchObject({
        lastAttemptAt: '2026-12-02T10:00:00.000Z',
        lastOutcome: 'failure',
        lastSuccessfulImportAt: '2026-12-01T10:00:00.000Z',
      });
      expect(JSON.stringify(statusStore.getStoredStatus())).not.toContain(
        sensitiveValue
      );

      await recordStravaSyncCompletion('test-user', {
        completedAt: '2026-12-03T10:00:00.000Z',
        outcome: 'success',
        imported: true,
        historyState: 'available',
      });
      mockDocRef.get.mockResolvedValue({
        exists: true,
        data: (): Record<string, unknown> =>
          statusStore.getStoredStatus() ?? {},
      });

      const status = await getStravaSyncStatus('test-user');

      expect(status).toEqual({
        lastAttemptAt: '2026-12-03T10:00:00.000Z',
        lastOutcome: 'success',
        lastError: null,
        lastSuccessfulImportAt: '2026-12-03T10:00:00.000Z',
        historyState: 'available',
      });
      expect(getStravaSyncErrorMessage('failed')).toBe(
        'Strava sync failed. Please try again.'
      );
    });

    it('keeps the newest completion when an older overlapping attempt finishes later', async () => {
      const statusStore = installSyncStatusTransaction();

      await recordStravaSyncCompletion('test-user', {
        completedAt: '2026-12-03T10:00:00.000Z',
        outcome: 'success',
        imported: true,
        historyState: 'available',
      });
      await recordStravaSyncCompletion('test-user', {
        completedAt: '2026-12-02T10:00:00.000Z',
        outcome: 'failure',
        errorCode: 'failed',
      });

      expect(statusStore.getStoredStatus()).toMatchObject({
        lastAttemptAt: '2026-12-03T10:00:00.000Z',
        lastOutcome: 'success',
        lastErrorCode: null,
        lastSuccessfulImportAt: '2026-12-03T10:00:00.000Z',
      });
    });

    it('represents missing sync history explicitly before any attempt', async () => {
      mockDocRef.get.mockResolvedValue({ exists: false });

      const status = await getStravaSyncStatus('test-user');

      expect(status).toEqual({
        lastAttemptAt: null,
        lastOutcome: null,
        lastError: null,
        lastSuccessfulImportAt: null,
        historyState: 'unknown',
      });
    });
  });

  // ============ deleteStravaTokens ============

  describe('deleteStravaTokens', () => {
    it('deletes existing tokens', async () => {
      mockGet.mockResolvedValueOnce({ exists: true });

      const result = await deleteStravaTokens('test-user');

      expect(result).toBe(true);
      expect(mockDelete).toHaveBeenCalledTimes(1);
    });

    it('returns false when not found', async () => {
      mockGet.mockResolvedValueOnce({ exists: false });

      const result = await deleteStravaTokens('test-user');

      expect(result).toBe(false);
      expect(mockDelete).not.toHaveBeenCalled();
    });
  });

  describe('repository-backed stream and update helpers', () => {
    it('routes in-place Strava replacement through the cycling repository', async () => {
      const repository = {
        findAllByUser: vi.fn(),
        findById: vi.fn(),
        findByStravaId: vi.fn(),
        create: vi.fn(),
        delete: vi.fn(),
        saveStreams: vi.fn(),
        getStreams: vi.fn(),
        update: vi.fn(),
        replaceFromStrava: vi.fn().mockResolvedValue(true),
      };
      const repoSpy = vi
        .spyOn(repositories, 'getCyclingActivityRepository')
        .mockReturnValue(
          repository as unknown as ReturnType<
            typeof repositories.getCyclingActivityRepository
          >
        );
      const activity = { ...sampleActivity, avgPower: 205 };
      const streams = {
        activityId: 'act-1',
        stravaActivityId: 12345,
        watts: [200, 205],
        time: [0, 1],
        sampleCount: 2,
      };

      const replaced = await replaceCyclingActivityFromStrava(
        'test-user',
        'act-1',
        activity,
        streams
      );

      expect(replaced).toBe(true);
      expect(repository.replaceFromStrava).toHaveBeenCalledWith(
        'test-user',
        'act-1',
        activity,
        streams
      );
      repoSpy.mockRestore();
    });

    it('should save and read activity streams via repository', async () => {
      const repository = {
        findAllByUser: vi.fn(),
        findById: vi.fn(),
        findByStravaId: vi.fn(),
        create: vi.fn(),
        delete: vi.fn(),
        saveStreams: vi.fn().mockResolvedValue(undefined),
        getStreams: vi.fn().mockResolvedValue({
          activityId: 'act-1',
          stravaActivityId: 12345,
          watts: [100, 120],
          heartrate: [130, 132],
          sampleCount: 2,
          createdAt: '2026-02-10T12:00:00.000Z',
        }),
        update: vi.fn(),
      };

      const repoSpy = vi
        .spyOn(repositories, 'getCyclingActivityRepository')
        .mockReturnValue(
          repository as unknown as ReturnType<
            typeof repositories.getCyclingActivityRepository
          >
        );

      await saveActivityStreams('test-user', 'act-1', {
        activityId: 'act-1',
        stravaActivityId: 12345,
        watts: [100, 120],
        heartrate: [130, 132],
        sampleCount: 2,
      });
      const streams = await getActivityStreams('test-user', 'act-1');

      expect(repository.saveStreams).toHaveBeenCalledWith(
        'test-user',
        'act-1',
        {
          activityId: 'act-1',
          stravaActivityId: 12345,
          watts: [100, 120],
          heartrate: [130, 132],
          sampleCount: 2,
        }
      );
      expect(streams?.activityId).toBe('act-1');
      expect(repository.getStreams).toHaveBeenCalledWith('test-user', 'act-1');
      repoSpy.mockRestore();
    });

    it('should only log update when activity update succeeds', async () => {
      const repository = {
        findAllByUser: vi.fn(),
        findById: vi.fn(),
        findByStravaId: vi.fn(),
        create: vi.fn(),
        delete: vi.fn(),
        saveStreams: vi.fn(),
        getStreams: vi.fn(),
        update: vi
          .fn()
          .mockResolvedValueOnce(true)
          .mockResolvedValueOnce(false),
      };

      const repoSpy = vi
        .spyOn(repositories, 'getCyclingActivityRepository')
        .mockReturnValue(
          repository as unknown as ReturnType<
            typeof repositories.getCyclingActivityRepository
          >
        );

      const first = await updateCyclingActivity('test-user', 'act-1', {
        ef: 1.31,
      });
      const second = await updateCyclingActivity('test-user', 'act-2', {
        ef: 1.22,
      });

      expect(first).toBe(true);
      expect(second).toBe(false);
      expect(repository.update).toHaveBeenCalledTimes(2);
      repoSpy.mockRestore();
    });
  });

  describe('additional Firestore mapping branches', () => {
    it('returns null when FTP snapshot has no first document', async () => {
      mockGet.mockResolvedValueOnce({ empty: false, docs: [] });

      const result = await getCurrentFTP('test-user');
      expect(result).toBeNull();
    });

    it('maps FTP history entries', async () => {
      mockGet.mockResolvedValueOnce({
        docs: [
          {
            id: 'ftp-a',
            data: (): Record<string, unknown> => ({
              userId: 'test-user',
              value: 280,
              date: '2026-02-10',
              source: 'test',
            }),
          },
          {
            id: 'ftp-b',
            data: (): Record<string, unknown> => ({
              userId: 'test-user',
              value: 270,
              date: '2026-01-20',
              source: 'manual',
            }),
          },
        ],
      });

      const result = await getFTPHistory('test-user');

      expect(result).toEqual([
        {
          id: 'ftp-a',
          userId: 'test-user',
          value: 280,
          date: '2026-02-10',
          source: 'test',
        },
        {
          id: 'ftp-b',
          userId: 'test-user',
          value: 270,
          date: '2026-01-20',
          source: 'manual',
        },
      ]);
    });

    it('returns null for weight goal when settings doc has no data', async () => {
      mockGet.mockResolvedValueOnce({
        exists: true,
        data: (): undefined => undefined,
      });

      const result = await getWeightGoal('test-user');
      expect(result).toBeNull();
    });

    it('sets and returns weight goal payload', async () => {
      const goal = await setWeightGoal('test-user', {
        targetWeightLbs: 175,
        targetDate: '2026-06-01',
        startWeightLbs: 190,
        startDate: '2026-01-01',
      });

      expect(mockSet).toHaveBeenCalledWith({
        userId: 'test-user',
        targetWeightLbs: 175,
        targetDate: '2026-06-01',
        startWeightLbs: 190,
        startDate: '2026-01-01',
      });
      expect(goal.targetWeightLbs).toBe(175);
    });

    it('returns null for Strava tokens when doc exists but data is absent', async () => {
      mockGet.mockResolvedValueOnce({
        exists: true,
        data: (): undefined => undefined,
      });
      const result = await getStravaTokens('test-user');
      expect(result).toBeNull();
    });

    it('writes and reads athlete-to-user mapping', async () => {
      await setAthleteToUserMapping(12345, 'test-user');
      expect(mockUserDocSet).toHaveBeenCalledWith({ userId: 'test-user' });

      mockGet.mockResolvedValueOnce({
        exists: true,
        data: (): Record<string, unknown> => ({ userId: 'test-user' }),
      });
      const resolved = await getUserIdByAthleteId(12345);
      expect(resolved).toBe('test-user');
    });

    it('returns null for athlete mapping when doc is missing or empty', async () => {
      mockGet
        .mockResolvedValueOnce({ exists: false })
        .mockResolvedValueOnce({
          exists: true,
          data: (): undefined => undefined,
        });

      const missing = await getUserIdByAthleteId(1);
      const empty = await getUserIdByAthleteId(2);

      expect(missing).toBeNull();
      expect(empty).toBeNull();
    });

    it('saves VO2 max estimate including optional activityId', async () => {
      const estimate = await saveVO2MaxEstimate('test-user', {
        userId: 'test-user',
        date: '2026-02-10',
        value: 53.2,
        method: 'peak_20min',
        sourcePower: 310,
        sourceWeight: 74,
        activityId: 'act-2',
        createdAt: '2026-02-10T10:00:00.000Z',
      });

      expect(estimate.id).toBe('test-uuid-1234');
      expect(mockSet).toHaveBeenCalledWith(
        expect.objectContaining({
          activityId: 'act-2',
          value: 53.2,
        })
      );
    });

    it('returns null when latest VO2 max snapshot has no first document', async () => {
      mockGet.mockResolvedValueOnce({ empty: false, docs: [] });
      const result = await getLatestVO2Max('test-user');
      expect(result).toBeNull();
    });

    it('maps latest and historical VO2 max responses', async () => {
      mockGet
        .mockResolvedValueOnce({
          empty: false,
          docs: [
            {
              id: 'vo2-latest',
              data: (): Record<string, unknown> => ({
                userId: 'test-user',
                date: '2026-02-10',
                value: 53,
                method: 'ftp_derived',
                sourcePower: 300,
                sourceWeight: 74,
                createdAt: '2026-02-10T12:00:00.000Z',
              }),
            },
          ],
        })
        .mockResolvedValueOnce({
          docs: [
            {
              id: 'vo2-1',
              data: (): Record<string, unknown> => ({
                userId: 'test-user',
                date: '2026-02-10',
                value: 53,
                method: 'ftp_derived',
                sourcePower: 300,
                sourceWeight: 74,
                createdAt: '2026-02-10T12:00:00.000Z',
              }),
            },
            {
              id: 'vo2-2',
              data: (): Record<string, unknown> => ({
                userId: 'test-user',
                date: '2026-01-15',
                value: 51,
                method: 'ftp_derived',
                sourcePower: 290,
                sourceWeight: 74,
                createdAt: '2026-01-15T12:00:00.000Z',
              }),
            },
          ],
        });

      const latest = await getLatestVO2Max('test-user');
      const history = await getVO2MaxHistory('test-user', 2);

      expect(latest?.id).toBe('vo2-latest');
      expect(history).toHaveLength(2);
      expect(history[1]?.value).toBe(51);
    });

    it('handles null cycling profile and merges updates when setting profile', async () => {
      mockGet
        .mockResolvedValueOnce({ exists: false })
        .mockResolvedValueOnce({
          exists: true,
          data: (): undefined => undefined,
        });

      const missing = await getCyclingProfile('test-user');
      const empty = await getCyclingProfile('test-user');
      const saved = await setCyclingProfile('test-user', {
        weightKg: 75,
        maxHR: 188,
      });

      expect(missing).toBeNull();
      expect(empty).toBeNull();
      expect(mockSet).toHaveBeenCalledWith(
        { userId: 'test-user', weightKg: 75, maxHR: 188 },
        { merge: true }
      );
      expect(saved).toEqual({ userId: 'test-user', weightKg: 75, maxHR: 188 });
    });
  });
});
