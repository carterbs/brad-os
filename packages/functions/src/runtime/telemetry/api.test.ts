import '../../__tests__/supertest-loopback.setup.js';
import express from 'express';
import request from 'supertest';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const verifyToken = vi.hoisted(() => vi.fn());
const mealRepository = vi.hoisted(() => ({ findAll: vi.fn() }));
const mealPlanSessionRepository = vi.hoisted(() => ({ findLatest: vi.fn() }));

vi.mock('firebase-admin/app-check', () => ({
  getAppCheck: () => ({ verifyToken }),
}));

vi.mock('../../firebase.js', async (importOriginal) => {
  const actual = await importOriginal<typeof import('../../firebase.js')>();
  return { ...actual, getFirestoreDb: vi.fn() };
});

vi.mock('../../repositories/meal.repository.js', () => ({
  MealRepository: vi.fn(() => mealRepository),
}));

vi.mock('../../repositories/mealplan-session.repository.js', () => ({
  MealPlanSessionRepository: vi.fn(() => mealPlanSessionRepository),
}));

import { createMeal, createMealPlanSession } from '../../__tests__/utils/index.js';
import { createCloudRunApp } from '../../cloud-run-app.js';
import { loadTelemetryConfig } from './config.js';
import { initializeTelemetry, shutdownTelemetry } from './runtime.js';

const traceId = '1'.repeat(32);
const spanId = '2'.repeat(16);
const parentSpanId = '3'.repeat(16);

function enabledConfig(overrides: Partial<ReturnType<typeof loadTelemetryConfig>['config']> = {}) {
  return {
    ...loadTelemetryConfig({
      NODE_ENV: 'development',
      BRAD_TELEMETRY_ENABLED: 'true',
      BRAD_TELEMETRY_COLLECTOR_URL: 'http://127.0.0.1:4318',
      BRAD_TELEMETRY_COLLECTOR_AUTH: 'none',
      BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT: 'production',
      BRAD_TELEMETRY_SERVICE_VERSION: 'revision-test-1',
      BRAD_TELEMETRY_IOS_APP_ID: 'synthetic-ios-app',
    }).config,
    ...overrides,
  };
}

interface CapturedRequest {
  url: string;
  body: unknown;
  headers: Record<string, string>;
}

function captureCollector(
  responses: Array<{ ok: boolean; status: number }> = []
): { requests: CapturedRequest[]; fetchImpl: typeof fetch } {
  const requests: CapturedRequest[] = [];
  let index = 0;
  const fetchImpl = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
    const body = typeof init?.body === 'string'
      ? JSON.parse(init.body) as unknown
      : init?.body instanceof Uint8Array
        ? JSON.parse(new TextDecoder().decode(init.body)) as unknown
        : init?.body;
    requests.push({
      url,
      body,
      headers: (init?.headers ?? {}) as Record<string, string>,
    });
    const response = responses[index] ?? { ok: true, status: 200 };
    index += 1;
    return new Response(null, { status: response.status });
  }) as unknown as typeof fetch;
  return { requests, fetchImpl };
}

function tracePayload(service = 'spoofed-service'): Record<string, unknown> {
  return {
    resourceSpans: [
      {
        resource: {
          attributes: [
            { key: 'service.name', value: { stringValue: service } },
            { key: 'service.version', value: { stringValue: '1.2.3+4' } },
          ],
        },
        scopeSpans: [
          {
            scope: { name: 'client', version: '1.0.0' },
            spans: [
              {
                traceId,
                spanId,
                name: 'http.client.request',
                kind: 3,
                startTimeUnixNano: '1798498636563000000',
                endTimeUnixNano: '1798498636564000000',
                attributes: [
                  { key: 'http.request.method', value: { stringValue: 'GET' } },
                  { key: 'http.route', value: { stringValue: '/api/prod/health' } },
                  { key: 'brados.outcome', value: { stringValue: 'success' } },
                  { key: 'brados.source', value: { stringValue: 'ios' } },
                ],
                status: { code: 1 },
              },
            ],
          },
        ],
      },
    ],
  };
}

