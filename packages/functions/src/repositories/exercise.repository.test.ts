import { describe, it, expect, vi, beforeEach } from 'vitest';
import { equipmentSetupSchema } from '../schemas/exercise.schema.js';
import type {
  Firestore,
  CollectionReference,
  DocumentReference,
} from 'firebase-admin/firestore';
import {
  createMockDoc,
  createMockQuerySnapshot,
  createMockQuery,
  createFirestoreMocks,
  setupFirebaseMock,
} from '../test-utils/index.js';
import { isRecord, readString } from './firestore-type-guards.js';
import { runWithEnvironment } from '../runtime/environment-context.js';

const firebaseTestDoubles = createFirestoreMocks();
setupFirebaseMock(firebaseTestDoubles);
const { BaseRepository } = await import('./base.repository.js');
const { ExerciseRepository, EquipmentSetupConflictError } = await import('./exercise.repository.js');

interface BaseProbeEntity {
  id: string;
  name: string;
}

interface BaseProbeCreateDTO {
  name: string;
}

interface BaseProbeUpdateDTO {
  name?: string;
}

class BaseProbeRepository extends BaseRepository<
  BaseProbeEntity,
  BaseProbeCreateDTO,
  BaseProbeUpdateDTO
> {
  constructor(db?: Firestore) {
    super('base-probe', db);
  }

  async create(data: BaseProbeCreateDTO): Promise<BaseProbeEntity> {
    return {
      id: `probe-${Date.now()}`,
      name: data.name,
    };
  }

  protected parseEntity(
    id: string,
    data: Record<string, unknown>
  ): BaseProbeEntity | null {
    const name = readString(data, 'name');
    if (name === null) {
      return null;
    }
    return {
      id,
      name,
    };
  }

  async findAll(): Promise<BaseProbeEntity[]> {
    const snapshot = await this.collection.get();
    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((item): item is BaseProbeEntity => item !== null);
  }
}

