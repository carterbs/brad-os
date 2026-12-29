import { z } from 'zod';
import {
  TELEMETRY_DEPLOYMENT_ENVIRONMENTS,
  TELEMETRY_EVENT_NAMES,
  TELEMETRY_METRIC_NAMES,
  TELEMETRY_SERVICES,
  TELEMETRY_SPAN_NAMES,
  type TelemetryEventName,
  type TelemetryMetricName,
  type TelemetryService,
  type TelemetrySpanName,
} from '../types/telemetry.js';

export const TELEMETRY_MAX_BODY_BYTES = 256 * 1024;
export const TELEMETRY_MAX_ATTRIBUTES = 32;
export const TELEMETRY_MAX_RESOURCE_ATTRIBUTES = 16;
export const TELEMETRY_MAX_SCOPES = 8;
export const TELEMETRY_MAX_RECORDS_PER_SIGNAL = 200;
export const TELEMETRY_MAX_SCOPE_RECORDS = 200;
export const TELEMETRY_MAX_SPAN_EVENTS = 8;
export const TELEMETRY_MAX_SPAN_LINKS = 8;
export const TELEMETRY_MAX_METRIC_POINTS = 200;

const traceIdSchema = z.string().regex(/^[a-f0-9]{32}$/, 'Invalid trace ID');
const spanIdSchema = z.string().regex(/^[a-f0-9]{16}$/, 'Invalid span ID');
const unixNanoSchema = z.union([
  z.string().regex(/^\d{1,25}$/, 'Invalid Unix nanoseconds'),
  z.number().int().nonnegative().finite(),
]);
const droppedCountSchema = z.number().int().min(0).max(100_000);
const traceStateSchema = z
  .string()
  .max(512)
  .regex(/^[a-z0-9_*/-]+=[ -~]*$/, 'Invalid trace state');
const attributeKeySchema = z
  .string()
  .min(1)
  .max(128)
  .regex(/^[a-z][a-z0-9._-]*$/, 'Invalid attribute key');
const intValueSchema = z.union([
  z.string().regex(/^-?\d{1,20}$/, 'Invalid integer attribute'),
  z.number().int().finite(),
]);

const anyValueSchema = z
  .object({
    stringValue: z.string().max(256).optional(),
    boolValue: z.boolean().optional(),
    intValue: intValueSchema.optional(),
    doubleValue: z.number().finite().optional(),
  })
  .strict()
  .superRefine((value, context) => {
    const defined = Object.values(value).filter(
      (entry) => entry !== undefined
    ).length;
    if (defined !== 1) {
      context.addIssue({
        code: z.ZodIssueCode.custom,
        message: 'An OTLP attribute must contain exactly one value',
      });
    }
  });

const attributeSchema = z
  .object({
    key: attributeKeySchema,
    value: anyValueSchema,
  })
  .strict();

const attributesSchema = z
  .array(attributeSchema)
  .max(TELEMETRY_MAX_ATTRIBUTES);

export const otlpResourceSchema = z
  .object({
    attributes: z
      .array(attributeSchema)
      .max(TELEMETRY_MAX_RESOURCE_ATTRIBUTES)
      .optional(),
    droppedAttributesCount: droppedCountSchema.optional(),
  })
  .strict();

const scopeSchema = z
  .object({
    name: z.string().max(128).optional(),
    version: z.string().max(64).optional(),
    attributes: attributesSchema.optional(),
    droppedAttributesCount: droppedCountSchema.optional(),
  })
  .strict();

const spanEventSchema = z
  .object({
    timeUnixNano: unixNanoSchema.optional(),
    name: z.string().min(1).max(64),
    attributes: attributesSchema.optional(),
    droppedAttributesCount: droppedCountSchema.optional(),
  })
  .strict();

const spanLinkSchema = z
  .object({
    traceId: traceIdSchema,
    spanId: spanIdSchema,
    traceState: traceStateSchema.optional(),
    attributes: attributesSchema.optional(),
    droppedAttributesCount: droppedCountSchema.optional(),
  })
  .strict();

const spanStatusSchema = z
  .object({
    code: z.number().int().min(0).max(2).optional(),
  })
  .strict();

