# Checking queue refinement

Run `cargo run --release -p dev-cli --example verify_factory -- /path/to/tla2tools.jar`.
The parent verifier checks the jar digest. The queue driver exports the actual
`Queue.tla` graph for each positive configuration with TLC 2.19, fingerprint
polynomial 0, one worker and seed 42. It reads DOT states and edges, including
self-loops, and invokes the production `dev_cli::factory::decide` reducer.

| Capacity | TLC states | Rust quotient states | Compared steps | Projected stutters |
| --- | ---: | ---: | ---: | ---: |
| 0 | 32 | 8 | 16 | 4 |
| 1 | 3,744 | 4,416 | 20,869 | 10,682 |
| 2 | 13,728 | 23,846 | 133,932 | 59,830 |

## Domain and map

The fixed prefix starts empty. It agrees and plans issue 1 (A before B), then
issue 2 (independent C), through the reducer. Planning claims are hidden.
A separate worker pool stays paused through this prefix. The capacity command
enables the chosen bound and breadth-first exploration begins. All three tasks
are checks with equal priority on the same runner. The driver does not vary
planning order, policy, revisions, resources or capacities after this point.

The driver projects cancellation in progress and cancellation complete to
Cancelled. A slot is one-based with zero for no claim. Attempts are numbered
per task in run order. B must record the exact satisfied A attempt. The
environment retains a send marker per operation and tracks each remote worker
separately. A recorded start remains Confirmed through loss of connectivity.
A cancelled unsent claim remains Pending until definitive local retraction.
The simulated executor and provider can reorder sends and delay receipts.
This exercises reducer inputs independently of SQLite and transport.

For every visited state, the checker compares send, remote start, exit, lookup,
stop and cancellation availability with outgoing TLC edges. It tries disabled
cancellations and rejects unexpected acceptance. Each non-reservation move must
have a matching projected successor. A successful receipt groups submission and
immediate verification into one step. No interleaving inside that group is
explored. Failure first enters 30-second backoff and the second failure reports
a blocker to stay within the model's one retry. Ticks advance 30 seconds. Stale
terminal reports and unknown ownership are also exercised. Restart uses the
environment's unsent set. Each automatic refill must match a sequence of TLC
reservations in run order. An unfilled compatible slot fails unless backoff or
the recovery barrier applies. The checker allows deterministic choice among
legal reservations. It does not require all nondeterministic slot permutations.

State deduplication retains the projected TLC variables, relative ready order,
pending backoff and per-task recovery barriers. Absolute times, operation names,
audit text and session identifiers are hidden. Each quotient state uses its
first representative. Counts exclude the prefix and rejected probes. A failed
step reports capacity and a shortest breadth-first replay in this quotient.
The comparison establishes bounded evidence for these observations only.
It does not prove that hidden state is irrelevant for other commands, that an
external provider terminates, or that every production trace refines the model.
