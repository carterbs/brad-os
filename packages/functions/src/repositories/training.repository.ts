import type { Firestore } from 'firebase-admin/firestore';
import { getCollectionName } from '../firebase.js';
import type {
  IntervalsCalendarCache,
  IntervalsPlannedRide,
} from '../types/intervals-calendar.js';
import { parseRide } from './intervals-calendar.repository.js';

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
      for (const id of events.keys()) {
        if (!known.has(id))
          known.set(id, (await tx.get(collection.doc(id))).data() ?? {});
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

  private status(): FirebaseFirestore.DocumentReference {
    return this.owner('default-user')
      .collection('integrations')
      .doc('training');
  }

  async verifiedThrough(): Promise<string> {
    const value: unknown = (await this.status().get()).get('verifiedThrough');
    return typeof value === 'string' ? value : '';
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
