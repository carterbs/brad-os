# Verifying the factory service and Rust scheduler

This is a test specification. The [Rust implementation](../../tools/dev-cli/src/factory) includes bounded exhaustive models, property tests and SQLite recovery tests. The models establish bounded safety results and conditional progress checks for adoption and end-to-end delivery. The goal is to test the same [contract](scheduler.md) at three levels.

## Reproduce the TLC verification

Run these commands from the checkout root with Java 21 and Rust stable. The [verification runner](../../tools/dev-cli/examples/verify_factory.rs) verifies the SHA-256 of the official v1.7.4 release before executing TLC. The [CI workflow](../../.github/workflows/ci.yml) runs the same checks on pull requests to integration and main.

```sh
curl -fsSL https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar -o /tmp/tla2tools.jar
cargo test --locked -p dev-cli --test factory_contract
cargo run --locked -p dev-cli --example verify_factory -- /tmp/tla2tools.jar /tmp/admission.dump
cargo run --locked -p dev-cli --example factory_mutations -- /tmp/admission.dump
export PROPTEST_RNG_SEED=6182026
cargo test --locked -p dev-cli --lib factory
cargo test --locked -p dev-cli --test factory_scheduler
cargo test --locked -p dev-cli --bin factory-worktree-check
cargo test --locked -p factory-mcp
cargo build --locked -p factory-mcp
FACTORY_MCP_BIN="$(pwd)/target/debug/factory-mcp" cargo test --locked -p dev-cli --lib artifact_stdio_roundtrip -- --ignored
FACTORY_MCP_BIN="$(pwd)/target/debug/factory-mcp" cargo test --locked -p dev-cli --lib recovery_through_real_stdio -- --ignored
```

The [artifact model](../../formal/factory/Artifacts.tla) explores 4,104 distinct states over two runs. The runner checks all 256 visibility combinations against Rust. The stdio test uses a fixture worker, the real SQLite scheduler and a real MCP subprocess. It verifies chunk integrity, continuation and refusal of the superseded run.

TLC 2.19 (5a47802), OpenJDK 21.0.13, breadth-first exploration with one worker per process, seed 42 and fingerprint polynomial 0 produced the following results. The runner uses a dynamic pool of up to four independent checks, including the two differential refinements. Each check has its own working directory and Java temporary directory. It reports TLC results in declaration order after all checks complete; a failed check does not suppress its siblings. With a 1 GiB heap limit per TLC case, the concurrent heap is bounded at 4 GiB. Each positive search exhausted its queue. A changed reachable count requires reviewing the state space and updating the runner.

| Configuration | Generated | Distinct | Depth | Result |
| --- | ---: | ---: | ---: | --- |
| Admission | 2,304 | 1,152 | 1 | Exact launch order matched |
| RoleDispatch | 375 | 45 | 9 | All 15 task and attempt combinations matched |
| Attention | 80 | 40 | 1 | Wait, clear, recovery and claim ownership matched |
| McpRecovery | 28 | 14 | 5 | Real stdio, mailbox, claims and second failure matched |
| TaskRecovery | 12,288 | 6,144 | 1 | Rejection, same-task recovery and fresh planning matched |
| WorkerRecovery | 660 | 330 | 4 | 26 recovery routes and 64 protected promotion gate combinations matched |
| Adoption | 705 | 353 | 5 | Held publication safety and conditional progress |
| Reconcile | 9,306 | 4,648 | 5 | Publication safety for retained work, projected conflicts and verified carry QA |
| Foreman | 256 | 128 | 1 | Dot admission matched the Rust reducer |
| Wake | 92,160 | 46,080 | 1 | Every modeled wake decision matched the scheduler |
| FactoryService | 168 | 84 | 12 | SQLite trace replay and restart matched |
| IssueGate | 86 | 43 | 1 | All evidence combinations and issue outcomes matched |
| TaskOverride | 164 | 42 | 7 | Active handoff matched the Rust reducer and settings |
| TaskOverrideMissingResume | 144 | 38 | 6 | Same thread and settings with missing transcript blocks before launch |
| TaskOverrideRouteDrop | 144 | 38 | 6 | VM or refresh route that drops resume binding blocks handoff |
| TaskOverrideCancel | 10 | 5 | 5 | Cancelled issue retains the successor claim until two matching quiet reads, then records cancellation and preserves the peer binding |
| CodexRead | 5,760 | 2,880 | 1 | Production classifier matched |
| CodexSignals | 8,217 | 316 | 7 | Stop gate matched |
| Queue0 | 89 | 32 | 8 | Safety and OneWorker passed |
| Queue1 | 24,769 | 3,744 | 38 | Safety and OneWorker passed |
| Queue2 | 100,617 | 13,728 | 38 | Safety and OneWorker passed |
| Delivery | 11,537 | 1,888 | 23 | Safety passed |

[Queue](../../formal/factory/Queue.tla) has two issues, three tasks, a fixed A → B dependency, one retry and zero through two slots. Pending and Sent represent the two durable outbox stages. The provider moves independently during coordinator downtime. An uncertain launch remains Sent until observed. Stale and duplicate receipts leave state unchanged. The three reachable counts match the independent [Rust model](../../tools/dev-cli/src/factory/model.rs).

