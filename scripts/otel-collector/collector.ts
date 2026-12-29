import { createServer, type IncomingMessage, type Server, type ServerResponse } from 'node:http';
import { appendFileSync, existsSync, mkdirSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import {
  TELEMETRY_MAX_BODY_BYTES,
} from '../../packages/functions/src/schemas/telemetry.schema.js';
import {
  sanitizeOtlpPayload,
  type SanitizedOtlpPayload,
} from '../../packages/functions/src/runtime/telemetry/sanitizer.js';
import { TelemetryPayloadError } from '../../packages/functions/src/runtime/telemetry/contract.js';
import type {
  TelemetryDeploymentEnvironment,
  TelemetrySignal,
} from '../../packages/functions/src/types/telemetry.js';

const DEFAULT_PORT = 4318;

export interface CollectorOptions {
  outputDir: string;
  qaSessionId?: string;
  deploymentEnvironment: TelemetryDeploymentEnvironment;
  forwardUrl?: string;
  fetchImpl?: typeof fetch;
  log?: (line: string) => void;
  errorLog?: (line: string) => void;
}

interface CollectorState {
  tracesFile: string;
  logsFile: string;
  metricsFile: string;
  qaSessionId: string | undefined;
  deploymentEnvironment: TelemetryDeploymentEnvironment;
  forwardUrl: string | undefined;
  fetchImpl: typeof fetch;
  log: (line: string) => void;
  errorLog: (line: string) => void;
}

interface AttributeEntry {
  key: string;
  value: Record<string, unknown>;
}

type JsonRecord = Record<string, unknown>;

function isRecord(value: unknown): value is JsonRecord {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function asRecordArray(value: unknown): JsonRecord[] {
  return Array.isArray(value)
    ? value.filter((entry): entry is JsonRecord => isRecord(entry))
    : [];
}

function parseScalar(entry: AttributeEntry): string | number | boolean | undefined {
  const value = entry.value;
  if (typeof value['stringValue'] === 'string') return value['stringValue'];
  if (typeof value['intValue'] === 'number') return value['intValue'];
  if (typeof value['intValue'] === 'string') {
    const parsed = Number.parseInt(value['intValue'], 10);
    return Number.isFinite(parsed) ? parsed : undefined;
  }
  if (typeof value['doubleValue'] === 'number') return value['doubleValue'];
  if (typeof value['boolValue'] === 'boolean') return value['boolValue'];
  return undefined;
}

function flattenAttributes(attributes: unknown): Record<string, string | number | boolean> {
  const result: Record<string, string | number | boolean> = {};
  for (const entry of asRecordArray(attributes)) {
    if (typeof entry['key'] !== 'string' || !isRecord(entry['value'])) continue;
    const scalar = parseScalar({ key: entry['key'], value: entry['value'] });
    if (scalar !== undefined) result[entry['key']] = scalar;
  }
  return result;
}

function nanoToISO(value: unknown): string {
  const numeric = typeof value === 'number' ? value : Number(value);
  if (!Number.isFinite(numeric)) return new Date(0).toISOString();
  const millis = Math.floor(numeric / 1_000_000);
  const date = new Date(millis);
  return Number.isNaN(date.getTime()) ? new Date(0).toISOString() : date.toISOString();
}

function nanoNumber(value: unknown): number {
  const numeric = typeof value === 'number' ? value : Number(value);
  return Number.isFinite(numeric) ? numeric : 0;
}

function spanKind(kind: unknown): string {
  const kinds: Record<number, string> = {
    0: 'unspecified',
    1: 'internal',
    2: 'server',
    3: 'client',
    4: 'producer',
    5: 'consumer',
  };
  return typeof kind === 'number' ? (kinds[kind] ?? 'unspecified') : 'unspecified';
}

function statusCode(code: unknown): string {
  const codes: Record<number, string> = { 0: 'unset', 1: 'ok', 2: 'error' };
  return typeof code === 'number' ? (codes[code] ?? 'unset') : 'unset';
}

function resourceMap(resource: unknown): Record<string, string | number | boolean> {
  return isRecord(resource) ? flattenAttributes(resource['attributes']) : {};
}

function qaFields(sessionId: string | undefined): Record<string, string> {
  return sessionId !== undefined ? { qaSessionId: sessionId } : {};
}

function traceLines(payload: SanitizedOtlpPayload, sessionId: string | undefined): string[] {
  const lines: string[] = [];
  for (const resourceSpan of asRecordArray(payload.payload['resourceSpans'])) {
    for (const scopeSpan of asRecordArray(resourceSpan['scopeSpans'])) {
      for (const span of asRecordArray(scopeSpan['spans'])) {
        const start = nanoNumber(span['startTimeUnixNano']);
        const end = nanoNumber(span['endTimeUnixNano']);
        const status = isRecord(span['status']) ? span['status']['code'] : undefined;
        lines.push(JSON.stringify({
          name: span['name'] ?? '',
          traceId: span['traceId'] ?? '',
          spanId: span['spanId'] ?? '',
          parentSpanId: span['parentSpanId'],
          startTime: nanoToISO(span['startTimeUnixNano']),
          endTime: nanoToISO(span['endTimeUnixNano']),
          durationMs: Math.max(0, Math.round((end - start) / 1_000_000)),
          status: statusCode(status),
          kind: spanKind(span['kind']),
          attributes: flattenAttributes(span['attributes']),
          links: asRecordArray(span['links']).map((link) => ({
            traceId: link['traceId'] ?? '',
            spanId: link['spanId'] ?? '',
          })),
          events: asRecordArray(span['events']).map((event) => ({
            name: event['name'] ?? '',
            timestamp: nanoToISO(event['timeUnixNano']),
            attributes: flattenAttributes(event['attributes']),
          })),
          resource: resourceMap(resourceSpan['resource']),
          ...qaFields(sessionId),
        }));
      }
    }
  }
  return lines;
}

function logLines(payload: SanitizedOtlpPayload, sessionId: string | undefined): string[] {
  const lines: string[] = [];
  for (const resourceLog of asRecordArray(payload.payload['resourceLogs'])) {
    for (const scopeLog of asRecordArray(resourceLog['scopeLogs'])) {
      for (const record of asRecordArray(scopeLog['logRecords'])) {
        const body = isRecord(record['body']) ? record['body']['stringValue'] : '';
        lines.push(JSON.stringify({
          timestamp: nanoToISO(record['timeUnixNano']),
          severity: record['severityText'] ?? 'INFO',
          body: typeof body === 'string' ? body : '',
          attributes: flattenAttributes(record['attributes']),
          traceId: record['traceId'] ?? '',
          spanId: record['spanId'] ?? '',
          resource: resourceMap(resourceLog['resource']),
          ...qaFields(sessionId),
        }));
      }
    }
  }
  return lines;
}

function metricPointValue(point: JsonRecord): number | undefined {
  if (typeof point['asDouble'] === 'number') return point['asDouble'];
  if (typeof point['asInt'] === 'number') return point['asInt'];
  if (typeof point['asInt'] === 'string') {
    const parsed = Number.parseInt(point['asInt'], 10);
    return Number.isFinite(parsed) ? parsed : undefined;
  }
  return undefined;
}

function metricLines(payload: SanitizedOtlpPayload, sessionId: string | undefined): string[] {
  const lines: string[] = [];
  for (const resourceMetric of asRecordArray(payload.payload['resourceMetrics'])) {
    for (const scopeMetric of asRecordArray(resourceMetric['scopeMetrics'])) {
      for (const metric of asRecordArray(scopeMetric['metrics'])) {
        const resource = resourceMap(resourceMetric['resource']);
        const name = metric['name'] ?? '';
        if (isRecord(metric['sum'])) {
          const sum = metric['sum'];
          for (const point of asRecordArray(sum['dataPoints'])) {
            lines.push(JSON.stringify({
              timestamp: nanoToISO(point['timeUnixNano']),
              name,
              type: 'sum',
              value: metricPointValue(point),
              isMonotonic: sum['isMonotonic'] ?? true,
              aggregationTemporality: sum['aggregationTemporality'] ?? 1,
              attributes: flattenAttributes(point['attributes']),
              resource,
              ...qaFields(sessionId),
            }));
          }
        }
        if (isRecord(metric['histogram'])) {
          const histogram = metric['histogram'];
          for (const point of asRecordArray(histogram['dataPoints'])) {
            lines.push(JSON.stringify({
              timestamp: nanoToISO(point['timeUnixNano']),
              name,
              type: 'histogram',
              count: Number(point['count'] ?? 0),
              sum: point['sum'],
              min: point['min'],
              max: point['max'],
              bucketCounts: point['bucketCounts'],
              explicitBounds: point['explicitBounds'],
              aggregationTemporality: histogram['aggregationTemporality'] ?? 1,
              attributes: flattenAttributes(point['attributes']),
              resource,
              ...qaFields(sessionId),
            }));
          }
        }
      }
    }
  }
  return lines;
}

function appendLines(file: string, lines: string[]): void {
  if (lines.length === 0) return;
  appendFileSync(file, `${lines.join('\n')}\n`);
}

function signalDefinition(signal: TelemetrySignal): {
  path: string;
  file: (state: CollectorState) => string;
  lines: (payload: SanitizedOtlpPayload, sessionId: string | undefined) => string[];
} {
  switch (signal) {
    case 'traces':
      return {
        path: '/v1/traces',
        file: (state) => state.tracesFile,
        lines: traceLines,
      };
    case 'logs':
      return {
        path: '/v1/logs',
        file: (state) => state.logsFile,
        lines: logLines,
      };
    case 'metrics':
      return {
        path: '/v1/metrics',
        file: (state) => state.metricsFile,
        lines: metricLines,
      };
  }
}

function respond(
  response: ServerResponse,
  status: number,
  body: Record<string, unknown>
): void {
  response.writeHead(status, { 'Content-Type': 'application/json' });
  response.end(JSON.stringify(body));
}

function readBoundedBody(request: IncomingMessage): Promise<Buffer> {
  return new Promise((resolveBody, reject) => {
    const chunks: Buffer[] = [];
    let total = 0;
    let settled = false;
    const fail = (error: Error): void => {
      if (settled) return;
      settled = true;
      reject(error);
    };
    request.on('data', (chunk: Buffer) => {
      if (settled) return;
      total += chunk.length;
      if (total > TELEMETRY_MAX_BODY_BYTES) {
        fail(new RangeError('payload_too_large'));
        return;
      }
      chunks.push(chunk);
    });
    request.on('end', () => {
      if (settled) return;
      settled = true;
      resolveBody(Buffer.concat(chunks));
    });
    request.on('error', fail);
  });
}

async function forwardPayload(
  state: CollectorState,
  signal: TelemetrySignal,
  payload: SanitizedOtlpPayload
): Promise<void> {
  if (state.forwardUrl === undefined) return;
  const definition = signalDefinition(signal);
  try {
    await state.fetchImpl(`${state.forwardUrl}${definition.path}`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(payload.payload),
      signal: AbortSignal.timeout(1_000),
    });
  } catch {
    state.errorLog(`[otel-collector] Forward failed for ${definition.path}`);
  }
}

async function handleSignal(
  request: IncomingMessage,
  response: ServerResponse,
  signal: TelemetrySignal,
  state: CollectorState
): Promise<void> {
  const contentType = request.headers['content-type'] ?? '';
  if (!contentType.toLowerCase().startsWith('application/json')) {
    respond(response, 415, { error: 'content_type_invalid' });
    return;
  }
  let parsed: unknown;
  try {
    const body = await readBoundedBody(request);
    parsed = JSON.parse(body.toString('utf8')) as unknown;
  } catch (error) {
    if (error instanceof RangeError && error.message === 'payload_too_large') {
      respond(response, 413, { error: 'payload_too_large' });
      return;
    }
    respond(response, 400, { error: 'invalid_json' });
    return;
  }
  try {
    const sanitized = sanitizeOtlpPayload(signal, parsed, {
      mode: 'local',
      defaultDeploymentEnvironment: state.deploymentEnvironment,
      ...(state.qaSessionId !== undefined ? { qaSessionId: state.qaSessionId } : {}),
    });
    const definition = signalDefinition(signal);
    appendLines(definition.file(state), definition.lines(sanitized, state.qaSessionId));
    await forwardPayload(state, signal, sanitized);
    respond(response, 200, { accepted: sanitized.recordCount });
  } catch (error) {
    const reason = error instanceof TelemetryPayloadError ? error.reason : 'invalid_payload';
    state.errorLog(`[otel-collector] Rejected ${signal}: ${reason}`);
    respond(response, 400, { error: 'payload_not_allowed' });
  }
}

export function createCollectorServer(options: CollectorOptions): Server {
  const outputDir = resolve(options.outputDir);
  mkdirSync(outputDir, { recursive: true });
  const tracesFile = join(outputDir, 'traces.jsonl');
  const logsFile = join(outputDir, 'logs.jsonl');
  const metricsFile = join(outputDir, 'metrics.jsonl');
  for (const file of [tracesFile, logsFile, metricsFile]) {
    if (!existsSync(file)) writeFileSync(file, '');
  }
  const state: CollectorState = {
    tracesFile,
    logsFile,
    metricsFile,
    qaSessionId: options.qaSessionId,
    deploymentEnvironment: options.deploymentEnvironment,
    forwardUrl: options.forwardUrl?.replace(/\/+$/, ''),
    fetchImpl: options.fetchImpl ?? fetch,
    log: options.log ?? ((line) => console.log(line)),
    errorLog: options.errorLog ?? ((line) => console.error(line)),
  };
  const signalByPath = new Map<string, TelemetrySignal>(
    (['traces', 'logs', 'metrics'] as TelemetrySignal[]).map((signal) => [
      signalDefinition(signal).path,
      signal,
    ])
  );
  return createServer((request, response) => {
    const path = (request.url ?? '').split('?', 1)[0] ?? '';
    if (request.method === 'DELETE' && path === '/v1/all') {
      writeFileSync(tracesFile, '');
      writeFileSync(logsFile, '');
      writeFileSync(metricsFile, '');
      respond(response, 200, { cleared: true });
      return;
    }
    if (request.method !== 'POST') {
      respond(response, 404, { error: 'not_found' });
      return;
    }
    const signal = signalByPath.get(path);
    if (signal === undefined) {
      respond(response, 404, { error: 'not_found' });
      return;
    }
    void handleSignal(request, response, signal, state);
  });
}

function parsePort(raw: string | undefined): number {
  const port = Number.parseInt(raw ?? `${DEFAULT_PORT}`, 10);
  if (!Number.isInteger(port) || port < 1 || port > 65_535) {
    throw new Error('Invalid OTEL_COLLECTOR_PORT');
  }
  return port;
}

function parseForwardUrl(raw: string | undefined): string | undefined {
  if (raw === undefined || raw.trim() === '') return undefined;
  let parsed: URL;
  try {
    parsed = new URL(raw);
  } catch {
    throw new Error('Invalid OTEL_FORWARD_URL');
  }
  if (parsed.username !== '' || parsed.password !== '' || parsed.search !== '' || parsed.hash !== '') {
    throw new Error('Invalid OTEL_FORWARD_URL');
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    throw new Error('Invalid OTEL_FORWARD_URL');
  }
  return parsed.toString().replace(/\/+$/, '');
}

export function startCollectorFromEnv(
  environment: NodeJS.ProcessEnv = process.env
): Promise<Server> {
  const port = parsePort(environment['OTEL_COLLECTOR_PORT']);
  const host = environment['OTEL_COLLECTOR_HOST'] ?? '127.0.0.1';
  const outputDir = resolve(
    environment['OTEL_OUTPUT_DIR'] ?? join(process.cwd(), '.otel')
  );
  const deploymentEnvironment =
    environment['OTEL_DEPLOYMENT_ENVIRONMENT'] ?? 'development';
  if (
    deploymentEnvironment !== 'production' &&
    deploymentEnvironment !== 'development' &&
    deploymentEnvironment !== 'qa'
  ) {
    throw new Error('Invalid OTEL_DEPLOYMENT_ENVIRONMENT');
  }
  const qaSessionId = environment['OTEL_QA_SESSION_ID'];
  if (qaSessionId !== undefined && !/^[a-z0-9-]{1,64}$/.test(qaSessionId)) {
    throw new Error('Invalid OTEL_QA_SESSION_ID');
  }
  const forwardUrl = parseForwardUrl(environment['OTEL_FORWARD_URL']);
  const server = createCollectorServer({
    outputDir,
    qaSessionId,
    deploymentEnvironment,
    ...(forwardUrl !== undefined ? { forwardUrl } : {}),
  });
  return new Promise((resolveServer, reject) => {
    server.once('error', reject);
    server.listen(port, host, () => {
      server.removeListener('error', reject);
      console.log(`[otel-collector] Listening on http://${host}:${port}`);
      console.log(`[otel-collector] Traces  -> ${join(outputDir, 'traces.jsonl')}`);
      console.log(`[otel-collector] Logs    -> ${join(outputDir, 'logs.jsonl')}`);
      console.log(`[otel-collector] Metrics -> ${join(outputDir, 'metrics.jsonl')}`);
      if (forwardUrl !== undefined) {
        console.log(`[otel-collector] Forwarding -> ${forwardUrl}`);
      }
      resolveServer(server);
    });
  });
}