const spanSchema = z
  .object({
    traceId: traceIdSchema,
    spanId: spanIdSchema,
    traceState: traceStateSchema.optional(),
    parentSpanId: spanIdSchema.optional(),
    flags: z.number().int().min(0).max(65_535).optional(),
    name: z.string().min(1).max(64),
    kind: z.number().int().min(0).max(5).optional(),
    startTimeUnixNano: unixNanoSchema,
    endTimeUnixNano: unixNanoSchema,
    attributes: attributesSchema.optional(),
    droppedAttributesCount: droppedCountSchema.optional(),
    events: z
      .array(spanEventSchema)
      .max(TELEMETRY_MAX_SPAN_EVENTS)
      .optional(),
    droppedEventsCount: droppedCountSchema.optional(),
    links: z
      .array(spanLinkSchema)
      .max(TELEMETRY_MAX_SPAN_LINKS)
      .optional(),
    droppedLinksCount: droppedCountSchema.optional(),
    status: spanStatusSchema.optional(),
  })
  .strict();

const scopeSpansSchema = z
  .object({
    scope: scopeSchema.optional(),
    spans: z
      .array(spanSchema)
      .max(TELEMETRY_MAX_SCOPE_RECORDS),
    schemaUrl: z.string().max(256).optional(),
  })
  .strict();

const resourceSpansSchema = z
  .object({
    resource: otlpResourceSchema.optional(),
    scopeSpans: z.array(scopeSpansSchema).max(TELEMETRY_MAX_SCOPES),
    schemaUrl: z.string().max(256).optional(),
  })
  .strict();

export const otlpTracesPayloadSchema = z
  .object({
    resourceSpans: z
      .array(resourceSpansSchema)
      .max(TELEMETRY_MAX_RECORDS_PER_SIGNAL),
  })
  .strict();

const logRecordSchema = z
  .object({
    timeUnixNano: unixNanoSchema,
    observedTimeUnixNano: unixNanoSchema.optional(),
    severityNumber: z.number().int().min(0).max(24).optional(),
    severityText: z.enum(['INFO', 'WARN', 'ERROR']).optional(),
    body: anyValueSchema.optional(),
    attributes: attributesSchema.optional(),
    droppedAttributesCount: droppedCountSchema.optional(),
    traceId: traceIdSchema.optional(),
    spanId: spanIdSchema.optional(),
    eventName: z.string().min(1).max(64).optional(),
    flags: z.number().int().min(0).max(65_535).optional(),
  })
  .strict();

const scopeLogsSchema = z
  .object({
    scope: scopeSchema.optional(),
    logRecords: z
      .array(logRecordSchema)
      .max(TELEMETRY_MAX_SCOPE_RECORDS),
    schemaUrl: z.string().max(256).optional(),
  })
  .strict();

const resourceLogsSchema = z
  .object({
    resource: otlpResourceSchema.optional(),
    scopeLogs: z.array(scopeLogsSchema).max(TELEMETRY_MAX_SCOPES),
    schemaUrl: z.string().max(256).optional(),
  })
  .strict();

export const otlpLogsPayloadSchema = z
  .object({
    resourceLogs: z
      .array(resourceLogsSchema)
      .max(TELEMETRY_MAX_RECORDS_PER_SIGNAL),
  })
  .strict();

const metricAttributeSchema = attributeSchema;
const metricAttributesSchema = z
  .array(metricAttributeSchema)
  .max(TELEMETRY_MAX_ATTRIBUTES);

const numberDataPointSchema = z
  .object({
    attributes: metricAttributesSchema.optional(),
    startTimeUnixNano: unixNanoSchema.optional(),
    timeUnixNano: unixNanoSchema,
    asInt: intValueSchema.optional(),
    asDouble: z.number().finite().optional(),
  })
  .strict()
  .superRefine((point, context) => {
    if ((point.asInt === undefined) === (point.asDouble === undefined)) {
      context.addIssue({
        code: z.ZodIssueCode.custom,
        message: 'A metric point must contain exactly one value',
      });
    }
  });

