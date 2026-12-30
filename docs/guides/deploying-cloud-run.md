# Deploying the BradOS Cloud Run API

The primary API is one Cloud Run service:

| Setting                      | Value                                                                  |
| ---------------------------- | ---------------------------------------------------------------------- |
| Project                      | `brad-os`                                                              |
| Region                       | `us-central1`                                                          |
| Service                      | `brad-os-api`                                                          |
| Artifact Registry repository | `brad-os-api`                                                          |
| Image                        | `us-central1-docker.pkg.dev/brad-os/brad-os-api/brad-os-api:<git-sha>` |
| Runtime service account      | `brad-os-api@brad-os.iam.gserviceaccount.com`                          |
| Cloud Tasks queue            | `brad-os-strava`                                                       |
| Task OIDC service account    | `brad-os-strava-tasks@brad-os.iam.gserviceaccount.com`                 |
| Service/revision maximum     | `1` / `1`                                                              |
| Startup probe                | `/healthz`, every 1s, 1s timeout, 60 failures                          |

The service uses request-based billing, minimum instances `0`, service-level maximum
instances `1`, revision-level maximum instances `1`, concurrency `20`, 1 vCPU, 512 MiB,
and a 180-second request timeout.

Production and local development use the same standalone Express service. No Firebase
Functions are deployed or retained as a local adapter. Firebase Hosting remains the
production front door; automated integration tests retain only the Firestore emulator.

Artifact Registry deletes unprotected builds older than 14 days while keeping the
three most recent builds per image. Before candidate validation and after promotion
or rollback, maintain the `retain-*` registry tags for current, rollback, and intentional
candidate images. The cleanup policy does not inspect live traffic or Hosting pins.
Follow [Container image retention](../ops/container-image-retention.md) as part of
every deployment; continue deploying exact image digests.

## Scaling and startup guardrails

The deploy command sets both Cloud Run scaling controls:

- `--max=1` limits the service traffic split;
- `--max-instances=1` limits each new revision, including a no-traffic revision reached
  through its candidate tag.

Cloud Run applies the lesser limit when both controls apply. Both are intentional:
tag-only revisions do not count toward the service-level maximum, so the revision limit
keeps candidate validation from bypassing the one-instance cost guardrail.

The HTTP startup probe uses an initial delay of zero, a one-second period, a one-second
timeout, and a failure threshold of 60. One second is Cloud Run's minimum supported
startup-probe period. This cuts the avoidable readiness-detection delay from as much as
five seconds to about one second while preserving the previous 60-second failure budget.
The deployment readback checks both scaling annotations and every effective probe field,
including Cloud Run defaults that can be omitted from serialized output.

### Remove obsolete traffic tags after validation

After live Hosting is pinned to the validated revision and the rollback audit is
complete, remove obsolete bootstrap and candidate tags. Do not automate this step or
remove a tag still needed for current validation. First list the exact tags:

```bash
gcloud run services describe brad-os-api \
  --project=brad-os \
  --region=us-central1
```

Then remove only the confirmed-obsolete names:

```bash
gcloud run services update-traffic brad-os-api \
  --project=brad-os \
  --region=us-central1 \
  --remove-tags=bootstrap-OLD_SHA,candidate-OLD_SHA
```

This removes the tagged URLs, not the revisions or Artifact Registry images. Keep the
last known-good Hosting release, Cloud Run revision, immutable image digest, and any tag
needed by that release until a newer rollback target has been validated. Removing truly
obsolete tags is important because a tag-only revision is outside the service-level
maximum; the revision-level maximum protects new candidates, while tag removal closes
access to older revisions created before that guardrail.

## Cloud Tasks retry contract

The `brad-os-strava` queue must use this exact configuration:

```bash
gcloud tasks queues update brad-os-strava \
  --project=brad-os \
  --location=us-central1 \
  --max-concurrent-dispatches=1 \
  --max-dispatches-per-second=1 \
  --max-attempts=5 \
  --min-backoff=10s \
  --max-backoff=600s \
  --max-doublings=4 \
  --max-retry-duration=0s \
  --log-sampling-ratio=1
```

