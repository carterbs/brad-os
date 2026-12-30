import { describe, expect, it } from 'vitest';
import {
  offlineWorkoutOperationSchema,
  offlineWorkoutPackageSchema,
  offlineWorkoutReceiptQuerySchema,
  prepareOfflineWorkoutRequestSchema,
  storedWorkoutOfflineAttemptSchema,
  storedWorkoutOfflineEffectSchema,
  submitOfflineWorkoutOperationsSchema,
  workoutOfflineStateSchema,
} from './workout-offline.schema.js';

const HASH_A = 'a'.repeat(64);
const HASH_B = 'b'.repeat(64);

function validPackage(): Record<string, unknown> {
  return {
    protocolVersion: 1,
    schemaVersion: 1,
    packageId: HASH_A,
    sourceRevision: HASH_B,
    generatedAt: '2026-12-29T12:00:00.000Z',
    expiresAt: '2027-01-12T12:00:00.000Z',
    revision: 0,
    workoutId: 'workout-1',
    status: 'pending',
    mesocycleId: 'meso-1',
    planDayId: 'plan-day-1',
    weekNumber: 1,
    durationWeeks: 7,
    scheduledDate: '2026-12-29',
    timeZone: 'America/New_York',
    planDayName: 'Upper A',
    exercises: [
      {
        exerciseId: 'exercise-1',
        exerciseName: 'Bench Press',
        order: 0,
        restSeconds: 90,
        warmupSets: [
          { warmupNumber: 1, targetWeight: 40, targetReps: 10 },
        ],
        sets: [
          {
            setId: 'set-1',
            setNumber: 1,
            targetWeight: 100,
            targetReps: 10,
            status: 'pending',
            actualWeight: null,
            actualReps: null,
          },
        ],
      },
    ],
  };
}

function operation(kind: string, payload: Record<string, unknown>): Record<string, unknown> {
  return {
    protocolVersion: 1,
    operationId: `operation-${kind}`,
    workoutId: 'workout-1',
    attemptId: 'attempt-1',
    scope: {
      installationId: 'installation-1',
      environment: 'dev',
      pairingId: 'pairing-1',
    },
    writerId: 'phone-1',
    writerGeneration: 1,
    localSequence: 1,
    expectedRevision: 0,
    kind,
    payload,
  };
}

