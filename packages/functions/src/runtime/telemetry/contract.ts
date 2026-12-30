import { ZodIssueCode } from 'zod';
import {
  TELEMETRY_API_ERROR_CODES,
  TELEMETRY_ATTRIBUTE_KEYS,
  TELEMETRY_CLI_COMMANDS,
  TELEMETRY_DEPENDENCIES,
  TELEMETRY_DROP_REASONS,
  TELEMETRY_ERROR_CATEGORIES,
  TELEMETRY_EVENT_NAMES,
  TELEMETRY_HTTP_METHODS,
  TELEMETRY_METRIC_NAMES,
  TELEMETRY_OPERATIONS,
  TELEMETRY_OUTCOMES,
  TELEMETRY_SERVICES,
  TELEMETRY_SIGNALS,
  TELEMETRY_SOURCES,
  TELEMETRY_SPAN_NAMES,
  TELEMETRY_TARGETS,
  TELEMETRY_VALIDATION_FIELDS,
  type TelemetryAttributeKey,
  type TelemetryCliCommand,
  type TelemetryDependency,
  type TelemetryDropReason,
  type TelemetryErrorCategory,
  type TelemetryEventName,
  type TelemetryHttpMethod,
  type TelemetryMetricName,
  type TelemetryOperation,
  type TelemetryOutcome,
  type TelemetryService,
  type TelemetrySignal,
  type TelemetrySource,
  type TelemetrySpanName,
  type TelemetryTarget,
} from '../../types/telemetry.js';

export const TELEMETRY_STATIC_ROUTE_SEGMENTS = new Set<string>([
  'api',
  'internal',
  'tasks',
  'dev',
  'prod',
  'telemetry',
  'logs',
  'metrics',
  'traces',
  'ios',
  'watch',
  'cli',
  'health',
  'exercises',
  'stretch-sessions',
  'meditation-sessions',
  'plans',
  'workouts',
  'workout-sets',
  'training',
  'calendar',
  'mesocycles',
  'barcodes',
  'meals',
  'mealplans',
  'ingredients',
  'recipes',
  'stretches',
  'guidedMeditations',
  'cycling',
  'strava',
  'today-coach',
  'health-sync',
  'vacations',
  'active',
  'activities',
  'add',
  'backfill-streams',
  'baseline',
  'batches',
  'bulk',
  'by-meal',
  'calculate',
  'cancel',
  'categories',
  'category',
  'complete',
  'confirm',
  'consistency',
  'correction',
  'critique',
  'custom',
  'daily-movement',
  'data',
  'days',
  'default',
  'definition',
  'disconnect',
  'ef',
  'enroll',
  'exercise-order',
  'finalize',
  'ftp',
  'generate',
  'history',
  'hrv',
  'latest',
  'legacy-activities',
  'log',
  'measurements',
  'overnight-vitals',
  'operations',
  'planned-rides',
  'prepare',
  'previous-session',
  'previous-sessions',
  'preview',
  'profile',
  'recommend',
  'ratings',
  'recovery',
  'remove',
  'reschedule',
  'revise',
  'rhr',
  'schedule',
  'sets',
  'shopping-list',
  'skip',
  'sleep',
  'start',
  'stats',
  'status',
  'strava-activity',
  'streams',
  'sync',
  'today',
  'tokens',
  'training-load',
  'training-reconcile',
  'unlog',
  'v1',
  'vo2max',
  'webhook',
  'weight',
  'weight-goal',
]);

const routeParameterPattern = /^\{[a-zA-Z][a-zA-Z0-9]*\}$/;
const traceParentPattern = /^00-([a-f0-9]{32})-([a-f0-9]{16})-([a-f0-9]{2})$/;
const traceStateKeyPattern = /^[a-z][a-z0-9_*/-]{0,255}$/;
const traceStateValuePattern = /^[ -~]{0,255}$/;
const allowedTraceStateKeys = new Set(['brados']);

