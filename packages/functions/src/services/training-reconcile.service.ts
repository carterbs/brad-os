import { getFirestoreDb } from '../firebase.js';
import { TrainingRepository } from '../repositories/training.repository.js';
import { deadline, offsetDay, dayAt } from './training.service.js';
import { getIntervalsCalendarService } from './index.js';
import * as stored from './firestore-cycling.service.js';
import * as strava from './strava.service.js';

const user = 'default-user';

async function accessToken(): Promise<string> {
  const tokens = await stored.getStravaTokens(user);
  if (!tokens) throw new Error('Strava sync unavailable');
  if (!strava.areTokensExpired(tokens)) return tokens.accessToken;
  const client = process.env['STRAVA_CLIENT_ID'];
  const secret = process.env['STRAVA_CLIENT_SECRET'];
  if (!client || !secret) throw new Error('Strava sync unavailable');
  const next = await strava.refreshStravaTokens(
    client,
    secret,
    tokens.refreshToken
  );
  await stored.setStravaTokens(user, { ...next, athleteId: tokens.athleteId });
  return next.accessToken;
}

async function refreshRides(from: string): Promise<void> {
  const token = await accessToken();
  const ftpRead = stored.getCurrentFTP(user);
  const [ftp, current] = await Promise.all([
    ftpRead,
    stored.getCyclingActivities(user),
  ]).catch(async (error: unknown) => {
    // Preserve the first failure from the sequential reads.
    await ftpRead;
    throw error;
  });
  // Keep the same pre-import snapshot and every legacy copy in read order.
  const byStravaId = new Map<number | undefined, typeof current>();
  for (const ride of current) {
    const copies = byStravaId.get(ride.stravaId);
    if (copies) copies.push(ride);
    else byStravaId.set(ride.stravaId, [ride]);
  }
  for (let page = 1; page <= 10; page++) {
    const activities = await strava.fetchStravaActivities(token, page, 200);
    for (const item of strava.filterCyclingActivities(activities)) {
      const day = dayAt(new Date(item.start_date));
      if (day < from || item.moving_time < 30) continue;
      const existing = byStravaId.get(item.id) ?? [];
      // Name backfills don't need to recreate ride identities, streams or metrics.
      // On conflicting facts keep the repository's normal identity checks.
      if (
        existing.length &&
        existing.every(
          (ride) =>
            ride.date === item.start_date &&
            ride.durationMinutes === Math.round(item.moving_time / 60)
        )
      ) {
        const name = item.name?.trim().slice(0, 256);
        for (const ride of existing) {
          if (!name || ride.name === name) continue;
          if (!(await stored.updateCyclingActivity(user, ride.id, { name })))
            throw new Error('Ride changed during reconciliation');
        }
        continue;
      }
      const ride = strava.processStravaActivity(item, ftp?.value ?? 200, user);
      await stored.createCyclingActivity(user, ride);
    }
    if (
      activities.length === 0 ||
      activities.some((a) => dayAt(new Date(a.start_date)) < from)
    )
      return;
  }
  throw new Error('Incomplete Strava history');
}

// Called by the authenticated scheduler. Advance only after both reads and all imports succeeded.
export async function reconcileTraining(now: Date): Promise<string> {
  const repository = new TrainingRepository(getFirestoreDb());
  const through = deadline(now);
  const { calendar, verifiedThrough: previous } = await repository.historyIntegrations(user);
  const today = dayAt(now);
  let start = !previous
    ? offsetDay(today, -185)
    : previous < offsetDay(today, -14)
      ? previous
      : offsetDay(today, -14);
  const end = offsetDay(today, 14);
  const from = start;
  while (start <= end) {
    const last = offsetDay(start, 30) < end ? offsetDay(start, 30) : end;
    const result = await getIntervalsCalendarService().getPlannedRides(
      user,
      start,
      last,
      true,
      // Subsequent slices must read state after the preceding writes.
      start === from ? calendar : undefined
    );
    if (result.status !== 'connected' || result.isStale)
      throw new Error('Calendar sync unavailable');
    start = offsetDay(last, 1);
  }
  await refreshRides(from);
  await repository.markVerified(through);
  return through;
}
