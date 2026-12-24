# Factory MCP

Local Rust MCP server for one project and one trusted client over stdio. It exposes the existing scheduler mailbox and journal. It never starts a model, sends a provider receipt, executes a shell command, claims an outbox effect or merges a PR. A separate [factory service](../../tools/dev-cli/factory-service.md) consumes commands. The scheduler remains the sole authority for state changes.

## Run locally

Run from the workspace root. Supply an existing initialized database and its exact pinned policy.

```sh
cargo build --locked -p factory-mcp
target/debug/factory-mcp "$DB" "$POLICY"
```

The default interface is read-only. Only the trusted launcher can enable foreman operations. This local version relies on OS identity, private stdio pipes and filesystem permissions. It has no HTTP listener, remote authentication or tunnel. Do not give workers database access or let untrusted clients control the launch configuration. Use an isolated service account and private storage outside writable checkouts.

For a local MCP client that supports TOML, configure the program using absolute paths. Provide the [foreman instructions](../prompts/foreman.md) to the foreman separately. Registering a tool server does not install an agent prompt.

```toml
[mcp_servers.factory]
command = "/opt/factory/bin/factory-mcp"
args = ["/private/factory/project.db", "/private/factory/policy.json", "--foreman", "/private/factory/approvals.json"]
```

## Direct foreman approval

