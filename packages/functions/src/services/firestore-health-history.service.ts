/**
 * Firestore persistence for Apple Health history.
 *
 * Collections (under the environment-aware users collection, doc = fixed
 * single-owner identity `default-user`):
 * - users/default-user/healthDailyMovement/{YYYY-MM-DD}
 * - users/default-user/healthImportedWorkouts/{HealthKit UUID}
 * - users/default-user/healthDiscreteMeasurements/{recordType_sampleId}
 * - users/default-user/healthOvernightVitals/{wakeDate}
 * - users/default-user/healthHistorySyncState/state
 */

import { randomUUID } from 'node:crypto';
import { GrpcStatus } from 'firebase-admin/firestore';
import type {
  DocumentReference,
  Firestore,
  Query,
  Transaction,
} from 'firebase-admin/firestore';
import { info } from 'firebase-functions/logger';
import { getCollectionName, getFirestoreDb } from '../firebase.js';
import { AppError } from '../types/errors.js';
import { HEALTH_HISTORY_SCHEMA_VERSION } from '../types/health-history.js';
import type {
  BatchProgressInput,
  DailyMovementRecord,
  DiscreteMeasurementRecord,
  DeleteHealthHistoryResult,
  HealthHistoryBatchResponse,
  HealthHistoryDateRangeQuery,
  HealthHistoryInstantRangeQuery,
  HealthHistoryMeasurementRangeQuery,
  HealthHistoryEnrollmentResponse,
  HealthHistoryGroup,
  HealthHistorySyncStateDoc,
  HealthSyncStatusResponse,
  ImportedWorkoutRecord,
  LegacyActivityProjection,
  OvernightVitalsRecord,
  HealthHistoryPage,
  SyncGroupState,
} from '../types/health-history.js';
import type {
  HealthHistoryBatchInput,
} from '../schemas/health-history.schema.js';
import { countBatchOperations } from '../schemas/health-history.schema.js';

const TAG = '[Health History Service]';
const STATE_COLLECTION = 'healthHistorySyncState';
const STATE_DOC_ID = 'state';
const RECEIPT_LIMIT = 25;

const DAILY_MOVEMENT_COLLECTION = 'healthDailyMovement';
const WORKOUTS_COLLECTION = 'healthImportedWorkouts';
const MEASUREMENTS_COLLECTION = 'healthDiscreteMeasurements';
const OVERNIGHT_VITALS_COLLECTION = 'healthOvernightVitals';

function getDb(): Firestore {
  return getFirestoreDb();
}

function getUserDoc(uid: string): DocumentReference {
  return getDb().collection(getCollectionName('users')).doc(uid);
}

function getStateDoc(uid: string): DocumentReference {
  return getUserDoc(uid).collection(STATE_COLLECTION).doc(STATE_DOC_ID);
}

function emptyStatus(): HealthSyncStatusResponse {
  return {
    schemaVersion: HEALTH_HISTORY_SCHEMA_VERSION,
    configured: true,
    enrolled: false,
    enabled: false,
    generation: 0,
    reportingTimeZone: null,
    lastSuccessfulCommitAt: null,
    deletionPending: false,
    disconnectedAt: null,
    groups: {},
  };
}

function readState(data: unknown): HealthHistorySyncStateDoc | null {
  if (typeof data !== 'object' || data === null) return null;
  const record = data as Record<string, unknown>;
  const generation = record['generation'];
  const reportingTimeZone = record['reportingTimeZone'];
  if (typeof generation !== 'number' || typeof reportingTimeZone !== 'string') {
    return null;
  }
  const groups = record['groups'];
  const receipts = record['receipts'];
  return {
    generation,
    reportingTimeZone,
    enabled: record['enabled'] === true,
    enrolledAt: typeof record['enrolledAt'] === 'string' ? record['enrolledAt'] : '',
    updatedAt: typeof record['updatedAt'] === 'string' ? record['updatedAt'] : '',
    disconnectedAt:
      typeof record['disconnectedAt'] === 'string' ? record['disconnectedAt'] : null,
    deletionPending: record['deletionPending'] === true,
    deletionStartedAt:
      typeof record['deletionStartedAt'] === 'string'
        ? record['deletionStartedAt']
        : null,
    deletionCompletedAt:
      typeof record['deletionCompletedAt'] === 'string'
        ? record['deletionCompletedAt']
        : null,
    receipts: Array.isArray(receipts)
      ? receipts.filter(
          (item): item is HealthHistorySyncStateDoc['receipts'][number] =>
            typeof item === 'object' &&
            item !== null &&
            typeof (item as Record<string, unknown>)['requestId'] === 'string'
        )
      : [],
    groups:
      typeof groups === 'object' && groups !== null
        ? (groups as Partial<Record<HealthHistoryGroup, SyncGroupState>>)
        : {},
    lastAppliedSequence:
      typeof record['lastAppliedSequence'] === 'number'
        ? record['lastAppliedSequence']
        : 0,
    deletionToken:
      typeof record['deletionToken'] === 'string' ? record['deletionToken'] : null,
  };
}

