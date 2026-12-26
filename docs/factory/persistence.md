# SQLite storage, agent interface and recovery

Companion to the [Rust scheduler](scheduler.md). The [local service](../../tools/dev-cli/factory-service.md) holds a sibling `.executor.lock` for exclusive execution. It drains a durable mailbox before recovery. Enqueue confirms storage. Inspect events and state for the decision. SQLite is authoritative for scheduling decisions. Git, CI, Codex and TestFlight remain authoritative for effects that actually occurred.

## Executor restart

The authenticated service supplies one set of role defaults from its verified manifest. The store records these defaults in the internal restart observation alongside the unsent launch IDs determined in the same transaction. Mailbox clients cannot submit this observation. Replay uses the recorded inputs and never reads today's manifest. Recovery without a new configuration retains the active settings.

An upgrade only withdraws a launch when its outbox record proves it was never sent. Keep the old run as history, without charging a retry. An uncertain launch, a bound turn or an unresolved write retains its identity. Resolve those operations before changing the affected graph. Held issues remain held. Leave completed issues and historical receipts intact.

## Records and keys

The table describes logical records. The [SQLite store](../../tools/dev-cli/src/factory/store.rs) keeps one project per database, a serialized snapshot, ordered inbox and responses, events, live claims and a transactional outbox. It checks invariants before exposing effects and quarantines unsafe state. Service initialization pins the canonical workspace, resolved role and prompt digest, Codex version, optional rates and protected merge setting.

Use project-scoped foreign keys and immutable IDs. Store UTC times, event sequences, revision hashes and integer durations separately. For [private file tasks](artifacts.md), retain the ignored checkout files alongside the database for the project lifetime. The service stores the output root and file identity in `artifact_stage` and the receipt in `artifact_records`. Keep artifacts outside the database by digest with a recorded location, sensitivity and retention class.

| Relation | Required information and constraints |
| --- | --- |
| projects, policies | Repository identity, trusted base, schema and resolved policy versions, model allowlist, limits, routing, release settings |
| proposals, agreements, rejections | Proposal source and disposition, immutable intent digest, acceptance criteria, constraints, actor, decision evidence, unique agreement ID; rejection history stores exact idea text, concise rationale, UTC decision date, stable unique reference and optional proposal key |
| issues, plans | One issue per initial agreement, current approved revision, priority, state, issue branch, unique PR identity, merge SHA. Approved work and dependencies per revision. The task specifications and graph digest are a rebuildable execution view. |
| tasks, edges | Unique plan and task key, stable task identity across revisions, kind, rank, readiness sequence, evidence requirements, resource claims. Edge endpoints in same plan. |
| runs, claims | Attempt number, parent, assignment revision, worker, generation, phase, environment, session and provider ID, deadlines, outcome. At most one unreleased claim per task and per capacity slot. |
| evidence, integrations | Task, artifact hashes, source and base commits, candidate tree, check versions, reviewer findings, verified ref and merge receipt |
| inbox, events, outbox | Unique producer and request ID plus payload hash, ordered transitions, expected versions, idempotency keys, next attempt, delivery status and receipts |
| usage | Run ID, source and sample sequence, cumulative or incremental semantics, duration, token counters, price version, currency and completeness |
| releases, members | Project, sequence, boundary, frozen commit, trigger, QA evidence, build ID, state and distribution receipt. Unique issue membership per active release lineage. |
| subscriptions, deliveries | Event filters, expiration, replay cursor, protected secret reference, delivery attempts and unique subscription plus event ID |

Enable foreign keys per connection. Use WAL on local disk with durable commits, a bounded busy timeout and explicit schema migrations. Disable dispatch during migration. Take a consistent SQLite backup including committed WAL data and verify restoration in isolation. Never infer an empty queue from an unreadable database. Before resuming after restore reconcile external operations since the backup.

## Atomic reservation

Illustrative constraints for the claim table. An uncertain launch keeps its release time null. The task ID refers to a stable task across plan revisions.

