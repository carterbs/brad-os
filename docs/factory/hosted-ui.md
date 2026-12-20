# Worker simulator journeys

An approved public Code worker can exercise its exact tree on a single-use GitHub-hosted Mac. Each rehearsal gets its own VM, simulator, DerivedData, API, telemetry and synthetic Firestore. The existing code grant publishes a branch and reads Actions. No host shell, provider change, new signing identity, shared caches or live credentials are involved. The runner checks the emulator checksum and trusts only the repository's reviewed SwiftLint plugin fingerprint on that temporary VM.

**Public repository.** Every pushed commit, message, log and synthetic screenshot must be suitable for public release. Never use private artifacts, dump the agreement, publish unrelated files or upload real data. A private, stale, held or unapproved candidate stays in place. Do not copy an old candidate to a different base to get a green run. An authorized refresh requires retesting. Existing blocked runs and legacy evidence keep their original bindings.

## Worker procedure

Use the assigned task worktree with normal hooks and the required BRAD_FACTORY_BRANCH value. Check allowed paths, parent and tests before sending anything. The checked rehearsal commit has the same single parent and tree as the intended final commit. Include one line per step in its message, for example

```
QA-Step: expect Today
QA-Step: tap Meals
QA-Step: expect Plan your meals
QA-Step: tap Profile
QA-Step: tap Today
QA-Step: expect Today
```

Use 1–40 steps including a visible expectation. Use exact case-sensitive accessibility labels or identifiers with expect, tap and hold. Swipe with swipeUp, swipeDown, swipeLeft or swipeRight. Cover the actual issue with observable assertions. For a flow that needs additional fixtures or interactions, add appropriate test support within scope or report the uncovered requirement. A stock journey alone cannot certify an unrelated change.

Choose an unused sequence starting at 1. Substitute the numeric assignment and run. Check that the ref is absent. Publish only the rehearsal ref using normal checks. Retain each ref and never force a push. Reconcile a timeout before retrying.

```sh
ref="factory/qa-$issue-$run-$sequence"
git ls-remote --heads origin "refs/heads/$ref"
git push origin "HEAD:refs/heads/$ref"
git ls-remote --heads origin "refs/heads/$ref"
gh run list --repo carterbs/brad-os --branch "$ref" --commit "$(git rev-parse HEAD)" --json databaseId,headSha,attempt,status,conclusion,url,workflowName
gh run view "$id" --repo carterbs/brad-os --json attempt,headSha,status,conclusion,jobs
gh api "repos/carterbs/brad-os/actions/runs/$id/artifacts"
```

Require a successful Factory simulator push for this ref, SHA and attempt. Review the exact steps and observations. Inspect synthetic screenshots in the matching synthetic-ui-SHA-attempt artifact before making visual claims. Artifact retention is one day. Use a new rehearsal after changes. Hold on missing evidence or an unavailable required operation. Keep screenshots out of source control.

Record QA-Tree, QA-Tests, QA-Review, QA-UI and QA-Run as specified by the host. Amend only the local commit message through the normal hook. Compare both trees and parents again before publishing the task and fast-forwarding the issue. The host independently checks the provider run and artifact metadata for new Worker QA v2 plans. Missing transport results are retried as reads. Non-UI changes use QA-UI with a justified N/A - reason and omit QA-Run. This is worker-reported scope, not a machine determination of visual impact.

The service does not execute candidate code. Hosted checks establish simulator behavior only. They cannot establish physical device or TestFlight acceptance and do not authorize batch promotion.