function toStatus(
  state: HealthHistorySyncStateDoc | null
): HealthSyncStatusResponse {
  if (state === null) return emptyStatus();
  const groupCommits = Object.values(state.groups)
    .map((group) => group?.lastSuccessfulCommitAt ?? null)
    .filter((value): value is string => typeof value === 'string')
    .sort();
  return {
    schemaVersion: HEALTH_HISTORY_SCHEMA_VERSION,
    configured: true,
    enrolled: true,
    enabled: state.enabled,
    generation: state.generation,
    reportingTimeZone: state.reportingTimeZone,
    lastSuccessfulCommitAt: groupCommits.at(-1) ?? null,
    deletionPending: state.deletionPending,
    disconnectedAt: state.disconnectedAt,
    groups: state.groups,
  };
}

export async function getHealthHistoryStatus(
  uid: string
): Promise<HealthSyncStatusResponse> {
  // Keep request receipts and writer metadata out of read-only status polls.
  const [snapshot] = await getDb().getAll(getStateDoc(uid), {
    fieldMask: ['generation', 'reportingTimeZone', 'enabled', 'deletionPending', 'disconnectedAt', 'groups'],
  });
  return toStatus(readState(snapshot?.data()));
}

export async function enrollHealthHistory(
  uid: string,
  reportingTimeZone: string
): Promise<HealthHistoryEnrollmentResponse> {
  const stateRef = getStateDoc(uid);
  const now = new Date().toISOString();
  const result = await getDb().runTransaction(async (transaction) => {
    const snapshot = await transaction.get(stateRef);
    const existing = snapshot.exists ? readState(snapshot.data()) : null;
    if (existing?.deletionPending === true) {
      throw new AppError(
        409,
        'DELETION_PENDING',
        'Finish deleting imported Apple Health data before enrolling again'
      );
    }
    const generation = (existing?.generation ?? 0) + 1;
    const state: HealthHistorySyncStateDoc = {
      generation,
      reportingTimeZone,
      enabled: true,
      enrolledAt: existing?.enrolledAt || now,
      updatedAt: now,
      disconnectedAt: null,
      deletionPending: false,
      deletionStartedAt: existing?.deletionStartedAt ?? null,
      deletionCompletedAt: existing?.deletionCompletedAt ?? null,
      receipts: [],
      groups: existing?.groups ?? {},
      lastAppliedSequence: 0,
      deletionToken: null,
    };
    transaction.set(stateRef, state);
    return state;
  });
  info(`${TAG} enrolled owner`, { generation: result.generation });
  return {
    generation: result.generation,
    reportingTimeZone: result.reportingTimeZone,
    enabled: result.enabled,
    enrolledAt: result.enrolledAt,
  };
}

function normalizeInstant(value: string): string {
  return new Date(value).toISOString();
}

function workoutSortKey(record: ImportedWorkoutRecord): string {
  return `${normalizeInstant(record.startAt)}|${record.sampleId}`;
}

function measurementSortKeys(
  record: DiscreteMeasurementRecord
): { sortKey: string; recordSortKey: string } {
  const start = normalizeInstant(record.startAt);
  return {
    sortKey: `${start}|${record.recordType}|${record.sampleId}`,
    recordSortKey: `${record.recordType}|${start}|${record.sampleId}`,
  };
}

interface PreparedWrite {
  ref: DocumentReference;
  data: Record<string, unknown>;
}

