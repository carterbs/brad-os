# Verification plan for the Rust scheduler

This is a test specification. The [Rust implementation](../../tools/dev-cli/src/factory) includes bounded exhaustive models, property tests and SQLite recovery tests. The models establish finite safety results only. The goal is to test the same [contract](scheduler.md) at three levels.

## Reproduce the TLC verification

Run these commands from the checkout root with Java 21 and Rust stable. The [verification runner](../../tools/dev-cli/examples/verify_factory.rs) verifies the SHA-256 of the official v1.7.4 release before executing TLC. The [CI workflow](../../.github/workflows/ci.yml) runs the same checks on pull requests to main.

```sh
curl -fsSL https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar -o /tmp/tla2tools.jar
cargo test --locked -p dev-cli --test factory_contract
cargo run --locked -p dev-cli --example verify_factory -- /tmp/tla2tools.jar /tmp/admission.dump
cargo run --locked -p dev-cli --example factory_mutations -- /tmp/admission.dump
export PROPTEST_RNG_SEED=6182026
cargo test --locked -p dev-cli --lib factory
cargo test --locked -p dev-cli --test factory_scheduler
```

TLC 2.19 (5a47802), OpenJDK 21.0.13, breadth-first exploration with one worker, seed 42 and fingerprint polynomial 0 produced the following results. Each positive search exhausted its queue. A changed reachable count requires reviewing the state space and updating the runner.

| Configuration | Generated | Distinct | Depth | Result |
| --- | ---: | ---: | ---: | --- |
| Admission | 2,304 | 1,152 | 1 | Exact launch order matched |
| CodexRead | 5,760 | 2,880 | 1 | Production classifier matched |
| CodexSignals | 8,217 | 316 | 7 | Stop gate matched |
| Queue0 | 89 | 32 | 8 | Safety and OneWorker passed |
| Queue1 | 24,769 | 3,744 | 38 | Safety and OneWorker passed |
| Queue2 | 100,617 | 13,728 | 38 | Safety and OneWorker passed |
| Delivery | 11,537 | 1,888 | 23 | Safety passed |

[Queue](../../formal/factory/Queue.tla) has two issues, three tasks, a fixed A → B dependency, one retry and zero through two slots. Pending and Sent represent the two durable outbox stages. The provider moves independently during coordinator downtime. An uncertain launch remains Sent until observed. Stale and duplicate receipts leave state unchanged. The three reachable counts match the independent [Rust model](../../tools/dev-cli/src/factory/model.rs).

[Blind](../../formal/factory/Blind.cfg) deliberately permits unsafe resend at capacity one. TLC returned invariant exit code 12 for OneWorker. The shortest counterexample agrees to issue 1, accepts its plan, reserves A, sends the launch, starts A remotely without acknowledging it and resends blindly. State 7 has one claim and two external workers. CI requires this failure and prints the trace. A tool failure or a passing negative control fails CI.

[Delivery](../../formal/factory/Delivery.tla) permits two patch revisions on each of two issue branches and a batch threshold of two. A branch position represents a commit. The model retains parent witnesses, stale head and base evidence, first-parent order, frozen and tested revisions, uploads and tester access. Demand and quiet expiry share one early trigger. This model retains more history than the Rust abstraction, so their state counts differ.

## Compare production behavior with TLA+

The verification runner reads TLC exports, calls the production reducer and fails on extra or missing observable behavior within these bounds.

- [Queue mapping and replay](../../formal/factory/queue-refinement.md) covers 28,270 representative states and 154,817 steps. The checker decomposes atomic refill into legal reservations and checks that compatible capacity is used. It keeps the ready order, backoff and recovery barriers when identifying states.
- [Delivery mapping and replay](../../formal/factory/delivery-refinement.md) compares both directions across 1,584 stable states and 2,968 observable edges. The provider supplies the authoritative conditional ref and merge guards.
- [Admission](../../formal/factory/Admission.tla) specifies exact dispatch order for two waiting planners. The older issue has a larger ID. TLC enumerates both priorities, zero through three aging intervals, global and local limits zero through two and a shared-resource conflict flag. Each vector is replayed by holding capacity, agreeing to both issues and restoring capacity in Rust. This narrows the reservation choices permitted by Queue.
- [Kani](../../tools/dev-cli/factory-kani.md) checks production admission predicates directly. [Mutation tests](../../tools/dev-cli/factory-mutations.md) inject six production defects, including an over-admission that must produce a TLC mismatch. [SQLite checks](../../tools/dev-cli/factory-invariants.md) quarantine unsafe proposals before they become visible. [Two real local jobs](../../tools/dev-cli/factory-smoke.md) exercise restart and artifact handoff.

