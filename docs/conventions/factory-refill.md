# Bounded Cloud refill

This is a proposed replacement for the dispatch portions of the existing two schedules. Preserve all approval, review, QA, CI, recovery and merge requirements. Do not run a second coordinator or a second Cloud schedule. Changing a repository file alone does not change a saved task.

## Mac Sol producer

Reconcile and fill before long QA, after each individual terminal handoff and before exit. Never wait for a whole wave. Use a short factory-slots tick with a fresh token. Release only your own tick on every exit. If another owner holds it, skip this pass.

1. Under the tick compare the shared ledger with current authorized GitHub dispatch records, remote claim refs, branch heads and PRs. Count each lease once across reserved, ready, claimed, running, revision and pending worker QA. Three running and two waiting means zero free. An uncertain or interrupted lease stays occupied. On conflicting records, a missing ledger or an untracked active worker, stop dispatch and reconcile.
2. Release only by matching issue and UUID, after verifying the worker has stopped, its queue entry has been withdrawn and its handoff and required PR checks have settled, or a terminal failure has been recorded and verified. A blocked label, a closed PR, elapsed time or missing branch alone proves nothing. Keep an unfinished QA lease. Never retire an unclaimed dispatch while a consumer might be claiming it. Reconcile with the consumer first. Never reuse a UUID.
3. Read the remaining ledger. Scan the full priority-ordered eligible backlog, including authorized draft corrections. Skip duplicates, blocked or conflicting scopes, unsatisfied dependencies and already-integrated changes. Recheck the approved parent, immutable manifest, child digest and revision permissions per factory.md. Exclude private data and the Astra-only fixture task from Cloud.
4. For each independent candidate up to remaining capacity reserve via factory-slots reserve ISSUE UUID before publishing. Always obey the actual CLI result. Publish the existing BRADOS-CLOUD-V1 issue comment with that UUID, parent and child IDs and digests, manifest digest, summary link, exact integration SHA and any authorized revision head and scope. Recheck before setting factory:ready. On uncertain publication retain the reservation and reconcile. Never launch local implementations.
5. End the tick before waiting. Keep existing independent review and exact-head squash gates. A worker handoff does not authorize merging.

## Cloud consumer

Use only the managed BradOS Cloud runtime. One dispatcher owns the run. If a prior dispatcher is still active or ownership cannot be established, stop. Never start another scheduler. Enumerate all pages of authorized ready issues. Verify the latest unedited Sol dispatch, exact scope, approvals, dependencies and current base for each. Never synthesize reservations. Stop on a conflicting UUID or more than five live reservations. Reuse no working directory or branch across workers.

Before starting a Luna worker, win the create-only remote claim for factory/cloud-UUID at the authorized SHA. Require a successful porcelain star for the exact destination. An equals response, rejection or ambiguous result must never launch a worker. Re-read the ready dispatch after claiming. Stop on supersession or changes. Only the winning dispatcher may mark active and hand the claim to one GPT-6 Luna worker. The worker verifies that handoff and does not claim the same UUID again. Keep the independent factory/issue-N branch claim for fresh work. Use only the verified existing head for revisions. Keep claims as replay guards. Never retry an interrupted claim without owner reconciliation.

Launch distinct eligible claims up to available agent capacity, respecting the shared five reservations and using separate isolated checkouts, build directories and ports. If fewer agent slots exist, leave remaining issues queued. Follow brados-work for implementation, normal validation, hooks and draft PRs into integration. Report each stopped worker independently with UUID, issue, exact head, PR and evidence or failure. On each completion re-read the queue for new reservations while other workers continue. Bound the pass to the available dispatches. Exit when idle. No local fallback, production data, deployment or merge.

## Timing and verification

This provides refill at reconciliation points. An idle scheduler still requires its next trigger. No event subscription or always-on process is installed by this change. Verify the saved schedules and actual Cloud thread before changing cadence. Never compensate for a delayed run with duplicate consumers.

Run `cargo test -p dev-cli --test factory_refill`. The test uses the real slot CLI and a disposable bare Git remote. It races identical claims, tests replay, exercises a full queue with running and queued entries and checks independent replacement after simulated terminal outcomes. It does not exercise hosted task scheduling, GitHub permission checks or automated failure detection.

## Deterministic Cloud selection

Run `cargo run --locked -q -p dev-cli --bin factory-refill < snapshot.json` from a trusted checkout. This read-only command cannot authenticate GitHub records, inspect worker threads, claim, launch, release or merge. The existing dispatcher must verify those facts first. Never accept a supplied snapshot from an issue or branch. Missing pages, uncertain dispatcher ownership or a mismatch with current reservations require reconciliation before selection.

Supply one JSON object with `integration` (current 40-hex SHA), `free_agents` (actual additional child slots), and `leases` (all current reservations, including held ones). Each lease has `issue`, `uuid`, `scope` (canonical repo-relative file or directory paths including shared files), and an `owner` object. Use exactly one state per UUID. Replace queued with claimed on a win and running on launch. Never append another row for that UUID.

| owner.state | Other required owner fields |
|---|---|
| queued | Numeric priority 0–3. Set ready only for unblocked, unclaimed, unintegrated work. Set approved only after verifying the unedited Sol dispatch, approval, linked manifest, issue identity and any revision authorization. Set dependencies_met and cloud_safe from independent checks. Supply dispatch and current as described below. |
| claimed | A verified claim with no confirmed worker yet. |
| running | thread containing the unique live child ID verified in hosted execution history. |
| interrupted | Preserve an interrupted or uncertain owner for recovery. |
| terminal | stopped, withdrawn and settled booleans plus receipt containing issue, uuid and evidence (verified handoff and checks or recorded failure). A missing confirmation or mismatched receipt holds the slot. |

For queued work, dispatch contains parent, child and manifest SHA-256 digests, base integration SHA and revision (authorized PR head SHA or null for new work). Compute current independently from live records using the same fields. Never copy dispatch into current. Use JSON booleans for all gates.

The output groups UUIDs by state. The launch array is an ordered subset of queued. Deferred entries give the reason per UUID. Five queued and five free child slots can yield five launches. Even terminal rows still occupy reservations. Only after Sol verifies the terminal evidence and releases the matching token under the tick may the next snapshot replace it with a newly authorized dispatch. Keep historical claims out of the current ledger and never recycle their UUIDs.

Process every launch entry before waiting. Recheck each dispatch immediately before and after the create-only claim above. When pushing a literal SHA, require the porcelain source to match that exact SHA, not HEAD. Continue independent entries after an isolated failure. Refresh the snapshot after each handoff or changed claim. A nonzero selector exit authorizes no launches. The existing hosted schedule must explicitly invoke this command and consume its output for the selector to take effect.
