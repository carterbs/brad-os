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
   build. Stop exploration before the host runs a reviewed, synthetic scripted
   journey. The broker binds both source and execution identity. The second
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

The consumer library exposes `runtime::cycle`, `Consumer::poll` and durable
promotion transitions. The CLI exposes observation and private lab qualification. The GitHub adapter
reads protected state. The disposable Git test writer atomically checks both
heads. The GitHub PR merge API accepts only an expected head. A separate
protected merge mechanism must fence the expected base as well before
unattended writes can be enabled.

A consumer poll must be less than 120 seconds old. During a running job the
dispatcher renews its own claim every 30 seconds. A missing, stale or
future-dated heartbeat preserves the original pre-merge path. Jobs run
outside the denied operator directory in a temporary private checkout.
Only the separate scratch directory is writable by the QA model.

With the pinned App Server, an unapproved simulator start under the QA
profile's `never` policy fails before invoking MCP. Under `on-request`, an
exact bound simulator start elicitation receives the bounded error
`simulator_start_unavailable`. The model may see a rejected call. The host
must see a successful start and real inspection item on the bound turn before
scripted adjudication. A rejected call is infrastructure failure. Other
approvals stay with the user. No automatic simulator approval is configured.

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