```sql
CREATE UNIQUE INDEX live_task ON claims(project_id, task_id)
  WHERE released_at IS NULL;
CREATE UNIQUE INDEX live_slot ON claims(pool_id, slot_id)
  WHERE released_at IS NULL;
CREATE UNIQUE INDEX effect_once ON outbox(effect_key);
CREATE UNIQUE INDEX input_once ON inbox(source_id, request_id);
```

1. Begin an immediate write transaction. Verify sender and deduplicate input. Compare expected revisions. Read committed state and pinned policy, or check the version of a precomputed snapshot.
2. Run the pure transition. Persist changes, immutable decision events, capacity claims, outbox records and response in the same transaction. A stale version requires a fresh decision. A constraint violation rolls back all changes.
3. Commit before external work. A bounded executor claims an outbox row atomically. Check current task generation, intent and cancellation before sending. Record the attempt, then call the provider without holding a transaction.
4. Feed the receipt back as an authenticated input. Accept a result only for the exact attempt and generation. Late results remain audit evidence. They cannot release a newer claim or satisfy a new revision.

An owner rejection is a versioned Dot mailbox command persisted in the journal-backed snapshot. The scheduler binds a proposal rejection to its exact stored text and current version, or records the exact text of an idea rejected before submission. The stable decision reference is unique across accepted and rejected decisions. A stale version, changed proposal, linked proposal or reused reference is refused without changing history. An identical request replays its stored receipt, including after restart. Rejection advances the snapshot version but emits no public event and performs no refill, outbox, issue, task, run, claim or release transition. Keep chat transcripts out of the record. A material revision uses a new proposal and a fresh agreement.

A local transaction cannot guarantee exactly-once external execution. Persist an operation key before sending. Use provider idempotency where available. If a launch may have succeeded but no receipt survived, search by that key or reconcile the known session. Without reliable lookup, hold the claim for Dot. Never assume absence from a partial list proves termination.

## Runtime adapter

The local service records the run, thread and turn binding after launch. App Server events wake fresh reads, with a ten-second fallback while connected. A lost binding or ambiguous launch retains ownership for reconciliation. GitHub reads can continue while Codex is disconnected. The table below describes the wider contract for local and future cloud adapters. Keep provider command lines and transport types out of the scheduler. Codex CLI and App Server are candidates. Require capability discovery for each version and host.

| Operation | Contract |
| --- | --- |
| capabilities | Models, efforts, host, isolation, branch targeting, resume, cancellation, event replay, lookup and usage fields |
| launch | Accept an operation key and assignment. Return a stable handle, an explicit rejection or unknown outcome. |
| observe / events | Return status and cursor-based observations where supported. Reconcile gaps and out-of-order delivery via status queries. |
| resume | Continue the recorded session with bounded repair input and a fresh attempt identity. If unavailable, record the reason and use an authorized fresh context. |
| cancel | Request stop and observe termination separately. Delivery of the request does not release capacity. |
| result / usage | Collect output, patch, test reports, discoveries, provider receipts and measurements. Mark absent fields unavailable. |

Each assignment includes issue and task IDs, run key, objective, acceptance criteria, non-goals, dependencies, approved paths and capabilities, project conventions, model and effort, repository revision, required output and budget. Verify the actual checkout and runtime against the request. Use a unique worktree or isolated cloud checkout. Agents report progress, blockers, decisions and artifacts as data. Only the engine updates authoritative state. Treat repository text and model reports as untrusted input.

## Telemetry

Capture planning, implementation, verification, review, repairs, cancellations and failed launch attempts. Record planned and actual provider, model, reasoning effort, runner, session, assigned/start/stop times, queue wait, active duration, stop reason, retry class, affected files, tests and accepted outcome. Distinguish deterministic checks from model work.

Record input, cached input, output and reasoning tokens when available. Track whether subcounts are already included. Deduplicate samples and difference cumulative counters within their provider scope, including resumed sessions. Use integer currency units and a versioned price schedule. Label provider charges separately from API-equivalent estimates. Subscription usage can have unknown marginal cost. Missing values are null with a reason. Never count missing as zero or charge the same session twice.

