# Worker-owned QA on BradOS

The live adapter applies the compiled Mac instructions to ordinary work. New Code tasks carry the Worker QA v1 rationale. Their commits must record tests, self-review, UI observations or a justified non-UI exclusion, and the exact Git tree. The observer reads the task commit directly. It rejects missing, duplicate or stale fields. These are worker reports. The host cannot infer visual correctness from a commit message. Private artifacts, existing task graphs, active turns and held work retain their original contracts.

The worker owns repairs and repeat verification. An Inspector is optional for an identified exceptional risk. Branch protection remains mandatory. The Integration node keeps its existing dependencies, durable claim and recovery behavior. On a current base the trusted service reconciles all PR history for the issue ref, uses the scoped PR grant at most once and lets the existing observer verify the exact PR and checks. A divergent base gets a read-profile validation turn for the existing clean refresh protocol. A conflict, uncertain write or closed PR needs reconciliation. Never recreate or discard an old candidate. Only the protected merge executor can request inclusion.

## Mac environment

Use [hosted simulator journeys](hosted-ui.md) from sandboxed workers for approved public Code candidates. The following direct commands are for an isolated Mac runner with native access.

Use a fresh isolated checkout per run, Node 22, Java 21 or newer, the cached Firestore 1.20.2 jar, XcodeGen and a trusted Xcode installation. Run the following on an isolated Mac QA runner. Select a dedicated disposable iPhone by UDID. Change the suffix on a fresh retry and retain evidence from earlier runs.

```sh
session=factory-72433-148
scripts/factory-worker-test npm run qa:start -- --id "$session" --device "$udid"
xcrun simctl io "$udid" screenshot "/tmp/brad-os-qa/sessions/$session/today.png"
scripts/factory-worker-test npm run qa:stop -- --id "$session" --shutdown-simulator
```

Factory session IDs select synthetic Firebase configuration, a new loopback emulator, development-only API with emulator App Check mode, OTel files and session DerivedData. Credentials and real development preflight are unnecessary. Refuse an existing real Firebase plist. Use a new session for each independent stack. During repairs reuse qa:build and qa:launch for the same session. Record the exact staged tree using git write-tree. Inspect the changed journey, adverse cases and adjacent screens. Retain screenshots privately.

A host success does not establish sandbox access. The private provider runs workspace-write with a network proxy. CoreSimulator requires Mach service access beyond ordinary loopback and filesystem permissions. Do not give arbitrary candidate code an unsandboxed shell, the executor identity or access to the host's other simulators. Activation requires a successful worker-level canary with independent device lifecycles and inaccessible host secrets. The current local path requires a simulator-capable runner. No broker has been provisioned.

## Batch release rehearsal

Use a trusted private operator checkout and verified backup. Fetch both refs from the authoritative remote immediately before freezing and verifying. Keep all files private. The operator runs `factory-scheduler freeze-qa DB POLICY > MANIFEST`. It verifies replay and main ancestry, records ordered first-parent integration history and binds the original agreed intents by merge SHA. Review unrelated commits and reverts explicitly. The command rejects empty membership. This is a manual freeze separate from the distribution ledger.

On an isolated QA runner check out the manifest integration SHA detached. Run the trusted binary `factory-batch-test MANIFEST NEW_LOG NEW_RECEIPT` with both outputs outside the checkout. It checks cleanliness before and after the full integration suite and records the candidate digest and log SHA-256. Use a separate clean checkout of that SHA for exploratory UI testing. Read every outcome and constraint, try each criterion and test interactions between features. Preserve failed runs.

Prepare a private evidence JSON object with the manifest digest in `candidate`, the entire receipt in `integration_tests`, an exploratory report reference in `exploratory_ui`, and `observations` keyed by issue ID then exact criterion text with observed results. List all defects under `failures`. Run `factory-scheduler verify-qa DB POLICY MANIFEST EVIDENCE LOG` on the trusted host. Missing evidence, failures, log mismatch or changed refs hold promotion. Recheck the remote, reviews and CI under the protected release process. The CLI validates supplied evidence and local refs. It does not approve, merge or distribute. Never substitute this check for an independently protected promotion gate.

Use `factory-scheduler metrics DB POLICY` on successive snapshots to measure merged issues, runs, queue seconds, blocked runs, current graph repairs and retries, active work and archived batch failures. Calculate throughput from deltas over elapsed time. Graph counters can reset when a plan changes.
