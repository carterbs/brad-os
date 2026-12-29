# Deploying the BradOS OpenTelemetry Collector

The hosted telemetry path is:

```text
CLI and iPhone --> API telemetry intake --> brad-os-otel-collector --> Datadog OTLP
API runtime ------------------------------> IAM-authenticated Collector --> Datadog OTLP
Local and factory QA --> session loopback sink --> JSONL (unchanged)
```

The Collector is a separate Cloud Run service. The API keeps its existing
runtime shape, public ingress, candidate-only traffic posture, scaling, and
probes. Telemetry is optional and disabled unless the API candidate is
deployed with `BRAD_TELEMETRY_ENABLED=true`.

## Deployable settings

| Setting                 | Value                                                                                                                                                                     |
| ----------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Project / region        | `brad-os` / `us-central1`                                                                                                                                                 |
| Service                 | `brad-os-otel-collector`                                                                                                                                                  |
| Runtime service account | `brad-os-otel-collector@brad-os.iam.gserviceaccount.com`                                                                                                                  |
| Artifact Registry image | `us-central1-docker.pkg.dev/brad-os/brad-os-api/otel-collector:<git-sha>-otel-<version>`                                                                                  |
| Upstream distribution   | `ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:0.167.0@sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0` |
| Datadog site            | `us5.datadoghq.com` (default; configurable with `BRAD_DATADOG_SITE`)                                                                                                      |
| Secret binding          | `DATADOG_API_KEY` from Secret Manager version `1` (configurable with `BRAD_DATADOG_API_KEY_SECRET_VERSION`)                                                               |
| Scaling                 | minimum `0`, service maximum `1`, revision maximum `1`                                                                                                                    |
| Resources / limits      | `1` vCPU, `512Mi`, concurrency `40`, request timeout `60s`                                                                                                                |
| CPU allocation          | instance-based while running (`--no-cpu-throttling`), scale-to-zero when idle                                                                                             |
| Startup probe           | TCP `8080`, initial delay `0s`, timeout `1s`, period `1s`, failure budget `60`                                                                                            |
| Access                  | authenticated invocation only; ingress `all` with `--no-allow-unauthenticated`                                                                                            |
| Receiver                | OTLP/HTTP on `0.0.0.0:${PORT}`; JSON and protobuf `/v1/traces`, `/v1/logs`, `/v1/metrics`                                                                                 |
| Datadog export          | OTLP/HTTP `https://otlp.${DD_SITE}`, `DD-API-KEY`, zstd level 3, bounded byte batching and queue                                                                          |

The image wrapper in `deploy/otel-collector/Dockerfile` only replaces
`/etc/otelcol-contrib/config.yaml` on the pinned upstream image. The
Collector config is in `deploy/otel-collector/config.yaml`.

`span_metrics` runs in the unsampled `traces` pipeline alongside
`forward/traces_sample`; `traces/sample` is the only place to add
collector-side sampling later. The initial config has no collector-side
sampling. Metrics pass through `cumulative_to_delta` before export because
Datadog's OTLP metrics intake expects delta temporality. The config uses
Datadog's current OTLP HTTP export options: zstd compression, the
`dd-otel-metric-config` header, a 2-4 MiB byte batch (below Datadog's
5.1 MiB logs/metrics intake limit), and bounded queues/retries. Raw
`db.statement` and `db.query.text` are intentionally not span-metric
dimensions; source allowlisting restricts telemetry fields.

The Collector exports its own internal metrics directly with the v0.167
OTLP internal telemetry exporter and delta temporality, so
`otelcol_exporter_*` failure and queue signals are visible in Datadog
without a self-loopback receiver. Cloud Logging remains the API recovery
log, and Cloud Run platform metrics should use the Datadog GCP integration
rather than `host_metrics`.

## Datadog and IAM role split

Only the Collector runtime service account reads `DATADOG_API_KEY`:

- `brad-os-otel-collector@brad-os.iam.gserviceaccount.com` has
  `roles/secretmanager.secretAccessor` on `DATADOG_API_KEY` and no other
  application roles.
