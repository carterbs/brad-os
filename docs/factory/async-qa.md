# Post-merge simulator QA

This is an opt-in candidate workflow. The installed service continues to use
[worker-owned QA](worker-qa.md) until a coordinated cutover. Running the
observer cannot enable deferred QA or create release evidence.

## Trace a batch offline

Use a trusted local clone containing the protected commits, a consistent private
SQLite backup and the matching policy. Keep the cursor directory private
(mode 0700, owned by the operator, canonical path). The journal contains issue
criteria. Share only the summary.

```sh
factory-scheduler verify-replay "$DB_COPY" "$POLICY"
factory-candidate shadow "$CURSOR" "$REPO" "$DB_COPY" "$POLICY" "$BASE_SHA" "$TIP_SHA"
factory-candidate status "$CURSOR"
```

Repeat with the same cursor, baseline and policy as the integration tip advances.
Append individually reviewed maintenance commit SHAs only for untracked
maintenance. A pending factory merge cannot be classified this way. Unknown
history, orphaned receipts, backwards movement and ambiguous merges stop
observation. Shadow retains the first selection and shows arrivals behind it.

## Exercise protected transitions offline

`factory-candidate qualify PRIVATE_LAB [MAINTENANCE_SHA ...]` advances one
transition in an existing private qualification fixture. It accepts a canonical
operator-owned directory below the system's canonical `/tmp` with mode 0700.
It checks the enrolled `candidate-qa` journal, `policy.json`, disposable
`factory.db`, `receipts`, isolated `vm` proof store and private bare
`remote.git`. A local policy record, PR review and CI results are supplied
independently. The command cannot grant review, run inference or select a
network remote. It can move only the fixture's refs. The observer's shadow
cursor is incompatible with this command.

The local transaction pins the expected main and candidate heads, approval,
policy and checks together. Changed inputs abort the transaction. A second
independent CI result on the promoted main is required before exporting a
receipt. Never copy lab receipts or state into an operator installation.

Run the combined canary on a disposable test host with the repository test
wrapper. It exercises both the successful promotion and defect mailbox paths
using a simulated guest and scripted App Server replies.

```sh
cargo build --locked -p dev-cli --bin factory-vm
FACTORY_CANDIDATE_VM_TEST_CLIENT="$PWD/target/debug/factory-vm" scripts/factory-worker-test cargo test --locked -p dev-cli --lib candidate_operator_canary_runs_verified_script_and_adjudication -- --ignored
```

## What the consumer does

1. Join protected first-parent integration history to the factory's verified
   merge receipts. Seal a contiguous prefix at five feature obligations or
   after ten minutes from the oldest waiting feature. Keep later merges queued.
   There is one active batch, five coding slots and two exclusive guest slots.
   Neither a second simulator client nor another agent shares the guest.
2. Pin the Git commit, tree, coverage and expected main parent. After a main
   merge wrapper, construct a two-parent candidate and carry required repairs.
   Conflicts stop selection. Publish the candidate under the protected PR
   workflow and wait for required checks before starting the independent turn.
3. The host records the claim before launch. The read-only worker explores
   through simulator MCP. Use `simulator_reset` between scenarios on the same
   build. Close interactive control before the host runs the reviewed synthetic
   scripts. On a warm assignment the broker keeps the exclusive slot, read-only
   archive and occupation meter while the guest shuts down its exploratory
   runner, simulator and local services. The next request must present the
   enrolled plan and identical archive within five minutes. It consumes that
   handoff once. A mismatch cannot start a replacement guest. Revocation,
   expiry and broker exit release the guest. Never attach by guest name.
   Each scripted journey gets fresh devices, emulator, API, fixtures, runner
   and screenshots. The built application and compiled backend remain in the
   guest. Run the requested Core suite once and retain distinct hosted results. The broker binds both source and execution identity. The second
   turn reviews scoped receipts after VM authority is revoked. Missing evidence
   stays inconclusive. A diagnostic screenshot alone cannot clear a criterion.
   For a reviewed unpaired iPhone product assertion, use the entire message
   `FACTORY_PRODUCT_DEFECT:<digest>` with the lowercase hex result of
   `factory::hash(&(issue, criterion))`. Capture the bound screenshot before
   the assertion. Leave setup failures unmarked. Failed Watch, hosted and
   unmarked executions remain inconclusive.
4. Verified defects produce stable proposals for the existing factory approval
   path. Wait for an authorized linked repair, forward integration and fresh
   QA. The original coding task stays merged. Ambiguous launches stay claimed.
   Inspect the exact recorded thread and turn before recovery. A timeout alone
   cannot retire a claim.
5. Recheck proof and protected refs before promotion. Check the resulting
   main commit's exact tree, parents and CI before exporting a private clearance.
   Only certified-main delivery may consume it. Preserve release cooldown,
   signing and internal TestFlight approval boundaries.