For failures that return quickly, five attempts begin at approximately 0, 10, 30,
70, and 150 seconds. The worker's Firestore claim lease is one minute: attempts two
and three cannot duplicate an active claim, attempt four can recover a claim abandoned
by a hard process exit, and attempt five remains available if that recovery attempt
also fails. A caught processing failure explicitly clears its lease, so the next
scheduled delivery can reclaim it immediately.

The zero retry duration is deliberate. The
[Cloud Tasks retry contract](https://cloud.google.com/tasks/docs/reference/rest/v2/projects.locations.queues#RetryConfig)
combines a positive `maxRetryDuration` with `maxAttempts` using an AND condition, which
would allow more than five attempts until both limits were reached. Zero disables the
duration condition, making five attempts the exact execution bound; Cloud Tasks'
task-retention limit remains the outer bound for a task that cannot be dispatched.

Keep the retry policy and claim lease synchronized. Increasing the lease beyond the
fourth-attempt offset can exhaust all five attempts before a hard-crashed claim becomes
recoverable. The one-at-a-time dispatch limit is intentional for this single-user
service and also prevents normal retries from overlapping an in-flight worker request.

Read the queue back after provisioning or updating it:

```bash
gcloud tasks queues describe brad-os-strava \
  --project=brad-os \
  --location=us-central1
```

## Prerequisites

Before deploying, confirm the Artifact Registry repository, both service accounts, Cloud
Tasks queue, IAM grants, and the existing OpenAI/Strava Secret Manager secrets exist.
Meal-plan critique/revision use JEV and need the `TYPESAFE_API_KEY` secret and runtime
service-account access to it. Intervals.icu planned rides optionally use the
`INTERVALS_API_KEY` secret and runtime service-account access to it. The OpenAI secret
remains required for unrelated features including Today Coach. The deploy command binds
exact numeric secret versions; it deliberately refuses `latest`.

Set the active versions:

```bash
export BRAD_OPENAI_SECRET_VERSION=1
export BRAD_STRAVA_CLIENT_ID_SECRET_VERSION=1
export BRAD_STRAVA_CLIENT_SECRET_VERSION=1
export BRAD_STRAVA_VERIFY_TOKEN_SECRET_VERSION=1
```

Use the actual enabled version numbers from Secret Manager rather than copying these
examples.

### Intervals.icu planned cycling calendar

The Today dashboard reads planned cycling events from the Intervals.icu calendar with
personal API-key Basic authentication. It makes one bounded `GET` for `WORKOUT` events;
BradOS never writes to the provider calendar and never sends the key to iOS.

Create the `INTERVALS_API_KEY` Secret Manager secret through the approved secret
provisioning workflow and grant the Cloud Run runtime service account access to that
secret. Do not place the API key in source, shell history, deployment arguments, app
settings, telemetry, or logs. Bind one enabled numeric version when deploying:

```bash
export BRAD_INTERVALS_SECRET_VERSION=1
```

Use the actual enabled version. When omitted, deployment continues and planned rides
show as unavailable; the deploy command does not bind `INTERVALS_API_KEY`. For a local
`dev` API, configure `INTERVALS_API_KEY_DEV` only in the server's secure local environment.
The iOS app does not receive either key.

The calendar request uses local date-only `oldest` and inclusive `newest` bounds, a
`WORKOUT` category filter, and only event ID, type, local start date, title, and duration.
A ride remains planned until the user explicitly links it to one existing canonical
BradOS ride. A same-day ride, a delayed sync, or a matching title does not complete it.
A successful refresh replaces the prior bounded snapshot, so moved and deleted events
leave their old dates. The server caches successful snapshots for five minutes and may
show a clearly stale last-confirmed snapshot for up to 24 hours when refresh fails.
Unauthorized keys, forbidden access, and connection failures have separate status text.

To rotate the API key, add a new numeric Secret Manager version, set
`BRAD_INTERVALS_SECRET_VERSION` to that version, deploy and verify the candidate's
read-back binding, then disable the prior version through the secret-management workflow.
Never bind `latest`.

### Meal-plan critique configuration

Bind an existing TypeSafe secret using its actual enabled numeric version:

```bash
unset MEALPLAN_CRITIQUE_PROVIDER
export BRAD_TYPESAFE_SECRET_VERSION=1
export JEV_MODEL=jev-1.13.0
```

JEV is the only meal-plan critique engine. `MEALPLAN_CRITIQUE_PROVIDER` is obsolete:
the deployment tool rejects any supplied value with instructions to unset it. The
variable is not deployed. The plan identifies the JEV engine, pinned model, and
TypeSafe credential binding; there is no alternate provider or automatic fallback.

`BRAD_TYPESAFE_SECRET_VERSION` is optional for the deployment tool, so missing TypeSafe
setup does not prevent unrelated API features or health checks from starting. When set,
the tool binds `TYPESAFE_API_KEY=TYPESAFE_API_KEY:<version>` alongside the existing
OpenAI/Strava secrets and checks that exact reference during deployment read-back.
When omitted, the tool does not bind a TypeSafe key and warns that critique and revision
are unavailable. Initial meal-plan generation continues working without
this key, and Today Coach still uses the preserved OpenAI secret.

`JEV_MODEL` defaults to `jev-1.13.0`. The deployment tool accepts explicit Jev versions
with three numeric components and rejects moving aliases such as `jev-latest`. It
deploys the selected pin and verifies it during read-back. This configuration does not
create secrets or grant IAM permissions.

Health checks and mocked tests do not establish TypeSafe model accuracy. Before
releasing critique/revision, evaluate representative edits and complete conversations
with a real key, checking saved state and the recorded live comparison results.

The deploy requires a clean, committed worktree. Its image tag is the full Git commit SHA.

## Review without changing GCP

```bash
npm run deploy:cloud-run -- --plan
```

The plan confirms the project, region, immutable image name, scale-to-zero settings,
candidate-only traffic posture, JEV meal-plan engine, pinned model, and TypeSafe
credential binding or missing-configuration warning. It does not read secret values.

## Build and deploy a candidate

```bash
npm run deploy:cloud-run -- --execute
```

The Rust deployment command:

1. sends the `.gcloudignore`-filtered source to Cloud Build;
2. tags the image with the full Git commit;
3. resolves the immutable Artifact Registry digest;
4. deploys a public, no-traffic candidate revision with all runtime settings explicit;
5. reads the service configuration back and rejects drift;
6. checks the candidate revision's public `/api/dev/health` and
   `/api/prod/health` routes with bounded retries;
7. prints the tagged candidate URL and digest.

For the first service creation, the command performs a two-revision bootstrap. Cloud Run
does not allow `--no-traffic` on a brand-new service, so the bootstrap revision receives
the direct Run URL while Firebase Hosting remains unchanged. The command reads that stable
`status.url`, then creates the real no-traffic candidate with both of these variables set
to that exact direct URL:

```text
CLOUD_RUN_SERVICE_URL
STRAVA_TASK_OIDC_AUDIENCE
```

On later deployments, set `BRAD_CLOUD_RUN_SERVICE_URL` to the existing direct service URL
to skip the bootstrap revision:

```bash
export BRAD_CLOUD_RUN_SERVICE_URL=https://YOUR-STABLE-SERVICE-URL.run.app
```

The deployed runtime variables are:

```text
GOOGLE_CLOUD_PROJECT=brad-os
STRAVA_TASK_QUEUE=brad-os-strava
STRAVA_TASK_QUEUE_LOCATION=us-central1
STRAVA_TASK_OIDC_SERVICE_ACCOUNT=brad-os-strava-tasks@brad-os.iam.gserviceaccount.com
CLOUD_RUN_SERVICE_URL=<direct stable run.app URL>
STRAVA_TASK_OIDC_AUDIENCE=<same direct stable run.app URL>
JEV_MODEL=jev-1.13.0
```

The tool never modifies Firebase Hosting. A candidate cannot receive normal iOS traffic
until Hosting is changed separately.

## Optional hosted telemetry

The API candidate can send OpenTelemetry to the separate IAM-authenticated Collector by
setting the runtime variables it reads:

```bash
export BRAD_TELEMETRY_ENABLED=true
export BRAD_TELEMETRY_COLLECTOR_AUTH=google_id_token
export BRAD_TELEMETRY_COLLECTOR_URL=https://YOUR-COLLECTOR-SERVICE.run.app
export BRAD_TELEMETRY_COLLECTOR_AUDIENCE="$BRAD_TELEMETRY_COLLECTOR_URL"
export BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT=production
```

`BRAD_TELEMETRY_SERVICE_VERSION`, `BRAD_TELEMETRY_API_ENVIRONMENT`, and
`BRAD_TELEMETRY_IOS_APP_ID` are optional. When `BRAD_TELEMETRY_ENABLED` is unset or
`false`, deployment adds no telemetry variables and preserves current behavior. The
API never receives `DATADOG_API_KEY`; only the Collector reads that secret. See
[Deploying the BradOS OpenTelemetry Collector](deploying-otel-collector.md) for
Collector deployment, IAM setup, smoke checks, and rollback.

## Optional Datadog Continuous Profiler

Datadog supports Node.js Continuous Profiler on Cloud Run in preview. The
profiler records stack samples from the API process and uploads them through a
pinned Datadog sidecar. Application traces, logs, and metrics continue through
the OpenTelemetry Collector. The API preload disables Datadog's automatic
instrumentation and trace export.

1. Store a dedicated US5 Datadog API key as a numeric version of the Secret
   Manager secret `DATADOG_PROFILER_API_KEY`. Give the API revision's service
   account `roles/secretmanager.secretAccessor` on this secret only. Cloud Run
   uses one identity for all containers in the revision. The deployment binds
   the key as `DD_API_KEY` to the profiler sidecar only, and the Collector keeps
   its own credential.
2. Set `BRAD_DATADOG_PROFILER_SECRET_VERSION` to the enabled numeric version,
   keep the existing OpenTelemetry settings, and run the usual `--plan` and
   `--execute` candidate commands. The sidecar adds 1 vCPU and 512 MiB to each
   profiled instance. The API's own limits, request-based billing, and
   scale-to-zero settings stay the same.
3. Send representative read-only traffic to the tagged candidate for at
   least one full reporting window (65 seconds by default). Use sustained
   activity so CPU is available while the sidecar uploads. Check
   [Datadog Profiler](https://us5.datadoghq.com/profiling) for
   `service:brad-os-api` and `version:<deployed Git SHA>`. Check the candidate
   logs for startup or upload failures and confirm the existing OTel spans
   still arrive before promotion. Tagged candidate traffic does not change
   the active Firebase Hosting revision.

Omit `BRAD_DATADOG_PROFILER_SECRET_VERSION` when deploying without profiling.
The deploy tool removes the sidecar and its preload settings in that new
revision. For an immediate production rollback, use the retained revision's
normal [Cloud Run rollback procedure](../ops/cloud-run-rollback.md).

## Validate the Strava verification challenge

The canonical Strava subscription callback is:

```text
https://brad-os.web.app/api/prod/strava/webhook
```

Every active Strava subscription must use that exact Firebase Hosting URL. Do not
register a legacy Function URL, a tagged candidate URL, or the direct `run.app` service
URL as the callback.

After deploying a new candidate, verify its read-only Strava subscription challenge
before shifting traffic. Use the secret version bound to that exact revision, keep the
secret value out of output, and validate only the HTTP status and echoed challenge:

```bash
set -euo pipefail
set +x

export BRAD_CANDIDATE_REVISION='brad-os-api-REPLACE_ME'

brad_candidate_url="$(
  gcloud run services describe brad-os-api \
    --project=brad-os \
    --region=us-central1 \
    --format=json |
    jq -r --arg revision "$BRAD_CANDIDATE_REVISION" \
      'first(.status.traffic[]
       | select(.revisionName == $revision and .tag != null)
       | .url)'
)"
brad_verify_version="$(
  gcloud run revisions describe "$BRAD_CANDIDATE_REVISION" \
    --project=brad-os \
    --region=us-central1 \
    --format=json |
    jq -r \
      '.spec.containers[0].env[]
       | select(.name == "STRAVA_WEBHOOK_VERIFY_TOKEN")
       | .valueFrom.secretKeyRef.key'
)"
brad_verify_token="$(
  gcloud secrets versions access "$brad_verify_version" \
    --project=brad-os \
    --secret=STRAVA_WEBHOOK_VERIFY_TOKEN
)"
brad_challenge="brad-os-cloud-run-$(date -u +%Y%m%dT%H%M%SZ)"
brad_response_file="$(mktemp)"
trap 'rm -f "$brad_response_file"' EXIT

brad_status="$(
  curl --silent --show-error \
    --output "$brad_response_file" \
    --write-out '%{http_code}' \
    --get "$brad_candidate_url/api/prod/strava/webhook" \
    --data-urlencode 'hub.mode=subscribe' \
    --data-urlencode "hub.verify_token=$brad_verify_token" \
    --data-urlencode "hub.challenge=$brad_challenge"
)"
unset brad_verify_token

test "$brad_status" = '200'
jq -e --arg challenge "$brad_challenge" \
  '."hub.challenge" == $challenge' \
  "$brad_response_file" >/dev/null
echo 'Strava verification challenge passed: HTTP 200 and challenge echoed'
```

Do not enable shell tracing, print the token variable, use `curl --verbose`, or retain
the response file. This GET request does not create a subscription, enqueue a task, or
write application data.

After the live Hosting cutover, repeat the verification challenge against the canonical
callback URL and read back the active Strava subscription list. The challenge must return
HTTP 200 with the exact echoed value, and the subscription's `callback_url` must match the
canonical URL exactly. A normal Cloud Run revision deployment or rollback must not require
recreating the Strava subscription.

## Validate the production image

CI builds the exact Dockerfile and starts the image. Locally, with Docker available:

```bash
npm run test:integration:container
```

This checks that the image:

- runs as the non-root `node` user;
- listens on the injected port;
- serves `/healthz`, `/api/dev/health`, and `/api/prod/health`;
- exits successfully after Docker sends `SIGTERM`.

Use `--build-only` when only an image build and non-root inspection are possible:

```bash
npm run test:integration:container -- --build-only
```

## Move iOS/API traffic

`firebase.json` contains one production Hosting rewrite:

1. `/api/**` to the pinned `brad-os-api` Cloud Run service.

The local meal-plan debug UI is not exposed through production Hosting.

The iOS URLs do not change. A physical phone continues using `/api/prod/**`; the simulator
continues using `/api/dev/**`.

Deploy a Hosting preview first:

```bash
firebase hosting:channel:deploy cloud-run-preview --expires 7d
```

After direct-candidate and preview validation, move the live Hosting front door:

```bash
npm run deploy:hosting
```

This Hosting-only command pins `/api/**` to the validated Cloud Run revision. No
Functions deployment participates.

## Roll back

Restore the retained immutable pre-cutover Cloud Run revision and its separately
pinned Hosting release. Restore the corresponding prior Doris binary and skill as a
pair, then verify their hashes and saved-plan reads. Preserve the authenticated wrapper,
cron, secrets, and unrelated configuration. Record the exact revision, Hosting version,
traffic state, and binary/skill backups before cutover so rollback requires no rebuild.

The new source contains no GPT meal-plan implementation or provider switch. An older
release's GPT behavior is available only through its retained immutable release, not
by setting an environment variable or building a GPT candidate from current source.

See [Cloud Run rollback](../ops/cloud-run-rollback.md). Rollback restores both the
last known-good Cloud Run revision and its pinned Hosting release. Firestore schemas are
unchanged, so data rollback is required only for demonstrated corruption.

## Training consistency

After deploying the API, configure a daily Cloud Scheduler HTTP POST to
`$CLOUD_RUN_SERVICE_URL/internal/tasks/prod/training-reconcile` at `0 6 * * *` in
`TRAINING_TIME_ZONE` (default `America/New_York`). Use the existing
`STRAVA_TASK_OIDC_SERVICE_ACCOUNT` and the exact `STRAVA_TASK_OIDC_AUDIENCE`
service URL, with retries for failed requests. Use the dev route only with
the corresponding dev integration credentials. The task requires a configured
Intervals.icu key, connected Strava account and token refresh credentials.

Run once after deployment. The first run reads 185 days of history in bounded
calendar requests. Subsequent runs revisit 14 days, extend back across outages
and look ahead 14 days. Check that the task returns a successful
`verifiedThrough` and that `brados training consistency` agrees. After 6 a.m.
Sunday the verified date should be Friday. If either provider fails, existing
unverified rides stay pending with “Sync delayed” until a successful retry.
Webhooks can still correct an earlier result. Do not advance verification by hand.
