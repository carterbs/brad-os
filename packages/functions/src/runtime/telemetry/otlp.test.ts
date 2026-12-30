import { describe, expect, it } from 'vitest';
import { telemetryEventNameSchema } from '../../schemas/telemetry.schema.js';
import {
  TelemetryPayloadError,
  formatTraceParent,
  isAllowedHttpRoute,
  normalizeHttpRoute,
  parseTraceParent,
  parseVettedTraceContext,
  sanitizeTraceState,
} from './contract.js';
import { sanitizeOtlpPayload } from './sanitizer.js';

const traceId = 'a'.repeat(32);
const spanId = 'b'.repeat(16);
const linkedSpanId = 'c'.repeat(16);
const start = '1798498636563000000';
const end = '1798498636564000000';

function stringAttribute(key: string, value: string): Record<string, unknown> {
  return { key, value: { stringValue: value } };
}

function intAttribute(key: string, value: number): Record<string, unknown> {
  return { key, value: { intValue: value } };
}

function tracePayload(
  attributes: Record<string, unknown>[],
  overrides: Record<string, unknown> = {}
): Record<string, unknown> {
  return {
    resourceSpans: [
      {
        resource: {
          attributes: [
            stringAttribute('service.name', 'spoofed-service'),
            stringAttribute('service.version', '1.2.3+4'),
            stringAttribute('deployment.environment.name', 'production'),
          ],
        },
        scopeSpans: [
          {
            scope: { name: 'brad-os-ios', version: '1.0.0' },
            spans: [
              {
                traceId,
                spanId,
                name: 'http.client.request',
                kind: 3,
                startTimeUnixNano: start,
                endTimeUnixNano: end,
                attributes,
                links: [{ traceId, spanId: linkedSpanId }],
                status: { code: 1 },
                ...overrides,
              },
            ],
          },
        ],
      },
    ],
  };
}

function logPayload(body: string, attributes: Record<string, unknown>[]): Record<string, unknown> {
  return {
    resourceLogs: [
      {
        resource: {
          attributes: [stringAttribute('service.name', 'brad-os-ios')],
        },
        scopeLogs: [
          {
            scope: { name: 'brad-os-ios', version: '1.0.0' },
            logRecords: [
              {
                timeUnixNano: start,
                severityText: 'INFO',
                body: { stringValue: body },
                attributes,
                traceId,
                spanId,
              },
            ],
          },
        ],
      },
    ],
  };
}

function metricPayload(
  name: string,
  unit: string,
  attributes: Record<string, unknown>[]
): Record<string, unknown> {
  return {
    resourceMetrics: [
      {
        resource: {
          attributes: [stringAttribute('service.name', 'brad-os-ios')],
        },
        scopeMetrics: [
          {
            scope: { name: 'brad-os-ios', version: '1.0.0' },
            metrics: [
              {
                name,
                unit,
                sum: {
                  aggregationTemporality: 2,
                  isMonotonic: true,
                  dataPoints: [
                    {
                      attributes,
                      startTimeUnixNano: start,
                      timeUnixNano: end,
                      asDouble: 1,
                    },
                  ],
                },
              },
            ],
          },
        ],
      },
    ],
  };
}

