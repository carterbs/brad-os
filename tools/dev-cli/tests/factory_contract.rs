//! Changing either side requires an explicit, reviewable contract update.
//! No build step rewrites the specification.
use dev_cli::factory::{agents::Role, *};
use sha2::{Digest, Sha256};
use std::{
    fs,
    path::{Path, PathBuf},
};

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
            Release
        ),
        inventory!(
            Report, Started, Unknown, Escalate, Submitted, Proven, Continue, Finding, Transient,
            Blocked, Cancelled, Plan
        ),
        inventory!(Effect, Launch, Observe, Cancel, Check, Publish, Pr, Gate, Merge, Release),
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

// Deployment prompts are executable inputs, including Markdown.
fn collect(path: &Path, files: &mut Vec<PathBuf>, deployment: bool) {
    assert!(!path.is_symlink(), "symlink in verified sources: {path:?}");
    if path.is_dir() {
        for entry in fs::read_dir(path).unwrap() {
            collect(&entry.unwrap().path(), files, deployment);
        }
    } else if deployment
        || (!matches!(path.extension().and_then(|s| s.to_str()), Some("md"))
            && path.file_name().unwrap() != "Contract.tla")
    {
        files.push(path.to_owned());
    }
}

#[test]
fn implementation_and_proof_are_bound_to_contract() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut files = vec![];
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
        collect(&root.join(name), &mut files, name == "factory");
    }
    files.sort();
    let mut hash = Sha256::new();
    for path in files {
        let name = path
            .strip_prefix(&root)
            .unwrap()
            .to_str()
            .unwrap()
            .replace('\\', "/");
        hash.update(name.as_bytes());
        hash.update([0]);
        hash.update(Sha256::digest(fs::read(path).unwrap()));
    }
    check(&format!("Revision == \"{:x}\"", hash.finalize()));
}