export interface TraceContext {
  traceId: string;
  spanId: string;
  traceFlags: string;
  traceState: string | undefined;
}

export interface SanitizedTraceContext extends TraceContext {
  traceparent: string;
}

export class TelemetryPayloadError extends Error {
  constructor(
    public readonly reason: string,
    message: string
  ) {
    super(message);
    this.name = 'TelemetryPayloadError';
  }
}

export function isAllowedHttpRoute(route: string): boolean {
  if (route === '/healthz') return true;
  if (route.length === 0 || route.length > 160) return false;
  if (!route.startsWith('/') || route.includes('?') || route.includes('#')) {
    return false;
  }
  if (route.includes('//') || route.includes('%')) return false;
  const segments = route.slice(1).split('/');
  if (segments.length < 2) return false;
  const first = segments[0];
  if (first !== 'api' && first !== 'internal') return false;
  for (const segment of segments) {
    if (segment.length === 0 || segment.length > 64) return false;
    if (routeParameterPattern.test(segment)) continue;
    if (!TELEMETRY_STATIC_ROUTE_SEGMENTS.has(segment)) return false;
  }
  if (first === 'internal') {
    return segments[1] === 'tasks' && segments.length >= 4;
  }
  return segments[1] === 'dev' || segments[1] === 'prod' || routeParameterPattern.test(segments[1] ?? '');
}

