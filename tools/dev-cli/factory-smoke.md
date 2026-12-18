# Local factory smoke test

Use a Unix host with Cargo, `rustc` on PATH and a temporary directory that permits executable files. From the repository root, supply a fresh database path. The example refuses to overwrite an existing file.

```sh
directory=$(mktemp -d)
db="$directory/smoke.db"
cargo run -p dev-cli --example factory_smoke -- "$db"
cargo run -p dev-cli --bin factory-scheduler -- verify-replay "$db" tools/dev-cli/factory-policy.example.json
cargo run -p dev-cli --bin factory-scheduler -- snapshot "$db" tools/dev-cli/factory-policy.example.json
```

A synthetic agreement and fixed planning adapter submit two dependent verification tasks through the production SQLite store and `runtime::drive_one`. The assignment labels exercise routing without model calls. The fixture's content digest pins the source.

1. The first job runs `rustc --test` in a private directory. The example drops the scheduler connection after launch, reopens the database and calls `recover`. The adapter retains the child handle across this restart. The scheduler keeps the claim until the adapter looks up the original operation and waits for exit.
2. The checker verifies the executable lists the expected test. Only after the check receipt commits can the second job copy the verified binary into a separate directory, compare SHA-256 digests and run the test. A second check verifies the result file.

Success prints `Replay verified. Both jobs satisfied. PR pending locally.` The database retains the three stopped runs, including planning, and the unsent PR effect. No PR is created. Temporary artifacts are removed on normal exit. Keep this database separate from production. Failures exit nonzero and require a new path for a fresh run.

This exercises scheduler restart with a surviving adapter in one process. The example uses only fixed, trusted code. Its temporary directories provide workspace separation and no OS sandbox. It does not certify recovery after loss of the adapter or machine.
