/**
 * Integration Tests for Calendar API
 *
 * These tests run against the standalone API backed by the Firestore emulator.
 * Run with: npm run test:integration:emulator
 */

import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { type ApiResponse } from '../utils/index.js';
import { HEALTH_URL, integrationApiUrl } from './api-config.js';

const CALENDAR_URL = integrationApiUrl('calendar');
const CYCLING_URL = integrationApiUrl('cycling');
const FIRESTORE_HOST =
  process.env['FIRESTORE_EMULATOR_HOST'] ??
  process.env['BRAD_IT_FIRESTORE_HOST'] ??
  '127.0.0.1:8080';
const FIRESTORE_PROJECT_CANDIDATES = [
  process.env['GOOGLE_CLOUD_PROJECT'],
  process.env['BRAD_IT_EMULATOR_PROJECT'],
  'brad-os',
  'demo-brad-os',
].filter((project, index, projects): project is string =>
  project !== undefined && projects.indexOf(project) === index
);
const createdRideIds: string[] = [];

interface CalendarDay {
  date: string;
  activities: Array<{
    id: string;
    type: 'workout' | 'stretch' | 'meditation' | 'cycling';
    date: string;
    completedAt: string | null;
    summary: Record<string, unknown>;
  }>;
  summary: {
    totalActivities: number;
    completedActivities: number;
    hasWorkout: boolean;
    hasStretch: boolean;
    hasMeditation: boolean;
    hasCycling: boolean;
  };
}

interface CalendarDataResponse {
  startDate: string;
  endDate: string;
  days: Record<string, CalendarDay>;
}

interface CyclingRide {
  id: string;
  stravaId: number;
  date: string;
  durationMinutes: number;
  distanceMeters?: number;
  avgPower: number;
  avgHeartRate: number;
  tss: number;
}

interface StreamFixture {
  watts?: number[];
  heartrate?: number[];
  time: number[];
}

interface CyclingStreams {
  watts?: number[];
  heartrate?: number[];
  time?: number[];
}

interface CyclingSummary {
  durationMinutes: number;
  distanceMeters?: number;
  avgPower?: number;
  avgHeartRate?: number;
  tss?: number;
}

interface ApiError {
  success: boolean;
  error: {
    code: string;
    message: string;
  };
}

async function checkApiRunning(): Promise<boolean> {
  try {
    const response = await fetch(HEALTH_URL);
    return response.ok;
  } catch {
    return false;
  }
}

function monthPrefix(year: number, month: number): string {
  return `${year}-${String(month).padStart(2, '0')}`;
}

async function createSyntheticRide(
  stravaId: number,
  date: string,
  overrides: Partial<Record<string, unknown>> = {}
): Promise<CyclingRide> {
  const response = await fetch(`${CYCLING_URL}/activities`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'x-user-id': 'default-user',
    },
    body: JSON.stringify({
      stravaId,
      date,
      durationMinutes: 52,
      avgPower: 0,
      normalizedPower: 0,
      maxPower: 0,
      avgHeartRate: 0,
      maxHeartRate: 0,
      tss: 0,
      intensityFactor: 0,
      type: 'unknown',
      source: 'strava',
      createdAt: date,
      ...overrides,
    }),
  });
  expect(response.status).toBe(201);

  const result = (await response.json()) as ApiResponse<CyclingRide>;
  expect(result.success).toBe(true);
  createdRideIds.push(result.data.id);
  return result.data;
}

async function seedSyntheticStreams(
  ride: CyclingRide,
  streams: StreamFixture
): Promise<void> {
  const projectAttempts: string[] = [];
  const fields: Record<string, unknown> = {
    activityId: { stringValue: ride.id },
    stravaActivityId: { integerValue: String(ride.stravaId) },
    sampleCount: { integerValue: String(streams.time.length) },
    time: {
      arrayValue: { values: streams.time.map((value) => ({ doubleValue: value })) },
    },
    createdAt: { stringValue: new Date().toISOString() },
  };

  if (streams.watts !== undefined) {
    fields['watts'] = {
      arrayValue: { values: streams.watts.map((value) => ({ doubleValue: value })) },
    };
  }
  if (streams.heartrate !== undefined) {
    fields['heartrate'] = {
      arrayValue: { values: streams.heartrate.map((value) => ({ doubleValue: value })) },
    };
  }

  for (const project of FIRESTORE_PROJECT_CANDIDATES) {
    const firestoreRestUrl =
      `http://${FIRESTORE_HOST}/v1/projects/${project}/databases/(default)/documents`;
    const documentUrl =
      `${firestoreRestUrl}/dev_users/default-user/cyclingActivities/${ride.id}/streams/data`;
    const response = await fetch(documentUrl, {
      method: 'PATCH',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ fields }),
    });
    expect(response.status).toBe(200);

    const persistedResponse = await fetch(documentUrl);
    expect(persistedResponse.status).toBe(200);
    const persisted = (await persistedResponse.json()) as {
      fields?: Record<string, unknown>;
    };
    expect(persisted.fields).toEqual(
      expect.objectContaining({
        activityId: { stringValue: ride.id },
        sampleCount: { integerValue: String(streams.time.length) },
        createdAt: { stringValue: expect.any(String) },
      })
    );

    const streamsResponse = await fetch(
      `${CYCLING_URL}/activities/${ride.id}/streams`,
      { headers: { 'x-user-id': 'default-user' } }
    );
    if (streamsResponse.status === 200) {
      return;
    }
    projectAttempts.push(
      `${project}: ${streamsResponse.status} ${await streamsResponse.text()}`
    );
    expect(streamsResponse.status).toBe(404);

    const cleanupResponse = await fetch(documentUrl, { method: 'DELETE' });
    expect([200, 404]).toContain(cleanupResponse.status);
  }

  throw new Error(
    `Could not seed cycling streams in the API's Firestore project for ride ${ride.id}: ${projectAttempts.join('; ')}`
  );
}

