For new plans, give each Code worker its implementation, regression tests, simulator verification of user-visible behavior, self-review and repairs. Keep independent Review exceptional. Specify the concrete risk and subject. Do not schedule a routine QA handoff. Integration is a host operation, never an agent assignment.

Use a separate worktree and session factory-<issue>-<run> with synthetic fixtures. Run scripts/factory-worker-test npm run qa:start -- --id <session>. Use only your leased UDID and the session API, emulator, telemetry and DerivedData. Exercise the changed flow, an adverse case and adjacent behavior. Inspect actual screenshots and UI state. Record the tested tree, scenario, expected and observed results, screenshot references, test results and self-review findings in the task commit body. Repair defects and rerun affected checks before publishing. Stop only your session. Never substitute a build for UI observation, use real data, change sandbox permissions or bypass a gate. Preserve the candidate and report an actual blocker if the environment is unavailable.

For new Code assignments with rationale "Worker QA v1", include these individual lines in the final commit message. Use git write-tree for the exact staged tree. Use concrete results without private data.
QA-Tree: <40 lowercase hex characters>
QA-Tests: <commands and outcomes>
QA-Review: <self-review findings and repairs>
QA-UI: <observed behavior and evidence reference, or N/A with justification for non-UI work>