describe('workout offline protocol schemas', () => {
  describe('offlineWorkoutPackageSchema', () => {
    it('accepts the immutable camelCase package with stable exercise and set identities', () => {
      const parsed = offlineWorkoutPackageSchema.parse(validPackage());

      expect(parsed.workoutId).toBe('workout-1');
      expect(parsed.exercises[0]?.sets[0]?.setId).toBe('set-1');
      expect(parsed.timeZone).toBe('America/New_York');
    });

    it('rejects incomplete packages, invalid time zones, and unknown fields', () => {
      const missingSets = validPackage();
      missingSets['exercises'] = [
        {
          exerciseId: 'exercise-1',
          exerciseName: 'Bench Press',
          order: 0,
          restSeconds: 90,
          warmupSets: [],
          sets: [],
        },
      ];
      const invalidTimeZone = { ...validPackage(), timeZone: 'Mars/Olympus' };
      const unknownField = { ...validPackage(), unexpected: true };

      expect(offlineWorkoutPackageSchema.safeParse(missingSets).success).toBe(false);
      expect(offlineWorkoutPackageSchema.safeParse(invalidTimeZone).success).toBe(false);
      expect(offlineWorkoutPackageSchema.safeParse(unknownField).success).toBe(false);
    });

    it('accepts omitted optional package fields from Swift re-encoding', () => {
      const pkg = validPackage();
      delete pkg['durationWeeks'];
      delete pkg['timeZone'];
      const exercises = pkg['exercises'];
      if (Array.isArray(exercises)) {
        const firstExercise = exercises[0] as Record<string, unknown>;
        const sets = firstExercise['sets'];
        if (Array.isArray(sets)) {
          const firstSet = sets[0] as Record<string, unknown>;
          delete firstSet['actualWeight'];
          delete firstSet['actualReps'];
        }
      }

      const parsed = offlineWorkoutPackageSchema.safeParse(pkg);

      expect(parsed.success).toBe(true);
    });
  });

  describe('offlineWorkoutOperationSchema', () => {
    it('accepts start, set mutation, and completion operations', () => {
      const start = offlineWorkoutOperationSchema.parse(
        operation('start', {
          package: validPackage(),
          startedAt: '2026-12-29T12:05:00.000Z',
        })
      );
      const logSet = offlineWorkoutOperationSchema.parse(
        operation('logSet', {
          setId: 'set-1',
          actualReps: 10,
          actualWeight: 102.5,
        })
      );
      const complete = offlineWorkoutOperationSchema.parse(
        operation('complete', {
          completedAt: '2026-12-29T12:45:00.000Z',
          confirmedRemainingSets: true,
        })
      );

      expect(start.kind).toBe('start');
      expect(logSet.kind).toBe('logSet');
      expect(complete.kind).toBe('complete');
    });

    it('rejects mismatched payloads, invalid measured values, and unknown properties', () => {
      const mismatched = offlineWorkoutOperationSchema.safeParse(
        operation('logSet', {
          package: validPackage(),
          startedAt: '2026-12-29T12:05:00.000Z',
        })
      );
      const fractionalReps = offlineWorkoutOperationSchema.safeParse(
        operation('logSet', {
          setId: 'set-1',
          actualReps: 9.5,
          actualWeight: 100,
        })
      );
      const unknown = offlineWorkoutOperationSchema.safeParse({
        ...operation('skipSet', { setId: 'set-1' }),
        unexpected: 'no',
      });

      expect(mismatched.success).toBe(false);
      expect(fractionalReps.success).toBe(false);
      expect(unknown.success).toBe(false);
    });

    it('defaults omitted completion confirmation to false', () => {
      const parsed = offlineWorkoutOperationSchema.parse(
        operation('complete', {
          completedAt: '2026-12-29T12:45:00.000Z',
        })
      );

      expect(parsed.kind).toBe('complete');
      if (parsed.kind === 'complete') {
        expect(parsed.payload.confirmedRemainingSets).toBe(false);
      }
    });
  });

  describe('request and receipt schemas', () => {
    it('accepts an empty prepare body and a valid time zone', () => {
      const empty = prepareOfflineWorkoutRequestSchema.safeParse(undefined);
      const withZone = prepareOfflineWorkoutRequestSchema.safeParse({
        protocolVersion: 1,
        timeZone: 'America/New_York',
      });

      expect(empty.success).toBe(true);
      expect(withZone.success).toBe(true);
    });

    it('accepts operation envelopes and bare operation arrays while rejecting empty batches', () => {
      const start = operation('start', {
        package: validPackage(),
        startedAt: '2026-12-29T12:05:00.000Z',
      });
      const envelope = submitOfflineWorkoutOperationsSchema.safeParse({
        protocolVersion: 1,
        operations: [start],
      });
      const bare = submitOfflineWorkoutOperationsSchema.safeParse([start]);
      const empty = submitOfflineWorkoutOperationsSchema.safeParse({
        protocolVersion: 1,
        operations: [],
      });

      expect(envelope.success).toBe(true);
      expect(bare.success).toBe(true);
      expect(empty.success).toBe(false);
    });

    it('validates optional scope filters for receipt lookup', () => {
      const valid = offlineWorkoutReceiptQuerySchema.safeParse({
        installationId: 'installation-1',
        environment: 'prod',
        pairingId: 'pairing-1',
      });
      const invalid = offlineWorkoutReceiptQuerySchema.safeParse({
        environment: 'staging',
      });

      expect(valid.success).toBe(true);
      expect(invalid.success).toBe(false);
    });
  });

  describe('stored offline state schemas', () => {
    it('round-trips workout state, attempt state, and completion effects', () => {
      const state = workoutOfflineStateSchema.parse({
        attemptId: 'attempt-1',
        writerId: 'phone-1',
        writerGeneration: 1,
        revision: 2,
        status: 'active',
        packageId: HASH_A,
        startedAt: '2026-12-29T12:05:00.000Z',
        exerciseOrder: ['exercise-1'],
      });
      const attempt = storedWorkoutOfflineAttemptSchema.parse({
        attemptId: 'attempt-1',
        workoutId: 'workout-1',
        scope: {
          installationId: 'installation-1',
          environment: 'dev',
          pairingId: 'pairing-1',
        },
        writerId: 'phone-1',
        writerGeneration: 1,
        packageId: HASH_A,
        package: validPackage(),
        status: 'active',
        revision: 2,
        lastLocalSequence: 2,
        startedAt: '2026-12-29T12:05:00.000Z',
        completedAt: null,
        mappings: {
          'client-set-1': {
            clientSetId: 'client-set-1',
            setId: 'set-extra',
            setNumber: 4,
            exerciseId: 'exercise-1',
          },
        },
        removedSetIds: [],
        acceptedOperationIds: ['operation-start', 'operation-logSet'],
        startOperationId: 'operation-start',
        completedOperationId: null,
        effectIds: [],
        exerciseOrder: ['exercise-1'],
        updatedAt: '2026-12-29T12:10:00.000Z',
      });
      const effect = storedWorkoutOfflineEffectSchema.parse({
        effectId: 'workout-1:progression',
        workoutId: 'workout-1',
        attemptId: 'attempt-1',
        operationId: 'operation-complete',
        kind: 'progression',
        status: 'applied',
        appliedAt: '2026-12-29T12:45:00.000Z',
      });

      expect(state.revision).toBe(2);
      expect(attempt.mappings['client-set-1']?.setId).toBe('set-extra');
      expect(effect.status).toBe('applied');
    });
  });
});
