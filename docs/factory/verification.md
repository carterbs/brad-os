# Verification plan for the Rust scheduler

This is a test specification. The [Rust implementation](../../tools/dev-cli/src/factory) includes bounded exhaustive models, property tests and SQLite recovery tests. The models establish finite safety results only. The goal is to test the same [contract](scheduler.md) at three levels.

## Reproduce the TLC verification

Run these commands from the checkout root with Java 21 and Rust stable. The [verification runner](../../tools/dev-cli/examples/verify_factory.rs) verifies the SHA-256 of the official v1.7.4 release before executing TLC. The [CI workflow](../../.github/workflows/ci.yml) runs the same checks on pull requests to main.

```sh
curl -fsSL https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar -o /tmp/tla2tools.jar
cargo run --locked -p dev-cli --example verify_factory -- /tmp/tla2tools.jar
cargo test --locked -p dev-cli --lib factory
cargo test --locked -p dev-cli --test factory_scheduler
```

TLC 2.19 (5a47802), OpenJDK 21.0.13, breadth-first exploration with one worker, seed 42 and fingerprint polynomial 0 produced the following results. Each positive search exhausted its queue. A changed reachable count requires reviewing the state space and updating the runner.

| Configuration | Generated | Distinct | Depth | Result |
| --- | ---: | ---: | ---: | --- |
| Queue0 | 89 | 32 | 8 | Safety and OneWorker passed |
| Queue1 | 24,769 | 3,744 | 38 | Safety and OneWorker passed |
| Queue2 | 100,617 | 13,728 | 38 | Safety and OneWorker passed |
| Delivery | 11,537 | 1,888 | 23 | Safety passed |

[Queue](../../formal/factory/Queue.tla) has two issues, three tasks, a fixed A → B dependency, one retry and zero through two slots. Pending and Sent represent the two durable outbox stages. The provider moves independently during coordinator downtime. An uncertain launch remains Sent until observed. Stale and duplicate receipts leave state unchanged. The three reachable counts match the independent [Rust model](../../tools/dev-cli/src/factory/model.rs).

[Blind](../../formal/factory/Blind.cfg) deliberately permits unsafe resend at capacity one. TLC returned invariant exit code 12 for OneWorker. The shortest counterexample agrees to issue 1, accepts its plan, reserves A, sends the launch, starts A remotely without acknowledging it and resends blindly. State 7 has one claim and two external workers. CI requires this failure and prints the trace. A tool failure or a passing negative control fails CI.

[Delivery](../../formal/factory/Delivery.tla) permits two patch revisions on each of two issue branches and a batch threshold of two. A branch position represents a commit. The model retains parent witnesses, stale head and base evidence, first-parent order, frozen and tested revisions, uploads and tester access. Demand and quiet expiry share one early trigger. This model retains more history than the Rust abstraction, so their state counts differ.

These checks cover finite safety properties. They do not prove refinement of Rust or SQLite, liveness, receipt authenticity or correctness of external providers. Time, retry delays, selection order, database transactions and actual Git updates are exercised separately by the Rust tests. Stuttering is allowed and deadlock freedom is outside these checks.

## Model scope

Proposed starting point is TLA+ with TLC for protocol exploration, Rust property tests for transition traces and SQLite integration tests with fake providers. Consider Kani for bounded verification of the selection function. Record the model, exact bounds, tool versions, counterexamples and replay seeds. A finite model check covers only the explored states.

Represent the queue as a finite set of tasks with dependencies, current generation, status, claims, available slots, launch receipts and a pending outbox. Model provider-side running sessions separately from the local view. Add issue head, reviewed head, release boundary and frozen batch in a second model. Start with two issues, three tasks, two slots, two possible revisions, one retry and a batch threshold of two. Exercise each smaller capacity too.

Initial state has no claims, no pending effects and no approval. Allow steps for agree, accept plan, reserve, send, start remotely, lose response, report, cancel, stop, reconcile, crash, restart, update ref, merge, freeze and distribute. Permit delayed, repeated and reordered receipts. Crash drops volatile state only. Model a worker surviving the coordinator. Allow duplicate outbound deliveries without assuming exactly-once networking.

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