function prepareWrites(uid: string, input: HealthHistoryBatchInput): PreparedWrite[] {
  const userDoc = getUserDoc(uid);
  const writes: PreparedWrite[] = [];

  for (const record of input.writes?.dailyMovement ?? []) {
    writes.push({
      ref: userDoc.collection(DAILY_MOVEMENT_COLLECTION).doc(record.date),
      data: { ...record, date: record.date },
    });
  }
  for (const record of input.writes?.workouts ?? []) {
    const normalized = {
      ...record,
      startAt: normalizeInstant(record.startAt),
      endAt: normalizeInstant(record.endAt),
      computedAt: normalizeInstant(record.computedAt),
    };
    writes.push({
      ref: userDoc.collection(WORKOUTS_COLLECTION).doc(record.sampleId),
      data: { ...normalized, sortKey: workoutSortKey(normalized) },
    });
  }
  for (const record of input.writes?.measurements ?? []) {
    const normalized = {
      ...record,
      startAt: normalizeInstant(record.startAt),
      endAt: normalizeInstant(record.endAt),
      computedAt: normalizeInstant(record.computedAt),
    };
    const keys = measurementSortKeys(normalized);
    writes.push({
      ref: userDoc
        .collection(MEASUREMENTS_COLLECTION)
        .doc(`${record.recordType}_${record.sampleId}`),
      data: { ...normalized, ...keys },
    });
  }
  for (const record of input.writes?.overnightVitals ?? []) {
    writes.push({
      ref: userDoc.collection(OVERNIGHT_VITALS_COLLECTION).doc(record.wakeDate),
      data: {
        ...record,
        sleepStartAt:
          record.sleepStartAt === null ? null : normalizeInstant(record.sleepStartAt),
        sleepEndAt:
          record.sleepEndAt === null ? null : normalizeInstant(record.sleepEndAt),
        computedAt: normalizeInstant(record.computedAt),
      },
    });
  }
  return writes;
}

interface PreparedDelete {
  ref: DocumentReference;
}

function prepareDeletes(uid: string, input: HealthHistoryBatchInput): PreparedDelete[] {
  const userDoc = getUserDoc(uid);
  const deletes: PreparedDelete[] = [];
  for (const date of input.deletes?.dailyMovement ?? []) {
    deletes.push({ ref: userDoc.collection(DAILY_MOVEMENT_COLLECTION).doc(date) });
  }
  for (const sampleId of input.deletes?.workouts ?? []) {
    deletes.push({ ref: userDoc.collection(WORKOUTS_COLLECTION).doc(sampleId) });
  }
  for (const item of input.deletes?.measurements ?? []) {
    deletes.push({
      ref: userDoc
        .collection(MEASUREMENTS_COLLECTION)
        .doc(`${item.recordType}_${item.sampleId}`),
    });
  }
  for (const date of input.deletes?.overnightVitals ?? []) {
    deletes.push({ ref: userDoc.collection(OVERNIGHT_VITALS_COLLECTION).doc(date) });
  }
  return deletes;
}

function buildGroupState(
  progress: BatchProgressInput,
  committedAt: string
): SyncGroupState {
  return {
    group: progress.group,
    availability: progress.availability,
    coverageStart: progress.coverageStart,
    coverageEnd: progress.coverageEnd,
    lastSuccessfulCommitAt: committedAt,
    reducerVersion: progress.reducerVersion,
    progress: progress.progress,
  };
}

