import { describe, it, expect, vi, beforeEach } from 'vitest';
import type { Firestore } from 'firebase-admin/firestore';
import { WorkoutSetService } from './workout-set.service.js';
import {
  WorkoutSetRepository,
  WorkoutRepository,
  ExerciseRepository,
} from '../repositories/index.js';
import {
  createExercise,
  createWorkout,
  createWorkoutSet,
  createMockExerciseRepository,
  createMockPlanDayExerciseRepository,
  createMockWorkoutRepository,
  createMockWorkoutSetRepository,
} from '../__tests__/utils/index.js';

const mockWorkoutSetRepo = createMockWorkoutSetRepository();
const mockWorkoutRepo = createMockWorkoutRepository();
const mockExerciseRepo = createMockExerciseRepository();

// Mock repositories - the service imports from index.js, so we only need to mock that
vi.mock('../repositories/index.js', async (importOriginal) => {
  const actual = await importOriginal<typeof import('../repositories/index.js')>();
  return {
    ...actual,
    createRepositories: vi.fn(() => ({
      workout: mockWorkoutRepo,
      workoutSet: mockWorkoutSetRepo,
      planDayExercise: createMockPlanDayExerciseRepository(),
    })),
    WorkoutSetRepository: vi.fn(),
    WorkoutRepository: vi.fn(),
    ExerciseRepository: vi.fn(),
  };
});
vi.mock('./plan-modification.service.js', () => ({
  PlanModificationService: vi.fn().mockImplementation(() => ({
    updateExerciseTargetsForFutureWorkouts: vi.fn().mockResolvedValue({
      affectedWorkoutCount: 0,
      modifiedSetsCount: 0,
    }),
  })),
}));
vi.mock('./progression.service.js', () => ({
  ProgressionService: vi.fn().mockImplementation(() => ({})),
}));