[Blind](../../formal/factory/Blind.cfg) deliberately permits unsafe resend at capacity one. TLC returned invariant exit code 12 for OneWorker. The shortest counterexample agrees to issue 1, accepts its plan, reserves A, sends the launch, starts A remotely without acknowledging it and resends blindly. State 7 has one claim and two external workers. CI requires this failure and prints the trace. A tool failure or a passing negative control fails CI.

[Delivery](../../formal/factory/Delivery.tla) permits two patch revisions on each of two issue branches and a batch threshold of two. A branch position represents a commit. The model retains parent witnesses, stale head and base evidence, first-parent order, frozen and tested revisions, uploads and tester access. Demand and quiet expiry share one early trigger. This model retains more history than the Rust abstraction, so their state counts differ.

## Foreman escalation

[WorkerRecovery](../../formal/factory/WorkerRecovery.tla) hands issue and TestFlight promotion conflicts to workers. Incompatible intent stops for a foreman decision. Missing prerequisites can surface at every modeled stage. Scope expansion requires a fresh Dot command and an owner decision under TaskRecovery. Only confirmed loss of unpublished work allows a single redo with a metric and foreman notice. The model assumes trusted observations and fair dispatch. It makes no guarantee about when a worker or owner responds.

The [comparison](../../tools/dev-cli/examples/verify_factory/worker_recovery.rs) replays routing and promotion PR checks. IssueGate also verifies that a clean base advance retains the same worker result and refreshes only hosted evidence. Delivery checks the frozen release ledger separately. CI requires counterexamples for silent rework, missing owner approval and promotion with stale candidate QA. These checks exercise no live services.

[Reconcile](../../formal/factory/Reconcile.tla) distinguishes ordinary publication, verified recovery of an earlier worker tip and an unverified divergence. Each mode has 512 initial or moved-base states. The five authorized modes add eight claim and confirmation states each. CarriedQA requires an authenticated evidence-only child, its rejected publication and a freshly tested conflict proposal. UnverifiedQA cannot leave Held. Revision carry abstracts the additional historical-scope and exact mechanical conflict proof; unverified carry cannot claim publication. [UnsafeRecheck](../../formal/factory/UnsafeRecheck.cfg) bypasses the extra proof and must fail Safety on the second state. The Rust fixture checks the blocked ancestry, identical scoped merge trees, ambiguous publication, preserved hold and fresh Code assignment. Set both `FACTORY_MCP_BIN` and `BRAD_TEST_RECONCILER` to the corresponding debug binaries when running `cargo test --locked -p dev-cli --lib factory::reconcile` to exercise the stdio resolution and receipt against a disposable database.

[Adoption](../../formal/factory/Adoption.tla) covers a gap in the earlier safety models. Delivery combines publication and recording the head in one action. Reconcile begins with equal tips and assumes a host claim before publication. Neither safety invariant requires recovery after an unrecorded worker push. Adoption separately advances the task ref, issue ref and stored head. A stopped blocker can retain two child refs without a receipt. Five stable predicates abstract the exact assignment, ownership, protection, ancestry and checked evidence. Under weak fairness of the authorized host action, a continuously verified held publication eventually gets a receipt. Ref drift can disable that obligation. There is no guarantee of operator availability, evidence creation, atomic GitHub and SQLite reads, general scheduler liveness or eventual merge.

[Stranded](../../formal/factory/Stranded.cfg) disables recovery. TLC must report a temporal violation after both pushes and the blocked stop, stuttering at state 5 (704 generated, 352 distinct). The model is an abstraction. The Rust mutation suite separately removes the final observation guard and requires the moving-ref test to fail.

[Reconcile](../../formal/factory/Reconcile.tla) checks the trusted actor, six admission conditions including the pinned integration ref, concurrent ref movement, delayed confirmation and invalidation. The model abstracts the host and network. Exercise SQLite, fake observations, divergent local Git refs and the real offline replay executable with the following commands.

```sh
cargo build --locked -p dev-cli --bin factory-reconcile
BRAD_TEST_RECONCILER="$PWD/target/debug/factory-reconcile" cargo test --locked -p dev-cli --lib factory::reconcile
cargo test --locked -p dev-cli --test factory_scheduler
```

[McpRecovery](../../formal/factory/McpRecovery.tla) starts with one exhausted Code attempt and a free slot. The runner compares the complete set of bounded TLC projections with the actual MCP subprocess, SQLite mailbox, reducer and service claim in disposable fixtures. It includes stopped bound and never-started cases, duplicate requests, stale consumption, late binding and a second transient. StrandedMcpRecovery restores the binding-only gate. UnsafeMcpRecovery resets the budget and reaches backoff. Both must fail their intended invariant. The model assumes a trusted readiness observation and abstracts the provider after claim. It does not prove VM availability, arbitrary interleavings or unrelated tools.

[TaskRecovery](../../formal/factory/TaskRecovery.tla) crosses actors, provider phases, version, target, blocker, binding, outstanding input, action and decision freshness. The [comparison](../../tools/dev-cli/examples/verify_factory/recovery.rs) checks the reducer and successor identity. The standalone fixture `recovery_through_real_stdio` drives the MCP binary through a disposable database and verifies the resumed thread, new turn and feedback with a fake provider. It never calls a model or live factory.

