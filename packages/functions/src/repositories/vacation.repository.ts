import type { Firestore, Transaction } from 'firebase-admin/firestore';
import { getCollectionName } from '../firebase.js';
import type {
  VacationAction,
  VacationAuditRecord,
  VacationMutationReceipt,
  VacationPolicyRecord,
  VacationPolicyWindow,
  VacationScope,
  VacationSnapshot,
  VacationWindow,
} from '../shared.js';
import { AppError } from '../types/errors.js';
import { isRecord, readNumber, readString } from './firestore-type-guards.js';

export const DEFAULT_VACATION_USER_ID = 'default-user';

const datePattern = /^\d{4}-\d{2}-\d{2}$/u;
const scopes: readonly VacationScope[] = ['training', 'meals'];

function validDate(value: string): boolean {
  if (!datePattern.test(value)) return false;
  const parsed = new Date(`${value}T00:00:00.000Z`);
  return Number.isFinite(parsed.getTime()) && parsed.toISOString().slice(0, 10) === value;
}

function validTimeZone(value: string): boolean {
  try {
    new Intl.DateTimeFormat('en-US', { timeZone: value }).format(new Date(0));
    return true;
  } catch {
    return false;
  }
}

function parseWindow(value: unknown): VacationWindow | null {
  if (!isRecord(value)) return null;
  const id = readString(value, 'id');
  const startDate = readString(value, 'startDate');
  const lastAwayDate = readString(value, 'lastAwayDate');
  const rawScopes = value['scopes'];
  if (
    id === null ||
    id.length === 0 ||
    startDate === null ||
    lastAwayDate === null ||
    !validDate(startDate) ||
    !validDate(lastAwayDate) ||
    startDate > lastAwayDate ||
    !Array.isArray(rawScopes)
  ) {
    return null;
  }
  const parsedScopes = rawScopes.filter(
    (scope): scope is VacationScope => typeof scope === 'string' && scopes.includes(scope as VacationScope)
  );
  if (
    parsedScopes.length !== rawScopes.length ||
    parsedScopes.length === 0 ||
    new Set(parsedScopes).size !== parsedScopes.length
  ) {
    return null;
  }
  return { id, startDate, lastAwayDate, scopes: parsedScopes };
}

function parseWindows(value: unknown): VacationWindow[] | null {
  if (!Array.isArray(value)) return null;
  const result: VacationWindow[] = [];
  for (const item of value) {
    const parsed = parseWindow(item);
    if (parsed === null) return null;
    result.push(parsed);
  }
  return result;
}

function parsePolicyWindows(value: unknown): VacationPolicyWindow[] | null {
  if (!Array.isArray(value)) return null;
  const result: VacationPolicyWindow[] = [];
  for (const item of value) {
    const base = parseWindow(item);
    if (base === null || !isRecord(item)) return null;
    const activatedAt = readString(item, 'activatedAt');
    if (activatedAt !== null && !Number.isFinite(Date.parse(activatedAt))) return null;
    result.push({ ...base, ...(activatedAt === null ? {} : { activatedAt }) });
  }
  return result;
}

function validWindowCollection(windows: readonly VacationWindow[]): boolean {
  if (new Set(windows.map((item) => item.id)).size !== windows.length) return false;
  const sorted = [...windows].sort((left, right) => left.startDate.localeCompare(right.startDate));
  for (let index = 1; index < sorted.length; index += 1) {
    const previous = sorted[index - 1];
    const current = sorted[index];
    if (previous !== undefined && current !== undefined && previous.lastAwayDate >= current.startDate) {
      return false;
    }
  }
  return true;
}

function parseSnapshot(value: unknown): VacationSnapshot | null {
  if (!isRecord(value)) return null;
  const revision = readNumber(value, 'revision');
  const planningDate = readString(value, 'planningDate');
  const planningTimeZone = readString(value, 'planningTimeZone');
  const verifiedAt = readString(value, 'verifiedAt');
  const windows = parseWindows(value['windows']);
  if (
    revision === null ||
    !Number.isInteger(revision) ||
    revision < 0 ||
    planningDate === null ||
    !validDate(planningDate) ||
    planningTimeZone === null ||
    !validTimeZone(planningTimeZone) ||
    verifiedAt === null ||
    windows === null ||
    !validWindowCollection(windows)
  ) {
    return null;
  }
  return { revision, planningDate, planningTimeZone, verifiedAt, windows };
}