describe('OTLP allowlist contract', () => {
  it('preserves correlation while stamping trusted service and API environment', () => {
    const sanitized = sanitizeOtlpPayload(
      'traces',
      tracePayload(
        [
          intAttribute('http.response.status_code', 200),
          stringAttribute('http.request.method', 'GET'),
          stringAttribute('http.route', '/api/prod/workouts/{id}'),
          stringAttribute('brados.outcome', 'success'),
          stringAttribute('brados.source', 'ios'),
        ],
        { traceId, spanId }
      ),
      {
        mode: 'hosted',
        expectedService: 'brad-os-ios',
        apiEnvironment: 'prod',
        defaultDeploymentEnvironment: 'production',
      }
    );
    expect(sanitized.service).toBe('brad-os-ios');
    expect(sanitized.recordCount).toBe(1);
    expect(JSON.stringify(sanitized.payload)).not.toContain('spoofed-service');
    expect(sanitized.payload).toMatchObject({
      resourceSpans: [
        {
          resource: {
            attributes: expect.arrayContaining([
              { key: 'service.name', value: { stringValue: 'brad-os-ios' } },
              { key: 'service.version', value: { stringValue: '1.2.3+4' } },
              { key: 'brados.api.environment', value: { stringValue: 'prod' } },
            ]),
          },
          scopeSpans: [
            {
              spans: [
                {
                  traceId,
                  spanId,
                  links: [{ traceId, spanId: linkedSpanId }],
                },
              ],
            },
          ],
        },
      ],
    });
  });

  it('sanitizes logs and metrics with their original correlation and service tags', () => {
    const logs = sanitizeOtlpPayload(
      'logs',
      logPayload('ios.api.request.completed', [
        stringAttribute('http.route', '/api/prod/health'),
        stringAttribute('brados.outcome', 'success'),
      ]),
      {
        mode: 'hosted',
        expectedService: 'brad-os-ios',
        apiEnvironment: 'prod',
        defaultDeploymentEnvironment: 'production',
      }
    );
    expect(logs.payload).toMatchObject({
      resourceLogs: [
        {
          resource: {
            attributes: expect.arrayContaining([
              { key: 'service.name', value: { stringValue: 'brad-os-ios' } },
            ]),
          },
          scopeLogs: [
            {
              logRecords: [
                {
                  body: { stringValue: 'ios.api.request.completed' },
                  traceId,
                  spanId,
                },
              ],
            },
          ],
        },
      ],
    });

    const metrics = sanitizeOtlpPayload(
      'metrics',
      metricPayload('brad.ios.api.requests', '', [
        stringAttribute('http.route', '/api/prod/health'),
        stringAttribute('brados.outcome', 'success'),
      ]),
      {
        mode: 'hosted',
        expectedService: 'brad-os-ios',
        apiEnvironment: 'prod',
        defaultDeploymentEnvironment: 'production',
      }
    );
    expect(metrics.payload).toMatchObject({
      resourceMetrics: [
        {
          resource: {
            attributes: expect.arrayContaining([
              { key: 'service.name', value: { stringValue: 'brad-os-ios' } },
            ]),
          },
          scopeMetrics: [
            {
              metrics: [
                {
                  name: 'brad.ios.api.requests',
                  sum: { dataPoints: [{ asDouble: 1 }] },
                },
              ],
            },
          ],
        },
      ],
    });
  });

  it.each([
    'brad.ios.ux.launch.usable',
    'brad.ios.ux.today.first_data',
    'brad.ios.ux.today.last_data',
    'brad.ios.ux.today.settled',
  ])('accepts the iOS UX histogram %s', (name) => {
    const resource = { attributes: [stringAttribute('service.name', 'brad-os-ios')] };
    const metric = {
      name,
      unit: 'ms',
      histogram: {
        aggregationTemporality: 1,
        dataPoints: [{
          timeUnixNano: end,
          attributes: [stringAttribute('brados.outcome', 'success')],
          count: '1',
          sum: 135,
          bucketCounts: ['1'],
          explicitBounds: [],
        }],
      },
    };
    const options = { mode: 'hosted', expectedService: 'brad-os-ios' } as const;
    const result = sanitizeOtlpPayload('metrics', {
      resourceMetrics: [{ resource, scopeMetrics: [{ metrics: [metric] }] }],
    }, options);
    expect(result.recordCount).toBe(1);
    expect(result.payload).toMatchObject({
      resourceMetrics: [{ scopeMetrics: [{ metrics: [metric] }] }],
    });
    expect(() => sanitizeOtlpPayload('metrics', metricPayload(name, 'ms', []), options))
      .toThrow('Duration telemetry must be a histogram');
  });

  it.each([
    ['user.email', 'private@example.test', 'attribute_not_allowed'],
    ['health.hrv', '42', 'attribute_not_allowed'],
    ['http.route', '/api/prod/workouts/concrete-id-123', 'attribute_value_invalid'],
    ['brados.outcome', 'exploded', 'attribute_value_invalid'],
    ['brados.source', 'unknown-source', 'attribute_value_invalid'],
  ])('rejects disallowed span attribute %s', (key, value, reason) => {
    expect(() =>
      sanitizeOtlpPayload(
        'traces',
        tracePayload([stringAttribute(key, value)]),
        {
          mode: 'hosted',
          expectedService: 'brad-os-ios',
          apiEnvironment: 'prod',
          defaultDeploymentEnvironment: 'production',
        }
      )
    ).toThrowError(TelemetryPayloadError);
    try {
      sanitizeOtlpPayload(
        'traces',
        tracePayload([stringAttribute(key, value)]),
        {
          mode: 'hosted',
          expectedService: 'brad-os-ios',
          apiEnvironment: 'prod',
          defaultDeploymentEnvironment: 'production',
        }
      );
    } catch (error) {
      expect(error).toMatchObject({ reason });
    }
  });

  it('rejects raw log text and cross-surface spans', () => {
    expect(() =>
      sanitizeOtlpPayload(
        'logs',
        logPayload('Error: private exception details', []),
        {
          mode: 'hosted',
          expectedService: 'brad-os-ios',
          apiEnvironment: 'prod',
          defaultDeploymentEnvironment: 'production',
        }
      )
    ).toThrowError(/allowlisted/);

    expect(() =>
      sanitizeOtlpPayload(
        'traces',
        tracePayload([], { name: 'watch.workout' }),
        {
          mode: 'hosted',
          expectedService: 'brad-os-ios',
          apiEnvironment: 'prod',
          defaultDeploymentEnvironment: 'production',
        }
      )
    ).toThrowError(/allowlisted/);
  });

  it('keeps simulator identifiers local and stamps only the local QA session', () => {
    const payload = tracePayload([stringAttribute('brados.source', 'ios')]);
    const resourceSpans = payload['resourceSpans'] as Array<Record<string, unknown>>;
    const resource = resourceSpans[0]?.['resource'] as Record<string, unknown>;
    resource['attributes'] = [
      stringAttribute('service.name', 'brad-os-ios'),
      stringAttribute('simulator.udid', 'SIM-UDID-1234'),
      stringAttribute('simulator.name', 'iPhone 17 Pro'),
    ];

    expect(() =>
      sanitizeOtlpPayload('traces', payload, {
        mode: 'hosted',
        expectedService: 'brad-os-ios',
        apiEnvironment: 'prod',
        defaultDeploymentEnvironment: 'production',
      })
    ).toThrowError(/not allowed/);

    const local = sanitizeOtlpPayload('traces', payload, {
      mode: 'local',
      defaultDeploymentEnvironment: 'development',
      qaSessionId: 'synthetic-session-1',
    });
    const serialized = JSON.stringify(local.payload);
    expect(serialized).toContain('simulator.udid');
    expect(serialized).toContain('brad.qa.session_id');
    expect(serialized).toContain('synthetic-session-1');
  });

  it('bounds batch size and rejects malformed OTLP', () => {
    const spans = Array.from({ length: 201 }, () => ({
      traceId,
      spanId,
      name: 'http.client.request',
      startTimeUnixNano: start,
      endTimeUnixNano: end,
    }));
    expect(() =>
      sanitizeOtlpPayload(
        'traces',
        {
          resourceSpans: [
            {
              resource: { attributes: [stringAttribute('service.name', 'brad-os-ios')] },
              scopeSpans: [{ spans }],
            },
          ],
        },
        {
          mode: 'hosted',
          expectedService: 'brad-os-ios',
          apiEnvironment: 'dev',
          defaultDeploymentEnvironment: 'production',
        }
      )
    ).toThrowError(/schema/);
  });
});