[Foreman](../../formal/factory/Foreman.tla) checks four actors across fresh or stale versions, present or missing proposals, intact or incorrect intent digests, spent decisions and existing links. The [comparison](../../tools/dev-cli/examples/verify_factory/foreman.rs) uses inert reducer inputs and verifies one planning task on acceptance. This does not authenticate the client, compare conversation text to an intent, or prove the new MCP operation exists.

[TaskOverride](../../formal/factory/TaskOverride.tla) bounds a task-scoped model and effort change across queued, running and confirmed-stopped targets. For a running task, the old claim remains live through the checkpoint request and any uncertain provider response. A successor is admitted only after the original run is confirmed stopped and its checkpoint is verified; the unrelated binding stays intact. The model also requires the resumed thread to retain that exact checkpoint and the selected route to preserve its resume binding. The [Rust refinement](../../tools/dev-cli/examples/verify_factory/override_task.rs) projects production reducer transitions into all 42 TLC states and checks that the successor carries the selected settings. `UnsafeTaskOverride.cfg` is a required negative control: it violates Safety at state 3 by allowing a successor before stop proof. `TaskOverrideMissingResume.cfg` and `TaskOverrideRouteDrop.cfg` verify that missing resumed history and a route that drops the binding block without a successor.

[TaskOverrideCancel](../../formal/factory/TaskOverrideCancel.tla) checks cancellation after an override successor has started. The issue may become terminal immediately, but the successor's claim remains live until the observer has two quiet reads for the exact bound turn. Only then does request readback become cancelled and the successor claim release; the peer binding is unchanged. `UnsafeTaskOverrideCancel.cfg` is a negative control that records cancellation before stop confirmation and must violate Safety at state 3. The end-to-end recovery fixture exercises the same transition through the real MCP readback, SQLite scheduler and scripted loopback provider.

The MCP stdio test `model_override_survives_service_restart_and_resumes_one_verified_successor` uses a disposable SQLite database, temporary Git repository and scripted loopback provider. It restarts the service between request, checkpoint and reconciliation, simulates an ambiguous interrupt response while the provider still appears active, and verifies that the durable one-shot is not resent and the old claim stays live. After the provider exposes a confirmed stop, the test checks that the retained transcript is visible to exactly one successor with the approved effective settings, and another worker remains bound. The cancellation regression `model_override_cancellation_updates_successor_audit_after_quiet_stop` then cancels the issue during that successor, supplies two matching quiet reads for its exact turn, and checks cancelled request readback, released successor claim, preserved peer binding and SQLite replay. Adverse loopback cases confirm that an idle interrupted turn with missing transcript evidence is blocked, a runner without resume support cannot launch a successor after a valid checkpoint, and a resumed thread with the same ID and settings but a different latest turn is blocked before `turn/start`. Service unit coverage also verifies that VM and refresh routing cannot discard the admitted resume binding. `trusted_model_override_is_versioned_idempotent_and_read_back_from_the_mailbox` covers direct queued and confirmed-stopped changes, stale targets and versions, identical replay, conflicting request-ID reuse, unsupported settings and unauthorized callers. Provider traffic is synthetic; the tests do not dispatch a real model or deploy the service.

[Wake](../../formal/factory/Wake.tla) checks when Dot may stop polling. The [verifier](../../tools/dev-cli/examples/verify_factory/wake.rs) compares every vector with the [scheduler decision](../../tools/dev-cli/src/factory/wake.rs) called by MCP. It crosses nine issue phases, eight task states, five approval cases and seven flags, including another actionable issue. The invariant independently lists quiet states. A durable matching submission ends the need for Dot to submit, even before a worker starts. Only current assignments can raise a worker wait. SQLite fact extraction, registry freshness and MCP transport are outside this bounded model. A failed read must surface as an error.

[Attention](../../formal/factory/Attention.tla) checks two generations with and without an existing wait against ten provider or control inputs. The [production comparison](../../tools/dev-cli/examples/verify_factory/attention.rs) checks slot identity, notification edges, phase and rejection of stale or unauthorized observations. Only a confirmed stop releases the claim. A recovered or uncertain session needs a fresh observation. A live wait and a stopped blocker have distinct resolution paths.

The [local MCP tests](../../factory/mcp/tests/stdio.rs) check the real process, separate SQLite connections, wake-ups, cursor replay across disconnect, private question visibility and resolution feedback. Live cloud delivery, client scheduling, OS permissions and model compliance with the unattended prompt remain external assumptions.

## Factory service crash boundaries

[FactoryService](../../formal/factory/FactoryService.tla) explores one agreed issue, one planner, one slot in use and a single downstream task. It retains the trace so TLC checks different histories even when their final database projections coincide. Each run permits zero or one process restart at any step. The two terminal inputs represent a confirmed blocker and an accepted plan. The model treats a remote turn as an external fact. It makes no claim about whether an agent's answer is true.

The [service verifier](../../tools/dev-cli/examples/verify_factory/service.rs) starts each of the 84 prefixes with a fresh SQLite project. It calls the production service startup sequence, mailbox, claim, binding, journal, replay and recovery code. Provider sends are synthetic. It reads mailbox and journal positions separately to distinguish a durable command from its acknowledgment. It also probes duplicate inputs, attempted changes to a session binding and a second claim on an already sent assignment. The expected projection includes both mailbox positions, sent marker, provider launch count, binding, confirmed start, outcome, recovery barrier, live claims, reservations and restart count.

