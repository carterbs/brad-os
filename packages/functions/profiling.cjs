// Datadog runs the profiler. The API's OpenTelemetry SDK owns request tracing.
require("dd-trace").init({ plugins: false });
