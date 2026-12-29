# AGENTS.md — Brad OS

A personal wellness tracking system: iOS app (SwiftUI) + Express API backend on Cloud Run. Workouts, stretching, meditation, meal planning, cycling, health metrics.

## Quick Start

```bash
npm install        # Install deps + set up git hooks
npm run validate   # Typecheck + lint + test + architecture (MUST pass before committing)
npm run qa:start   # Simulator + local API + real dev Firestore + OTel
```

Full bootstrap: [Local Dev Quickstart](docs/guides/local-dev-quickstart.md)

For credential-free Linux development, see [Codex Cloud setup](docs/guides/codex-cloud-setup.md). Run commands from the active checkout root. Git pre-commit hooks retain validation and Gitleaks checks.


## Build Completion Gate

Never say an implementation is done, complete, finished, or ready to merge while any requested or relevant build has errors. Resolve the errors and rerun the build until it passes. If an external prerequisite prevents a passing build, clearly report the work as blocked, name the exact prerequisite, and do not use completion language.

## TestFlight releases

Advance the user-visible app version on every new TestFlight deployment. By default, increment the patch version from the highest uploaded iOS version in App Store Connect and start at build 1. Follow the [internal TestFlight release guide](docs/guides/internal-testflight-and-vm-qa.md).

## Dev Tooling Language Preference

- Use Rust for non-trivial dev tooling and orchestration (validation, lint runners, repo scanners, CI helpers, migration helpers, and stateful orchestration flows).
- Implement orchestration/stateful tooling in Rust under `tools/dev-cli` first.
- Restrict shell scripts to thin delegation wrappers or very small, low-complexity tasks; prefer wrappers for argument pass-through and process execution only.
- Treat reusable helpers as non-shell first-class tooling: e.g. `tools/dev-cli/src/runner.rs`, `tools/dev-cli/src/reporter.rs`, `tools/dev-cli/src/timing.rs`, `tools/dev-cli/src/precommit.rs`.
- Keep any shell wrapper focused on argument passthrough, process execution, and path setup.
- Coverage rule: tooling code changed under this policy must target Rust-line coverage floor `90%` and prefer `>=95%`.
- If a shell script requires complex flow, state, retries, branching/loops, argument parsing, subprocess orchestration, or structured IO/output, migrate that logic to Rust.
- Exempt scripts (thin delegation wrappers only):
  - `scripts/validate.sh`, `scripts/doctor.sh`, `scripts/arch-lint`
  - `hooks/pre-commit`, `scripts/run-integration-tests.sh`
  - `scripts/qa-start.sh`, `scripts/qa-stop.sh`
  - `scripts/brad-validate`, `scripts/brad-precommit`
- See `docs/conventions/workflow.md` for enforcement and migration guardrails.

Current examples of preferred Rust-first delegation:
- `scripts/validate.sh` delegates to `tools/dev-cli/src/bin/validate.rs`.
- `scripts/doctor.sh` delegates to `tools/dev-cli/src/bin/doctor.rs`.
- `scripts/run-integration-tests.sh` delegates to `tools/dev-cli/src/bin/run-integration-tests.rs`.
- `scripts/qa-start.sh` and `scripts/qa-stop.sh` delegate to `tools/dev-cli/src/bin/qa_start.rs` and `tools/dev-cli/src/bin/qa_stop.rs`.

## Rules

## Dev Tooling Language Preference

- Use Rust for non-trivial dev tooling and orchestration (validation, lint runners, repo scanners, CI helpers, migration helpers, and stateful orchestration flows).
- Implement orchestration/stateful tooling in Rust under `tools/dev-cli` first.
- Restrict shell scripts to thin delegation wrappers or very small, low-complexity tasks; prefer wrappers for argument pass-through and process execution only.
- Treat reusable helpers as non-shell first-class tooling: e.g. `tools/dev-cli/src/runner.rs`, `tools/dev-cli/src/reporter.rs`, `tools/dev-cli/src/timing.rs`, `tools/dev-cli/src/precommit.rs`.
- Keep any shell wrapper focused on path setup, build orchestration, and direct execution of Rust binaries.
- Coverage rule: tooling code changed under this policy must target Rust-line coverage floor `90%` and prefer `>=95%`.
- If a shell script requires complex flow, state, retries, branching/loops, argument parsing, subprocess orchestration, structured IO/output, migrate that logic to Rust.
- Exempt scripts (thin delegation wrappers only):
  - `scripts/validate.sh`, `scripts/doctor.sh`, `scripts/arch-lint`
  - `hooks/pre-commit`, `scripts/run-integration-tests.sh`
  - `scripts/qa-start.sh`, `scripts/qa-stop.sh`
  - `scripts/brad-validate`, `scripts/brad-precommit`
- See `docs/conventions/workflow.md` for enforcement and migration guardrails.

Current examples of preferred Rust-first delegation:
- `scripts/validate.sh` delegates to `tools/dev-cli/src/bin/validate.rs`.
- `scripts/doctor.sh` delegates to `tools/dev-cli/src/bin/doctor.rs`.
- `scripts/run-integration-tests.sh` delegates to `tools/dev-cli/src/bin/run-integration-tests.rs`.
- `scripts/qa-start.sh` and `scripts/qa-stop.sh` delegate to `tools/dev-cli/src/bin/qa_start.rs` and `tools/dev-cli/src/bin/qa_stop.rs`.

### Tooling migration policy

- CI and local linting must eventually catch shell-orchestration complexity via architecture lint.
- Any tooling code added/modified under this policy must include high-coverage tests (target >=95%; hard floor 90%).