describe('ExerciseRepository', () => {
  let mockDb: Partial<Firestore>;
  let mockCollection: Partial<CollectionReference>;
  let mockDocRef: Partial<DocumentReference>;

  beforeEach(() => {
    const mocks = createFirestoreMocks();
    mockDb = mocks.mockDb;
    mockCollection = mocks.mockCollection;
    mockDocRef = mocks.mockDocRef;

  });

  describe('findByIds', () => {
    it('deduplicates its batch and omits missing or invalid exercise documents', async () => {
      const getAll = vi.fn().mockResolvedValue([
        createMockDoc('invalid', { name: 123 }),
        createMockDoc('missing', null),
        createMockDoc('exercise-1', {
          id: 'stored-id',
          name: 'Bench Press',
          weight_increment: 5,
          is_custom: false,
          created_at: '2024-01-01T00:00:00.000Z',
          updated_at: '2024-01-01T00:00:00.000Z',
        }),
      ]);
      mockDb.getAll = getAll;
      const repository = new ExerciseRepository(mockDb as Firestore);

      const result = await runWithEnvironment('dev', () =>
        repository.findByIds(['exercise-1', 'missing', 'invalid', 'exercise-1'])
      );

      expect([...result.keys()]).toEqual(['exercise-1']);
      expect(result.get('exercise-1')).toMatchObject({ id: 'exercise-1', name: 'Bench Press' });
      expect(getAll).toHaveBeenCalledTimes(1);
      expect(getAll).toHaveBeenCalledWith(mockDocRef, mockDocRef, mockDocRef);
      expect(mockCollection.doc).toHaveBeenCalledTimes(3);
    });

    it('avoids a Firestore request for an empty batch', async () => {
      const getAll = vi.fn();
      mockDb.getAll = getAll;
      const repository = new ExerciseRepository(mockDb as Firestore);

      expect(await repository.findByIds([])).toEqual(new Map());
      expect(getAll).not.toHaveBeenCalled();
    });
  });

  describe('BaseRepository filtering', () => {
    it('should return null when a malformed document is loaded by findById', async () => {
      const repository = new BaseProbeRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('invalid', { name: 123 })
      );

      const result = await runWithEnvironment('dev', () =>
        repository.findById('invalid')
      );

      expect(result).toBeNull();
    });

    it('should filter malformed documents from findAll results', async () => {
      const repository = new BaseProbeRepository(mockDb as Firestore);
      const docs = [
        { id: 'valid', data: { name: 'Bench Press' } },
        { id: 'invalid', data: { name: 123 } },
      ];
      (mockCollection.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockQuerySnapshot(docs)
      );

      const result = await runWithEnvironment('dev', () =>
        repository.findAll()
      );

      expect(result).toEqual([{ id: 'valid', name: 'Bench Press' }]);
    });
  });

  describe('create', () => {
    it('should insert exercise with generated id', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      (mockCollection.add as ReturnType<typeof vi.fn>).mockResolvedValue({
        id: 'new-exercise-id',
      });

      const result = await repository.create({
        name: 'Bench Press',
        weight_increment: 5,
      });

      expect(mockCollection.add).toHaveBeenCalledWith(
        expect.objectContaining({
          name: 'Bench Press',
          weight_increment: 5,
          is_custom: false,
          created_at: expect.any(String) as unknown as string,
          updated_at: expect.any(String) as unknown as string,
        })
      );
      expect(result.id).toBe('new-exercise-id');
      expect(result.name).toBe('Bench Press');
      expect(result.weight_increment).toBe(5);
    });

    it('should use default weight increment if not provided', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      (mockCollection.add as ReturnType<typeof vi.fn>).mockResolvedValue({
        id: 'new-id',
      });

      const result = await repository.create({
        name: 'Squat',
      });

      expect(mockCollection.add).toHaveBeenCalledWith(
        expect.objectContaining({
          name: 'Squat',
          weight_increment: 5.0,
        })
      );
      expect(result.weight_increment).toBe(5.0);
    });

    it('should set timestamps on creation', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      (mockCollection.add as ReturnType<typeof vi.fn>).mockResolvedValue({
        id: 'new-id',
      });

      const result = await repository.create({
        name: 'Deadlift',
        weight_increment: 10,
      });

      expect(result.created_at).toBeDefined();
      expect(result.updated_at).toBeDefined();
      expect(result.created_at).toBe(result.updated_at);
    });

    it('should mark exercise as custom when is_custom is true', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      (mockCollection.add as ReturnType<typeof vi.fn>).mockResolvedValue({
        id: 'custom-id',
      });

      const result = await repository.create({
        name: 'Custom Exercise',
        weight_increment: 2.5,
        is_custom: true,
      });

      expect(mockCollection.add).toHaveBeenCalledWith(
        expect.objectContaining({
          is_custom: true,
        })
      );
      expect(result.is_custom).toBe(true);
    });
  });

  describe('findById', () => {
    it('should return exercise when found', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      const exerciseData = {
        name: 'Bench Press',
        weight_increment: 5,
        is_custom: false,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('exercise-1', exerciseData)
      );

      const result = await repository.findById('exercise-1');

      expect(mockCollection.doc).toHaveBeenCalledWith('exercise-1');
      expect(result).toEqual({
        id: 'exercise-1',
        ...exerciseData,
      });
    });

    it('should return null when exercise not found', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('non-existent', null)
      );

      const result = await repository.findById('non-existent');

      expect(result).toBeNull();
    });
  });

  describe('findByName', () => {
    it('should return exercise when found by name', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      const exerciseData = {
        name: 'Squat',
        weight_increment: 5,
        is_custom: false,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };

      const mockQuery = createMockQuery(
        createMockQuerySnapshot([{ id: 'squat-id', data: exerciseData }])
      );
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      const result = await repository.findByName('Squat');

      expect(mockCollection.where).toHaveBeenCalledWith('name', '==', 'Squat');
      expect(result).toEqual({
        id: 'squat-id',
        ...exerciseData,
      });
    });

    it('should return null when not found by name', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);

      const mockQuery = createMockQuery(createMockQuerySnapshot([]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      const result = await repository.findByName('Non-existent');

      expect(result).toBeNull();
    });
  });

  describe('findAll', () => {
    it('should return all exercises ordered by name', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      const exercises = [
        {
          id: 'ex-1',
          data: {
            name: 'Bench Press',
            weight_increment: 5,
            is_custom: false,
            created_at: '2024-01-01T00:00:00Z',
            updated_at: '2024-01-01T00:00:00Z',
          },
        },
        {
          id: 'ex-2',
          data: {
            name: 'Squat',
            weight_increment: 10,
            is_custom: false,
            created_at: '2024-01-01T00:00:00Z',
            updated_at: '2024-01-01T00:00:00Z',
          },
        },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(exercises));
      (mockCollection.orderBy as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      const result = await repository.findAll();

      expect(mockCollection.orderBy).toHaveBeenCalledWith('name');
      expect(result).toHaveLength(2);
      expect(result[0]?.id).toBe('ex-1');
      expect(result[1]?.id).toBe('ex-2');
    });

    it('should return empty array when no exercises exist', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);

      const mockQuery = createMockQuery(createMockQuerySnapshot([]));
      (mockCollection.orderBy as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      const result = await repository.findAll();

      expect(result).toEqual([]);
    });
  });

  describe('findDefaultExercises', () => {
    it('should return only non-custom exercises', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      const exercises = [
        {
          id: 'ex-1',
          data: {
            name: 'Bench Press',
            weight_increment: 5,
            is_custom: false,
            created_at: '2024-01-01T00:00:00Z',
            updated_at: '2024-01-01T00:00:00Z',
          },
        },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(exercises));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      const result = await repository.findDefaultExercises();

      expect(mockCollection.where).toHaveBeenCalledWith(
        'is_custom',
        '==',
        false
      );
      expect(result).toHaveLength(1);
      expect(result[0]?.is_custom).toBe(false);
    });
  });

  describe('findCustomExercises', () => {
    it('should return only custom exercises', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      const exercises = [
        {
          id: 'ex-1',
          data: {
            name: 'My Exercise',
            weight_increment: 5,
            is_custom: true,
            created_at: '2024-01-01T00:00:00Z',
            updated_at: '2024-01-01T00:00:00Z',
          },
        },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(exercises));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      const result = await repository.findCustomExercises();

      expect(mockCollection.where).toHaveBeenCalledWith(
        'is_custom',
        '==',
        true
      );
      expect(result).toHaveLength(1);
      expect(result[0]?.is_custom).toBe(true);
    });
  });

  describe('update', () => {
    it('should update exercise fields and timestamp', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      const existingData = {
        name: 'Bench Press',
        weight_increment: 5,
        is_custom: false,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };

      // First call to findById (existing check)
      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('exercise-1', existingData))
        // Second call to findById (after update)
        .mockResolvedValueOnce(
          createMockDoc('exercise-1', {
            ...existingData,
            name: 'Updated Bench Press',
            updated_at: '2024-01-02T00:00:00Z',
          })
        );

      const result = await repository.update('exercise-1', {
        name: 'Updated Bench Press',
      });

      expect(mockDocRef.update).toHaveBeenCalledWith(
        expect.objectContaining({
          name: 'Updated Bench Press',
          updated_at: expect.any(String) as unknown as string,
        })
      );
      expect(result).not.toBeNull();
      expect(result?.name).toBe('Updated Bench Press');
    });

    it('should return null when updating non-existent exercise', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('non-existent', null)
      );

      const result = await repository.update('non-existent', {
        name: 'Updated',
      });

      expect(mockDocRef.update).not.toHaveBeenCalled();
      expect(result).toBeNull();
    });

    it('should return existing exercise when no updates provided', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      const existingData = {
        name: 'Bench Press',
        weight_increment: 5,
        is_custom: false,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('exercise-1', existingData)
      );

      const result = await repository.update('exercise-1', {});

      expect(mockDocRef.update).not.toHaveBeenCalled();
      expect(result).toEqual({
        id: 'exercise-1',
        ...existingData,
      });
    });

    it('should update weight_increment', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      const existingData = {
        name: 'Bench Press',
        weight_increment: 5,
        is_custom: false,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('exercise-1', existingData))
        .mockResolvedValueOnce(
          createMockDoc('exercise-1', { ...existingData, weight_increment: 10 })
        );

      const result = await repository.update('exercise-1', {
        weight_increment: 10,
      });

      expect(mockDocRef.update).toHaveBeenCalledWith(
        expect.objectContaining({
          weight_increment: 10,
        })
      );
      expect(result?.weight_increment).toBe(10);
    });
  });

  describe('delete', () => {
    it('should delete existing exercise and return true', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      const existingData = {
        name: 'Bench Press',
        weight_increment: 5,
        is_custom: false,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('exercise-1', existingData)
      );
      (mockDocRef.delete as ReturnType<typeof vi.fn>).mockResolvedValue(
        undefined
      );

      const result = await repository.delete('exercise-1');

      expect(mockDocRef.delete).toHaveBeenCalled();
      expect(result).toBe(true);
    });

    it('should return false when deleting non-existent exercise', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('non-existent', null)
      );

      const result = await repository.delete('non-existent');

      expect(mockDocRef.delete).not.toHaveBeenCalled();
      expect(result).toBe(false);
    });
  });

  describe('isInUse', () => {
    it('should return true when exercise is referenced by plan_day_exercises', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);

      const mockPlanDayExercisesCollection = {
        where: vi.fn().mockReturnThis(),
        limit: vi.fn().mockReturnThis(),
        get: vi.fn().mockResolvedValue({ empty: false }),
      };
      (mockDb.collection as ReturnType<typeof vi.fn>).mockReturnValue(
        mockPlanDayExercisesCollection
      );

      const result = await repository.isInUse('exercise-1');

      expect(mockDb.collection).toHaveBeenCalledWith('test_plan_day_exercises');
      expect(mockPlanDayExercisesCollection.where).toHaveBeenCalledWith(
        'exercise_id',
        '==',
        'exercise-1'
      );
      expect(result).toBe(true);
    });

    it('should return false when exercise is not referenced', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);

      const mockPlanDayExercisesCollection = {
        where: vi.fn().mockReturnThis(),
        limit: vi.fn().mockReturnThis(),
        get: vi.fn().mockResolvedValue({ empty: true }),
      };
      (mockDb.collection as ReturnType<typeof vi.fn>).mockReturnValue(
        mockPlanDayExercisesCollection
      );

      const result = await repository.isInUse('unused-exercise');

      expect(result).toBe(false);
    });
  });

  describe('equipment setup', () => {
    const baseExerciseData = {
      name: 'Cable Row',
      weight_increment: 5,
      is_custom: true,
      created_at: '2026-01-01T00:00:00Z',
      updated_at: '2026-01-01T00:00:00Z',
    };
    const existingSetup = {
      schema_version: 1,
      revision: 2,
      equipment_label: 'Arcadia',
      cues: [
        { id: 'cue-pulley', label: 'Pulley', value: 'low mark' },
        { id: 'cue-bench', label: 'Bench', value: 'flat' },
      ],
      updated_at: '2026-01-02T00:00:00Z',
    };

    function setupTransaction(data: Record<string, unknown>): {
      repository: InstanceType<typeof ExerciseRepository>;
      update: ReturnType<typeof vi.fn>;
    } {
      const update = vi.fn();
      const transaction = {
        get: vi.fn().mockResolvedValue(createMockDoc('exercise-1', data)),
        update,
      };
      mockDb.runTransaction = vi.fn(async <T>(
        callback: (value: typeof transaction) => Promise<T>
      ): Promise<T> => callback(transaction)) as unknown as Firestore['runTransaction'];
      return {
        repository: new ExerciseRepository(mockDb as Firestore),
        update,
      };
    }

    it('validates stored setups only when present and drops invalid setups', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('e', baseExerciseData))
        .mockResolvedValueOnce(createMockDoc('e', { ...baseExerciseData, equipment_setup: {} }));
      const setup = vi.spyOn(equipmentSetupSchema, 'safeParse');
      try {
        const legacy = await repository.findById('e');
        expect(legacy).not.toBeNull();
        expect(setup).not.toHaveBeenCalled();
        expect(await repository.findById('e')).toStrictEqual(legacy);
        expect(setup).toHaveBeenCalledTimes(1);
      } finally {
        setup.mockRestore();
      }
    });

    it('parses an exercise with a stored setup', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('exercise-1', {
          ...baseExerciseData,
          equipment_setup: existingSetup,
        })
      );

      const result = await repository.findById('exercise-1');

      expect(result?.equipment_setup).toEqual(existingSetup);
    });

    it('creates revision 1 without overwriting legacy exercise fields', async () => {
      const { repository, update } = setupTransaction(baseExerciseData);

      const result = await repository.updateEquipmentSetup('exercise-1', {
        expected_revision: 0,
        equipment_label: 'Arcadia',
        cues: [{ id: 'cue-pulley', label: 'Pulley', value: 'low mark' }],
      });

      expect(update).toHaveBeenCalledTimes(1);
      const payload = update.mock.calls[0]?.[1] as Record<string, unknown>;
      expect(payload).not.toHaveProperty('name');
      expect(payload).not.toHaveProperty('weight_increment');
      expect(payload).not.toHaveProperty('is_custom');
      expect(payload['equipment_setup']).toEqual({
        schema_version: 1,
        revision: 1,
        equipment_label: 'Arcadia',
        cues: [{ id: 'cue-pulley', label: 'Pulley', value: 'low mark' }],
        updated_at: expect.any(String) as unknown as string,
      });
      expect(result?.equipment_setup?.revision).toBe(1);
      expect(result?.name).toBe('Cable Row');
      expect(result?.weight_increment).toBe(5);
    });

    it('preserves omitted fields and explicit cue identity/order on patch', async () => {
      const { repository, update } = setupTransaction({
        ...baseExerciseData,
        equipment_setup: existingSetup,
      });
      const cues = [
        { id: 'cue-bench', label: 'Bench', value: 'incline' },
        { id: 'cue-pulley', label: 'Pulley', value: 'high mark' },
      ];

      const result = await repository.updateEquipmentSetup('exercise-1', {
        expected_revision: 2,
        equipment_label: null,
        cues,
      });

      expect(update).toHaveBeenCalledWith(
        mockDocRef,
        expect.objectContaining({
          equipment_setup: expect.objectContaining({
            revision: 3,
            equipment_label: null,
            cues,
          }),
        })
      );
      expect(result?.equipment_setup?.cues.map((cue) => cue.id)).toEqual([
        'cue-bench',
        'cue-pulley',
      ]);
    });

    it('keeps cues unchanged when only the label is patched', async () => {
      const { repository } = setupTransaction({
        ...baseExerciseData,
        equipment_setup: existingSetup,
      });

      const result = await repository.updateEquipmentSetup('exercise-1', {
        expected_revision: 2,
        equipment_label: 'Updated trainer',
      });

      expect(result?.equipment_setup?.equipment_label).toBe('Updated trainer');
      expect(result?.equipment_setup?.cues).toEqual(existingSetup.cues);
      expect(result?.equipment_setup?.revision).toBe(3);
    });

    it('rejects stale revisions without writing and reports the current revision', async () => {
      const { repository, update } = setupTransaction({
        ...baseExerciseData,
        equipment_setup: existingSetup,
      });

      await expect(
        repository.updateEquipmentSetup('exercise-1', {
          expected_revision: 1,
          equipment_label: 'Stale',
        })
      ).rejects.toMatchObject({
        statusCode: 409,
        code: 'CONFLICT',
        details: { current_revision: 2, current_setup: existingSetup },
      });
      await expect(
        repository.updateEquipmentSetup('exercise-1', {
          expected_revision: 1,
          equipment_label: 'Stale',
        })
      ).rejects.toBeInstanceOf(EquipmentSetupConflictError);
      expect(update).not.toHaveBeenCalled();
    });

    it('returns null for a missing exercise without writing', async () => {
      const { repository, update } = setupTransaction(baseExerciseData);
      (mockDb.runTransaction as ReturnType<typeof vi.fn>).mockImplementation(
        async (callback: (value: { get: ReturnType<typeof vi.fn>; update: ReturnType<typeof vi.fn> }) => Promise<unknown>) =>
          callback({
            get: vi.fn().mockResolvedValue(createMockDoc('exercise-1', null)),
            update,
          })
      );

      const result = await repository.updateEquipmentSetup('exercise-1', {
        expected_revision: 0,
        equipment_label: 'Arcadia',
      });

      expect(result).toBeNull();
      expect(update).not.toHaveBeenCalled();
    });

    it('clears setup only with the matching revision and is idempotent when already empty', async () => {
      const { repository, update } = setupTransaction({
        ...baseExerciseData,
        equipment_setup: existingSetup,
      });

      const result = await repository.clearEquipmentSetup('exercise-1', 2);

      expect(update).toHaveBeenCalledTimes(1);
      const payload = update.mock.calls[0]?.[1] as Record<string, unknown>;
      expect(Object.keys(payload).sort()).toEqual(['equipment_setup', 'updated_at']);
      expect(result?.equipment_setup).toBeUndefined();

      const empty = setupTransaction(baseExerciseData);
      const alreadyEmpty = await empty.repository.clearEquipmentSetup('exercise-1', 0);
      expect(alreadyEmpty?.equipment_setup).toBeUndefined();
      expect(empty.update).not.toHaveBeenCalled();
    });

    it('rejects stale explicit clears', async () => {
      const { repository, update } = setupTransaction({
        ...baseExerciseData,
        equipment_setup: existingSetup,
      });

      await expect(
        repository.clearEquipmentSetup('exercise-1', 1)
      ).rejects.toMatchObject({
        statusCode: 409,
        code: 'CONFLICT',
        details: { current_revision: 2 },
      });
      expect(update).not.toHaveBeenCalled();
    });

    it('preserves setup when a legacy client updates name or increment', async () => {
      const repository = new ExerciseRepository(mockDb as Firestore);
      const renamedData = {
        ...baseExerciseData,
        name: 'Renamed Cable Row',
        updated_at: '2026-01-03T00:00:00Z',
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(
          createMockDoc('exercise-1', {
            ...baseExerciseData,
            equipment_setup: existingSetup,
          })
        )
        .mockResolvedValueOnce(
          createMockDoc('exercise-1', {
            ...renamedData,
            equipment_setup: existingSetup,
          })
        );

      const result = await repository.update('exercise-1', { name: 'Renamed Cable Row' });
      const payload = (mockDocRef.update as ReturnType<typeof vi.fn>).mock.calls[0]?.[0] as Record<string, unknown>;

      expect(payload).not.toHaveProperty('equipment_setup');
      expect(result?.name).toBe('Renamed Cable Row');
      expect(result?.equipment_setup).toEqual(existingSetup);
    });
  });
});
