import {
  TELEMETRY_LOCAL_ONLY_RESOURCE_ATTRIBUTE_KEYS,
  TELEMETRY_RESOURCE_ATTRIBUTE_KEYS,
  TELEMETRY_DEPLOYMENT_ENVIRONMENTS,
  type TelemetryApiEnvironment,
  type TelemetryDeploymentEnvironment,
  type TelemetryService,
  type TelemetrySignal,
} from '../../types/telemetry.js';
import {
  otlpLogsPayloadSchema,
  otlpMetricsPayloadSchema,
  otlpTracesPayloadSchema,
} from '../../schemas/telemetry.schema.js';
import {
  TelemetryPayloadError,
  isAllowedEventNameForService,
  isAllowedMetricNameForService,
  isAllowedService,
  isAllowedSpanNameForService,
  sanitizeTraceState,
  validateTelemetryAttribute,
} from './contract.js';

const resourceIdentifierPattern = /^[A-Za-z0-9._@:+-]{1,64}$/;
const qaSessionPattern = /^[a-z0-9-]{1,64}$/;
const simulatorNamePattern = /^[A-Za-z0-9 ()._-]{1,64}$/;
const durationMetricNames = new Set([
  'brad.api.request.duration',
  'brad.cli.command.duration',
  'brad.ios.ux.launch.usable',
  'brad.ios.ux.today.first_data',
  'brad.ios.ux.today.last_data',
  'brad.ios.ux.today.settled',
]);

type SanitizerMode = 'hosted' | 'local';

export interface SanitizeOtlpOptions {
  mode: SanitizerMode;
  expectedService?: TelemetryService;
  apiEnvironment?: TelemetryApiEnvironment;
  defaultDeploymentEnvironment: TelemetryDeploymentEnvironment;
  qaSessionId?: string;
}

export interface SanitizedOtlpPayload {
  payload: Record<string, unknown>;
  recordCount: number;
  service: TelemetryService;
}

type RawAttribute = {
  key: string;
  value: {
    stringValue?: string;
    boolValue?: boolean;
    intValue?: string | number;
    doubleValue?: number;
  };
};

type CleanAttribute = {
  key: string;
  value: Record<string, string | number | boolean>;
};

function scalarFromRawAttribute(attribute: RawAttribute): string | number | boolean {
  const value = attribute.value;
  if (value.stringValue !== undefined) return value.stringValue;
  if (value.boolValue !== undefined) return value.boolValue;
  if (value.intValue !== undefined) {
    if (typeof value.intValue === 'number') return value.intValue;
    return Number.parseInt(value.intValue, 10);
  }
  if (value.doubleValue !== undefined) return value.doubleValue;
  throw new TelemetryPayloadError('attribute_type_invalid', 'Unsupported OTLP attribute type');
}

function cleanAttributes(attributes: RawAttribute[] | undefined): CleanAttribute[] {
  if (attributes === undefined) return [];
  const seen = new Set<string>();
  const result: CleanAttribute[] = [];
  for (const attribute of attributes) {
    if (seen.has(attribute.key)) {
      throw new TelemetryPayloadError('duplicate_attribute', 'Duplicate telemetry attribute');
    }
    seen.add(attribute.key);
    const scalar = scalarFromRawAttribute(attribute);
    const validated = validateTelemetryAttribute(attribute.key, scalar);
    const encoded: Record<string, string | number | boolean> =
      typeof validated.value === 'number'
        ? { intValue: validated.value }
        : typeof validated.value === 'boolean'
          ? { boolValue: validated.value }
          : { stringValue: validated.value };
    result.push({ key: validated.key, value: encoded });
  }
  return result;
}