## Activation prerequisites

The operator service invokes `factory-candidate run-protected` to advance
the enrolled workflow. This command **can publish and merge**. Do not run it
for offline rehearsal. It accepts no repository, credential, issue or target
overrides. Use one service instance and poll more frequently than the health
deadline. Keep five coding slots and the two exclusive guest slots. One
independent QA dispatcher owns the active batch.

Under the fixed operator deployment's private directory, provision the
following through the approved service installation.

- `candidate-remote.json` is a private version 1 authorization with
  `repository` set to `carterbs/brad-os`, the dedicated GitHub App's
  `app_id` and `app_slug`, the approved `model` and `effort`, and a
  `maintenance` list of reviewed commit IDs.
- `candidate-github` holds the scoped provider configuration.
  `candidate-repo.git` is an isolated bare object cache. Keep both private.
  The QA model has no access to either.
- `candidate-recipes/<candidate>.json` binds the exact candidate, the
  `brados_core` requirement and per-issue `criteria` to the reviewed
  journeys. Use `journeys.mode = warm` and one ordered scenario per issue.
  Each scenario pins `issue`, `selectors` and `swift_sha256` for
  `<candidate>-<issue>.swift`. A changed candidate requires a new review.
  A missing recipe cannot clear QA.
- Keep the previously enrolled policy, durable candidate journal, qualified
  VM kit and certified-main receipt destination. A config file alone cannot
  enroll any worker or change the release source.

### Protected promotion

Require the original protected checks and a dedicated required check
`Factory candidate QA` on main pinned to the configured GitHub App.
Require strict updates, administrator enforcement, PR review and merge commits.
Disable auto-merge and other merge methods. Only the operator writer may
attest the exact provider test merge after checking both ordered parents,
the tree, approval, CI and authenticated QA. A check on the candidate head
or an ambiguous status blocks promotion. The merge request pins the head.
Independently verify the resulting main parents, tree and CI before release.
An issued check alone never authorizes delivery.

If main advances, fence the old candidate and preserve any outstanding
worker or uncertain write. Reconcile the old PR first. Rebuild against the
verified descendant while preserving the original feature prefix, repairs
and protected changes. Run fresh QA and CI. The explicit
`factory-candidate requalify-protected` path uses the same operator controls.
Never retire an uncertain run based only on elapsed time.

A consumer poll must be less than 120 seconds old. During a running job the
dispatcher renews its own claim every 30 seconds. A missing, stale or
future-dated heartbeat preserves the original pre-merge path. Jobs run
outside the denied operator directory in a temporary private checkout.
Only the separate scratch directory is writable by the QA model.

The independent profile allows only its eleven named simulator MCP tools
under the assigned relay. Its general approval policy remains `never`.
Use the latest inspected frame for a unique accessibility match. The guest
revalidates the live control and taps the center of the visible bounds. Verify
the resulting screen before deciding what to do next. An unchanged screen is
unconfirmed. Never automatically replay an action that might have succeeded.
The host checks the assigned transcript for a successful start, actual image,
fresh resets across scenarios and a confirmed stop. A missing permission
remains a failed start. No other worker profile inherits this configuration.

Before cutover, qualify that mechanism, the independent consumer service and
its reviewed per-candidate journey inputs. Check that the scheduler forwards each verified defect to its
ordinary worker proposal mailbox exactly once. Rehearse on isolated copies, including a
failed assertion, a repaired candidate, lost responses and restart. Require
protected CI and coordinated installation of matching binaries, prompts and
VM kit. Drain old assignments, verify the certified baseline and private
receipt directory, and enable certified-main delivery before enrolling the
new planner boundary. Earlier assignments and explicit pre-merge checks retain
their original obligations.

For a rollback, stop new deferrals, preserve outstanding claims and keep the
certified release gate closed until every deferred change is reconciled.
Never switch delivery back to unverified integration while coverage is pending.
Keep the private journals, VM receipts and promotion history for recovery.

### Moving an earlier plan to candidate QA

An operator may enroll a reviewed, unpublished Code task for one new
assignment. Preserve its issue, accepted plan, source and stopped checkpoint
chain. The private `candidate-migrations` journal holds only the exact
`migration_key` digests for these transitions. Bind each grant to the task
definition, issue, policy, intent, graph, revision and last attempt. Pin the
source too, except when a first assignment must wait for dependency merges.
In that case require the scheduler's bound revision and exact consumed inputs.

Before granting, check both issue and task refs for unexpected publication.
Save unpublished work and inspect the stopped handoff. Use the ordinary
versioned scheduler controls to resume the task. A new worker thread receives
the prior checkpoint locations without inheriting the previous session.
Changed attempts, PRs, missing receipts and mandatory native checks retain
the ordinary path. The active consumer, certified release and qualified VM
checks still apply. Remove the private grants after the reviewed launches.
