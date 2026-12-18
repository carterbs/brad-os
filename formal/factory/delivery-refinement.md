# Delivery refinement

Run `cargo run --locked -p dev-cli --example verify_factory -- /path/to/tla2tools.jar` from the repository root. The verifier checks the tool digest, then uses TLC 2.19 with one worker, seed 42 and fingerprint polynomial 0. The delivery comparison reads a fresh `-dump dot,actionlabels` export of [Delivery.tla](Delivery.tla). It checks all 1,888 parsed nodes for distinct projections.

## Scope

Two issues can each receive two distinct patches in either order. The model retains the last reviewed revision and base, the ordered main history and the verified prefix. The release threshold is two. A demand can freeze an earlier prefix. Time is fixed at zero, so idle expiration is represented by the same early freeze action as demand. Main starts at `m0`. Verified inclusion positions are `m1` and `m2`. Each build ID equals its frozen SHA.

The [driver](../../tools/dev-cli/examples/verify_factory/delivery.rs) starts from an empty production snapshot and registers the baseline. Every command goes through `dev_cli::factory::decide`. Agreement includes successful planning, publish includes submission, verification, conditional ref update and PR reconciliation. A second patch uses repair of the same code task. To reopen after review, the provider first confirms the merge did not occur. The simulated provider returns a base change for a stale guarded merge. The Rust snapshot supplies accepted issues, heads, merge positions, ledger and pending effects. The driver retains evidence from emitted merge guards and notices from actual availability events. It checks exact batch membership, SHA, build and distributed cursor.

## Comparison and replay

The [graph reader](../../tools/dev-cli/examples/verify_factory/delivery/graph.rs) collapses two committed action pairs. Confirming the second pending issue immediately freezes the batch. Observing tester access immediately records availability. Each pair must have both edges in the TLC graph. This eliminates 304 intermediate states and their interleavings. Duplicate calls and unchanged projections are stutters.

Breadth-first search keeps the first concrete witness for each stable projection. For each witness it compares the full set of observed action and successor pairs against TLC in both directions. The checked bounds give **1,584 stable states and 2,968 observable edges**. Negative probes include unauthorized agreements, a mismatched published SHA, stale verified runs, missing protection, bad first parents, premature availability, stale attempts and repeated receipts. A failure prints a shortest abstract path to the offending witness and the unexpected or missing transition. Rerunning the same command reconstructs the deterministic witnesses.

The result covers the finite action vocabulary and one representative per projection. It does not prove that every hidden concrete state has identical successors. Queued demand while busy, negative provider responses, reverts, retry, time progression, actual Git atomicity, SQLite and external delivery are outside this comparison. In particular the provider is assumed to enforce the guarded base. Separate integration and failure tests exercise those boundaries.
