# Local factory service

Use `factory-service` to run the scheduler against a **dedicated local Codex App Server** and read GitHub evidence. The [operator CLI](factory-cli.md) creates and inspects the SQLite database. The [offline smoke test](factory-smoke.md) exercises scheduling and recovery without a model.

Starting the service can dispatch existing work immediately and incur provider costs. By default the service only reads GitHub via authenticated `gh api` polling. Workers can publish branches and the integrator can open a PR if the host grants them access. An operator performs the protected merge unless explicitly delegated to the service.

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
- Install the [pinned Codex version](src/factory/codex/CODEX_VERSION). Configure OpenAI access under a dedicated local account. Only expose the WebSocket to trusted local processes. The transport requires `ws://127.0.0.1:PORT` and checks the server version. Worker settings require workspace-write, disabled sandbox network access, on-request approvals and a user reviewer. The service does not answer approval requests. Arrange separately controlled access for approved Git operations.
- Give the service's `gh` CLI read access to GitHub.com refs, commits, PRs, checks and branch protection. The base branch needs classic strict status checks, administrator enforcement and explicit GitHub App IDs for required checks. Policy check names must be included. Ruleset-only protection, ambiguous results or incomplete check pages can leave the gate pending.

## Start

Run from the repository root. The commands assume reviewed files under the private directory and an existing host-managed checkout. The baseline example uses `jq`. Set `VERIFIED_BASE_SHA` to the independently confirmed full commit ID of the configured base. Do this once for a new project.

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

## Change a stalled task's model or effort

Model changes are explicit, task-scoped Dot actions. They do not create an issue, change the approved graph or alter default role settings. Before enabling the tool, add each allowed `(tier, model, effort)` combination to the matching role's trusted `agents.toml` and confirm the runner policy permits that tier and effort. For example, the following explicitly allows Astra at high effort for Worker tasks; it does not enable other role/model combinations:

```toml
[[roles.worker.capabilities]]
tier = "Astra"
model = "gpt-5.4"
effort = "high"
```

Use the same manifest for `factory-service` and the authenticated Dot MCP process. Restart both after a capability change so their deployment digests agree. Start MCP with its acceptance port, `--recovery` and `--models /private/path/agents.toml`. The model override tool is not exposed by a normal or worker MCP launch.

After checking the current issue/task and exact run, submit `live_override_task_model` with `request_id`, `expected_version`, `issue`, `task`, `target`, scheduler `model` tier, `effort` and a short `reason`. Use a queued target for ready work, a running target for the exact active run, or a stopped target for an exact bound run with confirmed stop evidence. Do not guess a latest run or refresh to a different target after a stale response; reconcile first.

For an active run the service keeps the old claim and first durably spends the one-shot before sending one interrupt for the exact saved thread and turn. An ambiguous send is never retried. Readback reports `checkpoint_sending` until stop reconciliation; if the provider still appears active, the claim remains occupied. Restart reconciliation reads the existing binding; only a fresh, complete, quiet stopped turn allows ordinary admission to create one successor under the same issue/task/revision. The successor resumes the saved thread and workspace, with the old run as parent. Unrelated runs keep their bindings and claims. Unknown ownership, attention, an active tool, incomplete history or a missing stop record leaves the claim occupied and blocks the successor.

Poll `live_get_request` with the same request ID. Read requested and actual provider settings separately, along with old/successor run IDs, checkpoint digest and handoff status. Actual settings remain unknown until the service confirms the effective provider model and effort at launch. A mismatch blocks and quarantines the attempt. Identical retries are safe; changing the request body under the same ID is rejected. The isolated synthetic coverage is documented in [factory verification](../../docs/factory/verification.md#task-model-override).

A proposal cannot launch work. Only a verified Dot agreement can create an issue. The planner supplies dependencies and acceptance evidence. The host selects model and effort by role. Code plans require exactly one integration task depending on all other tasks. For each issue, examine the following evidence before allowing external writes.

- Each code run publishes a single-parent commit on `factory/task-{issue}-{run}`. The parent must match the expected issue head. Update `factory/issue-{issue}` conditionally and retain task branches for ancestry checks.
- The integrator opens or reuses the single PR from that issue branch into the configured base. Check and review submissions are worker reports. Keep independent mandatory checks on the protected branch and retain evidence tied to the tested revision.
- A pending Merge effect records the expected PR, head and base. Wait for it before merging. To authorize the service for a new deployment, append `--protected-merge` to every run command, including the first. This allows one `gh pr merge --merge --match-head-commit` request per newly claimed merge, following a fresh gate check. GitHub binds the head. Strict branch protection must enforce freshness against the base because the CLI cannot atomically pin both. The repository ruleset template alone does not expose the classic protection endpoint this adapter requires. Reconcile uncertain writes before any retry. The poller checks the recorded merge commit and inclusion on the base. It cannot certify arbitrary rewritten history.
- Release history, macOS QA, signing, TestFlight distribution and notification delivery require separate executors. See the [host contract](factory-cli.md#host-contract).

## Costs and recovery

Usage groups runs and Codex turns by task, issue and PR. The service subtracts the previous cumulative thread reading to measure each resumed turn. Missing observations, missing baselines and invalid counters can leave totals unknown. An API-equivalent estimate never establishes the provider charge. Without a rate card, estimates remain null.

To enable estimates, pass the rate card path **on first startup and each restart** after the repository argument. These illustrative rates are USD millionths per million tokens. Supply a versioned schedule for the actual model IDs. Cached inputs use the cached rate. Output includes reasoning.

```json
{"version":"example-1","models":{"example-model":{"input":2000000,"cached":1000000,"output":4000000}}}
```

Stop the foreground process before maintenance. Domain rejections are recorded and logged. The service continues to the next input. Storage faults can stop processing. If the service reports `clock jump requires Recover`, run `"$operator" recover "$db" "$policy" "$(date +%s)"` while stopped, then restart.

Stopping the service does not stop Codex turns. Reopen the existing database. Recovery reconciles previously claimed launches. A missing binding, interrupted connection or unanswered approval may require intervention. Never infer termination from silence or submit a replacement to clear a claim. Verify ownership and inspect remote evidence first.

Use [backup and replay](factory-cli.md) before upgrades. On quarantine, inspect `factory-scheduler incident` locally and follow the [incident procedure](factory-invariants.md). Reconcile all external effects since a restored backup before authorizing fresh dispatch.
