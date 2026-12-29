import {
  AlwaysOnSampler,
  BasicTracerProvider,
  ParentBasedSampler,
  SimpleSpanProcessor,
  type ReadableSpan,
  type SpanExporter,
} from '@opentelemetry/sdk-trace-base';
import {
  LoggerProvider,
  SimpleLogRecordProcessor,
  type LogRecordExporter,
  type ReadableLogRecord,
} from '@opentelemetry/sdk-logs';
import {
  MeterProvider,
  PeriodicExportingMetricReader,
  type PushMetricExporter,
  type ResourceMetrics,
} from '@opentelemetry/sdk-metrics';
import { resourceFromAttributes } from '@opentelemetry/resources';
import { ExportResultCode, type ExportResult } from '@opentelemetry/core';
import {
  JsonLogsSerializer,
  JsonMetricsSerializer,
  JsonTraceSerializer,
} from '@opentelemetry/otlp-transformer';
import {
  SpanKind,
  SpanStatusCode,
  context,
  createTraceState,
  isSpanContextValid,
  metrics,
  trace,
  type Attributes,
  type Context,
  type Counter,
  type Histogram,
  type MetricAttributes,
  type Tracer,
} from '@opentelemetry/api';
import {
  SeverityNumber,
  logs as otelLogs,
  type Logger as OtelLogger,
} from '@opentelemetry/api-logs';
import { AsyncLocalStorageContextManager } from '@opentelemetry/context-async-hooks';
import { GoogleAuth, type IdTokenClient } from 'google-auth-library';
import {
  type TelemetryAttributes,
  type TelemetryAttributeKey,
  type TelemetryErrorCategory,
  type TelemetryEventName,
  type TelemetryMetricName,
  type TelemetryOutcome,
  type TelemetryQueueConfig,
  type TelemetryRuntimeConfig,
  type TelemetrySignal,
  type TelemetrySink,
  type TelemetrySpanDescriptor,
  type TelemetrySpanHandle,
  type TelemetryTraceContext,
} from '../../types/telemetry.js';
import {
  formatTraceParent,
  isAllowedEventNameForService,
  isAllowedMetricNameForService,
  parseTraceParent,
  sanitizeTraceState,
  validateTelemetryAttribute,
} from './contract.js';
import {
  BoundedOtlpExporter,
  type TelemetryExporterStats,
  type TelemetryHeaderProvider,
} from './exporter.js';
import {
  sanitizeOtlpPayload,
  type SanitizeOtlpOptions,
} from './sanitizer.js';

const INSTRUMENTATION_NAME = 'brad-os-api';
const INSTRUMENTATION_VERSION = '1.0.0';
const durationMetricNames = new Set<TelemetryMetricName>([
  'brad.api.request.duration',
  'brad.cli.command.duration',
]);

export interface InitializeTelemetryOptions {
  fetchImpl?: typeof fetch;
  getHeaders?: TelemetryHeaderProvider;
  queue?: Partial<TelemetryQueueConfig>;
  now?: () => number;
  metricExportIntervalMs?: number;
}

export interface TelemetryRuntimeController {
  readonly config: TelemetryRuntimeConfig;
  readonly exporter: BoundedOtlpExporter | undefined;
  shutdown(timeoutMs?: number): Promise<void>;
}

export interface RecordedSpan {
  descriptor: TelemetrySpanDescriptor;
  attributes: Partial<Record<TelemetryAttributeKey, string | number | boolean>>;
  outcome?: TelemetryOutcome;
  errorCategory?: TelemetryErrorCategory;
  ended: boolean;
}

export interface RecordedMetric {
  name: TelemetryMetricName;
  value: number;
  attributes: TelemetryAttributes;
}

export interface RecordedEvent {
  name: TelemetryEventName;
  attributes: TelemetryAttributes;
  traceContext?: TelemetryTraceContext;
}

interface RuntimeState {
  config: TelemetryRuntimeConfig;
  exporter: BoundedOtlpExporter;
  tracerProvider: BasicTracerProvider;
  loggerProvider: LoggerProvider;
  meterProvider: MeterProvider;
  tracer: Tracer;
  otelLogger: OtelLogger;
  counters: Map<TelemetryMetricName, Counter>;
  histograms: Map<TelemetryMetricName, Histogram>;
  sanitizeOptions: SanitizeOtlpOptions;
}

const noopSpanHandle: TelemetrySpanHandle = {
  setAttribute: () => undefined,
  setOutcome: () => undefined,
  end: () => undefined,
};

