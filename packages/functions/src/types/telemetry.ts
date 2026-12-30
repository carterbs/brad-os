export const TELEMETRY_SERVICES = [
  'brad-os-api',
  'brad-os-cli',
  'brad-os-ios',
  'brad-os-watch',
] as const;
export type TelemetryService = (typeof TELEMETRY_SERVICES)[number];

export const TELEMETRY_CLIENT_SURFACES = ['ios', 'watch', 'cli'] as const;
export type TelemetryClientSurface = (typeof TELEMETRY_CLIENT_SURFACES)[number];

export const TELEMETRY_DEPLOYMENT_ENVIRONMENTS = [
  'production',
  'development',
  'qa',
] as const;
export type TelemetryDeploymentEnvironment =
  (typeof TELEMETRY_DEPLOYMENT_ENVIRONMENTS)[number];

export const TELEMETRY_API_ENVIRONMENTS = ['dev', 'prod'] as const;
export type TelemetryApiEnvironment =
  (typeof TELEMETRY_API_ENVIRONMENTS)[number];

export const TELEMETRY_SIGNALS = ['traces', 'logs', 'metrics'] as const;
export type TelemetrySignal = (typeof TELEMETRY_SIGNALS)[number];

export const TELEMETRY_HTTP_METHODS = [
  'GET',
  'POST',
  'PUT',
  'DELETE',
  'PATCH',
] as const;
export type TelemetryHttpMethod = (typeof TELEMETRY_HTTP_METHODS)[number];

export const TELEMETRY_OPERATIONS = [
  'request',
  'read',
  'write',
  'create',
  'update',
  'delete',
  'enqueue',
  'verify',
  'sync',
  'start',
  'end',
  'delivery',
  'launch',
  'generate',
  'critique',
  'revise',
  'finalize',
  'restore',
  'persist',
  'clear',
] as const;
export type TelemetryOperation = (typeof TELEMETRY_OPERATIONS)[number];

export const TELEMETRY_OUTCOMES = [
  'success',
  'error',
  'cancelled',
  'unavailable',
  'queued',
  'dropped',
] as const;
export type TelemetryOutcome = (typeof TELEMETRY_OUTCOMES)[number];

export const TELEMETRY_ERROR_CATEGORIES = [
  'auth',
  'configuration',
  'network',
  'timeout',
  'http_4xx',
  'http_5xx',
  'decoding',
  'validation',
  'not_found',
  'conflict',
  'storage',
  'healthkit',
  'workout',
  'mealplan',
  'unknown',
] as const;
export type TelemetryErrorCategory =
  (typeof TELEMETRY_ERROR_CATEGORIES)[number];

export const TELEMETRY_API_ERROR_CODES = [
  'APP_CHECK_INVALID', 'APP_CHECK_MISSING', 'APP_IDENTITY_MISMATCH', 'CONFIG_ERROR', 'CONFLICT',
  'DELETION_PENDING', 'ENQUEUE_FAILED', 'FORBIDDEN', 'INSUFFICIENT_MEALS',
  'INTERNAL_ERROR', 'INTERVALS_UNAVAILABLE', 'JEV_INVALID_CONFIG',
  'JEV_INVALID_REQUEST', 'JEV_INVALID_RESPONSE', 'JEV_REQUEST_REJECTED',
  'JEV_REQUEST_TOO_LARGE', 'JEV_TIMEOUT', 'JEV_UNAVAILABLE', 'MISSING_API_KEY',
  'NOT_ENROLLED', 'NOT_FOUND', 'PAYLOAD_TOO_LARGE', 'RECOVERY_NOT_SYNCED',
  'REPORTING_TIME_ZONE_MISMATCH', 'SEQUENCE_GAP', 'SESSION_CONFLICT',
  'SESSION_FINALIZED', 'SESSION_NOT_FINALIZED', 'STALE_GENERATION',
  'TASK_ALREADY_PROCESSING', 'TASK_AUTH_FORBIDDEN',
  'TASK_AUTH_INVALID', 'TASK_AUTH_MISSING', 'TASK_EVENT_ID_INVALID',
  'TASK_PAYLOAD_INVALID', 'TASK_ROUTE_NOT_FOUND', 'TELEMETRY_IDENTITY_UNAVAILABLE',
  'TELEMETRY_PAYLOAD_INVALID', 'TELEMETRY_PAYLOAD_TOO_LARGE', 'TELEMETRY_UNAVAILABLE',
  'UNCLASSIFIED', 'VACATION_UNAVAILABLE', 'VALIDATION_ERROR',
] as const;
export type TelemetryApiErrorCode = (typeof TELEMETRY_API_ERROR_CODES)[number];

