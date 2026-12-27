import { describe, it, expect, vi, beforeEach } from 'vitest';
import type { Firestore, Transaction } from 'firebase-admin/firestore';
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
    mockTransactionDelete = vi.fn();
    const transaction = {
      get: mockTransactionGet,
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
        get: vi.fn()
          .mockResolvedValueOnce({ exists: false })
          .mockResolvedValueOnce({ exists: false, empty: true, docs: [] })
          .mockResolvedValueOnce({
            empty: false,
            docs: [{ id: 'activity-1' }],
          })
          .mockResolvedValueOnce({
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

      mockTransactionGet.mockResolvedValueOnce({ exists: false });

      const result = await repository.delete('user-1', 'missing-id');

      expect(result).toEqual({ deleted: false, hadStreams: false });
    });

    it('should delete activity and streams', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      mockTransactionGet
        .mockResolvedValueOnce({ exists: true })
        .mockResolvedValueOnce({ exists: true })
        .mockResolvedValueOnce({
          docs: [{ id: 'source-index', ref: { id: 'source-index' } }],
        });

      const result = await repository.delete('user-1', 'activity-6');

      expect(mockTransactionDelete).toHaveBeenCalledTimes(3);
      expect(result).toEqual({ deleted: true, hadStreams: true });
    });

    it('should delete activity even when streams not found', async (): Promise<void> => {
      const repository = new CyclingActivityRepository(mockDb as Firestore);

      mockTransactionGet
        .mockResolvedValueOnce({ exists: true })
        .mockResolvedValueOnce({ exists: false })
        .mockResolvedValueOnce({ docs: [] });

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

  describe('getStreams', () => {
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