export async function commitHealthHistoryBatch(
  uid: string,
  input: HealthHistoryBatchInput
): Promise<HealthHistoryBatchResponse> {
  const stateRef = getStateDoc(uid);
  const writes = prepareWrites(uid, input);
  const deletes = prepareDeletes(uid, input);
  const writtenPaths = new Set(writes.map((item) => item.ref.path));
  const effectiveDeletes = deletes.filter((item) => !writtenPaths.has(item.ref.path));
  const operations = countBatchOperations(input);

  const response = await getDb().runTransaction(async (transaction) => {
    const snapshot = await transaction.get(stateRef);
    const state = snapshot.exists ? readState(snapshot.data()) : null;
    if (state === null || !state.enabled) {
      throw new AppError(
        409,
        'NOT_ENROLLED',
        'Enroll this single-owner namespace before writing Apple Health history'
      );
    }
    if (state.deletionPending) {
      throw new AppError(
        409,
        'DELETION_PENDING',
        'Data deletion is pending for this single-owner namespace'
      );
    }
    if (state.generation !== input.generation) {
      throw new AppError(
        409,
        'STALE_GENERATION',
        'This device is no longer the active writer; re-enroll to continue'
      );
    }
    if (state.reportingTimeZone !== input.reportingTimeZone) {
      throw new AppError(
        409,
        'REPORTING_TIME_ZONE_MISMATCH',
        'Reporting time zone does not match the enrolled time zone'
      );
    }

    const existingReceipt = state.receipts.find(
      (receipt) => receipt.requestId === input.requestId
    );
    if (existingReceipt !== undefined) {
      const group = input.progress?.group
        ? state.groups[input.progress.group] ?? null
        : null;
      return {
        committed: true,
        replayed: true,
        requestId: input.requestId,
        generation: state.generation,
        committedAt: existingReceipt.committedAt,
        written: existingReceipt.written,
        deleted: existingReceipt.deleted,
        group,
      };
    }
    // Receipts are bounded. Because committed sequences are contiguous from 1,
    // any sequence at or below the high-water mark was already committed; an
    // evicted replay is acknowledged harmlessly without mutating data.
    if (input.sequence <= state.lastAppliedSequence) {
      const group = input.progress?.group
        ? state.groups[input.progress.group] ?? null
        : null;
      return {
        committed: true,
        replayed: true,
        requestId: input.requestId,
        generation: state.generation,
        committedAt: state.updatedAt,
        written: 0,
        deleted: 0,
        group,
      };
    }
    // A gap means an earlier uncommitted batch was skipped or lost. Refuse it
    // so a later accepted batch can never make earlier failed work look replayed.
    if (input.sequence !== state.lastAppliedSequence + 1) {
      throw new AppError(
        409,
        'SEQUENCE_GAP',
        `Expected batch sequence ${state.lastAppliedSequence + 1}`
      );
    }

    for (const item of effectiveDeletes) {
      transaction.delete(item.ref);
    }
    for (const item of writes) {
      transaction.set(item.ref, item.data);
    }

    const committedAt = new Date().toISOString();
    const receipt = {
      requestId: input.requestId,
      sequence: input.sequence,
      committedAt,
      written: writes.length,
      deleted: effectiveDeletes.length,
    };
    const nextState: HealthHistorySyncStateDoc = {
      ...state,
      updatedAt: committedAt,
      lastAppliedSequence: input.sequence,
      receipts: [...state.receipts, receipt].slice(-RECEIPT_LIMIT),
      groups: { ...state.groups },
    };
    let group: SyncGroupState | null = null;
    if (input.progress !== undefined) {
      group = buildGroupState(input.progress, committedAt);
      nextState.groups[input.progress.group] = group;
    }
    transaction.set(stateRef, nextState);

    return {
      committed: true,
      replayed: false,
      requestId: input.requestId,
      generation: state.generation,
      committedAt,
      written: writes.length,
      deleted: effectiveDeletes.length,
      group,
    };
  });

  info(`${TAG} committed batch`, {
    written: response.written,
    deleted: response.deleted,
    replayed: response.replayed,
    operations,
  });
  return response;
}

// ============ Paginated Reads ============

function readString(record: Record<string, unknown>, key: string): string | null {
  const value = record[key];
  return typeof value === 'string' ? value : null;
}

function stripInternalFields(
  data: FirebaseFirestore.DocumentData
): Record<string, unknown> {
  const record: Record<string, unknown> = { ...data };
  delete record['sortKey'];
  delete record['recordSortKey'];
  return record;
}

function applyRange(
  query: Query,
  field: string,
  lower: { value: string; inclusive: boolean } | null,
  upper: string | null
): Query {
  let next = query;
  if (lower !== null) {
    next = next.where(field, lower.inclusive ? '>=' : '>', lower.value);
  }
  if (upper !== null) {
    next = next.where(field, '<=', upper);
  }
  return next;
}

async function listByDate(
  uid: string,
  collection: string,
  query: HealthHistoryDateRangeQuery
): Promise<HealthHistoryPage<Record<string, unknown>>> {
  const limit = query.limit ?? 100;
  let lower: { value: string; inclusive: boolean } | null = null;
  if (query.cursor !== undefined) {
    lower = { value: query.cursor, inclusive: false };
    if (query.start !== undefined && query.start > query.cursor) {
      lower = { value: query.start, inclusive: true };
    }
  } else if (query.start !== undefined) {
    lower = { value: query.start, inclusive: true };
  }
  const upper = query.end ?? null;
  const base = getUserDoc(uid).collection(collection).orderBy('date', 'asc');
  const snapshot = await applyRange(base, 'date', lower, upper)
    .limit(limit + 1)
    .get();
  const docs = snapshot.docs.slice(0, limit);
  const hasMore = snapshot.docs.length > limit;
  const items = docs.map((doc) => {
    const data = doc.data();
    return { ...stripInternalFields(data), date: readString(data, 'date') ?? doc.id };
  });
  return {
    items,
    nextCursor: hasMore ? docs.at(-1)?.id ?? null : null,
  };
}

