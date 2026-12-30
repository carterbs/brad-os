/**
 * Cycling Activity Repository
 *
 * Encapsulates user-scoped cycling activities and stream data persistence.
 *
 * Collections structure:
 * - /users/{userId}/cyclingActivities/{activityId}
 * - /users/{userId}/cyclingActivities/{activityId}/streams/data
 */

import type { Firestore } from 'firebase-admin/firestore';
import { createHash } from 'node:crypto';
import { getFirestoreDb, getCollectionName } from '../firebase.js';
import type {
  CyclingActivity,
  CyclingActivityIdentityEvidence,
  CyclingActivityImport,
  ActivityStreamData,
  CyclingActivityUpdate,
  StravaPeakPowerRefresh,
  DeleteCyclingActivityResult,
} from '../types/cycling.js';
import {
  cyclingActivityDocSchema,
  cyclingActivityIdentityEvidenceSchema,
} from '../schemas/cycling.schema.js';
import { ConflictError, ValidationError } from '../types/errors.js';
import {
  isRecord,
  readNumber,
  readString,
  readNumberArray,
} from './firestore-type-guards.js';

const IMPORT_KEYS_COLLECTION = 'cyclingActivityImportKeys';
const MAX_VALIDATED_STREAM_VERSIONS = 512;
const STREAM_DATA_BATCH_SIZE = 12;

/** Return a fingerprint only when all independent identity facts are present. */
export function cyclingActivityIdentityFingerprint(
  evidence: CyclingActivityIdentityEvidence | undefined
): string | null {
  if (
    evidence === undefined ||
    typeof evidence.startTime !== 'string' ||
    typeof evidence.elapsedSeconds !== 'number' ||
    !Number.isInteger(evidence.elapsedSeconds) ||
    evidence.elapsedSeconds <= 0 ||
    typeof evidence.distanceMeters !== 'number' ||
    !Number.isFinite(evidence.distanceMeters) ||
    evidence.distanceMeters <= 0 ||
    typeof evidence.totalWorkKilojoules !== 'number' ||
    !Number.isFinite(evidence.totalWorkKilojoules) ||
    evidence.totalWorkKilojoules <= 0
  ) {
    return null;
  }

  const startMilliseconds = Date.parse(evidence.startTime);
  if (!Number.isFinite(startMilliseconds)) {
    return null;
  }

  const facts = [
    new Date(startMilliseconds).toISOString(),
    evidence.elapsedSeconds,
    evidence.distanceMeters,
    evidence.totalWorkKilojoules,
  ];
  return createHash('sha256').update(JSON.stringify(facts)).digest('hex');
}

function stableKey(value: string): string {
  return createHash('sha256').update(value).digest('hex');
}

function sourceRecordIdFor(activity: CyclingActivityImport): string {
  const sourceRecordId =
    activity.sourceRecordId ??
    activity.sourceIdentities?.[activity.source] ??
    (activity.source === 'strava' && activity.stravaId !== undefined
      ? String(activity.stravaId)
      : undefined);
  if (sourceRecordId === undefined || sourceRecordId.trim().length === 0) {
    throw new ValidationError('A source record ID is required for imported activities');
  }
  if (
    activity.source === 'strava' &&
    activity.stravaId !== undefined &&
    sourceRecordId !== String(activity.stravaId)
  ) {
    throw new ValidationError('Strava source record ID must match the legacy Strava ID');
  }
  return sourceRecordId;
}

function readIndexActivityId(data: unknown): string | null {
  if (!isRecord(data)) {
    return null;
  }
  return readString(data, 'activityId');
}

