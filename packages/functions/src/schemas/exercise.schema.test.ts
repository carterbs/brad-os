import { describe, expect, it } from 'vitest';
import {
  clearEquipmentSetupQuerySchema,
  createExerciseSchema,
  equipmentSetupSchema,
  updateEquipmentSetupSchema,
  updateExerciseSchema,
} from './exercise.schema.js';

describe('exercise schema', () => {
  it('accepts valid create payload with defaults', () => {
    const result = createExerciseSchema.safeParse({ name: 'Bench Press' });

    expect(result.success).toBe(true);
    if (result.success) {
      expect(result.data.name).toBe('Bench Press');
      expect(result.data.weight_increment).toBe(5);
      expect(result.data.is_custom).toBe(true);
    }
  });

  it('rejects create payload missing or invalid name', () => {
    const missingName = createExerciseSchema.safeParse({ weight_increment: 5, is_custom: true });
    const emptyName = createExerciseSchema.safeParse({
      name: '',
      weight_increment: 5,
      is_custom: true,
    });
    const longName = createExerciseSchema.safeParse({
      name: 'a'.repeat(101),
      weight_increment: 5,
      is_custom: true,
    });

    expect(missingName.success).toBe(false);
    expect(emptyName.success).toBe(false);
    expect(longName.success).toBe(false);
  });

  it('rejects non-positive weight increment in create schema', () => {
    const result = createExerciseSchema.safeParse({ name: 'Squat', weight_increment: 0 });
    const negativeResult = createExerciseSchema.safeParse({ name: 'Squat', weight_increment: -2.5 });

    expect(result.success).toBe(false);
    expect(negativeResult.success).toBe(false);
  });

  it('accepts partial updates for exercise', () => {
    const nameOnly = updateExerciseSchema.safeParse({ name: 'Deadlift' });
    const weightOnly = updateExerciseSchema.safeParse({ weight_increment: 2.5 });
    const emptyPayload = updateExerciseSchema.safeParse({});

    expect(nameOnly.success).toBe(true);
    expect(weightOnly.success).toBe(true);
    expect(emptyPayload.success).toBe(true);
  });

  it('rejects invalid partial updates for exercise', () => {
    const invalidName = updateExerciseSchema.safeParse({ name: '' });
    const longName = updateExerciseSchema.safeParse({ name: 'a'.repeat(101) });
    const invalidWeight = updateExerciseSchema.safeParse({ weight_increment: 0 });

    expect(invalidName.success).toBe(false);
    expect(longName.success).toBe(false);
    expect(invalidWeight.success).toBe(false);
  });

  describe('equipment setup', () => {
    const validCue = {
      id: 'cue-pulley',
      label: 'Pulley',
      value: 'low mark',
    };

    it('accepts a stored setup with ordered cues', () => {
      const result = equipmentSetupSchema.safeParse({
        schema_version: 1,
        revision: 2,
        equipment_label: 'Arcadia',
        cues: [validCue],
        updated_at: '2026-12-29T12:00:00.000Z',
      });

      expect(result.success).toBe(true);
      if (result.success) {
        expect(result.data.schema_version).toBe(1);
        expect(result.data.revision).toBe(2);
        expect(result.data.cues[0]).toEqual(validCue);
      }
    });

    it('trims patch fields and drops completely blank cue rows', () => {
      const result = updateEquipmentSetupSchema.safeParse({
        expected_revision: 0,
        equipment_label: '  Arcadia  ',
        cues: [
          { id: 'cue-blank', label: '   ', value: '   ' },
          { id: 'cue-pulley', label: ' Pulley ', value: ' low mark ' },
        ],
      });

      expect(result.success).toBe(true);
      if (result.success) {
        expect(result.data.equipment_label).toBe('Arcadia');
        expect(result.data.cues).toEqual([validCue]);
      }
    });

    it('accepts explicit field clears without requiring every field', () => {
      const labelClear = updateEquipmentSetupSchema.safeParse({
        expected_revision: 1,
        equipment_label: null,
      });
      const cuesClear = updateEquipmentSetupSchema.safeParse({
        expected_revision: 1,
        cues: null,
      });

      expect(labelClear.success).toBe(true);
      expect(cuesClear.success).toBe(true);
    });

    it('rejects setup fields beyond the documented limits', () => {
      const longLabel = updateEquipmentSetupSchema.safeParse({
        expected_revision: 0,
        equipment_label: 'a'.repeat(81),
      });
      const tooManyCues = updateEquipmentSetupSchema.safeParse({
        expected_revision: 0,
        cues: Array.from({ length: 9 }, (_, index) => ({
          id: `cue-${index}`,
          label: 'Label',
          value: 'Value',
        })),
      });
      const longCueLabel = updateEquipmentSetupSchema.safeParse({
        expected_revision: 0,
        cues: [{ id: 'cue-1', label: 'a'.repeat(41), value: 'Value' }],
      });
      const longCueValue = updateEquipmentSetupSchema.safeParse({
        expected_revision: 0,
        cues: [{ id: 'cue-1', label: 'Label', value: 'a'.repeat(161) }],
      });

      expect(longLabel.success).toBe(false);
      expect(tooManyCues.success).toBe(false);
      expect(longCueLabel.success).toBe(false);
      expect(longCueValue.success).toBe(false);
    });

    it('rejects incomplete, duplicate, or control-character cues', () => {
      const halfBlankCue = updateEquipmentSetupSchema.safeParse({
        expected_revision: 0,
        cues: [{ id: 'cue-1', label: 'Pulley', value: '   ' }],
      });
      const duplicateIDs = updateEquipmentSetupSchema.safeParse({
        expected_revision: 0,
        cues: [validCue, { ...validCue, label: 'Pin', value: '4' }],
      });
      const controlCharacter = updateEquipmentSetupSchema.safeParse({
        expected_revision: 0,
        cues: [{ id: 'cue-1', label: 'Pulley', value: 'low\u0000mark' }],
      });

      expect(halfBlankCue.success).toBe(false);
      expect(duplicateIDs.success).toBe(false);
      expect(controlCharacter.success).toBe(false);
    });

    it('rejects empty, negative-revision, and unknown patch fields', () => {
      const emptyPatch = updateEquipmentSetupSchema.safeParse({ expected_revision: 0 });
      const negativeRevision = updateEquipmentSetupSchema.safeParse({
        expected_revision: -1,
        equipment_label: 'Arcadia',
      });
      const unknownField = updateEquipmentSetupSchema.safeParse({
        expected_revision: 0,
        equipment_label: 'Arcadia',
        photo_reference: 'not-enabled',
      });

      expect(emptyPatch.success).toBe(false);
      expect(negativeRevision.success).toBe(false);
      expect(unknownField.success).toBe(false);
    });

    it('coerces the explicit-clear query revision and rejects it when missing', () => {
      const parsed = clearEquipmentSetupQuerySchema.safeParse({ expected_revision: '3' });
      const missing = clearEquipmentSetupQuerySchema.safeParse({});

      expect(parsed.success).toBe(true);
      if (parsed.success) {
        expect(parsed.data.expected_revision).toBe(3);
      }
      expect(missing.success).toBe(false);
    });
  });
});
