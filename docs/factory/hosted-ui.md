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

Record QA-Tree, QA-Tests, QA-Review, QA-UI and QA-Run as specified by the host. Amend only the local commit message through the normal hook. Compare both trees and parents again before publishing the task and fast-forwarding the issue. The host independently checks the provider run and artifact metadata for new Worker QA v2 plans. Missing transport results are retried as reads. Non-UI changes use QA-UI with a justified N/A - reason and omit QA-Run. The worker is responsible for correctly classifying visual impact.

The service does not execute candidate code. Hosted checks establish simulator behavior only. They cannot establish physical device or TestFlight acceptance and do not authorize batch promotion.

## Screenshot delivery

The private host requires a canonical, owner-only qa-evidence directory under its live root, read-only in Code profiles. Every 45 seconds at most one background reader checks the last 30 completed workflow pushes for active, current, non-quarantined Code runs. It accepts only the assigned numeric rehearsal prefix in this repository. It checks size (up to 32 MiB), SHA-256, workflow, head and attempt before persisting the synthetic ZIP once. The host never unpacks the archive. No worker-supplied URL is accepted. The cache has no authority to accept a run or alter scheduling. Preserve retained evidence during maintenance. GitHub retention does not delete local copies.

Use the artifact metadata to check the hash independently before opening the local copy. The sandbox may read this cache. Never send credentials or private material to these public jobs. Work with a fresh local directory and treat extracted PNGs as untrusted evidence.

```sh
archive="/Users/bradcarter/.local/share/brados-factory/live/qa-evidence/$id-$attempt.zip"
shasum -a 256 "$archive"
```

After comparing to the exact synthetic artifact's digest, extract only the PNGs with `unzip -j -n "$archive" '*.png' -d "$(mktemp -d)"`. Inspect them inside the worker sandbox. If the file is missing or the digest differs, hold visual verification. Never lift a hold merely because an archive exists.
