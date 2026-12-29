# BradOS observability with OpenTelemetry and Datadog

**Status** — Proposed for review. The repo baseline is upstream `main` at `260c4357`, verified on 2026-12-28.

## Decision

Use OpenTelemetry for instrumentation and OTLP for transport. BradOS code calls a small telemetry interface in each language. Production sends OTLP to a BradOS-owned OpenTelemetry Collector, which exports to Datadog. A provider change updates collector configuration and backend dashboards and alerts. The API, CLI, iPhone, and Watch keep their existing instrumentation and binaries if their BradOS endpoints stay stable.

Ship diagnostic events, correlated traces, and operational metrics for the API, CLI, iPhone, and Watch in one production cutover. BradOS has one user, so promote the API and update Brad's CLI, iPhone, and paired Watch in the same session. Use explicit events and timings for mobile workflows. Native crash symbolication, automatic mobile RUM, and session replay remain outside the scope of the OpenTelemetry migration.

## What BradOS has today

| Surface | Existing entry points | Migration starting point |
| --- | --- | --- |
| Express API | `packages/functions/src/server.ts`, `cloud-run-app.ts`, `runtime/logger.ts`, `runtime/request-logger.ts` | Reuse structured stdout and `x-request-id`. Hosted `/api/dev` and `/api/prod` share the same process. Existing request logs strip queries but still log concrete paths. |
| Rust CLI | `tools/brados-cli/src/main.rs`, `client.rs` | Instrument command dispatch and the shared blocking `ureq` request path. Keep CLI JSON output and exit codes stable. |
| iPhone | `ios/BradOS/BradOS/App/BradOSApp.swift`, `Services/APIClient.swift`, `Debug/` | Replace debug-only instrumentation behind existing call sites. Normal Debug uses the Swift OTel SDK. Offline factory Debug has a separate OTLP/HTTP path. Release currently has no-op telemetry. |
| Apple Watch | `ios/BradOS/BradOSWatch/BradOSWatchApp.swift`, `WorkoutManager*.swift`, paired `BradOS/Services/WatchWorkoutController.swift` | Add a Watch telemetry sink and relay eligible events through the existing paired iPhone connection. Instrument workout and connectivity outcomes from the Watch side. |
| Local and factory QA | `scripts/otel-collector/index.ts`, `tools/dev-cli/src/qa_start*`, `qa_stop/`, `qa_synthetic.rs` | Preserve session-specific loopback, the JSONL evidence files, and the offline factory build. |

The current API deployment is a single Cloud Run container with request-based CPU allocation, minimum zero instances, and a maximum of one. Keep those API settings and deploy the Collector independently. [BradOS Cloud Run deployment guide](../../../../docs/guides/deploying-cloud-run.md)

## Interface and data contract

- Give application code a thin, idiomatic interface for `startSpan`, `recordEvent`, `count`, and `recordDuration`. Let each runtime bootstrap own provider selection, propagation, queues, and flush or shutdown. Reuse OpenTelemetry SDK semantics under the interface. Keep one no-op sink and a recording sink for tests. Share the Swift contract across the iPhone and Watch targets without adding network setup to `BradOSCore`.
- Keep a small registry of typed event names and allowed fields. Start with normalized route or command, operation, outcome, coarse error category, and duration. Use OpenTelemetry HTTP conventions. Define `service.name` as one of `brad-os-api`, `brad-os-cli`, `brad-os-ios`, or `brad-os-watch` and source `service.version` from the release build or API revision.
- Set `deployment.environment.name` from the actual runtime or distribution. A hosted API process can serve both data environments, so record `brados.api.environment=dev|prod` on the relevant request events and spans. Prod operational views filter by this field as well as deployment environment. Tag offline artifacts with the QA session ID locally.
- Propagate W3C `traceparent` and vetted `tracestate` on first-party API requests. Keep the existing `x-request-id` for support and fallback correlation. Scope propagation to the intended origin and recheck redirect handling. For selected Watch workflows, carry trace context in a telemetry-only envelope and use span links across independently scheduled operations. Keep the Watch service, timestamp, and identifiers when forwarding through the phone.
- Allowlist data at the source and again at hosted intake. Exclude health and workout values, meals and prompts, payloads, query strings, concrete path IDs, account or device identifiers, credentials, and raw exception text. Keep simulator UDIDs local. Strip baggage and unsafe auto-instrumentation attributes. Use stable low-cardinality metric dimensions. Inspect actual outbound payloads before enabling real-device release telemetry.

## Transport and provider selection

```text
Apple Watch --> WatchConnectivity --> iPhone
CLI and iPhone --> BradOS telemetry intake --> Private OTel Collector --> Datadog OTLP
API runtime ---------------------------------> Private OTel Collector

Local and synthetic QA --> session-owned loopback sink --> JSONL
```