export async function listDailyMovement(
  uid: string,
  query: HealthHistoryDateRangeQuery
): Promise<HealthHistoryPage<DailyMovementRecord>> {
  const page = await listByDate(uid, DAILY_MOVEMENT_COLLECTION, query);
  return {
    items: page.items as unknown as DailyMovementRecord[],
    nextCursor: page.nextCursor,
  };
}

export async function listOvernightVitals(
  uid: string,
  query: HealthHistoryDateRangeQuery
): Promise<HealthHistoryPage<OvernightVitalsRecord>> {
  const collection = OVERNIGHT_VITALS_COLLECTION;
  const limit = query.limit ?? 100;
  let lower: { value: string; inclusive: boolean } | null = null;
  const field = 'wakeDate';
  if (query.cursor !== undefined) {
    lower = { value: query.cursor, inclusive: false };
    if (query.start !== undefined && query.start > query.cursor) {
      lower = { value: query.start, inclusive: true };
    }
  } else if (query.start !== undefined) {
    lower = { value: query.start, inclusive: true };
  }
  const base = getUserDoc(uid).collection(collection).orderBy(field, 'asc');
  const snapshot = await applyRange(base, field, lower, query.end ?? null)
    .limit(limit + 1)
    .get();
  const docs = snapshot.docs.slice(0, limit);
  return {
    items: docs.map(
      (doc) =>
        ({ ...stripInternalFields(doc.data()), wakeDate: doc.id }) as unknown as OvernightVitalsRecord
    ),
    nextCursor:
      snapshot.docs.length > limit ? docs.at(-1)?.id ?? null : null,
  };
}

function instantLowerKey(start: string | undefined, suffix: string): string | null {
  if (start === undefined) return null;
  return `${normalizeInstant(start)}|${suffix}`;
}

function instantUpperKey(end: string | undefined): string | null {
  if (end === undefined) return null;
  return `${normalizeInstant(end)}|\uffff`;
}

export async function listWorkouts(
  uid: string,
  query: HealthHistoryInstantRangeQuery
): Promise<HealthHistoryPage<ImportedWorkoutRecord>> {
  const limit = query.limit ?? 100;
  const startKey = instantLowerKey(query.start, '');
  const endKey = instantUpperKey(query.end);
  let lower: { value: string; inclusive: boolean } | null = null;
  if (query.cursor !== undefined) {
    lower = { value: query.cursor, inclusive: false };
    if (startKey !== null && startKey > query.cursor) {
      lower = { value: startKey, inclusive: true };
    }
  } else if (startKey !== null) {
    lower = { value: startKey, inclusive: true };
  }
  const base = getUserDoc(uid)
    .collection(WORKOUTS_COLLECTION)
    .orderBy('sortKey', 'asc');
  const snapshot = await applyRange(base, 'sortKey', lower, endKey)
    .limit(limit + 1)
    .get();
  const docs = snapshot.docs.slice(0, limit);
  return {
    items: docs.map(
      (doc) => stripInternalFields(doc.data()) as unknown as ImportedWorkoutRecord
    ),
    nextCursor:
      snapshot.docs.length > limit
        ? readString(docs.at(-1)?.data() ?? {}, 'sortKey')
        : null,
  };
}

export async function listMeasurements(
  uid: string,
  query: HealthHistoryMeasurementRangeQuery
): Promise<HealthHistoryPage<DiscreteMeasurementRecord>> {
  const limit = query.limit ?? 100;
  const recordType = query.recordType;
  const field = recordType !== undefined ? 'recordSortKey' : 'sortKey';
  const baseStart = instantLowerKey(query.start, '');
  const baseEnd = instantUpperKey(query.end);
  const rangeStart =
    recordType !== undefined
      ? `${recordType}|${baseStart ?? ''}`
      : baseStart;
  const rangeEnd =
    recordType !== undefined
      ? (baseEnd !== null ? `${recordType}|${baseEnd}` : `${recordType}|\uffff`)
      : baseEnd;

  let lower: { value: string; inclusive: boolean } | null = null;
  if (query.cursor !== undefined) {
    lower = { value: query.cursor, inclusive: false };
    if (rangeStart !== null && rangeStart > query.cursor) {
      lower = { value: rangeStart, inclusive: true };
    }
  } else if (rangeStart !== null) {
    lower = { value: rangeStart, inclusive: true };
  }
  const base = getUserDoc(uid)
    .collection(MEASUREMENTS_COLLECTION)
    .orderBy(field, 'asc');
  const snapshot = await applyRange(base, field, lower, rangeEnd)
    .limit(limit + 1)
    .get();
  const docs = snapshot.docs.slice(0, limit);
  return {
    items: docs.map(
      (doc) => stripInternalFields(doc.data()) as unknown as DiscreteMeasurementRecord
    ),
    nextCursor:
      snapshot.docs.length > limit
        ? readString(docs.at(-1)?.data() ?? {}, field)
        : null,
  };
}