function activityDataFromImport(
  activity: CyclingActivityImport,
  userId: string,
  sourceIdentities: Record<string, string>,
  identityEvidence: CyclingActivityIdentityEvidence | undefined
): Record<string, unknown> {
  const data: Record<string, unknown> = {
    userId,
    date: activity.date,
    ...(activity.name ? { name: activity.name } : {}),
    durationMinutes: activity.durationMinutes,
    avgPower: activity.avgPower,
    normalizedPower: activity.normalizedPower,
    maxPower: activity.maxPower,
    avgHeartRate: activity.avgHeartRate,
    maxHeartRate: activity.maxHeartRate,
    tss: activity.tss,
    intensityFactor: activity.intensityFactor,
    type: activity.type,
    source: activity.source,
    sourceIdentities,
    createdAt: activity.createdAt ?? new Date().toISOString(),
  };

  if (activity.stravaId !== undefined) data['stravaId'] = activity.stravaId;
  if (activity.distanceMeters !== undefined) data['distanceMeters'] = activity.distanceMeters;
  if (identityEvidence !== undefined) data['identityEvidence'] = identityEvidence;
  if (activity.ef !== undefined) data['ef'] = activity.ef;
  if (activity.peak5MinPower !== undefined) data['peak5MinPower'] = activity.peak5MinPower;
  if (activity.peak20MinPower !== undefined) data['peak20MinPower'] = activity.peak20MinPower;
  if (activity.hrCompleteness !== undefined) data['hrCompleteness'] = activity.hrCompleteness;
  return data;
}

export class CyclingActivityRepository {
  private db: Firestore;
  // Only the full document path and its validated Firestore version are retained.
  private readonly validatedStreams = new Map<string, FirebaseFirestore.Timestamp>();

  constructor(db?: Firestore) {
    this.db = db ?? getFirestoreDb();
  }

  /**
   * Get the user document reference.
   */
  private getUserDoc(userId: string): FirebaseFirestore.DocumentReference {
    const usersCollection = getCollectionName('users');
    return this.db.collection(usersCollection).doc(userId);
  }

  /**
   * Map a Firestore document to a CyclingActivity.
   */
  private mapActivityDoc(
    id: string,
    data: FirebaseFirestore.DocumentData
  ): CyclingActivity | null {
    const parsed = cyclingActivityDocSchema.safeParse(data);
    if (!parsed.success) {
      return null;
    }

    return {
      id,
      stravaId: parsed.data.stravaId,
      ...(parsed.data.name ? { name: parsed.data.name } : {}),
      userId: parsed.data.userId,
      date: parsed.data.date,
      durationMinutes: parsed.data.durationMinutes,
      distanceMeters: parsed.data.distanceMeters,
      avgPower: parsed.data.avgPower,
      normalizedPower: parsed.data.normalizedPower,
      maxPower: parsed.data.maxPower,
      avgHeartRate: parsed.data.avgHeartRate,
      maxHeartRate: parsed.data.maxHeartRate,
      tss: parsed.data.tss,
      intensityFactor: parsed.data.intensityFactor,
      type: parsed.data.type,
      source: parsed.data.source,
      sourceIdentities:
        parsed.data.sourceIdentities ??
        (parsed.data.stravaId === undefined
          ? {}
          : { strava: String(parsed.data.stravaId) }),
      identityEvidence: parsed.data.identityEvidence,
      ef: parsed.data.ef,
      peak5MinPower: parsed.data.peak5MinPower,
      peak20MinPower: parsed.data.peak20MinPower,
      hrCompleteness: parsed.data.hrCompleteness,
      createdAt: parsed.data.createdAt,
    };
  }

  /**
   * Get cycling activities for a user, most recent first.
   *
   * @param userId - The user ID
   * @param limit - Optional limit on number of results
   * @returns Array of cycling activities
   */
  async findAllByUser(
    userId: string,
    limit?: number
  ): Promise<CyclingActivity[]> {
    const userDoc = this.getUserDoc(userId);
    let query = userDoc.collection('cyclingActivities').orderBy('date', 'desc');

    if (limit !== undefined && limit > 0) {
      query = query.limit(limit);
    }

    const snapshot = await query.get();

    return snapshot.docs
      .map((doc) => {
        const data = doc.data();
        if (!isRecord(data)) {
          return null;
        }
        return this.mapActivityDoc(doc.id, data);
      })
      .filter((activity): activity is CyclingActivity => activity !== null);
  }

  /**
   * Get a cycling activity by ID.
   *
   * @param userId - The user ID
   * @param activityId - The activity ID
   * @returns The cycling activity or null if not found
   */
  async findById(
    userId: string,
    activityId: string
  ): Promise<CyclingActivity | null> {
    const userDoc = this.getUserDoc(userId);
    const doc = await userDoc
      .collection('cyclingActivities')
      .doc(activityId)
      .get();
    return this.readActivity(doc);
  }