describe('first-party telemetry intake and API instrumentation', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    vi.unstubAllEnvs();
    verifyToken.mockResolvedValue({ appId: 'synthetic-ios-app' });
    mealRepository.findAll.mockResolvedValue([
      createMeal({ id: 'synthetic-meal', name: 'Synthetic lentil soup' }),
    ]);
    mealPlanSessionRepository.findLatest.mockResolvedValue(
      createMealPlanSession({ id: 'synthetic-session' })
    );
  });

  afterEach(async () => {
    await shutdownTelemetry(0);
    vi.unstubAllEnvs();
  });

  it('authenticates before decoding and forwards only allowlisted intake data', async () => {
    const { requests, fetchImpl } = captureCollector();
    const config = enabledConfig({
      collectorUrl: 'https://collector.example.test',
      collectorAuth: 'google_id_token',
      collectorAudience: 'https://collector.example.test',
      iosAppId: 'synthetic-ios-app',
    });
    initializeTelemetry(config, {
      fetchImpl,
      getHeaders: async () => ({ Authorization: 'Bearer synthetic-id-token' }),
    });
    const app = createCloudRunApp();

    const unauthorized = await request(app)
      .post('/api/prod/telemetry/ios/v1/traces')
      .set('content-type', 'application/json')
      .send('{not-json');
    expect(unauthorized.status).toBe(401);
    expect(unauthorized.body).toMatchObject({
      success: false,
      error: { code: 'APP_CHECK_MISSING' },
    });
    expect(verifyToken).not.toHaveBeenCalled();

    verifyToken.mockResolvedValueOnce({ appId: 'different-app' });
    const wrongApp = await request(app)
      .post('/api/prod/telemetry/ios/v1/traces')
      .set('x-firebase-appcheck', 'synthetic-token')
      .send(tracePayload());
    expect(wrongApp.status).toBe(403);
    expect(wrongApp.body).toMatchObject({
      success: false,
      error: { code: 'APP_IDENTITY_MISMATCH' },
    });

    verifyToken.mockResolvedValueOnce({ appId: 'synthetic-ios-app' });
    const disallowed = await request(app)
      .post('/api/prod/telemetry/ios/v1/traces')
      .set('x-firebase-appcheck', 'synthetic-token')
      .send({
        ...tracePayload(),
        resourceSpans: [
          {
            resource: {
              attributes: [
                { key: 'service.name', value: { stringValue: 'brad-os-ios' } },
                { key: 'user.email', value: { stringValue: 'private@example.test' } },
              ],
            },
            scopeSpans: [],
          },
        ],
      });
    expect(disallowed.status).toBe(400);
    expect(disallowed.body).toMatchObject({
      success: false,
      error: { code: 'TELEMETRY_PAYLOAD_INVALID' },
    });

    verifyToken.mockResolvedValueOnce({ appId: 'synthetic-ios-app' });
    const accepted = await request(app)
      .post('/api/prod/telemetry/ios/v1/traces')
      .set('x-firebase-appcheck', 'synthetic-token')
      .send(tracePayload());
    expect(accepted.status).toBe(200);
    await shutdownTelemetry(500);

    const clientTraces = requests.filter(({ url, body }) =>
      url.endsWith('/v1/traces') && JSON.stringify(body).includes('brad-os-ios'));
    expect(clientTraces).toHaveLength(1);
    expect(clientTraces[0]?.url).toBe('https://collector.example.test/v1/traces');
    expect(clientTraces[0]?.headers).toMatchObject({
      Authorization: 'Bearer synthetic-id-token',
    });
    const forwarded = JSON.stringify(clientTraces[0]?.body);
    expect(forwarded).not.toContain('spoofed-service');
    expect(forwarded).not.toContain('private@example.test');
    expect(forwarded).toContain('brad-os-ios');
    expect(forwarded).toContain('brados.api.environment');
    expect(forwarded).toContain('"prod"');
    expect(forwarded).toContain(traceId);
    const apiLogs = JSON.stringify(requests.filter(({ url }) => url.endsWith('/v1/logs')));
    expect(apiLogs).toContain('/api/prod/telemetry/ios/v1/traces');
    expect(apiLogs).toContain('APP_CHECK_MISSING');
    expect(apiLogs).toContain('APP_IDENTITY_MISMATCH');
    expect(apiLogs).not.toContain('private@example.test');
  });

  it('rejects oversized intake bodies with a bounded response', async () => {
    const config = enabledConfig({
      collectorUrl: 'https://collector.example.test',
      collectorAuth: 'google_id_token',
      collectorAudience: 'https://collector.example.test',
    });
    initializeTelemetry(config, {
      fetchImpl: captureCollector().fetchImpl,
    });
    const app = createCloudRunApp();
    const oversized = await request(app)
      .post('/api/prod/telemetry/cli/v1/traces')
      .set('x-firebase-appcheck', 'synthetic-token')
      .set('content-type', 'application/json')
      .send(JSON.stringify({ padding: 'x'.repeat(300 * 1024) }));
    expect(oversized.status).toBe(413);
    expect(oversized.body).toMatchObject({
      success: false,
      error: { code: 'TELEMETRY_PAYLOAD_TOO_LARGE' },
    });
  });

  it('keeps normal API output stable while emitting correlated trace, log and metric data', async () => {
    const { requests, fetchImpl } = captureCollector();
    initializeTelemetry(enabledConfig(), { fetchImpl });
    const app = createCloudRunApp();

    const health = await request(app).get('/healthz');
    expect(health.status).toBe(200);

    const response = await request(app)
      .get('/api/dev/meals')
      .set('x-firebase-appcheck', 'synthetic-token')
      .set('x-request-id', 'synthetic-request-id')
      .set('traceparent', `00-${traceId}-${parentSpanId}-01`)
      .set('tracestate', 'vendor=ignored, brados=trace1');
    expect(response.status).toBe(200);
    expect(response.body.data[0].name).toBe('Synthetic lentil soup');
    expect(response.headers['x-request-id']).toBe('synthetic-request-id');

    await shutdownTelemetry(500);
    const signals = new Map<string, unknown[]>();
    for (const captured of requests) {
      const path = new URL(captured.url).pathname;
      const entries = signals.get(path) ?? [];
      entries.push(captured.body);
      signals.set(path, entries);
    }
    const serializedTraces = JSON.stringify(signals.get('/v1/traces'));
    const serializedLogs = JSON.stringify(signals.get('/v1/logs'));
    const serializedMetrics = JSON.stringify(signals.get('/v1/metrics'));

    expect(serializedTraces).toContain(traceId);
    expect(serializedTraces).toContain('/api/dev/meals');
    expect(serializedTraces).not.toContain('/api/dev/meals/');
    expect(serializedTraces).not.toContain('synthetic-request-id');
    expect(serializedTraces).toContain('brad-os-api');
    expect(serializedTraces).toContain('"dev"');
    expect(serializedTraces).toContain('/healthz');
    expect(serializedTraces).not.toContain('Synthetic lentil soup');
    expect(serializedLogs).toContain('api.request.completed');
    expect(serializedLogs).toContain('brados.api.duration_ms');
    expect(serializedLogs).toContain(traceId);
    expect(serializedLogs).not.toContain('synthetic-request-id');
    expect(serializedLogs).not.toContain('Synthetic lentil soup');
    expect(serializedMetrics).toContain('brad.api.requests');
    expect(serializedMetrics).toContain('brad.api.request.duration');
  });

  it('exports validation reasons from the API without the rejected input', async () => {
    const { requests, fetchImpl } = captureCollector();
    initializeTelemetry(enabledConfig(), { fetchImpl });
    const app = createCloudRunApp();
    const route = '/api/prod/health-sync/history/v1/batches';
    const privateValue = 'synthetic-private-health-value';
    const response = await request(app)
      .post(route)
      .set('x-firebase-appcheck', 'synthetic-token')
      .set('traceparent', `00-${traceId}-${parentSpanId}-01`)
      .send({
        schemaVersion: 1,
        generation: 1,
        requestId: 'synthetic-batch-id',
        sequence: 1,
        reportingTimeZone: 'UTC',
        writes: {
          dailyMovement: [{
            date: '2026-12-28',
            reportingTimeZone: 'UTC',
            steps: 100,
            walkingMinutes: privateValue,
            coverage: 'partial',
            reducerVersion: 'health-history-v1',
            computedAt: '2026-12-29T01:06:00Z',
          }],
        },
        [privateValue]: privateValue,
      });
    expect(response.status).toBe(400);
    expect(response.body.error.code).toBe('VALIDATION_ERROR');
    await request(app).get(`/${privateValue}`).expect(404);
    await shutdownTelemetry(500);

    const logs = JSON.stringify(requests.filter(({ url }) => url.endsWith('/v1/logs')));
    expect(logs).toContain(traceId);
    expect(logs).toContain(route);
    expect(logs).toContain('brados.api.error_code');
    expect(logs).toContain('VALIDATION_ERROR');
    expect(logs).toContain('NOT_FOUND');
    expect(logs).toContain('brados.api.validation_fields');
    expect(logs).toContain('walkingMinutes');
    expect(logs).toContain('invalid_type');
    expect(logs).toContain('WARN');
    expect(JSON.stringify(requests)).not.toContain(privateValue);
    expect(JSON.stringify(requests)).not.toContain('synthetic-batch-id');
  });

  it('serves normal API responses even when the collector is unavailable', async () => {
    const failFetch = vi.fn<typeof fetch>().mockRejectedValue(new Error('offline collector'));
    initializeTelemetry(enabledConfig(), { fetchImpl: failFetch });
    const app = createCloudRunApp();

    const response = await request(app)
      .get('/api/dev/meals')
      .set('x-firebase-appcheck', 'synthetic-token');
    expect(response.status).toBe(200);
    expect(response.body.data[0].name).toBe('Synthetic lentil soup');
    await shutdownTelemetry(100);
    expect(failFetch).toHaveBeenCalled();
  });

  it('traces internal task requests with normalized routes and incoming trace context', async () => {
    const { requests, fetchImpl } = captureCollector();
    initializeTelemetry(enabledConfig(), { fetchImpl });
    const taskApp = express();
    taskApp.post('/:environment/strava-activity', (_req, res) => {
      res.json({ success: true, data: { status: 'completed' } });
    });
    const app = createCloudRunApp({ internalTaskApp: taskApp });

    const response = await request(app)
      .post('/internal/tasks/prod/strava-activity')
      .set('content-type', 'application/json')
      .set('traceparent', `00-${traceId}-${parentSpanId}-01`)
      .send({ eventId: 'strava-prod-synthetic' });
    expect(response.status).toBe(200);
    await shutdownTelemetry(500);

    const serialized = JSON.stringify(requests.map((entry) => entry.body));
    expect(serialized).toContain('internal.task');
    expect(serialized).toContain('/internal/tasks/{environment}/strava-activity');
    expect(serialized).toContain(traceId);
    expect(serialized).not.toContain('strava-prod-synthetic');
  });
});
