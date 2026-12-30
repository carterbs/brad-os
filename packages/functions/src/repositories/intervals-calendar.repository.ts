import type { Firestore } from 'firebase-admin/firestore';
import { getCollectionName } from '../firebase.js';
import type {
  IntervalsCalendarCache,
  IntervalsCalendarRepositoryProtocol,
  IntervalsCalendarState,
  IntervalsPlannedRide,
  IntervalsRideConfirmation,
} from '../types/intervals-calendar.js';
import { ConflictError } from '../types/errors.js';
import { isRecord, readString } from './firestore-type-guards.js';

export function parseRide(value: unknown): IntervalsPlannedRide | null {
  if (!isRecord(value)) return null;
  const providerId = readString(value, 'providerId');
  const date = readString(value, 'date');
  const title = readString(value, 'title');
  const activityType = readString(value, 'activityType');
  if (providerId === null || date === null || title === null || activityType === null) {
    return null;
  }
  const durationMinutes = value['durationMinutes'];
  const confirmedActivityId = readString(value, 'confirmedActivityId');
  return {
    providerId,
    date,
    title,
    activityType,
    ...(typeof value['pairedActivityId'] === 'string' ? { pairedActivityId: value['pairedActivityId'] } : {}),
    ...(typeof durationMinutes === 'number' && Number.isInteger(durationMinutes)
      ? { durationMinutes }
      : {}),
    ...(confirmedActivityId === null ? {} : { confirmedActivityId }),
  };
}

function parseCache(value: unknown): IntervalsCalendarCache | null {
  if (!isRecord(value)) return null;
  const startDate = readString(value, 'startDate');
  const endDate = readString(value, 'endDate');
  const fetchedAt = readString(value, 'fetchedAt');
  const rawEvents = value['events'];
  if (
    startDate === null ||
    endDate === null ||
    fetchedAt === null ||
    !Array.isArray(rawEvents)
  ) {
    return null;
  }
  const events = rawEvents.map(parseRide);
  if (events.some((event) => event === null)) return null;
  return {
    startDate,
    endDate,
    fetchedAt,
    events: events.filter((event): event is IntervalsPlannedRide => event !== null),
  };
}

function parseConfirmations(value: unknown): Record<string, IntervalsRideConfirmation> {
  if (!isRecord(value)) return {};
  const confirmations: Record<string, IntervalsRideConfirmation> = {};
  for (const [eventId, raw] of Object.entries(value)) {
    if (!isRecord(raw)) continue;
    const activityId = readString(raw, 'activityId');
    const eventDate = readString(raw, 'eventDate');
    const confirmedAt = readString(raw, 'confirmedAt');
    if (activityId !== null && eventDate !== null && confirmedAt !== null) {
      confirmations[eventId] = { activityId, eventDate, confirmedAt };
    }
  }
  return confirmations;
}

/**
 * Stores only sanitized event summaries and explicit local ride confirmations.
 * The environment-prefixed users collection keeps dev and prod calendars isolated.
 */
export class IntervalsCalendarRepository implements IntervalsCalendarRepositoryProtocol {
  constructor(private readonly db: Firestore) {}

  reference(userId: string): FirebaseFirestore.DocumentReference {
    return this.db
      .collection(getCollectionName('users'))
      .doc(userId)
      .collection('integrations')
      .doc('intervalsCalendar');
  }

  async read(userId: string): Promise<IntervalsCalendarState> {
    const snapshot = await this.reference(userId).get();
    return this.parseState(snapshot.data());
  }

  parseState(data: unknown): IntervalsCalendarState {
    if (!isRecord(data)) return { cache: null, confirmations: {} };
    return {
      cache: parseCache(data['plannedRidesCache']),
      confirmations: parseConfirmations(data['confirmedPlannedRides']),
    };
  }

  async saveSnapshot(userId: string, cache: IntervalsCalendarCache): Promise<void> {
    await this.reference(userId).set({ plannedRidesCache: cache }, { merge: true });
  }

  async confirm(
    userId: string,
    eventId: string,
    eventDate: string,
    activityId: string,
    confirmedAt: string
  ): Promise<void> {
    const reference = this.reference(userId);
    await this.db.runTransaction(async (transaction) => {
      const snapshot = await transaction.get(reference);
      const data = snapshot.data();
      const existing = isRecord(data)
        ? parseConfirmations(data['confirmedPlannedRides'])
        : {};
      const conflictingEvent = Object.entries(existing).find(
        ([otherEventId, confirmation]) =>
          otherEventId !== eventId && confirmation.activityId === activityId
      );
      if (conflictingEvent !== undefined) {
        throw new ConflictError('A recorded ride can confirm only one planned ride.');
      }
      existing[eventId] = { activityId, eventDate, confirmedAt };
      transaction.set(reference, { confirmedPlannedRides: existing }, { merge: true });
    });
  }

  async clearConfirmation(userId: string, eventId: string): Promise<void> {
    const reference = this.reference(userId);
    await this.db.runTransaction(async (transaction) => {
      const snapshot = await transaction.get(reference);
      const data = snapshot.data();
      if (!isRecord(data)) return;
      const confirmations = parseConfirmations(data['confirmedPlannedRides']);
      if (confirmations[eventId] === undefined) return;
      delete confirmations[eventId];
      transaction.set(reference, { confirmedPlannedRides: confirmations }, { merge: true });
    });
  }
}
