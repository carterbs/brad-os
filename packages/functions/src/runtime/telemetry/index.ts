export {
  activeTraceHeaders,
  forwardSanitizedOtlp,
  getActiveTelemetry,
  getActiveTelemetryConfig,
  getActiveTelemetryExporter,
  getTelemetryExporterStats,
  initializeTelemetry,
  isRecordingTelemetryEnabled,
  RecordingTelemetrySink,
  runWithTelemetrySpan,
  shutdownTelemetry,
  withTelemetrySpanContext,
  type InitializeTelemetryOptions,
  type RecordedEvent,
  type RecordedMetric,
  type RecordedSpan,
  type TelemetryRuntimeController,
} from './runtime.js';
export {
  loadTelemetryConfig,
  readTelemetryConfig,
  TelemetryConfigError,
  type LoadedTelemetryConfig,
} from './config.js';
export {
  TelemetryPayloadError,
  formatTraceParent,
  isAllowedHttpRoute,
  normalizeHttpRoute,
  parseTraceParent,
  parseVettedTraceContext,
  sanitizeTraceState,
} from './contract.js';
export {
  sanitizeOtlpPayload,
  type SanitizedOtlpPayload,
  type SanitizeOtlpOptions,
} from './sanitizer.js';
export {
  BoundedOtlpExporter,
  DEFAULT_TELEMETRY_QUEUE_CONFIG,
  type BoundedOtlpExporterOptions,
  type TelemetryExporterStats,
  type TelemetryHeaderProvider,
} from './exporter.js';
