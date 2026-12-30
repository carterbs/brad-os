import '../__tests__/supertest-loopback.setup.js';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import request from 'supertest';
import type { CyclingActivity, StravaActivity } from '../shared.js';

const mockCyclingService = vi.hoisted(() => ({
  getCyclingActivities: vi.fn(),
  getCyclingActivityById: vi.fn(),
  getCyclingActivityWithStreams: vi.fn(),
  createCyclingActivity: vi.fn(),
  deleteCyclingActivity: vi.fn(),
  getActivityStreams: vi.fn(),
  countLeadingValidStreams: vi.fn(),
  saveActivityStreams: vi.fn(),
  getCurrentFTP: vi.fn(),
  getFTPHistory: vi.fn(),
  createFTPEntry: vi.fn(),
  getWeightGoal: vi.fn(),
  setWeightGoal: vi.fn(),
  getStravaTokens: vi.fn(),
  setStravaTokens: vi.fn(),
  getStravaSyncStatus: vi.fn(),
  recordStravaSyncCompletion: vi.fn(),
  getStravaSyncErrorMessage: vi.fn(
    (code: string) =>
      ({
        not_connected: 'Strava not connected. Please connect Strava first.',
        credentials_missing:
          'Strava sync is unavailable because server credentials are missing.',
        authorization_failed:
          'Strava authorization failed. Reconnect Strava and try again.',
        rate_limited:
          'Strava is temporarily limiting syncs. Please try again later.',
        unavailable: 'Strava is temporarily unavailable. Please try again.',
        failed: 'Strava sync failed. Please try again.',
      })[code] ?? 'Strava sync failed. Please try again.'
  ),
  getLatestVO2Max: vi.fn(),
  getVO2MaxHistory: vi.fn(),
  saveVO2MaxEstimate: vi.fn(),
  getCyclingProfile: vi.fn(),
  setCyclingProfile: vi.fn(),
}));

const mockStravaService = vi.hoisted(() => ({
  areTokensExpired: vi.fn(),
  refreshStravaTokens: vi.fn(),
  fetchActivityStreams: vi.fn(),
  fetchStravaActivities: vi.fn(),
  filterCyclingActivities: vi.fn(),
  processStravaActivity: vi.fn(),
}));

const mockTrainingLoadService = vi.hoisted(() => ({
  calculateTrainingLoadMetrics: vi.fn(),
}));

const mockVo2MaxService = vi.hoisted(() => ({
  estimateVO2MaxFromFTP: vi.fn(),
  categorizeVO2Max: vi.fn(),
}));

vi.mock('../services/firestore-cycling.service.js', () => mockCyclingService);
vi.mock('../services/strava.service.js', () => mockStravaService);
vi.mock('../services/training-load.service.js', () => mockTrainingLoadService);
vi.mock('../services/vo2max.service.js', () => mockVo2MaxService);
vi.mock('../firebase.js', () => ({
  getFirestoreDb: vi.fn(),
  getCollectionName: vi.fn((name: string) => name),
}));
vi.mock('../middleware/app-check.js', () => ({
  requireAppCheck: (_req: unknown, _res: unknown, next: () => void): void =>
    next(),
}));

import { cyclingApp } from './cycling.js';

function activity(): CyclingActivity {
  return {
    id: 'activity-1',
    stravaId: 12345,
    userId: 'default-user',
    date: '2026-07-26T12:00:00.000Z',
    durationMinutes: 45,
    avgPower: 180,
    normalizedPower: 190,
    maxPower: 350,
    avgHeartRate: 145,
    maxHeartRate: 170,
    tss: 55,
    intensityFactor: 0.8,
    type: 'threshold',
    source: 'strava',
    createdAt: '2026-07-26T13:00:00.000Z',
  };
}

