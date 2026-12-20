# Codex worker signals

The [local service](factory-service.md) uses one dedicated App Server over a
loopback WebSocket for several assignments. The lower-level stdio client handles
one non-planning assignment per initialized connection. Both use structured
turn evidence. No model interprets the transcript for the scheduler.

## Service assignments

The [manifest](../../factory/agents.toml) pins role settings and references
the prompts. The service selects the model and effort from the task kind.
Planner produces a graph, Worker handles Code and Check, Inspector handles
Review and Integrator handles Integration. Foreman stays outside dispatch.
The [RoleDispatch model](../../formal/factory/RoleDispatch.tla) and production
comparison check all five task kinds through two retries.

The service records the operation key before sending and binds the returned
thread and turn to the run. On resume, the new run needs its own turn.
Notifications only wake observation. The service reads the bound thread,
checks that the latest turn matches uniquely, that the thread is idle and
that known tool calls have stopped, then reads again for the result.
Both reads must confirm quiescence. This relies on exclusive App Server
ownership. These observations cannot prove that detached OS processes
have stopped. Enforce isolation and process containment on the host.

The service also stores a timestamp-only activity projection keyed by the
factory run. A successful bound turn start anchors its initial inactivity
window. Correlated `item/started`, `item/completed` and `turn/completed`
timestamps update last activity; item IDs and contents stay transient. A full,
correlated history read can restore timestamp facts after reconnect but cannot
prove a live subscription or replay boundary. Keep progress unknown until a
newer correlated lifecycle event arrives. A stale replay does not restore
coverage. Item IDs remain in a transient per-turn set so completing one tool
preserves `tool_running=true` while another observed tool is still active; an
uncertain aggregate remains null. A read that simply returns the same snapshot
does not count as progress. The foreman can inspect this on demand with
`live_get_activity`; it does not notify, alert, cancel, retry or affect dispatch.

[Artifact assignments](../../docs/factory/artifacts.md) use the factory-artifact profile and a compiled [delivery instruction](../../factory/prompts/artifact.md). The worker returns a sha256 field in addition to normal evidence. Empty sha256 is required when blocked.

Planner output includes a task list. Check and Review require the assigned
`head` and an `evidence` string with a concrete result of at most 4,096 UTF-8
bytes on submission, empty when blocked. A head mismatch keeps the outcome
uncertain. Treat reported evidence as untrusted and retain independent
repository checks. Code, Integration and the stdio client use the simpler
answer below.

| Evidence | Result |
| --- | --- |
| Latest matching turn completed without error, thread idle, full items, last answer `{"outcome":"submitted","reason":""}` | Submission for independent checks |
| Same conditions with `{"outcome":"blocked","reason":"Missing fixture"}` | Blocked pending resolution |
| Active turn waiting for approval or input | Attention required, keep slot |
| Failed, interrupted, missing, malformed, stale, or conflicting read | Uncertain, keep slot |

A blocker needs a nonblank single-line reason of at most 131072 UTF-8 bytes, excluding the optional `DOT: ` prefix.
The caller can inspect this untrusted text in memory. SQLite receives only a
fixed description to avoid persisting sensitive text. No transcript or model
claim can satisfy verification checks.

## Supervisor contract

For a host using the stdio client directly, supply the following controls.

1. Claim the launch through the scheduler outbox. Initialize an isolated local
   App Server and start or resume a thread. Enforce model, effort, checkout,
   permission policy, and transport deadlines externally.
2. Use `Client::start` once. Bind the trusted run ID, thread ID and returned
   turn ID with `Binding::new`. Return `Binding::started` to the runtime driver
   immediately. On an ambiguous launch request reconciliation by operation
   key. Never resend the turn on a timeout.
3. Use `Client::wait` for a wakeup and initial read. Also schedule independent
   reads on a bounded timer to recover missed notifications. The client is
   synchronous. Bound the wait at the transport layer, discard the connection
   on framing or transport errors, and reattach before reading again.
   Approval and input requests are surfaced without auto-answering them.
4. Call `Binding::reconcile` with the trusted supervisor's ownership observation.
   Use `Ownership::Unresolved` unless execution and all descendants are fenced
   from further edits. Keep the control connection available for a fresh read
   after fencing. On restart recover the store and use `Binding::restore` on
   the persisted session. A stale version requires another fresh read.
   An unavailable final read retains the claim even if the process exited.
5. Observe the returned signal and committed transition. A submission enters
   `Checking`. A blocker enters `Blocked`. A live wait or uncertainty requires
   continued observation. Escalate unresolved ownership without blind retries.

The stdio client leaves worktree provisioning, process supervision, descendant
fencing and external notifications to its caller. The scheduler command alone
does not start Codex.

## Verification

```sh
cargo test --locked -p dev-cli --lib factory::codex
cargo test --locked -p dev-cli --test codex_signals -- --ignored
cargo test --locked -p dev-cli --test factory_service -- --ignored
cargo run --locked -p dev-cli --example verify_factory -- /path/to/tla2tools.jar
```

CI explicitly runs both ignored integration suites on Unix with the
[pinned Codex executable](src/factory/codex/CODEX_VERSION) on PATH.
They use temporary homes and a loopback Responses fixture without live credentials.

The [stdio suite](tests/codex_signals.rs) dispatches two assignments from the SQLite outbox, checks the exact user
and agent messages through the App Server, reopens the database and verifies
Checking and Blocked with zero claims remaining. A separate HTTP 403 replay
verifies that an unavailable gateway keeps the claim and queues observation.

The [service suite](tests/factory_service.rs) starts the real App Server and
`factory-service` processes. Its normal path checks one planner turn, two
independent worker turns and their token totals. Its crash path enqueues
the agreement, kills the service with two bound worker turns and lets the
App Server finish both before restart. It checks for duplicate requests,
verifies durable bindings and SQLite replay, and expects unknown totals for
usage missed during downtime. Both paths end with one satisfied check, one
blocked check and no outstanding claims.

Follow the [upgrade checklist](../../docs/factory/verification.md#codex-app-server-upgrades) before changing the pin. Review both transports, the generated schema digest,
role prompts, output schemas, ownership checks and usage semantics together.
The service pins its deployment configuration in SQLite. Reconcile outstanding
assignments and plan a migration before changing that configuration.

CI compares 2,880 CodexRead snapshots with the Rust classifier and checks the pinned transport smoke, transport fixtures, SQLite recovery and the bounded
`CodexSignals` model. TLC compares the typed report decision for two successive
assignments against Rust. The model assumes authenticated identity and accurate
stop evidence. It does not verify the JSON parser or the external service.