| Trace step | Boundary |
| --- | --- |
| 1–3 | Accept the agreement into the mailbox, journal the decision and outbox atomically, then acknowledge consumption |
| 4–7 | Claim once, start remotely, persist the turn binding, then report the start |
| 8 or 9 | Queue a stopped blocker or a validated plan |
| 10–11 | Commit the terminal decision and acknowledge consumption |
| 12 | Reopen, drain durable input and reconcile prior sends |
| 13 | Negative control only, blindly start a second turn after losing a binding |

[UnsafeService](../../formal/factory/UnsafeService.cfg) must fail Safety at state 8 on trace `1, 2, 3, 4, 5, 12, 13`. A single durable claim would have started two remote turns. With normal recovery a lost unbound send can require operator reconciliation indefinitely. Safety here does not guarantee progress.

[IssueGate](../../formal/factory/IssueGate.tla) checks the product of five yes/no facts covering base identity, passing CI, acceptance, protection and the current task generation. The [reducer comparison](../../tools/dev-cli/examples/verify_factory/issue_gate.rs) also exercises 11 lifecycle scenarios, including a non-code completion, repair, unmerged closures, stale base, ambiguous merge and confirmed inclusion. This model assumes trusted receipts and tests the reducer independently of GitHub's behavior.

When changing the service protocol, update the model, its replay mapping, negative controls and integration fixtures in the same PR. Investigate counterexamples and review new state counts before updating the expected counts. These checks cover the specified bounded traces. They do not exhaust all service interleavings, transport failures, provider behavior or runtime configurations.

## Compare production behavior with TLA+

The verification runner reads TLC exports, calls the production reducer and fails on extra or missing observable behavior within these bounds.

- [Queue mapping and replay](../../formal/factory/queue-refinement.md) covers 28,270 representative states and 154,817 steps. The checker decomposes atomic refill into legal reservations and checks that compatible capacity is used. It keeps the ready order, backoff and recovery barriers when identifying states.
- [Delivery mapping and replay](../../formal/factory/delivery-refinement.md) compares both directions across 1,584 stable states and 2,968 observable edges. The provider supplies the authoritative conditional ref and merge guards.
- [Admission](../../formal/factory/Admission.tla) specifies exact dispatch order for two waiting planners. The older issue has a larger ID. TLC enumerates both priorities, zero through three waiting intervals with strict priority, global and local limits zero through two and a shared-resource conflict flag. Each vector is replayed by holding capacity, agreeing to both issues and restoring capacity in Rust. This narrows the reservation choices permitted by Queue.
- [RoleDispatch](../../formal/factory/RoleDispatch.tla) explores a task of each of five kinds, with an initial attempt and two retries. Each generation can be reserved, sent or stopped. Duplicate and stale sends and stops cannot change ownership. The [Rust comparison](../../tools/dev-cli/examples/verify_factory/roles.rs) checks the role on each launch, one live claim, retry parent IDs, stale stop handling and exhaustion. Planning maps to Planner, Code and Check to Worker, Review to Inspector and Integration to Integrator. Foreman never receives a task. The comparison covers role selection independently of the service's graph requirements and the provider's actual model availability.
- [Kani](../../tools/dev-cli/factory-kani.md) checks production admission predicates directly. [Mutation tests](../../tools/dev-cli/factory-mutations.md) inject seventeen production defects, including an over-admission that must produce a TLC mismatch. [SQLite checks](../../tools/dev-cli/factory-invariants.md) quarantine unsafe proposals before they become visible. [Two real local jobs](../../tools/dev-cli/factory-smoke.md) exercise restart and artifact handoff.

These results are bounded. They do not prove arbitrary Rust executions equivalent to the models, fairness, provider honesty or independence of every hidden field. A new scheduling feature must extend the relevant model, projection, generated inputs and negative controls together. Stuttering is allowed. Deadlock freedom is outside these checks.

## Codex App Server upgrades

Treat the local Codex executable, its protocol, the two TLA+ models and the
Rust adapter as one compatibility contract. CI exercises both the stdio
client and the service's loopback WebSocket. Both check the version in the
initialize response before issuing a turn. CI installs the exact
[version](../../tools/dev-cli/src/factory/codex/CODEX_VERSION) and checks the
[protocol digest](../../formal/factory/CODEX_SCHEMA_SHA256). Never float the
version, silently downgrade, or use transcript text as a fallback.

| App Server evidence | Model and Rust responsibility |
| --- | --- |
| Version, request IDs, transport errors, approval and completion notifications | [Client](../../tools/dev-cli/src/factory/codex/client.rs) and [Socket](../../tools/dev-cli/src/factory/codex/socket.rs) check the handshake and framing. Events prompt reads. They cannot authorize terminal reports. |
| Fresh thread/read with includeTurns, thread and latest turn IDs, thread flags, turn status and error, item completeness and final answer | [CodexRead](../../formal/factory/CodexRead.tla) and [classifier](../../tools/dev-cli/src/factory/codex/snapshot.rs) distinguish Running, Attention, Uncertain, Submitted and Blocked. |
| Current assignment, classified result and independent confirmation of stop | [CodexSignals](../../formal/factory/CodexSignals.tla) and [report gate](../../tools/dev-cli/src/factory/codex/mod.rs) keep uncertain ownership reserved. Submitted moves to Checking. Blocked requires explicit resolution. |