function cleanResource(
  resource:
    | {
        attributes?: RawAttribute[];
        droppedAttributesCount?: number;
      }
    | undefined,
  options: SanitizeOtlpOptions,
  fallbackService: TelemetryService | undefined
): { service: TelemetryService; attributes: CleanAttribute[] } {
  const allowed = new Set<string>([
    ...TELEMETRY_RESOURCE_ATTRIBUTE_KEYS,
    ...(options.mode === 'local' ? TELEMETRY_LOCAL_ONLY_RESOURCE_ATTRIBUTE_KEYS : []),
  ]);
  let service: TelemetryService | undefined = options.expectedService;
  let serviceVersion: string | undefined;
  let deploymentEnvironment: TelemetryDeploymentEnvironment | undefined;
  let apiEnvironment: TelemetryApiEnvironment | undefined;
  const passthrough: CleanAttribute[] = [];
  const local: CleanAttribute[] = [];

  for (const attribute of resource?.attributes ?? []) {
    if (!allowed.has(attribute.key)) {
      throw new TelemetryPayloadError('resource_attribute_not_allowed', 'Telemetry resource attribute is not allowed');
    }
    const scalar = scalarFromRawAttribute(attribute);
    if (typeof scalar !== 'string') {
      throw new TelemetryPayloadError('resource_attribute_invalid', 'Telemetry resource attribute must be a string');
    }
    switch (attribute.key) {
      case 'service.name': {
        if (options.expectedService === undefined && !isAllowedService(scalar)) {
          throw new TelemetryPayloadError('service_invalid', 'Telemetry service is not allowlisted');
        }
        if (options.expectedService === undefined) {
          service = scalar as TelemetryService;
        }
        break;
      }
      case 'service.version':
        if (!resourceIdentifierPattern.test(scalar)) {
          throw new TelemetryPayloadError('service_version_invalid', 'Telemetry service version is invalid');
        }
        serviceVersion = scalar;
        break;
      case 'deployment.environment.name':
        if (!(TELEMETRY_DEPLOYMENT_ENVIRONMENTS as readonly string[]).includes(scalar)) {
          throw new TelemetryPayloadError('environment_invalid', 'Telemetry deployment environment is invalid');
        }
        deploymentEnvironment = scalar as TelemetryDeploymentEnvironment;
        break;
      case 'brados.api.environment':
        if (scalar !== 'dev' && scalar !== 'prod') {
          throw new TelemetryPayloadError('environment_invalid', 'Telemetry API environment is invalid');
        }
        apiEnvironment = scalar;
        break;
      case 'telemetry.sdk.name':
      case 'telemetry.sdk.language':
      case 'telemetry.sdk.version':
        if (!resourceIdentifierPattern.test(scalar)) {
          throw new TelemetryPayloadError('resource_attribute_invalid', 'Telemetry SDK attribute is invalid');
        }
        passthrough.push({ key: attribute.key, value: { stringValue: scalar } });
        break;
      case 'brad.qa.session_id':
        if (!qaSessionPattern.test(scalar)) {
          throw new TelemetryPayloadError('qa_session_invalid', 'QA session identifier is invalid');
        }
        if (options.mode === 'local') {
          local.push({ key: attribute.key, value: { stringValue: scalar } });
        }
        break;
      case 'simulator.udid':
        if (!resourceIdentifierPattern.test(scalar)) {
          throw new TelemetryPayloadError('simulator_invalid', 'Simulator identifier is invalid');
        }
        if (options.mode === 'local') {
          local.push({ key: attribute.key, value: { stringValue: scalar } });
        }
        break;
      case 'simulator.name':
        if (!simulatorNamePattern.test(scalar)) {
          throw new TelemetryPayloadError('simulator_invalid', 'Simulator name is invalid');
        }
        if (options.mode === 'local') {
          local.push({ key: attribute.key, value: { stringValue: scalar } });
        }
        break;
      default:
        throw new TelemetryPayloadError('resource_attribute_not_allowed', 'Telemetry resource attribute is not allowed');
    }
  }

  const resolvedService = service ?? fallbackService;
  if (resolvedService === undefined) {
    throw new TelemetryPayloadError('service_missing', 'Telemetry service identity is missing');
  }
  if (options.expectedService !== undefined && resolvedService !== options.expectedService) {
    throw new TelemetryPayloadError('service_invalid', 'Telemetry service identity does not match');
  }

  const attributes: CleanAttribute[] = [
    { key: 'service.name', value: { stringValue: resolvedService } },
    {
      key: 'service.version',
      value: { stringValue: serviceVersion ?? 'unknown' },
    },
    {
      key: 'deployment.environment.name',
      value: {
        stringValue:
          deploymentEnvironment ?? options.defaultDeploymentEnvironment,
      },
    },
  ];
  if (options.mode === 'hosted' && options.apiEnvironment !== undefined) {
    attributes.push({
      key: 'brados.api.environment',
      value: { stringValue: options.apiEnvironment },
    });
  } else if (apiEnvironment !== undefined) {
    attributes.push({
      key: 'brados.api.environment',
      value: { stringValue: apiEnvironment },
    });
  }
  attributes.push(...passthrough);
  if (options.mode === 'local') {
    const localKeys = new Set(local.map((entry) => entry.key));
    if (!localKeys.has('brad.qa.session_id') && options.qaSessionId !== undefined) {
      if (!qaSessionPattern.test(options.qaSessionId)) {
        throw new TelemetryPayloadError('qa_session_invalid', 'QA session identifier is invalid');
      }
      local.push({
        key: 'brad.qa.session_id',
        value: { stringValue: options.qaSessionId },
      });
    }
    attributes.push(...local);
  }
  return { service: resolvedService, attributes };
}

