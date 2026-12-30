import { describe, it, expect, vi, beforeEach } from 'vitest';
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

const firebaseTestDoubles = createFirestoreMocks();
setupFirebaseMock(firebaseTestDoubles);
const { MealRepository } = await import('./meal.repository.js');

describe('MealRepository', () => {
  let mockDb: Partial<Firestore>;
  let mockCollection: Partial<CollectionReference>;
  let mockDocRef: Partial<DocumentReference>;

  beforeEach(() => {
    const mocks = createFirestoreMocks();
    mockDb = mocks.mockDb;
    mockCollection = mocks.mockCollection;

    mockDocRef = mocks.mockDocRef;

  });

  describe('create', () => {
    it('should insert meal with generated id', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      (mockCollection.add as ReturnType<typeof vi.fn>).mockResolvedValue({
        id: 'new-meal-id',
      });

      const result = await repository.create({
        name: 'Chicken Stir Fry',
        meal_type: 'dinner',
        audience: 'family',
        effort: 5,
        has_red_meat: false,
        prep_ahead: false,
        url: 'https://example.com/recipe',
      });

      expect(mockCollection.add).toHaveBeenCalledWith(
        expect.objectContaining({
          name: 'Chicken Stir Fry',
          meal_type: 'dinner',
          audience: 'family',
          effort: 5,
          has_red_meat: false,
          prep_ahead: false,
          url: 'https://example.com/recipe',
          last_planned: null,
          created_at: expect.any(String) as unknown as string,
          updated_at: expect.any(String) as unknown as string,
        })
      );
      expect(result.id).toBe('new-meal-id');
      expect(result.name).toBe('Chicken Stir Fry');
      expect(result.last_planned).toBeNull();
    });

    it('should set timestamps on creation', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      (mockCollection.add as ReturnType<typeof vi.fn>).mockResolvedValue({
        id: 'new-id',
      });

      const result = await repository.create({
        name: 'Oatmeal',
        meal_type: 'breakfast',
        effort: 1,
        has_red_meat: false,
        prep_ahead: false,
        url: '',
      });

      expect(result.created_at).toBeDefined();
      expect(result.updated_at).toBeDefined();
      expect(result.created_at).toBe(result.updated_at);
    });
  });

  describe('findById', () => {
    it('should return meal when found', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      const mealData = {
        name: 'Chicken Stir Fry',
        meal_type: 'dinner',
        audience: 'family',
        effort: 5,
        has_red_meat: false,
        prep_ahead: false,
        url: 'https://example.com',
        last_planned: null,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('meal-1', mealData)
      );

      const result = await repository.findById('meal-1');

      expect(mockCollection.doc).toHaveBeenCalledWith('meal-1');
      expect(result).toEqual({
        id: 'meal-1',
        ...mealData,
      });
    });

    it('should return null when meal not found', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('non-existent', null)
      );

      const result = await repository.findById('non-existent');

      expect(result).toBeNull();
    });
  });

  describe('findAll', () => {
    it('should return all meals ordered by name', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      const meals = [
        {
          id: 'meal-1',
          data: {
            name: 'Chicken Stir Fry',
            meal_type: 'dinner',
            audience: 'family',
            effort: 5,
            has_red_meat: false,
            prep_ahead: false,
            url: '',
            last_planned: null,
            created_at: '2024-01-01T00:00:00Z',
            updated_at: '2024-01-01T00:00:00Z',
          },
        },
        {
          id: 'meal-2',
          data: {
            name: 'Oatmeal',
            meal_type: 'breakfast',
            audience: 'family',
            effort: 1,
            has_red_meat: false,
            prep_ahead: false,
            url: '',
            last_planned: null,
            created_at: '2024-01-01T00:00:00Z',
            updated_at: '2024-01-01T00:00:00Z',
          },
        },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(meals));
      (mockCollection.orderBy as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      const result = await repository.findAll();

      expect(mockCollection.orderBy).toHaveBeenCalledWith('name');
      expect(result).toHaveLength(2);
      expect(result[0]?.id).toBe('meal-1');
      expect(result[1]?.id).toBe('meal-2');
    });

    it('should return empty array when no meals exist', async () => {
      const repository = new MealRepository(mockDb as Firestore);

      const mockQuery = createMockQuery(createMockQuerySnapshot([]));
      (mockCollection.orderBy as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      const result = await repository.findAll();

      expect(result).toEqual([]);
    });

    it('should keep legacy meals with null url', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      const meals = [
        {
          id: 'meal-legacy',
          data: {
            name: 'Legacy Oatmeal',
            meal_type: 'breakfast',
            effort: 1,
            has_red_meat: false,
            prep_ahead: false,
            url: null,
            last_planned: null,
            created_at: '2024-01-01T00:00:00Z',
            updated_at: '2024-01-01T00:00:00Z',
          },
        },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(meals));
      (mockCollection.orderBy as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      const result = await repository.findAll();

      expect(result).toEqual([
        {
          id: 'meal-legacy',
          name: 'Legacy Oatmeal',
          meal_type: 'breakfast',
          audience: 'family',
          effort: 1,
          has_red_meat: false,
          prep_ahead: false,
          url: null,
          last_planned: null,
          created_at: '2024-01-01T00:00:00Z',
          updated_at: '2024-01-01T00:00:00Z',
        },
      ]);
    });
  });

  describe('findByType', () => {
    it('should return meals filtered by type', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      const dinnerMeals = [
        {
          id: 'meal-1',
          data: {
            name: 'Chicken Stir Fry',
            meal_type: 'dinner',
            effort: 5,
            has_red_meat: false,
            prep_ahead: false,
            url: '',
            last_planned: null,
            created_at: '2024-01-01T00:00:00Z',
            updated_at: '2024-01-01T00:00:00Z',
          },
        },
      ];

      const mockQuery = createMockQuery(createMockQuerySnapshot(dinnerMeals));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      const result = await repository.findByType('dinner');

      expect(mockCollection.where).toHaveBeenCalledWith(
        'meal_type',
        '==',
        'dinner'
      );
      expect(result).toHaveLength(1);
      expect(result[0]?.meal_type).toBe('dinner');
    });

    it('should return empty array when no meals of type exist', async () => {
      const repository = new MealRepository(mockDb as Firestore);

      const mockQuery = createMockQuery(createMockQuerySnapshot([]));
      (mockCollection.where as ReturnType<typeof vi.fn>).mockReturnValue(
        mockQuery
      );

      const result = await repository.findByType('breakfast');

      expect(result).toEqual([]);
    });
  });

  describe('update', () => {
    it('should update meal fields and timestamp', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      const existingData = {
        name: 'Chicken Stir Fry',
        meal_type: 'dinner',
        audience: 'family',
        effort: 5,
        has_red_meat: false,
        prep_ahead: false,
        url: '',
        last_planned: null,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('meal-1', existingData))
        .mockResolvedValueOnce(
          createMockDoc('meal-1', {
            ...existingData,
            name: 'Updated Stir Fry',
            updated_at: '2024-01-02T00:00:00Z',
          })
        );

      const result = await repository.update('meal-1', {
        name: 'Updated Stir Fry',
      });

      expect(mockDocRef.update).toHaveBeenCalledWith(
        expect.objectContaining({
          name: 'Updated Stir Fry',
          updated_at: expect.any(String) as unknown as string,
        })
      );
      expect(result).not.toBeNull();
      expect(result?.name).toBe('Updated Stir Fry');
    });

    it('should return null when updating non-existent meal', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('non-existent', null)
      );

      const result = await repository.update('non-existent', {
        name: 'Updated',
      });

      expect(mockDocRef.update).not.toHaveBeenCalled();
      expect(result).toBeNull();
    });

    it('should return existing meal when no updates provided', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      const existingData = {
        name: 'Chicken Stir Fry',
        meal_type: 'dinner',
        audience: 'family',
        effort: 5,
        has_red_meat: false,
        prep_ahead: false,
        url: '',
        last_planned: null,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('meal-1', existingData)
      );

      const result = await repository.update('meal-1', {});

      expect(mockDocRef.update).not.toHaveBeenCalled();
      expect(result).toEqual({
        id: 'meal-1',
        ...existingData,
      });
    });

    it('should update effort', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      const existingData = {
        name: 'Chicken Stir Fry',
        meal_type: 'dinner',
        effort: 5,
        has_red_meat: false,
        prep_ahead: false,
        url: '',
        last_planned: null,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('meal-1', existingData))
        .mockResolvedValueOnce(
          createMockDoc('meal-1', { ...existingData, effort: 8 })
        );

      const result = await repository.update('meal-1', { effort: 8 });

      expect(mockDocRef.update).toHaveBeenCalledWith(
        expect.objectContaining({
          effort: 8,
        })
      );
      expect(result?.effort).toBe(8);
    });

    it('should update has_red_meat', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      const existingData = {
        name: 'Chicken Stir Fry',
        meal_type: 'dinner',
        effort: 5,
        has_red_meat: false,
        prep_ahead: false,
        url: '',
        last_planned: null,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('meal-1', existingData))
        .mockResolvedValueOnce(
          createMockDoc('meal-1', { ...existingData, has_red_meat: true })
        );

      const result = await repository.update('meal-1', { has_red_meat: true });

      expect(mockDocRef.update).toHaveBeenCalledWith(
        expect.objectContaining({
          has_red_meat: true,
        })
      );
      expect(result?.has_red_meat).toBe(true);
    });
  });

  describe('updateLastPlannedForMeals', () => {
    const valid = {
      name: 'Rice', meal_type: 'dinner', effort: 1, has_red_meat: false, prep_ahead: false,
      url: null, created_at: '2026-01-01', updated_at: '2026-01-01',
    };

    it('validates once, skips missing and invalid meals, and writes dates without readback', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      const update = vi.fn();
      const get = vi.fn();
      (mockCollection.doc as ReturnType<typeof vi.fn>).mockImplementation((id: string) => ({
        id, get, update: (data: unknown) => update(id, data),
      }));
      mockDb.getAll = vi.fn().mockResolvedValue([
        createMockDoc('meal', valid),
        createMockDoc('missing', null),
        createMockDoc('invalid', { ...valid, last_planned: 1 }),
        createMockDoc('meal', valid),
      ]);

      await repository.updateLastPlannedForMeals(new Map([
        ['meal', '2026-01-02'], ['missing', null], ['invalid', null], ['a/b/meal', null],
      ]));

      expect(mockDb.getAll).toHaveBeenCalledTimes(1);
      expect(get).not.toHaveBeenCalled();
      expect(update).toHaveBeenCalledTimes(2);
      expect(update).toHaveBeenNthCalledWith(1, 'meal', {
        last_planned: '2026-01-02', updated_at: expect.any(String),
      });
      expect(update).toHaveBeenNthCalledWith(2, 'a/b/meal', {
        last_planned: null, updated_at: expect.any(String),
      });
    });

    it('falls back to independent updates only on a failed batch read', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      mockDb.getAll = vi.fn().mockRejectedValue(new Error('Batch read failed'));
      const individual = vi.spyOn(repository, 'updateLastPlanned')
        .mockRejectedValueOnce(new Error('Individual read failed'))
        .mockResolvedValueOnce(null);

      await expect(repository.updateLastPlannedForMeals(new Map([
        ['bad', null], ['ok', '2026-01-02'],
      ]))).rejects.toThrow('Individual read failed');
      expect(individual).toHaveBeenCalledTimes(2);
      expect(individual).toHaveBeenCalledWith('ok', '2026-01-02');
      expect(mockDocRef.update).not.toHaveBeenCalled();
    });

    it('propagates partial write failures without retrying or cancelling other updates', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      mockDb.getAll = vi.fn().mockResolvedValue([createMockDoc('a', valid), createMockDoc('b', valid)]);
      (mockDocRef.update as ReturnType<typeof vi.fn>)
        .mockRejectedValueOnce(new Error('Write failed')).mockResolvedValueOnce(undefined);
      const individual = vi.spyOn(repository, 'updateLastPlanned');

      await expect(repository.updateLastPlannedForMeals(new Map([
        ['a', null], ['b', null],
      ]))).rejects.toThrow('Write failed');
      expect(mockDocRef.update).toHaveBeenCalledTimes(2);
      expect(individual).not.toHaveBeenCalled();
    });
  });

  describe('updateLastPlanned', () => {
    it('should update last_planned timestamp', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      const existingData = {
        name: 'Chicken Stir Fry',
        meal_type: 'dinner',
        effort: 5,
        has_red_meat: false,
        prep_ahead: false,
        url: '',
        last_planned: null,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };
      const newTimestamp = '2024-06-15T00:00:00Z';

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('meal-1', existingData))
        .mockResolvedValueOnce(
          createMockDoc('meal-1', {
            ...existingData,
            last_planned: newTimestamp,
          })
        );

      const result = await repository.updateLastPlanned('meal-1', newTimestamp);

      expect(mockDocRef.update).toHaveBeenCalledWith(
        expect.objectContaining({
          last_planned: newTimestamp,
          updated_at: expect.any(String) as unknown as string,
        })
      );
      expect(result?.last_planned).toBe(newTimestamp);
    });

    it('should clear last_planned timestamp', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      const existingData = {
        name: 'Chicken Stir Fry',
        meal_type: 'dinner',
        effort: 5,
        has_red_meat: false,
        prep_ahead: false,
        url: '',
        last_planned: '2024-06-15T00:00:00Z',
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };

      (mockDocRef.get as ReturnType<typeof vi.fn>)
        .mockResolvedValueOnce(createMockDoc('meal-1', existingData))
        .mockResolvedValueOnce(
          createMockDoc('meal-1', { ...existingData, last_planned: null })
        );

      const result = await repository.updateLastPlanned('meal-1', null);

      expect(mockDocRef.update).toHaveBeenCalledWith(
        expect.objectContaining({
          last_planned: null,
          updated_at: expect.any(String) as unknown as string,
        })
      );
      expect(result?.last_planned).toBeNull();
    });

    it('should return null when updating last_planned for non-existent meal', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('non-existent', null)
      );

      const result = await repository.updateLastPlanned(
        'non-existent',
        '2024-06-15T00:00:00Z'
      );

      expect(mockDocRef.update).not.toHaveBeenCalled();
      expect(result).toBeNull();
    });
  });

  describe('delete', () => {
    it('should delete existing meal and return true', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      const existingData = {
        name: 'Chicken Stir Fry',
        meal_type: 'dinner',
        effort: 5,
        has_red_meat: false,
        prep_ahead: false,
        url: '',
        last_planned: null,
        created_at: '2024-01-01T00:00:00Z',
        updated_at: '2024-01-01T00:00:00Z',
      };
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('meal-1', existingData)
      );
      (mockDocRef.delete as ReturnType<typeof vi.fn>).mockResolvedValue(
        undefined
      );

      const result = await repository.delete('meal-1');

      expect(mockDocRef.delete).toHaveBeenCalled();
      expect(result).toBe(true);
    });

    it('should return false when deleting non-existent meal', async () => {
      const repository = new MealRepository(mockDb as Firestore);
      (mockDocRef.get as ReturnType<typeof vi.fn>).mockResolvedValue(
        createMockDoc('non-existent', null)
      );

      const result = await repository.delete('non-existent');

      expect(mockDocRef.delete).not.toHaveBeenCalled();
      expect(result).toBe(false);
    });
  });
});
