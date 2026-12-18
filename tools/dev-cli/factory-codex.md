# Codex worker signals

The local Rust library in `factory::codex` handles one non-planning assignment per
dedicated initialized App Server connection. The host chooses an authorized OpenAI
model. No second model interprets the transcript.

| Evidence | Result |
| --- | --- |
| Latest matching turn completed without error, thread idle, full items, last answer `{"outcome":"submitted","reason":""}` | Submission for independent checks |
| Same conditions with `{"outcome":"blocked","reason":"Missing fixture"}` | Blocked pending resolution |
| Active turn waiting for approval or input | Attention required, keep slot |
| Failed, interrupted, missing, malformed, stale, or conflicting read | Uncertain, keep slot |

A blocker needs a nonblank single-line reason of at most 512 UTF-8 bytes.
The caller can inspect this untrusted text in memory. SQLite receives only a
fixed description to avoid persisting sensitive text. No transcript or model
claim can satisfy verification checks.

## Supervisor contract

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

The library does not provision worktrees, launch a production supervisor,
implement descendant fencing, or deliver external notifications. A caller
must supply these services. The scheduler command alone does not start Codex.

## Verification

```sh
cargo test --locked -p dev-cli --lib factory::codex
cargo test --locked -p dev-cli --test codex_signals -- --ignored
cargo run --locked -p dev-cli --example verify_factory -- /path/to/tla2tools.jar
```

The second command uses an installed Codex executable, temporary home and a
loopback Responses fixture with no credentials. Tested with 0.172.0-alpha.2.
It dispatches two assignments from the SQLite outbox, checks the exact user
and agent messages through the App Server, reopens the database and verifies
Checking and Blocked with zero claims remaining. A separate HTTP 403 replay
verifies that an unavailable gateway keeps the claim and queues observation. Run it before adopting another Codex build.

Follow the [upgrade checklist](../../docs/factory/verification.md#codex-app-server-upgrades) before changing the pin. CI compares 2,880 CodexRead snapshots with the Rust classifier and checks the pinned transport smoke, transport fixtures, SQLite recovery and the bounded
`CodexSignals` model. TLC compares the typed report decision for two successive
assignments against Rust. The model assumes authenticated identity and accurate
stop evidence. It does not verify the JSON parser or the external service.
