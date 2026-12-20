# Factory dispatch safety checks

The local scheduler uses one SQLite database per project. Schema version 2 adds a singleton incident record. Opening a version 1 database installs this table under the immediate writer transaction. Back up the database before upgrading.

## Historical policy replay

The historical BradOS scheduler recorded a local effort expansion after inbox sequence 20 and a capacity increase after sequence 27. The [replay reader](src/factory/store/epochs.rs) recognizes only those recorded boundaries. A database without either epoch uses the existing single policy throughout. The second epoch requires the first.

For each epoch, the reader validates the singleton row, canonical prior policy and target digest. It compares every reducer response byte for byte before crossing the boundary. The fixed SHA-256 pins cover the sequence, entire replayed snapshot and both typed policies, in that order, using the factory JSON serializer. They were computed by instrumenting the previous verifier at its two independently accepted transitions. After a match only the replayed issues’ policy digests change in memory. The final snapshot, claims and outbox must still agree. This adds no migration command or writer. Never regenerate a pin from a failing journal to get past verification.

## Where checks run

`Store` checks the committed snapshot against its claims and outbox on open, before applying a fresh input and before selecting an effect. It also checks every successful proposed transition before writing any part of that decision. The verifier uses the pinned policy and graph validator. It reads the claims directly from run records and does not invoke the scheduler's selection algorithm.

- The issue, agreement, policy and canonical plan must match. A new agreement or changed intent requires an authorized command. Generation references must resolve to the correct issue, task, revision and satisfied prerequisite runs.
- Active runs must own distinct tasks, slots and exclusive resources. Uncertain and draining attempts keep their claims. The trusted policy bounds all active claims. Temporary capacity reductions apply to new admissions only. A stopped attempt needs a terminal observation and its record becomes immutable.
- Pending operations must match the assignment or evidence they address. Head changes require a publication against the prior head. A newly emitted merge requires the current gate, mandatory checks, acceptance evidence, task generations, protected base and PR identity. A completed merge requires its receipt.
- Frozen releases retain their membership. Uploads need QA for the frozen build. A later distributed boundary needs a matching tester access observation. The initial baseline is a separate trusted observation.

These checks cover local consistency. The service still relies on authenticated observations, provider lookup, verified Git history and conditional writes at the authoritative ref. A successful check cannot certify provider honesty or repair a damaged database.

## Incident handling

A malformed request, stale callback or policy rejection follows the normal rejection path. On an invariant violation the service discards the proposed transition. In the same writer transaction it retains only the incident, its journal entry and one concise Dot event. The scheduler revision, claims and effect queue stay untouched. Existing connections and reopened processes refuse fresh commands and effect claims. Previously claimed work may still be running.

Inspect `Store::incident()` locally. The returned record contains the pre-state, materialized claims, active outbox and policy. For a rejected transition it includes the exact reducer input and proposal. Keep the record private, like the database. Run `incident.replay()` in isolation and compare its error with `incident.reason`. Replay checks the recorded proposal even if the reducer has since changed. If a startup check first detects a fault, reopen the database to inspect the retained incident.

Stop executors, preserve a backup, reproduce the fault, and fix the cause. Restore a known-good database in isolation and verify its journal with `Store::verify_replay()`. Reconcile all operations since the backup before enabling dispatch. There is no automatic reset. If SQLite itself cannot commit, a durable alert cannot be guaranteed. Treat storage errors as a stop condition and inspect the host directly.

Run `cargo test -p dev-cli --lib factory::store` for the SQLite and guard tests. The tests inject a duplicate slot into a proposal, alter a persisted generation, race independent writers, and exercise successful delivery through tester access.
