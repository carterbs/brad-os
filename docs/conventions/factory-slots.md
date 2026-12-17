# Factory slots

Run the Rust CLI from the checkout root with
`cargo run --quiet --manifest-path tools/dev-cli/Cargo.toml --bin factory-slots --`
followed by a command below. All coordinators and workers on the Mac must use
the same state directory. The default is `~/.local/state/brados-factory`.
For isolated testing, put `--state-dir PATH` before the command.

| Command | Effect |
| --- | --- |
| `list` | Print reservations, coordinator owner and claimed planning hours and owners as JSON. |
| `tick TOKEN` | Acquire the persistent coordinator lock. A concurrent tick fails. |
| `end-tick TOKEN` | Release the coordinator lock owned by this token. |
| `plan-slot` | Print the current Eastern date and hour. |
| `claim-plan TOKEN` | Independently claim the current 08, 13 or 18 Eastern hour once. Prints the claimed key on success. |
| `reserve ISSUE TOKEN` | Reserve one of five slots for a positive issue number and unique run token. Duplicate issues and tokens fail. |
| `qa ISSUE TOKEN` | Mark the reservation as awaiting QA. It continues to count against capacity. |
| `release ISSUE TOKEN` | Release the matching reservation after work and required QA have ended. |

Use a fresh token for each run. Tokens accept ASCII letters, digits, dots,
underscores and hyphens. A failed command exits nonzero. State updates use a
local file lock and durable atomic replacement. Use a local filesystem and
keep the lock file in place. Do not copy state between hosts or change the
state directory for live runs.

The coordinator must verify current approval, readiness, dependencies and
blocked labels before reserving work. A dependent issue stays ineligible while
its prerequisite or required QA is unresolved. The CLI tracks capacity and
ownership and does not query GitHub. Keep a slot during blocked QA until the
run is resolved or an authorized operator stops it.

Reservations and tick locks survive crashes. There is no automatic expiry.
An authorized operator must inspect `list`, the worker process, GitHub branch
and PR, and pending QA before releasing a stale owner with its matching token.
Stop the old process first. Use `end-tick` for a stale coordinator. A claimed
planning hour remains recorded after a crash to prevent duplicate planning;
reconcile existing planning activity before the next scheduled hour. If state
is corrupt, preserve it and investigate before restoring a verified copy.