These results are bounded. They do not prove arbitrary Rust executions equivalent to the models, fairness, provider honesty or independence of every hidden field. A new scheduling feature must extend the relevant model, projection, generated inputs and negative controls together. Stuttering is allowed. Deadlock freedom is outside these checks.

## Codex App Server upgrades

Treat the local Codex executable, its protocol, the two TLA+ models and the
Rust adapter as one compatibility contract. The only qualified transport here
is local App Server stdio. The production client checks the version in the
connection's initialize response before issuing a turn. CI installs the exact
[version](../../tools/dev-cli/src/factory/codex/CODEX_VERSION) and checks the
[protocol digest](../../formal/factory/CODEX_SCHEMA_SHA256). Never float the
version, silently downgrade, or use transcript text as a fallback.

| App Server evidence | Model and Rust responsibility |
| --- | --- |
| Version, request IDs, transport errors, approval and completion notifications | [Client](../../tools/dev-cli/src/factory/codex/client.rs) checks the handshake and framing. Events prompt reads. They cannot authorize terminal reports. |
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
3. Exercise both outcomes, partial history, stale and duplicate messages,
   failures, approval waits and lost connections. Include any newly observed
   cases. Check recovery of in-flight assignments across the upgrade. Keep
   the previous qualified worker available until those claims are resolved.
4. Set the reviewed version and schema digest together. Run the pinned
   loopback smoke below, every command in the TLC section and repository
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
npm run validate
```

The [transport smoke](../../tools/dev-cli/tests/codex_signals.rs) uses real
Codex and scripted local Responses with no credentials. Always mock below
App Server in CI. Keep the pinned executable, Rust client, scheduler and
SQLite real. Check the outbound prompt and schema, both transcript roles and
content, restart, retained claims, final task states and replay. An HTTP 403
must yield systemError and a failed turn, retain ownership and schedule a read.
The 2,880 modeled
reads and 312 report observations exercise finite projections. They assume
trusted responses and accurate stop evidence. They cannot prove arbitrary
JSON, the process supervisor or OpenAI service behavior. See the
[supervisor contract](../../tools/dev-cli/factory-codex.md) before activation.

## Prevent accidental drift

The [contract test](../../tools/dev-cli/tests/factory_contract.rs) exhaustively matches protocol enums and checks their names against [Contract.tla](../../formal/factory/Contract.tla). Revision binds the scheduler sources, formal models, verification code, CLI and CI policy to a SHA-256 digest. A changed file under those paths requires a contract review even for a refactor. Inspect the changed inputs, review the model and run the verification suite before recording the digest reported by the contract test. Never update a digest or a coverage count just to make a failure disappear. This detects source changes. It cannot prevent someone with control over the verifier or workflow from weakening it.

The [GitHub ruleset](../../.github/main-ruleset.json) is an installation template. Checking it in has no effect on server settings. An administrator with repository administration write access can apply it once after checking for existing rules. It requires PRs and five up-to-date GitHub Actions checks on main. Keep the ruleset and job names synchronized.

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

Assume fair scheduling of the executor, eventual delivery or definitive provider lookup, available compatible capacity, finite worker duration and a stable approved policy. Under these assumptions a continuously eligible task eventually runs, each stopped worker releases its claim after reconciliation and a due batch eventually starts. If a provider can disappear forever, safe automatic retry and guaranteed progress cannot both be promised. Require a durable escalation to Dot and preserve the unresolved claim.

## Implementation acceptance scenarios

Use a controlled clock and deterministic fake runtime. Check invariants after every transition, shrink failing traces and preserve each minimal counterexample as a regression. Compare decisions from shuffled storage iteration and replay across a restart.

| Scenario | Required observation |
| --- | --- |
| Proposal repeated, no agreement | Zero issues and launches. A repeated authenticated agreement creates one issue and one planning task. |
| Cycle, unknown predecessor, duplicate key or unauthorized runner | Entire plan rejected. No partial dispatch. |
| Two SQLite connections race for the last slot | Exactly one committed claim. Losing writer recomputes after version change. |
| Five occupied slots, one verified completion | One eligible replacement starts without waiting for the other four. Unknown stop frees none. |
| Old low-priority task competes with a stream of new urgent work | Aging eventually wins a compatible slot under the stated assumptions. |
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