describe('Calendar API (Integration)', () => {
  beforeAll(async () => {
    const isRunning = await checkApiRunning();
    if (!isRunning) {
      throw new Error(
        'Standalone integration API is not running.\n' +
          'Run the suite with: npm run test:integration:emulator'
      );
    }
  });

  afterAll(async () => {
    await Promise.all(
      createdRideIds.map((id) =>
        fetch(`${CYCLING_URL}/activities/${id}`, {
          method: 'DELETE',
          headers: { 'x-user-id': 'default-user' },
        })
      )
    );
  });

  it('keeps historical rides visible with missing telemetry and optional distance', async () => {
    const noTelemetryRide = await createSyntheticRide(
      810_203_501,
      '2025-06-15T12:00:00Z',
      { durationMinutes: 93, distanceMeters: 42_195.8 }
    );
    const missingPowerRide = await createSyntheticRide(
      810_203_502,
      '2025-06-16T12:00:00Z',
      { avgHeartRate: 148, maxHeartRate: 166, durationMinutes: 47 }
    );
    const missingHeartRateRide = await createSyntheticRide(
      810_203_503,
      '2025-06-17T12:00:00Z',
      {
        avgPower: 198,
        normalizedPower: 211,
        maxPower: 402,
        tss: 74,
        intensityFactor: 0.84,
        durationMinutes: 61,
      }
    );
    const measuredRide = await createSyntheticRide(
      810_203_504,
      '2025-06-18T12:00:00Z',
      {
        avgPower: 210,
        normalizedPower: 225,
        maxPower: 430,
        avgHeartRate: 152,
        maxHeartRate: 178,
        tss: 88,
        intensityFactor: 0.86,
        durationMinutes: 75,
        distanceMeters: 36_500,
      }
    );
    const olderRide = await createSyntheticRide(810_203_505, '2025-06-19T12:00:00Z');

    await seedSyntheticStreams(missingPowerRide, {
      heartrate: [145, 148, 151],
      time: [0, 30, 60],
    });
    await seedSyntheticStreams(missingHeartRateRide, {
      watts: [185, 198, 211],
      time: [0, 30, 60],
    });
    await seedSyntheticStreams(measuredRide, {
      watts: [195, 210, 225],
      heartrate: [148, 152, 156],
      time: [0, 30, 60],
    });

    const detailResponse = await fetch(
      `${CYCLING_URL}/activities/${noTelemetryRide.id}`,
      { headers: { 'x-user-id': 'default-user' } }
    );
    expect(detailResponse.status).toBe(200);
    const detailResult = (await detailResponse.json()) as ApiResponse<CyclingRide>;
    expect(detailResult.data.durationMinutes).toBe(93);
    expect(detailResult.data.distanceMeters).toBe(42_195.8);

    const noStreamsResponse = await fetch(
      `${CYCLING_URL}/activities/${noTelemetryRide.id}/streams`,
      { headers: { 'x-user-id': 'default-user' } }
    );
    expect(noStreamsResponse.status).toBe(404);

    const missingPowerStreamsResponse = await fetch(
      `${CYCLING_URL}/activities/${missingPowerRide.id}/streams`,
      { headers: { 'x-user-id': 'default-user' } }
    );
    expect(missingPowerStreamsResponse.status).toBe(200);
    const missingPowerStreams =
      (await missingPowerStreamsResponse.json()) as ApiResponse<CyclingStreams>;
    expect(missingPowerStreams.data.heartrate).toEqual([145, 148, 151]);
    expect(missingPowerStreams.data).not.toHaveProperty('watts');

    const missingHeartRateStreamsResponse = await fetch(
      `${CYCLING_URL}/activities/${missingHeartRateRide.id}/streams`,
      { headers: { 'x-user-id': 'default-user' } }
    );
    expect(missingHeartRateStreamsResponse.status).toBe(200);
    const missingHeartRateStreams =
      (await missingHeartRateStreamsResponse.json()) as ApiResponse<CyclingStreams>;
    expect(missingHeartRateStreams.data.watts).toEqual([185, 198, 211]);
    expect(missingHeartRateStreams.data).not.toHaveProperty('heartrate');

    const measuredStreamsResponse = await fetch(
      `${CYCLING_URL}/activities/${measuredRide.id}/streams`,
      { headers: { 'x-user-id': 'default-user' } }
    );
    expect(measuredStreamsResponse.status).toBe(200);
    const measuredStreams =
      (await measuredStreamsResponse.json()) as ApiResponse<CyclingStreams>;
    expect(measuredStreams.data.watts).toEqual([195, 210, 225]);
    expect(measuredStreams.data.heartrate).toEqual([148, 152, 156]);

    const olderDetailResponse = await fetch(
      `${CYCLING_URL}/activities/${olderRide.id}`,
      { headers: { 'x-user-id': 'default-user' } }
    );
    expect(olderDetailResponse.status).toBe(200);
    const olderDetail = (await olderDetailResponse.json()) as ApiResponse<CyclingRide>;
    expect(olderDetail.data.durationMinutes).toBe(52);
    expect(olderDetail.data).not.toHaveProperty('distanceMeters');

    const calendarResponse = await fetch(`${CALENDAR_URL}/2025/6`);
    expect(calendarResponse.status).toBe(200);
    const calendar = (await calendarResponse.json()) as ApiResponse<CalendarDataResponse>;
    expect(calendar.success).toBe(true);

    const summaryFor = (ride: CyclingRide): CyclingSummary => {
      const activity = calendar.data.days[ride.date.slice(0, 10)]?.activities.find(
        (candidate) => candidate.id === `cycling-${ride.id}`
      );
      expect(activity).toBeDefined();
      return activity?.summary as CyclingSummary;
    };

    const noTelemetrySummary = summaryFor(noTelemetryRide);
    expect(noTelemetrySummary.durationMinutes).toBe(93);
    expect(noTelemetrySummary.distanceMeters).toBe(42_195.8);
    expect(noTelemetrySummary).not.toHaveProperty('avgPower');
    expect(noTelemetrySummary).not.toHaveProperty('avgHeartRate');
    expect(noTelemetrySummary).not.toHaveProperty('tss');

    const missingPowerSummary = summaryFor(missingPowerRide);
    expect(missingPowerSummary.avgHeartRate).toBe(148);
    expect(missingPowerSummary).not.toHaveProperty('avgPower');
    expect(missingPowerSummary).not.toHaveProperty('tss');

    const missingHeartRateSummary = summaryFor(missingHeartRateRide);
    expect(missingHeartRateSummary.avgPower).toBe(198);
    expect(missingHeartRateSummary.tss).toBe(74);
    expect(missingHeartRateSummary).not.toHaveProperty('avgHeartRate');

    const measuredSummary = summaryFor(measuredRide);
    expect(measuredSummary.avgPower).toBe(210);
    expect(measuredSummary.avgHeartRate).toBe(152);
    expect(measuredSummary.tss).toBe(88);
  });

  it('should get calendar data for current month', async () => {
    const now = new Date();
    const year = now.getFullYear();
    const month = now.getMonth() + 1;

    const response = await fetch(`${CALENDAR_URL}/${year}/${month}`);
    expect(response.status).toBe(200);

    const result = (await response.json()) as ApiResponse<CalendarDataResponse>;
    expect(result.success).toBe(true);
    expect(result.data.startDate).toBe(`${monthPrefix(year, month)}-01`);
    expect(result.data.endDate.startsWith(monthPrefix(year, month))).toBe(true);
    expect(result.data.days).toBeDefined();
    expect(Array.isArray(result.data.days)).toBe(false);
  });

  it('should get calendar data with timezone offset', async () => {
    const now = new Date();
    const year = now.getFullYear();
    const month = now.getMonth() + 1;
    const tzOffset = now.getTimezoneOffset();

    const response = await fetch(
      `${CALENDAR_URL}/${year}/${month}?tz=${tzOffset}`
    );
    expect(response.status).toBe(200);

    const result = (await response.json()) as ApiResponse<CalendarDataResponse>;
    expect(result.success).toBe(true);
    expect(result.data.startDate).toBe(`${monthPrefix(year, month)}-01`);
    expect(result.data.endDate.startsWith(monthPrefix(year, month))).toBe(true);
  });

  it('should include all activity types in calendar data', async () => {
    const now = new Date();
    const year = now.getFullYear();
    const month = now.getMonth() + 1;

    const response = await fetch(`${CALENDAR_URL}/${year}/${month}`);
    expect(response.status).toBe(200);

    const result = (await response.json()) as ApiResponse<CalendarDataResponse>;
    expect(result.success).toBe(true);

    // Check that days have the expected structure
    for (const day of Object.values(result.data.days)) {
      expect(day.date).toBeDefined();
      expect(Array.isArray(day.activities)).toBe(true);
      expect(day.summary.totalActivities).toBe(day.activities.length);
      for (const activity of day.activities) {
        expect(activity.id).toBeDefined();
        expect(activity.date).toBe(day.date);
        expect(['workout', 'stretch', 'meditation', 'cycling']).toContain(
          activity.type
        );
      }
    }
  });

  it('should return empty days for future month', async () => {
    const now = new Date();
    const futureYear = now.getFullYear() + 1;
    const month = 6; // June of next year

    const response = await fetch(`${CALENDAR_URL}/${futureYear}/${month}`);
    expect(response.status).toBe(200);

    const result = (await response.json()) as ApiResponse<CalendarDataResponse>;
    expect(result.success).toBe(true);
    expect(result.data.startDate).toBe(`${monthPrefix(futureYear, month)}-01`);
    expect(result.data.endDate.startsWith(monthPrefix(futureYear, month))).toBe(
      true
    );

    // Future months should have no activities
    for (const day of Object.values(result.data.days)) {
      expect(day.activities).toHaveLength(0);
    }
  });

  it('should get calendar data for January', async () => {
    const year = new Date().getFullYear();

    const response = await fetch(`${CALENDAR_URL}/${year}/1`);
    expect(response.status).toBe(200);

    const result = (await response.json()) as ApiResponse<CalendarDataResponse>;
    expect(result.success).toBe(true);
    expect(result.data.startDate).toBe(`${year}-01-01`);
  });

  it('should get calendar data for December', async () => {
    const year = new Date().getFullYear();

    const response = await fetch(`${CALENDAR_URL}/${year}/12`);
    expect(response.status).toBe(200);

    const result = (await response.json()) as ApiResponse<CalendarDataResponse>;
    expect(result.success).toBe(true);
    expect(result.data.startDate).toBe(`${year}-12-01`);
  });

  it('should validate year parameter - invalid year', async () => {
    const response = await fetch(`${CALENDAR_URL}/invalid/6`);
    expect(response.status).toBe(400);

    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });

  it('should validate month parameter - month 0', async () => {
    const year = new Date().getFullYear();

    const response = await fetch(`${CALENDAR_URL}/${year}/0`);
    expect(response.status).toBe(400);

    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });

  it('should validate month parameter - month 13', async () => {
    const year = new Date().getFullYear();

    const response = await fetch(`${CALENDAR_URL}/${year}/13`);
    expect(response.status).toBe(400);

    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });

  it('should validate month parameter - negative month', async () => {
    const year = new Date().getFullYear();

    const response = await fetch(`${CALENDAR_URL}/${year}/-1`);
    expect(response.status).toBe(400);

    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });

  it('should validate timezone offset - too negative', async () => {
    const year = new Date().getFullYear();
    const month = new Date().getMonth() + 1;

    const response = await fetch(`${CALENDAR_URL}/${year}/${month}?tz=-1000`);
    expect(response.status).toBe(400);

    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });

  it('should validate timezone offset - too positive', async () => {
    const year = new Date().getFullYear();
    const month = new Date().getMonth() + 1;

    const response = await fetch(`${CALENDAR_URL}/${year}/${month}?tz=1000`);
    expect(response.status).toBe(400);

    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });

  it('should accept valid timezone offsets', async () => {
    const year = new Date().getFullYear();
    const month = new Date().getMonth() + 1;

    // Test common timezone offsets
    const offsets = [
      -720, // UTC-12
      -480, // UTC-8 (Pacific)
      -300, // UTC-5 (Eastern)
      0, // UTC
      60, // UTC+1
      330, // UTC+5:30 (India)
      540, // UTC+9 (Japan)
      840, // UTC+14
    ];

    for (const offset of offsets) {
      const response = await fetch(
        `${CALENDAR_URL}/${year}/${month}?tz=${offset}`
      );
      expect(response.status).toBe(200);

      const result =
        (await response.json()) as ApiResponse<CalendarDataResponse>;
      expect(result.success).toBe(true);
    }
  });
});
