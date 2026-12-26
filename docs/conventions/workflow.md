# Workflow Rules

Operational rules for development workflow in Brad OS.

## Git Worktree Workflow (MANDATORY)

**All code changes MUST be made on a feature branch in an isolated checkout.** Codex Cloud may use its provisioned isolated branch checkout. For local development, create a worktree from the current checkout:

```bash
main_checkout="$(git rev-parse --show-toplevel)"
branch="my-feature"
worktree="$(dirname "$main_checkout")/$branch"
git worktree add -b "$branch" "$worktree"
ln -s "$main_checkout/node_modules" "$worktree/node_modules"
cd "$worktree"
npm run validate
```

Use a unique branch and worktree name. Only run npm install if dependencies need refreshing. If iOS files changed, run SwiftLint via xcodebuild on macOS (see [iOS Build and Run](../guides/ios-build-and-run.md)). Commit on the feature branch. For local integration, return to the main checkout and merge only when its working tree is clean and integration is authorized. Remove the worktree and branch after integration.

### Pre-commit Hook

`hooks/pre-commit` runs these checks — all must pass:
1. Blocks direct commits to `main` (merge commits allowed via `MERGE_HEAD`)
2. Gitleaks secret scanning
3. Validation pipeline for changed files:
   - default path is scoped to changed areas (for example, function tests when only `packages/functions/**` changed)
   - conservative fallback to full `npm run validate` for unknown or mixed changes
   - full validation remains unchanged in CI (`npm run validate`)
   - pre-commit durations are appended as JSONL to `.cache/pre-commit-timings.jsonl` for trend analysis

**Never use `--no-verify` to skip these checks.** Fix violations, don't bypass the hook.
For the main-branch gate only: `ALLOW_MAIN_COMMIT=1 git commit ...`.

## Validation

```bash
npm run validate          # Full: typecheck + lint + test + architecture
npm run validate:quick    # Fast: typecheck + lint only
npm run doctor            # Check: all required tooling installed
```

**Do NOT run `npx vitest run` directly.** `npm run validate` captures output to `.validate/*.log` and prints only a pass/fail summary. If a check fails, use Grep/Read on the log file (e.g., `.validate/test.log`).

### Dev Tooling Language Preference

Complex tooling should be implemented in Rust first (`tools/dev-cli`, `tools/arch-lint`) and invoked from shell only through thin delegating wrappers.

- Keep shell wrappers to path setup, build orchestration, and direct execution of Rust binaries.
- Migrate shell orchestration to Rust when logic grows beyond:
  - argument validation beyond passthrough,
  - branching/loops,
  - subprocess orchestration,
  - stateful workflows,
  - structured output/formatting.
- `arch-lint` enforces this with `shell_complexity` and a default threshold `CC_estimate <= 10`.
- See the active migration policy and temporary exceptions in [shell complexity guardrail plan](../../thoughts/shared/plans/active/2026-02-26-shell-complexity-guardrail.md).

### Shell Script Complexity Guardrail

`arch-lint` includes a `shell_complexity` check that enforces script-level complexity thresholds:

- Scope: all `*.sh` files and hook scripts with a shell shebang.
- Metric: estimated cyclomatic complexity score (`CC_estimate`).
- Default policy: `CC_estimate <= 10`.
- Allowed exceptions (temporary): migration targets that are intentionally retained in shell until refactors land.
  - `scripts/qa-start.sh`
  - `scripts/qa-stop.sh`
  - `scripts/setup-ios-testing.sh` (if still being migrated)
- Shim-only shell scripts (thin wrappers or delegation shims) are allowed to bypass strict limits.
  - `hooks/pre-commit`
  - `scripts/validate.sh`
  - `scripts/doctor.sh`
  - `scripts/run-integration-tests.sh`
  - `scripts/arch-lint`
  - `scripts/brad-precommit`
  - `scripts/brad-validate`

Violation output includes per-file lines, branches, loop counts, and `CC_estimate` to make migrations actionable.

This policy is enforced through architecture lint:

- `npm run lint:architecture`
- `bash scripts/arch-lint`

If a wrapper violates the policy, either migrate to Rust or add a temporary allowlist entry using the process in [shell-complexity guardrail plan](../../thoughts/shared/plans/active/2026-02-26-shell-complexity-guardrail.md).

### CI

GitHub Actions runs on every push to `main` and every PR:

1. **validate** — `npm run validate`
2. **cloud-run-tooling** — Rust deployment, container, and route guardrail tests
3. **cloud-run-container** — build and smoke-test the production image

