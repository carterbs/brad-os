import type { Firestore } from 'firebase-admin/firestore';
import { getCollectionName } from '../firebase.js';
import type {
  IntervalsCalendarCache,
  IntervalsCalendarState,
  IntervalsPlannedRide,
} from '../types/intervals-calendar.js';
import { IntervalsCalendarRepository, parseRide } from './intervals-calendar.repository.js';

export class TrainingRepository {
  constructor(private readonly db: Firestore) {}

  private owner(user: string): FirebaseFirestore.DocumentReference {
    return this.db.collection(getCollectionName('users')).doc(user);
  }

  async archive(
    user: string,
    cache: IntervalsCalendarCache,
    today: string
  ): Promise<void> {
    const collection = this.owner(user).collection('trainingPlans');
    const events = new Map(
      cache.events.map((event) => [event.providerId, event])
    );
    await this.db.runTransaction(async (tx) => {
      const range = await tx.get(
        collection
          .where('date', '>=', cache.startDate)
          .where('date', '<=', cache.endDate)
      );
      const known = new Map(range.docs.map((doc) => [doc.id, doc.data()]));
      // New events may have moved from outside the range. Check them together
      // in the same transaction before deciding which revisions to write.
      const missing = [...events.keys()].filter((id) => !known.has(id));
      if (missing.length > 0) {
        const docs = await tx.getAll(...missing.map((id) => collection.doc(id)));
        for (const doc of docs) known.set(doc.id, doc.data() ?? {});
      }
      for (const [id, previous] of known) {
        const stamp = previous['observedAt'];
        if (typeof stamp === 'string' && stamp >= cache.fetchedAt) continue;
        const event = events.get(id);
        const ref = collection.doc(id);
        // A provider dropping an old event from its response is not a historical cancellation.
        if (event === undefined && String(previous['date']) < today) continue;
        if (event === undefined && previous['cancelled'] === true) continue;
        const next = event ?? { ...previous, cancelled: true };
        if (
          event &&
          previous['cancelled'] !== true &&
          JSON.stringify(parseRide(previous)) ===
            JSON.stringify(parseRide(event))
        )
          continue;
        tx.set(ref, { ...next, observedAt: cache.fetchedAt });
        tx.set(ref.collection('revisions').doc(cache.fetchedAt), {
          ...next,
          observedAt: cache.fetchedAt,
        });
      }
    });
  }

  async history(user: string): Promise<IntervalsPlannedRide[]> {
    const snapshot = await this.owner(user).collection('trainingPlans').get();
    return snapshot.docs.flatMap((doc) => {
      const data = doc.data();
      const ride = parseRide(data);
      return ride === null || data['cancelled'] === true ? [] : [ride];
    });
  }

  private status(user = 'default-user'): FirebaseFirestore.DocumentReference {
    return this.owner(user)
      .collection('integrations')
      .doc('training');
  }

  private readVerification(snapshot: FirebaseFirestore.DocumentSnapshot): string {
    const value: unknown = snapshot.get('verifiedThrough');
    return typeof value === 'string' ? value : '';
  }

  async verifiedThrough(): Promise<string> {
    return this.readVerification(await this.status().get());
  }

  async historyIntegrations(user: string): Promise<{
    calendar: IntervalsCalendarState;
    verifiedThrough: string;
  }> {
    const intervals = new IntervalsCalendarRepository(this.db);
    const [calendar, status] = await this.db.getAll(intervals.reference(user), this.status(user));
    if (!calendar || !status) throw new Error('Incomplete training integrations read');
    return {
      calendar: intervals.parseState(calendar.data()),
      verifiedThrough: this.readVerification(status),
    };
  }

  async markVerified(day: string): Promise<void> {
    const ref = this.status();
    await this.db.runTransaction(async (tx) => {
      const previous: unknown = (await tx.get(ref)).get('verifiedThrough');
      if (typeof previous !== 'string' || previous < day)
        tx.set(ref, { verifiedThrough: day }, { merge: true });
    });
  }
}
