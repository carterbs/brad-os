# Local factory service

For the private BradOS deployment follow [worker-owned QA and tag delivery](../../docs/factory/worker-qa.md). The executor derives the Integration step from approved worker jobs at admission. Prior journal entries remain readable for replay. Current-base PR preparation runs in Rust and the exceptional clean refresh uses the read profile. The generic service instructions below also cover other deployments.

Use `factory-service` to run the scheduler against a **dedicated local Codex App Server** and read GitHub evidence. The [operator CLI](factory-cli.md) creates and inspects the SQLite database. The [offline smoke test](factory-smoke.md) exercises scheduling and recovery without a model.

Starting the service can dispatch existing work immediately and incur provider costs. By default the service only reads GitHub via authenticated `gh api` polling. Workers can publish branches and the integrator can open a PR if the host grants them access. An operator performs the protected merge unless explicitly delegated to the service.

## Upgrade an existing queue

Before switching executors, run the candidate against a private disposable SQLite backup. Set `FACTORY_REPLAY_DB` to the operator database and `FACTORY_REPLAY_AGENTS` to the verified manifest. Run `cargo test --locked -p dev-cli --lib factory::execution::live::activate_disposable_store`. This test opens the source read-only, checks recovery on the copy, reopens it and verifies replay. It needs sqlite3 and free space for one database copy. It never drives a worker or GitHub effect.

Use the existing backup, stop and service-pin procedures. Requalify a changed VM kit before admitting native jobs. Confirm the executor holds the exclusive lock, then inspect startup events. Previously sent claims must reconcile. Never clear a claim on timeout or start a second executor. A prior worker can finish under its original assignment. New admissions require the current contract. An old publication without bound evidence needs verification before delivery.

The host probes missing Node, verification tools and guest readiness before retrying. Guest loss also needs a matching recorded denial, a retired launch and unchanged publication evidence. Check the broker log for enrolled runs and the executor log for earlier embedded runs. A prerequisite request alone grants no retry. Follow the current next actions for safety stops, ambiguous writes and changes to scope.

## Try two tasks without inference

From the repository root on Linux or macOS, install the exact CLI in a temporary directory. Only installation and fetching uncached Rust dependencies need network access. The tests use disposable databases and isolated Codex homes with synthetic credentials. No real GitHub operations are performed.

```sh
prefix=$(mktemp -d)
version=$(cat tools/dev-cli/src/factory/codex/CODEX_VERSION)
npm install --prefix "$prefix" --no-save --ignore-scripts --no-audit --no-fund "@openai/codex@$version"
PATH="$prefix/node_modules/.bin:$PATH" cargo test --locked -p dev-cli --test factory_service -- --ignored --nocapture
```

Both scenarios exercise the actual service, SQLite and App Server over WebSocket. The local Responses fixture returns a plan, a successful check and a blocker. The second scenario kills the service while both workers run and verifies recovery after both finish offline. A separate test exercises same-thread resumption after resolution with an in-memory WebSocket peer.

```sh
cargo test --locked -p dev-cli --lib resolved_blocker_resumes_thread
```

## Prepare a project