// ============ Disconnect / Delete ============

export async function disconnectHealthHistory(
  uid: string,
  generation: number
): Promise<HealthSyncStatusResponse> {
  const stateRef = getStateDoc(uid);
  const now = new Date().toISOString();
  await getDb().runTransaction(async (transaction) => {
    const snapshot = await transaction.get(stateRef);
    const state = snapshot.exists ? readState(snapshot.data()) : null;
    if (state === null) {
      throw new AppError(409, 'NOT_ENROLLED', 'This single-owner namespace is not enrolled');
    }
    if (state.deletionPending) {
      throw new AppError(
        409,
        'DELETION_PENDING',
        'Finish deleting imported Apple Health data first'
      );
    }
    if (state.generation !== generation) {
      throw new AppError(
        409,
        'STALE_GENERATION',
        'This device is no longer the active writer'
      );
    }
    const nextState: HealthHistorySyncStateDoc = {
      ...state,
      generation: state.generation + 1,
      enabled: false,
      disconnectedAt: now,
      updatedAt: now,
      receipts: [],
      groups: {},
      lastAppliedSequence: 0,
      deletionToken: null,
    };
    transaction.set(stateRef, nextState);
  });
  info(`${TAG} disconnected owner uploads`);
  return getHealthHistoryStatus(uid);
}

interface DeletionLease {
  token: string;
  generation: number;
}

async function beginDeletion(
  stateRef: DocumentReference,
  generation: number
): Promise<DeletionLease> {
  const db = getDb();
  const now = new Date().toISOString();
  return db.runTransaction(async (transaction) => {
    const snapshot = await transaction.get(stateRef);
    const state = snapshot.exists ? readState(snapshot.data()) : null;
    if (state === null) {
      throw new AppError(409, 'NOT_ENROLLED', 'This single-owner namespace is not enrolled');
    }
    if (state.deletionPending) {
      if (state.generation !== generation) {
        throw new AppError(
          409,
          'STALE_GENERATION',
          'This device is no longer the active writer'
        );
      }
      const token = randomUUID();
      transaction.set(stateRef, {
        ...state,
        enabled: false,
        deletionToken: token,
        receipts: [],
        updatedAt: now,
      } satisfies HealthHistorySyncStateDoc);
      return { token, generation: state.generation };
    }
    if (state.generation !== generation) {
      throw new AppError(
        409,
        'STALE_GENERATION',
        'This device is no longer the active writer'
      );
    }
    const nextGeneration = state.generation + 1;
    const token = randomUUID();
    transaction.set(stateRef, {
      ...state,
      generation: nextGeneration,
      enabled: false,
      disconnectedAt: state.disconnectedAt ?? now,
      deletionPending: true,
      deletionStartedAt: now,
      deletionCompletedAt: null,
      deletionToken: token,
      lastAppliedSequence: 0,
      receipts: [],
      groups: {},
      updatedAt: now,
    } satisfies HealthHistorySyncStateDoc);
    return { token, generation: nextGeneration };
  });
}

async function readDeletionState(
  transaction: Transaction,
  stateRef: DocumentReference
): Promise<HealthHistorySyncStateDoc | null> {
  const snapshot = await transaction.get(stateRef);
  return snapshot.exists ? readState(snapshot.data()) : null;
}

type PageRead = Promise<FirebaseFirestore.QuerySnapshot | { error: unknown }>;

interface DeletionPage {
  deleted: number;
  fenced: boolean;
  next?: PageRead;
}

async function readNextDeletionPage(
  query: Query,
  after: FirebaseFirestore.QueryDocumentSnapshot
): PageRead {
  try {
    return await query.startAfter(after).get();
  } catch (error) {
    // Defer the error to the next page. This commit may fail or lose its lease.
    return { error };
  }
}

function sameDeletionPage(
  current: FirebaseFirestore.QuerySnapshot,
  previous: FirebaseFirestore.QuerySnapshot
): boolean {
  return current.docs.length === previous.docs.length && current.docs.every((doc, index) => {
    const old = previous.docs[index];
    return old !== undefined && doc.id === old.id && doc.updateTime.isEqual(old.updateTime);
  });
}

