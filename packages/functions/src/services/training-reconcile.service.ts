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
  const ftp = await stored.getCurrentFTP(user);
  const current = await stored.getCyclingActivities(user);
  for (let page = 1; page <= 10; page++) {
    const activities = await strava.fetchStravaActivities(token, page, 200);
    for (const item of strava.filterCyclingActivities(activities)) {
      const day = dayAt(new Date(item.start_date));
      if (day < from || item.moving_time < 30) continue;
      const existing = current.filter((ride) => ride.stravaId === item.id);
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
  const previous = await repository.verifiedThrough();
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
      true
    );
    if (result.status !== 'connected' || result.isStale)
      throw new Error('Calendar sync unavailable');
    start = offsetDay(last, 1);
  }
  await refreshRides(from);
  await repository.markVerified(through);
  return through;
}
