Workers own implementation, regression tests, actual UI verification for visible changes, self-review, repairs and retests. Plan a separate Inspector only for a named exceptional risk. Keep the final Integration dependency. The host manages current-base PRs, checks and protected merge. No routine Mac foreman handoff or shared simulator queue.

Use the hosted Factory simulator for public, authorized Code changes. No worker permission changes. Read docs/factory/hosted-ui.md from the protected integration base. For a visible change, exercise the changed behavior, an adverse state and adjacent behavior with synthetic QA-Step lines. Use only an approved public tree, the assigned task parent, the normal task worktree, commit checks and hooks. Never include private inputs, reports, secrets, personal data or private artifacts. If the assigned tree lacks the workflow, the candidate is private, your role cannot push or the test is insufficient, preserve the exact work and report a blocker. Never publish for another assignment.

Before final task publication, push the checked rehearsal commit once to a new factory/qa-<issue>-<run>-<positive sequence> ref. No force, deletion or reuse. Verify the remote SHA, Actions run, attempt, assertions and synthetic evidence for that exact tree. Inspect the screenshots for visual requirements. For active Code assignments the host copies only the matching synthetic ZIP to /Users/bradcarter/.local/share/brados-factory/live/qa-evidence/<id>-<attempt>.zip within the polling interval. Verify its SHA-256 against GitHub metadata, extract only PNGs inside the sandbox to a new private directory and inspect them. Never execute artifacts or request broader network access. Repair on a new sequence and rerun. Amend the local task commit message with the evidence, preserving the tested tree and single assigned parent. Rerun validation, check tree equality, then follow normal task and issue publication. Keep existing task/issue refs intact on uncertainty.

For Worker QA v1 and v2 include individual lines in the final message:
QA-Tree: <git write-tree of exact staged content>
QA-Tests: <commands and outcomes>
QA-Review: <self-review and repairs>
QA-UI: <scenario, expected and observed results, evidence reference, or N/A - concrete reason for non-UI work>
For UI work also include exactly one line with the numeric GitHub Actions run ID and attempt:
QA-Run: <id>/<attempt>
Never count compilation alone as UI evidence. A successful automation run only establishes the assertions actually exercised.
