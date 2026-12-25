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

## Automatic internal TestFlight delivery

Issue PRs merge into `integration`. The trusted Mac runs `factory-release --auto` on a timer. It reads the verified factory snapshot without taking worker claims or changing the queue. It counts distinct factory issue merges on the first-parent path from the last confirmed internal delivery to the current integration tip. Maintenance merges can be included in that tip but do not count toward the threshold.

The default deployment uses ten merged issues or at least one new merge and five continuous idle minutes. The factory policy supplies `release_count` and `idle` in seconds. Both triggers wait at least six hours after the previous confirmed delivery to this audience. The next eligible check includes all qualifying merges at the latest green integration tip. No new issues means no new tag.

The timer checks every open task. Waiting counts as idle only when its outstanding dependencies lead to a confirmed blocker. A runnable sibling, unresolved ownership, a pending source check or an unknown or cyclic dependency keeps the timer waiting. The timer measures quiet time from the latest committed scheduler transition, even when the historical batch ledger has an older idle timestamp or none for a dependency wait. No further worker tick is needed. The timer never rewrites the journal.

The host saves the confirmed tag and cooldown start together in `automatic.json`. Wall time and monotonic uptime must both advance six hours. The first automatic check of a legacy boundary without a timestamp starts a full wait. A clock reading earlier than its stored starting value also restarts the wait, so a reboot can delay a release. A process restart preserves the interval. During the wait the timer reports `cooldown` and `remaining_seconds`. A read-only plan never starts the clock.

Before publishing a local proposal, including after a restart, the host rechecks the interval, exact CI, integration ref, merge receipts and trigger eligibility. An already published exact tag continues through normal receipt recovery. An uncertain upload cannot authorize a resend or a different tag. The interval applies to automatic releases only.

The service checks the exact integration SHA against the configured GitHub checks and app IDs. Pending or failed checks stop publication. The host creates an annotated `factory/internal/<full-commit>` tag and records its object ID, commit, tree and destination in private state before pushing. The push cannot overwrite another tag. The timer only resumes an object it recorded. It never selects a tag by name pattern or adopts an existing tag. If the branch advances after publication, the service finishes that exact tag first.

Both scheduled and operator deliveries use the same archive, signature verification and Apple receipt logic. The app includes its Watch companion. The service rechecks the tag and required CI before upload and group assignment. The boundary advances only after Apple confirms the intended internal group and tester. A marketing version change retains that boundary for the same audience. Finish a pending tag on its original version. A receipt records acceptance QA as `not_run`. Physical installation is a separate observation. No promotion PR, review request, main merge, backend deployment or public App Store submission occurs.

### Operator commands

- `factory-release --check` validates local settings without contacting providers.
- `factory-release --preflight` checks the internal destination and tester with read-only Apple requests.
- `factory-release --plan` reads the scheduling decision, integration history and any required CI evidence. It cannot publish, sign or send a build.
- `factory-release --auto` runs one scheduled decision and can deliver the exact factory-created tag.
- `factory-release --status TAG` reads one private receipt.
- `factory-release TAG` explicitly authorizes a manual delivery on the trusted host. Review the tagged source first. Build scripts run on this Mac. A tag push by itself never requests delivery.

Keep the private directory, distribution lock, `automatic.json` and per-tag receipts across upgrades. An interrupted push must resolve to the recorded object. A changed destination, moved tag, divergent baseline or uncertain upload requires investigation. Do not delete state or resend an ambiguous upload. Retire the old promotion timer before enabling the tag timer. Retain historical batch evidence separately.

### Host setup

Build `cargo build --locked -p dev-cli --release --bin factory-release`. Install under `bin/` and keep `private/tag-release.json` under the same root. Use operator-only directories and executables (0700), files (0600) and a dedicated repository checkout. Keep state, export options, Firebase settings, credentials and Mac login access outside all repositories and workers. The host needs Git push access for tags, authenticated GitHub CLI, Xcode and XcodeGen.

The following example uses placeholders. Supply every required check and its actual GitHub App ID. To activate scheduling, set `automatic.previous_tag` to a confirmed local delivery to the same audience. Omit `automatic` for manual-only installations.

```json
{
  "repository": "example/project",
  "checks": [{"name": "Example check", "app_id": 1}],
  "root": "/opt/example/checkout",
  "directory": "/opt/example/private/receipts",
  "automatic": {
    "database": "/opt/example/private/factory.db",
    "policy": "/opt/example/private/policy.json",
    "previous_tag": "previous-internal-build"
  },
  "build": {
    "export_options": "/opt/example/private/ExportOptions.plist",
    "testflight": {
      "bundle_id": "org.example.app",
      "version": "1.0.0",
      "initial_build_number": 1,
      "app_id": "APP-ID",
      "group_id": "GROUP-ID",
      "tester_id": "TESTER-ID",
      "internal_group": "Example internal",
      "key_id": "SEND000001",
      "issuer_id": "EXAMPLE-ISSUER",
      "host_keys": "/opt/example/private/keys.json"
    }
  }
}
```

### Headless signing

Set `host_keys` to a private file in the installation's `private/` directory. Use separate signing and TestFlight references for the same Apple issuer. Pin numeric Secret Manager versions containing sealed payloads. The upload ID must match `key_id`. An installation using interactive Xcode provisioning can instead specify `private_key_path` for the TestFlight key. Mixed settings fail closed.

```json
{
  "project": "example-project",
  "gcloud": "/opt/example/bin/gcloud",
  "keychain_service": "example.service",
  "keychain_account": "example",
  "context": "example/v1",
  "signing": {"id": "SIGN000001", "secret": "example-export", "version": 1},
  "testflight": {"id": "SEND000001", "secret": "example-upload", "version": 1}
}
```

For a new installation compile `swiftc -O tools/release-seal/HostSeal.swift tools/release-seal/main.swift -o bin/release-seal` on the Mac. The helper binds the sealed bytes to the configured context, role and key ID. Provisioning uses `seal ROLE KEY_ID` with the PEM on stdin, sealed output on stdout and `RELEASE_KEYCHAIN_SERVICE`, `RELEASE_KEYCHAIN_ACCOUNT` and `RELEASE_KEY_CONTEXT` set from the private settings. Keep those values and the original Keychain item stable. A replacement executable may need fresh Keychain authorization. Preserve an already authorized helper across upgrades.

The archive uses locally provisioned development profiles. Only export acquires the signing key. Apple requests and upload acquire the TestFlight key. The helper writes each temporary key to an owner-only directory for the consuming command. A hard crash can leave a temporary directory behind. Confirm delivery has stopped before removing it. Restrict the Mac login and Secret Manager access to trusted operators.

Run `cargo test --locked -p dev-cli --lib factory::promotion::` for disposable Git and provider checks. On macOS run `swiftc tools/release-seal/HostSeal.swift tools/release-seal/tests/main.swift -o target/seal-test && target/seal-test` to exercise the helper with an in-memory Keychain.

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