  /** getAll preserves input order, including a snapshot for each missing ride. */
  async findByIds(userId: string, ids: string[]): Promise<Array<CyclingActivity | null>> {
    if (ids.length === 0) return [];
    const collection = this.getUserDoc(userId).collection('cyclingActivities');
    const docs = await this.db.getAll(...ids.map((id) => collection.doc(id)));
    return docs.map((doc) => this.readActivity(doc));
  }

  private readActivity(doc: FirebaseFirestore.DocumentSnapshot): CyclingActivity | null {
    if (!doc.exists) {
      return null;
    }

    const data = doc.data();
    if (!data || !isRecord(data)) {
      return null;
    }

    return this.mapActivityDoc(doc.id, data);
  }

  async findWithStreams(
    userId: string,
    activityId: string
  ): Promise<{ activity: CyclingActivity; streams: ActivityStreamData | null } | null> {
    const ref = this.getUserDoc(userId).collection('cyclingActivities').doc(activityId);
    const [ride, streams] = await this.db.getAll(ref, ref.collection('streams').doc('data'));
    if (!ride || !streams) throw new Error('Incomplete cycling activity read');
    const activity = this.readActivity(ride);
    return activity === null ? null : { activity, streams: this.readStreams(streams) };
  }

  /**
   * Get a cycling activity by Strava ID.
   *
   * @param userId - The user ID
   * @param stravaId - The Strava activity ID
   * @returns The cycling activity or null if not found
   */
  async findByStravaId(
    userId: string,
    stravaId: number
  ): Promise<CyclingActivity | null> {
    const userDoc = this.getUserDoc(userId);
    const snapshot = await userDoc
      .collection('cyclingActivities')
      .where('stravaId', '==', stravaId)
      .limit(1)
      .get();

    if (snapshot.empty) {
      return null;
    }

    const doc = snapshot.docs[0];
    if (!doc) {
      return null;
    }

    const data = doc.data();
    if (!isRecord(data)) {
      return null;
    }

    return this.mapActivityDoc(doc.id, data);
  }

  /**
   * Create or coalesce a cycling activity through the shared import identity.
   *
   * @param userId - The user ID
   * @param activity - The activity data before a canonical ID is assigned
   * @returns The canonical activity with a stable ID
   */
  async create(
    userId: string,
    activity: CyclingActivityImport
  ): Promise<CyclingActivity> {
    const imported = await this.persistImport(userId, activity);
    if (imported === null) {
      throw new ValidationError('Imported cycling activity could not be stored');
    }
    return imported;
  }

