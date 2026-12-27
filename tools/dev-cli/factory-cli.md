# Factory operator CLI

Run `cargo build -p dev-cli --bin factory-scheduler` at the repository root. For continuous dispatch, read the [local service guide](factory-service.md). Only trusted local operators may use this command. Access to the database grants all roles. Authenticate the source and actor before passing an envelope to `apply`. Never pipe model output or a remote request directly into this command.

The explicit trusted-Mac integration promotion and internal TestFlight workflow is documented in [factory delivery](../../docs/factory/delivery.md#on-demand-integration-promotion). Ordinary issue PRs target integration.

Use a private directory on encrypted local storage. Protect the policy, backups and JSON output too. The CLI accepts the resolved [Policy](src/factory/plan.rs) as JSON and checks it against the policy pinned at initialization. The [example](factory-policy.example.json) uses synthetic settings.

```sh
factory=target/debug/factory-scheduler
policy=tools/dev-cli/factory-policy.example.json
directory=$(mktemp -d)
db="$directory/factory.db"

"$factory" init "$db" "$policy"
echo '{"source":"local","id":"p","actor":"Dot","expected":0,"at":1,"schema":1,"command":{"Propose":{"key":"a","text":"Sample"}}}' |
  "$factory" apply "$db" "$policy"
"$factory" snapshot "$db" "$policy"
"$factory" events "$db" "$policy" 0 100
"$factory" recover "$db" "$policy" 5000
"$factory" backup "$db" "$policy" "$directory/copy.db"
"$factory" verify-replay "$directory/copy.db" "$policy"
```

- Only `init` creates a project. Both initialization and backup require a fresh filename.
- `apply` reads one [Envelope](src/factory/mod.rs) and returns the committed transition. Retry with identical content and the original source and ID. Use UTC seconds and the current snapshot version for writes.
- While the service is active, use `factory-service enqueue DB POLICY.json < envelope.json` to preserve mailbox order. The service must have initialized the mailbox. A successful enqueue acknowledges durable receipt. Verify the applied result separately.
- During a rolling upgrade, `factory-scheduler refresh-gate DB POLICY.json SENT_GATE_KEY` polls GitHub for one outstanding integration gate. A stale dirty PR requires an independent in-scope Git conflict on the current commits, rechecked refs and protection. The command queues only a confirmed conflict proposal in the service mailbox and prints its ID. Verify consumption and the assigned run separately. Leave inconclusive results pending.
- `events` takes an exclusive cursor and a page size up to 1000.
- For offline administration, `recover` takes recorded UTC seconds and schedules reconciliation. Recovery never dispatches effects or contacts providers. The local service invokes recovery itself. Reconcile external operations since a restored backup before starting the service.
- `backup` includes committed WAL data and verifies replay against the copy. Discard a failed export. Keep an independent backup and test restoration in isolation before activating a service.

## Implementation decisions

The [scheduler](src/factory/mod.rs) implements the [behavioral contract](../../docs/factory/scheduler.md) as a library. One database represents one project. The operator CLI manages state. The [local service](factory-service.md) runs Codex assignments and polls GitHub. Other executors supply additional observations. No model, network, filesystem or wall clock participates in a scheduling decision.

- The trusted host resolves a project policy and pins it at creation. The JSON schema here is the scheduler's internal input. Open Factory Spec v0.2.0 parsing, inheritance, permissions and foreman resolution must happen upstream. Unknown policy fields fail closed. The example grants a local runner only. Do not enable cloud execution without a separate data allowlist.
- Use a stable authenticated source and request ID. The host binds the role. Worker input may submit proposals. Only Dot can record agreement, amend intent, revise a graph, hold, resolve, cancel, change capacity or request release. Provider observations come from trusted adapters. Creation uses unique issue and decision IDs. Control and feedback use the current global version. A stale command needs fresh review and a new request ID. Compare the SHA-256 of the typed, compact JSON intent with the owner's decision evidence before ingestion. A hash alone cannot authenticate an owner.
- The issue ID and its PR survive a new agreement. Amending intent drains old generations and requires fresh planning. Within the same intent, graph hashes ignore task submission order but preserve runner preference. Replacing the graph conservatively invalidates all tasks. Feedback invalidates the target and its transitive dependents. History remains in the inbox.
- Capacity can shrink to zero for budget holds. The configured limits are ceilings. Reserved, launching, unknown and draining attempts count until definitive termination. Ready time survives capacity misses. Backoff uses 30 and 120 seconds. A third confirmed transient failure blocks. Repair limits are independent. Provide recorded ticks at deadlines and periodic recovery observations for missed callbacks. A forward jump over one hour requires recovery before ordinary ingestion.
- SQLite schema 2 uses immediate transactions, WAL and synchronous FULL. The inbox retains typed observations and full responses, including rejections, for replay. The snapshot is indexed by live claims and pending operations. This simple representation favors auditability for a small local backlog. Retaining responses can grow quadratically as history grows. Plan retention and encrypted backups before sustained use. Treat an incompatible schema or policy as a migration requirement.

## Host contract

1. Start from a verified clean main revision. Record a provider `Release(Baseline)` before admitting work. Use a single executor per project. Open an existing database on restart. Call `runtime::recover` before dispatch. Unsent launches stay queued. Previously claimed launches require a lookup by original operation identity. A lookup that cannot establish ownership keeps the claim and allows independent tasks to use other slots.
2. For a custom host, use `runtime::drive_one` for worker effects. The local service has its own executor. Never run both on one project. For a combined executor, `Store::claim` can claim **any** effect. Never discard a claimed effect. Committing the send marker makes a crash ambiguous even before the first network byte. Reconcile `Store::sent` with external truth before resuming external writes. Send results back as new envelopes. Pace unknown status queries and escalate persistent ambiguity. Never replay a send merely because a receipt is missing.
3. A terminal report certifies actual termination and assignment identity. Verify the checkout, isolated workspace, model, effort, permissions and artifact digests. Keep sensitive artifacts outside the database. Redact identifiers, evidence and messages before ingestion. Usage samples use one-based sequence numbers within provider and session, including resume. Supply measured charges and estimates separately in currency millionths with the price version.
4. Check receipts are keyed to a run and observed parent. Prepare and test candidates outside SQLite. Publish with an atomic expected-parent update. A lost race requires rebuilding. A PR executor must look up the issue and head branch before creating anything. Gate receipts attest the exact issue head in the operation, base, required checks, acceptance and current task run IDs, including reviews. The merge executor must enforce both expected head and current-base protection. Refuse unsupported protection. Use `Absent` only after definitive reconciliation. A confirmed matching merge wins over cancellation.
5. After merge, submit verified `Release(Commit)` edges in first-parent order, including unrelated changes and reverts. Only the tester access receipt advances the distributed boundary. Each release operation includes a frozen SHA, attempt and action. Execute QA, signing and upload on a trusted Mac. Look up uncertain uploads before retrying.
6. Event identity is project plus sequence. The local subscription queue filters summary prefixes and retries the earliest unacknowledged match. A separate authenticated transport owns signing material, callback validation and webhook delivery. An acknowledgement records transport receipt only.

The [local service](factory-service.md) runs only when started explicitly. Its GitHub client observes existing state. The service does not request merges or run release or webhook executors. Certify each adapter and its permissions before unattended operation.

## Verification

Run from the repository root.

```sh
cargo test --locked -p dev-cli --lib factory
cargo test --locked -p dev-cli --test factory_scheduler
cargo test --workspace --locked
npm run validate
```

The [finite models](src/factory/model.rs) exhaust reachable states by breadth-first search. With two issues, three tasks, one retry and capacities zero through two, the claim model visits 32, 3,744 and 13,728 states. The delivery model visits 240 states across two revisions. A negative control finds duplicate execution in six steps when blind resend is allowed. These are safety checks for the abstractions. Progress depends on fair execution, eventual provider evidence and compatible capacity. Neither the models nor fake adapters prove production behavior.

Property tests generate and shrink traces. Reproduce a run with `PROPTEST_RNG_SEED=42 cargo test -p dev-cli --lib factory`. Preserve any minimized failure as a regression. SQLite tests use independent connections and abrupt process exit. A temporary Git repository exercises expected-parent updates. Full workspace tests require loopback sockets and a process reaper on Linux.

On startup, schema version 1 upgrades to version 2 inside the SQLite transaction. Use `factory-scheduler incident DB POLICY.json` to inspect a quarantined database locally. Its output contains sensitive evidence. Follow the [incident procedure](factory-invariants.md) before restoring or enabling dispatch.

The [two-task smoke test](factory-smoke.md) sets up a fresh SQLite database, runs real jobs and verifies recovery without a live provider.

## Conflict with a copied protected snapshot

Use the trusted scheduler's `apply` entry point only for an existing scope-blocked PR whose sole legacy Code writer incorporated an earlier protected tree without recording the integration parent. Verify the exact open PR, task and issue refs, integration protection, owner authorization and current service version first. Fetch the three remote-tracking refs in a trusted checkout. Inspect the whole issue tip against the proposed first-parent integration snapshot with rename detection disabled. Reject any difference outside the task paths.

Submit a versioned Dot envelope from that checkout with `ProjectConflict` and the exact `issue`, task `key`, satisfied Code `run`, `revision`, `pr` string, issue `head`, current protected `base` and copied `snapshot` commit. An unavailable slot, changed refs, non-conflict, unverified scope or hold leaves the issue blocked. Check the resulting assignment and provider binding before considering any further action. A replay uses the identical envelope.

The worker must verify both behaviors and return a tested proposal on its unique task ref. Only the launch's recorded host command selects a historical comparison point. The reconciler reconstructs the comparison from the bundle, checks the full delta against current assigned integration and keeps the original parent order, PR, QA, downstream validation and protected checks. Never substitute a continuation run or pass a snapshot in worker feedback as authorization.

## Held issue reconciliation

Use only for an owner-authorized conflict resolution on an existing BradOS issue. The dedicated Unix host executable targets `carterbs/brad-os` and `integration`. Restrict the binary, database, trusted PATH, decision records and Git access to the authenticated host. Keep the executor and request outside worker control. An evidence digest binds bytes and cannot authenticate a decision. Never expose the command through generic operator JSON or MCP. Run matching scheduler and store versions throughout the operation.

1. Hold the issue through the normal owner control. Wait for all issue runs and effects to drain. Preserve task refs and resolve the conflict within agreed code paths in a separate linked checkout. Produce a merge commit with exactly the retained issue tip first and the observed integration tip second. Test that exact commit, inspect its diff against integration, and retain the logs. Supply a full Git bundle containing the resolution and both histories.
2. Have the trusted host verify the owner decision, scope, checks and logs. Bind the exact request JSON fields `id` (unique string), `project`, `delivery_ref` (exactly `refs/heads/integration`), `service_pin` (the cutover receipt’s `new` digest), `issue` (number), `version` (current snapshot number), `intent` (agreement digest), `pr` (recorded decimal string or null), `head`, `base`, `candidate`, `tree` (full lowercase Git IDs) and `evidence` (SHA-256 of the evidence file). The evidence JSON repeats `delivery_ref`, `service_pin`, `issue`, `intent`, `head`, `base`, `candidate`, `tree` and includes `passed` (check names including `npm run validate`) and `log_digest` (SHA-256 of retained test logs).
3. Invoke `factory-reconcile DB POLICY AGENTS WORKSPACE MERGE_MODE RATES_OR_DASH REQUEST FULL_BUNDLE EVIDENCE`. Supply the deployed manifest, canonical workspace, manual or protected mode and the matching rate card or `-`. The executor verifies the persisted integration service pin, checks strict protection and the PR association, verifies the bundle in a fresh bare repository, persists an exclusive claim, and reads both refs again. A private pre-push hook checks the single advertised old tip and exact ref. Ordinary Git receive-pack atomically checks that old tip. No force, creation, integration or main write, PR change or merge request is authorized.
4. Retry with the same request. A committed receipt replays offline. A pending claim permits a fresh conditional attempt only after observing the original head and integration again. A matching candidate requires independent GitHub confirmation of its commit, parents and tree. Missing, conflicting or ambiguous observations keep the hold. Investigate outstanding publication before any other action. Never manufacture receipts or edit SQLite.
5. Check the returned `observed_base`. Integration can move independently of the issue update. If it moved, the confirmed history remains held and needs a fresh base assessment. A stale claim with no definitive outcome remains fenced. For an accepted result, verify replay and use ordinary owner controls to resolve blockers and lift the hold. Rerun invalidated work and protected checks on the same PR.

### Adopt an already published blocked code task

Use the same restricted host command and matching deployment tuple above. Keep dispatch stopped and the issue held. Verify replay, drain the mailbox, and authenticate the owner's authorization outside worker control. This mode never pushes. It records the existing worker commit as the issue head and satisfies only that code task. It leaves the run stopped and blocked, the hold in place and downstream verification outstanding.

1. Require an active issue with no PR or unsettled work. Read the current version, intent and assigned head. Both `factory/task-{issue}-{run}` and `factory/issue-{issue}` must name the same sole child of that head. Supply a full bundle with the child and the observed protected integration history. This narrow recovery requires the assigned head to be an ancestor of integration.
2. Review the child diff against the assigned task paths. Reconstruct the combined tree with `git merge-tree --write-tree BASE CANDIDATE` and test that exact tree, including `npm run validate` and the agreed task checks. A conflict, empty result or moving ref requires fresh assessment. Preserve the review and full logs in private immutable storage.
3. Use the request fields above with `pr` null, `head` the assigned parent, `candidate` the worker commit, `tree` its tree, and `base` the observed integration commit. Add `adoption` with the exact `task` string, numeric `run` and `tested_tree` from step 2. Include the usual evidence fields and a `review` object containing the identical `adoption`, numeric `version`, authenticated `reviewer` name, `approved` true and UTF-8 `test_log` string. Hash the decoded log bytes for `log_digest`, then hash the complete evidence file for the request. The operator must verify the attestation and test results. The program checks content, digests and Git identities. It cannot authenticate a name or establish test success from log text.
4. Run the command and verify the receipt and journal replay. Identical requests return the stored receipt offline. The final GitHub read and SQLite commit are separate, so recheck refs before releasing the hold. Adoption does not update integration, certify a merge or authorize a PR. A later reconciliation needs a fresh version, ID, two-parent candidate and evidence under the ordinary procedure above. Preserve normal review, five checks and owner release controls.

### Adopt a submitted private recovery after a blocked retry

Use the same host-only adoption procedure, owner authorization, deployment pin, hold and drained mailbox as above. Upgrade all journal readers together before using the new receipt. Ordinary foreman guidance does not assign a new base. Do not route this case through another task resolution or a QA handoff.

1. Verify replay and inspect the launch causes. A worker recovery on protected integration must have blocked, then a foreman-guided successor must have submitted a single-parent commit on that exact base. Its failed parent check must have launched the current blocked retry directly. All three launches need retired provider bindings on the original assignment. Stop on a different revision, ambiguous ownership, another publication or outstanding work.
2. Confirm that the submitted task ref and issue ref both name the exact rejected candidate, the retry has no task ref, no PR exists and the protected integration tip still equals the private base. Bundle the complete history. Review the diff from that base against the literal assigned paths. Even a likely directory typo needs a scope decision. Never infer authorization from similar patches or feedback.
3. Independently authenticate the original publisher's private VM receipts and full QA logs, including validation and all required journeys. Keep the original assigned head in `head`. Set `base` to the protected parent and use the submitted tree for both `tree` and `tested_tree`. Set `adoption.run` to the blocked retry and add `adoption.submitted` containing numeric `run` for the publisher, numeric `revision` and `sources` as an array of the original three-line `source.txt` strings. Include the identical adoption object in the approved review. Source strings bind the reviewed tree and digests. Their provenance still requires the trusted operator's review.
4. Run the pinned reconciler once. Verify the receipt, replay and refs again before a separately authorized hold release. Only the submitted publisher receives Code credit. The blocked retry remains in history. Normal Integration, PR, CI and protected merge checks still apply. If any check fails, preserve both candidates and the hold.

### Reconcile a retained Code retry for fresh worker QA

Use this host-only mode under the same authorized issue hold, drained mailbox, pinned deployment, review and evidence rules as above. It applies when a prior attempt published one child of the assigned head and a later blocked attempt on the same assignment retained its equivalent change privately. It leaves the task blocked. Use matching builds for every process that reads the journal before recording this request.

1. Verify the current blocked Code run, the earlier stopped attempt in its parent chain, the published task and issue tips, and the absence of the current task ref. Require no PR or active sibling. Independently identify the retained commit and tree from the handoff. Preserve every task ref and private candidate.
2. In isolation, merge each input independently onto current protected integration. Both must produce the same nonempty in-scope change. Prepare the resolution with the published issue tip first and integration second. Test that exact tree, including the agreed checks and `npm run validate`. Bundle both the resolution and the retained commit with complete histories.
3. Use the held reconciliation request with `head` set to the original scheduler assignment, `candidate` and `tree` set to the resolution, and `pr` null. Omit `adoption`. Add `recheck` with `task`, current numeric `run`, numeric `published_run`, and full Git IDs `published`, `retained` and `retained_tree`. Include the identical object as `review.recheck` in the signed-off review evidence with version, reviewer, approved flag and hashed log as above.
4. The host conditionally advances only the existing issue ref from the published tip. An uncertain send stays fenced. The same request can confirm an observed resolution but cannot send again. Inspect the receipt, replay, current base and both histories before any separately authorized release of the hold. A changed base requires fresh assessment.
5. Once released, use `live_resolve_stopped_task` for the exact blocked generation and check `live_get_request`. The successor keeps the parent link and receives a new thread with Worker QA v1. It must have a fresh local VM channel. Confirm an actual passing interaction journey, named screenshots, staged source identity and observations for the changed flow, failure case and nearby behavior. The reconciliation receipt supplies no QA credit.

### Reconcile a published Code result rejected for QA metadata

Use the retained recheck procedure with the current stopped `Submitted` run in both `run` and `published_run`. The Code task must have exhausted its repair budget and be blocked because the published commit has invalid Worker QA metadata. The recorded worker proof must still bind the original assignment and exact published tree. Keep every task ref and the original evidence.

Require a separate owner decision for the exact conflict resolution. Include `recheck.published_conflict` in both the request and its review evidence. Set `owner_decision` to the unique decision reference, `published_tree` to the original proof tree, and `conflicts` to the exact list of in-scope Git conflict paths. Set `retained` to a reviewed single-parent commit on current protected integration. Its tree must equal the tested two-parent resolution. The resolution can differ from Git's automatic result only in the reviewed conflict paths.

Verify the existing task ref, held issue, and protected merge requirements before sending. If integration moves after publication, confirm the remote result and reassess the base under the hold. Release the hold separately and guide the exact stopped run through normal recovery. A new worker must perform fresh QA on the reconciled tree before the factory can create a PR.

### Correct a duplicated app directory on a submitted recheck

When the publisher meets the submitted recovery requirements above but integration has advanced, preserve both candidates. This exception only replaces `ios/BradOS/BradOS/BradOSTests/Views` with `ios/BradOS/BradOSTests/Views` on the blocked writer. Obtain explicit owner authorization for that exact substitution and authenticate the decision independently. Do not revise the issue or reuse the old QA results.

Follow the retained recheck procedure with the original assignment as `head`. The private retry must have that exact parent and a matching durable CONTINUE handoff. The submitted parent must descend from the assignment and be an ancestor of current protected integration. Include `recheck.correction` in both request and review with the unique `owner_decision` reference, prior `previous_graph` digest, `published_parent`, `published_tree` and the original `submitted` object described above. Verify both diffs against the corrected scope and both clean merge trees against the reviewed resolution. Stop if the base moves. Only confirmation changes the graph. The held writer retains its blocked status, revision and lineage.

After separate release and guidance, require new evidence on the combined tree. A QA-only commit requires the exact confirmed tree, QA trailers, the assigned single parent and matching current task and issue tips. Normal CI, review and merge protection remain mandatory.

### Carry a retained implementation through a literal-only contract revision

This procedure applies only to historical bases that still contain the
`Revision` declaration. Never restore it to resolve a new conflict.

This exceptional host-only mode is for a previously verified, retained app implementation
whose same-intent owner-reviewed graph was replaced with a single literal-only
`contract-revision` Code task. It cannot be triggered through MCP or by a worker.
The ordinary conflict policy remains unchanged. Authenticate the owner's separate
approval of the exact PR, revision, both refs, candidate tree, and two mechanical
conflicts: `formal/factory/Contract.tla` and the tracked
`ios/BradOS/BradOS.xcodeproj/project.pbxproj`. If there is any other conflict,
scope change, missing review or unresolved publication, leave the issue held.

Use the normal held reconciliation request plus a `revision_carry` object:
`task`, `run`, `published_run`, `published`, `previous_revision`,
`previous_graph`, `verified`, `project_blob`, `owner_decision` and `conflicts`.
The `verified` map binds each prior Code task to its accepted publication run,
exact published head, and ordered lineage of every subsequent journal-confirmed
publication or reconciliation (head and optional second parent). Invalidated
Code authority is discarded unless a later accepted reconciliation carries
that exact historical head, or another reviewed publication supersedes it.
This map must match independently replay-derived values; every Git parent is
verified in the private bundle. An ambiguous merge base or a special-file mode
change rejects the carry. The
`project_blob` binds the exact independently regenerated project content. The blocked runs must be
members of the current stopped Code ancestry, current PR remains open, current
ledger head must be the unrecorded publication's parent, and the published
task and issue refs must agree. The prior scope comes from a complete verified
journal replay, not from the supplied request, and only Code tasks recorded
satisfied under the prior graph contribute paths. The prior head, graph and
intent must match the approved retained work. Prepare the private candidate with
the published issue commit first and current integration second, not a rebase.

Resolve the specification conflict by preserving all current integration text
except its derived Revision literal, after reviewing the exact contract inputs.
Regenerate the tracked Xcode project from the auto-merged project.yml and source
tree in a disposable checkout without production data or credentials. Preserve
both parents' target/source memberships. Reject any manual project change
unrelated to the mechanical generation. If generation emits an unattached
random temporary identifier, verify that it references no other object and
preserve the integration identifier; record the regeneration and comparison
in checked evidence. The candidate may differ from Git's raw three-way result
only in the exact two conflicted paths, and the full integration-relative path
set must preserve the old implementation plus the literal.

The evidence review repeats the exact `revision_carry` object and includes the
trusted reviewer's checked logs. In addition to `npm run validate`, require
the contract test, XcodeGen comparison and factory models/mutation checks.
Native QA is deliberately not credited at the carry boundary: the new worker
performs fresh exact-tree QA after recovery. Owner authority and the XcodeGen observations
are verified outside the command by its trusted operator; the program validates
bound bytes and identity, not the authority of a name or test-log assertions.
Use the same host executable and one-shot conditional push. An unconfirmed send
is fenced; never resend. The resulting receipt preserves the PR and keeps the
Code task blocked. Once readback, replay and base freshness are verified, lift
the hold separately and resolve the exact stopped task so a fresh worker
assignment performs new exact-tree QA; the carry receipt is not itself QA,
an approval, a protected merge or release authorization.

### Foreman recovery of a divergent CI tooling branch

Use this only for a single tooling writer with a completed, read-only `hosted-baseline` Check, a waiting independent Review and a waiting Integration task. The baseline is historical evidence only. Keep its original report, measurement rules and tested head. Never count it as candidate validation.

Verify the last two stopped writers, their retired bindings and exact assignment, absence of their task refs, the unpublished local commit and its parent, and the protected integration and issue tips. Reproduce genuine in-scope conflicts privately. If a branch has one retired PR, require a closed, merged PR for this repository and integration whose merge SHA equals its head and is strictly behind both tips. Stop on ambiguous or conflicting ownership.

Use one authenticated `live_resolve_stopped_task` request for the latest blocked Code run with a fresh version and unique request ID. Omit options and retry_once. The rationale is the literal line `Conflict proposal v1`, then a newline and compact JSON in this exact order.

```json
{"tip":"<current issue SHA>","base":"<protected integration SHA>","prior":null,"verification_method":"<retained commit and parent, private evidence location and checks to repeat>"}
```

Read back the request ID before further action. The service checks both refs, the assigned scope and all three task branch absences before starting an isolated worker. The worker must verify the retained change independently, resolve both histories, run the full assigned checks and publish only the unique task proposal. The host verifies both parents, exact tree, QA, log and scope and holds only this issue while applying the receipt. Never manually push the issue branch. Check for a new independent review after confirmation and hold release. Verify the new PR and all required hosted checks separately.

### Recover a submitted Code tip on an intervening integration merge

Use this pre-PR path only when a provider Check failed on the published single-parent Code tip because its parent merged the originally assigned head with an older integration commit. Verify the issue ref equals the publisher task ref and the older integration commit is strictly behind the new protected base. Reproduce in-scope Git conflicts privately. The three later attempts must be the immediate blocked Check successor, a blocked foreman-guided writer and its stopped read-only recovery assessment. Confirm all their task refs are absent.

Use the authenticated stopped-task guide above for the assessment run with no options. Set `prior` to the submitted publisher run, and append this field after `verification_method` in the compact JSON, replacing each placeholder with its observed value.

```json
"intermediate":{"parent":"<merge SHA>","integration":"<second parent SHA>","stopped":[5,6,7]}
```

The service verifies launch causes, retired sessions, the failed Check and remote history before starting a new worker. The host repeats the ownership checks on claim and confirmation. Require fresh full verification of the combined tree and the normal task-only proposal. Verify receipt replay, downstream checks and protected integration independently. Never reuse a historical test result or substitute a private bundle for the published tip.

### Continue an unpublished intermediate proposal on newer integration

Only use this extension for one stopped intermediate proposal followed directly by one stopped verification assignment under the same approval. Verify both retained reports, their exact common tree, their authenticated foreman guides and the absence of both task refs. Reproduce the conflict against the new protected base before requesting work. Keep the old worktrees intact.

Guide the latest verification run with the same conflict protocol, issue tip, publisher and intermediate history. Set the new target base to current integration. Append a `continuation` object inside `intermediate` with numeric `proposal` and `verification` run IDs, the original assigned `base` and the retained `tree` SHA. Describe the approved local verification tools and retained evidence in `verification_method`. Do not include options. Check the request readback and actual worker binding.

Only the new assignment can publish on its unique task ref. Preserve both histories and revalidate the changed tree. Earlier reports cannot satisfy the new proposal, the independent checks or protected integration. The host rejects a prior publication, changed ancestry, conflicting reports and any second continuation.

### Recover a rejected evidence-only revision carry

This procedure applies only to historical bases that still contain the
`Revision` declaration. Never restore it to resolve a new conflict.

Use this path only when a confirmed literal revision carry was followed by a
submitted QA commit with the identical tree and a single parent equal to the
recorded issue head. Verify that the task and issue branches and open PR still
name that commit. Verify the successful Check, subsequent rejected Publish and
the immediately blocked successor with no task ref. Preserve both assignments
and evidence. Do not publish another empty commit.

When integration has a real Revision conflict, use the stopped-task conflict
proposal guide on that successor. Set `tip` to the submitted QA commit, `base`
to protected integration and `prior` to its submitted run. Include a
`verification_method` explaining the previously tested tree, required fresh
merged-tree checks and the pinned local verification/tla2tools.jar under the
host bin directory. Omit options and retry_once. Check the request receipt
before further action.

The worker can edit only the Revision literal. The host reconstructs the merge
from both parents, checks the inherited path set against the confirmed carry,
and requires the new proposal's QA and validation log. A lost send must be
confirmed by exact readback. Never resend a pending publication. Keep the
existing PR and wait for protected checks on its new head.

### Published tooling PR with a historical hosted baseline

For the independent-scope gate failure on an existing PR, use the trusted
`ProjectConflict` procedure above with source `host-projection`. This case
requires exactly one tooling writer depending on a read-only `hosted-baseline`,
a submitted independent Review and a submitted Integration. Verify the recorded
baseline report and measurement rules, the protected current base, open PR,
issue and task heads and the complete issue-side diff. Use the unique actual
merge base as `snapshot`. A copied tree is ineligible here.

The host checks the published parent against the original launch and checks
the downstream bindings before assigning a new worker. The issue and PR stay
in place. The worker must resolve only approved conflicts and verify the
complete combined tree. The original timing sample stays historical.
Recheck the new independent review, protected CI and matched hosted timings
on the updated PR. A proposal or a local timing is insufficient.
