# Verifying scheduler admission

From the repository root on Linux x86-64, use Rustup and Cargo to install the verifier. The first setup downloads the Kani bundle and the Rust toolchain matching its compiler.

```sh
cargo install --locked --version 0.68.0 kani-verifier
kani setup
kani tools/dev-cli/src/factory/admission_kani.rs --output-format terse
PROPTEST_RNG_SEED=6182026 cargo test -p dev-cli --lib factory::queue
```

The standalone harness and the queue import the same [admission functions](src/factory/admission.rs). No provider calls or database access are required. Kani 0.68.0 with CBMC 6.11.0 and Rust nightly-2026-08-21 verified all three harnesses on x86-64 Linux. The first-fit loop uses an unwind bound of six with unwinding assertions enabled.

| Harness | Symbolic inputs | Proven property |
| --- | --- | --- |
| First fit | Every occupancy mask on five slots, capacity 0 through 5, both task and resource conflict flags | A reservation exists exactly when both conflicts are absent and total live claims are below capacity. It chooses the lowest available in-range slot, preserves every live claim and stays within capacity, including after a reduction. |
| Runner eligibility | All unsigned machine-width counts and 32-bit limits, all model and effort compatibility flags | An approved reservation increments occupancy without overflow and fits the limit. A compatible candidate is refused only at or above the limit. |
| Aging | Priorities P0 through P3 and all pairs of unsigned 64-bit timestamps, with interval 60 | Rank never worsens relative to base, backward time grants no age, and rank reaches zero exactly at the required wait or later. |

The harness treats occupancy, conflicts and compatibility as facts supplied by the scheduler. Property tests exercise their construction in the production reducer. The trace test generates 96 cases of 1–64 steps over two issues with dependent tasks and a shared simulator. It checks ownership, immutable terminal outcomes, exclusive claims, capacity at admission and current dependency evidence after each step. The seed above allows replay with the locked dependency versions. Preserve minimized failures as regression tests.

These checks cover local safety. Eventual progress still depends on the assumptions in the [verification plan](../../docs/factory/verification.md), including definitive provider observations and fair execution.
