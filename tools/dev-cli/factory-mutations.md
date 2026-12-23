# Scheduler mutation checks

Run from the repository root with the normal Rust toolchain.

```sh
cargo run --locked -p dev-cli --example factory_mutations
```

The example stages the current working tree's Rust sources, workspace manifests and lockfile in a temporary directory. It includes uncommitted Rust changes. Before each mutant it restages a fresh source copy from the checkout. Each staged build has a private temporary Cargo target, including when the caller configured another target directory. Child Cargo commands use `--locked --offline` after the outer invocation has resolved dependencies. CI may seed only locked registry dependency artifacts into the private target. The checkout's Cargo target never receives mutant binaries. While the over-admission mutant still exists, the runner builds and runs a clean admission comparison in the checkout against all 1,152 original TLC decisions.

The default command exercises all seventeen faults. CI runs five disjoint shards. Shard zero requires a fresh admission dump from the pinned TLC runner and tests the over-admission defect. Shards one through four divide the other sixteen faults equally. Each shard checks its designated tests against the unmodified baseline before applying faults. CI copies only locked registry dependency artifacts into the private build directory. Local packages, hard links, symbolic links and incremental caches are excluded. The clean checkout never reads the temporary build. Any failed, skipped or cancelled shard prevents the required Factory safety check from succeeding.

First all designated tests must pass on the unmodified baseline. When CI supplies an admission dump, the runner checks the original 1,152 decisions, changes 320 decisions in a synthetic copy and requires the exact expected failure. It then edits one production expression at a time and runs the designated test; the next mutant starts from a freshly staged source copy. The following observations must detect the corresponding faults.

| Injected fault | Expected observation in the correct implementation |
| --- | --- |
| Accept evidence from a different source | A valid commit ID cannot substitute for the assigned source. |
| Leave an evidence consumer waiting for a PR | Verified evidence wakes the consuming issue without a PR. |
| Lose a checkpoint during assignment | A continued run identifies the preceding turn that saved its progress. |
| Strand a completed worker after a timer | A completed timer releases the escalated writer only after two quiet reads. |
| Reclaim a running guest disk | A disk is reclaimed only after the provider confirms the guest stopped. |
| Reuse a guest receipt after changing the pool | A changed pool or unrelated journey cannot qualify the guest receipt. |
| Adopt after a ref moves | A changed second observation prevents a receipt. |
| Accept Codex submission before independent stop evidence | The claim remains reserved until a fresh post-stop read. |
| Increase recorded runner capacity by one | The planner waits when the only approved runner is paused. |
| Treat unknown ownership as a confirmed stop | Five occupied slots leave the sixth issue waiting. |
| Drop the launch effect after reservation | Promoting a proposal produces a pending planning launch. |
| Accept a missing task generation during merge | The evidence gate rejects an empty set of verified attempts. |
| Advance distribution on processing | The boundary stays at the previous release until tester access. |
| Ignore a stricter main reviewer policy | One integration approval cannot match two required main approvals. |
| Skip CI bootstrap ancestry | An unproven main tip is rejected. |
| Allow divergent integration | A nonancestor comparison fails. |
| Ignore the second observation | A race after the staged pin update causes rollback. |

A mutant counts as killed only when its exact test fails at the designated assertion. A surviving mutant, missing test, changed or ambiguous source anchor, compiler error, unexpected panic or infrastructure failure fails the check. When refactoring the targeted code or tests, update the corresponding source and assertion snippets in `examples/factory_mutations.rs` and verify the baseline and each kill again.

These checks establish sensitivity to seventeen specific defects. They do not quantify mutation coverage across the entire scheduler.

CI also supplies the admission decision dump emitted by the [refinement runner](examples/verify_factory.rs). The unmodified scheduler must match all 1,152 decisions. In the isolated over-admission build the very same comparison must fail with a TLC counterexample. For example, with two equally ranked tasks, one global slot and zero runner slots, TLC schedules neither. The faulty implementation launches issue 2.