**Read [Workflow Rules](docs/conventions/workflow.md) before making any changes.** 

### Tooling migration policy

- CI and local linting must eventually catch shell-orchestration complexity via architecture lint.
- Any tooling code added/modified under this policy must include high-coverage tests (target >=95%; hard floor 90%).
## Conventions

| Convention | File | Summary |
| TypeScript | [docs/conventions/typescript.md](docs/conventions/typescript.md) | No `any`, explicit returns, Zod validation, strict nulls |
| iOS / Swift | [docs/conventions/ios-swift.md](docs/conventions/ios-swift.md) | SwiftLint, shared APIClient, theme system, XcodeGen |
| iOS visual system | [docs/design/stereo.md](docs/design/stereo.md) | Stereo tokens, Avenir Next type, surfaces, extension color boundary |
| API Patterns | [docs/conventions/api-patterns.md](docs/conventions/api-patterns.md) | REST structure, BaseRepository, router factories |
| Testing | [docs/conventions/testing.md](docs/conventions/testing.md) | TDD, vitest (not jest), never skip tests |

## Telemetry for new features

- Use the BradOS telemetry interface for OpenTelemetry events, traces, and metrics. Keep provider configuration in the Collector. Feature code must work with hosted export disabled and must never call Datadog directly.
- In the Express API, import `getActiveTelemetry` or `runWithTelemetrySpan` from `packages/functions/src/runtime/telemetry/index.ts`. Use `recordEvent`, `count`, and `recordDuration` for typed signals. Register new names and dimensions in `packages/functions/src/types/telemetry.ts`, and update the server intake rules in `packages/functions/src/runtime/telemetry/contract.ts` when a client emits them. Extend the normalized route allowlist there when adding an API route that should appear in telemetry.
- In the CLI, use the shared `ApiClient` for HTTP so spans and first-party trace headers are added once. Map new top-level commands in `Commands::telemetry_command` in `tools/brados-cli/src/main.rs` and register stable names in `tools/brados-cli/src/telemetry/contract.rs`. Test against loopback by setting `BRADOS_TELEMETRY_ENABLED=1` and `BRADOS_OTEL_BASE_URL` to the local Collector. Hosted export reuses the CLI’s existing App Check token.
- In iPhone and Watch code, use the shared `Telemetry` facade in `ios/BradOS/BradOS/Shared/Telemetry/TelemetrySink.swift`. Register new names and attributes in `TelemetryContract.swift` in the same directory and mirror client-emitted values in the API intake contract. Use the regular iPhone `APIClient` for first-party trace propagation. On Watch, match the patterns in `ios/BradOS/BradOSWatch/WorkoutManager+Telemetry.swift` and use the shared sink so the phone can relay Watch-origin telemetry.
- Instrument the operation boundary with a stable feature and operation name. Record success and expected failures using a fixed set of outcome or error classifications. Record duration when latency matters. Use the existing API and client request instrumentation for HTTP, and add a feature span only when it explains work within or across requests.
- Declare new events and their permitted attributes in the implementation's telemetry contract. For signals from the CLI, iPhone, or Watch, update and test the API intake allowlist with the source definition. Preserve W3C trace context on first-party requests. Send Watch events through the companion relay and preserve the Watch service identity.
- Use allowlisted, low-cardinality values such as route templates, command names, operation names, outcomes, and status codes. Use trace IDs for correlation. Keep health and workout measurements, food contents, prompts, IDs from records or devices, payloads, URLs with parameters, credentials, and raw error messages out of exported telemetry. Avoid dynamic values in metric names and tags.
- Verify a success and a controlled failure through the feature's normal entry point using the local telemetry sink. Inspect the actual emitted data for service attribution, intended correlation, and excluded sensitive fields. Confirm the feature still works if telemetry export fails or is disabled. Use `npm run qa:start -- --id telemetry` for the local app and API or `npm run qa:synthetic` for the offline simulator. The session’s `otel/` directory contains `traces.jsonl`, `logs.jsonl`, and `metrics.jsonl`. Keep local and synthetic builds on their session-owned loopback sinks.

## Guides

| Guide | File |
|-------|------|
| Local Dev Quickstart | [docs/guides/local-dev-quickstart.md](docs/guides/local-dev-quickstart.md) |
| iOS Build and Run | [docs/guides/ios-build-and-run.md](docs/guides/ios-build-and-run.md) |
| Debugging the Cloud Run API | [docs/guides/debugging-cloud-run.md](docs/guides/debugging-cloud-run.md) |
| Deploying Cloud Run | [docs/guides/deploying-cloud-run.md](docs/guides/deploying-cloud-run.md) |
| Progressive Overload | [docs/guides/progressive-overload.md](docs/guides/progressive-overload.md) |
| Local Telemetry | [docs/guides/debug-telemetry.md](docs/guides/debug-telemetry.md) |

## Architecture Maps

Feature-level architecture docs live in `docs/architecture/`. Each describes the data flow, file locations, and key types for a feature domain:

`calendar` · `cycling` · `health` · `history` · `lifting` · `meal-planning` · `meditation` · `profile` · `stretching` · `today`

## Key Directories

| Path | Contents |
|------|----------|
| `packages/functions/src/` | Unified Cloud Run and standalone local API: handlers, services, repositories, types, schemas |
| `ios/BradOS/` | Native SwiftUI iOS app |
| `docs/` | All documentation (conventions, guides, architecture maps) |
| `thoughts/shared/plans/` | Implementation plans (active and completed) |
| `scripts/` | Build scripts, linters, utilities |