Use this checklist for every version change, including patches.

1. Compare both generated schemas and Codex release notes. Inspect new or
   changed lifecycle states, request methods, enum values, optional fields,
   defaults, history completeness and notification ordering. Record the old
   and new versions and the effect of each change in the PR.
2. Map every relevant state into the tables above. Update the TLA+ domains,
   decision rules and invariants first, then the Rust client, classifier,
   [TLC input translator](../../tools/dev-cli/examples/verify_factory/codex.rs)
   and regression fixtures together. If semantics are unchanged, document
   why the current abstraction covers the new version. Unrecognized or
   contradictory evidence must keep ownership unresolved. No model inference.
3. Review the [service observer](../../tools/dev-cli/src/factory/service/observe.rs), role prompts, planner and evidence schemas, thread resume settings, idle and tool status checks, and token usage counters. Check whether the service can still rely on a dedicated App Server for turn ownership. Review the reservation and role mapping whenever task kinds change.
4. Exercise both outcomes, partial history, stale and duplicate messages,
   failures, approval waits and lost connections. Include any newly observed
   cases. Check recovery of in-flight assignments across the upgrade. Keep
   the previous qualified worker available until those claims are resolved.
5. Set the reviewed version and schema digest together. Run the pinned
   loopback tests below, every command in the TLC section and repository
   validation. Review any changed coverage counts. Update the contract
   revision only after reviewing the diff and rerun the contract test.
   Include results in the PR. Revert the pin if compatibility cannot be shown.

Run from the repository root with a trusted candidate executable. Generate
both schema trees in fresh directories outside the checkout.

```sh
work=$(mktemp -d)
version=$(cat tools/dev-cli/src/factory/codex/CODEX_VERSION)
npm install --prefix "$work/pin" --ignore-scripts --no-save --no-fund --no-audit "@openai/codex@$version"
"$work/pin/node_modules/.bin/codex" app-server generate-json-schema --out "$work/base"
codex --version
codex app-server generate-json-schema --out "$work/candidate"
diff -ru "$work/base" "$work/candidate"
shasum -a 256 "$work/candidate/codex_app_server_protocol.schemas.json"
# After reviewing the diff and updating the pins
cargo test --locked -p dev-cli --test codex_signals -- --ignored
cargo test --locked -p dev-cli --test factory_service -- --ignored
npm run validate
```

The [transport smoke](../../tools/dev-cli/tests/codex_signals.rs) uses real
Codex and scripted local Responses with no credentials. Always mock below
App Server in CI. Keep the pinned executable, Rust client, scheduler and
SQLite real. Check the outbound prompt and schema, both transcript roles and
content, restart, retained claims, final task states and replay. An HTTP 403
must yield systemError and a failed turn, retain ownership and schedule a read.

The [service tests](../../tools/dev-cli/tests/factory_service.rs) run the real
`factory-service` binary and pinned App Server on loopback. They replace only
the Responses endpoint with scripted events. The four cases check planning,
worker routing, effective instructions, evidence schemas, outcomes and replay.
One kills the service after two worker bindings commit. The App Server finishes
both turns offline. Restart recovers the same assignments and releases both
claims. Missing token notifications leave totals unknown. A separate crash
loses a binding and tests recovery from the exact provider input.

The five-turn case records a worker checkpoint, kills the service during the
continuation, then finishes the turn while the scheduler is offline. After
restart the dependent check receives both verified endpoint observations.
The issue reaches `Verified` without a PR, retries, repairs or foreman questions.
These tests use no live model, GitHub writes or OS-level process fencing.

CI also runs the synthetic simulator broker against an unattended batch and
checks that expired, failed and stale guest journeys provide no acceptance
credit. The guest result is simulated. Run these cases with
`cargo test --locked -p dev-cli --lib factory::service::batch:: -- --ignored --test-threads=1`.

The 2,880 modeled reads and 312 report observations exercise finite projections. They assume
trusted responses and accurate stop evidence. They cannot prove arbitrary
JSON, the process supervisor or OpenAI service behavior. See the
[supervisor contract](../../tools/dev-cli/factory-codex.md) before activation.

## Prevent accidental drift

The [contract test](../../tools/dev-cli/tests/factory_contract.rs) exhaustively matches protocol enums and checks their names against [Contract.tla](../../formal/factory/Contract.tla). The test also rejects symlinks and missing source paths. Changes to protocol variants require corresponding declarations in the model. For behavior changes, review the affected transitions, replay mappings and negative controls. Refactors and unrelated manifest edits no longer require a shared checksum update.

The [GitHub ruleset](../../.github/main-ruleset.json) is an installation template. Checking it in has no effect on server settings. An administrator with repository administration write access can apply it once after checking for existing rules. It requires PRs and five up-to-date GitHub Actions checks on main. Keep the ruleset and job names synchronized. Integration requires the same five checks and review protections. With “Require branches to be up to date” off for integration, a clean PR keeps its head checks and worker QA as integration advances. The host re-reads protection, mergeability and the actual Git refs before merging. Conflicts and changed issue heads still require repair.

```sh
gh api repos/carterbs/brad-os/rules/branches/main
gh api --method POST repos/carterbs/brad-os/rulesets --input .github/main-ruleset.json
gh api repos/carterbs/brad-os/rules/branches/main
```