// Only static schema property names may leave the API. Dynamic keys and
// collection indices can contain user or record identifiers.
export const TELEMETRY_VALIDATION_FIELDS: ReadonlySet<string> = new Set([
  'activityType', 'availability', 'canonicalId', 'canonicalMatch', 'computedAt',
  'context', 'coverage', 'coverageEnd', 'coverageStart', 'cursor', 'date',
  'deletes', 'deviceRevision', 'distanceMeters', 'durationSeconds', 'end',
  'endAt', 'environment', 'externalId', 'fatPercentagePoints', 'generation',
  'group', 'heartRateRecoveryBpm', 'id', 'leanMassKg', 'limit', 'name',
  'operationId', 'operations', 'packageId', 'attemptId', 'expectedRevision',
  'localSequence', 'progress', 'recordType', 'reducerVersion', 'reportingTimeZone', 'requestId',
  'respiratoryRateMedianBreathsPerMin', 'respiratoryRateSampleCount', 'sampleId',
  'schemaVersion', 'sequence', 'sleepEndAt', 'sleepStartAt', 'sourceBundle',
  'sourceName', 'start', 'startAt', 'steps', 'vo2MaxMlKgMin', 'wakeDate',
  'walkingMinutes', 'wristTemperatureCelsius', 'wristTemperatureDeviceRevision',
  'dailyMovement', 'workouts', 'measurements', 'overnightVitals', 'writes',
]);

export const TELEMETRY_DEPENDENCIES = [
  'firestore',
  'cloud_tasks',
  'google_auth',
  'openai',
  'typesafe',
  'strava',
  'intervals',
  'app_check',
  'watch_connectivity',
  'collector',
  'intake',
] as const;
export type TelemetryDependency = (typeof TELEMETRY_DEPENDENCIES)[number];

export const TELEMETRY_TARGETS = [
  'api',
  'collector',
  'local_sink',
  'watch',
  'iphone',
] as const;
export type TelemetryTarget = (typeof TELEMETRY_TARGETS)[number];

export const TELEMETRY_SOURCES = [
  'api',
  'cli',
  'ios',
  'watch',
  'healthkit',
  'watch_connectivity',
  'mealplan',
] as const;
export type TelemetrySource = (typeof TELEMETRY_SOURCES)[number];

export const TELEMETRY_CLI_COMMANDS = [
  'training',
  'lifting',
  'mealplan',
  'meals',
  'health-sync',
  'shoppinglist',
  'recipes',
  'ingredients',
] as const;
export type TelemetryCliCommand = (typeof TELEMETRY_CLI_COMMANDS)[number];

export const TELEMETRY_DROP_REASONS = [
  'queue_full',
  'expired',
  'configuration',
  'network',
  'timeout',
  'http_4xx',
  'http_5xx',
  'invalid_payload',
] as const;
export type TelemetryDropReason = (typeof TELEMETRY_DROP_REASONS)[number];

export const TELEMETRY_SPAN_NAMES = [
  'http.server.request',
  'http.client.request',
  'firestore.operation',
  'external.dependency',
  'internal.task',
  'cli.command',
  'ios.app.launch',
  'ios.health_sync',
  'ios.workout',
  'ios.mealplan',
  'watch.workout',
  'watch.connectivity',
  'watch.rest_timer',
] as const;
export type TelemetrySpanName = (typeof TELEMETRY_SPAN_NAMES)[number];

export const TELEMETRY_EVENT_NAMES = [
  'api.request.completed',
  'api.dependency.completed',
  'api.internal_task.completed',
  'api.telemetry_intake.rejected',
  'telemetry.export.failed',
  'telemetry.queue.dropped',
  'cli.command.completed',
  'cli.http_request.completed',
  'ios.app.launch',
  'ios.api.request.completed',
  'ios.health_sync.completed',
  'ios.workout.failed',
  'ios.mealplan.failed',
  'watch.workout.started',
  'watch.workout.ended',
  'watch.workout.failed',
  'watch.connectivity.failed',
  'watch.rest_timer.sync.completed',
  'watch.rest_timer.sync.failed',
] as const;
export type TelemetryEventName = (typeof TELEMETRY_EVENT_NAMES)[number];