const histogramDataPointSchema = z
  .object({
    attributes: metricAttributesSchema.optional(),
    startTimeUnixNano: unixNanoSchema.optional(),
    timeUnixNano: unixNanoSchema,
    count: z.union([
      z.string().regex(/^\d{1,20}$/, 'Invalid histogram count'),
      z.number().int().nonnegative().finite(),
    ]),
    sum: z.number().finite().optional(),
    min: z.number().finite().optional(),
    max: z.number().finite().optional(),
    bucketCounts: z
      .array(
        z.union([
          z.string().regex(/^\d{1,20}$/, 'Invalid bucket count'),
          z.number().int().nonnegative().finite(),
        ])
      )
      .max(65)
      .optional(),
    explicitBounds: z.array(z.number().finite()).max(64).optional(),
  })
  .strict();

const sumMetricSchema = z
  .object({
    aggregationTemporality: z.number().int().min(0).max(2).optional(),
    isMonotonic: z.boolean().optional(),
    dataPoints: z
      .array(numberDataPointSchema)
      .max(TELEMETRY_MAX_METRIC_POINTS),
  })
  .strict();

const gaugeMetricSchema = z
  .object({
    dataPoints: z
      .array(numberDataPointSchema)
      .max(TELEMETRY_MAX_METRIC_POINTS),
  })
  .strict();

const histogramMetricSchema = z
  .object({
    aggregationTemporality: z.number().int().min(0).max(2).optional(),
    dataPoints: z
      .array(histogramDataPointSchema)
      .max(TELEMETRY_MAX_METRIC_POINTS),
  })
  .strict();

const metricSchema = z
  .object({
    name: z.string().min(1).max(128),
    description: z.string().max(256).optional(),
    unit: z.string().max(32).optional(),
    sum: sumMetricSchema.optional(),
    gauge: gaugeMetricSchema.optional(),
    histogram: histogramMetricSchema.optional(),
  })
  .strict()
  .superRefine((metric, context) => {
    const kinds = [metric.sum, metric.gauge, metric.histogram].filter(
      (value) => value !== undefined
    ).length;
    if (kinds !== 1) {
      context.addIssue({
        code: z.ZodIssueCode.custom,
        message: 'A metric must contain exactly one data kind',
      });
    }
  });

const scopeMetricsSchema = z
  .object({
    scope: scopeSchema.optional(),
    metrics: z
      .array(metricSchema)
      .max(TELEMETRY_MAX_METRIC_POINTS),
    schemaUrl: z.string().max(256).optional(),
  })
  .strict();

const resourceMetricsSchema = z
  .object({
    resource: otlpResourceSchema.optional(),
    scopeMetrics: z.array(scopeMetricsSchema).max(TELEMETRY_MAX_SCOPES),
    schemaUrl: z.string().max(256).optional(),
  })
  .strict();

export const otlpMetricsPayloadSchema = z
  .object({
    resourceMetrics: z
      .array(resourceMetricsSchema)
      .max(TELEMETRY_MAX_RECORDS_PER_SIGNAL),
  })
  .strict();

export type OtlpTracesPayload = z.infer<typeof otlpTracesPayloadSchema>;
export type OtlpLogsPayload = z.infer<typeof otlpLogsPayloadSchema>;
export type OtlpMetricsPayload = z.infer<typeof otlpMetricsPayloadSchema>;

export const telemetryServiceSchema = z.enum(TELEMETRY_SERVICES);
export const telemetrySpanNameSchema = z.enum(TELEMETRY_SPAN_NAMES);
export const telemetryEventNameSchema = z.enum(TELEMETRY_EVENT_NAMES);
export const telemetryMetricNameSchema = z.enum(TELEMETRY_METRIC_NAMES);
export const telemetryDeploymentEnvironmentSchema = z.enum(
  TELEMETRY_DEPLOYMENT_ENVIRONMENTS
);

export function isTelemetryService(value: string): value is TelemetryService {
  return (TELEMETRY_SERVICES as readonly string[]).includes(value);
}

export function isTelemetrySpanName(value: string): value is TelemetrySpanName {
  return (TELEMETRY_SPAN_NAMES as readonly string[]).includes(value);
}

export function isTelemetryEventName(value: string): value is TelemetryEventName {
  return (TELEMETRY_EVENT_NAMES as readonly string[]).includes(value);
}

export function isTelemetryMetricName(value: string): value is TelemetryMetricName {
  return (TELEMETRY_METRIC_NAMES as readonly string[]).includes(value);
}
