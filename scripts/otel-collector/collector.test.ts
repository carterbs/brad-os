import { createServer, type Server } from 'node:http';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { createCollectorServer } from './collector.js';

const traceId = 'a'.repeat(32);
const spanId = 'b'.repeat(16);
const start = '1798498636563000000';
const end = '1798498636564000000';

const tracesPayload = {
  resourceSpans: [
    {
      resource: {
        attributes: [
          { key: 'service.name', value: { stringValue: 'brad-os-ios' } },
          { key: 'service.version', value: { stringValue: '1.2.3+4' } },
          { key: 'simulator.udid', value: { stringValue: 'SIM-UDID-1' } },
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
              attributes: [
                { key: 'http.request.method', value: { stringValue: 'GET' } },
                { key: 'http.route', value: { stringValue: '/api/dev/meals' } },
                { key: 'brados.outcome', value: { stringValue: 'success' } },
              ],
              status: { code: 1 },
            },
          ],
        },
      ],
    },
  ],
};

const logsPayload = {
  resourceLogs: [
    {
      resource: {
        attributes: [{ key: 'service.name', value: { stringValue: 'brad-os-ios' } }],
      },
      scopeLogs: [
        {
          scope: { name: 'brad-os-ios', version: '1.0.0' },
          logRecords: [
            {
              timeUnixNano: start,
              severityText: 'INFO',
              body: { stringValue: 'ios.api.request.completed' },
              attributes: [
                { key: 'http.route', value: { stringValue: '/api/dev/meals' } },
                { key: 'brados.outcome', value: { stringValue: 'success' } },
              ],
              traceId,
              spanId,
            },
          ],
        },
      ],
    },
  ],
};