  /**
   * Persist an import and optional refreshed streams in the same transaction.
   * An expected ID prevents a delayed Strava update from recreating a deleted ride.
   */
  private async persistImport(
    userId: string,
    activity: CyclingActivityImport,
    streams?: Omit<ActivityStreamData, 'createdAt'>,
    expectedActivityId?: string,
    peakPowerRefresh?: StravaPeakPowerRefresh
  ): Promise<CyclingActivity | null> {
    const userDoc = this.getUserDoc(userId);
    const activityCollection = userDoc.collection('cyclingActivities');
    const importKeyCollection = userDoc.collection(IMPORT_KEYS_COLLECTION);
    const sourceRecordId = sourceRecordIdFor(activity);
    const sourceKey = stableKey(
      `${userId}\0source\0${activity.source}\0${sourceRecordId}`
    );
    const sourceIndexRef = importKeyCollection.doc(`source-${sourceKey}`);
    const incomingIdentityEvidence = activity.identityEvidence;
    if (
      incomingIdentityEvidence !== undefined &&
      !cyclingActivityIdentityEvidenceSchema.safeParse(incomingIdentityEvidence).success
    ) {
      throw new ValidationError('Imported workout identity evidence is invalid');
    }
    if (expectedActivityId !== undefined && activity.source !== 'strava') {
      throw new ConflictError('Only a Strava record can refresh a Strava activity');
    }
    const incomingFingerprint = cyclingActivityIdentityFingerprint(
      incomingIdentityEvidence
    );
    const incomingIdentityIndexRef =
      incomingFingerprint === null
        ? null
        : importKeyCollection.doc(`identity-${incomingFingerprint}`);
    const proposedId =
      incomingFingerprint === null
        ? `import-${sourceKey}`
        : `import-${stableKey(`${userId}\0${incomingFingerprint}`)}`;

    return this.db.runTransaction(async (transaction) => {
      const [sourceIndexSnapshot, incomingIdentityIndexSnapshot] =
        incomingIdentityIndexRef === null
          ? [await transaction.get(sourceIndexRef)]
          : await transaction.getAll(sourceIndexRef, incomingIdentityIndexRef);
      if (!sourceIndexSnapshot || (incomingIdentityIndexRef !== null && !incomingIdentityIndexSnapshot)) {
        throw new Error('Incomplete cycling import identity read');
      }

      const legacyDocs =
        activity.source === 'strava' && activity.stravaId !== undefined
          ? (
              await transaction.get(
                activityCollection
                  .where('stravaId', '==', activity.stravaId)
                  .limit(2)
              )
            ).docs
          : [];
      if (legacyDocs.length > 1) {
        throw new ConflictError('Multiple stored activities share this Strava ID');
      }

      const sourceActivityId = sourceIndexSnapshot.exists
        ? readIndexActivityId(sourceIndexSnapshot.data())
        : null;
      const identityActivityId =
        incomingIdentityIndexSnapshot?.exists === true
          ? readIndexActivityId(incomingIdentityIndexSnapshot.data())
          : null;
      if (sourceIndexSnapshot.exists && sourceActivityId === null) {
        throw new ConflictError('Stored source identity mapping is invalid');
      }
      if (
        incomingIdentityIndexSnapshot?.exists === true &&
        identityActivityId === null
      ) {
        throw new ConflictError('Stored workout identity mapping is invalid');
      }

      const legacyActivityId = legacyDocs[0]?.id;
      const indexedActivityIds = [sourceActivityId, identityActivityId].filter(
        (id): id is string => id !== null
      );
      if (new Set(indexedActivityIds).size > 1) {
        throw new ConflictError(
          'Source and workout identities point to different activities'
        );
      }
      if (
        legacyActivityId !== undefined &&
        indexedActivityIds.some((id) => id !== legacyActivityId)
      ) {
        throw new ConflictError(
          'Legacy Strava identity points to a different activity'
        );
      }

      if (expectedActivityId !== undefined) {
        if (
          indexedActivityIds.some((id) => id !== expectedActivityId) ||
          (legacyActivityId !== undefined && legacyActivityId !== expectedActivityId)
        ) {
          throw new ConflictError(
            'Strava identity resolves to a different canonical activity'
          );
        }
        if (
          sourceActivityId !== expectedActivityId &&
          legacyActivityId !== expectedActivityId
        ) {
          return null;
        }
      }

      const id = indexedActivityIds[0] ?? legacyActivityId ?? proposedId;
      if (expectedActivityId !== undefined && id !== expectedActivityId) {
        throw new ConflictError(
          'Strava identity resolves to a different canonical activity'
        );
      }
      const activityRef = activityCollection.doc(id);
      // The query already read and locked the full ride in this transaction.
      // Conflicting legacy and index IDs were rejected above.
      const activitySnapshot = legacyDocs[0] ?? await transaction.get(activityRef);
      if (indexedActivityIds.length > 0 && !activitySnapshot.exists) {
        throw new ConflictError('Stored import identity points to a missing activity');
      }
      if (expectedActivityId !== undefined && !activitySnapshot.exists) {
        return null;
      }

      const rawExisting = activitySnapshot.exists
        ? activitySnapshot.data()
        : undefined;
      const existingData = isRecord(rawExisting) ? rawExisting : undefined;
      if (activitySnapshot.exists && existingData === undefined) {
        throw new ConflictError('Stored activity for this import identity is invalid');
      }

      const existingSourceIdentities: Record<string, string> = {};
      const existingSourceIdentitiesRaw = existingData?.['sourceIdentities'];
      if (existingSourceIdentitiesRaw !== undefined) {
        if (!isRecord(existingSourceIdentitiesRaw)) {
          throw new ConflictError('Stored source identities are invalid');
        }
        for (const [sourceName, recordId] of Object.entries(existingSourceIdentitiesRaw)) {
          if (typeof recordId !== 'string' || recordId.trim().length === 0) {
            throw new ConflictError('Stored source identities are invalid');
          }
          existingSourceIdentities[sourceName] = recordId;
        }
      }
      const existingStravaId =
        existingData === undefined ? null : readNumber(existingData, 'stravaId');
      if (
        existingData?.['stravaId'] !== undefined &&
        existingStravaId === null
      ) {
        throw new ConflictError('Stored Strava identity is invalid');
      }
      if (
        existingStravaId !== null &&
        existingSourceIdentities['strava'] !== undefined &&
        existingSourceIdentities['strava'] !== String(existingStravaId)
      ) {
        throw new ConflictError('Stored Strava identity conflicts with its provenance');
      }
      if (
        existingStravaId !== null &&
        existingSourceIdentities['strava'] === undefined
      ) {
        existingSourceIdentities['strava'] = String(existingStravaId);
      }

      for (const [sourceName, recordId] of Object.entries(
        activity.sourceIdentities ?? {}
      )) {
        if (recordId.trim().length === 0) {
          throw new ValidationError('Imported source identities must be non-empty');
        }
        const existingRecordId = existingSourceIdentities[sourceName];
        if (existingRecordId !== undefined && existingRecordId !== recordId) {
          throw new ConflictError(
            'Source record ID is already attached to another import identity'
          );
        }
      }
      const existingSourceRecordId = existingSourceIdentities[activity.source];
      if (
        existingSourceRecordId !== undefined &&
        existingSourceRecordId !== sourceRecordId
      ) {
        throw new ConflictError(
          'Source record ID is already attached to another import identity'
        );
      }

      const existingIdentityEvidenceRaw = existingData?.['identityEvidence'];
      const existingIdentityEvidenceResult =
        existingIdentityEvidenceRaw === undefined
          ? null
          : cyclingActivityIdentityEvidenceSchema.safeParse(
              existingIdentityEvidenceRaw
            );
      if (existingIdentityEvidenceResult?.success === false) {
        throw new ConflictError('Stored workout identity evidence is invalid');
      }
      const existingIdentityEvidence =
        existingIdentityEvidenceResult?.success === true
          ? existingIdentityEvidenceResult.data
          : undefined;
      const existingFingerprint = cyclingActivityIdentityFingerprint(
        existingIdentityEvidence
      );
      const isAuthoritativeStravaRefresh =
        expectedActivityId !== undefined &&
        activity.source === 'strava' &&
        id === expectedActivityId &&
        (sourceActivityId === expectedActivityId ||
          legacyActivityId === expectedActivityId);
      let supersededIdentityIndexRef: FirebaseFirestore.DocumentReference | null =
        null;
      if (
        isAuthoritativeStravaRefresh &&
        existingFingerprint !== null &&
        incomingFingerprint !== null &&
        incomingFingerprint !== existingFingerprint
      ) {
        supersededIdentityIndexRef = importKeyCollection.doc(
          `identity-${existingFingerprint}`
        );
        const supersededIdentityIndexSnapshot = await transaction.get(
          supersededIdentityIndexRef
        );
        const supersededActivityId = supersededIdentityIndexSnapshot.exists
          ? readIndexActivityId(supersededIdentityIndexSnapshot.data())
          : null;
        if (
          supersededIdentityIndexSnapshot.exists &&
          supersededActivityId !== id
        ) {
          throw new ConflictError(
            'Stored workout identity points to a different canonical activity'
          );
        }
      }
      if (
        incomingFingerprint !== null &&
        existingFingerprint !== null &&
        incomingFingerprint !== existingFingerprint &&
        !isAuthoritativeStravaRefresh
      ) {
        throw new ConflictError(
          'Source record has conflicting workout identity evidence'
        );
      }

      if (
        activity.stravaId !== undefined &&
        existingStravaId !== null &&
        activity.stravaId !== existingStravaId
      ) {
        throw new ConflictError(
          'Stored Strava identity conflicts with the imported record'
        );
      }

      const sourceIdentities = {
        ...existingSourceIdentities,
        ...activity.sourceIdentities,
        [activity.source]: sourceRecordId,
      };
      const chosenIdentityEvidence =
        isAuthoritativeStravaRefresh && incomingFingerprint !== null
          ? incomingIdentityEvidence
          : existingFingerprint !== null
          ? existingIdentityEvidence
          : incomingIdentityEvidence ?? existingIdentityEvidence;
      const chosenFingerprint = cyclingActivityIdentityFingerprint(
        chosenIdentityEvidence
      );
      const chosenIdentityIndexRef =
        chosenFingerprint === null
          ? null
          : importKeyCollection.doc(`identity-${chosenFingerprint}`);
      if (
        chosenIdentityIndexRef !== null &&
        chosenFingerprint !== incomingFingerprint
      ) {
        const chosenIndexSnapshot = await transaction.get(chosenIdentityIndexRef);
        const chosenActivityId = chosenIndexSnapshot.exists
          ? readIndexActivityId(chosenIndexSnapshot.data())
          : null;
        if (chosenIndexSnapshot.exists && chosenActivityId === null) {
          throw new ConflictError('Stored workout identity mapping is invalid');
        }
        if (chosenActivityId !== null && chosenActivityId !== id) {
          throw new ConflictError(
            'Workout identity points to a different canonical activity'
          );
        }
      }

      const incomingData = activityDataFromImport(
        activity,
        userId,
        sourceIdentities,
        chosenIdentityEvidence
      );
      const preferStravaDetails =
        existingData !== undefined &&
        activity.source === 'strava' &&
        (existingData['source'] !== 'strava' ||
          existingSourceRecordId === sourceRecordId);
      const persistedData: Record<string, unknown> =
        existingData === undefined
          ? incomingData
          : {
              ...existingData,
              sourceIdentities,
              ...(preferStravaDetails
                ? {
                    source: 'strava',
                    date: activity.date,
                    ...(activity.name ? { name: activity.name } : {}),
                    durationMinutes: activity.durationMinutes,
                    type: activity.type,
                    ...(activity.distanceMeters === undefined ||
                    activity.distanceMeters <= 0
                      ? {}
                      : { distanceMeters: activity.distanceMeters }),
                    ...(activity.avgPower <= 0
                      ? {}
                      : { avgPower: activity.avgPower }),
                    ...(activity.normalizedPower <= 0
                      ? {}
                      : { normalizedPower: activity.normalizedPower }),
                    ...(activity.maxPower <= 0
                      ? {}
                      : { maxPower: activity.maxPower }),
                    ...(activity.avgHeartRate <= 0
                      ? {}
                      : { avgHeartRate: activity.avgHeartRate }),
                    ...(activity.maxHeartRate <= 0
                      ? {}
                      : { maxHeartRate: activity.maxHeartRate }),
                    ...(activity.tss <= 0 ? {} : { tss: activity.tss }),
                    ...(activity.intensityFactor <= 0
                      ? {}
                      : { intensityFactor: activity.intensityFactor }),
                    ...(activity.ef === undefined ? {} : { ef: activity.ef }),
                    ...(activity.peak5MinPower === undefined
                      ? {}
                      : { peak5MinPower: activity.peak5MinPower }),
                    ...(activity.peak20MinPower === undefined
                      ? {}
                      : { peak20MinPower: activity.peak20MinPower }),
                    ...(activity.hrCompleteness === undefined
                      ? {}
                      : { hrCompleteness: activity.hrCompleteness }),
                  }
                : {}),
              ...(existingStravaId === null && activity.stravaId !== undefined
                ? { stravaId: activity.stravaId }
                : {}),
              ...(chosenIdentityEvidence === undefined
                ? {}
                : { identityEvidence: chosenIdentityEvidence }),
            };

      if (isAuthoritativeStravaRefresh && peakPowerRefresh !== undefined) {
        if (
          peakPowerRefresh.peak5MinPower === null ||
          !Number.isFinite(peakPowerRefresh.peak5MinPower) ||
          peakPowerRefresh.peak5MinPower <= 0
        ) {
          delete persistedData['peak5MinPower'];
        } else {
          persistedData['peak5MinPower'] = peakPowerRefresh.peak5MinPower;
        }
        if (
          peakPowerRefresh.peak20MinPower === null ||
          !Number.isFinite(peakPowerRefresh.peak20MinPower) ||
          peakPowerRefresh.peak20MinPower <= 0
        ) {
          delete persistedData['peak20MinPower'];
        } else {
          persistedData['peak20MinPower'] = peakPowerRefresh.peak20MinPower;
        }
      }

      const mapped = this.mapActivityDoc(id, persistedData);
      if (mapped === null) {
        throw new ValidationError('Imported cycling activity could not be stored');
      }

      if (supersededIdentityIndexRef !== null) {
        transaction.delete(supersededIdentityIndexRef);
      }
      transaction.set(activityRef, persistedData);
      transaction.set(sourceIndexRef, { activityId: id, source: activity.source });
      if (chosenIdentityIndexRef !== null && chosenFingerprint !== null) {
        transaction.set(chosenIdentityIndexRef, {
          activityId: id,
          fingerprint: chosenFingerprint,
        });
      }
      if (streams !== undefined && streams.sampleCount > 0) {
        transaction.set(activityRef.collection('streams').doc('data'), {
          ...streams,
          createdAt: new Date().toISOString(),
        });
      }
      return mapped;
    });
  }

