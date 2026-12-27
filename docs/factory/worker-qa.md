# Worker-owned QA on BradOS

The live adapter applies the compiled Mac instructions to ordinary work. New Code tasks carry the Worker QA v1 rationale. Their commits must record tests, self-review, UI observations or a justified non-UI exclusion, and the exact Git tree. The observer reads the task commit directly. It rejects missing, duplicate or stale fields. These are worker reports. The host cannot infer visual correctness from a commit message. Private artifacts, existing task graphs, active turns and held work retain their original contracts.

The worker decides what to test and whether the evidence supports the change. Explain the risks, tests, exclusions and limits against each criterion. Preserve explicitly assigned checks, repository requirements, independent reviews, CI and the release process. A lease makes simulator testing available. Incidental words in the task description do not require a guest. For example, a Codex App Server protocol change can be tested with a loopback provider.

The worker owns repairs and repeat verification. An Inspector is optional for an identified exceptional risk. Branch protection remains mandatory. The Integration node keeps its existing dependencies, durable claim and recovery behavior. On a current base the trusted service reconciles all PR history for the issue ref, uses the scoped PR grant at most once and lets the existing observer verify the exact PR and checks. A divergent base gets a read-profile validation turn for the existing clean refresh protocol. A conflict, uncertain write or closed PR needs reconciliation. Never recreate or discard an old candidate. Only the protected merge executor can request inclusion.

## Five workers and two local Macs

When a restart drops a conflict worker’s simulator connection, the host must confirm the stopped turn has lost its lease and no task ref exists. It may then grant one fresh attempt on the same confirmed issue and integration tips. This can add at most one run to the usual three attempts. No old credentials or QA results transfer.

If integration advances before a conflict proposal is published, the implementor can append a single line of observations to the stop reason. Only the next attempt for that same task, revision, issue tip and prior publication receives those observations. They have no authority over the assignment and cannot satisfy a check.

The foreman can include an optional `verification_method` of up to 2048 bytes in a conflict proposal. The host binds it to the resolution and carries it across integration advances for the same issue, task and tip. The implementor must still supply fresh evidence for every required scenario on the combined tree.

The private executor supports five concurrent assignments. Only a native QA request occupies one of two exclusive slots. Other work proceeds while both slots are busy. A request waits up to 20 minutes for a clean slot. There is no global simulator claim for new plans. Existing claims and blocked candidates retain their original rules.

The implementor owns routine testing, UI verification and repair. An explicitly assigned native Check can use the same disposable guest with read-only GitHub access and a fresh lease. It runs on the clean assigned tree, reports independent observations and cannot publish. Planning, artifact, assessment and refresh assignments receive no guest lease.

For a Code assignment with local_vm, stage your changes and run the following from the worktree. Supply a standalone Swift XCTestCase outside the staged tree. Use XCUIApplication(bundleIdentifier: "com.bradcarter.brad-os"), activate the installed app and check an actual interaction. Capture named XCTAttachment screenshots with lifetime .keepAlways. Follow the launch environment in the assignment when relaunching.

```sh
/Users/bradcarter/.local/share/brados-factory/live/bin/factory-vm Journey.swift proof-1
cat proof-1/source.txt
git write-tree
```

The first line is the staged tree. The remaining lines identify the journey and compressed archive by SHA-256. By default, only ios/BradOS, packages/functions, scripts/otel-collector, package.json, package-lock.json and tsconfig.json are archived. Inspect journey.log and screen-*.png. Keep evidence private and untracked. Report anything outside this scope separately. Use a fresh directory after every repair.

When SwiftPM tests are assigned, append `--brados-core` after the evidence directory. This adds the staged .nvmrc, scripts/check-node-version.js and scripts/factory-worker-test to the archive. The disposable guest runs BradOSCore tests with the wrapper before the UI journey. Check core.log for passing tests. A guest without the extension fails this request. When checking workout completion, require the synthetic original ID, completed server state and exactly one successful PUT with no duplicates. The guest appends development API completion counts per workout ID to journey.log as [total, successful]. Missing or incomplete counts cannot establish exactly-once delivery.

Use the leased guest for native app compilation and hosted tests. For a build without an interaction scenario, run `factory-vm --build-for-testing NEW_EVIDENCE_DIR` from the staged checkout. To build and run the BradOSTests suite, use `factory-vm --brados-tests NEW_EVIDENCE_DIR`. Both use the same staged archive and preloaded kit as the journey command. Read `native.log` and require the first line of `native-source.txt` to match `git write-tree`. Only a successful operation with an unchanged index writes that receipt. Complete any approved UI checks through the assigned journey. Never run Xcode on the worker host, download dependencies or copy its caches.

