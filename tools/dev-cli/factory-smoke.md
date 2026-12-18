# Local factory smoke test

Use a Unix host with Cargo, `rustc` on PATH and a temporary directory that permits executable files. From the repository root, supply a fresh database path. The example refuses to overwrite an existing file.

```sh
directory=$(mktemp -d)
db="$directory/smoke.db"
cargo run --locked -p dev-cli --example factory_smoke -- "$db"
cargo run --locked -p dev-cli --bin factory-scheduler -- verify-replay "$db" tools/dev-cli/factory-policy.example.json
cargo run --locked -p dev-cli --bin factory-scheduler -- snapshot "$db" tools/dev-cli/factory-policy.example.json
```

A synthetic agreement and fixed planning adapter submit two dependent verification tasks through the production SQLite store and `runtime::drive_one`. The assignment labels exercise routing without model calls. The fixture's content digest pins the source.

1. The first job runs `rustc --test` in a private directory. The example drops the scheduler connection after launch, reopens the database and calls `recover`. The adapter retains the child handle across this restart. The scheduler keeps the claim until the adapter looks up the original operation and waits for exit.
2. The checker verifies the executable lists the expected test. Only after the check receipt commits can the second job copy the verified binary into a separate directory, compare SHA-256 digests and run the test. A second check verifies the result file.

Success prints `Replay verified. Both jobs satisfied. No PR required.` This evidence-only issue ends in `Verified`. The database retains the three stopped runs, including planning, with no pending effects. The smoke does not create a PR or count a merge toward release. Temporary artifacts are removed on normal exit. Keep this database separate from production. Failures exit nonzero and require a new path for a fresh run.

This exercises scheduler restart with a surviving adapter in one process. The example uses only fixed, trusted code. Its temporary directories provide workspace separation and no OS sandbox. It does not certify recovery after loss of the adapter or machine.

For a separate test with a real App Server, follow the [Codex verification instructions](factory-codex.md#verification). That test kills the service while two independent workers are running and verifies recovery from persisted session bindings.