1. **Collector.** Deploy a separate IAM-authenticated Cloud Run Collector service with zero minimum instances. Grant invocation to the API runtime identity and send OTLP/HTTP using a Google ID token with the Collector audience. Only the Collector reads the versioned Datadog API key from Secret Manager. Pin the Collector image and validate the Datadog site supports the required signals. Use the upstream Collector with Datadog's recommended OTLP HTTP export configuration. Generate APM trace metrics with `span_metrics` ahead of any collector-side trace sampling. Use unsampled API counters and latency histograms for request SLOs, since Collector-side calculations only see spans the SDK sends. [Cloud Run service authentication](https://docs.cloud.google.com/run/docs/authenticating/service-to-service) · [Datadog Collector setup](https://docs.datadoghq.com/opentelemetry/setup/collector_exporter/) · [Datadog trace metrics](https://docs.datadoghq.com/opentelemetry/integrations/trace_metrics/)
2. **Client intake.** Add dedicated telemetry endpoints on the first-party BradOS API, under the appropriate environment route. Verify App Check and the expected app identity for iPhone and relayed Watch data. Reuse Brad's CLI credential workflow if the API can verify and identify it for telemetry. Otherwise provision one revocable, ingest-only credential for his CLI. Authenticate before decoding bounded payloads. Validate the signal schema, stamp trusted environment and permitted service identity, and enforce simple request and byte limits. Use a bounded export queue with backoff and an expiry policy. Exclude intake and exporter requests from automatic instrumentation to prevent feedback loops. [Firebase App Check](https://firebase.google.com/docs/app-check)
3. **Delivery behavior.** Treat telemetry as best effort. Keep a bounded API shutdown flush within the remaining Cloud Run grace period and a bounded CLI exit flush. Keep iPhone and Watch buffering small and expiring. Measure losses in isolated requests after idle, under collector failure, and on scale-down before selecting the Collector's CPU allocation and queue behavior. A successful intake acknowledgement means the batch was accepted at the documented boundary. Expose exporter failures and queue drops separately so missing telemetry is visible. [Cloud Run container lifecycle](https://docs.cloud.google.com/run/docs/container-contract)
4. **Provider swap and support.** Store endpoint, exporter, sampling, and memory or queue limits in Collector configuration. Keep Datadog dashboards and monitors in separately reviewable configuration. Validate a swap by running the same built clients against the same intake URL while switching the Collector to a second OTLP receiver. The receiving test sink must capture logs, spans, and metrics with their original service tags and correlation. Keep Cloud Logging for API recovery. Choose one Datadog ingestion path for each application log stream and use the GCP integration for Cloud Run platform metrics. [Datadog Google Cloud integration](https://docs.datadoghq.com/getting_started/integrations/google_cloud/)

## Work for the coordinated release

| Surface | Work | Check |
| --- | --- | --- |
| API and Collector | Add OpenTelemetry bootstrap before Express or HTTP libraries load, wire `runtime/logger.ts` and request timing, and cover representative Firestore or external dependency operations and `/internal/tasks`. Keep `GET /healthz` out of trace volume. | Find a successful request and a controlled error with correlated logs and normalized routes. Check metrics, `/api/dev` and `/api/prod` filters, and ordinary API behavior with an unavailable Collector. |
| Rust CLI | Instrument command lifecycle and first-party HTTP calls using OTel, including configuration and network failure categories. Offer local OTLP for QA and configure hosted export on Brad's installation. Preserve machine-readable stdout, stderr, and exit semantics. | Run a normal `brados` command against the real Hosting URL. Match CLI and API spans and verify command output and exit behavior during an export failure. |
| iPhone | Move approved events and spans from `DebugLogger`, `DebugTracing`, and `APIClient` to the shared Swift interface. Add curated events for launch, API errors, HealthKit sync outcome, and workout or meal-plan failures. Select local telemetry for QA and hosted telemetry for the signed release. | Launch the signed app and complete a normal API-backed action. Find its iPhone and API traces and inspect exported fields for sensitive data. |
| Apple Watch | Check that the pinned OTel Swift packages and exporter build and run on watchOS 10. If the Watch exporter is unsuitable, map the same typed events to OTLP in the iPhone relay. Instrument workout transitions, WatchConnectivity delivery failures, and rest-timer sync outcomes. Use an expiring, bounded `transferUserInfo` batch during an active session. | Start or end a workout on Brad's physical pair. Confirm Watch-origin data appears under `brad-os-watch` and verify queued delivery after reconnect. [Apple WatchConnectivity transfer guidance](https://developer.apple.com/documentation/watchconnectivity/wcsession/transferuserinfo(_:)) |
| Local QA and Datadog | Fold in the debug exporter cleanup once `qa:start`, synthetic factory QA, and session JSONL output work on the replacement. Set one dashboard with all four services and monitors for API errors and latency, exporter failures, and recurring client errors. Use conservative retention and sampling, then adjust from real usage. | Verify local JSONL with hosted export disconnected. Switch a local Collector to a second OTLP receiver and confirm all three signals arrive with stable service names and trace IDs. |

## One production cutover

1. Prepare the Collector, the API candidate, the CLI build, and the signed iPhone build with its Watch app. Run `npm run validate`, the API container smoke test, relevant Rust checks, and both Apple schemes. Check the integrated candidate using local or dev data. Use the Datadog site and API key in Secret Manager to verify the Collector before moving traffic.
2. In the same session, promote the API candidate through the existing Hosting pin workflow, update Brad's CLI, and install the iPhone and Watch builds. Run one API read or normal app action from the CLI and iPhone and one Watch workout transition. Check Datadog for telemetry from all four service names and trace correlation on the client-to-API calls.
3. If shipping telemetry causes trouble, turn off hosted export at the Collector. If the API itself regresses, restore the known-good API revision and Hosting pin. Client queues expire while intake is unavailable, so the CLI, iPhone, and Watch can stay installed. [BradOS Cloud Run rollback guide](../../../../docs/ops/cloud-run-rollback.md)