Run standalone checks before final UI verification. Starting either standalone
check invalidates the previous journey selection. The broker returns the native
result to the worker and leaves the journey receipt pending, including on success.

For assignments enrolled in post-merge QA, the release-candidate guest compiles the app and runs the hosted tests specified by its reviewed recipe. An explicit native development requirement stays on the ordinary leased route under the existing migration policy. If a required lease or pinned dependency is unavailable, keep the staged tree, checkpoint and earlier evidence. Report the missing capability or the exact `native.log` diagnostic through the existing recovery flow.

A correlated rejection on the first reads of a freshly bound VM turn can race transcript creation. The executor retries only the read once on the same connection within the startup window. An unresolved read follows the normal ownership and revocation rules. Explicit recovery of a blocked recheck on the same confirmed issue head and revision requires another fresh turn and new evidence.

The service gives each eligible Code turn a random loopback bearer lease via the shell environment. Never log or forward it. The listener starts processing after the durable thread and turn binding. It serves only that lease, accepts one request at a time and expires after two hours or earlier on cancellation, quarantine, pause, lost ownership or restart of the process that owns the listener. The host fixes all paths and commands. Only a read-only offline kit and the individual job enter each fresh Tart clone. Each guest has a disconnected network adapter, its own loopback API, emulator, telemetry, build directories and iPhone. Guest results are untrusted worker observations. They cannot authorize promotion. The executor logs slot, queue time, digests, reported pass, attachment count and elapsed time.

The MacSlots model covers five claimants, cancellation, restart and dirty disks. DirtyMac must fail when cleanup is bypassed. Never reassign a guest or share a guest between unrelated builds. A leftover clone fences its slot. Confirm no live owner and stop that exact guest before deleting a stale clone. Never remove a lock to recover capacity.

### VM time and expiry

Each bound broker meters up to 7,200 seconds of slot occupation. Admission
requires 1,800 seconds of unused VM time. Charges start at exclusive claim
and include setup, failed jobs, interactive idle time and teardown. Coding
between requests and waiting in the host queue consume no VM time. The
broker keeps this meter through executor recovery. It never transfers to a
different owner.

The original two-hour authorization still runs from assignment. The final
120 seconds remain reserved for checkpointing. A late request may start with
less than 30 minutes on the wall clock, and will be cut off at checkpoint
even if it has unused VM time. Cancellation and lost ownership take priority.
No request extends the deadline or authorizes a replacement lease.

### Interactive simulator diagnostics

The local MCP entry point is `factory-vm --mcp`. A private stdio process
serves each client. The broker shares the two exclusive guest slots across
clients and refuses a second controller on the same simulator. Use a verified
worker checkout and a private lease. The shared seed is not the worker tree.
Fresh VM-backed Code turns require the registered simulator MCP at startup.
Use it for interactive iPhone QA. Reserve scripted journeys for final evidence. Never put a lease in a tool argument or
persistent MCP configuration.

Call `simulator_start`, then poll `simulator_inspect` for the first image.
An assigned worker inspection can wait up to 20 seconds for startup. Queueing,
booting and compiling can take several minutes. While `simulator_status` says
`starting`, keep that session and inspect again even if the initial screen is
unavailable. Honor broker stop messages immediately. A missing frame provides
no evidence. Keep the guest for visual exploration and reset scenarios on the
same build before running separate final verification.
Check `simulator_status` for termination. Every frame includes the PNG and
its accessibility map. The header gives the frame number and PNG size. Each
subsequent JSON line gives a control ID, role, state, label and a rectangle
in pixels measured from the top left. Use `simulator_tap_id` with the current
frame and the returned ID as `label`. The helper checks the control again
before tapping. Use `simulator_tap`, `simulator_type` or `simulator_swipe`
for unique controls or scrolling. Explicit `simulator_tap_at` and
`simulator_type_focused` require the latest frame number. Inspect the
result after each input. Use `simulator_stop` when finished.

The lab also exposes a CLI for testing the transport directly.
With matching qualified client, broker and guest binaries, stage the app and
start `factory-vm --explore frames` in the repository root. Use a new private,
untracked directory name. Leave that process running. From another terminal
in the same assigned turn and checkout, run one command at a time.