function normalizeUnixNano(value: string | number): string {
  if (typeof value === 'number') {
    if (!Number.isFinite(value) || value < 0) {
      throw new TelemetryPayloadError('timestamp_invalid', 'Telemetry timestamp is invalid');
    }
    return String(Math.trunc(value));
  }
  if (!/^\d{1,25}$/.test(value)) {
    throw new TelemetryPayloadError('timestamp_invalid', 'Telemetry timestamp is invalid');
  }
  return value;
}

function cleanScope(scope: { name?: string; version?: string } | undefined): Record<string, unknown> {
  const name = scope?.name;
  const version = scope?.version;
  if (name !== undefined && !resourceIdentifierPattern.test(name)) {
    throw new TelemetryPayloadError('scope_invalid', 'Telemetry instrumentation scope is invalid');
  }
  if (version !== undefined && version !== '' && !resourceIdentifierPattern.test(version)) {
    throw new TelemetryPayloadError('scope_invalid', 'Telemetry instrumentation scope is invalid');
  }
  return {
    ...(name !== undefined ? { name } : {}),
    ...(version !== undefined ? { version } : {}),
  };
}

function cleanLink(link: {
  traceId: string;
  spanId: string;
  traceState?: string;
  attributes?: RawAttribute[];
  droppedAttributesCount?: number;
}): Record<string, unknown> {
  const traceState = sanitizeTraceState(link.traceState);
  const attributes = cleanAttributes(link.attributes);
  return {
    traceId: link.traceId,
    spanId: link.spanId,
    ...(traceState !== undefined ? { traceState } : {}),
    ...(attributes.length > 0 ? { attributes } : {}),
  };
}

function sanitizeTraces(
  raw: unknown,
  options: SanitizeOtlpOptions
): SanitizedOtlpPayload {
  const parsed = otlpTracesPayloadSchema.safeParse(raw);
  if (!parsed.success) {
    throw new TelemetryPayloadError('schema_invalid', 'Traces payload does not match the allowlisted schema');
  }
  let recordCount = 0;
  let resolvedService = options.expectedService;
  const resourceSpans: Record<string, unknown>[] = [];
  for (const rawResourceSpan of parsed.data.resourceSpans) {
    const resource = cleanResource(rawResourceSpan.resource, options, resolvedService);
    if (resolvedService === undefined) resolvedService = resource.service;
    const scopeSpans: Record<string, unknown>[] = [];
    for (const rawScope of rawResourceSpan.scopeSpans) {
      const spans: Record<string, unknown>[] = [];
      for (const rawSpan of rawScope.spans) {
        if (!isAllowedSpanNameForService(resource.service, rawSpan.name)) {
          throw new TelemetryPayloadError('span_name_not_allowed', 'Telemetry span name is not allowlisted');
        }
        const events = (rawSpan.events ?? []).map((event) => {
          if (!isAllowedEventNameForService(resource.service, event.name)) {
            throw new TelemetryPayloadError('event_name_not_allowed', 'Telemetry span event name is not allowlisted');
          }
          const time = event.timeUnixNano === undefined ? undefined : normalizeUnixNano(event.timeUnixNano);
          return {
            name: event.name,
            ...(time !== undefined ? { timeUnixNano: time } : {}),
            attributes: cleanAttributes(event.attributes),
          };
        });
        const links = (rawSpan.links ?? []).map(cleanLink);
        spans.push({
          traceId: rawSpan.traceId,
          spanId: rawSpan.spanId,
          ...(rawSpan.parentSpanId !== undefined ? { parentSpanId: rawSpan.parentSpanId } : {}),
          name: rawSpan.name,
          kind: rawSpan.kind ?? 1,
          startTimeUnixNano: normalizeUnixNano(rawSpan.startTimeUnixNano),
          endTimeUnixNano: normalizeUnixNano(rawSpan.endTimeUnixNano),
          attributes: cleanAttributes(rawSpan.attributes),
          ...(rawSpan.flags !== undefined ? { flags: rawSpan.flags } : {}),
          ...(events.length > 0 ? { events } : {}),
          ...(links.length > 0 ? { links } : {}),
          ...(rawSpan.status !== undefined ? { status: { code: rawSpan.status.code ?? 0 } } : {}),
        });
        recordCount += 1;
      }
      scopeSpans.push({
        scope: cleanScope(rawScope.scope),
        spans,
      });
    }
    resourceSpans.push({
      resource: { attributes: resource.attributes },
      scopeSpans,
    });
  }
  if (resolvedService === undefined) {
    throw new TelemetryPayloadError('service_missing', 'Telemetry service identity is missing');
  }
  return {
    payload: { resourceSpans },
    recordCount,
    service: resolvedService,
  };
}

