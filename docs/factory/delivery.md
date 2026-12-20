# Engineering, integration and releases

## Planning guidance for BradOS

BradOS serves one person. Prefer the smallest coherent solution with a clear recovery path. Estimate risk from plausible harm, likelihood and reversibility. A large diff alone says little about the risk. Treat health data, credentials and irreversible changes carefully. Avoid speculative enterprise requirements.

Sol should keep straightforward work together, expose genuinely independent work and define shared interfaces before splitting tightly coupled tasks. Choose Luna for focused routine changes, Sol for complex state and multi-component work, and Astra for particularly difficult reasoning. These are defaults. Record why each model and review is useful. The planner can add specialist or multiple reviews for specific risks. A reversible UI edit may need only self-review and tests. A destructive migration merits independent scrutiny of preservation and recovery.

Every worker follows the [repository workflow](../conventions/workflow.md) and [testing conventions](../conventions/testing.md). Build to meaningful interfaces, favor cohesive components, model invalid states explicitly and keep dependencies replaceable. Unit test business rules, integrate across real boundaries and reproduce bugs with regression tests. Use deterministic lint, compilation and architecture checks wherever possible. Verify user-visible behavior in the right environment. A model's confidence is insufficient evidence.

## One PR per code issue

The [role prompts](../../factory/prompts) instruct each agent to create its own dedicated Git worktree. The host must enforce isolation. For code commits, set `BRAD_FACTORY_BRANCH=factory/task-{issue}-{run}` from the assigned IDs. The pre-commit hook then checks the registered linked worktree and exact branch before normal validation. This guard is opt-in.

The Worker publishes a single-parent task commit on that branch and fast-forwards `factory/issue-{issue}` from the expected tip. Keep task branches for ancestry checks. The Integrator verifies the combined head and opens or reuses the PR. Check and Review submissions must carry evidence for the assigned head. They remain worker reports. A [private artifact](artifacts.md) is delivered to the foreman by verified run and digest. Evidence-only issues can reach `Verified` without a PR or release membership.

1. Branch the issue from a verified main revision. Each coding task gets its own branch based on a recorded issue head. Each run uses an isolated checkout. A resumed task keeps track of its prior commits. Tests, research and review may return evidence only.
2. Workers test, self-review and repair within scope. Sol may schedule independent review per task, a cross-task review, a whole-issue review or none. Represent reviews as tasks with an exact subject and acceptance criteria. Never require unrelated workers to finish a wave.
3. Prepare an integration candidate against the observed issue tip outside any critical section. Run relevant checks on that candidate. Update the issue ref only if its current SHA equals the expected parent. Enforce this atomically at the authoritative ref. Record the verified new tip.
4. If two candidates share a parent, one wins. Rebuild the other against the winner. Send actual conflicts to the responsible worker. Refresh affected tests and reviews. Never force unrelated work out of the branch. After an uncertain push inspect ancestry before retrying.
5. Reconcile by issue identity and head branch before creating a PR. Reuse the same PR through repairs. Collect issue-level evidence against the integrated candidate, including the planned reviews. Bind checks to current head, base or tested merge tree, intent, policy and check identity. New commits invalidate stale evidence.
6. Require current acceptance evidence, required CI, satisfied reviews and no unresolved blocks. Update against a changed main base and retest. Use repository protections or a merge queue that enforces current-base checks, plus an expected-head guard. If the provider cannot enforce the required conditions, hold for reconciliation. Record the actual merge SHA exactly once.

The service polls outstanding GitHub observations every 30 seconds and merge observations every 60 seconds. By default it only reads GitHub. With `--protected-merge`, it revalidates a freshly claimed merge against the recorded PR, head, base, required checks and branch protection before requesting `gh pr merge --merge --match-head-commit`. GitHub must enforce current-base checks. A command exit cannot establish success. Reconcile the merge commit, parents and base inclusion by polling without blindly resending.

Dot may resolve an exception, return work for repair or replan within scope. Record her rationale against the candidate. A policy exception cannot bypass repository protection, authorize new intent or turn failed mandatory checks into passes. Never route routine engineering questions to the owner. Track unrelated discoveries as proposals.

## Release state machine

The reducer tracks release state after merge. Separate executors must supply verified history, run QA and perform distribution. Each project has its own release ledger. The initial target is a tested build available to the intended TestFlight tester. Actual device installation is a separate observation. A future policy adds automated smoke tests after distribution. Backend deployment requires its own policy.