async function deleteCollectionPage(
  collectionRef: FirebaseFirestore.CollectionReference,
  stateRef: DocumentReference,
  lease: DeletionLease,
  pending?: PageRead
): Promise<DeletionPage> {
  const db = getDb();
  const pageSize = 400;
  // A stalled prefetch must not keep the transaction's deletion-state lock.
  // Inspect its result only after the transaction confirms the current lease.
  let prepared = await pending;
  let guardedPage: FirebaseFirestore.QuerySnapshot | undefined;
  const remove = async (
    transaction: Transaction,
    failed?: { snapshot: FirebaseFirestore.QuerySnapshot; error: unknown }
  ): Promise<DeletionPage> => {
    // A retried transaction must read a fresh page, including after an ambiguous commit.
    const candidate = prepared;
    prepared = undefined;
    guardedPage = undefined;
    const state = await readDeletionState(transaction, stateRef);
    if (
      state === null ||
      !state.deletionPending ||
      state.deletionToken !== lease.token ||
      state.generation !== lease.generation
    ) {
      return { deleted: 0, fenced: false };
    }
    const page = collectionRef.limit(pageSize).select();
    if (candidate && 'error' in candidate) throw candidate.error;
    // A short cursor page cannot prove the collection is exhausted. Check from
    // the beginning under this lease to catch inserts behind the cursor.
    const fullPage = candidate?.docs.length === pageSize ? candidate : undefined;
    const snapshot = fullPage ?? await transaction.get(page);
    // Unchanged versions mean the failure was unrelated to our preconditions.
    if (failed && sameDeletionPage(snapshot, failed.snapshot)) throw failed.error;
    for (const doc of snapshot.docs) {
      if (fullPage) transaction.delete(doc.ref, { lastUpdateTime: doc.updateTime });
      else transaction.delete(doc.ref);
    }
    guardedPage = fullPage;
    // Enrollment and uploads cannot write under this lease. Overlap only the next
    // reference read with commit. Its deletes still require a fresh lease check.
    const last = snapshot.docs[pageSize - 1];
    return {
      deleted: snapshot.docs.length,
      next: last ? readNextDeletionPage(page, last) : undefined,
      fenced: true,
    };
  };
  try {
    return await db.runTransaction(remove);
  } catch (error) {
    const snapshot = guardedPage;
    if (
      snapshot && typeof error === 'object' && error !== null && 'code' in error &&
      (error.code === GrpcStatus.FAILED_PRECONDITION || error.code === GrpcStatus.NOT_FOUND)
    ) {
      // The precondition rejected the whole page. Recheck the fence and query in-transaction.
      return db.runTransaction((transaction) => remove(transaction, { snapshot, error }));
    }
    throw error;
  }
}

async function finalizeDeletion(
  stateRef: DocumentReference,
  lease: DeletionLease
): Promise<boolean> {
  const db = getDb();
  const completedAt = new Date().toISOString();
  return db.runTransaction(async (transaction) => {
    const state = await readDeletionState(transaction, stateRef);
    if (
      state === null ||
      !state.deletionPending ||
      state.deletionToken !== lease.token ||
      state.generation !== lease.generation
    ) {
      return false;
    }
    transaction.set(stateRef, {
      ...state,
      generation: state.generation + 1,
      deletionPending: false,
      deletionCompletedAt: completedAt,
      deletionToken: null,
      updatedAt: completedAt,
      receipts: [],
      groups: {},
      lastAppliedSequence: 0,
    } satisfies HealthHistorySyncStateDoc);
    return true;
  });
}

export async function deleteHealthHistoryData(
  uid: string,
  generation: number
): Promise<DeleteHealthHistoryResult> {
  const stateRef = getStateDoc(uid);
  const lease = await beginDeletion(stateRef, generation);
  const userDoc = getUserDoc(uid);
  let deleted = 0;
  let complete = true;
  try {
    outer: for (const collection of [
      DAILY_MOVEMENT_COLLECTION,
      WORKOUTS_COLLECTION,
      MEASUREMENTS_COLLECTION,
      OVERNIGHT_VITALS_COLLECTION,
    ]) {
      const collectionRef = userDoc.collection(collection);
      let pending: PageRead | undefined;
      do {
        const page = await deleteCollectionPage(collectionRef, stateRef, lease, pending);
        if (!page.fenced) {
          complete = false;
          info(`${TAG} deletion fence lost`, { deleted });
          break outer;
        }
        deleted += page.deleted;
        pending = page.next;
      } while (pending);
    }
  } catch {
    complete = false;
  }

  if (complete) {
    complete = await finalizeDeletion(stateRef, lease);
  }

  info(`${TAG} deletion pass finished`, { deleted, complete });
  return {
    deleted,
    deletionPending: !complete,
    status: await getHealthHistoryStatus(uid),
  };
}

