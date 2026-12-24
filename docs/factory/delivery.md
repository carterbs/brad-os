# Engineering, integration and releases

## Planning guidance for BradOS

BradOS serves one person. Prefer the smallest coherent solution with a clear recovery path. Estimate risk from plausible harm, likelihood and reversibility. A large diff alone says little about the risk. Treat health data, credentials and irreversible changes carefully. Avoid speculative enterprise requirements.

Sol should keep straightforward work together, expose genuinely independent work and define shared interfaces before splitting tightly coupled tasks. Choose Luna for focused routine changes, Sol for complex state and multi-component work, and Astra for particularly difficult reasoning. These are defaults. Record why each model and review is useful. The planner can add specialist or multiple reviews for specific risks. A reversible UI edit may need only self-review and tests. A destructive migration merits independent scrutiny of preservation and recovery.

Every worker follows the [repository workflow](../conventions/workflow.md) and [testing conventions](../conventions/testing.md). Build to meaningful interfaces, favor cohesive components, model invalid states explicitly and keep dependencies replaceable. Unit test business rules, integrate across real boundaries and reproduce bugs with regression tests. Use deterministic lint, compilation and architecture checks wherever possible. Verify user-visible behavior in the right environment. A model's confidence is insufficient evidence.

## One PR per code issue

The [role prompts](../../factory/prompts) instruct each agent to create its own dedicated Git worktree. The host must enforce isolation. For code commits, set `BRAD_FACTORY_BRANCH=factory/task-{issue}-{run}` from the assigned IDs. The pre-commit hook then checks the registered linked worktree and exact branch before normal validation. This guard is opt-in.

The Worker publishes a single-parent task commit on that branch and fast-forwards `factory/issue-{issue}` from the expected tip. Keep task branches for ancestry checks. The trusted BradOS executor verifies the combined head and opens or reuses the PR. Check and Review submissions must carry evidence for the assigned head. They remain worker reports. A [private artifact](artifacts.md) is delivered to the foreman by verified run and digest. Evidence-only issues can reach `Verified` without a PR or release membership.

1. Branch the issue from a verified integration revision. Each coding task gets its own branch based on a recorded issue head. Each run uses an isolated checkout. A resumed task keeps track of its prior commits. Tests, research and review may return evidence only.
2. Workers test, self-review and repair within scope. Sol may schedule independent review per task, a cross-task review, a whole-issue review or none. Represent reviews as tasks with an exact subject and acceptance criteria. Never require unrelated workers to finish a wave.
3. Prepare an integration candidate against the observed issue tip outside any critical section. Run relevant checks on that candidate. Update the issue ref only if its current SHA equals the expected parent. Enforce this atomically at the authoritative ref. Record the verified new tip.
4. If two candidates share a parent, one wins. Rebuild the other against the winner. Send actual conflicts to the responsible worker. Refresh affected tests and reviews. Never force unrelated work out of the branch. After an uncertain push inspect ancestry before retrying.
5. Reconcile by issue identity and head branch before creating a PR. Reuse the same PR through repairs. Collect issue-level evidence against the integrated candidate, including the planned reviews. Bind checks to current head, base or tested merge tree, intent, policy and check identity. New commits invalidate stale evidence.
6. Preserve worker evidence before publication, during recovery and on an open PR. Keep the tested commit, its original parents and evidence when only protected integration advances along its history. Compare a two-parent candidate against the exact second parent used for testing. Keep read-only verification on its assigned source. Finish missing or failed checks.
7. Verify the latest protected tip, the exact PR head, all five required GitHub checks, review policy and GitHub’s clean merge result. A base advance alone requires no rebase, merge commit or repeat worker QA. A conflict needs a scoped repair. A changed issue head still needs its own evidence.