```sh
factory-vm --control frames '{"operation":"inspect"}'
factory-vm --control frames '{"operation":"tap_at","frame":0,"x":0.875,"y":0.923}'
factory-vm --control frames '{"operation":"swipe","direction":"up"}'
factory-vm --control frames '{"operation":"type","label":"Reps","text":"10"}'
factory-vm --control frames '{"operation":"stop"}'
```

Choose each action from the current screen. For a visual tap use the latest
frame number and divide the point's pixel coordinates by the image width and
height. Measure from the upper left. Both fractions must be strictly between
zero and one. For example, after tapping a field in frame 3 and seeing the
keyboard in frame 4, use `{"operation":"type_focused","frame":4,"text":"10"}`.
Stale frame numbers are rejected. The underlying XCTest runner controls the
foreground BradOS simulator app. This interface does not attach the host
Computer Use tool to a desktop.

Use `{"operation":"tap","element":"button","label":"Profile"}` for an
accessibility-based tap when a reliable identifier is available. Inspect can report unavailable
during startup. Check the long-running process before trying again. Read
`frame-N.png` and `frame-N.txt` together. A failed selector is reported in the
text. Tap supports a unique visible button, static_text, text_field or cell.
Use only synthetic text. Swipes support up, down, left and right. The worker
cannot select a host window, device, shell command or network destination.

One session occupies one exclusive guest. Its app state persists for up to
four minutes of XCTest interaction within the twenty-minute guest operation
limit. Stop promptly to release capacity. Wait for the original process to
exit. Use `simulator_reset` to erase the assigned simulator, restart synthetic services and obtain a fresh frame on the same build. Old frame IDs expire. Restart with a new directory to change builds.
The broker checks the turn, lease, session, tree and sequence before acting.
Exploration invalidates prior proof and cannot issue a receipt. Run the final
repeatable journey in a fresh guest on the exact staged tree, including all
required screenshots, Core and hosted tests.

## Surviving executor restarts