  /**
   * Replace a Strava activity and its refreshed streams in place while
   * preserving its canonical identity and stream document association.
   */
  async replaceFromStrava(
    userId: string,
    activityId: string,
    activity: CyclingActivityImport,
    streams?: Omit<ActivityStreamData, 'createdAt'>,
    peakPowerRefresh?: StravaPeakPowerRefresh
  ): Promise<boolean> {
    const saved = await this.persistImport(
      userId,
      activity,
      streams,
      activityId,
      peakPowerRefresh
    );
    return saved !== null;
  }

  /**
   * Update specific fields on a cycling activity.
   *
   * @param userId - The user ID
   * @param activityId - The activity ID
   * @param updates - Fields to update
   * @returns True if updated, false if not found
   */
  async update(
    userId: string,
    activityId: string,
    updates: CyclingActivityUpdate
  ): Promise<boolean> {
    const userDoc = this.getUserDoc(userId);
    const docRef = userDoc.collection('cyclingActivities').doc(activityId);
    const doc = await docRef.get();

    if (!doc.exists) {
      return false;
    }

    await docRef.update(updates);
    return true;
  }

  /**
   * Delete a cycling activity and its streams.
   *
   * @param userId - The user ID
   * @param activityId - The activity ID
   * @returns Result containing deleted flag and hadStreams flag
   */
  async delete(
    userId: string,
    activityId: string
  ): Promise<DeleteCyclingActivityResult> {
    const userDoc = this.getUserDoc(userId);
    const docRef = userDoc.collection('cyclingActivities').doc(activityId);
    const streamsDocRef = docRef.collection('streams').doc('data');
    const importKeysQuery = userDoc
      .collection(IMPORT_KEYS_COLLECTION)
      .where('activityId', '==', activityId);

    return this.db.runTransaction(async (transaction) => {
      // Only existence is needed here. Avoid transferring the stream arrays.
      const [activitySnapshot, streamsSnapshot] = await transaction.getAll(
        docRef, streamsDocRef, { fieldMask: [] }
      );
      if (!activitySnapshot || !streamsSnapshot) throw new Error('Incomplete cycling delete read');
      if (!activitySnapshot.exists) {
        return { deleted: false, hadStreams: false };
      }

      const importKeysSnapshot = await transaction.get(importKeysQuery);
      for (const importKey of importKeysSnapshot.docs) {
        transaction.delete(importKey.ref);
      }
      if (streamsSnapshot.exists) {
        transaction.delete(streamsDocRef);
      }
      transaction.delete(docRef);
      return { deleted: true, hadStreams: streamsSnapshot.exists };
    });
  }

