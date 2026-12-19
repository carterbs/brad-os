# Rust scheduler specification

This is the behavioral contract for the [Rust reducer](../../tools/dev-cli/src/factory/mod.rs). [Decisions](decisions.md) set the policy. Algorithms and names below are proposed. See [persistence](persistence.md) for transaction boundaries and [verification](verification.md) for executable acceptance scenarios.

## Determinism boundary

Use a Rust library for transitions and a local service for I/O. Make invalid combinations difficult to represent with typed IDs, enums, checked arithmetic and validated constructors. A successful compile alone cannot establish protocol safety.

```rust
// Illustrative public surface. The host supplies all observations.
pub fn decide(state: &Snapshot, input: &Envelope, policy: &Policy)
    -> Result<Transition, Rejection>;

pub struct Transition {
    pub expected_version: Version,
    pub changes: Vec<Change>,
    pub effects: Vec<Effect>,
    pub events: Vec<DomainEvent>,
}
```

A snapshot contains the committed sequence, logical clock, project policy versions, intent and plan revisions, graph, claims, budgets, Git observations, sessions and release boundaries. An envelope carries source, unique input ID, authenticated actor, schema version, expected entity revision, recorded time and payload. Persist a total input order at ingestion. An identical sequence, initial snapshot, reducer version and resolved policy must produce identical ordered outputs. Concurrent arrivals may have different recorded orders.

- No IO, random values, implicit clocks, model decisions, floating point cost comparisons or hash iteration order inside the reducer. Use ordered collections and integer units. Derive effect keys from project, input sequence, effect kind and ordinal. Store externally generated IDs as observations.
- Advance logical time only on recorded observations. Clamp backwards clock readings to the previous value. Treat a suspicious jump as a reason to reconcile, never proof of worker termination.
- Distinguish input rejection (invalid or unauthorized command) from a domain transition (observed failure). Duplicate requests return their stored response. Conflicting payloads under the same identity stop processing that identity.
- Wake on a command, completion, deadline, capacity change or recovery. Persist deadlines. A periodic reconciliation scan covers missed callbacks. Inference cost for idle ticks is zero.

## State machines

### Foreman agreement

Dot brings the owner a short proposal with the outcome, constraints and acceptance criteria. Dot interprets the answer in that conversation. A clear yes is sufficient. Rejection or silence leaves the proposal inert. Ask about ambiguity or changed scope in that same conversation. Approval applies separately to each selected idea.

The required MCP operation is `live_accept_proposal`. One call submits the agreement for planning. No per-ticket operator registration, separate approval in Codex, transcript scraping or second confirmation is part of this protocol.

- Authenticate the foreman at the transport or exclusive launcher boundary. Bind the principal to a single project. Never accept the caller's role, project or an approval flag as authority. A shared connector available to other agents cannot grant this role merely by naming a tool.
- Dot supplies an immutable proposal key, reviewed intent digest, decision reference, stable request ID and expected scheduler version. The reference is for audit and deduplication. Dot's authenticated action attests to agreement. The factory does not infer consent from the text of a message.
- Store the structured intent before review. For existing plain text, preserve the complete proposal as the outcome and show the derived constraints and criterion before approval. Recompute its digest over the exact outcome, constraints, criteria and optional artifact type. Reject missing, changed, superseded or already linked proposals. The host resolves the protected main SHA, allocates a fresh issue ID and applies project priority policy. No caller-selected refs, replacement intent or executable instructions in the approval payload.
- Durably enqueue one existing Dot `Agree` command with those bindings. The scheduler transaction consumes the decision, links the proposal and creates one issue with one planning task. Admission can wait for capacity. Keep all worker limits, verification, CI and protected merge rules unchanged.
- Return a durable receipt. After a timeout or restart, look up the same request before retrying. Identical retries return the original status. Reject reuse with different arguments. A concurrent loser must reconcile the existing link or refresh after a stale version. A queued receipt does not prove adoption. Surface a failed submission to Dot.
- A rejection creates no work. A material change needs a fresh proposal and agreement. Legacy registered approvals remain valid only for their original scope.