### Safety properties

1. Every issue references an authorized agreement. Each accepted graph is acyclic. A launch records the satisfied prerequisite revisions at dispatch.
2. At most one live claim per task and slot. Unknown owners retain capacity. No admission exceeds the effective limit at admission time.
3. At most one external worker per task given provider idempotency or no resend on unknown outcome. Include a negative test in which a lost receipt and blind resend violate this property.
4. A stale generation cannot mutate current artifacts, authorize a merge or retire a new claim. Cancellation prevents later unsent launches and drains outstanding work.
5. Every visible effect has a committed cause. Replaying the same inputs produces the same ordered decisions. Duplicate receipts never increment counters twice.
6. Updates preserve the expected parent. A merge requires evidence for the accepted revision. At most one verified PR merge counts per issue.
7. Release boundaries advance monotonically along verified main history. The uploaded build corresponds to the frozen, tested revision. No availability event precedes tester access.

### Progress assumptions

Assume fair scheduling of the executor, eventual delivery or definitive provider lookup, available compatible capacity, finite worker duration and a stable approved policy. After the priority scheduling upgrade, each stopped worker releases its claim after reconciliation. Available slots go to the highest priority compatible work, in readiness order within equal priority. A lower priority task can wait indefinitely while urgent work continues. If a provider can disappear forever, safe automatic retry and guaranteed progress cannot both be promised. Require a durable escalation to Dot and preserve the unresolved claim.

## Implementation acceptance scenarios

Use a controlled clock and deterministic fake runtime. Check invariants after every transition, shrink failing traces and preserve each minimal counterexample as a regression. Compare decisions from shuffled storage iteration and replay across a restart.

| Scenario | Required observation |
| --- | --- |
| Proposal repeated, no agreement | Zero issues and launches. A repeated authenticated agreement creates one issue and one planning task. |
| Cycle, unknown predecessor, duplicate key or unauthorized runner | Entire plan rejected. No partial dispatch. |
| Two SQLite connections race for the last slot | Exactly one committed claim. Losing writer recomputes after version change. |
| Five occupied slots, one verified completion | One eligible replacement starts without waiting for the other four. Unknown stop frees none. |
| Old low-priority task competes with a stream of new urgent work | Urgent work wins. Equal priorities are ordered by readiness. |
| Crash before commit, after commit, after send or before receipt persistence | Roll back uncommitted changes. Recover pending effects. Reconcile ambiguous launches without duplicates. |
| Timeout followed by late success and repeated callback | One outcome and one usage record. Never release a newer generation. |
| Two confirmed execution failures then success | Three attempts on the same model under the example policy. Third failure instead blocks and alerts Dot. |
| Failed test or review | Feedback returns to the implementer. No transient retry charged. Invalidated dependents wait. |
| Two workers publish from one base | One ref update wins. The other refreshes its candidate. No lost commit. |
| New head after review or uncertain merge receipt | Stale checks cannot authorize merge. Reconcile PR before resubmission. |
| Count, idle and manual triggers race | One frozen batch. Subsequent merges excluded. Retry or restart preserves membership. |
| Build accepted for processing, tester access delayed | No availability event until confirmed. Failed QA cannot advance the cursor. |
| Missed webhook, duplicate delivery or expired subscription | Durable backlog, replay without skipping gaps, one logical notification per release. |
| Usage unavailable or cumulative over resume | Missing costs stay unknown. Only measured deltas are counted. |

Use temporary Git repositories, real SQLite transactions, synthetic data and controlled process termination. Keep model calls, personal data and live distribution out of deterministic CI. Separately certify each adapter against its claimed capabilities before enabling it. Follow the repository's [workflow and coverage rules](../conventions/workflow.md).


### Same-base Integrator prompt rotation

`PromptRotation.tla` abstracts the offline operator transaction in
`store/cutover.rs`. A review observes the exact predecessor pin, authorized
one-prompt scope, quiescence and replay-verified rollback copy without making
a write. Approval and concurrent-state checks gate the private SQLite CAS.
The policy/protection and projection checks following that provisional CAS
must pass before the successor is visible. Rejected attempts (including a
retry once the successor is already installed) preserve the observable pin
and replayed state. Historical trust identity and delivery base stay unchanged.
The verified backup and matching prior deployment files remain the external
rollback boundary once the transaction commits, before accepting any new
ingress.

The Rust tests exercise both review and apply, stale approval, an unrelated
role change, a differing rollback image and post-CAS protection drift with
the real store. Separate reconciliation tests verify historical replay under
the old pin and refusal of stale live authorization. The TLC configuration
pins 112 reachable abstract states; `UnsafePromptRotation` must exhibit a
counterexample if the post-CAS protection check is made advisory. This model
does not prove private host access, process ownership or GitHub assertions;
the operator must supply those observations at rollout.

### Bounded ownership uncertainty

[OwnershipDeadline](../../formal/factory/OwnershipDeadline.tla) models a supervisor check with elapsed time. At the first check at or after 120 seconds of continuous uncertainty, an Unknown assignment becomes Escalated and retains its slot. The timeline starts with the first ownership loss after the last confirmed start. Repeated unknown reads and restarts cannot postpone the deadline. A confirmed running observation clears the escalation. A confirmed stop allows reuse of the slot. The clock requires a functioning supervisor. A suspended Mac or blocked provider read can delay the next check. MissedDeadline removes escalation and must fail the deadline invariant.