export const TELEMETRY_METRIC_NAMES = [
  'brad.api.requests',
  'brad.api.request.duration',
  'brad.api.errors',
  'brad.telemetry.export.failures',
  'brad.telemetry.queue.dropped',
  'brad.cli.commands',
  'brad.cli.command.duration',
  'brad.cli.http.requests',
  'brad.ios.api.requests',
  'brad.ios.api.errors',
  'brad.ios.health_sync',
  'brad.ios.workouts',
  'brad.ios.mealplans',
  'brad.ios.ux.launch.usable',
  'brad.ios.ux.today.first_data',
  'brad.ios.ux.today.last_data',
  'brad.ios.ux.today.settled',
  'brad.watch.workouts',
  'brad.watch.connectivity.failures',
  'brad.watch.rest_timer.sync',
] as const;
export type TelemetryMetricName = (typeof TELEMETRY_METRIC_NAMES)[number];

export const TELEMETRY_ATTRIBUTE_KEYS = [
  'http.request.method',
  'http.route',
  'http.response.status_code',
  'brados.api.environment',
  'brados.operation',
  'brados.outcome',
  'error.type',
  'brados.dependency',
  'brados.target',
  'brados.source',
  'brados.command',
  'brados.signal',
  'brados.reason',
  'brados.api.error_code',
  'brados.api.validation_issues',
  'brados.api.validation_fields',
  'brados.api.duration_ms',
] as const;
export type TelemetryAttributeKey = (typeof TELEMETRY_ATTRIBUTE_KEYS)[number];

export const TELEMETRY_RESOURCE_ATTRIBUTE_KEYS = [
  'service.name',
  'service.version',
  'deployment.environment.name',
  'brados.api.environment',
  'telemetry.sdk.name',
  'telemetry.sdk.language',
  'telemetry.sdk.version',
] as const;
export type TelemetryResourceAttributeKey =
  (typeof TELEMETRY_RESOURCE_ATTRIBUTE_KEYS)[number];

export const TELEMETRY_LOCAL_ONLY_RESOURCE_ATTRIBUTE_KEYS = [
  'brad.qa.session_id',
  'simulator.udid',
  'simulator.name',
] as const;
export type TelemetryLocalOnlyResourceAttributeKey =
  (typeof TELEMETRY_LOCAL_ONLY_RESOURCE_ATTRIBUTE_KEYS)[number];

export interface TelemetryAttributes {
  'http.request.method'?: TelemetryHttpMethod;
  'http.route'?: string;
  'http.response.status_code'?: number;
  'brados.api.environment'?: TelemetryApiEnvironment;
  'brados.operation'?: TelemetryOperation;
  'brados.outcome'?: TelemetryOutcome;
  'error.type'?: TelemetryErrorCategory;
  'brados.dependency'?: TelemetryDependency;
  'brados.target'?: TelemetryTarget;
  'brados.source'?: TelemetrySource;
  'brados.command'?: TelemetryCliCommand;
  'brados.signal'?: TelemetrySignal;
  'brados.reason'?: TelemetryDropReason;
  'brados.api.error_code'?: TelemetryApiErrorCode;
  'brados.api.validation_issues'?: string;
  'brados.api.validation_fields'?: string;
  'brados.api.duration_ms'?: number;
}

export interface TelemetrySpanDescriptor {
  name: TelemetrySpanName;
  kind: 'internal' | 'server' | 'client' | 'producer' | 'consumer';
  attributes: TelemetryAttributes;
  traceparent?: string;
  tracestate?: string;
}

export interface TelemetrySpanHandle {
  setAttribute(key: TelemetryAttributeKey, value: string | number | boolean): void;
  setOutcome(outcome: TelemetryOutcome, errorCategory?: TelemetryErrorCategory): void;
  end(): void;
}

export interface TelemetryTraceContext {
  traceId: string;
  spanId: string;
}

export interface TelemetrySink {
  startSpan(descriptor: TelemetrySpanDescriptor): TelemetrySpanHandle;
  recordEvent(
    name: TelemetryEventName,
    attributes: TelemetryAttributes,
    traceContext?: TelemetryTraceContext
  ): void;
  count(
    name: TelemetryMetricName,
    value: number,
    attributes: TelemetryAttributes
  ): void;
  recordDuration(
    name: TelemetryMetricName,
    durationMs: number,
    attributes: TelemetryAttributes
  ): void;
}

export interface TelemetryRuntimeConfig {
  enabled: boolean;
  intakeEnabled: boolean;
  collectorUrl: string | undefined;
  collectorAudience: string | undefined;
  collectorAuth: 'google_id_token' | 'none';
  deploymentEnvironment: TelemetryDeploymentEnvironment;
  serviceVersion: string;
  apiEnvironment: TelemetryApiEnvironment | undefined;
  iosAppId: string | undefined;
}

export interface TelemetryQueueConfig {
  maxItems: number;
  maxBytes: number;
  ttlMs: number;
  maxAttempts: number;
  requestTimeoutMs: number;
  backoffBaseMs: number;
  maxBackoffMs: number;
}
