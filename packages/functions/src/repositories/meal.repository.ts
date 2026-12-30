import type { Firestore } from 'firebase-admin/firestore';
import type { Meal, CreateMealDTO, UpdateMealDTO } from '../shared.js';
import { BaseRepository } from './base.repository.js';
import {
  isRecord,
  readBoolean,
  readEnum,
  readNullableString,
  readNumber,
  readString,
} from './firestore-type-guards.js';

export class MealRepository extends BaseRepository<
  Meal,
  CreateMealDTO,
  UpdateMealDTO & Record<string, unknown>
> {
  constructor(db?: Firestore) {
    super('meals', db);
  }

  async create(data: CreateMealDTO): Promise<Meal> {
    const timestamps = this.createTimestamps();
    const mealData = {
      name: data.name,
      meal_type: data.meal_type,
      audience: data.audience,
      effort: data.effort,
      has_red_meat: data.has_red_meat,
      prep_ahead: data.prep_ahead,
      url: data.url,
      last_planned: null,
      ...timestamps,
    };

    const docRef = await this.collection.add(mealData);
    const meal: Meal = {
      id: docRef.id,
      ...mealData,
    };

    return meal;
  }

  protected parseEntity(
    id: string,
    data: Record<string, unknown>
  ): Meal | null {
    const name = readString(data, 'name');
    const mealType = readEnum(data, 'meal_type', [
      'breakfast',
      'lunch',
      'dinner',
    ] as const);
    const rawAudience = data['audience'];
    const audience =
      rawAudience === undefined
        ? 'family'
        : readEnum(data, 'audience', ['family', 'adult'] as const);
    const effort = readNumber(data, 'effort');
    const hasRedMeat = readBoolean(data, 'has_red_meat');
    const prepAhead = readBoolean(data, 'prep_ahead');
    const url = readNullableString(data, 'url');
    const rawLastPlanned = data['last_planned'];
    const lastPlanned =
      rawLastPlanned === undefined || rawLastPlanned === null
        ? null
        : readString(data, 'last_planned');
    const createdAt = readString(data, 'created_at');
    const updatedAt = readString(data, 'updated_at');

    if (
      name === null ||
      mealType === null ||
      audience === null ||
      effort === null ||
      hasRedMeat === null ||
      prepAhead === null ||
      url === undefined ||
      createdAt === null ||
      updatedAt === null ||
      (rawLastPlanned !== undefined &&
        rawLastPlanned !== null &&
        lastPlanned === null)
    ) {
      return null;
    }

    return {
      id,
      name,
      meal_type: mealType,
      audience,
      effort,
      has_red_meat: hasRedMeat,
      prep_ahead: prepAhead,
      url,
      last_planned: lastPlanned,
      created_at: createdAt,
      updated_at: updatedAt,
    };
  }

  async findAll(): Promise<Meal[]> {
    const snapshot = await this.collection.orderBy('name').get();
    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.parseEntity(doc.id, data);
      })
      .filter((meal): meal is Meal => meal !== null);
  }

  async findByType(mealType: string): Promise<Meal[]> {
    const snapshot = await this.collection
      .where('meal_type', '==', mealType)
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
      .filter((meal): meal is Meal => meal !== null);
  }

  async updateLastPlanned(
    id: string,
    timestamp: string | null
  ): Promise<Meal | null> {
    const existing = await this.findById(id);
    if (!existing) {
      return null;
    }

    await this.writeLastPlanned(id, timestamp);
    return this.findById(id);
  }

  async updateLastPlannedForMeals(updates: ReadonlyMap<string, string | null>): Promise<void> {
    const entries = [...updates];
    let existing: Map<string, Meal>;
    try {
      existing = await this.readByIds([...updates.keys()], 'path');
    } catch {
      // A single invalid reference must not prevent valid meals from updating.
      // Fall back only before any writes have started.
      await Promise.all(entries.map(([id, timestamp]) => this.updateLastPlanned(id, timestamp)));
      return;
    }

    // Reconciliation consumes no meal data after the writes. Keep each update
    // independent so one failure doesn't roll back the other meals.
    await Promise.all(entries
      .filter(([id]) => existing.has(id))
      .map(([id, timestamp]) => this.writeLastPlanned(id, timestamp)));
  }

  private async writeLastPlanned(id: string, timestamp: string | null): Promise<void> {
    await this.collection.doc(id).update({
      last_planned: timestamp,
      updated_at: this.updateTimestamp(),
    });
  }
}
