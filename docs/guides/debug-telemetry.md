# Local telemetry

BradOS uses OpenTelemetry for diagnostic logs, traces, and operational metrics.
Local QA writes structured JSONL to its own session directory. Hosted telemetry
uses the OpenTelemetry Collector and is enabled in the release configuration.
See the [deployment runbook](deploying-otel-collector.md) and the
[feature instrumentation instructions](../../AGENTS.md#telemetry-for-new-features).

See [iPhone UX performance](ios-ux-performance.md) for launch milestones and the local benchmark.

## Local and offline QA

```bash
npm run qa:start -- --id telemetry

rg '"status":"error"' /tmp/brad-os-qa/sessions/telemetry/otel/traces.jsonl
rg 'ios.api.request.completed' /tmp/brad-os-qa/sessions/telemetry/otel/logs.jsonl
rg 'brad.api.requests' /tmp/brad-os-qa/sessions/telemetry/otel/metrics.jsonl

npm run qa:stop -- --id telemetry
```

For the disposable simulator and fixture API, run `npm run qa:synthetic`.
It prints its artifact directory. Read all three files under that directory's
`otel/` subdirectory. Both workflows use session-owned loopback intake. The
ordinary QA app gets `BRAD_OS_OTEL_BASE_URL` and `BRAD_OS_QA_ID` at launch.

Each line is one span, log record, or metric point. Filter on
`resource["service.name"]` to distinguish API, CLI, iPhone, and Watch. Spans and
correlated logs share a `traceId`. Look at `attributes["http.route"]` for the
route template and `durationMs` for span timing. Log bodies are stable event
names. The metric file includes counters and histogram points with their
attributes.

For hosted endpoint failures, filter Datadog logs by `service:brad-os-api`
and `@http.response.status_code:[400 TO 599]`. The
`api.request.completed` and `api.internal_task.completed` events include the
normalized route, status and duration. On failures, check
`@brados.api.error_code`, `@brados.api.validation_issues` and
`@brados.api.validation_fields`. Use the trace ID to find the matching client
request. Validation field names and error codes come from allowlists.

## Collector-only troubleshooting

```bash
npm run advanced:otel:start

BRADOS_TELEMETRY_ENABLED=1 BRADOS_OTEL_BASE_URL=http://127.0.0.1:4318 \
  brados --dev exercises list

npm run advanced:otel:stop
```

The collector-only command defaults to port `4318` and the `.otel/` directory.
To open a separate instance, set `OTEL_COLLECTOR_PORT` and `OTEL_OUTPUT_DIR`
when starting it. Pass the same port to `advanced:otel:stop`. Set
`BRAD_OS_OTEL_BASE_URL` for the simulator or `BRADOS_OTEL_BASE_URL` for the CLI
to pick that instance.

If the files stay empty, check that the intended process is listening on the
session port and that the app or CLI points to that address. Run a fresh
request and allow time for batches to flush. For a failed request, check
the collector log for an invalid event, attribute, or payload size.
