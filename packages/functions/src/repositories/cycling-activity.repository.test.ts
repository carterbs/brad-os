import { describe, it, expect, vi, beforeEach } from 'vitest';
import { Timestamp, type Firestore, type Transaction } from 'firebase-admin/firestore';
import {
  CyclingActivityRepository,
  cyclingActivityIdentityFingerprint,
} from './cycling-activity.repository.js';
import type {
  CyclingActivity,
  ActivityStreamData,
  CyclingActivityUpdate,
} from '../types/cycling.js';
import { createUserScopedFirestoreMocks } from '../test-utils/index.js';

// Mock firebase module before importing repository
vi.mock('../firebase.js', () => ({
  getFirestoreDb: vi.fn(),
  getCollectionName: vi.fn((name: string) => name),
}));

import { getFirestoreDb, getCollectionName } from '../firebase.js';

describe('CyclingActivityRepository', () => {
  type UserScopedMocks = ReturnType<typeof createUserScopedFirestoreMocks>;
  let mockDb: UserScopedMocks['mockDb'];
  let mockCollection: UserScopedMocks['mockCollection'];
  let mockDocRef: UserScopedMocks['mockDocRef'];
  let mockUsersCollection: UserScopedMocks['mockUsersCollection'];
  let mockQueryChain: UserScopedMocks['mockQueryChain'];
  let mockTransactionGet: ReturnType<typeof vi.fn>;
  let mockTransactionGetAll: ReturnType<typeof vi.fn>;
  let mockTransactionSet: ReturnType<typeof vi.fn>;
  let mockTransactionDelete: ReturnType<typeof vi.fn>;

  beforeEach(() => {
    const mocks = createUserScopedFirestoreMocks();
    mockDb = mocks.mockDb;
    mockCollection = mocks.mockCollection;
    mockDocRef = mocks.mockDocRef;
    mockUsersCollection = mocks.mockUsersCollection;
    mockQueryChain = mocks.mockQueryChain;
    mockTransactionGet = vi.fn().mockResolvedValue({
      exists: false,
      empty: true,
      docs: [],
      data: (): undefined => undefined,
    });
    mockTransactionSet = vi.fn();
    mockTransactionGetAll = vi.fn();
    mockTransactionDelete = vi.fn();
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

    // Setup mocks
    (getFirestoreDb as ReturnType<typeof vi.fn>).mockReturnValue(mockDb);
    (getCollectionName as ReturnType<typeof vi.fn>).mockImplementation(
      (name: string) => name
    );

    // Provide baseline chain behavior
    mockCollection.where.mockReturnValue(mockQueryChain);
    mockCollection.orderBy.mockReturnValue(mockQueryChain);
    mockCollection.limit.mockReturnValue(mockQueryChain);
    mockDocRef.collection.mockImplementation((_path: string) => mockCollection);
  });

  describe('cyclingActivityIdentityFingerprint', () => {
    it('requires complete independent evidence and normalizes equivalent timestamps', () => {
      const evidence = {
        startTime: '2026-02-20T12:00:00.000Z',
        elapsedSeconds: 3600,
        distanceMeters: 32000,
        totalWorkKilojoules: 840,
      };

      expect(cyclingActivityIdentityFingerprint({ startTime: evidence.startTime })).toBeNull();
      expect(cyclingActivityIdentityFingerprint(evidence)).toBe(
        cyclingActivityIdentityFingerprint({
          ...evidence,
          startTime: '2026-02-20T07:00:00-05:00',
        })
      );
      expect(
        cyclingActivityIdentityFingerprint({ ...evidence, elapsedSeconds: 3601 })
      ).not.toBe(cyclingActivityIdentityFingerprint(evidence));
    });
  });

  describe('findAllByUser', () => {
    it('should fetch cycling activities from user subcollection', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      const mockActivityData = {
        stravaId: 123,
        userId: 'user-1',
        date: '2026-02-20',
        durationMinutes: 60,
        avgPower: 200,
        normalizedPower: 210,
        maxPower: 350,
        avgHeartRate: 150,
        maxHeartRate: 175,
        tss: 80,
        intensityFactor: 0.85,
        type: 'vo2max' as const,
        source: 'strava' as const,
        createdAt: '2026-02-20T12:00:00.000Z',
      };

      const mockDocs = [
        {
          id: 'activity-1',
          data: (): Record<string, unknown> => mockActivityData,
        },
      ];

      const mockQuery = {
        orderBy: vi.fn(),
        limit: vi.fn(),
        get: vi.fn().mockResolvedValue({ docs: mockDocs }),
      };

      // Setup the chain
      (mockCollection.orderBy as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );
      (mockQuery.limit as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findAllByUser('user-1', 10);

      expect(result.length).toBe(1);
      expect(result[0]?.id).toBe('activity-1');
      expect(result[0]?.stravaId).toBe(123);
      expect(mockUsersCollection.doc).toHaveBeenCalledWith('user-1');
    });

    it('should return empty array when no activities exist', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      const mockQuery = {
        orderBy: vi.fn(),
        get: vi.fn().mockResolvedValue({ docs: [] }),
      };

      (mockCollection.orderBy as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      const result = await repository.findAllByUser('user-1');

      expect(result).toEqual([]);
    });
  });

  describe('findById', () => {
    it('reads confirmed ride IDs in one batch and preserves missing or malformed positions', async () => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);
      const ride = {
        userId: 'user-1', date: '2026-02-19', durationMinutes: 45,
        avgPower: 180, normalizedPower: 190, maxPower: 320,
        avgHeartRate: 140, maxHeartRate: 165, tss: 70, intensityFactor: 0.8,
        type: 'threshold', source: 'strava', createdAt: '2026-02-19T12:00:00.000Z',
      };
      const getAll = vi.fn().mockResolvedValueOnce([
        { exists: false }, { exists: true, id: 'ride', data: () => ride },
        { exists: true, id: 'bad', data: () => ({ ...ride, date: null }) },
      ]);
      Object.assign(mockDb, { getAll });

      expect(await repository.findByIds('user-1', [])).toEqual([]);
      const rows = await repository.findByIds('user-1', ['missing', 'ride', 'bad']);
      expect(rows).toEqual([null, expect.objectContaining({ id: 'ride' }), null]);
      expect(getAll).toHaveBeenCalledTimes(1);
      expect(mockUsersCollection.doc).toHaveBeenCalledWith('user-1');
      expect(mockDocRef.get).not.toHaveBeenCalled();
    });

    it('should return mapped CyclingActivity when doc exists', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      const mockActivityData: Record<string, unknown> = {
        stravaId: 456,
        userId: 'user-1',
        date: '2026-02-19',
        durationMinutes: 45,
        avgPower: 180,
        normalizedPower: 190,
        maxPower: 320,
        avgHeartRate: 140,
        maxHeartRate: 165,
        tss: 70,
        intensityFactor: 0.8,
        type: 'threshold',
        source: 'strava',
        ef: 1.35,
        peak5MinPower: 400,
        peak20MinPower: 350,
        hrCompleteness: 95,
        createdAt: '2026-02-19T12:00:00.000Z',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue({
        exists: true,
        id: 'activity-2',
        data: (): Record<string, unknown> => mockActivityData,
      });

      const result = await repository.findById('user-1', 'activity-2');

      expect(result).not.toBeNull();
      expect(result?.id).toBe('activity-2');
      expect(result?.stravaId).toBe(456);
      expect(result?.ef).toBe(1.35);
      expect(result?.peak5MinPower).toBe(400);
    });

    it('should return null when doc does not exist', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue({
        exists: false,
      });

      const result = await repository.findById('user-1', 'missing-id');

      expect(result).toBeNull();
    });

    it('should return null when doc data is empty', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue({
        exists: true,
        data: (): undefined => undefined,
      });

      const result = await repository.findById('user-1', 'activity-3');

      expect(result).toBeNull();
    });

    it('should return null when doc payload is malformed', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue({
        exists: true,
        data: (): Record<string, unknown> => ({
          stravaId: 'bad',
          userId: 'user-1',
          date: 2026,
          durationMinutes: '60',
          avgPower: 200,
          normalizedPower: 210,
          maxPower: 350,
          avgHeartRate: 150,
          maxHeartRate: 175,
          tss: 80,
          intensityFactor: 0.85,
          type: 'vo2max',
          source: 'strava',
          createdAt: '2026-02-20T12:00:00.000Z',
        }),
      });

      const result = await repository.findById('user-1', 'activity-invalid');

      expect(result).toBeNull();
    });
  });

  describe('findByStravaId', () => {
    it('should query activities by Strava ID', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      const mockActivityData: Record<string, unknown> = {
        stravaId: 789,
        userId: 'user-1',
        date: '2026-02-18',
        durationMinutes: 90,
        avgPower: 220,
        normalizedPower: 230,
        maxPower: 380,
        avgHeartRate: 155,
        maxHeartRate: 180,
        tss: 100,
        intensityFactor: 0.9,
        type: 'vo2max',
        source: 'strava',
        createdAt: '2026-02-18T12:00:00.000Z',
      };

      const mockDocs = [
        {
          id: 'activity-4',
          data: (): Record<string, unknown> => mockActivityData,
        },
      ];

      const mockQuery = {
        where: vi.fn(),
        limit: vi.fn(),
        get: vi.fn().mockResolvedValue({ empty: false, docs: mockDocs }),
      };

      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );
      (mockQuery.limit as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByStravaId('user-1', 789);

      expect(result?.id).toBe('activity-4');
      expect(result?.stravaId).toBe(789);
    });

    it('should return null when no results found', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      const mockQuery = {
        where: vi.fn(),
        limit: vi.fn(),
        get: vi.fn().mockResolvedValue({ empty: true, docs: [] }),
      };

      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );
      (mockQuery.limit as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByStravaId('user-1', 999);

      expect(result).toBeNull();
    });

    it('should return null when matched document payload is malformed', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      const mockActivityData: Record<string, unknown> = {
        stravaId: 789,
        userId: 'user-1',
        date: '2026-02-18',
        durationMinutes: 90,
        avgPower: 220,
        normalizedPower: 230,
        maxPower: 380,
        avgHeartRate: '155',
        maxHeartRate: 180,
        tss: 100,
        intensityFactor: 0.9,
        type: 'vo2max',
        source: 'strava',
        createdAt: '2026-02-18T12:00:00.000Z',
      };

      const mockQuery = {
        where: vi.fn(),
        limit: vi.fn(),
        get: vi
          .fn()
          .mockResolvedValue({
            empty: false,
            docs: [
              {
                id: 'activity-bad',
                data: (): Record<string, unknown> => mockActivityData,
              },
            ],
          }),
      };

      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );
      (mockQuery.limit as ReturnType<typeof vi.fn>).mockReturnValue(mockQuery);

      const result = await repository.findByStravaId('user-1', 789);

      expect(result).toBeNull();
    });
  });

  describe('create', () => {
    it('should create activity with required and optional fields', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      const activityInput: Omit<CyclingActivity, 'id'> = {
        stravaId: 111,
        userId: 'user-1',
        date: '2026-02-17',
        durationMinutes: 60,
        avgPower: 200,
        normalizedPower: 210,
        maxPower: 350,
        avgHeartRate: 150,
        maxHeartRate: 175,
        tss: 80,
        intensityFactor: 0.85,
        type: 'recovery',
        source: 'strava',
        ef: 1.3,
        peak5MinPower: 380,
        peak20MinPower: 340,
        hrCompleteness: 90,
        createdAt: '2026-02-17T12:00:00.000Z',
      };

      const result = await repository.create('user-1', activityInput);

      expect(result.id).toMatch(/^import-[a-f0-9]{64}$/);
      expect(result.stravaId).toBe(111);
      expect(result.sourceIdentities).toEqual({ strava: '111' });
      expect(result.ef).toBe(1.3);
      expect(mockTransactionSet).toHaveBeenCalledTimes(2);
    });

    it('should omit optional fields when undefined', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      const activityInput: Omit<CyclingActivity, 'id'> = {
        stravaId: 222,
        userId: 'user-1',
        date: '2026-02-16',
        durationMinutes: 45,
        avgPower: 180,
        normalizedPower: 190,
        maxPower: 320,
        avgHeartRate: 140,
        maxHeartRate: 165,
        tss: 70,
        intensityFactor: 0.8,
        type: 'threshold',
        source: 'strava',
        createdAt: '2026-02-16T12:00:00.000Z',
      };

      await repository.create('user-1', activityInput);

      const callArgs = mockTransactionSet.mock.calls[0]?.[1] as
        | Record<string, unknown>
        | undefined;
      expect(callArgs).not.toHaveProperty('ef');
      expect(callArgs).not.toHaveProperty('peak5MinPower');
    });
  });

  describe('replaceFromStrava', () => {
    it('persists import identity and refreshed streams atomically on the existing activity ID', async () => {
      const transaction = {
        getAll: vi.fn().mockResolvedValueOnce([{ exists: false }, { exists: false }]),
        get: vi.fn().mockResolvedValueOnce({
          empty: false,
          docs: [{
            id: 'activity-1',
            exists: true,
            data: (): Record<string, unknown> => ({
              stravaId: 987,
              userId: 'user-1',
              source: 'strava',
              sourceIdentities: { strava: '987' },
              date: '2026-12-19T10:00:00.000Z',
              durationMinutes: 50,
              avgPower: 200,
              normalizedPower: 210,
              maxPower: 400,
              avgHeartRate: 145,
              maxHeartRate: 170,
              peak5MinPower: 200,
              peak20MinPower: 190,
              tss: 60,
              intensityFactor: 0.8,
              type: 'fun',
              createdAt: '2026-12-19T11:00:00.000Z',
            }),
          }],
        }),
        set: vi.fn(),
      };
      Object.assign(mockDb, {
        runTransaction: vi.fn(
          async (operation: (value: typeof transaction) => Promise<boolean>) =>
            operation(transaction)
        ),
      });
      const repository = new CyclingActivityRepository(mockDb as Firestore);
      const replacement = {
        stravaId: 987,
        sourceRecordId: '987',
        userId: 'user-1',
        date: '2026-12-20T10:00:00.000Z',
        durationMinutes: 55,
        distanceMeters: 32000,
        avgPower: 205,
        normalizedPower: 215,
        maxPower: 420,
        avgHeartRate: 148,
        maxHeartRate: 176,
        peak5MinPower: 210,
        tss: 70,
        intensityFactor: 0.86,
        type: 'fun' as const,
        source: 'strava',
        identityEvidence: {
          startTime: '2026-12-20T10:00:00.000Z',
          elapsedSeconds: 3400,
          distanceMeters: 32000,
          totalWorkKilojoules: 840,
        },
        createdAt: '2026-12-20T11:00:00.000Z',
      };
      const streams: Omit<ActivityStreamData, 'createdAt'> = {
        activityId: 'activity-1',
        stravaActivityId: 987,
        watts: [200, 220],
        time: [0, 1],
        sampleCount: 2,
      };

      const replaced = await repository.replaceFromStrava(
        'user-1',
        'activity-1',
        replacement,
        streams,
        { peak5MinPower: 210, peak20MinPower: null }
      );

      expect(replaced).toBe(true);
      expect(transaction.getAll).toHaveBeenCalledWith(mockDocRef, mockDocRef);
      expect(transaction.get).toHaveBeenCalledTimes(1);
      expect(transaction.get).toHaveBeenCalledWith(mockQueryChain);
      expect(transaction.set).toHaveBeenCalledTimes(4);
      expect(transaction.set.mock.calls[0]?.[1]).toMatchObject({
        stravaId: 987,
        sourceIdentities: { strava: '987' },
        identityEvidence: replacement.identityEvidence,
        date: replacement.date,
        distanceMeters: 32000,
        avgPower: 205,
        peak5MinPower: 210,
      });
      expect(transaction.set.mock.calls[0]?.[1]).not.toHaveProperty(
        'peak20MinPower'
      );
      expect(transaction.set.mock.calls[3]?.[1]).toMatchObject({
        activityId: 'activity-1',
        watts: [200, 220],
        sampleCount: 2,
      });
      expect(mockDocRef.delete).not.toHaveBeenCalled();
    });

    it('does not recreate an activity deleted while replacement data was being fetched', async () => {
      const transaction = {
        get: vi.fn()
          .mockResolvedValueOnce({ exists: false })
          .mockResolvedValueOnce({ exists: false, empty: true, docs: [] })
          .mockResolvedValueOnce({ empty: true, docs: [] }),
        set: vi.fn(),
      };
      Object.assign(mockDb, {
        runTransaction: vi.fn(
          async (operation: (value: typeof transaction) => Promise<boolean>) =>
            operation(transaction)
        ),
      });
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      const replaced = await repository.replaceFromStrava(
        'user-1',
        'activity-1',
        {
          stravaId: 987,
          sourceRecordId: '987',
          userId: 'user-1',
          date: '2026-12-20T10:00:00.000Z',
          durationMinutes: 55,
          avgPower: 205,
          normalizedPower: 215,
          maxPower: 420,
          avgHeartRate: 148,
          maxHeartRate: 176,
          tss: 70,
          intensityFactor: 0.86,
          type: 'fun',
          source: 'strava',
          createdAt: '2026-12-20T11:00:00.000Z',
        },
        undefined
      );

      expect(replaced).toBe(false);
      expect(transaction.set).not.toHaveBeenCalled();
    });
  });

  describe('update', () => {
    it('should return false when activity not found', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue({
        exists: false,
      });

      const result = await repository.update('user-1', 'missing-id', {
        ef: 1.4,
      });

      expect(result).toBe(false);
    });

    it('should update activity when found', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue({
        exists: true,
      });

      const updates: CyclingActivityUpdate = { ef: 1.4, peak5MinPower: 420 };
      const result = await repository.update('user-1', 'activity-5', updates);

      expect(
        mockDocRef.update as ReturnType<typeof vi.fn>
      ).toHaveBeenCalledWith(updates);
      expect(result).toBe(true);
    });
  });

  describe('delete', () => {
    it('should return false when activity not found', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      mockTransactionGetAll.mockResolvedValueOnce([{ exists: false }, { exists: true }]);

      const result = await repository.delete('user-1', 'missing-id');

      expect(result).toEqual({ deleted: false, hadStreams: false });
      expect(mockTransactionGet).not.toHaveBeenCalled();
      expect(mockTransactionDelete).not.toHaveBeenCalled();
    });

    it('should delete activity and streams', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      mockTransactionGetAll.mockResolvedValueOnce([{ exists: true }, { exists: true }]);
      mockTransactionGet.mockResolvedValueOnce({
        docs: [{ id: 'source-index', ref: { id: 'source-index' } }],
      });

      const result = await repository.delete('user-1', 'activity-6');

      expect(mockTransactionGetAll).toHaveBeenCalledWith(mockDocRef, mockDocRef, { fieldMask: [] });
      expect(mockTransactionGet).toHaveBeenCalledTimes(1);
      expect(mockTransactionDelete).toHaveBeenCalledTimes(3);
      expect(result).toEqual({ deleted: true, hadStreams: true });
    });

    it('should delete activity even when streams not found', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      mockTransactionGetAll.mockResolvedValueOnce([{ exists: true }, { exists: false }]);
      mockTransactionGet.mockResolvedValueOnce({ docs: [] });

      const result = await repository.delete('user-1', 'activity-7');

      expect(mockTransactionDelete).toHaveBeenCalledTimes(1);
      expect(result).toEqual({ deleted: true, hadStreams: false });
    });
  });

  describe('saveStreams', () => {
    it('should save stream data with createdAt timestamp', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      const streamInput: Omit<ActivityStreamData, 'createdAt'> = {
        activityId: 'activity-8',
        stravaActivityId: 444,
        watts: [100, 110, 120],
        heartrate: [150, 155, 160],
        time: [0, 1, 2],
        cadence: [80, 85, 90],
        sampleCount: 3,
      };

      const result = await repository.saveStreams(
        'user-1',
        'activity-8',
        streamInput
      );

      expect(result.activityId).toBe('activity-8');
      expect(result.createdAt).toBeDefined();
      expect(mockDocRef.set as ReturnType<typeof vi.fn>).toHaveBeenCalled();
    });
  });

  describe('countLeadingValidStreams version checks', () => {
    const v1 = new Timestamp(100, 1_000);
    const v2 = new Timestamp(100, 2_000);
    const stream = {
      activityId: 'ride', stravaActivityId: 1, sampleCount: 2,
      watts: [100, 120], createdAt: '2026-02-14T12:00:00.000Z',
    };
    const valid = { exists: true, updateTime: v1, data: () => stream };
    const mask = { fieldMask: [] };
    const ids = ['a', 'b'];
    let repository: CyclingActivityRepository;
    let getAll: ReturnType<typeof vi.fn>;

    beforeEach(() => {
      interface Ref {
        path: string;
        doc: (id: string) => Ref;
        collection: (name: string) => Ref;
      }
      function reference(path: string): Ref {
        const child = (id: string): Ref => reference(`${path}/${id}`);
        return { path, doc: child, collection: child };
      }
      getAll = vi.fn().mockResolvedValue([valid, valid]);
      Object.assign(mockDb, { collection: reference, getAll });
      repository = new CyclingActivityRepository(mockDb as Firestore);
    });

    it('always reads fresh versions and only skips decoding unchanged, previously valid streams', async () => {
      expect(await repository.countLeadingValidStreams('u', ids)).toBe(2);
      const metadata = { exists: true, updateTime: new Timestamp(100, 1_000), data: vi.fn() };
      getAll.mockResolvedValueOnce([metadata, metadata]);
      expect(await repository.countLeadingValidStreams('u', ids)).toBe(2);
      expect(getAll.mock.calls[0]).toHaveLength(2);
      expect(getAll.mock.calls[1]).toMatchObject([
        { path: 'users/u/cyclingActivities/a/streams/data' },
        { path: 'users/u/cyclingActivities/b/streams/data' },
        mask,
      ]);
      expect(metadata.data).not.toHaveBeenCalled();
      getAll.mockRejectedValueOnce(new Error('metadata unavailable'));
      await expect(repository.countLeadingValidStreams('u', ids)).rejects.toThrow('metadata unavailable');
    });

    it('fully validates changed versions at sub-millisecond precision in original ride order', async () => {
      const group = ['a', 'b', 'c', 'd'];
      const changed = { exists: true, updateTime: v2 };
      const malformed = { ...changed, data: () => ({ ...stream, watts: ['invalid'] }) };
      getAll.mockResolvedValueOnce(group.map(() => valid))
        .mockResolvedValueOnce([valid, changed, valid, changed])
        .mockResolvedValueOnce([{ ...valid, updateTime: v2 }, malformed]);
      expect(await repository.countLeadingValidStreams('u', group)).toBe(4);
      expect(await repository.countLeadingValidStreams('u', group)).toBe(3);
      expect(getAll.mock.calls[2]).toMatchObject([
        { path: 'users/u/cyclingActivities/b/streams/data' },
        { path: 'users/u/cyclingActivities/d/streams/data' },
      ]);
      await repository.countLeadingValidStreams('u', ['b', 'd']);
      expect(getAll.mock.calls[3]).toHaveLength(2);
    });

    it('checks a large history in one metadata read while bounding full stream payloads', async () => {
      const history = Array.from({ length: 151 }, (_, i) => String(i));
      getAll.mockImplementation(async (...refs: unknown[]) => refs.map(() => valid));
      expect(await repository.countLeadingValidStreams('u', history)).toBe(history.length);
      expect(Math.max(...getAll.mock.calls.map((args) => args.length))).toBeLessThanOrEqual(12);

      getAll.mockClear();
      const changed = history.filter((id) => Number(id) % 8 === 0);
      getAll.mockResolvedValueOnce(history.map((id) => ({
        exists: true, updateTime: changed.includes(id) ? v2 : v1,
      })));
      expect(await repository.countLeadingValidStreams('u', history)).toBe(history.length);
      expect(getAll.mock.calls[0]).toHaveLength(history.length + 1);
      expect(getAll.mock.calls[0]?.at(-1)).toEqual(mask);
      const rechecks = getAll.mock.calls.slice(1);
      expect(Math.max(...rechecks.map((args) => args.length))).toBeLessThanOrEqual(12);
      expect(rechecks.flat().map((ref) => ref.path))
        .toEqual(changed.map((id) => `users/u/cyclingActivities/${id}/streams/data`));
    });

    it('checks known versions around new rides and repairs an earlier gap before a deletion', async () => {
      await repository.countLeadingValidStreams('u', ids);
      getAll.mockResolvedValueOnce([valid, { exists: false }])
        .mockResolvedValueOnce([{ ...valid, data: () => ({ ...stream, time: [true] }) }]);
      expect(await repository.countLeadingValidStreams('u', ['a', 'new', 'b', 'later'])).toBe(1);
      expect(getAll.mock.calls[1]).toMatchObject([
        { path: 'users/u/cyclingActivities/a/streams/data' },
        { path: 'users/u/cyclingActivities/b/streams/data' },
        mask,
      ]);
      expect(getAll.mock.calls[2]).toMatchObject([{ path: 'users/u/cyclingActivities/new/streams/data' }]);
    });

    it('stops bounded full reads at the first malformed stream in a long history', async () => {
      const history = Array.from({ length: 151 }, (_, i) => String(i));
      let reads = 0;
      getAll.mockImplementation(async (...refs: unknown[]) => refs.map(() =>
        reads++ === 14 ? { ...valid, data: () => ({ ...stream, time: [false] }) } : valid
      ));
      expect(await repository.countLeadingValidStreams('u', history)).toBe(14);
      expect(reads).toBeLessThanOrEqual(24);
    });

    it('holds the twelve-stream memory bound across a long cold scan', async () => {
      const history = Array.from({ length: 50 }, (_, i) => String(i));
      let inFlight = 0;
      let documents = 0;
      let peakReads = 0;
      let peakDocuments = 0;
      getAll.mockImplementation(async (...refs: unknown[]) => {
        inFlight++;
        documents += refs.length;
        peakReads = Math.max(peakReads, inFlight);
        peakDocuments = Math.max(peakDocuments, documents);
        await Promise.resolve();
        inFlight--;
        documents -= refs.length;
        return refs.map(() => valid);
      });
      expect(await repository.countLeadingValidStreams('u', history)).toBe(50);
      expect(peakReads).toBe(1);
      expect(peakDocuments).toBeLessThanOrEqual(12);
    });

    it('recognizes deletions and never checks a later changed stream past a missing one', async () => {
      await repository.countLeadingValidStreams('u', ids);
      getAll.mockResolvedValueOnce([{ exists: false }, { exists: true, updateTime: v2 }]);
      expect(await repository.countLeadingValidStreams('u', ids)).toBe(0);
      expect(getAll).toHaveBeenCalledTimes(2);
      await repository.countLeadingValidStreams('u', ids);
      expect(getAll.mock.calls[2]).toHaveLength(2);
    });

    it('never uses an earlier valid result when revalidating a changed version fails', async () => {
      await repository.countLeadingValidStreams('u', ids);
      getAll.mockResolvedValueOnce([valid, { exists: true, updateTime: v2 }])
        .mockRejectedValueOnce(new Error('changed stream unavailable'));
      await expect(repository.countLeadingValidStreams('u', ids)).rejects.toThrow('changed stream unavailable');
      getAll.mockResolvedValueOnce([valid, { exists: false }]);
      expect(await repository.countLeadingValidStreams('u', ids)).toBe(1);
      expect(getAll.mock.lastCall).toHaveLength(2);
    });

    it('uses full reads on missing update times and never trusts unversioned snapshots', async () => {
      await repository.countLeadingValidStreams('u', ids);
      const unversioned = { ...valid, updateTime: undefined };
      getAll.mockResolvedValueOnce([valid, unversioned]).mockResolvedValueOnce([unversioned]);
      expect(await repository.countLeadingValidStreams('u', ids)).toBe(2);
      expect(getAll.mock.calls[2]).toMatchObject([{ path: 'users/u/cyclingActivities/b/streams/data' }]);
      await repository.countLeadingValidStreams('u', ids);
      expect(getAll.mock.calls[3]).toHaveLength(2);
    });

    it('isolates users, environments and repositories and does not mask mixed batches or single reads', async () => {
      await repository.countLeadingValidStreams('u', ids);
      await repository.countLeadingValidStreams('other', ids);
      vi.mocked(getCollectionName).mockReturnValueOnce('dev_users');
      await repository.countLeadingValidStreams('u', ids);
      await new CyclingActivityRepository(mockDb as Firestore).countLeadingValidStreams('u', ids);
      await repository.countLeadingValidStreams('u', ['a', 'new']);
      getAll.mockResolvedValueOnce([valid]);
      expect(await repository.countLeadingValidStreams('u', ['a'])).toBe(1);
      expect(getAll.mock.calls.map((args) => args.length)).toEqual([2, 2, 2, 2, 2, 1]);
    });

    it('evicts old validated versions when the per-repository limit is reached', async () => {
      for (let i = 0; i < 257; i++) {
        await repository.countLeadingValidStreams(String(i), ids);
      }
      await repository.countLeadingValidStreams('256', ids);
      expect(getAll.mock.lastCall?.[2]).toEqual(mask);
      await repository.countLeadingValidStreams('0', ids);
      expect(getAll.mock.lastCall).toHaveLength(2);
    });
  });

  describe('getStreams', () => {
    it('stops at the first missing or malformed stream without ignoring invalid arrays', async () => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);
      const data = {
        activityId: 'ride', stravaActivityId: 123, sampleCount: 2,
        watts: [100, 120], createdAt: '2026-02-14T12:00:00.000Z',
      };
      const valid = { exists: true, data: () => data };
      const malformed = { exists: true, data: () => ({ ...data, watts: [100, '120'] }) };
      const unused = { exists: true, data: vi.fn() };
      const getAll = vi.fn()
        .mockResolvedValueOnce([valid, malformed, unused])
        .mockResolvedValueOnce([{ exists: false }, unused])
        .mockResolvedValueOnce([valid, valid]);
      Object.assign(mockDb, { getAll });
      expect(await repository.countLeadingValidStreams('user-1', ['a', 'b', 'c'])).toBe(1);
      expect(await repository.countLeadingValidStreams('user-1', ['a', 'b'])).toBe(0);
      expect(await repository.countLeadingValidStreams('user-1', ['a', 'b'])).toBe(2);
      expect(unused.data).not.toHaveBeenCalled();
      expect(getAll).toHaveBeenCalledTimes(3);
    });

    it('should return stream data when exists', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      const mockStreamData: Record<string, unknown> = {
        activityId: 'activity-9',
        stravaActivityId: 555,
        watts: [200, 210, 220],
        heartrate: [160, 165, 170],
        time: [0, 1, 2],
        cadence: [90, 95, 100],
        sampleCount: 3,
        createdAt: '2026-02-14T12:00:00.000Z',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue({
        exists: true,
        data: (): Record<string, unknown> => mockStreamData,
      });

      const result = await repository.getStreams('user-1', 'activity-9');

      expect(result?.activityId).toBe('activity-9');
      expect(result?.watts).toEqual([200, 210, 220]);
    });

    it('should return null when stream doc not found', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue({
        exists: false,
      });

      const result = await repository.getStreams('user-1', 'missing-activity');

      expect(result).toBeNull();
    });

    it('should return null when stream payload is malformed', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue({
        exists: true,
        data: (): Record<string, unknown> => ({
          activityId: 'activity-9',
          stravaActivityId: 555,
          watts: [200, 210, 220],
          heartrate: [160, 165, 170],
          time: [0, 1, 2],
          cadence: ['90', 95, 100],
          sampleCount: 3,
          createdAt: '2026-02-14T12:00:00.000Z',
        }),
      });

      const result = await repository.getStreams('user-1', 'activity-9');

      expect(result).toBeNull();
    });
  });

  describe('user-scoped path resolution', () => {
    it('should use getCollectionName for users collection', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      const mockQuery = {
        orderBy: vi.fn(),
        get: vi.fn().mockResolvedValue({ docs: [] }),
      };

      (mockCollection.orderBy as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      await repository.findAllByUser('test-user-123');

      expect(getCollectionName).toHaveBeenCalledWith('users');
      expect(mockDb.collection).toHaveBeenCalledWith('users');
      expect(mockUsersCollection.doc).toHaveBeenCalledWith('test-user-123');
    });
  });
});