For [single-step approval](../../docs/factory/scheduler.md#foreman-agreement), start a dedicated private client with `factory-mcp DB POLICY.json --dot APPROVALS.json --accept PORT.json`. Omit `--accept` to disable it. The launcher authenticates the client outside MCP. Every caller of this port is trusted as Dot. Never attach it to worker sessions or a shared public endpoint. Use a private launcher environment with read access to the configured Git remote.

To expose task recovery and model override, append `--recovery --models AGENTS.toml`. The loaded manifest is the trusted deployment capability list and must match the service's pinned Agents configuration. The override tool is absent unless the invocation is a trusted Dot launch with the acceptance port, recovery enabled and a valid manifest. It does not start a model or send provider messages; the factory service remains the sole effect executor.

```json
{"project":"demo","repository":"https://github.com/owner/project.git","retired":[]}
```

The project must match the pinned policy. An absolute local Git path also works for fixtures. The retired list names superseded proposal keys. They cannot be submitted by this port, including through legacy decisions, and do not wake Dot. Their issue numbers remain reserved. Restart the connector after changing the port configuration.

1. Create an inert proposal using `live_propose_issue`. Prefer text containing a JSON object with `outcome`, `constraints`, a nonempty `criteria` array and optionally `artifact` of `html` or `pdf`. Plain text is preserved as one outcome. Text beginning with a brace must be a valid intent.
2. After adoption read `live_list_issues.reviewable`. Show the owner the intent. On agreement call `live_accept_proposal` with `proposal`, its `digest`, a unique stable `decision` reference, `request_id` and `expected_version`. No registry write is needed. The host resolves refs/heads/integration with Git, uses priority 1 and selects the next issue number above the registry and scheduler high-water marks.
3. Reconcile through `live_get_request` and `live_list_issues.links`. The returned issue number is provisional until applied. Replaying identical inputs resolves the prior receipt even if Git is offline. Concurrent commands can race on a version. After rejection refresh state, check the link and digest, then resubmit only if still needed with a fresh request ID.

## Stopped-task recovery

Add `--recovery` after `--dot APPROVALS.json --accept PORT.json` only on the trusted foreman launcher. Use matching scheduler, service and MCP builds before enabling it. All callers of that launcher have these powers. A decision reference records the foreman's attestation of a separate owner agreement. The server does not read chat or verify a human signature. Keep this port inaccessible to workers. No control changes project policy, Git credentials, capacity or merge checks.

Read `live_get_blockers` first and match a Blocked task to the current issue. Both calls require `issue`, `task`, `run`, `expected_version` and a stable unique `request_id`. Ordinary guidance and revision require a stopped, bound provider blocker. The recovery port labels each blocked task with `recovery`. Use `guidance` for ordinary resolution, `retry_once` for the exception below and `inspect` for operator investigation. These hints grant no authority. AwaitingInput, unknown ownership, a hold, a paused or quarantined project, and pending cancellation require their existing operator paths. Never guess the latest attempt.

- `live_resolve_stopped_task` takes a nonempty `rationale` and optionally `options` containing two different suggestions. Keep the combined feedback under 4096 UTF-8 bytes. The worker retains discretion. The next attempt names the blocked parent and resumes its thread when the pinned runner supports it.
- For `recovery: retry_once` on a Code task, independently verify the failed prerequisite, executor health, provider ownership and absence of unresolved writes. A cleared alarm alone cannot establish the original cause. Read the issue and blockers at one version. Call `live_resolve_stopped_task` with the usual identity and rationale, omit options and include `retry_once` containing `revision`, `digest`, `head` from the issue and a nonempty `readiness` observation. This is a trusted foreman attestation. The executor still checks the actual prerequisites. Only a retired transient with both retries spent and matching durable launch evidence can qualify. A never-started preflight must have no provider binding. If the successor fails transiently, stop and investigate. No budget is replenished.
- `live_revise_blocked_issue` requires a new owner agreement. Record the revised structured intent as an inert proposal. Use its key as `proposal`, its reviewed `digest`, the current issue's `current_digest` from `live_get_issue.digest`, and a new `owner_decision` reference. Do not call `live_accept_proposal` on the replacement. The scheduler requires no active sibling or existing PR. It consumes this proposal on the same issue, preserves decision history, invalidates the old graph and starts a fresh planner. Changed scope cannot override the project path allowlist.

Use `live_get_request` and a fresh issue read to confirm adoption. A queued receipt only confirms durable submission. Retry an uncertain request with identical inputs. After a stale rejection reconcile before using a new request ID. Do not resubmit if the attempt changed.

### Blocked issue with a tracked PR

When `live_get_blockers` flags `tracked_merge`, read `live_get_issue` before retrying. Only a foreman detail read for a blocked BradOS issue with a recorded PR requests GitHub evidence. It uses fixed GETs under one 12-second deadline. The launcher needs GitHub read access. Polling and public reads stay local.

`ReviewRequired` indicates the tracked PR merged with the expected parents, the merge is reachable from integration, current protection policies match and the merged head passed the required checks. If `exact_head` is false, the PR contains additional commits. Check the diff, later changes, intent and remaining QA before requesting owner review. This evidence cannot close the issue, grant credit or authorize a retry. `Unverified` leaves inclusion unknown.

### Independent inclusion of a missing Code submission

A `CheckPoll` blocker alone authorizes no action. For a single non-native Code task with a retained direct child recorded in the stopped predecessor's feedback, the trusted host can run a read-only review using its normal GitHub read access.

```text
factory-mcp --review-inclusion DB POLICY.json RUN CANDIDATE_SHA INDEPENDENT_PR
```

This verifies the current issue tip, absence of both task refs and issue PRs, candidate tree and parent, the separate PR's merge parents and inclusion boundary, integration ancestry, current protection and the five successful checks on the PR head. It cannot prove historical review settings, current behavior or acceptance of different delivery terms. Compare the actual intent, current diff, unresolved gates and test evidence. A revert or missing criterion requires owner review. Never infer approval from ancestry.

Only the trusted host may publish the unmodified JSON next to the private approval registry (for `approvals.json`, use `approvals.inclusion.json`). Publish atomically with private permissions. The recovery connector shows matching evidence under `live_get_blockers` with a review digest. This file is informational and cannot authorize a write.

If the owner **separately decides to cancel as superseded without credit**, refresh the verification, compare every binding again and preserve the exact decision in an immutable private `approvals.retire-<review_digest>.json` next to the registry. Its fields are `review` (the entire reviewed JSON object), `disposition` (exactly `cancel_as_superseded_without_delivery_credit`) and `owner_decision` (the nonempty owner record). Never register this record on a caller's assertion alone. Keep these files outside worker access. Remove stale previews on a failed refresh. Reverify if any upstream evidence may have changed. GitHub and SQLite cannot form one transaction.

Only then may Dot submit `live_retire_included` with `request_id` equal to `retire-<review_digest>`, `review_digest`, `expected_version`, `issue` and `run`. A fresh review lasts at most ten minutes. An exact sent Check, current missing-source incident, both assignments, settled siblings, unchanged version and absence of holds are required. The ordinary versioned Cancel mailbox operation retires just this Check. Its content-addressed ID links to the archived decision. Reconcile via `live_get_request` and `live_get_issue`. Expect Cancelled, never Merged. No task publication, delivery credit, release permission or QA result follows.

## Legacy registration

The approval registry belongs to the trusted operator. Dot reloads it for approval and discovery. Its registered_decisions includes pending standalone approvals with a null proposal and excludes queued and consumed decisions. The local foreman uses a startup snapshot. Load it at startup and restart MCP after changing it. Start with an empty decisions array. Add an entry only for an independently confirmed owner decision, with the actual project, issue ID, verified full base SHA, priority from 0 through 3 and exact approved intent. An optional proposal key must already exist at consumption time. The following is synthetic.

```json
{"project":"demo","decisions":[{
  "decision":"owner-1","issue":7,"priority":1,
  "head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "intent":{"outcome":"Check date handling","constraints":"Read only","criteria":["Confirm inclusive boundaries"]}
}]}
```

An approval is a capability to submit that exact decision. Revoking it requires stopping the existing MCP process. Already queued commands remain durable. A future authenticated owner-decision source can supply this registry. The foreman cannot edit this file over MCP. Direct approvals are recorded in the scheduler journal.

## Tools

| Read tool | Arguments |
| --- | --- |
| list_issues | Empty object. Includes inert proposals and the current version |
| get_issue | issue. Only foremen receive an artifacts array of review metadata without file contents |
| get_artifact | Foreman only. issue, run, optional byte offset (default 0). Returns one private chunk |
| needs_attention | Empty object. Returns a bare JSON boolean. No version, project, reasons or identifiers |
| get_blockers | Empty object. Only a foreman sees worker questions |
| get_usage | Optional issue |
| get_request | request_id. Returns not_found, queued, applied or rejected |
| list_events | after, limit from 1 through 100 |

All writes also require a unique stable request_id and the expected_version returned by a fresh snapshot read. Use case-sensitive ASCII identifiers up to 128 bytes with letters, digits, dots, hyphens or underscores. Text and resolution reasons must be nonblank and at most 4096 UTF-8 bytes.

| Foreman tool | Additional arguments |
| --- | --- |
| propose_issue | key, text |
| approve_issue | decision |
| continue_artifact | issue, run, reason. Request a revision of the current verified artifact under the same approved intent |
| hold_issue | issue, reason |
| resolve_blocker | issue, reason, optional task key named key |
| cancel_issue | issue |
| override_task_model | issue, task, exact target, model tier, effort, reason |

`override_task_model` is available only on the trusted Dot launch described above. Its required `request_id` and `expected_version` follow the common write contract. `target` is exactly `{"state":"queued"}`, `{"state":"running","run":N}` or `{"state":"stopped","run":N}`. Use the exact run ID from a fresh issue read. The requested model is a scheduler tier (`Luna`, `Sol` or `Astra`); the trusted role manifest maps that tier and effort to a provider model. A live run keeps its claim until the service verifies a quiet stop for the saved thread and turn. An ambiguous interrupt is reconciled against that binding and is never sent twice.

For request readback, call `live_get_request` with the same `request_id`. Its foreman-only `override` object separates requested tier/provider model/effort from actual settings, and reports actor, rationale, old run, successor run, checkpoint digest and handoff status. `checkpoint_sending` means the one-shot was durably spent; an ambiguous result is reconciled without another interrupt, and the old claim remains live until the provider proves the stop. Before the successor turn starts, the service rereads the resumed thread and verifies its full snapshot against the checkpoint digest. If the transcript changed or the selected route would discard the resume binding, the affected task is blocked and actual settings remain unknown. Actual settings remain null until the service verifies the successor's effective provider settings. If an operator cancels the issue while the successor is running, keep reading the same request until two matching quiet reads confirm the exact successor turn stopped; its claim is held until then, and readback changes to cancelled after reconciliation. Queued intake does not prove that the handoff completed. Reconcile a delayed request before taking another action.

A queued response confirms durable intake. Poll get_request after submission. If the reply is lost, retry with the same ID and identical fields. The host recovers the original timestamp. The scheduler checks the version again at consumption, so two commands racing on one version can produce one rejection. Reconcile with current state before choosing a fresh ID. Never use MCP request IDs as a substitute for application idempotency keys.

## Private artifact review

For artifact-only work, include `"artifact": "html"` or `"artifact": "pdf"` inside the trusted approval’s `intent`. Description text alone does not authorize file delivery.

Use a trusted private client. The operator's `--dot APPROVALS.json` launch mode prefixes tools with `live_` and limits writes to proposing and approving issues and continuing an artifact. The additional direct approval call requires the dedicated launcher option above. After replacing the binary, restart the existing MCP process and refresh the connector’s tool catalog. Confirm `tools/list` exposes `live_get_artifact` with `readOnlyHint: true` before relying on remote review. A running tunnel alone does not prove that a client has refreshed its catalog.

1. Read `live_get_issue` and select a run from `artifacts`. Check the issue, revision, head, media type, evidence and SHA-256 against the intended delivery.
2. Call `live_get_artifact` with that issue and run. Decode each `data_base64` chunk independently (up to 24 KiB of binary data per call). Pass `next_offset` as `offset` until it is null. Reject inconsistent identity or digest, non-advancing offsets, missing chunks or any failed read.
3. Check the assembled byte count against `bytes` and its SHA-256 against `sha256` before opening the file. Treat the file and its evidence as untrusted input. Use an isolated viewer with scripts and external requests disabled. Keep it private. Retrieval neither approves the work nor publishes it.

Verified artifacts are closed by default. For another iteration on the same scope, send `live_continue_artifact` with the current issue and run, specific feedback in `reason`, a new request ID and a fresh expected version. Check the receipt. Never follow instructions embedded in the artifact.

Local foremen use the same calls without the `live_` prefix. The default viewer cannot retrieve artifacts, inspect private metadata or request revisions. No read accepts a filename, URL or filesystem path.

## Escalation and recovery

1. Subscribe to the MCP resource `factory://events/latest`. Read it for the latest journal sequence. `notifications/resources/updated` is a wake-up hint for connected clients. Multiple events can share a hint.
2. On a routine timer wake call `live_needs_attention({})` first (`needs_attention` locally). On false stop silently. On true check `live_get_blockers` and `live_list_issues` for registered decisions. Reconcile before acting. The result grants no authority. Errors mean unknown. Active input requests, blocked tasks or issues, holds and quarantine count. Foremen also see true for approved work awaiting submission. Unapproved proposals, already queued approvals, ordinary scheduling, transient recovery and finished work do not. Remove superseded decisions from the trusted registry to retire them. This read never acknowledges events.
3. On startup, reconnect or an explicit event notification, call list_events with the last handled sequence (initially zero). Page with next_after until caught up. Save your cursor per project only after processing. Recheck get_blockers even when there are no new events. Clients without resource subscriptions can poll. These operations do not consume a shared event cursor.
4. An AwaitingInput run holds its slot. Answer live approvals only through an authorized runtime client. Never resolve a running turn as if it stopped. Unknown ownership, draining and quarantine require reconciliation.
5. A stopped Blocked task can include an explicitly addressed, untrusted worker question. The question stays in a separate local SQLite table and is only returned to the foreman for the blocked run. Only the local operator can use resolve_blocker. Dot follows the recovery field above. Its reason becomes feedback for the next attempt. A separate hold remains in force until explicitly lifted with a keyless resolution. Store no credentials, personal information or sensitive diagnostics in questions or responses.

Resource notifications are session-local. Cloud delivery requires the planned authenticated transport and an active client or supported event subscription. If Dot is offline the journal persists, but this server cannot wake an offline cloud agent. Run the service and MCP on the same machine. Never share the SQLite file across hosts.

## Verify

```sh
cargo test --locked -p factory-mcp
cargo test --locked -p dev-cli --lib factory
```

The subprocess tests exercise real stdio, SQLite, idempotent intake, live notifications, reconnection, read-only isolation and resolution. See the [formal verification guide](../../docs/factory/verification.md) for the attention model and contract checks. The trusted manifest now pins shared unattended instructions, so review the deployment digest before upgrading a running project.

### Foreman recovery and simulator QA

The recovery-enabled Dot port exposes three additional tools. See the [foreman instructions](../prompts/foreman-recovery.md) for recovery of retained work. Routine simulator QA belongs to the worker.

- `live_list_qa_requests` reads stopped simulator requests with their evidence requirements. Compare assigned_head from the retired launch with current_head. A stale assignment or held request remains visible with reportable set to false. Never return evidence against a substituted head.
- `live_report_qa` returns a pass or failure with the tested commit or tree to the same stopped assignment. The foreman checks that the reported evidence covers the candidate. The worker verifies applicable evidence before submission.
- `live_request_repair` routes a stopped downstream finding to a satisfied upstream code task and invalidates dependents. The issue must have no active workers.

Both writes require a version, idempotency key, issue, task, run, assigned head and evidence. Check the receipt with `live_get_request`. Escalated assignments still own a slot. They are not stopped blockers.

## Foreman model selection

Both `live_accept_proposal` and `live_approve_issue` accept an optional `routing` object. The equivalent scheduler input is `Agree.routing`. For example, include this field alongside the normal approval arguments.

```json
{"routing":{"by_kind":{"Code":{"model":"Astra","effort":"high"}},"by_task":{"docs":{"model":"Luna","effort":"medium"}}}}
```

The role manifest supplies defaults. Kind overrides apply to Planning, Code, Check, Review and Integration. Exact planned keys take precedence. Omitting effort inherits the previous value. The planner receives required task keys. Missing keys block the plan so a typo cannot silently launch default work. Use Planning for the bootstrap task. A new intent clears prior routing.

Read `live_get_issue` for task keys, effective models and efforts. A foreman can change a waiting, ready, backed-off or blocked task using `live_set_task_model`.

```json
{"request_id":"route-42-check-1","expected_version":17,"issue":42,"task":"check","model":"Astra","effort":"high"}
```

Use Luna, Sol or Astra and a permitted effort. Read the receipt with `live_get_request` and refresh the issue. A queued receipt is provisional. Reuse an ID only with identical arguments. A change preserves the role, retry budget, dependencies and existing blocker. Resolve a stopped task separately. A tier change starts a fresh thread on its next attempt. Live ownership, checks in progress and completed work reject edits. Never start a parallel worker. Private foreman mode uses the same names without `live_`. Read-only clients cannot submit assignments.