  /**
   * Save raw stream data for a cycling activity.
   *
   * @param userId - The user ID
   * @param activityId - The cycling activity document ID
   * @param streams - The stream data to save
   * @returns The saved stream data with createdAt timestamp
   */
  async saveStreams(
    userId: string,
    activityId: string,
    streams: Omit<ActivityStreamData, 'createdAt'>
  ): Promise<ActivityStreamData> {
    const userDoc = this.getUserDoc(userId);
    const streamData: ActivityStreamData = {
      ...streams,
      createdAt: new Date().toISOString(),
    };

    await userDoc
      .collection('cyclingActivities')
      .doc(activityId)
      .collection('streams')
      .doc('data')
      .set(streamData);

    return streamData;
  }

  /**
   * Get raw stream data for a cycling activity.
   *
   * @param userId - The user ID
   * @param activityId - The cycling activity document ID
   * @returns The stream data or null if not found
   */
  async getStreams(
    userId: string,
    activityId: string
  ): Promise<ActivityStreamData | null> {
    const userDoc = this.getUserDoc(userId);
    const doc = await userDoc
      .collection('cyclingActivities')
      .doc(activityId)
      .collection('streams')
      .doc('data')
      .get();
    return this.readStreams(doc);
  }

  /** Backfill must still repair malformed streams, so an existence check alone is insufficient. */
  async countLeadingValidStreams(userId: string, ids: string[]): Promise<number> {
    if (ids.length === 0) return 0;
    const activities = this.getUserDoc(userId).collection('cyclingActivities');
    const rows = ids.map((id, index) => ({
      ref: activities.doc(id).collection('streams').doc('data'), index,
    }));
    const known = rows.filter(({ ref }) => this.validatedStreams.has(ref.path));
    const unchanged = new Set<number>();
    let end = rows.length;

    // Check known versions together, even with new rides interleaved. Never
    // trust an earlier validation without an exact match from a fresh read.
    if (known.length > 1) {
      const metadata = await this.db.getAll(...known.map(({ ref }) => ref), { fieldMask: [] });
      for (const [offset, { index, ref }] of known.entries()) {
        const doc = metadata[offset]!;
        const version = this.validatedStreams.get(ref.path);
        if (doc.exists && version && doc.updateTime?.isEqual(version)) {
          unchanged.add(index);
          continue;
        }
        this.validatedStreams.delete(ref.path);
        if (!doc.exists) {
          end = index;
          break;
        }
      }
    }

    // Keep the original ordering and at most one small group of raw samples
    // in memory. Stop on the earliest gap, even if a later deletion was found.
    const pending = rows.filter(({ index }) => index < end && !unchanged.has(index));
    for (let i = 0; i < pending.length; i += STREAM_DATA_BATCH_SIZE) {
      const batch = pending.slice(i, i + STREAM_DATA_BATCH_SIZE);
      const docs = await this.db.getAll(...batch.map(({ ref }) => ref));
      for (const [offset, { ref, index }] of batch.entries()) {
        const doc = docs[offset]!;
        if (rows.length > 1) this.validatedStreams.delete(ref.path);
        if (this.readStreams(doc) === null) return index;
        if (rows.length > 1 && doc.updateTime) {
          this.validatedStreams.set(ref.path, doc.updateTime);
          if (this.validatedStreams.size > MAX_VALIDATED_STREAM_VERSIONS) {
            const oldest = this.validatedStreams.keys().next();
            if (!oldest.done) this.validatedStreams.delete(oldest.value);
          }
        }
      }
    }
    return end;
  }