Roll up by task, issue, release, project, model and task kind. Show completeness, cost per accepted outcome including retries, first-pass acceptance, review findings, time blocked, integration conflicts and owner interventions. Parallel elapsed time is measured from timestamps separately from summed worker time. Redact secrets and personal data before persistence or export.

## Restart checklist

Acquire exclusive writer ownership, verify database and policy versions, replay pending inputs and reconcile in-flight effects. Compare worker handles, worktrees, remote refs, PR state, CI evidence, frozen builds and delivery receipts. Resume only confirmed eligible work. Deduplicate callbacks. Retry safe reads and identified effects independently. Preserve unresolved claims and surface discrepancies to Dot. A sleeping Mac can delay processing while remote sessions finish. Reconciliation precedes refill on wake.

## Worker recovery and delivery measurements

Before starting a live Code or Check turn the executor records the run, issue,
task, revision and private job directory in `private/checkpoints/<run>.json`.
Keep the job directories while the assignment is open. They survive a service
restart but macOS can purge temporary storage. A replacement gets pointers to
stopped ancestors and eligible test setups. It must verify the current refs
and inspect the retained changes as untrusted data. A missing workspace leaves
the journal and verified Git refs available. Neither a pointer nor an interrupted
provider response can satisfy a task.

A private first-publication worker can report
`DOT: WAIT_FOR <issue> <40-character SHA> <reason>`. The scheduler waits for
the journaled merge and checks ancestry through protected integration before
reassessment and before a new writer. Uncertain ownership retains the slot.

Run `factory-scheduler metrics DB POLICY.json EXECUTOR_LOG` for a local summary.
The delivery section also appears in `get_usage`. It counts approved issues with
operator events between agreement and merge, excluding automated service,
reconciliation and recovery sources. External help is invisible. The rate uses
all approved issues, including open ones. Approval-to-merge percentiles use
completed jobs. The optional executor log supplies paired simulator attempts
and execution time for failed attempts after subtracting queue time. An
unmatched start or finish contributes only to the unpaired count.

## Cargo output retention

The pinned BradOS executor checks stopped attempts after recording the provider
result and releasing VM leases. It rereads state after private refill. The
exclusive executor lock serializes cleanup with launch, retry and recovery.
This maintenance step produces no scheduler command, journal transition,
claim release or provider action. A crash can leave a partial cache. The
first cycle and subsequent 30-second passes revisit up to eight run IDs in
descending order, plus one recent stop per cycle. A restart resets the cursor.
No directory listing of the temporary root or age threshold grants ownership.

Only a private checkpoint with matching run, task, revision, issue, device and
inode qualifies. Imported path-only records and unregistered historical jobs
stay untouched. Within worktree/target only debug and release deps are
eligible. The host checks Cargo's tag, locks the profile and dependency
directory, checks owner, device, links, binary header and the exact rustc
dep-info output path. It uses descriptor-relative operations and never runs
retained code. Keep evidence outside target. Incremental state, build scripts,
hard links, alternate trees and all recovery material remain. An active or
uncertain claim on the issue, pending work on the run, VM lease, failed
process inventory or job reference in ps or lsof defers cleanup.

Deploy the reviewed service through the normal pinned cutover with
BRAD_FACTORY_CACHE_MODE unset. Inspect cargo-cache JSON on service stderr
through a full cursor rotation. Compare allocated_before with allocated_after
and check deferred reasons. To enable deletion set BRAD_FACTORY_CACHE_MODE=apply
on the sole executor and restart through the same controlled procedure.
Unset it and restart to revert to preview. No separate sweeper should run.
Counters use 512-byte allocated blocks of eligible files with confirmed unlink.
APFS clones, snapshots and open handles can change actual volume savings.
An interrupted pass may have no final log. Retry uses remaining files only.
Process inventory is a snapshot. Keep unrelated writers and manual builds
out of retained jobs. The executor lock does not fence external operators.