- **Accumulate.** Walk verified main history from the last distributed boundary in first-parent order. Count distinct merged factory issues once, regardless of task or commit count. Map PRs to their main inclusion commits. Account explicitly for unrelated commits and reverts. Stop on unexplained history changes.
- **Freeze.** On reaching N choose the Nth eligible inclusion commit. On idle or authenticated demand with fewer than N, choose the latest eligible commit. No empty batches. Proposed idle means no runnable or active work, pending integrations, outstanding plans or retry timers for a configured quiet interval. Explicitly blocked work alone need not delay a release. Recheck at expiry.
- **Deduplicate.** Claim one active batch per project transactionally. Coalesce simultaneous triggers for the same boundary. Store the ordered issue list, trigger reasons, build identifiers and immutable commit. Later merges belong to subsequent batches. Re-evaluate immediately after completion.
- **Build and verify.** Use a trusted Mac environment. Build from the frozen SHA, run unit, integration, regression and simulator QA, and bind reports to the candidate. Keep signing credentials local. Continue independent development during QA.
- **Distribute.** Upload once per verified build identity. Reconcile ambiguous uploads with App Store Connect before retrying. Track processing and tester eligibility. Only confirmed availability for the intended group advances the distributed boundary and emits `release.available`.
- **Recover.** On QA failure or rejection stop distribution and send Dot the evidence. Keep the frozen record and cursor. Retry an unchanged transient failure using the same release identity. A code change needs a new candidate and fresh QA, explicitly superseding the old candidate. Preserve outstanding membership without double counting. New product scope still needs agreement.

Example with N = 10. Issues 1–10 freeze at main commit M10. While QA runs, 11–13 merge. A duplicate callback for issue 10 changes nothing. Availability of M10 advances the cursor only through M10. If the queue then drains, idle can trigger a three-issue release. Never move the tested boundary to M13 because it is now the latest commit.

## On-demand integration promotion

Ordinary issues keep the existing main-based workflow. Integration promotion is a separate, explicit command on the trusted Mac. It does not enable merge writes on the scheduler service and does not deploy the backend.

Build the operator once and prove its disposable path before using any live command:

```sh
cargo build --locked -p dev-cli --bin factory-promotion
target/debug/factory-promotion simulate
```

The simulation creates temporary Git repositories and local state, then uses mocked GitHub, Mac QA and TestFlight providers. It reports the reviewed SHA pair, completed sync PR and merge SHA, integration-only commits, changed paths, affected CI checks, QA result, build identity, internal tester-access receipt and write-attempt counts. The run proves failed required checks block merge and upload, a changed integration head invalidates prior review and QA, and uncertain PR, merge, upload and group writes reconcile without duplicate attempts.

Create a private configuration file, a fresh state file for each promotion operation, and an artifact directory outside the checkout. Retain prior state records for reconciliation and audit; never reset an operation with a pending external write. If a newer main-to-integration sync is needed, update `sync_pr` and start a fresh state file while reusing the single current open promotion PR. Point `root` at the trusted BradOS checkout, `policy` at the trusted local factory policy, and the Xcode/App Store Connect settings at existing local files. For example:

```json
{
  "repository": "carterbs/brad-os",
  "root": "/Users/operator/workspaces/brad-os",
  "state": "/Users/operator/.local/share/brad-factory/promotion.json",
  "sync_pr": 123,
  "policy": "/Users/operator/.local/share/brad-factory/policy.json",
  "build": {
    "export_options": "/Users/operator/.local/share/brad-factory/ExportOptions.plist",
    "testflight": {
      "bundle_id": "com.bradcarter.brad-os",
      "version": "1.0.0",
      "initial_build_number": 1,
      "internal_group": "BradOS Internal",
      "key_id": "LOCAL_KEY_ID",
      "issuer_id": "LOCAL_ISSUER_ID",
      "private_key_path": "/Users/operator/.appstoreconnect/private_keys/AuthKey_LOCAL_KEY_ID.p8"
    }
  }
}
```

The private `ExportOptions.plist` must contain `destination = export`, `method = app-store-connect` and `testFlightInternalTestingOnly = true`. The delivery command validates the property list locally with macOS `plutil` before it advances release state. It rejects direct-upload destinations and exports that are eligible for external TestFlight or App Store distribution.

Run each step from the trusted Mac checkout. Review the `preview` JSON before opening the PR. It requires the recorded sync PR to be merged, its main head to equal current main, and its exact merge commit to remain in integration history. It fetches both refs, rejects empty or conflicting candidates, and prints the commits, net changed paths and checks affected by those paths.

```sh
factory=target/debug/factory-promotion
config="$HOME/.local/share/brad-factory/promotion.json"
"$factory" preview --config "$config"
"$factory" open-pr --config "$config"
"$factory" gates --config "$config"
"$factory" qa --config "$config"
"$factory" merge --config "$config" --execute-protected-merge
"$factory" deliver --config "$config" --execute-internal-testflight
```