function sanitizeLogs(raw: unknown, options: SanitizeOtlpOptions): SanitizedOtlpPayload {
  const parsed = otlpLogsPayloadSchema.safeParse(raw);
  if (!parsed.success) {
    throw new TelemetryPayloadError('schema_invalid', 'Logs payload does not match the allowlisted schema');
  }
  let recordCount = 0;
  let resolvedService = options.expectedService;
  const resourceLogs: Record<string, unknown>[] = [];
  for (const rawResourceLog of parsed.data.resourceLogs) {
    const resource = cleanResource(rawResourceLog.resource, options, resolvedService);
    if (resolvedService === undefined) resolvedService = resource.service;
    const scopeLogs: Record<string, unknown>[] = [];
    for (const rawScope of rawResourceLog.scopeLogs) {
      const logRecords: Record<string, unknown>[] = [];
      for (const rawRecord of rawScope.logRecords) {
        const bodyName = rawRecord.body?.stringValue;
        if (bodyName === undefined || !isAllowedEventNameForService(resource.service, bodyName)) {
          throw new TelemetryPayloadError('event_name_not_allowed', 'Telemetry log event name is not allowlisted');
        }
        if (
          rawRecord.eventName !== undefined &&
          !isAllowedEventNameForService(resource.service, rawRecord.eventName)
        ) {
          throw new TelemetryPayloadError('event_name_not_allowed', 'Telemetry log event name is not allowlisted');
        }
        logRecords.push({
          timeUnixNano: normalizeUnixNano(rawRecord.timeUnixNano),
          ...(rawRecord.observedTimeUnixNano !== undefined
            ? { observedTimeUnixNano: normalizeUnixNano(rawRecord.observedTimeUnixNano) }
            : {}),
          severityText: rawRecord.severityText ?? 'INFO',
          ...(rawRecord.severityNumber !== undefined
            ? { severityNumber: rawRecord.severityNumber }
            : {}),
          body: { stringValue: bodyName },
          attributes: cleanAttributes(rawRecord.attributes),
          ...(rawRecord.traceId !== undefined ? { traceId: rawRecord.traceId } : {}),
          ...(rawRecord.spanId !== undefined ? { spanId: rawRecord.spanId } : {}),
          ...(rawRecord.eventName !== undefined ? { eventName: rawRecord.eventName } : {}),
          ...(rawRecord.flags !== undefined ? { flags: rawRecord.flags } : {}),
        });
        recordCount += 1;
      }
      scopeLogs.push({
        scope: cleanScope(rawScope.scope),
        logRecords,
      });
    }
    resourceLogs.push({
      resource: { attributes: resource.attributes },
      scopeLogs,
    });
  }
  if (resolvedService === undefined) {
    throw new TelemetryPayloadError('service_missing', 'Telemetry service identity is missing');
  }
  return {
    payload: { resourceLogs },
    recordCount,
    service: resolvedService,
  };
}

function normalizeMetricValue(
  point: { asInt?: string | number; asDouble?: number }
): { asInt: string } | { asDouble: number } {
  if (point.asDouble !== undefined) return { asDouble: point.asDouble };
  if (point.asInt === undefined) {
    throw new TelemetryPayloadError('metric_value_invalid', 'Metric point is missing a value');
  }
  return { asInt: typeof point.asInt === 'number' ? String(point.asInt) : point.asInt };
}