export function normalizeHttpRoute(rawPath: string): string | undefined {
  const pathname = rawPath.split(/[?#]/, 1)[0] ?? '';
  if (pathname === '/healthz') return pathname;
  if (!pathname.startsWith('/')) return undefined;
  const segments = pathname.split('/').filter((segment) => segment.length > 0);
  if (segments.length === 0) return undefined;
  const normalized = segments.map((segment, index) => {
    if (TELEMETRY_STATIC_ROUTE_SEGMENTS.has(segment)) return segment;
    if (index === 0) return segment;
    if (index === 1 && segments[0] === 'api' && (segment === 'dev' || segment === 'prod')) {
      return segment;
    }
    return '{id}';
  });
  const route = `/${normalized.join('/')}`;
  return isAllowedHttpRoute(route) ? route : undefined;
}

export function parseTraceParent(header: string | undefined): TraceContext | undefined {
  if (header === undefined) return undefined;
  const match = traceParentPattern.exec(header.trim());
  if (match === null) return undefined;
  const traceId = match[1];
  const spanId = match[2];
  const traceFlags = match[3];
  if (
    traceId === undefined ||
    spanId === undefined ||
    traceFlags === undefined ||
    /^0+$/.test(traceId) ||
    /^0+$/.test(spanId)
  ) {
    return undefined;
  }
  return { traceId, spanId, traceFlags, traceState: undefined };
}

export function formatTraceParent(context: TraceContext): string {
  return `00-${context.traceId}-${context.spanId}-${context.traceFlags}`;
}

export function sanitizeTraceState(header: string | undefined): string | undefined {
  if (header === undefined || header.length === 0 || header.length > 512) {
    return undefined;
  }
  const entries: string[] = [];
  for (const rawEntry of header.split(',')) {
    const entry = rawEntry.trim();
    const separator = entry.indexOf('=');
    if (separator <= 0) continue;
    const key = entry.slice(0, separator);
    const value = entry.slice(separator + 1);
    if (!traceStateKeyPattern.test(key) || !traceStateValuePattern.test(value)) {
      continue;
    }
    if (!allowedTraceStateKeys.has(key)) continue;
    if (entries.some((existing) => existing.startsWith(`${key}=`))) continue;
    entries.push(`${key}=${value}`);
    if (entries.length >= 8) break;
  }
  return entries.length === 0 ? undefined : entries.join(',');
}

export function parseVettedTraceContext(
  traceparentHeader: string | string[] | undefined,
  tracestateHeader: string | string[] | undefined
): SanitizedTraceContext | undefined {
  const traceparent = Array.isArray(traceparentHeader)
    ? traceparentHeader[0]
    : traceparentHeader;
  const tracestate = Array.isArray(tracestateHeader)
    ? tracestateHeader[0]
    : tracestateHeader;
  const parsed = parseTraceParent(traceparent);
  if (parsed === undefined) return undefined;
  const context: TraceContext = {
    ...parsed,
    traceState: sanitizeTraceState(tracestate),
  };
  return { ...context, traceparent: formatTraceParent(context) };
}

function includesString(values: readonly string[], candidate: string): boolean {
  return values.includes(candidate);
}

export const telemetryValidationIssueCodes: ReadonlySet<string> = new Set(
  Object.values(ZodIssueCode)
);

export function validateTelemetryAttribute(
  key: string,
  value: unknown
): { key: TelemetryAttributeKey; value: string | number | boolean } {
  if (!includesString(TELEMETRY_ATTRIBUTE_KEYS, key)) {
    throw new TelemetryPayloadError('attribute_not_allowed', `Attribute ${key} is not allowed`);
  }
  const attributeKey = key as TelemetryAttributeKey;
  if (typeof value === 'boolean') {
    throw new TelemetryPayloadError('attribute_type_invalid', `Attribute ${key} does not allow boolean values`);
  }
  if (typeof value === 'number') {
    const validStatus = attributeKey === 'http.response.status_code' && value >= 100 && value <= 599;
    const validDuration = attributeKey === 'brados.api.duration_ms' && value >= 0;
    if (!Number.isSafeInteger(value) || (!validStatus && !validDuration)) {
      throw new TelemetryPayloadError('attribute_value_invalid', `Attribute ${key} has an invalid numeric value`);
    }
    return { key: attributeKey, value };
  }
  if (typeof value !== 'string' || value.length === 0 || value.length > 160) {
    throw new TelemetryPayloadError('attribute_value_invalid', `Attribute ${key} has an invalid value`);
  }
  const valid = (() => {
    switch (attributeKey) {
      case 'http.request.method':
        return includesString(TELEMETRY_HTTP_METHODS, value);
      case 'http.route':
        return isAllowedHttpRoute(value);
      case 'brados.api.environment':
        return value === 'dev' || value === 'prod';
      case 'brados.operation':
        return includesString(TELEMETRY_OPERATIONS, value);
      case 'brados.outcome':
        return includesString(TELEMETRY_OUTCOMES, value);
      case 'error.type':
        return includesString(TELEMETRY_ERROR_CATEGORIES, value);
      case 'brados.dependency':
        return includesString(TELEMETRY_DEPENDENCIES, value);
      case 'brados.target':
        return includesString(TELEMETRY_TARGETS, value);
      case 'brados.source':
        return includesString(TELEMETRY_SOURCES, value);
      case 'brados.command':
        return includesString(TELEMETRY_CLI_COMMANDS, value);
      case 'brados.signal':
        return includesString(TELEMETRY_SIGNALS, value);
      case 'brados.reason':
        return includesString(TELEMETRY_DROP_REASONS, value);
      case 'brados.api.error_code':
        return includesString(TELEMETRY_API_ERROR_CODES, value);
      case 'brados.api.validation_issues':
        return value.split(',').every((issue) => telemetryValidationIssueCodes.has(issue));
      case 'brados.api.validation_fields':
        return value.split(',').every((field) => TELEMETRY_VALIDATION_FIELDS.has(field));
      default:
        return false;
    }
  })();
  if (!valid) {
    throw new TelemetryPayloadError('attribute_value_invalid', `Attribute ${key} is not allowlisted`);
  }
  return { key: attributeKey, value };
}

export function isAllowedSpanNameForService(
  service: TelemetryService | undefined,
  name: string
): name is TelemetrySpanName {
  if (!includesString(TELEMETRY_SPAN_NAMES, name)) return false;
  if (service === undefined) return true;
  switch (service) {
    case 'brad-os-api':
      return [
        'http.server.request',
        'http.client.request',
        'firestore.operation',
        'external.dependency',
        'internal.task',
      ].includes(name);
    case 'brad-os-cli':
      return ['cli.command', 'http.client.request'].includes(name);
    case 'brad-os-ios':
      return [
        'ios.app.launch',
        'http.client.request',
        'ios.health_sync',
        'ios.workout',
        'ios.mealplan',
      ].includes(name);
    case 'brad-os-watch':
      return ['watch.workout', 'watch.connectivity', 'watch.rest_timer'].includes(name);
  }
}

export function isAllowedEventNameForService(
  service: TelemetryService | undefined,
  name: string
): name is TelemetryEventName {
  if (!includesString(TELEMETRY_EVENT_NAMES, name)) return false;
  if (service === undefined) return true;
  if (name === 'telemetry.export.failed' || name === 'telemetry.queue.dropped') {
    return true;
  }
  switch (service) {
    case 'brad-os-api':
      return name.startsWith('api.');
    case 'brad-os-cli':
      return name.startsWith('cli.');
    case 'brad-os-ios':
      return name.startsWith('ios.');
    case 'brad-os-watch':
      return name.startsWith('watch.');
  }
}

export function isAllowedMetricNameForService(
  service: TelemetryService | undefined,
  name: string
): name is TelemetryMetricName {
  if (!includesString(TELEMETRY_METRIC_NAMES, name)) return false;
  if (service === undefined) return true;
  if (name.startsWith('brad.telemetry.')) return true;
  switch (service) {
    case 'brad-os-api':
      return name.startsWith('brad.api.');
    case 'brad-os-cli':
      return name.startsWith('brad.cli.');
    case 'brad-os-ios':
      return name.startsWith('brad.ios.');
    case 'brad-os-watch':
      return name.startsWith('brad.watch.');
  }
}

export function isAllowedService(value: string): value is TelemetryService {
  return includesString(TELEMETRY_SERVICES, value);
}

export type TelemetryAttributeKV = {
  key: TelemetryAttributeKey;
  value: string | number | boolean;
};

export type TelemetryAttributeInput = Partial<
  Record<TelemetryAttributeKey, string | number | boolean>
>;

export function validateAttributeMap(
  attributes: TelemetryAttributeInput | undefined
): TelemetryAttributeKV[] {
  if (attributes === undefined) return [];
  const result: TelemetryAttributeKV[] = [];
  for (const [key, value] of Object.entries(attributes)) {
    if (value === undefined) continue;
    result.push(validateTelemetryAttribute(key, value));
  }
  return result;
}

export const TELEMETRY_CLI_COMMAND_VALUES: readonly TelemetryCliCommand[] = TELEMETRY_CLI_COMMANDS;
export const TELEMETRY_DEPENDENCY_VALUES: readonly TelemetryDependency[] = TELEMETRY_DEPENDENCIES;
export const TELEMETRY_DROP_REASON_VALUES: readonly TelemetryDropReason[] = TELEMETRY_DROP_REASONS;
export const TELEMETRY_ERROR_CATEGORY_VALUES: readonly TelemetryErrorCategory[] = TELEMETRY_ERROR_CATEGORIES;
export const TELEMETRY_HTTP_METHOD_VALUES: readonly TelemetryHttpMethod[] = TELEMETRY_HTTP_METHODS;
export const TELEMETRY_OPERATION_VALUES: readonly TelemetryOperation[] = TELEMETRY_OPERATIONS;
export const TELEMETRY_OUTCOME_VALUES: readonly TelemetryOutcome[] = TELEMETRY_OUTCOMES;
export const TELEMETRY_SIGNAL_VALUES: readonly TelemetrySignal[] = TELEMETRY_SIGNALS;
export const TELEMETRY_SOURCE_VALUES: readonly TelemetrySource[] = TELEMETRY_SOURCES;
export const TELEMETRY_TARGET_VALUES: readonly TelemetryTarget[] = TELEMETRY_TARGETS;
