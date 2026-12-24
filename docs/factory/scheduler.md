# Rust scheduler specification

This is the behavioral contract for the [Rust reducer](../../tools/dev-cli/src/factory/mod.rs). [Decisions](decisions.md) set the policy. See [persistence](persistence.md) for transaction boundaries and [verification](verification.md) for executable acceptance scenarios.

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

Before curating each idea batch, Dot reads `live_list_rejections`. After an explicit owner rejection, `live_reject_idea` records either the exact text and current version of a stored proposal or the exact text of an idea rejected before submission, a concise rationale, the UTC decision date and a stable decision reference. The command uses the versioned SQLite mailbox and request receipt. It increments the durable revision without refilling work, creating an issue or task, claiming capacity, writing the outbox or emitting a public event. Replaying the same request returns its receipt. Stale writes and reused references are refused without replacing history. The original proposal and reference stay terminal. A materially revised idea needs a fresh proposal and fresh owner approval; Dot may cite the earlier reference.

- Authenticate the foreman at the transport or exclusive launcher boundary. Bind the principal to a single project. Never accept the caller's role, project or an approval flag as authority. A shared connector available to other agents cannot grant this role merely by naming a tool.
- Dot supplies an immutable proposal key, reviewed intent digest, decision reference, stable request ID and expected scheduler version. The reference is for audit and deduplication. Dot's authenticated action attests to agreement. The factory does not infer consent from the text of a message.
- Store the structured intent before review. For existing plain text, preserve the complete proposal as the outcome and show the derived constraints and criterion before approval. Recompute its digest over the exact outcome, constraints, criteria and optional artifact type. Reject missing, changed, superseded or already linked proposals. The host resolves the protected integration SHA, allocates a fresh issue ID and applies project priority policy. No caller-selected refs, replacement intent or executable instructions in the approval payload.
- Durably enqueue one existing Dot `Agree` command with those bindings. The scheduler transaction consumes the decision, links the proposal and creates one issue with one planning task. Admission can wait for capacity. Keep all worker limits, verification, CI and protected merge rules unchanged.
- Return a durable receipt. After a timeout or restart, look up the same request before retrying. Identical retries return the original status. Reject reuse with different arguments. A concurrent loser must reconcile the existing link or refresh after a stale version. A queued receipt does not prove adoption. Surface a failed submission to Dot.
- Rejection or silence creates no work. Dot records only an explicit rejection, never a transcript. Matching proposals and stale approval registrations are filtered from review and wake eligibility. A material change needs a fresh proposal and agreement. Legacy registered approvals cannot submit a rejected proposal or reuse its reference.