- Stop prior dispatchers and reconcile outstanding work. Use one database and one executor per project. Keep state, backups, configuration and the App Server home on private local storage outside the writable checkout. Authenticate people and providers before accepting commands. Local file access is privileged.
- Supply an isolated, clean Git workspace at the expected repository and verify its remote, base revision, hooks and dependencies. All assignments receive this workspace path. The [role prompts](../../factory/prompts) instruct agents to create dedicated worktrees. The service does not provision those worktrees or enforce path restrictions at the OS level. Enforce isolation, branch permissions and cleanup on the host. Keep secrets, personal data and signing material inaccessible to workers.
- Review the [example policy](factory-policy.example.json). Replace its synthetic project, paths and check names before initialization. The planner must use only the `local` runner. Allow the configured tiers and efforts on that runner. Set limits conservatively.
- Copy [agents.toml](../../factory/agents.toml) and its `prompts/` directory together into trusted configuration. Verify `repo`, `base`, the loopback endpoint, and each model's availability. Each prompt must resolve inside the manifest directory. The planner uses the Sol tier. Workers take Code and Check tasks, inspectors take Review, and integrators take Integration. The foreman remains an external conversation and approval role.
- Install the [pinned Codex version](src/factory/codex/CODEX_VERSION). Configure OpenAI access under a dedicated local account. Only expose the WebSocket to trusted local processes. The transport requires `ws://127.0.0.1:PORT` and checks the server version. Worker settings require workspace-write, disabled sandbox network access, on-request approvals and a user reviewer. The factory configures its eleven named simulator tools to run without prompts on the assigned relay for fresh Code VM jobs and independent QA. Other approvals follow the existing worker policy. If a configured simulator start unexpectedly prompts, the factory returns `simulator_start_unavailable`. Arrange separately controlled access for approved Git operations.
- Give the service's `gh` CLI read access to GitHub.com refs, commits, PRs, checks and branch protection. The base branch needs classic strict status checks, administrator enforcement and explicit GitHub App IDs for required checks. Policy check names must be included. Ruleset-only protection, ambiguous results or incomplete check pages can leave the gate pending.

## Start

Run from the repository root. The commands assume reviewed files under the private directory and an existing host-managed checkout. The baseline example uses `jq`. Set `VERIFIED_BASE_SHA` to the independently confirmed full commit ID of the main release baseline. Do this once for a new project.

```sh
cargo build --locked -p dev-cli --bin factory-scheduler --bin factory-service
umask 077
state="$HOME/.local/share/brad-factory"
db="$state/project.db"
policy="$state/policy.json"
agents="$state/agents.toml"
repo="$HOME/workspaces/brad-factory"
operator=target/debug/factory-scheduler
service=target/debug/factory-service

"$operator" init "$db" "$policy"
jq -cn --arg sha "${VERIFIED_BASE_SHA:?verify base first}" --argjson at "$(date +%s)" \
  '{source:"trusted-git",id:"baseline-1",actor:"Provider",expected:0,at:$at,schema:1,command:{Release:{Baseline:$sha}}}' \
  > "$state/baseline.json"
"$operator" apply "$db" "$policy" < "$state/baseline.json"
```

Start the dedicated App Server in its own terminal. Use the endpoint from the manifest.

```sh
codex app-server --listen ws://127.0.0.1:4500
```

In the first terminal, start the foreground service. An optional final argument supplies a rate card.

```sh
"$service" run "$db" "$policy" "$agents" "$repo"
```

The first service startup pins the canonical workspace path, resolved roles and prompt contents, repository, base, endpoint, Codex version optional rates and merge mode. Keep those settings stable on restart. A changed configuration needs a reviewed migration. The service holds a sibling `.executor.lock` while running. Do not remove or replace it.

## Submit and observe

Use the [foreman MCP server](../../factory/mcp/README.md) for a local client. The shared unattended prompt in the deployment manifest is prepended to each dispatched role. A change to the effective prompts changes the deployment digest. The server does not install the foreman prompt into a cloud account or handle live runtime approvals.

Use a second operator terminal with the same paths. Send one [envelope](src/factory/mod.rs) per invocation. You can enqueue before starting the executor. This example encodes an agreement for a fresh demo project. Only use it after obtaining that exact approval. Replace the decision reference with the actual record and supply the verified base SHA. Executing it with a running service can spend quota.

```sh
intent='{"outcome":"Check the repository documentation","constraints":"Read only","criteria":["Identify a broken link or confirm none found"]}'
digest=$(printf '%s' "$intent" | shasum -a 256 | cut -d ' ' -f1)
jq -cn --argjson intent "$intent" --arg digest "$digest" --arg sha "${VERIFIED_BASE_SHA:?}" \
  --arg decision "${DECISION_REF:?}" --argjson at "$(date +%s)" \
  '{source:"dot",id:"agree-1",actor:"Dot",expected:null,at:$at,schema:1,
    command:{Agree:{issue:1,intent:$intent,digest:$digest,decision:$decision,
      priority:1,head:$sha,proposal:null}}}' > "$state/envelope.json"
```