const noopSink: TelemetrySink = {
  startSpan: () => noopSpanHandle,
  recordEvent: () => undefined,
  count: () => undefined,
  recordDuration: () => undefined,
};

export class RecordingTelemetrySink implements TelemetrySink {
  readonly spans: RecordedSpan[] = [];
  readonly events: RecordedEvent[] = [];
  readonly counts: RecordedMetric[] = [];
  readonly durations: RecordedMetric[] = [];

  startSpan(descriptor: TelemetrySpanDescriptor): TelemetrySpanHandle {
    const record: RecordedSpan = {
      descriptor,
      attributes: { ...descriptor.attributes },
      ended: false,
    };
    this.spans.push(record);
    return {
      setAttribute: (key, value) => {
        record.attributes[key] = value;
      },
      setOutcome: (outcome, errorCategory) => {
        record.outcome = outcome;
        record.errorCategory = errorCategory;
      },
      end: () => {
        record.ended = true;
      },
    };
  }

  recordEvent(
    name: TelemetryEventName,
    attributes: TelemetryAttributes,
    traceContext?: TelemetryTraceContext
  ): void {
    this.events.push({
      name,
      attributes: { ...attributes },
      ...(traceContext !== undefined ? { traceContext } : {}),
    });
  }

  count(
    name: TelemetryMetricName,
    value: number,
    attributes: TelemetryAttributes
  ): void {
    this.counts.push({ name, value, attributes: { ...attributes } });
  }

  recordDuration(
    name: TelemetryMetricName,
    durationMs: number,
    attributes: TelemetryAttributes
  ): void {
    this.durations.push({ name, value: durationMs, attributes: { ...attributes } });
  }
}

let activeRuntime: RuntimeState | undefined;
let activeSink: TelemetrySink = noopSink;
let activeRuntimeController: TelemetryRuntimeController | undefined;
let contextManagerRegistered = false;

function safeAttributes(attributes: TelemetryAttributes): Attributes {
  const result: Attributes = {};
  for (const [key, value] of Object.entries(attributes)) {
    if (value === undefined) continue;
    try {
      const validated = validateTelemetryAttribute(key, value);
      result[validated.key] = validated.value;
    } catch {
      continue;
    }
  }
  return result;
}

function safeMetricAttributes(attributes: TelemetryAttributes): MetricAttributes {
  return safeAttributes(attributes);
}

function spanKindFromDescriptor(
  kind: TelemetrySpanDescriptor['kind']
): SpanKind {
  switch (kind) {
    case 'server':
      return SpanKind.SERVER;
    case 'client':
      return SpanKind.CLIENT;
    case 'producer':
      return SpanKind.PRODUCER;
    case 'consumer':
      return SpanKind.CONSUMER;
    case 'internal':
      return SpanKind.INTERNAL;
  }
}

function parentContextFor(descriptor: TelemetrySpanDescriptor): Context {
  const parsed = parseTraceParent(descriptor.traceparent);
  if (parsed === undefined) return context.active();
  const traceStateValue = sanitizeTraceState(
    descriptor.tracestate ?? parsed.traceState
  );
  const parent = {
    traceId: parsed.traceId,
    spanId: parsed.spanId,
    traceFlags: Number.parseInt(parsed.traceFlags, 16) & 0xff,
    isRemote: true,
    ...(traceStateValue !== undefined
      ? { traceState: createTraceState(traceStateValue) }
      : {}),
  };
  return trace.setSpanContext(context.active(), parent);
}

function makeSpanHandle(span: ReturnType<Tracer['startSpan']>): TelemetrySpanHandle {
  let ended = false;
  return {
    setAttribute: (key, value) => {
      if (ended) return;
      try {
        const validated = validateTelemetryAttribute(key, value);
        span.setAttribute(validated.key, validated.value);
      } catch {
        return;
      }
    },
    setOutcome: (outcome, errorCategory) => {
      if (ended) return;
      span.setAttribute('brados.outcome', outcome);
      if (errorCategory !== undefined) {
        span.setAttribute('error.type', errorCategory);
        span.setStatus({ code: SpanStatusCode.ERROR });
        return;
      }
      span.setStatus({
        code: outcome === 'error' ? SpanStatusCode.ERROR : SpanStatusCode.OK,
      });
    },
    end: () => {
      if (ended) return;
      ended = true;
      span.end();
    },
  };
}

class RuntimeTelemetrySink implements TelemetrySink {
  constructor(private readonly state: RuntimeState) {}