The [Foreman model](../../formal/factory/Foreman.tla) checks both acceptance and rejection guards after authentication and intent binding. The [MCP adapter](../../factory/mcp/README.md#direct-foreman-approval) exposes these private operations only on a dedicated trusted Dot launch. Authentication is a deployment assumption. Every caller of that port has foreman authority.

### Scoped recovery

The [trusted recovery port](../../factory/mcp/README.md#stopped-task-recovery) records the exact issue, task, provider run, scheduler version and action in the mailbox. Only Dot may submit. The reducer repeats the checks at consumption. Require a current blocked assignment with a matching stopped provider binding, no outstanding ownership question and no hold. Scope-preserving guidance uses the normal Resolve transition. It carries optional suggestions to the successor through parent feedback.

The separate RetryOnce action covers a terminal Code transient after two automatic retries. Require current revision, digest and head, independent readiness attestation and a sent, retired launch on that head. Either the saved binding matches the started session or both binding and start are absent. A late binding rejects the mailbox entry. Preserve the retry and repair counters, existing claims and evidence. Record parent feedback so another transient cannot repeat this exception. Ordinary admission and executor preflight still govern the successor.

When Code stopped with `Submitted` and its independent Review stopped with `Finding` at the repair limit, Dot can authorize one more coding attempt for that task revision. This is a local operator action through `factory-scheduler apply DB POLICY`. Use `actor=Dot`, `source=operator-reviewed-repair`, a unique request id, the current snapshot version as `expected` and its clock as `at`. Send `RecoverTask` with the issue, writer key and submitted run. Its `ReviewOnce` action takes the review run as `review`, the issue's `revision`, `digest` and published `head`, and a short engineering `rationale`. Use only after investigating the finding and confirming authority for another worker.

The operator must have access to both retired launch receipts and GitHub. The host checks the exact review dependency, current protection, both published refs, parent, tested tree, QA record and absence of a PR. A hold, unresolved ownership, pending mailbox entry or unavailable slot prevents the operation. The successor inherits the finding, the reviewed commit and both counters. Independent review must run again. After a lost response, repeat the identical request to read the saved receipt. A second finding stops the writer again. The MCP recovery tools and automatic retries cannot grant this exception.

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
| Merging | Confirmed matching merge on integration | Merged, store SHA and await independent release evidence |
| Merging | Ambiguous provider result | Stay merging and reconcile before further writes |
| Any open state | Blocker or changed intent | Suspend affected dispatch, record reason and inform Dot |
| Blocked | Recorded resolution and valid revision | Re-evaluate from the last safe state |
| Open | Cancellation | Stop new claims, reconcile outstanding effects, then mark cancelled if unmerged |

A confirmed merge wins a cancellation race. Keep an audit record. Never silently revert integration or main. Dot can revise a plan within intent. Product scope changes require a new agreed revision. Fence old runs, preserve historical results and invalidate dependent work before activating a replacement graph. A merged issue stays merged through release failures.

### Plan validation

The local Planner proposes worker tasks within a 128-task limit including host delivery with stable keys, kind, objective, evidence, dependencies, approved paths, acceptance criteria and any review subject. Rust supplies project and intent identity, local routing, model tier, effort and assignment rationale. Code and Check use Worker, Review uses Inspector, and Integration retains the Integrator routing identity. The private host executes current-base delivery without a model. New plans reserve no global simulator resource. Each Mac run leases a distinct device. Foreman is outside dispatch. A code plan requires exactly one Integration task listing every other task as a direct prerequisite. Evidence-only plans omit Integration. An [artifact intent](artifacts.md) requires one Check with empty paths covering all criteria. A planning run is charged to its issue. Its graph excludes the bootstrap planning task. Require a nonempty delivery plan, unique keys, known references, no self edges, and a complete topological traversal. Require each acceptance criterion to map to a check or explicit evidence. Check positive limits, project identity, intent digest, allowed model/runner pairs, allowed paths and reserved resources. Review cannot depend on its own approval. Reject partial graphs as a unit.

Record the canonical graph hash and revision. Re-submission of the same graph is idempotent. Changing the approved work requires an explicit revision command. Rebuilding its execution view does not change the agreement or spend a repair. Validate structure and authority mechanically. The planner owns semantic adequacy. No additional model evaluates the plan.

### Assignment and delivery contracts

The [ten agent stories](agent-stories.md) apply to every new service plan. The planner proposes work, dependencies and exact external inputs. Rust derives output types, the destination, role defaults and the host delivery step before dispatch. A code plan always receives one host step depending directly on every worker job. Explicit foreman routing takes precedence over role defaults. The executor uses the latest installed and verified configuration. A branch update alone does not redeploy it.

Old journal entries retain their original meaning for replay. At restart and before refill, the scheduler projects open work onto the current configuration. An unresolved previous assignment fences further launches on its old graph until the outcome is known. Preserve every criterion, including any previously assigned only to delivery. Recheck read-only results without typed evidence. Hold an already published change for verification rather than automatically publishing twice. Surface unsafe conversions for replanning. Never infer success or remove an existing safety or scope decision during migration.

| Agent or host | Declared output | Required receipt |
| --- | --- | --- |
| Code worker | Change | Observations for the assigned criteria, original head and exact tested Git tree. The host verifies publication, scope and ancestry. |
| Check or Review worker | Evidence | Observations on the assigned source. An obsolete read-only check runs again on the current source. |
| Private Check worker | Artifact | Host-captured bytes and matching digest. Dependents receive metadata only. |
| Host | Integration | Every planned job accepted, current protected checks and confirmed inclusion of the exact candidate. |

Same-issue dependencies use task keys. Cross-issue inputs name the issue, plan revision, task and expected output kind. The scheduler rejects unknown references and cycles. Waiting uses no slot. Code inputs require a verified common integration tip containing every required merge and the approved source. A new base cannot replace an existing PR through revision. A held producer can be released. A cancelled or superseded producer requires replanning before first use. Each started task retains its input receipts across attempts.

The [assignment](../../factory/prompts/assignment.md) leaves work sequencing, private rebase, implementation, local testing, self-review and in-scope conflict resolution to the worker. An unpublished checkpoint can request another turn. A repeated checkpoint or eighth consecutive continuation blocks the task. A finding identifies an eligible writer and reopens that writer's dependents. A diagnosing writer can pass a CI failure to a sibling while preserving its own previously accepted publication. An unchanged PR is reused. Approval, protected delivery and distribution authority stay with their existing owners.

### Worker resolution

When an approved task hits a routine obstacle, its worker owns the repair, tests and publication. Use `continue` to preserve private progress. A planner may choose an implementation that satisfies the entire agreed outcome with existing permissions. A missing external producer, new data access or incompatible intent still needs a decision.

With automatic recovery enabled, the executor can return a stopped task to its worker once per task revision under the existing agreement. It checks the recorded launch, exact stopped binding, available capacity, previous feedback, held issues, pending effects and conflicting owners. A diagnostic identifies what to verify. It supplies no authority and is never copied into the durable recovery request.

- A planner can reassess an assumed prerequisite after the protected base advances. This uses a fresh, read-only thread. If an older executor resumed the original conversation, the scheduler can make one independent attempt after verifying both turn identities. The resulting graph must pass the existing agreement and input checks.
- If a worker runs out of guest time during an authorized review of an already merged PR, the host can resume its checkpoint once with read-only repository access. This requires a matching host denial and launch, the exact later PR head and merge from the prior instruction, current protection, passing checks, integration ancestry and no task publication. The worker owns the private scenario and its repairs. The host checks the criterion observations against the exact integration tree and its own simulator receipt. The later head remains subject to inclusion review. This path cannot publish, grant credit or change the delivery ledger.
- A sole Code worker facing integration conflicts can reconcile a diverged issue branch before publication. If a previous submission advanced that branch, its exact task ref and ancestry must still match a stopped submission of the same task and revision. A different first parent, missing proof, an existing PR or an unresolved write stops recovery.
- A broker test blocked by filesystem socket permissions can run after the host verifies that the protected branch contains the deployed socket-pair test. Both transports exercise the real control protocol, original guest lease, suspended ownership, evidence and reconnect checks.

The host records a versioned guidance request and keeps the original assigned source. The worker refetches both inputs, resolves the merge, reruns verification and publishes a tested two-parent commit. The host verifies the actual retained parent at both publication gates. A legacy change to the unowned workspace lockfile must leave it identical to protected integration. Other unauthorized paths, changes to a sibling, stale ownership, incomplete comparisons and missing review remain blocked. A second stop leaves the task available for diagnosis without another automatic reset.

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
| Blocked | The host can recover a sealed unsent assignment or a confirmed stopped worker with no answer after verifying the generation and remote refs. Other blockers need explicit resolution. Independent work may proceed. |
| Satisfied | Dependency satisfied for a specific input revision. Invalidate affected dependents if that evidence changes. |
| Cancelled | No further work for this revision. Retain history. |

A run is a metered execution attempt. Reserve before launch. Track reserved → launching → running → stopped with a terminal outcome (submitted, transient failure, blocked or cancelled). A pending cancellation or unknown launch result remains occupied in reconciliation. A running agent may test and fix repeatedly inside a run. A new invocation of a stopped session gets a new run ID with the prior run as parent and may reuse its session ID. A review finding alone never consumes a transient retry. Reopening a task for feedback must suspend affected dependents, including stale review or merge effects. Re-evaluate them against fresh inputs.

## Selection and continuous refill

The reducer uses P0 through P3, where P0 is highest. Set a positive aging interval A. For an eligible task compute effective rank as max(0, base rank minus floor(eligible wait / A)). Preserve ready time across capacity misses. Break ties by earliest ready sequence, issue ID and task key. Bound arithmetic and define all ties. This is conditional fairness under available compatible capacity and finite task durations.

1. Apply the input. Reconcile changed ownership, dependencies and evidence before issuing new work. On startup, reconcile outstanding launches first.
2. Count occupied claims including uncertain launches and pending stops, once per run. Apply global and per-runner limits, exclusive resources and configured budget holds. Reducing capacity stops new launches until usage fits. Never kill a healthy session just to meet a new limit.
3. Scan ready tasks in rank order. Skip ineligible work with a reason. A busy Mac cannot block cloud work. Prefer the plan's approved runner order, then stable runner ID. Never fall back to an unauthorized host or model.
4. For each fit, subtract capacity immediately in the working snapshot, reserve a unique generation and emit one launch or resume effect. Check declared exclusive resources against both old and newly selected claims. Treat approximate path overlap as a planning hint unless explicitly exclusive.
5. Commit together. Execute effects after commit. Refill on each individual completion. Git, model calls, CI, reviews and QA cannot hold the scheduling transaction.

Example with five slots. A and B run, C is launching, D has unknown status, E has confirmed stop and local verification pending. Four worker slots remain occupied. F depends on E and waits for integration. G needs an unavailable Mac. H is independent Cloud work. Admit H immediately. If E needs repair it re-enters normal selection. Track signing, simulator and expensive test capacity separately.

## Progress and ownership

Run `factory-scheduler next-actions DB POLICY.json` or inspect an issue through MCP. Each pending task shows its revision, generation and next action. After all tasks succeed, a code issue shows the remaining PR, gate or merge read. Terminal issues disappear. The executor re-evaluates due retries and ready work, checks source inclusion, observes bound claims and reconciles durable effects. The projection grants no execution authority.

A preflight claim and an armed external write are distinct durable records. A process recovering a proven unsent operation can seal it and retry through the normal checks. An armed operation requires provider readback. A missing record in an old journal proves nothing about whether a call was sent. Silent or uncertain turns retain their slots and cannot transfer their write permission by timeout. The health journal tracks the age of each claim, dependency and merge separately from service activity.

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

### Progress on review findings

A contracted Check or independent Review can return an in-scope defect to a direct Code dependency. The first finding uses ordinary admission. Later findings can continue beyond the normal repair count when the verifier demonstrates that the previous defect is fixed on a changed, published tree and reports a distinct failure. The original assignment, counters, evidence, scope, required checks and review graph remain in force. A repair still needs a new submission and fresh review.

The verifier receives `repair_history` for each eligible task. It identifies recurring behavior with a stable `defect` observation. A `fixed:N` observation names the previous review run and records the actual regression check on this head. A repeated identity anywhere in this task revision, the same reproduction, a stale reference, unchanged tree or missing proof blocks the task for Dot. Naming a new defect alone never proves progress. Keep the underlying evidence private and report concise observations.

The first applicable finding starts a **150 million token budget per Code task revision**. Count that inspection, later coding turns and dependent Check and Review turns, including resumed work. The meter counts provider input and output once, including cached input and reasoning. Charges may be unavailable, so this is a token limit. Check it before authorizing another repair and before dispatching further turns in that repair cycle. A running turn can cross the limit. Preserve it, then stop further paid work and escalate. Missing, duplicate or incompatible usage blocks another turn. A new session, restart or manual counter reset does not clear the usage history.

Historical decisions replay unchanged. The next verifier can test a recorded older finding but must supply its own evidence. This policy cannot reopen blocked, held or cancelled work. Infrastructure retries, host-only failures without independent verification and protected merge checks keep their existing rules.

### Existing reviews and active workers

For a finding recorded before structured evidence was available, the local operator can request one independent reassessment per Code task revision. Use `RecoverTask` with action `RecheckFinding`, source `operator-recheck-finding`, the current version and journal time, plus the original writer, latest reviewer, revision, digest, published head and rationale. The operator CLI checks both retired bindings, published task and issue references, candidate proof, protection, absence of a PR, usage, and task ownership. It requires an exhausted task with a previous finding and a changed candidate. Holds, cancellations and existing structured decisions remain closed to this operation.

Only the original Review task can start. The reviewer receives the outstanding report as feedback and the earlier candidate's failure as the regression to check. A new repair requires their independent finding with verified progress, including evidence that the earlier failure is fixed. All previous decisions and charges remain recorded. The one-time owner override retains its original limits.

The executor starts a fresh verifier thread after a finding. The assignment carries the exact observation keys in `finding_format` for each eligible target. Earlier versions could resume a thread that still expected an empty observation list. For that specific failure, use `RecoverTask` with `CompleteFinding`, source `operator-complete-finding` and the same fields as above, naming the incomplete review. The operator may request the missing review evidence once. The host checks that the old thread returned an empty report on the original reassessment, the candidate and dependencies match, all usage is counted, and the previous publication and review are still current. The original report remains in the journal. Only a verifier can run. A typed stop or another missing report cannot use this path.

On restart, the executor reads each bound thread and rejoins an exact active turn to receive subsequent usage events. Rejoining sends only the thread ID and a request to omit history. It supplies no user input, permissions or instructions. A turn that ends while disconnected may lack a final reading. Keep that usage unknown and stop before another paid repair.

### Foreman routing

A Dot agreement may supply kind and exact-key defaults. The reducer applies them before validating and hashing the graph. A versioned Dot SetTaskModel changes only future launches of an idle or blocked task. It revalidates the graph and preserves generation, historical runs, evidence, hold and retry state. The existing refill step still runs after a successful command. In the queue model this edit is a stuttering step before ordinary admission. No additional ownership transition is permitted. Service dispatch independently reconstructs the allowed assignment from role defaults and recorded overrides. See the [MCP examples](../../factory/mcp/README.md#foreman-model-selection).