// ============ Legacy activity projections ============

function formatCyclingName(type: string): string {
  if (type.length === 0) return 'Cycling';
  return `Cycling (${type.replace(/-/g, ' ').replace(/\b\w/g, (char) => char.toUpperCase())})`;
}

function toIsoInstant(value: string): string | null {
  if (/^\d{4}-\d{2}-\d{2}$/.test(value)) {
    return new Date(`${value}T00:00:00.000Z`).toISOString();
  }
  const parsed = Date.parse(value);
  return Number.isFinite(parsed) ? new Date(parsed).toISOString() : null;
}

export async function getLegacyActivitiesForRange(
  legacyOwnerId: string | null,
  startDate: string,
  endDate: string
): Promise<LegacyActivityProjection[]> {
  if (legacyOwnerId === null) {
    return [];
  }
  const userDoc = getUserDoc(legacyOwnerId);
  const [workoutSnapshot, rideSnapshot] = await Promise.all([
    userDoc
      .collection('workouts')
      .where('scheduled_date', '>=', startDate)
      .where('scheduled_date', '<=', endDate)
      .limit(500)
      .select('status', 'scheduled_date', 'completed_at', 'plan_day_snapshot.name')
      .get(),
    userDoc
      .collection('cyclingActivities')
      .where('date', '>=', startDate)
      .where('date', '<=', `${endDate}\uffff`)
      .limit(500)
      .select('date', 'durationMinutes', 'distanceMeters', 'sourceIdentities', 'name', 'type', 'stravaId')
      .get(),
  ]);

  const activities: LegacyActivityProjection[] = [];
  for (const doc of workoutSnapshot.docs) {
    const data = doc.data();
    if (data['status'] !== 'completed') continue;
    const completedAt =
      typeof data['completed_at'] === 'string' && data['completed_at'].length > 0
        ? toIsoInstant(data['completed_at'])
        : null;
    const scheduledDate =
      typeof data['scheduled_date'] === 'string' ? data['scheduled_date'] : startDate;
    const startAt = completedAt ?? toIsoInstant(scheduledDate);
    if (startAt === null) continue;
    const snapshot = data['plan_day_snapshot'];
    const name =
      typeof snapshot === 'object' &&
      snapshot !== null &&
      typeof (snapshot as Record<string, unknown>)['name'] === 'string'
        ? ((snapshot as Record<string, unknown>)['name'] as string)
        : 'Lifting';
    activities.push({
      id: `workout-${doc.id}`,
      kind: 'lift',
      provider: 'brados',
      name,
      startAt,
      endAt: null,
      durationMinutes: null,
      distanceMeters: null,
      stravaId: null,
      sourceIdentities: null,
    });
  }

  for (const doc of rideSnapshot.docs) {
    const data = doc.data();
    const dateValue = typeof data['date'] === 'string' ? data['date'] : null;
    if (dateValue === null) continue;
    const startAt = toIsoInstant(dateValue);
    if (startAt === null) continue;
    const durationMinutes =
      typeof data['durationMinutes'] === 'number' ? data['durationMinutes'] : null;
    const endAt =
      durationMinutes !== null
        ? new Date(Date.parse(startAt) + durationMinutes * 60_000).toISOString()
        : null;
    const sourceIdentities =
      typeof data['sourceIdentities'] === 'object' &&
      data['sourceIdentities'] !== null
        ? (data['sourceIdentities'] as Record<string, string>)
        : null;
    const rideName = typeof data['name'] === 'string' && data['name'].trim().length > 0
      ? data['name'].trim().slice(0, 256)
      : formatCyclingName(typeof data['type'] === 'string' ? data['type'] : '');
    activities.push({
      id: `cycling-${doc.id}`,
      kind: 'ride',
      provider: 'strava',
      name: rideName,
      startAt,
      endAt,
      durationMinutes,
      distanceMeters:
        typeof data['distanceMeters'] === 'number' ? data['distanceMeters'] : null,
      stravaId: typeof data['stravaId'] === 'number' ? data['stravaId'] : null,
      sourceIdentities,
    });
  }

  return activities.sort((a, b) => a.startAt.localeCompare(b.startAt));
}

export type { HealthHistoryBatchRequest, EnrollmentState } from '../types/health-history.js';