The digest covers compact UTF-8 JSON in Rust Intent field order, with sorted, unique criteria and no trailing newline. The trusted caller verifies authority. The actor field alone does not authenticate anyone.

```sh
"$service" enqueue "$db" "$policy" < "$state/envelope.json"
"$operator" snapshot "$db" "$policy"
"$operator" events "$db" "$policy" 0 100
"$service" usage "$db" "$policy"
```

The enqueue command exits silently on success. This acknowledges storage in the mailbox. Inspect the snapshot, events and service diagnostics for its outcome. Persist the original envelope and use the same source, ID and content for a retry. Use current UTC seconds and a current revision for control commands. Prefer `enqueue` while running. Direct `factory-scheduler apply` bypasses mailbox order and is intended for trusted offline administration.

Read-only issues reach Verified once all evidence checks succeed. This records worker attestations bound to assigned heads. It does not independently reproduce the claimed test results. Inspect the original thread by its run binding for detailed evidence or blocker reasons. A pending approval retains capacity and needs operator attention. A blocked terminal answer frees the slot. Resolve the affected task to permit another turn.

A proposal cannot launch work. Only a verified Dot agreement can create an issue. The planner supplies dependencies and acceptance evidence. The host selects model and effort by role. Code plans require exactly one integration task depending on all other tasks. For each issue, examine the following evidence before allowing external writes.