  startSpan(descriptor: TelemetrySpanDescriptor): TelemetrySpanHandle {
    const parentContext = parentContextFor(descriptor);
    const span = this.state.tracer.startSpan(
      descriptor.name,
      {
        kind: spanKindFromDescriptor(descriptor.kind),
        attributes: safeAttributes(descriptor.attributes),
      },
      parentContext
    );
    return makeSpanHandle(span);
  }

  recordEvent(
    name: TelemetryEventName,
    attributes: TelemetryAttributes,
    traceContext?: TelemetryTraceContext
  ): void {
    if (!isAllowedEventNameForService('brad-os-api', name)) return;
    const activeSpan = trace.getSpan(context.active());
    const explicitContext =
      traceContext !== undefined
        ? trace.setSpanContext(context.active(), {
            traceId: traceContext.traceId,
            spanId: traceContext.spanId,
            traceFlags: 1,
            isRemote: false,
          })
        : undefined;
    const logContext =
      explicitContext ??
      (activeSpan !== undefined
        ? trace.setSpan(context.active(), activeSpan)
        : context.active());
    const status = attributes['http.response.status_code'] ?? 0;
    const severityNumber = status >= 500 ? SeverityNumber.ERROR
      : status >= 400 ? SeverityNumber.WARN : SeverityNumber.INFO;
    this.state.otelLogger.emit({
      severityNumber,
      severityText: SeverityNumber[severityNumber],
      body: name,
      attributes: safeAttributes(attributes),
      context: logContext,
    });
  }

  count(
    name: TelemetryMetricName,
    value: number,
    attributes: TelemetryAttributes
  ): void {
    if (
      !isAllowedMetricNameForService('brad-os-api', name) ||
      durationMetricNames.has(name) ||
      !Number.isFinite(value)
    ) {
      return;
    }
    let counter = this.state.counters.get(name);
    if (counter === undefined) {
      counter = metrics
        .getMeter(INSTRUMENTATION_NAME, INSTRUMENTATION_VERSION)
        .createCounter(name);
      this.state.counters.set(name, counter);
    }
    counter.add(Math.max(0, Math.min(1_000_000, value)), safeMetricAttributes(attributes));
  }

  recordDuration(
    name: TelemetryMetricName,
    durationMs: number,
    attributes: TelemetryAttributes
  ): void {
    if (
      !isAllowedMetricNameForService('brad-os-api', name) ||
      !durationMetricNames.has(name) ||
      !Number.isFinite(durationMs)
    ) {
      return;
    }
    let histogram = this.state.histograms.get(name);
    if (histogram === undefined) {
      histogram = metrics
        .getMeter(INSTRUMENTATION_NAME, INSTRUMENTATION_VERSION)
        .createHistogram(name, { unit: 'ms' });
      this.state.histograms.set(name, histogram);
    }
    histogram.record(
      Math.max(0, Math.min(600_000, durationMs)),
      safeMetricAttributes(attributes)
    );
  }
}

function serializeAndForward(
  state: RuntimeState,
  signal: TelemetrySignal,
  serialized: Uint8Array | undefined
): ExportResult {
  try {
    if (serialized === undefined || serialized.byteLength === 0) {
      throw new Error('empty serialized payload');
    }
    const decoded: unknown = JSON.parse(new TextDecoder().decode(serialized));
    const sanitized = sanitizeOtlpPayload(signal, decoded, state.sanitizeOptions);
    const payload = JSON.stringify(sanitized.payload);
    state.exporter.enqueue(signal, payload);
    return { code: ExportResultCode.SUCCESS };
  } catch {
    state.exporter.enqueue(signal, '');
    return { code: ExportResultCode.SUCCESS };
  }
}

class RuntimeSpanExporter implements SpanExporter {
  constructor(private readonly state: RuntimeState) {}

  export(
    spans: ReadableSpan[],
    resultCallback: (result: ExportResult) => void
  ): void {
    resultCallback(
      serializeAndForward(
        this.state,
        'traces',
        JsonTraceSerializer.serializeRequest(spans)
      )
    );
  }

  async forceFlush(): Promise<void> {}

  async shutdown(): Promise<void> {}
}

class RuntimeLogRecordExporter implements LogRecordExporter {
  constructor(private readonly state: RuntimeState) {}

  export(
    records: ReadableLogRecord[],
    resultCallback: (result: ExportResult) => void
  ): void {
    resultCallback(
      serializeAndForward(
        this.state,
        'logs',
        JsonLogsSerializer.serializeRequest(records)
      )
    );
  }

  async forceFlush(): Promise<void> {}

  async shutdown(): Promise<void> {}
}

class RuntimeMetricExporter implements PushMetricExporter {
  constructor(private readonly state: RuntimeState) {}

