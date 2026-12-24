//! Keep the protocol alphabet in sync with the specification and check source paths.
use dev_cli::factory::{agents::Role, *};
use std::{fs, path::Path};

// Compile-time protocol inventory. A new variant must be classified here and
// in the specification, even if it is invisible under a particular projection.
macro_rules! inventory {
    ($ty:ident, $($variant:ident),+ $(,)?) => {{
        let _: fn(&$ty)->&str = |x| match x {
            $($ty::$variant { .. } => stringify!($variant),)+
        };
        format!("{} == {{{}}}",stringify!($ty),[$(stringify!($variant)),+].iter()
            .map(|name|format!("{name:?}")).collect::<Vec<_>>().join(", "))
    }};
}

#[test]
fn protocol_alphabet_matches_specification() {
    let declarations = [
        inventory!(Actor, Reconciler, Dot, Provider, Worker),
        inventory!(Kind, Planning, Code, Check, Review, Integration),
        inventory!(OutputKind, Change, Evidence, Artifact, Integration),
        inventory!(Destination, Verified, Integration),
        inventory!(Role, Foreman, Planner, Worker, Inspector, Integrator),
        inventory!(Model, Luna, Sol, Astra),
        inventory!(OverrideTarget, Queued, Running, Stopped),
        inventory!(
            OverrideStatus,
            Queued,
            CheckpointRequested,
            CheckpointSending,
            CheckpointSent,
            CheckpointVerified,
            SuccessorLaunching,
            SuccessorRunning,
            Completed,
            Blocked,
            Cancelled,
            Superseded
        ),
        inventory!(
            Phase, Planning, Active, Verified, Candidate, Merging, Merged, Blocked, Cancelling,
            Cancelled
        ),
        inventory!(
            Status,
            Waiting,
            Ready,
            Assigned,
            Checking,
            Integrating,
            Satisfied,
            Backoff,
            Blocked
        ),
        inventory!(RunPhase, Launching, Running, Unknown, Escalated, Draining, Stopped),
        inventory!(
            Command,
            ReconcileIssueHead,
            ResumeStopped,
            BindInputs,
            Tick,
            Recover,
            Restart,
            Propose,
            SetTaskModel,
            Agree,
            Amend,
            Revise,
            Hold,
            ProjectConflict,
            RetireUnbound,
            RecoverTask,
            Resolve,
            Cancel,
            CancelObserved,
            Capacity,
            Observe,
            Attention,
            Usage,
            Receipt,
            WithdrawMerge,
            Feedback,
            ContinueArtifact,
            Release,
            OverrideTask,
            CheckpointAttempt,
            CheckpointAck
        ),
        inventory!(
            Report,
            Started,
            Unknown,
            Escalate,
            Submitted,
            Proven,
            Continue,
            Finding,
            Transient,
            Blocked,
            Cancelled,
            Plan,
            StartedSettings,
            Checkpointed
        ),
        inventory!(Effect, Launch, Observe, Cancel, Check, Publish, Pr, Gate, Merge, Release, Checkpoint),
        inventory!(
            Receipt,
            PrClosed,
            Failed,
            Verified,
            Published,
            PublishedRepair,
            LostRace,
            PullRequest,
            Evidence,
            BaseChanged,
            Merged,
            Unknown,
            Absent
        ),
        inventory!(
            ReleaseInput,
            Baseline,
            Commit,
            Demand,
            Retry,
            Supersede,
            Receipt
        ),
        inventory!(MainChange, Issue, Other, Revert),
        inventory!(ReleaseAction, MacQa, Upload, Lookup, PollGroup),
        inventory!(
            ReleaseStatus,
            Verified,
            Failed,
            Unknown,
            Absent,
            Processing,
            TesterAccess
        ),
    ];
    for declaration in declarations {
        check(&declaration);
    }
}

fn check(declaration: &str) {
    let spec = include_str!("../../../formal/factory/Contract.tla");
    assert_eq!(spec.lines().filter(|&l|l==declaration).count(),1,
        "Review the changed protocol and its refinement before updating Contract.tla. Expected {declaration}");
}

fn check_source(path: &Path) {
    let kind = fs::symlink_metadata(path)
        .unwrap_or_else(|err| panic!("cannot inspect {path:?}: {err}"))
        .file_type();
    if kind.is_dir() {
        for entry in fs::read_dir(path).unwrap() {
            check_source(&entry.unwrap().path());
        }
    } else {
        assert!(kind.is_file(), "expected a regular source file: {path:?}");
    }
}

#[test]
fn verified_sources_are_regular_files_without_symlinks() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    for name in [
        "factory",
        "formal/factory",
        "tools/dev-cli/src/factory",
        "tools/dev-cli/src/bin/factory-reconcile.rs",
        "tools/dev-cli/src/bin/factory-scheduler.rs",
        "tools/dev-cli/src/bin/factory-batch-test.rs",
        "tools/dev-cli/src/runner.rs",
        "tools/dev-cli/src/qa_process.rs",
        "tools/dev-cli/factory-policy.example.json",
        "tools/dev-cli/src/qa_start.rs",
        "tools/dev-cli/src/qa_start",
        "tools/dev-cli/src/qa_stop",
        "scripts/qa-build.sh",
        "scripts/qa-launch.sh",
        "tools/dev-cli/src/bin/factory-service.rs",
        "tools/dev-cli/src/bin/factory-vm.rs",
        "tools/dev-cli/src/bin/factory-integration-cutover.rs",
        "tools/dev-cli/src/bin/factory-promotion.rs",
        "tools/dev-cli/src/bin/factory-worktree-check.rs",
        "hooks/pre-commit",
        "tools/dev-cli/examples/verify_factory",
        "tools/dev-cli/examples/verify_factory.rs",
        "tools/dev-cli/examples/factory_smoke.rs",
        "tools/dev-cli/examples/factory_mutations.rs",
        "tools/dev-cli/tests/factory_contract.rs",
        "tools/dev-cli/tests/fixtures/KeychainJourney.swift",
        "tools/dev-cli/tests/codex_signals.rs",
        "tools/dev-cli/tests/factory_scheduler.rs",
        "tools/dev-cli/tests/factory_service.rs",
        "tools/dev-cli/tests/factory_promotion.rs",
        "Cargo.toml",
        "tools/dev-cli/Cargo.toml",
        ".github/workflows/ci.yml",
        ".github/main-ruleset.json",
    ] {
        check_source(&root.join(name));
    }
}