- Each code run publishes a single-parent commit on `factory/task-{issue}-{run}`. The parent must match the expected issue head. Update `factory/issue-{issue}` conditionally and retain task branches for ancestry checks.
- The integrator opens or reuses the single PR from that issue branch into the configured base. Check and review submissions are worker reports. Keep independent mandatory checks on the protected branch and retain evidence tied to the tested revision.
- A pending Merge effect records the expected PR, head and base. Wait for it before merging. To authorize the service for a new deployment, append `--protected-merge` to every run command, including the first. This allows one `gh pr merge --merge --match-head-commit` request per newly claimed merge, following a fresh gate check. GitHub binds the head. Strict branch protection must enforce freshness against the base because the CLI cannot atomically pin both. The repository ruleset template alone does not expose the classic protection endpoint this adapter requires. Reconcile uncertain writes before any retry. The poller checks the recorded merge commit and inclusion on the base. It cannot certify arbitrary rewritten history.
- Release history, macOS QA, signing, TestFlight distribution and notification delivery require separate executors. See the [host contract](factory-cli.md#host-contract).

Integration-to-main promotion and its internal TestFlight delivery are a separate, explicitly invoked trusted-Mac workflow. The scheduler service does not perform those writes. Follow the [promotion runbook](../../docs/factory/delivery.md#on-demand-integration-promotion) after verifying the main-to-integration sync PR.

## Costs and recovery

Usage groups runs and Codex turns by task, issue and PR. The service subtracts the previous cumulative thread reading to measure each resumed turn. Missing observations, missing baselines and invalid counters can leave totals unknown. An API-equivalent estimate never establishes the provider charge. Without a rate card, estimates remain null.

To enable estimates, pass the rate card path **on first startup and each restart** after the repository argument. These illustrative rates are USD millionths per million tokens. Supply a versioned schedule for the actual model IDs. Cached inputs use the cached rate. Output includes reasoning.

```json
{"version":"example-1","models":{"example-model":{"input":2000000,"cached":1000000,"output":4000000}}}
```

Stop the foreground process before maintenance. Domain rejections are recorded and logged. The service continues to the next input. Storage faults can stop processing. If the service reports `clock jump requires Recover`, run `"$operator" recover "$db" "$policy" "$(date +%s)"` while stopped, then restart.

Stopping the service does not stop Codex turns. Reopen the existing database. Recovery reconciles previously claimed launches. A missing binding, interrupted connection or unanswered approval may require intervention. Never infer termination from silence or submit a replacement to clear a claim. Verify ownership and inspect remote evidence first.

Use [backup and replay](factory-cli.md) before upgrades. On quarantine, inspect `factory-scheduler incident` locally and follow the [incident procedure](factory-invariants.md). Reconcile all external effects since a restored backup before authorizing fresh dispatch.

## BradOS integration cutover

Deploy the CI trigger first. Verify the workflow is present for integration PRs and that a protected PR reports all five names below from GitHub Actions app 15368. Keep push CI on main. Require classic PR protection, strict up-to-date checks, administrator enforcement, disabled force pushes and disabled deletion on integration. Verify main remains protected and the ordinary factory identity cannot promote to main. A ruleset alone cannot supply the classic API observation this service requires.

- Factory safety (TLC and Rust)
- Validate (typecheck + lint + test + architecture)
- Cloud Run tooling contracts
- Production Cloud Run container
- Credential-free Firestore integration

New BradOS launches require fresh classic protection reads for both branches before claiming the outbox effect. Both must enforce administrators, deny force pushes and deletion, and require exactly the five checks above from app 15368. Both freshness flags must be Boolean. Ordinary delivery follows integration’s setting even when main does not require up-to-date branches. Initial cutover and promotion still require strict main protection. The aggregate can omit reviews. Always read the [direct review subresource](https://docs.github.com/en/rest/branches/branch-protection#get-pull-request-review-protection) on both branches. Require matching branch-bound responses with one approving review, stale dismissal off, code-owner review off and last-push approval off. Missing or unauthorized direct reads, additional exemptions, conflicting embedded policies or changed settings block dispatch, reconciliation and gates pending review. GitHub must report a clean PR and enforce the eligible approving review. No self-approval or bypass is authorized. Never disable a reviewer requirement to pass this guard. Confirm the runtime identity can read all four protection endpoints. The pinned policy must name a nonempty subset of the five checks. Failed reads leave launches unsent and delay the next probe by 30 seconds. Existing observations and cancellation can continue. An issue gate additionally checks the exact PR, base, head and check results. Keep the policy's required check names covered. There is no cross-system transaction between GitHub and SQLite.

### Offline procedure

1. Keep the existing executor running while resolving active input on its bound session. Wait for confirmed termination and reconcile pending provider writes. Never synthesize stop or GitHub receipts. A hold interrupts active work. For an otherwise idle issue with only a stopped submission, a reviewed hold can retract its read-only check. The task remains Checking and lifting the hold schedules a fresh observation. Resolve uncertain writes before holding. Do not discard the submission, reopen approved intent, or create replacement issues.
2. Hold all open issues when safe. Verify no live ownership, pending effects, unanswered questions, recovery, quarantine or unconsumed ingress. Freeze ingress and, under separate maintenance authority, stop the executor. Retain a verified SQLite backup, binaries, deployment files, approval registry, private artifacts and an inventory of issue heads and PR numbers. If any condition fails, leave the pin unchanged.
3. Verify main contains CI bootstrap `15946e883bf4bb83bbe40aef92602b2c798ec706` and integration contains the current main tip. Equality is allowed at each step. A nonidentical pair requires an ahead comparison with the exact ancestor as merge base. Never promote to main to establish equality. Stage a private copy of the deployed manifest with only `base = "integration"` changed. Retain the original paths and resolved prompt bytes, endpoint, model configuration, rates, policy, merge mode and Codex version. The runtime pins the canonical workspace, agent digest, rates, merge mode and exact version file. The agent digest includes repo, base, endpoint and resolved roles. A manifest-only restart fails with `service configuration digest mismatch`.
4. Run the separate `factory-integration-cutover DB POLICY NEW_AGENTS WORKSPACE MERGE_MODE RATES_OR_DASH` binary with the original mode (`manual` or `protected`) and original rates file or `-`. Review the output against the inventory. The default opens SQLite read-only and takes the executor lock. Only an authorized repeat with the reviewed digest appended can conditionally update the single service pin. The digest binds the database path, old and new pins, policy, snapshot, both commits and trees, bootstrap SHA, all four protection responses and the cutover executable SHA-256. Compare the integration tree with the reviewed protected result and the binary digest with the trusted build independently. Both dry run and apply read the evidence again before commit. Changed or unavailable evidence rolls back the transaction. Hold branch and protection changes through maintenance and verify the evidence again before a separately authorized restart. GitHub can move after the last read. The tool never runs the service. A repeated identical approval on unchanged state is idempotent.
5. Verify replay, compare the entire snapshot, check the new digest, then install the matched runtime, connector and manifest together. Keep all old writer versions offline. Reconcile each open PR by number, source and head. Retarget the same PR to integration only with separate authority. Refresh base-sensitive checks, reviews and merge authorization before lifting holds. Preserve recorded agreements and worker histories. A prior agreement remains tied to its recorded head. New proposal acceptance resolves only integration.
6. Before restart or any other write, rollback can restore the verified offline backup and matching prior files together under maintenance lock. Keep dispatch suspended. After new writes, preserve the current database and reconcile all effects before any recovery. Never delete a pin, lock, outbox row or binding. Never downgrade a live writer.

The migration makes no GitHub writes and does not execute an integration-to-main release.

### Mac host safeguards

The private Mac deployment has additional [identity checks](src/factory/service/identity.rs). Keep its existing protected executor, authenticated loopback provider, restricted filesystem and network profiles, Node runtime and scoped Dot launcher. The exact project, canonical paths, five-slot policy, endpoint, resolved roles, no rate card and protected mode must reproduce the prior service pin with the historical base. The executor also requires the separately migrated integration pin before initialization. No configuration digest is supplied by a worker.

The provider configuration and the private grant helper retained under the archived recovery source are digest checked. Preserve both files. A missing file, changed policy or stale pin requires review. Never fall back to an unauthenticated socket, an ambient worker credential or a different permission profile. The provider capability is confined to the exact private loopback endpoint. The ordinary socket client cannot dial its reserved port.

Planning, checks and review use the read profile. Code gets repository contents write access. Integration gets pull request write access. Only the trusted host exchanges the grant for a single repository. Reject unexpected scopes before atomically replacing the selected role's private GitHub configuration. Require the expected workspace profile, no extra writable roots and human approval settings before starting a turn. Private artifacts retain isolated, network-disabled access without a role credential. The Dot connector keeps its restricted approval and stopped-task recovery modes. The deployment grants no new foreman operations or release permissions.

### Correcting the deployed Integrator prompt without changing the base

The BradOS host can perform a narrow one-time prompt rotation on its existing
protected `integration` base. The only accepted effective change replaces
the obsolete instruction to open a PR against `main` with the configured
protected integration base. Startup and reconciliation prove the original host
identity by reconstructing the exact predecessor instructions; the executor
and new reconciliation still require the current pin in SQLite.

Use the authenticated maintenance host, not a worker or a connector. Freeze
ingress, hold open issues, account for every provider turn and stop the executor
without deleting its lock. Retain the previous manifests, prompts and
executables and export a standalone rollback database with
`factory-scheduler backup` (see its usage for policy and database arguments).
Keep these files private and immutable through maintenance. Rehearse restoring
both the database and prior deployment files in isolation before approval.
Use the review/apply form below with the original workspace, mode and rates:

```text
factory-integration-cutover --rotate-integrator OLD_AGENTS ROLLBACK_DB DB POLICY NEW_AGENTS WORKSPACE protected -
```

Check both pins, the executable digest, the rollback digest, current paired
GitHub protection/ancestry and the version. Re-run the identical command with
the reviewed digest appended. Review is read-only; apply verifies replay,
checks the full logical backup against the database, rechecks the projection
and proof, and changes only the service pin in one transaction. Unfinished
reconciliations are not quiescent. Use the matching new binaries and
manifest together; keep ingress closed until replay, exact refs and
provider preflight pass. The CLI does not install or restart the service.
A repeated apply after success is rejected rather than rotating again.

Before any new work or ingress is admitted, rollback restores the verified
previous database and matching previous executables and manifest together.
After new writes, never restore the old snapshot as routine rollback: stop
and reconcile those new writes before deciding on recovery.

## Enabling foreman routing

Use matching service, scheduler and MCP builds. The service keeps prompts and capabilities bound to task kind. It resolves a tier using the current role first, then worker, planner, inspector and integrator. If no executing role names Astra, the provider ID is `gpt-6.3-astra`. The provider must confirm the exact ID and effort. See [foreman commands](../../factory/mcp/README.md#foreman-model-selection).

For a service initialized with local Luna/Sol and medium/max, the offline export adds Astra and low/high/xhigh. Stop ingress, drain claims and outstanding effects, stop the service and preserve a verified backup. Use new private output paths. The example uses shell noclobber to protect existing files.

```sh
set -eC
umask 077
factory-scheduler export-task-routing "$DB" "$POLICY" "$NEW_DB" > "$NEW_POLICY"
factory-scheduler verify-replay "$NEW_DB" "$NEW_POLICY"
```

The export requires an initialized mailbox and a nonempty journal. It checks the copy for unconsumed commands and verifies replay before and after recording the policy boundary. Discard failed outputs. Before restarting, install the verified pair at the configured paths while all writers are stopped. Restart one service and reconnect the MCP client. Retain the unchanged original pair for rollback before any new writes. The export does not replace live files, launch models or adjust capacity.


## Private local VM activation

Install factory-vm alongside factory-service. Under the protected live/private/vm directory (0700), install signed Tart 2.43 as tart.app and provision vms/vms/factory-base as a stopped, credential-free macOS guest with the Tart agent, four CPUs, 8 GiB RAM, Xcode 26.5 and the iPhone runtime. Use APFS clones. Keep this root denied in all worker profiles. Never mount the host home, repository, agent socket or writable shares.

The kit directory contains the same factory-vm executable, package-lock.json, Package.resolved and kit.tar. Assemble the tar from a clean offline installation with node (22), node_modules, jdk (21), firestore.jar (1.20.2), bin/xcodegen (2.44.1), share/xcodegen presets and the resolved SourcePackages tree relocated to /private/tmp/qa/SourcePackages. Include SwiftPM workspace-state.json, checkouts, repositories and binary artifacts at their guest locations. Check for credentials and external Git alternates before sealing. Requalify on dependency changes. The guest compares both lockfiles, checks the SwiftPM checkout revisions and artifact manifests before running Xcode, and verifies the SwiftLint plugin before trusting it. A missing or mismatched entry fails the guest input step. Repair the kit through the approved operator provisioning procedure.

Factory app builds and hosted tests set `BRAD_OS_SYNTHETIC_QA=NO` inside the offline guest. This keeps them on the guest’s loopback API and Firestore emulator and exercises real simulator Keychain storage. The separate `npm run qa:synthetic` scenario uses fixture-only responses and skips saved Strava tokens.

For a phone journey with no extension directive or Core test inputs, simulator creation overlaps input preparation. The guest starts its local services during the build, boots the phone after compilation and checks service health again before installation. Hosted, paired Watch, Meals and Core requests keep their existing startup sequence.

The phone build uses a native Xcode graph for the pinned project, package resolution, Core manifest and lint rules in `guest/fast/project.rs`. It compiles the offline package sources from scratch. The app, widget and Watch still use the staged project and sources. Only this Debug simulator path uses `BRAD_OS_FACTORY_OTLP` for the local collector. A changed manifest or older app without the exporter falls back to SwiftPM. An invalid kit checkout, unexpected generated project, missing lint inputs, wrong privacy manifest or invalid embedded signature fails the job. When updating pins, recheck the dependency settings, resources, SwiftLint input sets and widget embed order before updating the recognized hashes.

Install the matching host and guest executables and qualify with the merged source tree. Inspect `VM timing` lines in `proof/journey.log`. The `native`, `swiftpm` and `standard` markers identify the chosen path. Times are milliseconds since guest execution began except `cold_build`, which measures the project transformation and app build. Host elapsed time also includes VM startup and evidence transport.

Before enabling, run the ignored sandbox_canary twice concurrently with unique VM_WORK checkouts containing factory-vm and Journey.swift, VM_ROOT pointing at the protected directory, VM_LAB containing the pinned codex-aarch64-apple-darwin binary and VM_PROFILE selecting distinct test homes with Code permissions and unique proxy ports. Verify both trees, taps, PNGs, guest teardown and denial of private paths. Use cargo test --locked -p dev-cli --lib factory::vm::tests::sandbox_canary -- --ignored --nocapture. Keep the five-worker policy and provider unchanged.

To qualify the worker native commands in a disposable pool, set `VM_NATIVE_MODE=--build-for-testing` or `VM_NATIVE_MODE=--brados-tests` on this same test without setting `VM_QUALIFY`. Run the modes in two separate jobs concurrently, then repeat from a fresh checkout and guest. Read `proof/native.log` for the kit inventory and build or hosted result and compare `proof/native-source.txt` to the staged tree. Keep the standard Keychain journey qualification for the pool itself.

Back up SQLite and prior executables privately, drain the executor, install binaries atomically and create private/vm/enabled to opt in for new Code turns. Restart only the executor and check live bindings and blocked work. Removing enabled prevents new leases. Let existing leases drain before reverting binaries. Preserve newer ledger writes and all outstanding claims. Never use the enable marker to release a candidate or authorize distribution.

### Per-turn simulator MCP

Only fresh Code launches with a registered checkpoint job and VM lease can
receive the diagnostic tools. The App Server runs the installed stdio relay
from `bin/factory-vm`. Its only argument after the mode is a one-use socket
under the operator's private directory. Keep that directory mode 0700 and
denied to every worker. A sandbox may connect to a known socket path despite
that filesystem restriction. Before exposing stdio, the listener requires
a separate random one-time value read by the trusted relay from a private
file. Neither a lease nor this value belongs in the MCP configuration, tool
inputs, command line or logs. Verify that an unregistered peer given the path
cannot start a worker or consume the registration. The trusted operator account
and App Server can read this file. Never enable it on a shared operator account.

For a coordinated deployment, install matching client and kit binaries and
the pinned Codex executable at `private/simulator/codex-aarch64-apple-darwin`.
Provision five separate, credential-free Codex homes under that directory,
`profile1` through `profile5`. Give each an audited code sandbox with distinct
proxy ports, loopback only, no upstream proxy and all private host paths and
credentials denied, including GitHub profiles. No network listener is added
for MCP. Keep the guest pool limited to two. Verify worker denial of the
operator directory before allowing any registration.

In a disposable pool run the two-client `sandbox_mcp_pair` canary with independent
linked jobs `VM_WORK_A` and `VM_WORK_B` on task branches 101-1 and 102-2,
staging distinct Profile headings QA Alpha and QA Beta. Use separate profiles
2 and 3 and deny both access to `VM_ROOT/interactive`. Check wrong-branch,
replay, peer revocation, teardown and the separate final journey on the
exact staged tree. Verify App Server discovery with a third unregistered
thread. After qualification, the operator can install a private
`private/simulator/qualified` receipt containing seven lowercase SHA-256
digests, each followed by a newline, in order for the installed client, Codex
and the five reviewed config.toml files. A missing receipt, mismatched kit,
changed inputs or unavailable profile blocks VM-backed Code launch before
work starts. App Server must start the registered MCP server. Read-only
verification and final exact-tree evidence still use the scripted checks.

The sandboxed client checks the assigned branch and base before interaction.
Inspect the screenshot and accessibility rows together. Prefer a unique
frame-bound ID. Stop a stale session before opening a new build. Diagnostic
sessions do not issue passing evidence. A lost relay cannot be replayed after
executor restart. Preserve the job and use the existing broker recovery and
separate final journey. To roll back, drain these turns and remove the
simulator receipt before restoring matching binaries and kit.

### Independent VM broker

Deploy only after the current guests and native turns drain. Back up the journal and
executables, verify replay, and install the matching factory-service, factory-reconcile,
factory-vm client and kit executable. Repeat the existing guest qualification above.
Keep the worker profiles and private pool isolated. The executor and trusted reconciler
need read access to the GitHub repository over their existing SSH path for proof checks.

1. With the executor stopped, create an empty private/vm/receipts directory owned by
   the operator with mode 0700. Its presence selects the independent broker. Preserve
   this directory and every existing enrollment on later upgrades.
2. Load [the LaunchAgent](factory-vm-broker.plist) as a separate job under the
   operator's GUI domain. It runs factory-service vm-broker with no GitHub or Codex
   credentials. It holds broker.lock and listens on private/vm/qa.sock. Check the
   job and socket before starting the executor. Without this socket new reservations
   fail closed. An installation without the directory uses the original embedded mode.
3. Start the executor. Confirm one synthetic run creates a numbered private receipt
   directory. During a controlled canary restart only the executor while a guest is
   running. Check for the original session, one clone, one returned journey, a decoded
   screenshot and a verified candidate archive. The broker and guest must stay up.
4. For rollback, disable new VM reservations, drain running turns and any outstanding
   evidence checks, then stop both jobs before restoring the previous matched binaries
   and qualification. Retain the private receipts with the journal. Never delete a
   receipt to make a blocked verification proceed.

The broker never dispatches work or writes to the factory database. It reads the pinned
snapshot and claim index. The control socket issues the original token once during
launch. After restart status returns a digest of the bound session only. A broker
crash or reboot still requires the existing lost-lease procedure. Monitor private
storage and preserve receipts while their assignment or recovery can still be checked.

### Recovering a blocked refresh

The read-only refresh runs in a private clone. Never grant a shared seed fetch or write. Reconcile the original turn and exact outstanding approval with the operator. After an authorized cancellation wait for the scheduler to confirm the stopped run, check both remote tips and all PR history, then use the exact stopped-task resolution. Unknown ownership remains held. The host recomputes the merge before publishing.

The live manifest and its deployment-specific restrictions remain pinned. The executor supplies versioned local role updates at assignment time, and refresh turns receive the delivery and private clone instructions. The recovery connector exposes the latest five records per journal through live_get_blockers for clients with an older tool catalog. Use live_list_failures with independent cursors for full history.

### Pending GitHub checks

For a sent Check, live recovery exposes one `CheckPoll` row in `live_get_blockers` after three failed reads (immediately for a response size limit). Read-only probes wait 30 seconds, 90 seconds, then ten minutes between attempts, including across restarts. Identical isolated probes update the last observation without repeating the event. Changes and recovery remain in `live_list_failures`. An alarm never releases a claim or authorizes a write.

A 404 is ambiguous. Source absence requires visibility of the exact issue head and empty matching-ref reads for the missing task refs. Hold and compare retained work with protected integration. Never recreate a ref or infer an issue merge. For authentication or access failures verify the existing repository-scoped GitHub App read profile separately from the code profile used to push. Deploy the recovery MCP reader before the executor so it understands the new health fault names. Keep a compatible reader during rollback.