The [admission model](../../formal/factory/Foreman.tla) starts after authentication and intent binding. It checks the reducer. The [MCP adapter](../../factory/mcp/README.md#direct-foreman-approval) exposes this operation only on a dedicated trusted Dot launch. Authentication is a deployment assumption. Every caller of that port has foreman authority.

### Scoped recovery

The [trusted recovery port](../../factory/mcp/README.md#stopped-task-recovery) records the exact issue, task, provider run, scheduler version and action in the mailbox. Only Dot may submit. The reducer repeats the checks at consumption. Require a current blocked assignment with a matching stopped provider binding, no outstanding ownership question and no hold. Scope-preserving guidance uses the normal Resolve transition. It carries optional suggestions to the successor through parent feedback.

Changing scope requires an unused owner decision, a reviewed and unlinked structured proposal, both digests, and a settled issue without a PR. The Amend transition and new proposal link commit together. The previous decision, history and stopped runs remain available. The replacement graph must pass every existing policy check. Prior results cannot satisfy the new revision.

### Intent and issue

Proposals are inert. An authorized approval command records the exact outcome, constraints, acceptance criteria, project, digest and decision reference. Atomically consume the approval once, link any proposal and create one issue plus a Sol planning task. Direct agreement needs no prior proposal. No PR, comment, model output or label can manufacture approval.

| From | Guard or input | To and action |
| --- | --- | --- |
| Planning | Valid plan for current intent | Active, insert the whole graph |
| Planning | Invalid graph or unsupported capability | Blocked, return precise violations to Dot |
| Active | All tasks satisfied, only Check or Review tasks, no PR | Verified, record evidence completion without a merge or release input |
| Verified | Dot ContinueArtifact with the current artifact run and expected version | Active under the same agreement and repair budget. The old run becomes unavailable. |
| Verified | Feedback on a task | Active, reopen the affected work and invalidate dependent results |
| Active | Code integrated and required tasks satisfied | Candidate, reconcile the single issue PR |
| Candidate | Changed base, review feedback or failed acceptance | Active, invalidate affected evidence and schedule repairs |
| Candidate | Current merge policy satisfied | Merging, enqueue guarded merge |
| Merging | Confirmed matching merge on main | Merged, store SHA and append one release input |
| Merging | Ambiguous provider result | Stay merging and reconcile before further writes |
| Any open state | Blocker or changed intent | Suspend affected dispatch, record reason and inform Dot |
| Blocked | Recorded resolution and valid revision | Re-evaluate from the last safe state |
| Open | Cancellation | Stop new claims, reconcile outstanding effects, then mark cancelled if unmerged |

A confirmed merge wins a cancellation race. Keep an audit record. Never silently revert main. Dot can revise a plan within intent. Product scope changes require a new agreed revision. Fence old runs, preserve historical results and invalidate dependent work before activating a replacement graph. A merged issue stays merged through release failures.

### Plan validation

The local Planner emits up to 128 tasks with stable keys, kind, objective, evidence, dependencies, approved paths, acceptance criteria and any review subject. Rust supplies project and intent identity, local routing, model tier, effort and assignment rationale. Code and Check use Worker, Review uses Inspector, and Integration uses Integrator. Foreman is outside dispatch. A code plan requires exactly one Integration task listing every other task as a direct prerequisite. Evidence-only plans omit Integration. An [artifact intent](artifacts.md) requires one Check with empty paths covering all criteria. A planning run is charged to its issue. Its graph excludes the bootstrap planning task. Require a nonempty delivery plan, unique keys, known references, no self edges, and a complete topological traversal. Require each acceptance criterion to map to a check or explicit evidence. Check positive limits, project identity, intent digest, allowed model/runner pairs, allowed paths and reserved resources. Review cannot depend on its own approval. Reject partial graphs as a unit.

Record the canonical graph hash and revision. Re-submission of the same graph is idempotent. A changed graph requires an explicit revision command. Validate structure and authority mechanically. The planner owns semantic adequacy. No additional model evaluates the plan.

### Task and run

| Task state | Transition |
| --- | --- |
| Waiting | Becomes ready when every prerequisite has current completion evidence. For code this includes integration into the issue branch. |
| Ready | One successful reservation moves it to assigned. Eligible tasks without capacity remain ready. |
| Assigned | Running, resuming or reconciling a single run. An agent report alone cannot release a slot. |
| Checking | A stopped session has returned artifacts. Run deterministic checks and prepare integration outside the queue lock. |
| Integrating | Publish a verified candidate against the expected issue ref. On success mark satisfied. A non-code task can finish directly from checking. |
| Repair | Send findings to the original worker when eligible. Resume the session when possible. Preserve old evidence and supersede stale results. |
| Backoff | Re-enter ready only at or after the recorded retry deadline. |
| Blocked | Needs an explicit resolution. Independent work may proceed. |
| Satisfied | Dependency satisfied for a specific input revision. Invalidate affected dependents if that evidence changes. |
| Cancelled | No further work for this revision. Retain history. |

A run is a metered execution attempt. Reserve before launch. Track reserved → launching → running → stopped with a terminal outcome (submitted, transient failure, blocked or cancelled). A pending cancellation or unknown launch result remains occupied in reconciliation. A running agent may test and fix repeatedly inside a run. A new invocation of a stopped session gets a new run ID with the prior run as parent and may reuse its session ID. A review finding alone never consumes a transient retry. Reopening a task for feedback must suspend affected dependents, including stale review or merge effects. Re-evaluate them against fresh inputs.

### Task-scoped model and effort override

Only the authenticated Dot launcher can request `live_override_task_model`. Bind each request to the issue, task, exact queued state or current run, expected scheduler version, requested tier and effort, bounded rationale and stable request ID. The mailbox records the Dot actor and full requested settings. The reducer repeats every eligibility check at consumption. An identical request ID replays its receipt; changed arguments, an old version, a stale run, an unsupported runner policy or an unavailable role/provider pair are rejected without changing task state.

The trusted Agents manifest must explicitly list the role's `(tier, provider model, effort)` capability, and the runner policy must allow the same tier and effort. The service checks those settings again before `thread/start` or `thread/resume`, then checks the provider's effective model and effort in the returned App Server settings. Configuration changes affect the deployment digest. The task graph and its approved model remain immutable; the override is a task-local runtime overlay. Queued work enters ordinary capacity admission. A confirmed stopped run must still have the exact bound session, current revision and no ownership question, recovery barrier or hold.

For a live run, the scheduler keeps the original claim while Dot's exact-turn request is in flight. Before the service sends one `turn/interrupt` for the saved thread and turn, it durably records `checkpoint_sending` and spends the one-shot effect. An ambiguous send is never retried. After restart it only reconciles the exact binding; if the provider still appears active, the claim stays occupied until stop evidence arrives. A fresh idle `thread/read` for the same latest turn with complete history and terminal tool outcomes proves the checkpoint. Its digest binds the issue, task, revision, old run and complete thread snapshot, including transcript and item contents. A missing binding, partial history, active tool, attention request or unverified stop leaves the claim occupied and blocks admission of a successor. An unrelated run and binding remain unchanged.

After that verified stop, normal refill admits one successor under the same issue, task and revision, with the old run as parent and the approved runtime overlay. The successor resumes the saved Codex thread in the same assigned workspace, so its conversation, completed file operations and worktree remain available; this is a logical successor run, not a fresh thread. Late callbacks for the stopped run cannot change the successor. Readback separates requested tier/model/effort from actual launch settings. Actual values remain `null` until the service verifies them; a mismatch quarantines the run and blocks the override rather than claiming success. Only the trusted foreman read exposes the actor, rationale, old and successor run IDs, checkpoint digest, disposition and actual settings.

The bounded handoff state machine and premature-launch negative control are in [TaskOverride.tla](../../formal/factory/TaskOverride.tla). The MCP and scheduler fixtures use SQLite, a disposable Git repository and a scripted loopback App Server. They do not send live provider traffic or exercise deployment credentials.

## Selection and continuous refill

The reducer uses P0 through P3, where P0 is highest. Set a positive aging interval A. For an eligible task compute effective rank as max(0, base rank minus floor(eligible wait / A)). Preserve ready time across capacity misses. Break ties by earliest ready sequence, issue ID and task key. Bound arithmetic and define all ties. This is conditional fairness under available compatible capacity and finite task durations.

1. Apply the input. Reconcile changed ownership, dependencies and evidence before issuing new work. On startup, reconcile outstanding launches first.
2. Count occupied claims including uncertain launches and pending stops, once per run. Apply global and per-runner limits, exclusive resources and configured budget holds. Reducing capacity stops new launches until usage fits. Never kill a healthy session just to meet a new limit.
3. Scan ready tasks in rank order. Skip ineligible work with a reason. A busy Mac cannot block cloud work. Prefer the plan's approved runner order, then stable runner ID. Never fall back to an unauthorized host or model.
4. For each fit, subtract capacity immediately in the working snapshot, reserve a unique generation and emit one launch or resume effect. Check declared exclusive resources against both old and newly selected claims. Treat approximate path overlap as a planning hint unless explicitly exclusive.
5. Commit together. Execute effects after commit. Refill on each individual completion. Git, model calls, CI, reviews and QA cannot hold the scheduling transaction.

Example with five slots. A and B run, C is launching, D has unknown status, E has confirmed stop and local verification pending. Four worker slots remain occupied. F depends on E and waits for integration. G needs an unavailable Mac. H is independent Cloud work. Admit H immediately. If E needs repair it re-enters normal selection. Track signing, simulator and expensive test capacity separately.

## Failure classification

| Observation | Deterministic response |
| --- | --- |
| Confirmed transient infrastructure or execution failure | Retry same model after delays of 30 s and 120 s. After two retries block and send Dot the history. Persist the count across restart. |
| Lost connection, missing heartbeat, timeout without proof of exit | Query provider and retain claim. Escalate unresolved ownership. Never blind-relaunch. |
| Failing test, review finding, integration conflict | Return evidence to the implementing worker. Preserve progress, rerun affected checks and keep independent work moving. |
| Worker cannot finish, missing dependency, repeated lack of progress or exhausted budget | Block affected work and request Dot resolution. No automatic promotion to a costlier model. |
| Intent ambiguity | Dot resolves within agreed scope or seeks owner agreement on changed intent. |
| Malformed provider response or wrong actual model | Quarantine result, reconcile usage and ownership, alert Dot. |
| Storage failure or invariant violation | Stop dispatch, preserve evidence and recover state before further effects. |

Do not reset the failure counter on a new session ID. Reset after verified progress to a new stage or an explicit recorded resolution. A retry budget is distinct from a repair budget. No limit may cause unverified work to count as done.