With the [independent broker](../../tools/dev-cli/factory-service.md#independent-vm-broker)
enabled, the executor can restart without stopping an in-flight guest or replacing
the worker's connection. During restart recovery the broker holds admission and
result delivery for up to two minutes. Only the same confirmed run, thread and turn
can resume. Cancellation, pause, quarantine, changed ownership or expiration revokes
the lease. Recovery never extends the original two-hour deadline.

For each enrolled run the broker retains the latest passing journey, raw guest reply,
archive digest and tree under the private pool. Starting a new attempt invalidates
the previous selection. The host checks the requested phone, Watch and hosted test
summaries for positive counts, matching destinations and zero failures or skips.
It decodes the screenshots, checks that an initial launch image alone cannot pass,
and compares the received archive against an independent export of the candidate's
Git tree. The worker's evidence directory cannot supply this proof. When UI testing does not apply, the Code worker records a reason after `QA-UI: N/A`. Ordinary punctuation before the explanation is accepted. A bare exclusion, conflicting entries, failed request or unverified claim of a guest pass cannot supply that evidence.

A worker may reuse a verified submission for the identical tree, assigned source, task, revision and dependency results. The host checks the original run and session against the original transcript and independently exported archive. The newest attempt takes precedence even if its result is pending or invalid. Dedicated native checks and explicit rechecks still require fresh evidence.

These checks establish what the guest reported for the supplied inputs. They do
not interpret the pixels, prove that the assertions cover the requirement, or
authorize a release. Workers must still inspect the screenshots and self-review.
Keep all credentials and evidence private.

## Separate operator runner

Use a fresh isolated checkout per run, Node 22, Java 21 or newer, the cached Firestore 1.20.2 jar, XcodeGen and a trusted Xcode installation. Run the following on an isolated Mac QA runner. Select a dedicated disposable iPhone by UDID. Change the suffix on a fresh retry and retain evidence from earlier runs.

```sh
session=factory-72433-148
scripts/factory-worker-test npm run qa:start -- --id "$session" --device "$udid"
xcrun simctl io "$udid" screenshot "/tmp/brad-os-qa/sessions/$session/today.png"
scripts/factory-worker-test npm run qa:stop -- --id "$session" --shutdown-simulator
```

Factory session IDs select synthetic Firebase configuration, a new loopback emulator, development-only API with emulator App Check mode, OTel files and session DerivedData. Credentials and real development preflight are unnecessary. Refuse an existing real Firebase plist. Use a new session for each independent stack. During repairs reuse qa:build and qa:launch for the same session. Record the exact staged tree using git write-tree. Inspect the changed journey, adverse cases and adjacent screens. Retain screenshots privately.

A host success does not establish sandbox access. The private provider runs workspace-write with a network proxy. CoreSimulator requires Mach service access beyond ordinary loopback and filesystem permissions. Do not give arbitrary candidate code an unsandboxed shell, the executor identity or access to the host's other simulators. Activation requires a successful worker-level canary with independent device lifecycles and inaccessible host secrets. The local VM command keeps CoreSimulator inside a disposable guest. Operator runner evidence alone cannot qualify that path.

## Release verification

The [trusted tag service](delivery.md#automatic-internal-testflight-delivery) handles delivery separately from worker QA. Use the read-only plan and synthetic tests for rehearsal. Archived batch manifests remain historical evidence.

Use `factory-scheduler metrics DB POLICY` on successive snapshots to measure merged issues, runs, queue seconds, blocked runs, current graph repairs and retries, active work and archived batch failures. Calculate throughput from deltas over elapsed time. Graph counters can reset when a plan changes.

## Recovering unpublished Code work

A trusted operator may authorize a finite batch of retained private candidates in
`private/recovery-batch.json` under the live host root. Keep this file private.
Set `until` to the UTC epoch second when admission stops, `limit` to the maximum
number of merged issues and `items` to an ordered array of at most 32 records.
Each record binds the numeric `issue`, stopped `run`, scheduler `head`, retained
commit `candidate` and private worktree `path`. Verify scope, task authorization,
candidate identity and the simulator scenarios before inclusion. Omit scope
changes, uncertain publications and work requiring a separate owner decision.

The service selects one eligible issue at a time. It requires a confirmed blocked
Code generation with a matching Mac QA question, no hold, a single independent
Code task, no PR, positive absence of remote task and issue refs and a protected
integration descendant. A versioned RecoverTask command records the chosen base.
The worker gets a fresh VM session and repeats QA on that base. Check and Publish
both require the new task and issue tips to agree, the recorded parent to remain
in integration history, and Worker QA v1 evidence for the published tree.
A failed successor needs new authorization. Expiry does not terminate live work.
The backlog health entry reports unheld blocked or checking Code with no live,
ready or delayed work. It cannot release a claim or override a hold.

Every VM-backed turn starts a new thread, including CI repairs. A resumed
thread could inherit the previous turn's closed broker endpoint. Retry
authorization for a stopped CI repair can be attached to the original batch
item as `repair` with the exact stopped `run`, retained worktree `path` and
staged Git `tree`. The host checks the original publication lineage, first
repair, failed check, stopped binding, VM connection refusal, unchanged open
PR and positive absence of the failed task ref. The next run must publish
under its own identity and provide new QA. A new failure cannot reuse the
same authorization.

### Reviewed historical publications

A stopped first Code run may have published on a newer protected parent
before the host could observe its Check. Keep the pending effect. For a
clean, independently tested projection, the trusted host may install
`private/verified-publications/<run>.json` and its sibling `<run>.log`
outside worker access. Record the numeric issue, run, predecessor
(`after_issue`), expiry (`until`, Unix seconds), original head, actual parent,
candidate, predecessor base_tree, projected tested_tree and SHA-256 log_digest.
Use full Git object IDs. Retain both files through delivery.

Check and Publish require the recorded predecessor merge at the protected
tip, matching trees and evidence, both published refs and protected ancestry.
A clean refresh checks the resulting tree against the record again. An expired
admission, conflicting edit or changed tip needs fresh review. The record
does not authorize clearing holds or bypassing protected CI.

### Automatic recovery of stopped Mac QA work

The live host can enable discovery with the private file
`private/automatic-recovery`. This mode supersedes the batch file. It needs
the normal live merge and VM settings. Removing the file stops new admissions.
Do not interrupt a refresh in flight. No issue list or worker-supplied command
is needed. The executor selects from existing approved tasks only, behind
ordinary runnable work and durable mailbox commands.

A confirmed stopped Mac QA handoff can supply an object ID and a strictly
formatted private worktree locator. These are untrusted hints for the isolated
worker. The executor never opens that path. It verifies remote ownership,
checks for existing PRs on published issues and leaves ambiguous writes alone.
A missing Integration QA result can reopen its sole satisfied Code dependency
through the normal repair budget. Published heads behind integration first
receive a read-only refresh using the existing validated two-parent protocol.
Only then does the worker get a fresh guest. A failed refresh cannot count as QA.

The run lineage normally permits one automatic admission per Code task per
revision. A lost VM on a private first publication can retry once from the
original MAC_QA locator after verifying absent task and issue refs. A silent
read-only preflight may retry once after a later sibling Code submission is
satisfied, only when fresh validation remains necessary. Neither exception
changes the approval or CI repair budget. A blocked
successor does not consume the next issue's turn. A scope change, safety stop,
unknown publication, unresolved conflict or missing evidence remains blocked.
Inspect the qa-refill inbox records, service questions and reconciliation
receipts before any exceptional recovery. Keep holds and release gates intact.

Run `factory-scheduler backlog DB POLICY.json` for local task categories,
retry counts and recommended follow-up. Worker text stays private. These
diagnostic hints do not verify remote ownership or authorize a retry.

Independent recoveries share the five worker slots with ordinary assignments.
The existing runner, model, issue, resource and ownership checks still apply.
A stopped preflight consumes no slot. Each active worker can request a guest
when needed. The host serializes use of each disposable clone under its own
lock. Two simultaneous guest journeys do not prevent another worker starting.

### Guest Keychain regression

Before promoting a guest image, Xcode update or simulator signing change, run the
sandbox canary with a disposable checkout whose index is the candidate app tree.
Place the matching factory-vm client at its root and install the candidate guest
binary in the isolated test kit. Set VM_LAB to the lab containing the pinned
codex-aarch64-apple-darwin, VM_PROFILE to the sandbox profile directory, VM_ROOT
to the test VM pool and VM_WORK to the disposable checkout without prior proof.

```sh
cp -n tools/dev-cli/tests/fixtures/KeychainJourney.swift "$VM_WORK/Journey.swift"
cmp tools/dev-cli/tests/fixtures/KeychainJourney.swift "$VM_WORK/Journey.swift" &&
VM_QUALIFY=1 cargo test --locked -p dev-cli --lib factory::vm::tests::sandbox_canary -- --ignored --nocapture
```

Require a passing testSyntheticConnectionSurvivesRelaunch in proof/journey.log
and inspect the connection-after-relaunch attachment. The fixture uses synthetic
values in the offline simulator. The first connected screen exercises a write.
The second requires recovery after process death. Keep this qualification
separate from issue QA. A missing UI control invalidates the probe.

The trusted operator test records a pool receipt after the exact fixture passes.
The service checks it at admission and before and after a broker request. An
image, kit, Tart, host broker or fixture change requires requalification.
Large immutable files are identified by filesystem identity, size and
modification time. This detects operational drift and assumes trusted host
storage. It does not authenticate a hostile replacement. Keep VM_ROOT private
and run qualification from a trusted checkout with the approved client.

### Synthetic journey fixtures and timings

Run `factory-vm --preflight Journey.swift` before admission. The optional
single-line fixture declaration goes below any required hosted marker.
See the [workout](../../tools/dev-cli/tests/fixtures/WorkoutJourney.swift)
and [health](../../tools/dev-cli/tests/fixtures/HealthJourney.swift) examples.
The guest seeds its disposable emulator and checks the app API before the
app build. The workout uses explicit document IDs in working order. Three
working sets at 100 lb produce two additional warmups. The recovery example
uses 2026-02-09 and checks score, HRV and resting heart rate. Choose a
custom journey for other dates or intentionally empty scenarios.

The phone target includes [FactoryQA](../../tools/dev-cli/src/factory/vm/JourneySupport.swift).
Use control for a unique hittable element, navigate for a screen that might
already be restored, replace for plain text fields and relaunch for the guest
environment. For local SDK typechecking pass JourneySupport.swift alongside
Journey.swift. Watch journeys use the existing Watch marker and require the
exact connected pair and a reachable companion before either test starts.

The broker records attempt number and elapsed gap since the previous reply.
This gap includes worker review and repair time. Host stage durations include
queue, clone, boot, guest command and cleanup. Inspect the VM QA stages JSON
in private journey.log for guest durations and the first failure category.
Overlapping stages run concurrently. The app build includes SwiftLint.
Diagnostics confer no QA credit. Check requested bundles, screenshots,
actual product assertions and the final staged tree separately.