function parsePolicy(value: unknown): VacationPolicyRecord | null {
  if (!isRecord(value)) return null;
  const revision = readNumber(value, 'revision');
  const planningTimeZone = readString(value, 'planningTimeZone');
  const windows = parsePolicyWindows(value['windows']);
  const createdAt = readString(value, 'createdAt');
  const updatedAt = readString(value, 'updatedAt');
  if (
    revision === null ||
    !Number.isInteger(revision) ||
    revision < 1 ||
    planningTimeZone === null ||
    !validTimeZone(planningTimeZone) ||
    windows === null ||
    !validWindowCollection(windows) ||
    createdAt === null ||
    updatedAt === null
  ) {
    return null;
  }
  return { revision, planningTimeZone, windows, createdAt, updatedAt };
}

function parseReceipt(value: unknown): VacationMutationReceipt | null {
  if (!isRecord(value)) return null;
  const revision = readNumber(value, 'revision');
  const mutationId = readString(value, 'mutationId');
  const rawAction = readString(value, 'action');
  const fingerprint = readString(value, 'fingerprint');
  const snapshot = parseSnapshot(value['snapshot']);
  const actions: readonly VacationAction[] = ['create', 'update', 'cancel'];
  if (
    revision === null ||
    !Number.isInteger(revision) ||
    revision < 1 ||
    mutationId === null ||
    mutationId.length === 0 ||
    rawAction === null ||
    !actions.includes(rawAction as VacationAction) ||
    fingerprint === null ||
    snapshot === null
  ) {
    return null;
  }
  return {
    revision,
    mutationId,
    action: rawAction as VacationAction,
    fingerprint,
    snapshot,
  };
}

function unavailable(): AppError {
  return new AppError(503, 'VACATION_UNAVAILABLE', 'Verified vacation policy is unavailable');
}

export class VacationRepository {
  constructor(private readonly db: Firestore) {}

  private owner(userId: string): FirebaseFirestore.DocumentReference {
    return this.db.collection(getCollectionName('users')).doc(userId);
  }

  private policyReference(userId: string): FirebaseFirestore.DocumentReference {
    return this.owner(userId).collection('integrations').doc('vacationPolicy');
  }

  private receiptReference(
    userId: string,
    mutationId: string
  ): FirebaseFirestore.DocumentReference {
    return this.policyReference(userId).collection('mutations').doc(mutationId);
  }

  private auditReference(userId: string, revision: number): FirebaseFirestore.DocumentReference {
    return this.policyReference(userId).collection('audit').doc(String(revision).padStart(8, '0'));
  }

  async read(userId: string = DEFAULT_VACATION_USER_ID): Promise<VacationPolicyRecord | null> {
    const snapshot = await this.policyReference(userId).get();
    if (!snapshot.exists) return null;
    const parsed = parsePolicy(snapshot.data());
    if (parsed === null) throw unavailable();
    return parsed;
  }

  async readInTransaction(
    transaction: Transaction,
    userId: string = DEFAULT_VACATION_USER_ID
  ): Promise<VacationPolicyRecord | null> {
    const snapshot = await transaction.get(this.policyReference(userId));
    if (!snapshot.exists) return null;
    const parsed = parsePolicy(snapshot.data());
    if (parsed === null) throw unavailable();
    return parsed;
  }

  async readReceiptInTransaction(
    transaction: Transaction,
    userId: string,
    mutationId: string
  ): Promise<VacationMutationReceipt | null> {
    const snapshot = await transaction.get(this.receiptReference(userId, mutationId));
    if (!snapshot.exists) return null;
    const parsed = parseReceipt(snapshot.data());
    if (parsed === null) throw unavailable();
    return parsed;
  }

  async runTransaction<T>(callback: (transaction: Transaction) => Promise<T>): Promise<T> {
    return this.db.runTransaction(callback);
  }

  async lockWorkoutsInRange(
    transaction: Transaction,
    fromDate: string,
    toDate: string
  ): Promise<void> {
    if (fromDate > toDate) return;
    // The transaction locks matching documents without reading their contents.
    const query = this.db
      .collection(getCollectionName('workouts'))
      .where('scheduled_date', '>=', fromDate)
      .where('scheduled_date', '<=', toDate)
      .select();
    await transaction.get(query);
  }

  writePolicy(
    transaction: Transaction,
    userId: string,
    policy: VacationPolicyRecord
  ): void {
    transaction.set(this.policyReference(userId), {
      revision: policy.revision,
      planningTimeZone: policy.planningTimeZone,
      windows: policy.windows,
      createdAt: policy.createdAt,
      updatedAt: policy.updatedAt,
    });
  }

  writeReceipt(
    transaction: Transaction,
    userId: string,
    receipt: VacationMutationReceipt
  ): void {
    transaction.set(this.receiptReference(userId, receipt.mutationId), receipt);
  }

  writeAudit(
    transaction: Transaction,
    userId: string,
    audit: VacationAuditRecord
  ): void {
    transaction.set(this.auditReference(userId, audit.revision), audit);
  }
}