[StopRecovery](../../formal/factory/StopRecovery.tla) starts with a possible missing, stale or partial report. It assumes the provider eventually returns a stable, complete result and that the executor continues checking. Under those assumptions, even an escalated worker with a timer in its history must eventually release its slot. MissedTimer reproduces a permanently reserved slot when the executor ignores a completed timer. The executor regression uses two actual protocol reads over a test connection, including a second observation with an active command, and replays the resulting database history. Two matching quiet reads and a missing or unusable answer yield a bounded retry for read-only work and a blocker for possible writers. A provider safety failure on a bound verification requires two matching full failed observations, no outstanding tools, and an idle or unloaded thread. It becomes a blocker without automatic retry. Generic errors, incomplete snapshots and live operations cannot establish that proof. LegacyStop uses the original signal mapping and must fail the progress property. These bounded checks assume a fair supervisor and do not prove that an external provider always becomes reachable.

### Executor progress and failure evidence

The five-slot ObserverProgress model checks peer progress after reconnection.
FloorProgress composes a three-slot cohort with an outage and watchdog.
NoDeadlock requires an enabled internal step even if the provider never
returns. Temporal checks additionally require that recovery runs, readable
peers get observed after the provider recovers, and outstanding work eventually
advances or triggers an alarm. The model assumes a functioning clock, a fair
supervisor, and opportunities for the executor to complete passes. A permanent
outage can prevent a delivery. No timeout proves a worker has stopped.

FaultRecovery covers local and shared faults, cooldown, probes and recovery.
The verifier compares all 24 decision inputs with the Rust executor policy.
FailureJournal checks two committed faults, recovery, repeated restarts,
disconnects and one-record pages. The invariant compares the readable history
with an independent sequence of observed faults. Catch-up assumes a reader
that continues polling after reconnect. The negative cases remove the
watchdog, suppress visibility, allow unsafe admission, freeze retry, drop a
failure or erase it on recovery. Each must fail for its specified reason.

The executor writes operational events to project.health.sqlite beside
project.db. Preserve both files when moving a deployment. The operational
journal never authorizes a mutation. An incident and its active state commit
together. Recovery appends a separate record. The scheduler's existing inbox
retains rejected inputs and worker or receipt failures. The foreman can call
live_list_failures with after and scheduler_after set to zero and advance each
cursor independently. Missing telemetry raises attention. Storage loss or
a process failure before detection or commit can leave only the missing
heartbeat as evidence. Raw payloads and credentials stay out of the projection.

An exhausted size budget goes directly to isolation. Three consecutive
transient failures trigger a 30-second probe interval. A shared failure
gates launches while an affected worker retains its claim. Read-only checks
continue. Watchdog deadlines are independent of worker run time. A completed
executor pass updates the heartbeat at five-second intervals. At 120 seconds
without a heartbeat the dashboard and MCP report a stall. At 300 seconds
without a completed pass the live executor exits so launchd can reopen and
reconcile the existing journal. Thirty minutes without a newly accepted plan, source, task, PR, gate or delivery
raises a throughput warning while work is pending. Separate claim, merge and
input clocks expose stalled work even while peers advance. Verified results
count as evidence delivery and clear the issue timer. They do not increment
the protected merge count. A warning never kills a worker.

## Worker QA

[WorkerQA](../../formal/factory/WorkerQA.tla) explores two simultaneous leases, testing, integration progression, freeze, evidence and promotion. The positive configuration reaches 111 distinct states from 423 generated states. StaleQA removes the freshness guard and must violate Safety with tip 2 promoted using evidence frozen at 1. The model specifies the promotion obligation. Local verification alone cannot enforce a remote merge. See the [deployment limits](worker-qa.md).

QaRepair models the bounded source, test, regression and evidence inputs used by
the production repair decision. Its positive configuration reaches 192 distinct
states. UnsafeQaRepair keeps the negative control that must violate Safe on the
first observation transition; the Rust comparison checks each positive
projection against the production reducer.

## Progress with a slow peer

RefillProgress checks an ongoing stream of approved, independent, compatible
work. With two guests, one peer can run forever. An unrelated disputed
publication is excluded from the available stream. The current item is
replaceable only after authoritative confirmation. A parity bit toggles
only on confirmation. TLC must visit both values repeatedly forever and
the gap between confirmations must stay below the failure threshold.

The environment may delay each response independently for up to two
abstract intervals, fail one worker attempt and advance integration once
per item, even immediately before merge. A remote write requires readback.
Assume one accessible guest, stable authority, clean reconciliation and a
viable candidate whose QA and protected CI can pass. One tick represents
a control pass or a waiting interval for the current dependency. Elapsed
time advances even if the controller spins. The only fairness assumption
is that ticks continue. There is no fairness assumption on selecting an
issue, refreshing it, sending a merge or recording its receipt.

For delay D the budget is 5 internal ticks plus 12 responses of at most
D + 1 ticks each. With D = 2 the next confirmed merge must occur within
41 ticks. The positive run explores 7,296 distinct states. SerialRefill
must fail recurring delivery while the heartbeat continues. StrandRefill
and ForgetRefill must fail the gap bound during refresh and readback.
A transient failure, an observed worker, a warning or a successful CI check
cannot reset the gap.

