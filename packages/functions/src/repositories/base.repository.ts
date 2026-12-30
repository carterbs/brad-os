import {
  type Firestore,
  type CollectionReference,
  type DocumentData,
  type DocumentSnapshot,
} from 'firebase-admin/firestore';
import { getFirestoreDb, getCollectionName } from '../firebase.js';
import {
  type TelemetryOperation,
} from '../types/telemetry.js';
import { runWithTelemetrySpan } from '../runtime/telemetry/runtime.js';
import { isRecord } from './firestore-type-guards.js';

export abstract class BaseRepository<
  T extends { id: string },
  CreateDTO,
  UpdateDTO extends Record<string, unknown>,
> {
  protected db: Firestore;
  protected baseCollectionName: string;
  protected includeTimestampOnUpdate = true;

  constructor(collectionName: string, db?: Firestore) {
    this.db = db ?? getFirestoreDb();
    this.baseCollectionName = collectionName;
  }

  protected get collection(): CollectionReference<DocumentData> {
    return this.db.collection(getCollectionName(this.baseCollectionName));
  }

  abstract create(data: CreateDTO): Promise<T>;
  abstract findAll(): Promise<T[]>;
  protected abstract parseEntity(
    id: string,
    data: Record<string, unknown>
  ): T | null;

  async findById(id: string): Promise<T | null> {
    return this.withFirestoreSpan('read', async () => {
      const doc = await this.collection.doc(id).get();
      if (!doc.exists) {
        return null;
      }

      return this.docToEntity(doc);
    });
  }

  protected async readByIds(
    ids: readonly string[],
    keyBy: 'document' | 'path' = 'document'
  ): Promise<Map<string, T>> {
    const entities = new Map<string, T>();
    if (ids.length === 0) return entities;

    return this.withFirestoreSpan('read', async () => {
      const collection = this.collection;
      const paths = [...new Set(ids)];
      const refs = paths.map((path) => collection.doc(path));
      // getAll preserves request order. Relative paths may have the same leaf ID.
      for (const [index, doc] of (await this.db.getAll(...refs)).entries()) {
        const entity = this.docToEntity(doc);
        const key = keyBy === 'path' ? paths[index] : doc.id;
        if (entity !== null && key !== undefined) entities.set(key, entity);
      }
      return entities;
    });
  }

  async update(id: string, data: UpdateDTO): Promise<T | null> {
    return this.withFirestoreSpan('update', async () => {
      const existing = await this.findById(id);
      if (!existing) {
        return null;
      }

      const updates = this.buildUpdatePayload(data);

      if (Object.keys(updates).length === 0) {
        return existing;
      }

      if (this.includeTimestampOnUpdate) {
        updates['updated_at'] = this.updateTimestamp();
      }

      await this.collection.doc(id).update(updates);
      return this.findById(id);
    });
  }

  protected buildUpdatePayload(data: UpdateDTO): Record<string, unknown> {
    const updates: Record<string, unknown> = {};
    for (const [key, value] of Object.entries(data)) {
      if (value !== undefined) {
        updates[key] = value;
      }
    }
    return updates;
  }

  async delete(id: string): Promise<boolean> {
    return this.withFirestoreSpan('delete', async () => {
      const existing = await this.findById(id);
      if (!existing) {
        return false;
      }
      await this.collection.doc(id).delete();
      return true;
    });
  }

  protected async withFirestoreSpan<T>(
    operation: TelemetryOperation,
    callback: () => Promise<T>
  ): Promise<T> {
    return runWithTelemetrySpan(
      {
        name: 'firestore.operation',
        kind: 'client',
        attributes: {
          'brados.dependency': 'firestore',
          'brados.operation': operation,
          'brados.source': 'api',
        },
      },
      async (span) => {
        try {
          const result = await callback();
          span.setOutcome('success');
          return result;
        } catch (error) {
          span.setOutcome('error', 'storage');
          throw error;
        }
      }
    );
  }

  protected updateTimestamp(): string {
    return new Date().toISOString();
  }

  protected createTimestamps(): { created_at: string; updated_at: string } {
    const now = new Date().toISOString();
    return { created_at: now, updated_at: now };
  }

  protected docToEntity(doc: DocumentSnapshot<DocumentData>): T | null {
    const data = doc.data();
    if (!isRecord(data)) {
      return null;
    }
    return this.parseEntity(doc.id, data);
  }
}