const metricsPayload = {
  resourceMetrics: [
    {
      resource: {
        attributes: [{ key: 'service.name', value: { stringValue: 'brad-os-ios' } }],
      },
      scopeMetrics: [
        {
          scope: { name: 'brad-os-ios', version: '1.0.0' },
          metrics: [
            {
              name: 'brad.ios.api.requests',
              unit: '',
              sum: {
                aggregationTemporality: 2,
                isMonotonic: true,
                dataPoints: [
                  {
                    timeUnixNano: end,
                    asDouble: 1,
                    attributes: [
                      { key: 'http.route', value: { stringValue: '/api/dev/meals' } },
                      { key: 'brados.outcome', value: { stringValue: 'success' } },
                    ],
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

const servers: Server[] = [];
const directories: string[] = [];

async function listen(server: Server): Promise<number> {
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  const address = server.address();
  if (address === null || typeof address === 'string') {
    throw new Error('server did not bind to a TCP port');
  }
  return address.port;
}

async function startSink(): Promise<{ url: string; received: Array<{ path: string; body: unknown }> }> {
  const received: Array<{ path: string; body: unknown }> = [];
  const server = createServer((request, response) => {
    const chunks: Buffer[] = [];
    request.on('data', (chunk: Buffer) => chunks.push(chunk));
    request.on('end', () => {
      received.push({
        path: request.url ?? '',
        body: JSON.parse(Buffer.concat(chunks).toString('utf8')) as unknown,
      });
      response.writeHead(200, { 'content-type': 'application/json' });
      response.end('{}');
    });
  });
  const port = await listen(server);
  return { url: `http://127.0.0.1:${port}`, received };
}

async function postJson(url: string, payload: unknown): Promise<Response> {
  return fetch(url, {
    method: 'POST',
    headers: { 'content-type': 'application/json', connection: 'close' },
    body: JSON.stringify(payload),
  });
}

afterEach(async () => {
  await Promise.all(
    servers.splice(0).map((server) =>
      new Promise<void>((resolve) => server.close(() => resolve()))
    )
  );
  for (const directory of directories.splice(0)) {
    rmSync(directory, { recursive: true, force: true });
  }
});

describe('local OTLP collector', () => {
  it('writes allowlisted traces, logs and metrics with local QA tags', async () => {
    const outputDir = mkdtempSync(join(tmpdir(), 'brados-otel-'));
    directories.push(outputDir);
    const server = createCollectorServer({
      outputDir,
      qaSessionId: 'telemetry-session-1',
      deploymentEnvironment: 'qa',
      log: () => undefined,
      errorLog: () => undefined,
    });
    const port = await listen(server);
    const baseUrl = `http://127.0.0.1:${port}`;

    for (const [path, payload] of [
      ['/v1/traces', tracesPayload],
      ['/v1/logs', logsPayload],
      ['/v1/metrics', metricsPayload],
    ] as const) {
      const response = await postJson(`${baseUrl}${path}`, payload);
      expect(response.status).toBe(200);
    }

    const traces = readFileSync(join(outputDir, 'traces.jsonl'), 'utf8')
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line) as Record<string, unknown>);
    const logs = readFileSync(join(outputDir, 'logs.jsonl'), 'utf8')
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line) as Record<string, unknown>);
    const metrics = readFileSync(join(outputDir, 'metrics.jsonl'), 'utf8')
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line) as Record<string, unknown>);

    expect(traces).toHaveLength(1);
    expect(traces[0]).toMatchObject({
      name: 'http.client.request',
      traceId,
      spanId,
      status: 'ok',
      kind: 'client',
      qaSessionId: 'telemetry-session-1',
      resource: {
        'service.name': 'brad-os-ios',
        'brad.qa.session_id': 'telemetry-session-1',
      },
    });
    expect(traces[0]?.attributes).toMatchObject({
      'http.route': '/api/dev/meals',
      'brados.outcome': 'success',
    });
    expect(logs[0]).toMatchObject({
      body: 'ios.api.request.completed',
      traceId,
      spanId,
      qaSessionId: 'telemetry-session-1',
    });
    expect(metrics[0]).toMatchObject({
      name: 'brad.ios.api.requests',
      type: 'sum',
      value: 1,
      qaSessionId: 'telemetry-session-1',
    });
  });

  it('rejects untrusted attributes, raw log text and oversized payloads', async () => {
    const outputDir = mkdtempSync(join(tmpdir(), 'brados-otel-'));
    directories.push(outputDir);
    const server = createCollectorServer({
      outputDir,
      qaSessionId: 'telemetry-session-2',
      deploymentEnvironment: 'qa',
      log: () => undefined,
      errorLog: () => undefined,
    });
    const port = await listen(server);
    const baseUrl = `http://127.0.0.1:${port}`;

    const leaked = structuredClone(tracesPayload);
    leaked.resourceSpans[0]?.resource.attributes.push({
      key: 'user.email',
      value: { stringValue: 'private@example.test' },
    });
    expect((await postJson(`${baseUrl}/v1/traces`, leaked)).status).toBe(400);

    const rawText = structuredClone(logsPayload);
    const record = rawText.resourceLogs[0]?.scopeLogs[0]?.logRecords[0];
    if (record !== undefined) record.body = { stringValue: 'Error: private exception text' };
    expect((await postJson(`${baseUrl}/v1/logs`, rawText)).status).toBe(400);

    expect(
      (await postJson(`${baseUrl}/v1/traces`, { padding: 'x'.repeat(300 * 1024) })).status
    ).toBe(413);
    expect(readFileSync(join(outputDir, 'traces.jsonl'), 'utf8')).toBe('');
    expect(readFileSync(join(outputDir, 'logs.jsonl'), 'utf8')).toBe('');
  });

  it('switches the downstream OTLP receiver with the same intake URL and payloads', async () => {
    const outputDir = mkdtempSync(join(tmpdir(), 'brados-otel-'));
    directories.push(outputDir);
    const sinkA = await startSink();
    const sinkB = await startSink();

    const first = createCollectorServer({
      outputDir,
      qaSessionId: 'swap-session',
      deploymentEnvironment: 'qa',
      forwardUrl: sinkA.url,
      log: () => undefined,
      errorLog: () => undefined,
    });
    const fixedPort = await listen(first);
    const intakeUrl = `http://127.0.0.1:${fixedPort}`;
    for (const [path, payload] of [
      ['/v1/traces', tracesPayload],
      ['/v1/logs', logsPayload],
      ['/v1/metrics', metricsPayload],
    ] as const) {
      expect((await postJson(`${intakeUrl}${path}`, payload)).status).toBe(200);
    }
    expect(sinkA.received.map((entry) => entry.path).sort()).toEqual([
      '/v1/logs',
      '/v1/metrics',
      '/v1/traces',
    ]);
    await new Promise<void>((resolve) => first.close(() => resolve()));

    const second = createCollectorServer({
      outputDir,
      qaSessionId: 'swap-session',
      deploymentEnvironment: 'qa',
      forwardUrl: sinkB.url,
      log: () => undefined,
      errorLog: () => undefined,
    });
    await new Promise<void>((resolve) => second.listen(fixedPort, '127.0.0.1', resolve));
    servers.push(second);
    for (const [path, payload] of [
      ['/v1/traces', tracesPayload],
      ['/v1/logs', logsPayload],
      ['/v1/metrics', metricsPayload],
    ] as const) {
      expect((await postJson(`${intakeUrl}${path}`, payload)).status).toBe(200);
    }

    expect(sinkB.received.map((entry) => entry.path).sort()).toEqual([
      '/v1/logs',
      '/v1/metrics',
      '/v1/traces',
    ]);
    const serialized = JSON.stringify(sinkB.received);
    expect(serialized).toContain('brad-os-ios');
    expect(serialized).toContain(traceId);
    expect(serialized).toContain('ios.api.request.completed');
    expect(serialized).toContain('brad.ios.api.requests');
  });
});