- `brad-os-api@brad-os.iam.gserviceaccount.com` has `roles/run.invoker` on
  `brad-os-otel-collector` only. It must not have access to
  `DATADOG_API_KEY`, and the API deployment read-back rejects that variable.
- No `allUsers` or `allAuthenticatedUsers` invoker binding is added. Cloud
  Run validates the Google ID token, including the Collector URL audience,
  before forwarding OTLP/HTTP JSON to the container.
- The deployment commands build and deploy; they never read secret values or
  modify IAM. Grant the one-time bindings below with an operator account.

## One-time setup

Create the dedicated runtime service account and secret binding without
placing the Datadog key in source, shell history, deployment arguments, or
logs:

```bash
gcloud iam service-accounts create brad-os-otel-collector \
  --project=brad-os \
  --display-name='BradOS OpenTelemetry Collector'

gcloud secrets versions list DATADOG_API_KEY \
  --project=brad-os

gcloud secrets add-iam-policy-binding DATADOG_API_KEY \
  --project=brad-os \
  --member='serviceAccount:brad-os-otel-collector@brad-os.iam.gserviceaccount.com' \
  --role='roles/secretmanager.secretAccessor'
```

Provision `DATADOG_API_KEY` through the approved secret workflow. The
initial accepted version is `1`; verify the exact enabled version number
before deploying. Confirm the API service account is absent from the
secret's IAM policy:

```bash
gcloud secrets get-iam-policy DATADOG_API_KEY --project=brad-os
```

The existing `brad-os-api` Artifact Registry repository hosts the
`otel-collector` package and its cleanup policy. No new registry is
required. Cloud Build must be able to pull the pinned public `ghcr.io`
upstream image and push the wrapper image.

After the first Collector deployment, grant the API runtime identity
invocation on the Collector service:

```bash
gcloud run services add-iam-policy-binding brad-os-otel-collector \
  --project=brad-os \
  --region=us-central1 \
  --member='serviceAccount:brad-os-api@brad-os.iam.gserviceaccount.com' \
  --role='roles/run.invoker'
```

Do not add a public invoker binding.

## Version and site controls

The defaults are pinned to upstream `0.167.0` and Datadog US5. Override
them for an operator deploy without rebuilding instrumentation clients:

```bash
export BRAD_DATADOG_SITE=us5.datadoghq.com
export BRAD_DATADOG_API_KEY_SECRET_VERSION=1
export BRAD_OTEL_COLLECTOR_VERSION=0.167.0
export BRAD_OTEL_COLLECTOR_DIGEST=sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0
```

`BRAD_OTEL_COLLECTOR_VERSION` must be a three-component numeric version.
When changing it from `0.167.0`, also set `BRAD_OTEL_COLLECTOR_DIGEST` to
that release's manifest digest; an unpinned version is rejected.
`BRAD_DATADOG_SITE` must be a supported Datadog site parameter
(`datadoghq.com`, `us3.datadoghq.com`, `us5.datadoghq.com`,
`datadoghq.eu`, `ddog-gov.com`, `us2.ddog-gov.com`, `ap1.datadoghq.com`,
`ap2.datadoghq.com`, or `uk1.datadoghq.com`). The secret version must be a
positive integer; `latest` is rejected.

Changing the site, key version, or Collector version only redeploys the
Collector. The API, CLI, iPhone, and Watch keep using the same stable
Collector URL and do not need rebuilds.

## Deploy the Collector

The deploy requires a clean, committed worktree. Review first; plan mode is
read-only and does not read the secret:

```bash
npm run deploy:otel-collector -- --plan
npm run deploy:otel-collector -- --execute
```

The command:

1. builds the wrapper image with Cloud Build using the pinned upstream image
   and `deploy/otel-collector/cloudbuild.yaml`;
2. resolves the wrapper image's immutable Artifact Registry digest;
3. deploys `brad-os-otel-collector` with the explicit resources, scaling,
   probe, `--no-cpu-throttling`, `--no-allow-unauthenticated`, `DD_SITE`,
   and `DATADOG_API_KEY` secret binding;