  export(
    resourceMetrics: ResourceMetrics,
    resultCallback: (result: ExportResult) => void
  ): void {
    resultCallback(
      serializeAndForward(
        this.state,
        'metrics',
        JsonMetricsSerializer.serializeRequest(resourceMetrics)
      )
    );
  }

  async forceFlush(): Promise<void> {}

  async shutdown(): Promise<void> {}
}

function googleAuthHeaderProvider(
  audience: string
): TelemetryHeaderProvider {
  let clientPromise: Promise<IdTokenClient> | undefined;
  return async () => {
    clientPromise ??= new GoogleAuth().getIdTokenClient(audience);
    const client = await clientPromise;
    const headers = await client.getRequestHeaders();
    const authorization = headers['Authorization'] ?? headers['authorization'];
    const result: Record<string, string> = {};
    if (typeof authorization === 'string') {
      result['Authorization'] = authorization;
    }
    return result;
  };
}

function createHeaderProvider(config: TelemetryRuntimeConfig): TelemetryHeaderProvider {
  if (config.collectorAuth === 'none') {
    return async () => ({});
  }
  const audience = config.collectorAudience ?? new URL(config.collectorUrl ?? '').origin;
  return googleAuthHeaderProvider(audience);
}

function sanitizeOptionsForApi(config: TelemetryRuntimeConfig): SanitizeOtlpOptions {
  return {
    mode: config.collectorAuth === 'none' ? 'local' : 'hosted',
    expectedService: 'brad-os-api',
    defaultDeploymentEnvironment: config.deploymentEnvironment,
  };
}

function registerContextManager(): void {
  if (contextManagerRegistered) return;
  contextManagerRegistered = context.setGlobalContextManager(
    new AsyncLocalStorageContextManager()
  );
}

function disableGlobalProviders(): void {
  trace.disable();
  metrics.disable();
  otelLogs.disable();
}

export function initializeTelemetry(
  config: TelemetryRuntimeConfig,
  options: InitializeTelemetryOptions = {}
): TelemetryRuntimeController {
  if (activeRuntimeController !== undefined) {
    disableGlobalProviders();
    void activeRuntimeController.shutdown(0);
    activeRuntimeController = undefined;
    activeRuntime = undefined;
    activeSink = noopSink;
  }

  if (!config.enabled || config.collectorUrl === undefined) {
    const controller: TelemetryRuntimeController = {
      config,
      exporter: undefined,
      shutdown: async () => undefined,
    };
    activeRuntimeController = controller;
    return controller;
  }

  registerContextManager();
  const exporter = new BoundedOtlpExporter({
    collectorUrl: config.collectorUrl,
    getHeaders:
      options.getHeaders ?? createHeaderProvider(config),
    queue: options.queue,
    fetchImpl: options.fetchImpl,
    now: options.now,
  });
  const resource = resourceFromAttributes({
    'service.name': 'brad-os-api',
    'service.version': config.serviceVersion,
    'deployment.environment.name': config.deploymentEnvironment,
    ...(config.apiEnvironment !== undefined
      ? { 'brados.api.environment': config.apiEnvironment }
      : {}),
  });
  const state = {} as RuntimeState;
  const tracerProvider = new BasicTracerProvider({
    resource,
    sampler: new ParentBasedSampler({ root: new AlwaysOnSampler() }),
    spanProcessors: [new SimpleSpanProcessor(new RuntimeSpanExporter(state))],
  });
  const loggerProvider = new LoggerProvider({
    resource,
    processors: [
      new SimpleLogRecordProcessor({ exporter: new RuntimeLogRecordExporter(state) }),
    ],
  });
  const meterProvider = new MeterProvider({
    resource,
    readers: [
      new PeriodicExportingMetricReader({
        exporter: new RuntimeMetricExporter(state),
        exportIntervalMillis: options.metricExportIntervalMs ?? 15_000,
        exportTimeoutMillis: 2_000,
      }),
    ],
  });
  state.config = config;
  state.exporter = exporter;
  state.tracerProvider = tracerProvider;
  state.loggerProvider = loggerProvider;
  state.meterProvider = meterProvider;
  state.tracer = tracerProvider.getTracer(
    INSTRUMENTATION_NAME,
    INSTRUMENTATION_VERSION
  );
  state.otelLogger = loggerProvider.getLogger(
    INSTRUMENTATION_NAME,
    INSTRUMENTATION_VERSION
  );
  state.counters = new Map();
  state.histograms = new Map();
  state.sanitizeOptions = sanitizeOptionsForApi(config);

  trace.setGlobalTracerProvider(tracerProvider);
  otelLogs.setGlobalLoggerProvider(loggerProvider);
  metrics.setGlobalMeterProvider(meterProvider);
  activeRuntime = state;
  activeSink = new RuntimeTelemetrySink(state);

  const controller: TelemetryRuntimeController = {
    config,
    exporter,
    shutdown: async (timeoutMs = 2_000) => {
      await Promise.allSettled([
        state.tracerProvider.forceFlush(),
        state.loggerProvider.forceFlush(),
        state.meterProvider.forceFlush(),
      ]);
      await Promise.allSettled([
        state.tracerProvider.shutdown(),
        state.loggerProvider.shutdown(),
        state.meterProvider.shutdown(),
      ]);
      await state.exporter.shutdown(timeoutMs);
      if (activeRuntimeController === controller) {
        activeRuntime = undefined;
        activeRuntimeController = undefined;
        activeSink = noopSink;
        disableGlobalProviders();
      }
    },
  };
  activeRuntimeController = controller;
  return controller;
}