function sanitizeMetrics(raw: unknown, options: SanitizeOtlpOptions): SanitizedOtlpPayload {
  const parsed = otlpMetricsPayloadSchema.safeParse(raw);
  if (!parsed.success) {
    throw new TelemetryPayloadError('schema_invalid', 'Metrics payload does not match the allowlisted schema');
  }
  let recordCount = 0;
  let resolvedService = options.expectedService;
  const resourceMetrics: Record<string, unknown>[] = [];
  for (const rawResourceMetric of parsed.data.resourceMetrics) {
    const resource = cleanResource(rawResourceMetric.resource, options, resolvedService);
    if (resolvedService === undefined) resolvedService = resource.service;
    const scopeMetrics: Record<string, unknown>[] = [];
    for (const rawScope of rawResourceMetric.scopeMetrics) {
      const metrics: Record<string, unknown>[] = [];
      for (const rawMetric of rawScope.metrics) {
        if (!isAllowedMetricNameForService(resource.service, rawMetric.name)) {
          throw new TelemetryPayloadError('metric_name_not_allowed', 'Telemetry metric name is not allowlisted');
        }
        if (rawMetric.description !== undefined && rawMetric.description !== '') {
          throw new TelemetryPayloadError('metric_description_not_allowed', 'Telemetry metric description is not allowed');
        }
        const durationMetric = durationMetricNames.has(rawMetric.name);
        if (durationMetric && rawMetric.histogram === undefined) {
          throw new TelemetryPayloadError('metric_kind_invalid', 'Duration telemetry must be a histogram');
        }
        if (!durationMetric && rawMetric.sum === undefined) {
          throw new TelemetryPayloadError('metric_kind_invalid', 'Counter telemetry must be a sum');
        }
        if (rawMetric.unit !== undefined && rawMetric.unit !== '' && rawMetric.unit !== '1' && rawMetric.unit !== 'ms') {
          throw new TelemetryPayloadError('metric_unit_invalid', 'Telemetry metric unit is not allowed');
        }
        if (durationMetric && rawMetric.unit !== 'ms' && rawMetric.unit !== undefined && rawMetric.unit !== '') {
          throw new TelemetryPayloadError('metric_unit_invalid', 'Duration telemetry must use milliseconds');
        }
        const normalizedMetric: Record<string, unknown> = {
          name: rawMetric.name,
          unit: durationMetric ? 'ms' : rawMetric.unit === '1' ? '1' : '',
        };
        if (rawMetric.sum !== undefined) {
          const dataPoints = rawMetric.sum.dataPoints.map((point) => ({
            attributes: cleanAttributes(point.attributes),
            ...(point.startTimeUnixNano !== undefined
              ? { startTimeUnixNano: normalizeUnixNano(point.startTimeUnixNano) }
              : {}),
            timeUnixNano: normalizeUnixNano(point.timeUnixNano),
            ...normalizeMetricValue(point),
          }));
          recordCount += dataPoints.length;
          normalizedMetric['sum'] = {
            aggregationTemporality: rawMetric.sum.aggregationTemporality ?? 1,
            isMonotonic: rawMetric.sum.isMonotonic ?? true,
            dataPoints,
          };
        }
        if (rawMetric.histogram !== undefined) {
          const dataPoints = rawMetric.histogram.dataPoints.map((point) => {
            const count = typeof point.count === 'number' ? point.count : Number.parseInt(point.count, 10);
            const bucketCounts = point.bucketCounts?.map((entry) =>
              typeof entry === 'number' ? String(entry) : entry
            );
            if (
              point.explicitBounds !== undefined &&
              bucketCounts !== undefined &&
              bucketCounts.length > point.explicitBounds.length + 1
            ) {
              throw new TelemetryPayloadError('metric_histogram_invalid', 'Histogram bucket counts are invalid');
            }
            return {
              attributes: cleanAttributes(point.attributes),
              ...(point.startTimeUnixNano !== undefined
                ? { startTimeUnixNano: normalizeUnixNano(point.startTimeUnixNano) }
                : {}),
              timeUnixNano: normalizeUnixNano(point.timeUnixNano),
              count: String(count),
              ...(point.sum !== undefined ? { sum: point.sum } : {}),
              ...(point.min !== undefined ? { min: point.min } : {}),
              ...(point.max !== undefined ? { max: point.max } : {}),
              ...(bucketCounts !== undefined ? { bucketCounts } : {}),
              ...(point.explicitBounds !== undefined ? { explicitBounds: point.explicitBounds } : {}),
            };
          });
          recordCount += dataPoints.length;
          normalizedMetric['histogram'] = {
            aggregationTemporality: rawMetric.histogram.aggregationTemporality ?? 1,
            dataPoints,
          };
        }
        metrics.push(normalizedMetric);
      }
      scopeMetrics.push({
        scope: cleanScope(rawScope.scope),
        metrics,
      });
    }
    resourceMetrics.push({
      resource: { attributes: resource.attributes },
      scopeMetrics,
    });
  }
  if (resolvedService === undefined) {
    throw new TelemetryPayloadError('service_missing', 'Telemetry service identity is missing');
  }
  return {
    payload: { resourceMetrics },
    recordCount,
    service: resolvedService,
  };
}

export function sanitizeOtlpPayload(
  signal: TelemetrySignal,
  raw: unknown,
  options: SanitizeOtlpOptions
): SanitizedOtlpPayload {
  switch (signal) {
    case 'traces':
      return sanitizeTraces(raw, options);
    case 'logs':
      return sanitizeLogs(raw, options);
    case 'metrics':
      return sanitizeMetrics(raw, options);
  }
}