The Ubuntu cloud integration job exercises the credential-free environment described in [Codex Cloud setup](../guides/codex-cloud-setup.md).

Run the standalone API + disposable Firestore integration suite locally with
`npm run test:integration:emulator`.

On failure, `.validate/*.log` artifacts are uploaded. See `.github/workflows/ci.yml`.

## When Implementing Features

1. **Read the architecture map**: `docs/architecture/<feature>.md`
2. If a plan in `thoughts/shared/plans/active/` is clearly related, read it. Skip for bug fixes. See `thoughts/shared/plans/index.md`.
3. Write tests BEFORE implementation (TDD)
4. Start with types/schemas in `packages/functions/src/types/` and `packages/functions/src/schemas/`
5. Run full test suite before considering complete

### Best Practices

- **Read before acting**: Always read existing code/specs before implementing.
- **Explicit paths over vague instructions**: Reference exact file paths.
- **Commit after each phase**: Smaller commits = easier rollback.
- **Validate before committing**: Run typecheck, lint, and test before every commit.

## Shell Complexity Enforcement Details

- `shell_complexity` enforces `CC_estimate <= 10` for shell scripts scanned by `arch-lint`.
- Transitional legacy files may use a higher ceiling:
  - `scripts/qa-start.sh`
  - `scripts/qa-stop.sh`
  - `scripts/setup-ios-testing.sh` (temporary exception)
- Shim-only delegation scripts are expected to stay thin delegating wrappers.
- `CC_estimate` is a lightweight lexical cyclomatic estimator using `if`/`elif`/`case`, loop constructs, and `&&`/`||`.

## QA (MANDATORY)

After implementation, exercise what you built — don't just run tests and declare victory:
- **iOS:** `npm run qa:start` (simulator + loopback API + real dev Firestore + OTel + build + launch)
- **Script/CLI tool**: Run it, verify correct output
- **API endpoint**: Hit it, verify the response
- **UI change**: Build and run on simulator, verify visually
- **Test utility**: Use it in a test, show it works end-to-end

## Self-Review Before Committing

1. `git diff main --stat` — check scope of changes
2. `git diff main` — read every changed line
3. Re-read relevant `docs/conventions/` for the area you touched
4. Run `npm run validate`
5. Ask: does this actually achieve the goal? Is anything missing?
## Shell Complexity Enforcement Details

- `shell_complexity` enforces `CC_estimate <= 10` for shell scripts scanned by `arch-lint`.
- Transitional legacy files may use a higher ceiling:
  - `scripts/qa-start.sh`
  - `scripts/qa-stop.sh`
  - `scripts/setup-ios-testing.sh` (temporary exception)
- Shim-only delegation scripts are expected to stay thin delegating wrappers.
- `CC_estimate` is a lightweight lexical cyclomatic estimator using `if`/`elif`/`case`, loop constructs, and `&&`/`||`.

## Factory worker test runtime guard

Factory workers should start their isolated shell with `exec_command` using
`login: false`, then launch validation, test-bearing commands and commits through
`scripts/factory-worker-test` from the worktree root. The wrapper checks the
resolved Node executable against `.nvmrc` before starting its child and passes
through the child's arguments and exit status. A missing or mismatched runtime
stops before the child starts and prints the commands for selecting the pinned
Node major.

```bash
scripts/factory-worker-test npm run validate
scripts/factory-worker-test npm test
scripts/factory-worker-test npm run test:integration:emulator
BRAD_FACTORY_BRANCH=factory/task-{issue}-{run} \
  scripts/factory-worker-test git commit -m "Describe the change"
```

Wrapping `git commit` keeps the same guarded PATH for any test-bearing
pre-commit hook. Do not invoke the validation command directly or bypass the
hook with `--no-verify`.

### Disposable worker Firestore tests

For a factory job, run the guarded emulator command above with no `BRAD_IT_*`
overrides. The guard selects a fresh synthetic project and private loopback
ports for the API and Firestore. The runner uses Java 21 and the cached
`~/.cache/firebase/emulators/cloud-firestore-emulator-v1.20.2.jar` supplied by
the host. It verifies the JAR, runs the real integration suite and stops its
own child processes. The ordinary unguarded CLI remains available outside
factory jobs.

Keep temporary inputs and evidence outside the worktree in the current job.
Do not create Firebase configuration or cleanup scripts in the checkout.
If the verified runtime is missing or a service cannot be confirmed stopped,
preserve the evidence and report the blocker. Never reuse another job's
listeners, delete its files, grant permissions or answer a provider approval.
A live approval keeps its claim and remains visible in `live_get_blockers`.