export async function shutdownTelemetry(timeoutMs = 2_000): Promise<void> {
  const controller = activeRuntimeController;
  activeSink = noopSink;
  if (controller !== undefined) {
    await controller.shutdown(timeoutMs);
  } else {
    activeRuntime = undefined;
    disableGlobalProviders();
  }
}

export function getActiveTelemetry(): TelemetrySink {
  return activeSink;
}

export function getActiveTelemetryConfig(): TelemetryRuntimeConfig | undefined {
  return activeRuntime?.config;
}

export function getActiveTelemetryExporter(): BoundedOtlpExporter | undefined {
  return activeRuntime?.exporter;
}

export function getTelemetryExporterStats(): TelemetryExporterStats | undefined {
  return activeRuntime?.exporter.getStats();
}

export function forwardSanitizedOtlp(
  signal: TelemetrySignal,
  payload: Record<string, unknown>
): boolean {
  if (activeRuntime === undefined) return false;
  return activeRuntime.exporter.enqueue(signal, JSON.stringify(payload));
}

export function activeTraceHeaders(): { traceparent?: string; tracestate?: string } {
  const span = trace.getSpan(context.active());
  if (span === undefined || !span.isRecording()) return {};
  const spanContext = span.spanContext();
  if (!isSpanContextValid(spanContext)) return {};
  const traceparent = formatTraceParent({
    traceId: spanContext.traceId,
    spanId: spanContext.spanId,
    traceFlags: (spanContext.traceFlags & 0xff).toString(16).padStart(2, '0'),
    traceState: undefined,
  });
  const tracestate = sanitizeTraceState(spanContext.traceState?.serialize());
  return {
    traceparent,
    ...(tracestate !== undefined ? { tracestate } : {}),
  };
}

export async function runWithTelemetrySpan<T>(
  descriptor: TelemetrySpanDescriptor,
  callback: (span: TelemetrySpanHandle) => Promise<T>
): Promise<T> {
  if (activeRuntime === undefined) {
    return callback(noopSpanHandle);
  }
  const parentContext = parentContextFor(descriptor);
  const rawSpan = activeRuntime.tracer.startSpan(
    descriptor.name,
    {
      kind: spanKindFromDescriptor(descriptor.kind),
      attributes: safeAttributes(descriptor.attributes),
    },
    parentContext
  );
  const handle = makeSpanHandle(rawSpan);
  try {
    return await context.with(trace.setSpan(parentContext, rawSpan), () =>
      callback(handle)
    );
  } finally {
    handle.end();
  }
}

export function withTelemetrySpanContext<T>(
  descriptor: TelemetrySpanDescriptor,
  callback: (
    span: TelemetrySpanHandle,
    traceContext: TelemetryTraceContext | undefined
  ) => T
): T {
  if (activeRuntime === undefined) {
    return callback(noopSpanHandle, undefined);
  }
  const parentContext = parentContextFor(descriptor);
  const rawSpan = activeRuntime.tracer.startSpan(
    descriptor.name,
    {
      kind: spanKindFromDescriptor(descriptor.kind),
      attributes: safeAttributes(descriptor.attributes),
    },
    parentContext
  );
  const spanContext = rawSpan.spanContext();
  const traceContext: TelemetryTraceContext = {
    traceId: spanContext.traceId,
    spanId: spanContext.spanId,
  };
  return context.with(trace.setSpan(parentContext, rawSpan), () =>
    callback(makeSpanHandle(rawSpan), traceContext)
  );
}

export function isRecordingTelemetryEnabled(): boolean {
  return activeRuntime !== undefined;
}