4. reads the Cloud Run service back and rejects configuration drift;
5. prints the stable service URL, immutable image, site, secret version,
   required IAM reminder, and API telemetry URL values.

The command does not deploy the API or modify IAM. Protect the deployed
image digest with `retain-*` tags per
[Container image retention](../ops/container-image-retention.md).

## Deploy the API candidate with telemetry

Set the Collector URL printed by the deploy command and configure the
existing API candidate deployment:

```bash
export BRAD_CLOUD_RUN_SERVICE_URL=https://YOUR-API-SERVICE.run.app
export BRAD_TELEMETRY_ENABLED=true
export BRAD_TELEMETRY_COLLECTOR_AUTH=google_id_token
export BRAD_TELEMETRY_COLLECTOR_URL=https://YOUR-COLLECTOR-SERVICE.run.app
export BRAD_TELEMETRY_COLLECTOR_AUDIENCE="$BRAD_TELEMETRY_COLLECTOR_URL"
export BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT=production
export BRAD_TELEMETRY_IOS_APP_ID=YOUR-FIREBASE-IOS-APP-ID
# Optional overrides understood by the API runtime:
# export BRAD_TELEMETRY_SERVICE_VERSION=release-build-id
# export BRAD_TELEMETRY_API_ENVIRONMENT=dev
npm run deploy:cloud-run -- --plan
npm run deploy:cloud-run -- --execute
```

The names above are the runtime names read by
`packages/functions/src/runtime/telemetry/config.ts`. When
`BRAD_TELEMETRY_SERVICE_VERSION` is omitted, the API uses Cloud Run's
`K_REVISION`. Use the Firebase iPhone app ID for `BRAD_TELEMETRY_IOS_APP_ID`.
The intake requires that identity for iPhone and relayed Watch telemetry.
`BRAD_TELEMETRY_COLLECTOR_URL` and
`BRAD_TELEMETRY_COLLECTOR_AUDIENCE` must be HTTPS origins with no path,
query, fragment, or credentials. Hosted deployment accepts
`BRAD_TELEMETRY_COLLECTOR_AUTH=google_id_token` only. The API deploy
read-back verifies the exact values and rejects `DATADOG_API_KEY` on the
API.

To keep telemetry disabled (the default), unset `BRAD_TELEMETRY_ENABLED`
or set it to `false`. The deploy command adds no telemetry variables and
the read-back rejects a telemetry-enabled environment in that mode. The
API's existing runtime settings, candidate tag, no-traffic posture, and
smoke checks are unchanged.

## Smoke checks

Validate the checked-in config locally with the exact pinned upstream
binary (no real key or data):

```bash
PORT=8080 DD_SITE=us5.datadoghq.com DATADOG_API_KEY=not-a-real-key \
  otelcol-contrib validate --config deploy/otel-collector/config.yaml
```

On Cloud Run, first verify that an unauthenticated request is rejected by
the service IAM front end (expect HTTP `403`, not `200`):

```bash
curl --silent --output /dev/null --write-out '%{http_code}\n' \
  'https://YOUR-COLLECTOR-SERVICE.run.app/v1/traces'
```

Then authenticate through the Cloud Run proxy and send the isolated
synthetic fixtures (all use `service.name=brad-os-smoke`). The active
operator account must be allowed to invoke the service (`roles/run.invoker`
or an owner-equivalent role):

```bash
gcloud run services proxy brad-os-otel-collector \
  --project=brad-os --region=us-central1 --port=8090
```

In another terminal:

```bash
for signal in traces logs metrics; do
  curl --fail --silent --show-error \
    -H 'Content-Type: application/json' \
    --data-binary "@deploy/otel-collector/smoke/$signal.json" \
    "http://127.0.0.1:8090/v1/$signal"
done
```

HTTP `200` means the Collector accepted and queued each batch; it does not
prove Datadog ingestion. Confirm the `brad-os-smoke` service appears in
Datadog logs, traces, and metrics for the configured site before moving
traffic. Check `otelcol_exporter_*` metrics for exporter failures and queue
drops separately. Do not treat local config validation or contract tests as
live Datadog verification.