describe('W3C propagation and route normalization', () => {
  it('parses valid traceparent and rejects zero or malformed identifiers', () => {
    expect(parseTraceParent(`00-${traceId}-${spanId}-01`)).toMatchObject({
      traceId,
      spanId,
      traceFlags: '01',
    });
    expect(parseTraceParent(`00-${'0'.repeat(32)}-${spanId}-01`)).toBeUndefined();
    expect(parseTraceParent(`ff-${traceId}-${spanId}-01`)).toBeUndefined();
    expect(parseTraceParent('00-short-01')).toBeUndefined();
    expect(formatTraceParent({ traceId, spanId, traceFlags: '01', traceState: undefined })).toBe(
      `00-${traceId}-${spanId}-01`
    );
  });

  it('keeps only vetted tracestate vendors and strips baggage-like input', () => {
    expect(sanitizeTraceState('vendor=value, brados=trace1,baggage=secret')).toBe('brados=trace1');
    expect(sanitizeTraceState('other=value')).toBeUndefined();
    const parsed = parseVettedTraceContext(
      `00-${traceId}-${spanId}-01`,
      'vendor=value, brados=trace1'
    );
    expect(parsed).toMatchObject({
      traceId,
      spanId,
      traceState: 'brados=trace1',
    });
  });

  it('normalizes concrete IDs and queries out of HTTP routes', () => {
    expect(normalizeHttpRoute('/api/dev/workouts/abc-123?secret=yes')).toBe(
      '/api/dev/workouts/{id}'
    );
    expect(normalizeHttpRoute('/api/prod/meals/meal-123')).toBe('/api/prod/meals/{id}');
    expect(isAllowedHttpRoute('/api/prod/workouts/abc-123')).toBe(false);
    expect(isAllowedHttpRoute('/api/dev/health')).toBe(true);
    expect(isAllowedHttpRoute('/api/dev/vacations')).toBe(true);
    expect(isAllowedHttpRoute('/api/prod/vacations/preview')).toBe(true);
    expect(normalizeHttpRoute('/api/dev/vacations/preview?date=2027-01-16')).toBe(
      '/api/dev/vacations/preview'
    );
    expect(isAllowedHttpRoute('/healthz')).toBe(true);
  });

  it('exposes a finite enum of typed event names for clients and intake', () => {
    expect(telemetryEventNameSchema.safeParse('api.request.completed').success).toBe(true);
    expect(telemetryEventNameSchema.safeParse('raw private text').success).toBe(false);
  });
});
