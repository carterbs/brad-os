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
promotion transitions. The CLI exposes observation only. The GitHub adapter
reads protected state. The disposable Git test writer atomically checks both
heads. The GitHub PR merge API accepts only an expected head. A separate
protected merge mechanism must fence the expected base as well before
unattended writes can be enabled.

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
