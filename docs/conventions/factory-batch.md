# Integration batches

Run on Sol's Mac in an isolated checkout with authorized GitHub access. This procedure never deploys. Verify origin, permissions and clean working trees first. Keep the integration branch merge-only by squash for PRs and prevent concurrent integration merges during final reconciliation and promotion.

## Freeze and select

Fetch origin. Read the last successful promotion's annotated tag and its recorded integration boundary. The boundary is the original integration SHA, even when the promoted commit includes batch reverts. Verify the tag, promoted SHA and main history before use. Use the initial boundary in factory-operations.md for the first run. Never infer it from the last successful PR alone.

Inspect the current origin/integration SHA and select the tenth eligible squash SHA as the frozen candidate. With fewer than ten, retain pending state and do not claim QA. Later records are supplied for dependency analysis only. Publish a uniquely named immutable snapshot using a create-only push with `--force-with-lease=refs/heads/factory/batch/<id>:`. Require porcelain `*` for that exact ref. An up-to-date result is not a claim. Resume only a verified existing snapshot for this boundary. Stop on conflicting claims. Record the SHA and boundary in the batch record.

Enumerate `git rev-list --first-parent --reverse <boundary>..<integration-tip>` after verifying ancestry. Verify each commit against its merged PR and linked issue using GitHub metadata. Count distinct squash PRs in that order. Account for every commit explicitly. Stop for unexplained commits, duplicate identities, missing dependency metadata or rewritten history. Earlier batch reverts are already inside the recorded boundary. Reconcile reverts after that boundary with their original PRs, excluding reverted work from eligibility. Never resurrect reverted work by replaying old squashes. Exclude documented reconciliation commits from the count. If the tenth SHA predates a previous eviction and does not descend from current main, never test or ship that obsolete tree. Reconstruct the ten verified squashes in order on current main, excluding previously evicted work. Freeze and test that reconstructed commit while retaining the original tenth SHA as the ledger boundary and request key. Stop on conflicts or unexplained differences.

Create JSON with full lowercase 40-character SHAs, positive numeric PR and issue IDs and explicit dependency issue IDs. Dependencies outside the records must be independently verified as already present at the boundary. Example shape

```json
{
  "boundary": "0000000000000000000000000000000000000001",
  "frozen": "0000000000000000000000000000000000000002",
  "records": [{
    "sha": "0000000000000000000000000000000000000002",
    "pr": 123,
    "issue": 122,
    "dependencies": []
  }],
  "failed": []
}
```

Run `cargo run --manifest-path tools/dev-cli/Cargo.toml --bin factory-batch -- INPUT.json`. The first ten records (or fewer) are selected. Only `ready: true` permits a QA request. The frozen SHA must be the tenth record, or the last available record while pending. Preserve the input and output with the batch record. For failures enter issue IDs and rerun. Evictions include transitive dependents across the entire supplied history, including records beyond the first ten. Survivors cover selected records only. The tool validates structure and ordering, not GitHub provenance.

## Request and run QA

Use a create-only remote branch `refs/heads/factory/qa-request/<frozen>` pointing to the frozen SHA. Push with an empty lease for that ref and require porcelain `*` for the exact ref. On `=` or rejection inspect the existing request and resume its recorded state. A request remains pending while the Mac is unavailable. Do not create an execution claim until the Mac is available. The Mac claims `refs/heads/factory/qa-execution/<frozen>` with the same create-only protocol. Only the successful claimant runs QA in a fresh isolated checkout at the verified frozen checkout. Record commands, environment, results and logs against the SHA. Duplicate notifications never start another execution. A crashed claimant requires operator reconciliation before any retry.

Run full validation and the agreed iOS simulator checks once for the frozen batch. After any required batch reverts, build and smoke-test the resulting candidate once in isolation. Record failures against issues with diagnostics. Unavailable required checks remain pending.

## Reconcile and promote

Hold integration merges. Fetch and inspect all commits since the snapshot. Recompute dependency closure through the latest integration tip, including newer dependents. Build the candidate from the frozen checkout above. Revert failed PR squashes and affected selected dependents in reverse dependency order together. Test that exact candidate. Separately fast-forward or merge the tested candidate into the latest integration tip, reverting affected later dependents there. Verify the resulting tree preserves unrelated newer work and excludes all evictions. Hold merges throughout this reconciliation. Promote only the tested candidate to main. Record the reverted SHAs and issues; requeue affected issues with diagnostics and clear review status only after verifying their current state. Keep unrelated newer PRs intact. If integration advanced during reconciliation, restart reconciliation against the new tip.

Failed or pending smoke prevents promotion. Record successful evidence against the tested candidate SHA. Verify main is an ancestor of the tested candidate and remote integration still equals the expected pre-reconciliation tip. Promote main, reconciled integration and a new annotated batch tag atomically with `git push --atomic`, using explicit expected-old leases for main and create-only tag. The tag must point to the tested candidate and record the original processed integration boundary, frozen SHA, candidate SHA, evictions, and evidence location. Verify remote refs after pushing. The next batch starts after the recorded processed integration boundary; record any later revert commits and reconcile them before selection. Never force a divergent main or deploy. Release the merge hold after verification.

## Verification

`cargo test --manifest-path tools/dev-cli/Cargo.toml --bin factory-batch` exercises 9, 10 and 11 records, dependency eviction and invalid input. A disposable local bare Git remote replays ten distinct commits, checks pending at nine, creates one request at ten, tests duplicate notification, pending execution, a single execution claim and a failed-smoke promotion guard. Real Mac execution and remote branch protection require separate operational verification.

## Promotion commands

Use Bash on the Mac. Set `candidate`, `expected_main`, `expected_integration`, `tag` and `tag_object` from the verified batch record. The annotated tag object must point at the candidate and contain the boundary and evidence. Set `smoke_passed_sha` only after successful smoke evidence for that exact commit. Validate identifiers before invoking Git.

```bash
set -euo pipefail
for sha in "$candidate" "$expected_main" "$expected_integration" "$tag_object"; do
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || exit 1
done
[[ "$tag" =~ ^factory-batch-[A-Za-z0-9._-]+$ ]] || exit 1
[[ "${smoke_passed_sha:-}" == "$candidate" ]] || exit 1
git fetch origin
[[ "$(git rev-parse origin/main)" == "$expected_main" ]] || exit 1
[[ "$(git rev-parse origin/integration)" == "$expected_integration" ]] || exit 1
git merge-base --is-ancestor "$expected_main" "$candidate"
[[ "$reconciled_integration" =~ ^[0-9a-f]{40}$ ]] || exit 1
git merge-base --is-ancestor "$expected_integration" "$reconciled_integration"
git merge-base --is-ancestor "$candidate" "$reconciled_integration"
[[ "$(git cat-file -t "$tag_object")" == tag ]] || exit 1
[[ "$(git rev-parse "$tag_object^{commit}")" == "$candidate" ]] || exit 1
git push --atomic --porcelain \
  "--force-with-lease=refs/heads/main:$expected_main" \
  "--force-with-lease=refs/heads/integration:$expected_integration" \
  "--force-with-lease=refs/tags/$tag:" origin \
  "$candidate:refs/heads/main" "$reconciled_integration:refs/heads/integration" \
  "$tag_object:refs/tags/$tag"
git ls-remote origin refs/heads/main refs/heads/integration "refs/tags/$tag"
```

Keep the merge hold throughout. If integration already equals the candidate Git may omit its update, so the hold is essential. A rejected atomic push requires fresh reconciliation. Verify the three returned object IDs against the recorded values.