## Coordinated cutover

After verifying the candidate, promote the API revision using the existing
Hosting pin workflow. In the same session, update the CLI and install the
signed iPhone and Watch builds with `BRAD_OS_HOSTED_TELEMETRY=YES`. Enable
hosted CLI export with `BRADOS_TELEMETRY_ENABLED=1` and
`BRADOS_TELEMETRY_PROVIDER=hosted`. The CLI uses its existing
`BRADOS_APPCHECK_TOKEN` and needs only HTTPS access to BradOS.

Run a read on the CLI, use an API-backed screen on the iPhone, and start or
end a Watch workout. Check Datadog for `brad-os-api`, `brad-os-cli`,
`brad-os-ios`, and `brad-os-watch`. Match the client and API spans by trace ID.

### Datadog dashboard and alerts

Use one dashboard for the four `brad-os-*` app services. Filter the production
API panels to `brados.api.environment=prod` and the production deployment
environment so development traffic on the same API does not count.

| Panel | Data to use |
| --- | --- |
| API traffic, errors, and latency | `brad.api.requests`, `brad.api.errors`, and `brad.api.request.duration` |
| Export health | Collector `otelcol_exporter_*` metrics, API `Telemetry export failed` logs in Cloud Logging, and `brad.telemetry.queue.dropped` |
| CLI outcomes | `cli.command.completed` events grouped by `brados.command` and `brados.outcome` |
| iPhone and Watch health | `brad.ios.api.errors`, `ios.health_sync.completed` events, `brad.watch.connectivity.failures`, and `watch.rest_timer.sync.failed` events |

Start with alerts for sustained API errors, failed exports, and repeated
client failures. Set log retention and quotas before enabling hosted export
and adjust thresholds against normal usage after cutover.

## Rollback

If shipping telemetry causes trouble, turn it off at the API source first
and restore the known-good API revision/Hosting pin using the
[Cloud Run rollback runbook](../ops/cloud-run-rollback.md):

```bash
export BRAD_TELEMETRY_ENABLED=false
unset BRAD_TELEMETRY_COLLECTOR_AUTH BRAD_TELEMETRY_COLLECTOR_URL \
  BRAD_TELEMETRY_COLLECTOR_AUDIENCE BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT \
  BRAD_TELEMETRY_SERVICE_VERSION BRAD_TELEMETRY_API_ENVIRONMENT \
  BRAD_TELEMETRY_IOS_APP_ID
npm run deploy:cloud-run -- --plan
npm run deploy:cloud-run -- --execute
```

The new API candidate has no telemetry environment variables; promote or
restore the known-good API revision and Hosting release using the existing
rollback workflow. Client queues expire while intake is unavailable, so
CLI, iPhone, and Watch binaries can stay installed.

To roll the Collector back without changing clients, restore the previous
Collector Cloud Run revision or redeploy the previous pinned image digest:

```bash
gcloud run revisions list \
  --service=brad-os-otel-collector --project=brad-os --region=us-central1

gcloud run services update-traffic brad-os-otel-collector \
  --project=brad-os --region=us-central1 \
  --to-revisions=KNOWN_GOOD_REVISION=100
```

For an emergency stop with no prior telemetry-free Collector revision,
disable API telemetry as above and optionally remove the API service
account's invoker binding (an operator IAM change):

```bash
gcloud run services remove-iam-policy-binding brad-os-otel-collector \
  --project=brad-os --region=us-central1 \
  --member='serviceAccount:brad-os-api@brad-os.iam.gserviceaccount.com' \
  --role='roles/run.invoker'
```

Do not delete the service, secret, or Cloud Logging history during rollback.

## Recorded versioned IDs

For each rollout, record the Datadog site, upstream Collector version and
digest, wrapper image digest, Collector Cloud Run revision, `DATADOG_API_KEY`
version, API revision, and Hosting release. To rotate the key, add a new
Secret Manager version, set `BRAD_DATADOG_API_KEY_SECRET_VERSION`, redeploy
and smoke the Collector, then disable the prior version. Keep the API
service account excluded from the secret grant.