describe('Cycling data handler', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockCyclingService.countLeadingValidStreams.mockReset();
    mockCyclingService.getActivityStreams.mockReset();
    mockStravaService.fetchActivityStreams.mockReset();
    mockCyclingService.recordStravaSyncCompletion.mockResolvedValue(undefined);
  });

  it('returns stored Strava activities', async () => {
    mockCyclingService.getCyclingActivities.mockResolvedValue([activity()]);

    const response = await request(cyclingApp).get('/activities?limit=7');

    expect(response.status).toBe(200);
    expect(response.body).toEqual({ success: true, data: [activity()] });
    expect(mockCyclingService.getCyclingActivities).toHaveBeenCalledWith(
      'default-user',
      7
    );
  });

  it('returns recent workload derived from stored activities', async () => {
    mockCyclingService.getCyclingActivities.mockResolvedValue([activity()]);
    mockTrainingLoadService.calculateTrainingLoadMetrics.mockReturnValue({
      atl: 40,
      ctl: 35,
      tsb: -5,
    });

    const response = await request(cyclingApp).get('/training-load');

    expect(response.status).toBe(200);
    expect(response.body.data).toMatchObject({ atl: 40, ctl: 35, tsb: -5 });
  });

  it('categorizes only the first VO2 estimate from the same ordered history', async () => {
    const history = [
      { id: 'b', date: '2026-07-26', value: 45 },
      { id: 'a', date: '2026-07-26', value: 48 },
    ];
    mockCyclingService.getVO2MaxHistory.mockResolvedValueOnce(history);
    mockVo2MaxService.categorizeVO2Max.mockReturnValueOnce('good');

    const response = await request(cyclingApp).get('/vo2max').set('x-user-id', 'user-7');

    expect(response.status).toBe(200);
    expect(response.body.data).toEqual({ latest: { ...history[0], category: 'good' }, history });
    expect(mockVo2MaxService.categorizeVO2Max).toHaveBeenCalledWith(45);
    expect(mockCyclingService.getVO2MaxHistory).toHaveBeenCalledWith('user-7');
    expect(mockCyclingService.getLatestVO2Max).not.toHaveBeenCalled();
  });

  it('keeps latest null with no VO2 estimates', async () => {
    mockCyclingService.getVO2MaxHistory.mockResolvedValueOnce([]);
    const response = await request(cyclingApp).get('/vo2max');
    expect(response.body.data).toEqual({ latest: null, history: [] });
    expect(mockVo2MaxService.categorizeVO2Max).not.toHaveBeenCalled();
    expect(mockCyclingService.getLatestVO2Max).not.toHaveBeenCalled();
  });

  it('distinguishes a missing ride from missing streams and returns only stream data on success', async () => {
    const streams = { activityId: 'ride', watts: [100, 110] };
    mockCyclingService.getCyclingActivityWithStreams
      .mockResolvedValueOnce(null)
      .mockResolvedValueOnce({ activity: activity(), streams: null })
      .mockResolvedValueOnce({ activity: activity(), streams });

    const missingRide = await request(cyclingApp).get('/activities/ride/streams');
    expect(missingRide.status).toBe(404);
    expect(missingRide.body.error.message).toBe('CyclingActivity with id ride not found');
    const missingStreams = await request(cyclingApp).get('/activities/ride/streams');
    expect(missingStreams.status).toBe(404);
    expect(missingStreams.body.error.message).toBe('Streams for activity ride not found');
    const found = await request(cyclingApp).get('/activities/ride/streams').set('x-user-id', 'user-7');
    expect(found.status).toBe(200);
    expect(found.body).toEqual({ success: true, data: streams });
    expect(mockCyclingService.getCyclingActivityWithStreams).toHaveBeenLastCalledWith('user-7', 'ride');
    expect(mockCyclingService.getCyclingActivityById).not.toHaveBeenCalled();
    expect(mockCyclingService.getActivityStreams).not.toHaveBeenCalled();
  });

  it('keeps manual Strava sync available', async () => {
    mockCyclingService.getStravaTokens.mockResolvedValue(null);

    const response = await request(cyclingApp).post('/sync');

    expect(response.status).toBe(400);
    expect(response.body).toEqual({
      success: false,
      error: 'Strava not connected. Please connect Strava first.',
    });
  });

  it('batches existing streams and rechecks the next ride after an external fetch or failure', async () => {
    mockCyclingService.getStravaTokens.mockResolvedValueOnce({ accessToken: 'fixture' });
    mockStravaService.areTokensExpired.mockReturnValueOnce(false);
    mockCyclingService.getCyclingActivities.mockResolvedValueOnce([
      { ...activity(), id: 'manual', source: 'manual' },
      ...['first', 'second', 'third', 'fourth', 'last'].map((id, index) =>
        ({ ...activity(), id, stravaId: index + 1 })
      ),
    ]);
    mockCyclingService.countLeadingValidStreams.mockResolvedValueOnce(2);
    mockCyclingService.getActivityStreams
      .mockResolvedValueOnce(null)
      .mockResolvedValueOnce({ sampleCount: 2 });
    mockStravaService.fetchActivityStreams
      .mockResolvedValueOnce({ time: { data: [0, 1] } })
      .mockRejectedValueOnce(new Error('provider error'));

    const response = await request(cyclingApp).post('/activities/backfill-streams');

    expect(response.body).toEqual({ success: true, data: { skipped: 4, failed: 1, backfilled: 1 } });
    expect(mockCyclingService.countLeadingValidStreams.mock.calls).toEqual([
      ['default-user', ['first', 'second', 'third', 'fourth', 'last']],
    ]);
    expect(mockCyclingService.getActivityStreams.mock.calls).toEqual([
      ['default-user', 'fourth'],
      ['default-user', 'last'],
    ]);
    expect(mockStravaService.fetchActivityStreams.mock.calls.map((call) => call[1])).toEqual([3, 4]);
    expect(mockCyclingService.saveActivityStreams).toHaveBeenCalledOnce();
    expect(mockCyclingService.saveActivityStreams).toHaveBeenCalledWith(
      'default-user', 'third', expect.objectContaining({ sampleCount: 2, time: [0, 1] })
    );
    expect(mockCyclingService.saveActivityStreams.mock.invocationCallOrder[0])
      .toBeLessThan(mockCyclingService.getActivityStreams.mock.invocationCallOrder[0]);
  });

  it('checks a history of existing streams in bounded groups without Strava calls', async () => {
    mockCyclingService.getStravaTokens.mockResolvedValueOnce({ accessToken: 'fixture' });
    mockStravaService.areTokensExpired.mockReturnValueOnce(false);
    mockCyclingService.getCyclingActivities.mockResolvedValueOnce(
      Array.from({ length: 391 }, (_, index) => ({ ...activity(), id: String(index) }))
    );
    mockCyclingService.countLeadingValidStreams.mockImplementation(
      async (_user: string, ids: string[]) => ids.length
    );
    mockCyclingService.getActivityStreams.mockResolvedValue({ sampleCount: 2 });
    const response = await request(cyclingApp).post('/activities/backfill-streams');
    expect(response.body.data).toEqual({ skipped: 391, failed: 0, backfilled: 0 });
    const batches = mockCyclingService.countLeadingValidStreams.mock.calls;
    expect(batches.length).toBeGreaterThan(1);
    expect(batches.length).toBeLessThan(10);
    const singles = mockCyclingService.getActivityStreams.mock.calls.map((call) => call[1]);
    expect([...batches.flatMap((call) => call[1]), ...singles])
      .toEqual(Array.from({ length: 391 }, (_, i) => String(i)));
    expect(mockStravaService.fetchActivityStreams).not.toHaveBeenCalled();
  });

  it('avoids repeated lookahead on alternating gaps and resumes batches on contiguous runs', async () => {
    const rides = Array.from({ length: 72 }, (_, i) => ({ ...activity(), id: String(i), stravaId: i + 1 }));
    const missing = (id: string): boolean => Number(id) < 32 && Number(id) % 2 === 0;
    mockCyclingService.getStravaTokens.mockResolvedValueOnce({ accessToken: 'fixture' });
    mockStravaService.areTokensExpired.mockReturnValueOnce(false);
    mockCyclingService.getCyclingActivities.mockResolvedValueOnce(rides);
    mockCyclingService.countLeadingValidStreams.mockImplementation(async (_user: string, ids: string[]) => {
      const gap = ids.findIndex(missing);
      return gap === -1 ? ids.length : gap;
    });
    mockCyclingService.getActivityStreams.mockImplementation(async (_user: string, id: string) =>
      missing(id) ? null : { sampleCount: 2 }
    );
    mockStravaService.fetchActivityStreams.mockResolvedValue({ time: { data: [0, 1] } });

    const response = await request(cyclingApp).post('/activities/backfill-streams');

    expect(response.body.data).toEqual({ skipped: 56, failed: 0, backfilled: 16 });
    const groups = mockCyclingService.countLeadingValidStreams.mock.calls.map((call) => call[1] as string[]);
    expect(groups.filter((ids) => Number(ids[0]) < 32)).toHaveLength(1);
    expect(groups.some((ids) => Number(ids[0]) >= 32 && ids.length > 1)).toBe(true);
    expect(groups.flat().length + mockCyclingService.getActivityStreams.mock.calls.length)
      .toBeLessThanOrEqual(rides.length + groups[0]!.length);
    expect(mockCyclingService.saveActivityStreams.mock.calls.map((call) => call[1]))
      .toEqual(rides.filter((ride) => missing(ride.id)).map((ride) => ride.id));
  });

  it('replays a failed batch in order so earlier backfills persist before a later read error', async () => {
    mockCyclingService.getStravaTokens.mockResolvedValueOnce({ accessToken: 'fixture' });
    mockStravaService.areTokensExpired.mockReturnValueOnce(false);
    mockCyclingService.getCyclingActivities.mockResolvedValueOnce(
      ['gap', 'present', 'unreadable', 'later'].map((id) => ({ ...activity(), id }))
    );
    mockCyclingService.countLeadingValidStreams.mockRejectedValueOnce(new Error('batch failed'));
    mockCyclingService.getActivityStreams
      .mockResolvedValueOnce(null)
      .mockResolvedValueOnce({ sampleCount: 2 })
      .mockRejectedValueOnce(new Error('read failed'));
    mockStravaService.fetchActivityStreams.mockResolvedValueOnce({ time: { data: [0, 1] } });

    const response = await request(cyclingApp).post('/activities/backfill-streams');

    expect(response.status).toBe(500);
    expect(mockCyclingService.getActivityStreams.mock.calls.map((call) => call[1]))
      .toEqual(['gap', 'present', 'unreadable']);
    expect(mockCyclingService.saveActivityStreams.mock.calls.map((call) => call[1])).toEqual(['gap']);
    expect(mockCyclingService.saveActivityStreams.mock.invocationCallOrder[0])
      .toBeLessThan(mockCyclingService.getActivityStreams.mock.invocationCallOrder[1]);
  });

  it('retries in small groups after a failed history read and preserves earlier repairs', async () => {
    const rides = Array.from({ length: 80 }, (_, i) => ({ ...activity(), id: String(i) }));
    mockCyclingService.getStravaTokens.mockResolvedValueOnce({ accessToken: 'fixture' });
    mockStravaService.areTokensExpired.mockReturnValueOnce(false);
    mockCyclingService.getCyclingActivities.mockResolvedValueOnce(rides);
    mockCyclingService.countLeadingValidStreams.mockImplementation(async (_user: string, ids: string[]) => {
      if (ids.includes('29')) throw new Error('unreadable stream');
      return ids.length;
    });
    mockCyclingService.getActivityStreams.mockImplementation(async (_user: string, id: string) => {
      if (id === '29') throw new Error('unreadable stream');
      return id === '25' ? null : { sampleCount: 2 };
    });
    mockStravaService.fetchActivityStreams.mockResolvedValueOnce({ time: { data: [0, 1] } });

    const response = await request(cyclingApp).post('/activities/backfill-streams');

    expect(response.status).toBe(500);
    const groups = mockCyclingService.countLeadingValidStreams.mock.calls.map((call) => call[1]);
    expect(groups).toEqual([rides, rides.slice(12, 24), rides.slice(24, 36)]
      .map((group) => group.map((ride) => ride.id)));
    expect(mockCyclingService.getActivityStreams.mock.calls.map((call) => call[1]))
      .toEqual([...rides.slice(0, 12), ...rides.slice(24, 30)].map((ride) => ride.id));
    expect(mockCyclingService.saveActivityStreams.mock.calls.map((call) => call[1])).toEqual(['25']);
  });

  it('returns to batching promptly after an isolated first gap', async () => {
    mockCyclingService.getStravaTokens.mockResolvedValueOnce({ accessToken: 'fixture' });
    mockStravaService.areTokensExpired.mockReturnValueOnce(false);
    mockCyclingService.getCyclingActivities.mockResolvedValueOnce(
      Array.from({ length: 43 }, (_, i) => ({ ...activity(), id: String(i) }))
    );
    mockCyclingService.countLeadingValidStreams.mockResolvedValueOnce(0)
      .mockImplementation(async (_user: string, ids: string[]) => ids.length);
    mockCyclingService.getActivityStreams.mockResolvedValue({ sampleCount: 2 });
    mockStravaService.fetchActivityStreams.mockResolvedValueOnce({ time: { data: [0, 1] } });

    const response = await request(cyclingApp).post('/activities/backfill-streams');

    expect(response.body.data).toEqual({ skipped: 42, failed: 0, backfilled: 1 });
    expect(mockCyclingService.getActivityStreams.mock.calls.length).toBeLessThan(10);
    expect(mockCyclingService.countLeadingValidStreams.mock.calls.length).toBeGreaterThan(1);
  });

  it('returns sync status from the user-scoped status store', async () => {
    const status = {
      lastAttemptAt: '2026-12-01T10:00:00.000Z',
      lastOutcome: 'failure',
      lastError: 'Strava sync failed. Please try again.',
      lastSuccessfulImportAt: '2026-11-30T10:00:00.000Z',
      historyState: 'available',
    };
    mockCyclingService.getStravaSyncStatus.mockResolvedValue(status);

    const response = await request(cyclingApp)
      .get('/sync')
      .set('x-user-id', 'user-7');

    expect(response.status).toBe(200);
    expect(response.body).toEqual({ success: true, data: status });
    expect(mockCyclingService.getStravaSyncStatus).toHaveBeenCalledWith(
      'user-7'
    );
  });

  it('records an empty successful sync without claiming a successful import', async () => {
    mockCyclingService.getStravaTokens.mockResolvedValue({
      accessToken: 'fixture-access',
      refreshToken: 'fixture-refresh',
      expiresAt: 2_000_000_000,
      athleteId: 101,
    });
    mockCyclingService.getCurrentFTP.mockResolvedValue(null);
    mockStravaService.areTokensExpired.mockReturnValue(false);
    mockStravaService.fetchStravaActivities.mockResolvedValueOnce([]);
    mockStravaService.filterCyclingActivities.mockReturnValue([]);
    mockCyclingService.getCyclingActivities.mockResolvedValue([]);

    const response = await request(cyclingApp).post('/sync');

    expect(response.status).toBe(200);
    expect(response.body.data).toMatchObject({
      total: 0,
      imported: 0,
      skipped: 0,
    });
    expect(mockCyclingService.recordStravaSyncCompletion).toHaveBeenCalledWith(
      'default-user',
      expect.objectContaining({
        outcome: 'success',
        imported: false,
        historyState: 'empty',
      })
    );
  });

  it('maps upstream failures to a safe status and response message', async () => {
    const sensitiveValue = 'fixture-secret-upstream-body';
    mockCyclingService.getStravaTokens.mockResolvedValue({
      accessToken: 'fixture-access',
      refreshToken: 'fixture-refresh',
      expiresAt: 2_000_000_000,
      athleteId: 101,
    });
    mockCyclingService.getCurrentFTP.mockResolvedValue(null);
    mockStravaService.areTokensExpired.mockReturnValue(false);
    mockStravaService.fetchStravaActivities.mockRejectedValue(
      new Error(`Upstream response ${sensitiveValue}`)
    );

    const response = await request(cyclingApp).post('/sync');
    const serializedResponse = JSON.stringify(response.body);

    expect(response.status).toBe(502);
    expect(response.body).toEqual({
      success: false,
      error: 'Strava sync failed. Please try again.',
    });
    expect(serializedResponse).not.toContain(sensitiveValue);
    expect(mockCyclingService.recordStravaSyncCompletion).toHaveBeenCalledWith(
      'default-user',
      expect.objectContaining({ outcome: 'failure', errorCode: 'failed' })
    );
    expect(
      JSON.stringify(mockCyclingService.recordStravaSyncCompletion.mock.calls)
    ).not.toContain(sensitiveValue);
  });

  it('preserves existing rides through a failed attempt and imports a new ride on retry', async () => {
    const rides: CyclingActivity[] = [];
    const firstStravaActivity: StravaActivity = {
      id: 701,
      type: 'Ride',
      moving_time: 3600,
      elapsed_time: 3700,
      average_watts: 200,
      start_date: '2026-12-19T10:00:00.000Z',
    };
    const retryStravaActivity: StravaActivity = {
      id: 702,
      type: 'Ride',
      moving_time: 3900,
      elapsed_time: 4000,
      average_watts: 210,
      start_date: '2026-12-20T10:00:00.000Z',
    };
    mockCyclingService.getStravaTokens.mockResolvedValue({
      accessToken: 'fixture-access',
      refreshToken: 'fixture-refresh',
      expiresAt: 2_000_000_000,
      athleteId: 101,
    });
    mockCyclingService.getCurrentFTP.mockResolvedValue(null);
    mockStravaService.areTokensExpired.mockReturnValue(false);
    mockStravaService.fetchStravaActivities
      .mockResolvedValueOnce([firstStravaActivity])
      .mockResolvedValueOnce([])
      .mockRejectedValueOnce(new Error('upstream says fixture-secret-value'))
      .mockResolvedValueOnce([retryStravaActivity])
      .mockResolvedValueOnce([]);
    mockStravaService.filterCyclingActivities.mockImplementation(
      (activities: StravaActivity[]) =>
        activities.filter((item) => item.type === 'Ride')
    );
    mockCyclingService.getCyclingActivities.mockImplementation(async () => [
      ...rides,
    ]);
    mockStravaService.processStravaActivity.mockImplementation(
      (stravaActivity: StravaActivity, _ftp: number, userId: string) => ({
        stravaId: stravaActivity.id,
        userId,
        date: stravaActivity.start_date,
        durationMinutes: Math.round(stravaActivity.moving_time / 60),
        avgPower: stravaActivity.average_watts ?? 0,
        normalizedPower: stravaActivity.average_watts ?? 0,
        maxPower: 0,
        avgHeartRate: 0,
        maxHeartRate: 0,
        tss: 60,
        intensityFactor: 0.8,
        type: 'fun' as const,
        source: 'strava' as const,
        createdAt: '2026-12-21T10:00:00.000Z',
      })
    );
    mockCyclingService.createCyclingActivity.mockImplementation(
      async (_userId: string, data: Omit<CyclingActivity, 'id'>) => {
        const saved = { id: `ride-${data.stravaId}`, ...data };
        rides.push(saved);
        return saved;
      }
    );

    const firstResponse = await request(cyclingApp).post('/sync');
    expect(firstResponse.status).toBe(200);
    expect(rides).toHaveLength(1);
    expect(rides[0]?.stravaId).toBe(701);

    const failedResponse = await request(cyclingApp).post('/sync');
    expect(failedResponse.status).toBe(502);
    expect(JSON.stringify(failedResponse.body)).not.toContain(
      'fixture-secret-value'
    );
    expect(rides).toHaveLength(1);
    expect(rides[0]?.stravaId).toBe(701);
    expect(
      mockCyclingService.recordStravaSyncCompletion
    ).toHaveBeenLastCalledWith(
      'default-user',
      expect.objectContaining({ outcome: 'failure', errorCode: 'failed' })
    );

    const retryResponse = await request(cyclingApp).post('/sync');
    expect(retryResponse.status).toBe(200);
    expect(rides.map((ride) => ride.stravaId)).toEqual([701, 702]);
    expect(
      mockCyclingService.recordStravaSyncCompletion
    ).toHaveBeenLastCalledWith(
      'default-user',
      expect.objectContaining({
        outcome: 'success',
        imported: true,
        historyState: 'available',
      })
    );
  });

  it('preserves the successful-import timestamp semantics across a no-op retry', async () => {
    mockCyclingService.getStravaTokens.mockResolvedValue({
      accessToken: 'fixture-access',
      refreshToken: 'fixture-refresh',
      expiresAt: 2_000_000_000,
      athleteId: 101,
    });
    mockCyclingService.getCurrentFTP.mockResolvedValue(null);
    mockStravaService.areTokensExpired.mockReturnValue(false);
    mockStravaService.fetchStravaActivities
      .mockResolvedValueOnce([
        {
          id: 1,
          type: 'Ride',
          moving_time: 3600,
          elapsed_time: 3600,
          start_date: '2026-12-01T10:00:00Z',
          average_watts: 200,
        },
      ])
      .mockResolvedValueOnce([]);
    mockStravaService.filterCyclingActivities.mockReturnValue([
      {
        id: 1,
        type: 'Ride',
        moving_time: 3600,
        elapsed_time: 3600,
        start_date: '2026-12-01T10:00:00Z',
        average_watts: 200,
      },
    ]);
    mockCyclingService.getCyclingActivities.mockResolvedValue([]);
    mockStravaService.processStravaActivity.mockReturnValue({
      stravaId: 1,
      userId: 'default-user',
      date: '2026-12-01T10:00:00Z',
      durationMinutes: 60,
      avgPower: 200,
      normalizedPower: 200,
      maxPower: 0,
      avgHeartRate: 0,
      maxHeartRate: 0,
      tss: 60,
      intensityFactor: 0.8,
      type: 'fun',
      source: 'strava',
      createdAt: '2026-12-01T11:00:00Z',
    });
    mockCyclingService.createCyclingActivity.mockResolvedValue(activity());

    const firstResponse = await request(cyclingApp).post('/sync');
    expect(firstResponse.status).toBe(200);
    expect(
      mockCyclingService.recordStravaSyncCompletion
    ).toHaveBeenLastCalledWith(
      'default-user',
      expect.objectContaining({
        outcome: 'success',
        imported: true,
        historyState: 'available',
      })
    );

    mockCyclingService.getCyclingActivities.mockResolvedValue([activity()]);
    mockStravaService.fetchStravaActivities.mockResolvedValueOnce([]);
    mockStravaService.filterCyclingActivities.mockReturnValue([]);
    const noOpResponse = await request(cyclingApp).post('/sync');

    expect(noOpResponse.status).toBe(200);
    expect(
      mockCyclingService.recordStravaSyncCompletion
    ).toHaveBeenLastCalledWith(
      'default-user',
      expect.objectContaining({
        outcome: 'success',
        imported: false,
        historyState: 'available',
      })
    );
  });

  it('replays legacy Strava activities through import persistence to backfill identity evidence', async () => {
    const storedActivity = activity();
    const stravaActivity: StravaActivity = {
      id: 12345,
      type: 'Ride',
      moving_time: 2700,
      elapsed_time: 2800,
      average_watts: 180,
      weighted_average_watts: 190,
      distance: 32000,
      kilojoules: 840,
      start_date: storedActivity.date,
    };
    const processedActivity = {
      stravaId: 12345,
      sourceRecordId: '12345',
    };
    mockCyclingService.getStravaTokens.mockResolvedValue({
      accessToken: 'test-access-token',
      refreshToken: 'test-refresh-token',
      expiresAt: 2_000_000_000,
      athleteId: 123,
    });
    mockCyclingService.getCurrentFTP.mockResolvedValue({ value: 250 });
    mockCyclingService.getCyclingActivities.mockResolvedValue([storedActivity]);
    mockCyclingService.createCyclingActivity.mockResolvedValue(storedActivity);
    mockStravaService.areTokensExpired.mockReturnValue(false);
    mockStravaService.fetchStravaActivities
      .mockResolvedValueOnce([stravaActivity])
      .mockResolvedValueOnce([]);
    mockStravaService.filterCyclingActivities.mockReturnValue([stravaActivity]);
    mockStravaService.processStravaActivity.mockReturnValue(processedActivity);

    const response = await request(cyclingApp).post('/sync');

    expect(response.status).toBe(200);
    expect(response.body.data).toMatchObject({
      total: 1,
      imported: 0,
      skipped: 1,
    });
    expect(mockCyclingService.createCyclingActivity).toHaveBeenCalledWith(
      'default-user',
      processedActivity
    );
  });

  it.each([
    ['get', '/blocks'],
    ['get', '/block'],
    ['post', '/block'],
    ['put', '/block/example/complete'],
  ] as const)(
    'does not expose retired planning operation %s %s',
    async (method, path) => {
      const response = await request(cyclingApp)[method](path).send({});
      expect(response.status).toBe(404);
    }
  );
});
