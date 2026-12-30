import { FieldValue, type Firestore } from 'firebase-admin/firestore';
import type {
  Exercise,
  CreateExerciseDTO,
  EquipmentSetup,
  UpdateExerciseDTO,
  UpdateEquipmentSetupDTO,
} from '../shared.js';
import { BaseRepository } from './base.repository.js';
import { getCollectionName } from '../firebase.js';
import { AppError } from '../types/errors.js';
import { equipmentSetupSchema } from '../schemas/exercise.schema.js';
import {
  isRecord,
  readBoolean,
  readNumber,
  readString,
} from './firestore-type-guards.js';

export class EquipmentSetupConflictError extends AppError {
  constructor(currentRevision: number, currentSetup: EquipmentSetup | null) {
    super(
      409,
      'CONFLICT',
      'Equipment setup changed on another device. Reload and try again.',
      {
        current_revision: currentRevision,
        current_setup: currentSetup,
      }
    );
  }
}

export class ExerciseRepository extends BaseRepository<
  Exercise,
  CreateExerciseDTO,
  UpdateExerciseDTO & Record<string, unknown>
> {
  constructor(db?: Firestore) {
    super('exercises', db);
  }

  async create(data: CreateExerciseDTO): Promise<Exercise> {
    const timestamps = this.createTimestamps();
    const exerciseData = {
      name: data.name,
      weight_increment: data.weight_increment ?? 5.0,
      is_custom: data.is_custom ?? false,
      ...timestamps,
    };

    const docRef = await this.collection.add(exerciseData);
    const exercise: Exercise = {
      id: docRef.id,
      ...exerciseData,
    };

    return exercise;
  }

  protected parseEntity(id: string, data: Record<string, unknown>): Exercise | null {
    const name = readString(data, 'name');
    const weightIncrement = readNumber(data, 'weight_increment');
    const isCustom = readBoolean(data, 'is_custom');
    const createdAt = readString(data, 'created_at');
    const updatedAt = readString(data, 'updated_at');

    if (
      name === null ||
      weightIncrement === null ||
      isCustom === null ||
      createdAt === null ||
      updatedAt === null
    ) {
      return null;
    }

    const parsedSetup = equipmentSetupSchema.safeParse(data['equipment_setup']);

    return {
      id,
      name,
      weight_increment: weightIncrement,
      is_custom: isCustom,
      created_at: createdAt,
      updated_at: updatedAt,
      ...(parsedSetup.success ? { equipment_setup: parsedSetup.data } : {}),
    };
  }

  async findByIds(ids: readonly string[]): Promise<Map<string, Exercise>> {
    const exercises = new Map<string, Exercise>();
    if (ids.length === 0) return exercises;

    return this.withFirestoreSpan('read', async () => {
      const collection = this.collection;
      const refs = [...new Set(ids)].map((id) => collection.doc(id));
      for (const doc of await this.db.getAll(...refs)) {
        const exercise = this.docToEntity(doc);
        if (exercise !== null) exercises.set(doc.id, exercise);
      }
      return exercises;
    });
  }

  async updateEquipmentSetup(
    id: string,
    data: UpdateEquipmentSetupDTO
  ): Promise<Exercise | null> {
    const ref = this.collection.doc(id);
    return this.db.runTransaction(async (transaction) => {
      const exercise = this.docToEntity(await transaction.get(ref));
      if (exercise === null) {
        return null;
      }

      const current = exercise.equipment_setup ?? null;
      const currentRevision = current?.revision ?? 0;
      if (data.expected_revision !== currentRevision) {
        throw new EquipmentSetupConflictError(currentRevision, current);
      }

      const equipmentLabel = data.equipment_label === undefined
        ? current?.equipment_label ?? null
        : data.equipment_label;
      const cues = data.cues === undefined
        ? current?.cues ?? []
        : data.cues ?? [];
      const nextSetup: EquipmentSetup = {
        schema_version: 1,
        revision: currentRevision + 1,
        equipment_label: equipmentLabel,
        cues,
        updated_at: this.updateTimestamp(),
      };

      transaction.update(ref, {
        equipment_setup: nextSetup,
        updated_at: nextSetup.updated_at,
      });

      return {
        ...exercise,
        equipment_setup: nextSetup,
        updated_at: nextSetup.updated_at,
      };
    });
  }

  async clearEquipmentSetup(id: string, expectedRevision: number): Promise<Exercise | null> {
    const ref = this.collection.doc(id);
    return this.db.runTransaction(async (transaction) => {
      const exercise = this.docToEntity(await transaction.get(ref));
      if (exercise === null) {
        return null;
      }

      const current = exercise.equipment_setup ?? null;
      const currentRevision = current?.revision ?? 0;
      if (expectedRevision !== currentRevision) {
        throw new EquipmentSetupConflictError(currentRevision, current);
      }
      if (current === null) {
        return exercise;
      }

      const updatedAt = this.updateTimestamp();
      transaction.update(ref, {
        equipment_setup: FieldValue.delete(),
        updated_at: updatedAt,
      });
      const cleared: Exercise = { ...exercise, updated_at: updatedAt };
      delete cleared.equipment_setup;
      return cleared;
    });
  }

  async findByName(name: string): Promise<Exercise | null> {
    const snapshot = await this.collection.where('name', '==', name).limit(1).get();
    if (snapshot.empty) {
      return null;
    }
    const doc = snapshot.docs[0];
    if (!doc || !isRecord(doc.data())) {
      return null;
    }
    return this.parseEntity(doc.id, doc.data());
  }

  async findAll(): Promise<Exercise[]> {
    const snapshot = await this.collection.orderBy('name').get();
    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((exercise): exercise is Exercise => exercise !== null);
  }

  async findDefaultExercises(): Promise<Exercise[]> {
    const snapshot = await this.collection
      .where('is_custom', '==', false)
      .orderBy('name')
      .get();
    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((exercise): exercise is Exercise => exercise !== null);
  }

  async findCustomExercises(): Promise<Exercise[]> {
    const snapshot = await this.collection
      .where('is_custom', '==', true)
      .orderBy('name')
      .get();
    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((exercise): exercise is Exercise => exercise !== null);
  }

  async isInUse(id: string): Promise<boolean> {
    const planDayExercisesCollection = this.db.collection(
      getCollectionName('plan_day_exercises')
    );
    const snapshot = await planDayExercisesCollection
      .where('exercise_id', '==', id)
      .limit(1)
      .get();
    return !snapshot.empty;
  }
}