The operator reuses the single `integration` to `main` PR. Its gates require the current source pair, complete successful check runs from the required GitHub Apps, a current approving review from someone other than the PR author, mergeability, strict classic branch protection, administrator enforcement and stale-review dismissal. Ruleset-only, incomplete or ambiguous provider evidence holds the operation. Mac QA runs the existing QA sweep in a detached worktree of the exact integration head. A source change clears that evidence and requires a fresh review and QA run. The merge request includes GitHub's expected-head guard; strict protection enforces current-base checks. The operator reads the actual merge commit, verifies its exact two parents, fetches main and confirms inclusion before recording the SHA.

`deliver` rechecks the recorded merge commit and its inclusion on main on every invocation. Each invocation advances one persisted release-ledger step; rerun it to build, reconcile processing and confirm tester access until the output reports `delivered: true`. It builds that exact SHA in a private Mac worktree, runs the QA sweep, archives and exports with local Xcode signing settings, and uploads through `xcrun altool`. The App Store Connect key stays in its existing local `.p8` file named `AuthKey_<key-id>.p8`; the uploader points `altool` at that key's directory without copying it. Immediately before each upload attempt, App Store Connect must resolve the exact configured bundle ID and a unique existing group with internal testing enabled and its public link disabled. Missing app or group evidence stops delivery before an upload write. Delivery proceeds only when the exact configured version and build are visible in that same group. An uncertain upload that is not yet visible remains held; the operator never resends it based on a single absent lookup. The workflow does not publish to the App Store, distribute externally or deploy Cloud Run.

State records a pending operation before each provider write and uses a local exclusive lock. If a PR, merge, upload or group-assignment response is uncertain, rerun the same command to reconcile provider state; it will not issue a second write while the first remains unresolved. Keep the state, Xcode export settings, QA artifacts and signing key outside the checkout with local-only permissions. Do not edit or delete a pending state record to retry a write. The required branch protection, GitHub write access, Mac simulator tools, signing key, app and existing internal group must already be available. The command stops when any evidence or permission is missing.

## Dot and the local service

The [local MCP server](../../factory/mcp/README.md) supports trusted stdio clients, cursor reads and resource subscriptions. Workers use [unattended instructions](../../factory/prompts/unattended.md). A terminal question explicitly addressed to Dot is stored separately from the public journal. A live approval wait keeps its claim and can only be answered through an authorized runtime client. A stopped blocked task can be resumed with foreman feedback. Reconcile current blockers on reconnect even if a notification was missed. The tunnel and remote wake-up path are pending.

Expose narrow, authenticated tools for summary, ready work, issue or run evidence, proposal submission, agreement capture, hold or resume, exception resolution and release requests. Separate read, worker-report and privileged foreman permissions. Require an actor, expected revision and idempotency key for writes. No general shell or SQL endpoint. Cloud workers receive only the required assignment data.

**Proposed path.** Run an authenticated HTTP MCP server on the Mac. A [Secure MCP Tunnel](https://developers.openai.com/api/docs/guides/secure-mcp-tunnels) supplies an outbound connection for discovery and subscription. Under [MCP Events](https://developers.openai.com/plugins/build/mcp-events), implement event listing, subscription and unsubscribe. Store filters, expiry, callback and protected signing secret. Verify callbacks, send signed outbound HTTPS webhooks, restrict destinations and reject redirects to private addresses. Verify account permissions and end-to-end delivery before enabling it. A local stdio server alone cannot establish that cloud subscription.

The event envelope carries a stable ID, project, sequence, type, entity revision, timestamp, concise summary and evidence reference. Deliver selected events from the committed outbox. Deduplicate on ID, retain pending records through outages, back off on transient failures and replay from the last contiguous acknowledged cursor. A webhook acknowledgement confirms transport only. Do not claim the owner read it.

| Event | Expected handling |
| --- | --- |
| Task progress, normal merge, release started | Record locally. Suppress routine interruptions. |
| Blocked task, unknown worker, release failure | Dot investigates and resolves within agreed intent. |
| Changed product scope | Dot requests an explicit owner decision. |
| Release available | Dot normally sends build number, highlights and TestFlight access details. Avoid duplicate announcements. |
| Idle or new proposal | Dot may consolidate for a later conversation. Never auto-create issues. |

If direct access fails, retain pending events. A local Luna session can be asked to query the Mac using a factory skill once MCP access is verified. That fallback alone cannot wake Dot. Do not introduce periodic model polling by default.