For a held issue with an owner-approved conflict resolution, use [held issue reconciliation](../../tools/dev-cli/factory-cli.md#held-issue-reconciliation). Only the dedicated host may claim this operation against the pinned protected integration branch. It verifies an ordered two-parent candidate and test evidence, conditionally advances only the existing issue ref and confirms the result independently. Preserve the same intent and PR. Keep uncertain publications fenced and rerun invalidated review and checks before delivery. Ordinary worker publication still requires one parent. This operation cannot promote integration to main or initiate a release.

The service polls outstanding GitHub observations every 30 seconds and merge observations every 60 seconds. By default it only reads GitHub. With `--protected-merge`, it revalidates a freshly claimed merge against the recorded PR, head, base, required checks and branch protection before requesting `gh pr merge --merge --match-head-commit`. If integration advances after a merge is claimed, the executor verifies ancestry, requires non-strict integration protection, checks GitHub’s clean result for the new base and unchanged issue head, and rechecks both refs before sending. When the reported PR base lags, the synthetic merge must have the latest tip and issue head as ordered parents. A rewrite, stale comparison or moving ref stops the send. Ordinary integration work accepts either Boolean freshness setting on main. Initial cutover and promotion to main still require strict main protection. A command exit cannot establish success. Reconcile the merge commit, parents and base inclusion by polling without blindly resending.

Dot may resolve an exception, return work for repair or replan within scope. Record her rationale against the candidate. A policy exception cannot bypass repository protection, authorize new intent or turn failed mandatory checks into passes. Never route routine engineering questions to the owner. Track unrelated discoveries as proposals.

### Reassessing previously published work

A worker can confirm an unchanged issue tip by creating its own task ref at the existing commit. The host also recognizes earlier evidence-only commits. It checks each stopped submission and task ref along the same revision, the original parents, scope and protected baseline, and the exact submitted tree. A changed tree or unrelated parent is a different candidate.

After the old evidence or parent checks exhausted repairs, the automatic recovery service may return that submission to the worker once. The service must verify the bound launch, current refs, source, scope and evidence first. It uses the normal versioned mailbox. The worker still decides whether to submit. Existing issue holds, review tasks and all PR gates remain in force. Refer unresolved ownership, contradictory requirements or a repeated rejection to the foreman.

## Repairs discovered during iOS QA

Workers may fix a reproducible defect that prevents the assigned journey from meeting its acceptance criteria. Examples include an overflowing quantity, unreadable contrast or a broken retry. Keep the agreed outcome and reproduce the defect before editing. Report unrelated discoveries separately. Escalate changes involving credentials, permissions, privacy, data access, release controls or another task's files.

For each Code task in a plan revision, the worker may modify up to two extra existing Swift views, components, models, view models or extensions and add or modify up to two Swift test files. The cumulative allowance is 200 changed lines across those extra files. Include a planned edit and at least one additional regression test file. Run full validation and repeat the guest journey on the staged tree. Include the four Worker QA trailers and one additional line such as `QA-Repair: quantity 1e19 traps | preview cannot open | large and small amounts render in the regression test`.

The host checks the published diff, file types, path ownership, limits and evidence before accepting the issue head. A worker can push a branch before this check. Preserve rejected refs for reconciliation. The worker remains responsible for the accuracy and relevance of the reproduction and observed result. Reconciliation carries forward accepted paths within the same revision. Changing the plan expires the allowance. Upgrade all journal readers before the executor can emit `PublishedRepair`.

## Release state machine

BradOS ordinary issue PRs target `integration`. Only a separately authorized release can promote protected `integration` to protected `main`. An issue merge records its integration SHA. It cannot attest main inclusion or start distribution on its own. The batch controller binds the ordered integration receipts to the protected main merge and starts a separate delivery ledger with those issue IDs. Never relabel an integration receipt as a main commit. See the [cutover procedure](../../tools/dev-cli/factory-service.md#brados-integration-cutover).

The reducer tracks release state after merge. Separate executors must supply verified history, run QA and perform distribution. Each project has its own release ledger. The initial target is a tested build available to the intended TestFlight tester. Actual device installation is a separate observation. A future policy adds automated smoke tests after distribution. Backend deployment requires its own policy.

- **Accumulate.** Walk verified main history from the last distributed boundary in first-parent order. Count distinct merged factory issues once, regardless of task or commit count. Map PRs to their main inclusion commits. Account explicitly for unrelated commits and reverts. Stop on unexplained history changes.
- **Freeze.** On reaching N choose the Nth eligible inclusion commit. On idle or authenticated demand with fewer than N, choose the latest eligible commit. No empty batches. Proposed idle means no runnable or active work, pending integrations, outstanding plans or retry timers for a configured quiet interval. Explicitly blocked work alone need not delay a release. Recheck at expiry.
- **Deduplicate.** Claim one active batch per project transactionally. Coalesce simultaneous triggers for the same boundary. Store the ordered issue list, trigger reasons, build identifiers and immutable commit. Later merges belong to subsequent batches. Re-evaluate immediately after completion.
- **Build and verify.** Use a trusted Mac environment. Build from the frozen SHA, run unit, integration, regression and simulator QA, and bind reports to the candidate. Keep signing credentials local. Continue independent development during QA.
- **Distribute.** Upload once per verified build identity. Reconcile ambiguous uploads with App Store Connect before retrying. Track processing and tester eligibility. Only confirmed availability for the intended group advances the distributed boundary and emits `release.available`.
- **Recover.** On QA failure or rejection stop distribution and send Dot the evidence. Keep the frozen record and cursor. Retry an unchanged transient failure using the same release identity. A code change needs a new candidate and fresh QA, explicitly superseding the old candidate. Preserve outstanding membership without double counting. New product scope still needs agreement.

Example with N = 10. Issues 1–10 freeze at main commit M10. While QA runs, 11–13 merge. A duplicate callback for issue 10 changes nothing. Availability of M10 advances the cursor only through M10. If the queue then drains, idle can trigger a three-issue release. Never move the tested boundary to M13 because it is now the latest commit.

## Deliver a GitHub tag to internal TestFlight

Run `factory-release TAG` on the trusted build host. This command authorizes delivery of the real phone and Watch app to the configured internal group. Pushing a tag starts CI only. Review the tagged source before invoking the command. Build scripts run on the signing host.

The command resolves the exact remote tag, waits for required checks on its commit, archives from a clean detached checkout and verifies the signed phone and embedded Watch package. It rechecks the tag and CI before upload and group assignment, then waits for Apple to confirm internal access. The receipt records acceptance QA as `not_run`. It makes no branch, PR, independent review, backend or App Store submission changes.

Use `factory-release --status TAG` to see the local receipt. Repeat the original command to resume polling. A moved tag or changed audience requires a fresh tag. An ambiguous upload needs investigation before any further send. Preserve the receipts when moving the service.

### Host setup

Install the release binary in `bin/` and create `private/tag-release.json` under the same installation root. Restrict both directories and the binary to the operator, and the file to mode 0600. Keep the configuration, artifacts and Apple access outside all checkouts and worker environments. Run `factory-release --check` to validate local settings without contacting providers.

The JSON object takes `repository` (GitHub owner/repo), `checks` (an array of required check names and numeric GitHub App IDs, for example `[{"name":"CI","app_id":1}]`), and the `root`, `directory` and `build` fields from the example below. Use the actual required checks for this repository. Use the same private directory for jobs sharing the distribution lock. The tag command uses neither the scheduler database nor its policy. Use the host Xcode account for provisioning and the App Store Connect key for the existing internal destination. Each release host needs Git, authenticated GitHub CLI, Xcode and XcodeGen.

## On-demand integration promotion

BradOS issue PRs target integration. The trusted Mac runs a separate release controller with a private checkout and state directory (mode 0700). It reads a single verified scheduler snapshot, counts distinct issue receipts on the integration first-parent history outside main, and freezes the policy threshold. An eleventh issue cannot change the tenth candidate. A revert or duplicate receipt stops the batch for reconciliation. When necessary a two-parent commit brings protected main into the frozen candidate. A one-time resolved_head must have those exact parents, take the product from the frozen commit and keep main’s tooling.

Build factory-promotion and factory-batch-test side by side. The queue command fetches Git references without publishing. Schedule the cycle command on the trusted Mac. Each invocation locks active.json and resumes the recorded operation.

```sh
factory-promotion simulate
factory-promotion queue --config /private/path/batch.json
factory-promotion cycle --config /private/path/batch.json --execute-protected-merge --execute-internal-testflight
```

Keep the configuration outside the checkout. Omit build while provisioning the signing account. Delivery waits for it.

```json
{
  "root": "/Users/operator/workspaces/brad-os",
  "directory": "/Users/operator/.local/share/brad-factory/batches",
  "database": "/Users/operator/.local/share/brad-factory/project.db",
  "policy": "/Users/operator/.local/share/brad-factory/policy.json",
  "build": {
    "export_options": "/Users/operator/.local/share/brad-factory/ExportOptions.plist",
    "testflight": {
      "bundle_id": "com.bradcarter.brad-os",
      "version": "1.0.0",
      "initial_build_number": 1,
      "app_id": "APP-ID",
      "group_id": "GROUP-ID",
      "tester_id": "TESTER-ID",
      "internal_group": "BradOS Internal",
      "key_id": "LOCAL_KEY_ID",
      "issuer_id": "LOCAL_ISSUER_ID",
      "private_key_path": "/Users/operator/.appstoreconnect/private_keys/AuthKey_LOCAL_KEY_ID.p8"
    }
  }
}
```

A create-only branch named factory/release-<integration SHA> feeds a protected main PR. Check the active batch’s candidate.json. Required CI and current review precede Mac QA. Before merge and again before signing, the controller builds and launches the app, runs BradOSTests on the leased simulator, verifies all cases passed without skips on the leased device in xcresult and verifies XcodeGen reproduced the project file. On a locked Mac only the [documented suspended test host](../guides/locked-mac-qa.md) can be resumed once. A 30-minute timeout fails the test step. The operator verifies the integration receipt and log, and requires evidence.json following [worker QA](worker-qa.md) for that exact manifest, including exploratory UI and all approved criteria. Failed evidence must be investigated. Recheck the tree, PR, protection and review before requesting the merge. Only an observed main merge with both expected parents may enter signing. Place the production GoogleService-Info.plist beside the private export options. Signing uses a separate checkout and verifies the archived Firebase configuration before export. Use an internal-testing-only export plist, an existing internal group with no public link and a local App Store Connect key. Confirm the exact processed build and group before archiving the batch. There is no App Store submission or backend deployment.

State records a pending operation before each provider write and uses a local exclusive lock. If a PR, merge, upload or group-assignment response is uncertain, rerun the same command to reconcile provider state; it will not issue a second write while the first remains unresolved. Keep the state, Xcode export settings, QA artifacts and signing key outside the checkout with local-only permissions. Do not edit or delete a pending state record to retry a write. The required branch protection, GitHub write access, Mac simulator tools, signing key, app and existing internal group must already be available. The command stops when any evidence or permission is missing.

### Repair a frozen iOS batch

On the trusted host, preview one protected integration merge against the exact open promotion. The factory issue outcome must name the full failed head. Use the merge commit from the factory receipt.

```sh
factory-promotion repair --config "$config" --pr "$promotion" --previous "$failed_head" --merge "$repair_merge"
```

The preview fetches refs and creates local Git objects. It leaves the branch and batch unchanged. Inspect the returned base, head, tree and manifest. A repair can include only regular Swift source or test additions and edits under the iOS app. The old and new file identities must match the protected change exactly. The service can sync a newer tooling-only main. It stops on conflicting code, changed membership, stale approval state or a product change on main. Route an incompatible repair to a worker with the exact failed head and source merge.

After checking the preview and existing holds, repeat the command with `--publish "$plan"` using the returned plan digest. The service checks the old branch tip and verifies the new one on the same PR. Retry the identical request after uncertain publication. The controller reconciles the remote head against the saved receipt and manifest before considering newer tooling. If the retry returns a reconciled commit and a new plan, verify the updated preview before publishing that plan. The prior digest cannot authorize another push. The previous batch retains its evidence. The replacement needs fresh checks, integration tests, independent UI evidence and review. This command cannot merge main or start distribution.

## Replacing a closed batch on demand

For an explicitly requested full integration snapshot, first check all intervening
changes, reconcile any release-only fixes and close the unmerged promotion.
Pin its observed head, its active batch ID, current main and current integration.
Run on the trusted Mac with the private configuration.

```sh
factory-promotion replace --config FILE --pr NUMBER --batch ID --previous CLOSED_HEAD --base MAIN --through INTEGRATION
```

The controller verifies the closed PR and requires main ancestry, the existing
receipt prefix and a fresh branch. It archives the previous state and keeps all
prior evidence. A hold, pending decision or merge attempt blocks replacement.
The ordinary cycle opens a new PR and requires fresh evidence. Later integration
work stays out of the snapshot. The normal threshold applies again after delivery.

## Expanding a held batch

Use this operation only when an approved dependency cannot be replayed on the existing product. Obtain the active batch identity and the ordered, comma-separated issue IDs from the private release and queue readouts. Include every approved issue from the original cutoff through the selected merge, in first-parent order.

```sh
factory-promotion supersede --config "$config" --pr "$pr" --batch "$batch" \
  --through "$merge" --issues "$ids"
```

The preview verifies the original manifest and each added protected product merge, including the required checks on its exact PR head. The existing PR keeps its branch name. The new product comes from the specified prefix plus the release fixes. The controller keeps protected main tooling and excludes later integration work.

A conflict returns the paths and source revisions without a publishable plan. Have the factory reconcile the entire release delta in one protected integration PR. The approved repair outcome must name the full previous release head and through commit. A worker may edit the conflicts and must carry all other files exactly as merged. Repeat the preview with `--resolution "$repair_merge"` after protection confirms the repair. The repair provides provenance for existing criteria. If integration advanced after the worker branched, the controller verifies the protected merge and exact PR checks, then compares the worker’s original inputs with the frozen source. A later independent edit stays on integration. Ambiguous ancestry, changed inputs or a mismatched merge keep the hold in place.

If the open release branch already contains a merge of the held head and protected main, the controller verifies both parents, the full merge tree and the tooling paths. A successful replacement retains that commit in its ancestry.

A repair PR can also contain a later merge of integration to regenerate the Xcode project. The controller verifies both submitted trees against the same task and revision. It checks the final protected PR and allows only the generated project to differ from the automatic merge. It takes the release delta from the original submission after checking all inputs and clean outputs against the selected batch. Later integration features stay outside the release.

Review the returned base, head, tree, issues and manifest before repeating the exact command with `--publish "$plan"`. Retry the same request on an uncertain response. Only a matching staged receipt and remote PR can confirm the replacement. If protected main advanced, inspect the reconciled head and authorize a fresh plan before syncing tooling. A later verified `repair` keeps the expanded membership and binds it to a fresh manifest. Keep prior evidence in its original directory. The operation stops before candidate checks, independent QA, approval, merge or distribution. These gates apply anew to the replacement. The normal queue threshold stays unchanged.

## Dot and the local service

The [local MCP server](../../factory/mcp/README.md) supports trusted stdio clients, cursor reads and resource subscriptions. Workers use [unattended instructions](../../factory/prompts/unattended.md). A terminal question explicitly addressed to Dot is stored separately from the public journal. A live approval wait keeps its claim and can only be answered through an authorized runtime client. A stopped blocked task can be resumed with foreman feedback. Reconcile current blockers on reconnect even if a notification was missed. The tunnel and remote wake-up path are pending.

Expose narrow, authenticated tools for summary, ready work, issue or run evidence, proposal submission, agreement capture, hold or resume, exception resolution and release requests. Separate read, worker-report and privileged foreman permissions. Require an actor, expected revision and idempotency key for writes. No general shell or SQL endpoint. Cloud workers receive only the required assignment data.

**Proposed path.** Run an authenticated HTTP MCP server on the Mac. A [Secure MCP Tunnel](https://developers.openai.com/api/docs/guides/secure-mcp-tunnels) supplies an outbound connection for discovery and subscription. Under [MCP Events](https://developers.openai.com/plugins/build/mcp-events), implement event listing, subscription and unsubscribe. Store filters, expiry, callback and protected signing secret. Verify callbacks, send signed outbound HTTPS webhooks, restrict destinations and reject redirects to private addresses. Verify account permissions and end-to-end delivery before enabling it. A local stdio server alone cannot establish that cloud subscription.

The event envelope carries a stable ID, project, sequence, type, entity revision, timestamp, concise summary and evidence reference. Deliver selected events from the committed outbox. Deduplicate on ID, retain pending records through outages, back off on transient failures and replay from the last contiguous acknowledged cursor. A webhook acknowledgement confirms transport only. Do not claim the owner read it.

| Event | Expected handling |
| --- | --- |
| Task progress, normal merge, release started | Record locally. Suppress routine interruptions. |
| Blocked task, unknown worker, release failure | Dot investigates and resolves within agreed intent. |
| Confirmed merge conflict | The implementation worker resolves compatible changes in its scope and retests the new head. Ask the foreman about incompatible intent or missing authority. A clean advance only refreshes the protected gate. |
| Promotion conflict | Hold TestFlight. Use the reported frozen and main commits for a private worker repair. The batch controller does not launch a worker or permit a product-tree override. Require protected integration and fresh candidate QA before delivery. |
| Missing prerequisite | Return `DOT: PREREQUISITE: ...` with evidence and the smallest proposal. The foreman decides whether to pursue it. Expanding scope requires owner approval. |
| Missing unpublished work | Require a stopped owner, evidence of a missing job, an independent assessment and current ref checks. Permit one redo per task revision. Foremen can read `get_blockers.recovery_notices` and `get_usage.delivery.lost_unpublished_redos`. A stopped successor is flagged separately. |
| Changed product scope | Dot requests an explicit owner decision. |
| Release available | Dot normally sends build number, highlights and TestFlight access details. Avoid duplicate announcements. |
| Idle or new proposal | Dot may consolidate for a later conversation. Never auto-create issues. |

If direct access fails, retain pending events. A local Luna session can be asked to query the Mac using a factory skill once MCP access is verified. That fallback alone cannot wake Dot. Do not introduce periodic model polling by default.

### QA after a verified revision carry

This procedure applies only to historical bases that still contain the
`Revision` declaration. Never restore it to resolve a new conflict.

A submitted worker can satisfy a confirmed revision carry with a single-parent
evidence commit on the exact carried tree. Both remote refs and all QA trailers
must match. If an earlier executor rejected that publication after Check, keep
the journal intact. A foreman-guided conflict proposal can retain that tip as
its first parent and protected integration as its second. The original verified
paths remain read-only. Only the Revision literal may differ from the automatic
merge, and the new tree requires fresh verification. See the
[recovery procedure](../../tools/dev-cli/factory-cli.md#recover-a-rejected-evidence-only-revision-carry).