  private readStreams(doc: FirebaseFirestore.DocumentSnapshot): ActivityStreamData | null {
    if (!doc.exists) {
      return null;
    }

    const data = doc.data();
    if (!data || !isRecord(data)) {
      return null;
    }

    const activityIdField = readString(data, 'activityId');
    const stravaActivityId = readNumber(data, 'stravaActivityId');
    const sampleCount = readNumber(data, 'sampleCount');
    const wattsRaw = data['watts'];
    const heartrateRaw = data['heartrate'];
    const timeRaw = data['time'];
    const cadenceRaw = data['cadence'];

    const rawWatts =
      wattsRaw === undefined || wattsRaw === null
        ? undefined
        : readNumberArray(data, 'watts');
    const rawHeartrate =
      heartrateRaw === undefined || heartrateRaw === null
        ? undefined
        : readNumberArray(data, 'heartrate');
    const rawTime =
      timeRaw === undefined || timeRaw === null
        ? undefined
        : readNumberArray(data, 'time');
    const rawCadence =
      cadenceRaw === undefined || cadenceRaw === null
        ? undefined
        : readNumberArray(data, 'cadence');

    const watts = rawWatts === null ? null : rawWatts;
    const heartrate = rawHeartrate === null ? null : rawHeartrate;
    const time = rawTime === null ? null : rawTime;
    const cadence = rawCadence === null ? null : rawCadence;
    const createdAt = readString(data, 'createdAt');

    if (
      activityIdField === null ||
      stravaActivityId === null ||
      sampleCount === null ||
      (wattsRaw !== undefined && wattsRaw !== null && watts === null) ||
      (heartrateRaw !== undefined &&
        heartrateRaw !== null &&
        heartrate === null) ||
      (timeRaw !== undefined && timeRaw !== null && time === null) ||
      (cadenceRaw !== undefined && cadenceRaw !== null && cadence === null) ||
      createdAt === null
    ) {
      return null;
    }

    return {
      activityId: activityIdField,
      stravaActivityId,
      watts: watts ?? undefined,
      heartrate: heartrate ?? undefined,
      time: time ?? undefined,
      cadence: cadence ?? undefined,
      sampleCount,
      createdAt,
    };
  }
}