describe('WorkoutSetService', () => {
  let service: WorkoutSetService;

  // Shared default overrides matching original inline factory defaults
  const workoutDefaults = {
    id: 'workout-1',
    mesocycle_id: 'meso-1',
    plan_day_id: 'plan-day-1',
    week_number: 1,
    scheduled_date: '2024-01-15',
    status: 'in_progress' as const,
    started_at: '2024-01-15T10:00:00Z',
    completed_at: null,
  };

  const workoutSetDefaults = {
    id: 'set-1',
    workout_id: 'workout-1',
    exercise_id: 'exercise-1',
    set_number: 1,
    target_reps: 8,
    target_weight: 100,
    actual_reps: null,
    actual_weight: null,
    status: 'pending' as const,
  };

  function versioned(set: ReturnType<typeof createWorkoutSet>) {
    return { set, path: set.id, updateTime: 'v1' };
  }

  // Fixtures
  const mockExercise = createExercise({
    id: 'exercise-1',
    name: 'Bench Press',
    weight_increment: 5,
    is_custom: false,
    created_at: '2024-01-01T00:00:00Z',
    updated_at: '2024-01-01T00:00:00Z',
  });

  beforeEach(() => {

    vi.mocked(WorkoutSetRepository).mockImplementation(() => mockWorkoutSetRepo as unknown as WorkoutSetRepository);
    vi.mocked(WorkoutRepository).mockImplementation(() => mockWorkoutRepo as unknown as WorkoutRepository);
    vi.mocked(ExerciseRepository).mockImplementation(() => mockExerciseRepo as unknown as ExerciseRepository);

    service = new WorkoutSetService({} as Firestore);
  });

  describe('log', () => {
    it('should throw error if workout set not found', async () => {
      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(null);

      await expect(
        service.log('non-existent', { actual_reps: 8, actual_weight: 100 })
      ).rejects.toThrow('WorkoutSet with id non-existent not found');
    });

    it('should throw error if reps is negative', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const workout = createWorkout(workoutDefaults);

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(
        service.log('set-1', { actual_reps: -1, actual_weight: 100 })
      ).rejects.toThrow('Reps must be a non-negative number');
    });

    it('should throw error if weight is negative', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const workout = createWorkout(workoutDefaults);

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(
        service.log('set-1', { actual_reps: 8, actual_weight: -5 })
      ).rejects.toThrow('Weight must be a non-negative number');
    });

    it('should throw error if workout not found', async () => {
      const set = createWorkoutSet(workoutSetDefaults);

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(null);

      await expect(
        service.log('set-1', { actual_reps: 8, actual_weight: 100 })
      ).rejects.toThrow('Workout with id workout-1 not found');
    });

    it('should throw error if workout is completed', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const workout = createWorkout({ ...workoutDefaults, status: 'completed' });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(
        service.log('set-1', { actual_reps: 8, actual_weight: 100 })
      ).rejects.toThrow('Cannot log sets for a completed workout');
    });

    it('should throw error if workout is skipped', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const workout = createWorkout({ ...workoutDefaults, status: 'skipped' });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(
        service.log('set-1', { actual_reps: 8, actual_weight: 100 })
      ).rejects.toThrow('Cannot log sets for a skipped workout');
    });

    it('should auto-start pending workout when logging first set', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const pendingWorkout = createWorkout({ ...workoutDefaults, status: 'pending', started_at: null });
      const loggedSet = createWorkoutSet({
        ...workoutSetDefaults,
        status: 'completed',
        actual_reps: 8,
        actual_weight: 100,
      });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(pendingWorkout);
      mockWorkoutRepo.update.mockResolvedValue({ ...pendingWorkout, status: 'in_progress' });
      mockWorkoutSetRepo.updateKnownSetAndRead.mockResolvedValue(loggedSet);

      await service.log('set-1', { actual_reps: 8, actual_weight: 100 });

      expect(mockWorkoutRepo.update.mock.invocationCallOrder[0])
        .toBeLessThan(mockWorkoutSetRepo.updateKnownSetAndRead.mock.invocationCallOrder[0]);
      expect(mockWorkoutRepo.update).toHaveBeenCalledWith('workout-1', expect.objectContaining({
        status: 'in_progress',
        started_at: expect.any(String) as unknown as string,
      }));
    });

    it('should update set with actual values and status completed', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const workout = createWorkout(workoutDefaults);
      const loggedSet = createWorkoutSet({
        ...workoutSetDefaults,
        status: 'completed',
        actual_reps: 10,
        actual_weight: 105,
      });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.updateKnownSetAndRead.mockResolvedValue(loggedSet);

      const result = await service.log('set-1', { actual_reps: 10, actual_weight: 105 });

      expect(result.status).toBe('completed');
      expect(result.actual_reps).toBe(10);
      expect(result.actual_weight).toBe(105);
      expect(mockWorkoutSetRepo.updateKnownSetAndRead).toHaveBeenCalledWith(versioned(set), {
        actual_reps: 10,
        actual_weight: 105,
        status: 'completed',
      });
    });

    it('should allow logging zero reps', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const workout = createWorkout(workoutDefaults);
      const loggedSet = createWorkoutSet({
        ...workoutSetDefaults,
        status: 'completed',
        actual_reps: 0,
        actual_weight: 100,
      });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.updateKnownSetAndRead.mockResolvedValue(loggedSet);

      const result = await service.log('set-1', { actual_reps: 0, actual_weight: 100 });

      expect(result.actual_reps).toBe(0);
    });

    it('should allow logging zero weight', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const workout = createWorkout(workoutDefaults);
      const loggedSet = createWorkoutSet({
        ...workoutSetDefaults,
        status: 'completed',
        actual_reps: 15,
        actual_weight: 0,
      });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.updateKnownSetAndRead.mockResolvedValue(loggedSet);

      const result = await service.log('set-1', { actual_reps: 15, actual_weight: 0 });

      expect(result.actual_weight).toBe(0);
    });

    it('should throw error if update fails', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const workout = createWorkout(workoutDefaults);

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.updateKnownSetAndRead.mockResolvedValue(null);

      await expect(
        service.log('set-1', { actual_reps: 8, actual_weight: 100 })
      ).rejects.toThrow('Failed to update WorkoutSet with id set-1');
    });
  });

  describe('correctCompletedSet', () => {
    it('updates the same completed set with a fractional weight and accepts an identical retry', async () => {
      const correctedSet = createWorkoutSet({
        ...workoutSetDefaults,
        actual_reps: 12,
        actual_weight: 50.5,
        status: 'completed',
      });
      mockWorkoutSetRepo.correctCompletedSet.mockResolvedValue({
        kind: 'updated',
        set: correctedSet,
      });

      const first = await service.correctCompletedSet('set-1', {
        actual_reps: 12,
        actual_weight: 50.5,
      });
      const retry = await service.correctCompletedSet('set-1', {
        actual_reps: 12,
        actual_weight: 50.5,
      });

      expect(first).toEqual(correctedSet);
      expect(retry.id).toBe(first.id);
      expect(mockWorkoutSetRepo.correctCompletedSet).toHaveBeenCalledTimes(2);
      expect(mockWorkoutSetRepo.correctCompletedSet).toHaveBeenNthCalledWith(
        1,
        'set-1',
        12,
        50.5
      );
      expect(mockWorkoutSetRepo.update).not.toHaveBeenCalled();
      expect(mockWorkoutSetRepo.updateKnownSetAndRead).not.toHaveBeenCalled();
    });

    it('rejects invalid values before writing', async () => {
      await expect(service.correctCompletedSet('set-1', {
        actual_reps: 1.5,
        actual_weight: 50,
      })).rejects.toThrow('Reps must be a non-negative whole number');
      await expect(service.correctCompletedSet('set-1', {
        actual_reps: 10,
        actual_weight: Number.POSITIVE_INFINITY,
      })).rejects.toThrow('Weight must be a finite non-negative number');

      expect(mockWorkoutSetRepo.correctCompletedSet).not.toHaveBeenCalled();
    });

    it('rejects a pending or skipped set', async () => {
      mockWorkoutSetRepo.correctCompletedSet.mockResolvedValue({
        kind: 'set_not_completed',
      });

      await expect(service.correctCompletedSet('set-1', {
        actual_reps: 10,
        actual_weight: 50,
      })).rejects.toThrow('Only a completed set can be corrected');
    });

    it('rejects a set from a workout that is not completed', async () => {
      mockWorkoutSetRepo.correctCompletedSet.mockResolvedValue({
        kind: 'workout_not_completed',
      });

      await expect(service.correctCompletedSet('set-1', {
        actual_reps: 10,
        actual_weight: 50,
      })).rejects.toThrow('Only sets in a completed workout can be corrected');
    });
  });

  describe('skip', () => {
    it('should throw error if workout set not found', async () => {
      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(null);

      await expect(service.skip('non-existent')).rejects.toThrow(
        'WorkoutSet with id non-existent not found'
      );
    });

    it('should throw error if workout not found', async () => {
      const set = createWorkoutSet(workoutSetDefaults);

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(null);

      await expect(service.skip('set-1')).rejects.toThrow(
        'Workout with id workout-1 not found'
      );
    });

    it('should throw error if workout is completed', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const workout = createWorkout({ ...workoutDefaults, status: 'completed' });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(service.skip('set-1')).rejects.toThrow(
        'Cannot skip sets for a completed workout'
      );
    });

    it('should throw error if workout is skipped', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const workout = createWorkout({ ...workoutDefaults, status: 'skipped' });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(service.skip('set-1')).rejects.toThrow(
        'Cannot skip sets for a skipped workout'
      );
    });

    it('should auto-start pending workout when skipping a set', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const pendingWorkout = createWorkout({ ...workoutDefaults, status: 'pending', started_at: null });
      const skippedSet = createWorkoutSet({ ...workoutSetDefaults, status: 'skipped' });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(pendingWorkout);
      mockWorkoutRepo.update.mockResolvedValue({ ...pendingWorkout, status: 'in_progress' });
      mockWorkoutSetRepo.updateKnownSetAndRead.mockResolvedValue(skippedSet);

      await service.skip('set-1');

      expect(mockWorkoutRepo.update.mock.invocationCallOrder[0])
        .toBeLessThan(mockWorkoutSetRepo.updateKnownSetAndRead.mock.invocationCallOrder[0]);
      expect(mockWorkoutRepo.update).toHaveBeenCalledWith('workout-1', expect.objectContaining({
        status: 'in_progress',
        started_at: expect.any(String) as unknown as string,
      }));
    });

    it('should set status to skipped and clear actual values', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const workout = createWorkout(workoutDefaults);
      const skippedSet = createWorkoutSet({
        ...workoutSetDefaults,
        status: 'skipped',
        actual_reps: null,
        actual_weight: null,
      });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.updateKnownSetAndRead.mockResolvedValue(skippedSet);

      const result = await service.skip('set-1');

      expect(result.status).toBe('skipped');
      expect(mockWorkoutSetRepo.updateKnownSetAndRead).toHaveBeenCalledWith(versioned(set), {
        actual_reps: null,
        actual_weight: null,
        status: 'skipped',
      });
    });

    it('should throw error if update fails', async () => {
      const set = createWorkoutSet(workoutSetDefaults);
      const workout = createWorkout(workoutDefaults);

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.updateKnownSetAndRead.mockResolvedValue(null);

      await expect(service.skip('set-1')).rejects.toThrow(
        'Failed to update WorkoutSet with id set-1'
      );
    });
  });

  describe('unlog', () => {
    it('should throw error if workout set not found', async () => {
      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(null);

      await expect(service.unlog('non-existent')).rejects.toThrow(
        'WorkoutSet with id non-existent not found'
      );
    });

    it('should throw error if workout not found', async () => {
      const set = createWorkoutSet(workoutSetDefaults);

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(null);

      await expect(service.unlog('set-1')).rejects.toThrow(
        'Workout with id workout-1 not found'
      );
    });

    it('should throw error if workout is completed', async () => {
      const set = createWorkoutSet({ ...workoutSetDefaults, status: 'completed', actual_reps: 8, actual_weight: 100 });
      const workout = createWorkout({ ...workoutDefaults, status: 'completed' });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(service.unlog('set-1')).rejects.toThrow(
        'Cannot unlog sets for a completed workout'
      );
    });

    it('should throw error if workout is skipped', async () => {
      const set = createWorkoutSet({ ...workoutSetDefaults, status: 'skipped' });
      const workout = createWorkout({ ...workoutDefaults, status: 'skipped' });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(service.unlog('set-1')).rejects.toThrow(
        'Cannot unlog sets for a skipped workout'
      );
    });

    it('should revert set to pending status and clear actual values', async () => {
      const set = createWorkoutSet({
        ...workoutSetDefaults,
        status: 'completed',
        actual_reps: 10,
        actual_weight: 105,
      });
      const workout = createWorkout(workoutDefaults);
      const revertedSet = createWorkoutSet({
        ...workoutSetDefaults,
        status: 'pending',
        actual_reps: null,
        actual_weight: null,
      });

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.updateKnownSetAndRead.mockResolvedValue(revertedSet);

      const result = await service.unlog('set-1');

      expect(result.status).toBe('pending');
      expect(result.actual_reps).toBeNull();
      expect(result.actual_weight).toBeNull();
      expect(mockWorkoutSetRepo.updateKnownSetAndRead).toHaveBeenCalledWith(versioned(set), {
        actual_reps: null,
        actual_weight: null,
        status: 'pending',
      });
    });

    it('should throw error if update fails', async () => {
      const set = createWorkoutSet({ ...workoutSetDefaults, status: 'completed', actual_reps: 8, actual_weight: 100 });
      const workout = createWorkout(workoutDefaults);

      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.updateKnownSetAndRead.mockResolvedValue(null);

      await expect(service.unlog('set-1')).rejects.toThrow(
        'Failed to update WorkoutSet with id set-1'
      );
    });
  });

  describe('addSetToExercise', () => {
    it('should throw error if workout not found', async () => {
      mockWorkoutRepo.findById.mockResolvedValue(null);

      await expect(
        service.addSetToExercise('workout-1', 'exercise-1')
      ).rejects.toThrow('Workout with id workout-1 not found');
    });

    it('should throw error if workout is completed', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'completed' });
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(
        service.addSetToExercise('workout-1', 'exercise-1')
      ).rejects.toThrow('Cannot add sets to a completed workout');
    });

    it('should throw error if workout is skipped', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'skipped' });
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(
        service.addSetToExercise('workout-1', 'exercise-1')
      ).rejects.toThrow('Cannot add sets to a skipped workout');
    });

    it('should throw error if no existing sets for exercise', async () => {
      const workout = createWorkout(workoutDefaults);
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findByWorkoutAndExercise.mockResolvedValue([]);

      await expect(
        service.addSetToExercise('workout-1', 'exercise-1')
      ).rejects.toThrow('WorkoutSet with id exercise exercise-1 in workout workout-1 not found');
    });

    it('should copy target values from the last set', async () => {
      const workout = createWorkout(workoutDefaults);
      const existingSets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1, target_reps: 8, target_weight: 100 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', set_number: 2, target_reps: 8, target_weight: 100 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-3', set_number: 3, target_reps: 8, target_weight: 100 }),
      ];
      const newSet = createWorkoutSet({ ...workoutSetDefaults, id: 'set-4', set_number: 4 });

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findByWorkoutAndExercise.mockResolvedValue(existingSets);
      mockWorkoutSetRepo.create.mockResolvedValue(newSet);
      mockExerciseRepo.findById.mockResolvedValue(mockExercise);

      await service.addSetToExercise('workout-1', 'exercise-1');

      expect(mockWorkoutSetRepo.create).toHaveBeenCalledWith({
        workout_id: 'workout-1',
        exercise_id: 'exercise-1',
        set_number: 4,
        target_reps: 8,
        target_weight: 100,
      });
    });

    it('should return result with new set and propagation info', async () => {
      const workout = createWorkout(workoutDefaults);
      const existingSets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', set_number: 2 }),
      ];
      const newSet = createWorkoutSet({ ...workoutSetDefaults, id: 'set-3', set_number: 3 });

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findByWorkoutAndExercise.mockResolvedValue(existingSets);
      mockWorkoutSetRepo.create.mockResolvedValue(newSet);
      mockExerciseRepo.findById.mockResolvedValue(mockExercise);

      const result = await service.addSetToExercise('workout-1', 'exercise-1');

      expect(result.currentWorkoutSet).toEqual(newSet);
      expect(typeof result.futureWorkoutsAffected).toBe('number');
      expect(typeof result.futureSetsModified).toBe('number');
    });
  });

  describe('removeSetFromExercise', () => {
    it('should throw error if workout not found', async () => {
      mockWorkoutRepo.findById.mockResolvedValue(null);

      await expect(
        service.removeSetFromExercise('workout-1', 'exercise-1')
      ).rejects.toThrow('Workout with id workout-1 not found');
    });

    it('should throw error if workout is completed', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'completed' });
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(
        service.removeSetFromExercise('workout-1', 'exercise-1')
      ).rejects.toThrow('Cannot remove sets from a completed workout');
    });

    it('should throw error if workout is skipped', async () => {
      const workout = createWorkout({ ...workoutDefaults, status: 'skipped' });
      mockWorkoutRepo.findById.mockResolvedValue(workout);

      await expect(
        service.removeSetFromExercise('workout-1', 'exercise-1')
      ).rejects.toThrow('Cannot remove sets from a skipped workout');
    });

    it('should throw error if no existing sets for exercise', async () => {
      const workout = createWorkout(workoutDefaults);
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findByWorkoutAndExercise.mockResolvedValue([]);

      await expect(
        service.removeSetFromExercise('workout-1', 'exercise-1')
      ).rejects.toThrow('WorkoutSet with id exercise exercise-1 in workout workout-1 not found');
    });

    it('should throw error if trying to remove the last set', async () => {
      const workout = createWorkout(workoutDefaults);
      const existingSets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1 }),
      ];

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findByWorkoutAndExercise.mockResolvedValue(existingSets);

      await expect(
        service.removeSetFromExercise('workout-1', 'exercise-1')
      ).rejects.toThrow('Cannot remove the last set from an exercise');
    });

    it('should throw error if no pending sets to remove', async () => {
      const workout = createWorkout(workoutDefaults);
      const existingSets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1, status: 'completed', actual_reps: 8, actual_weight: 100 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', set_number: 2, status: 'completed', actual_reps: 8, actual_weight: 100 }),
      ];

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findByWorkoutAndExercise.mockResolvedValue(existingSets);

      await expect(
        service.removeSetFromExercise('workout-1', 'exercise-1')
      ).rejects.toThrow('No pending sets to remove');
    });

    it('should only remove pending sets (preserve logged sets)', async () => {
      const workout = createWorkout(workoutDefaults);
      const existingSets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1, status: 'completed', actual_reps: 8, actual_weight: 100 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', set_number: 2, status: 'completed', actual_reps: 8, actual_weight: 100 }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-3', set_number: 3, status: 'pending' }),
      ];

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findByWorkoutAndExercise.mockResolvedValue(existingSets);
      mockWorkoutSetRepo.delete.mockResolvedValue(true);
      mockExerciseRepo.findById.mockResolvedValue(mockExercise);

      await service.removeSetFromExercise('workout-1', 'exercise-1');

      expect(mockWorkoutSetRepo.delete).toHaveBeenCalledWith('set-3');
      expect(mockWorkoutSetRepo.delete).not.toHaveBeenCalledWith('set-1');
      expect(mockWorkoutSetRepo.delete).not.toHaveBeenCalledWith('set-2');
    });

    it('should remove the last pending set by set_number', async () => {
      const workout = createWorkout(workoutDefaults);
      const existingSets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1, status: 'pending' }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', set_number: 2, status: 'pending' }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-3', set_number: 3, status: 'pending' }),
      ];

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findByWorkoutAndExercise.mockResolvedValue(existingSets);
      mockWorkoutSetRepo.delete.mockResolvedValue(true);
      mockExerciseRepo.findById.mockResolvedValue(mockExercise);

      await service.removeSetFromExercise('workout-1', 'exercise-1');

      expect(mockWorkoutSetRepo.delete).toHaveBeenCalledWith('set-3');
    });

    it('should return result with null currentWorkoutSet and propagation info', async () => {
      const workout = createWorkout(workoutDefaults);
      const existingSets = [
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-1', set_number: 1, status: 'pending' }),
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', set_number: 2, status: 'pending' }),
      ];

      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findByWorkoutAndExercise.mockResolvedValue(existingSets);
      mockWorkoutSetRepo.delete.mockResolvedValue(true);
      mockExerciseRepo.findById.mockResolvedValue(mockExercise);

      const result = await service.removeSetFromExercise('workout-1', 'exercise-1');

      expect(result.currentWorkoutSet).toBeNull();
      expect(typeof result.futureWorkoutsAffected).toBe('number');
      expect(typeof result.futureSetsModified).toBe('number');
    });
  });

  describe('offline fencing', () => {
    const offline = {
      attemptId: 'attempt-1',
      writerId: 'phone-1',
      writerGeneration: 1,
      revision: 2,
      status: 'active' as const,
      packageId: 'a'.repeat(64),
      startedAt: '2026-12-29T12:05:00.000Z',
    };

    it('rejects legacy set log, skip, unlog, add, and remove mutations', async () => {
      const workout = createWorkout({ ...workoutDefaults, offline });
      const set = createWorkoutSet(workoutSetDefaults);
      mockWorkoutSetRepo.findVersionedById.mockResolvedValue(versioned(set));
      mockWorkoutRepo.findById.mockResolvedValue(workout);
      mockWorkoutSetRepo.findByWorkoutAndExercise.mockResolvedValue([
        set,
        createWorkoutSet({ ...workoutSetDefaults, id: 'set-2', set_number: 2 }),
      ]);

      await expect(
        service.log('set-1', { actual_reps: 8, actual_weight: 100 })
      ).rejects.toThrow('Workout is managed by an offline session');
      await expect(service.skip('set-1')).rejects.toThrow(
        'Workout is managed by an offline session'
      );
      await expect(service.unlog('set-1')).rejects.toThrow(
        'Workout is managed by an offline session'
      );
      await expect(
        service.addSetToExercise('workout-1', 'exercise-1')
      ).rejects.toThrow('Workout is managed by an offline session');
      await expect(
        service.removeSetFromExercise('workout-1', 'exercise-1')
      ).rejects.toThrow('Workout is managed by an offline session');
      expect(mockWorkoutSetRepo.update).not.toHaveBeenCalled();
      expect(mockWorkoutSetRepo.updateKnownSetAndRead).not.toHaveBeenCalled();
      expect(mockWorkoutSetRepo.create).not.toHaveBeenCalled();
      expect(mockWorkoutSetRepo.delete).not.toHaveBeenCalled();
    });
  });
});