The Rust regression workers_share_guest_capacity_only_during_qa tests selection
with an active peer, unrelated gate, same-issue effect, reduced capacity,
a stopped handoff and exclusive resources. The model abstracts successful
work and transport, not a measured service-level target. No minutes-per-PR
claim follows from these intervals. Real wall-clock bounds need measured
worker, VM, provider and CI response limits and traces against the service.
Permanent outage, conflicting edits and decisions outside approved scope
require separate escalation. Live acceptance still requires five observed
protected merges without manual selection.

## Unattended lifecycle acceptance

Run the [batch](../../tools/dev-cli/src/factory/service/batch.rs) in an isolated checkout with Node 22, Git and loopback enabled.

```sh
scripts/factory-worker-test cargo test --locked -p dev-cli --lib factory::service::batch:: -- --include-ignored --nocapture
```

The service opens its real SQLite store. A scripted WebSocket peer answers worker turns. Git supplies disposable refs, commit trees, ancestry, conflicting changes and actual merges. GitHub responses, branch protection, hosted check results and the clock are fixtures. The native variant uses the client subprocess, lease and broker with a synthetic guest. The separate [real guest canary](worker-qa.md#guest-keychain-regression) checks actual simulator behavior.

The test requires nine protected merge receipts and one verified evidence delivery, exact criterion coverage, a consumed cross-issue output, no duplicate turns or writes, no operator events and successful journal replay. One additional peer remains active. Faults include losing a launch reply across restart, losing PR and merge responses, CI failure, conflict, a base moving at write time and private continuation. The negative control withholds one merge receipt while passes continue. Nine issues must finish and the missing merge must raise its own alarm. A separate pinned App Server test exercises the actual gateway with scripted model responses.

[LifecycleProgress](../../formal/factory/LifecycleProgress.tla) explores 608 distinct states from 1,138 generated states to depth 51. It checks one producer and a downstream verification task under fair service passes and eventual authoritative reads. The model bounds the crash, repair and base drift. MissedDependencyWake removes only the wake and must produce a temporal counterexample. This model and the service batch establish conditional progress under the modeled failures. Live throughput still requires observation on the deployed build.

## Executor progress and its limits

ExecutorProgress checks a finite cohort of two approved independent items. One
guest may be occupied indefinitely. After restart at least one abandoned slot
must eventually be confirmed stopped and disposable, with at most one failed
cleanup. The model permits a competing merge per item after validation.
The external QA and protected publication steps abstract successful responses
for viable work. A fair clock cannot force either remote service to succeed.
Orphan and Stale must fail with temporal counterexamples. The verifier checks
the compare outcomes against the Rust selector using simulated GitHub replies.

For legacy plans the service permits at most three automatic read-only preflights per task and
revision. A changed base requires fresh validation. Ownership changes,
uncertain writes and holds remain fenced. The health journal tracks unmerged
age for each active issue independently. Thirty minutes without a merge
raises a delivery warning, even if runs stop and restart. This is an
investigation threshold, not a delivery deadline.

For a no-write journal replay set FACTORY_REPLAY_DB to the journal path and
FACTORY_EXPECT_ISSUE to the expected assignment. FACTORY_REPLAY_SEQ optionally
selects an accepted inbox checkpoint. FACTORY_REPLAY_QUESTION optionally
isolates one stopped question for a fault reproduction. GitHub observations
are current. A filtered replay cannot establish global scheduling order.

```sh
cargo test --locked -p dev-cli --lib replay_journal_without_writes -- --ignored --nocapture
```

## Worker admission and VM capacity

WorkerPool starts five independent eligible jobs under a fair scheduling
clock. Each tick represents a successful admission opportunity while worker
capacity remains. At most two tests may be active. CoupledPool restores the
old two-worker limit and must violate eventual full admission. This property
covers dispatch only. It makes no claim about completion when a guest stays
busy forever. The Rust test drives the selector through all five worker
occupancies, plus reduced capacity and resource conflicts.

## Simulated delivery and conflict recovery

Run `cargo test -p dev-cli --lib factory::simulation -- --nocapture`. The test supplies worker and GitHub responses to the production scheduler. One worker stays missing and one task requires an owner. The simulation checks progress for 100 independent tasks, including retries, failed checks, changes to the base and lost publication responses. A smaller run checks durable dispatch and replay. Merge requests enter the queue after the required evidence is accepted. The executor claims them in insertion order. A changed base requires a new check. These tests cannot prove product correctness or external availability.

The first runtime restart after this upgrade records strict priority in the journal. Earlier records replay with the historic aging rule. A recovery assessment identifies its own active run separately from the stopped worker. The owner has approved bounded automatic conflict resolution. Only a confirmed stopped assignment with a single eligible Code task and a known shared branch can enter this path. An earlier unrecorded tip must match a stopped ancestor's task ref and parent. The worker tests both behaviors and pushes only the proposal to its unique task branch. The held-issue host verifies the merge parents, approved paths against Git's conflict result and integration, tree, test record, log digest, protected base and remote refs. The conditional issue update preserves history and requires readback. Ordinary task pushes remain single-parent. Downstream review, protected checks and release holds still apply. Conflicting intent, broader scope and uncertain ownership must remain blocked.
