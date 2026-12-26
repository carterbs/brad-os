//! Run TLC in isolated directories so concurrent checks never share state.
#[path = "verify_factory/admission.rs"]
mod admission;
#[path = "verify_factory/artifacts.rs"]
mod artifacts;
#[path = "verify_factory/attention.rs"]
mod attention;
#[path = "verify_factory/codex.rs"]
mod codex;
#[path = "verify_factory/delivery.rs"]
mod delivery;
#[path = "verify_factory/executor.rs"]
mod executor;
#[path = "verify_factory/foreman.rs"]
mod foreman;
#[path = "verify_factory/health.rs"]
mod health;
#[path = "verify_factory/issue_gate.rs"]
mod issue_gate;
#[path = "verify_factory/queue.rs"]
mod queue;
#[path = "verify_factory/recovery.rs"]
mod recovery;
#[path = "verify_factory/roles.rs"]
mod roles;
#[path = "verify_factory/service.rs"]
mod service;
#[path = "verify_factory/wake.rs"]
mod wake;
#[path = "verify_factory/worker_recovery.rs"]
mod worker_recovery;

use sha2::{Digest, Sha256};
use std::{
    env,
    error::Error,
    fs,
    panic::{catch_unwind, AssertUnwindSafe},
    path::{Path, PathBuf},
    process::{Command, ExitStatus},
    sync::{
        atomic::{AtomicUsize, Ordering},
        mpsc,
    },
    thread,
};

const SHA256: &str = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88";
const TLC_CONCURRENCY: usize = 4;

#[derive(Clone, Copy)]
struct TlcCase {
    name: &'static str,
    distinct: usize,
}

macro_rules! tlc_case {
    ($name:literal, $distinct:literal) => {
        TlcCase {
            name: $name,
            distinct: $distinct,
        }
    };
}

const CASES: &[TlcCase] = &[
    tlc_case!("Admission", 1152),
    tlc_case!("Artifacts", 4104),
    tlc_case!("WorkerQA", 111),
    tlc_case!("QaRepair", 192),
    tlc_case!("UnsafeQaRepair", 0),
    tlc_case!("WorkerPool", 16),
    tlc_case!("GuestQueue", 6),
    tlc_case!("GuestRace", 0),
    tlc_case!("CoupledPool", 0),
    tlc_case!("MacSlots", 608),
    tlc_case!("DirtyMac", 0),
    tlc_case!("StaleQA", 0),
    tlc_case!("RoleDispatch", 45),
    tlc_case!("Attention", 40),
    tlc_case!("Wake", 92160),
    tlc_case!("Foreman", 2048),
    tlc_case!("TaskRecovery", 6144),
    tlc_case!("McpRecovery", 14),
    tlc_case!("UnsafeMcpRecovery", 0),
    tlc_case!("StrandedMcpRecovery", 0),
    tlc_case!("WorkerRecovery", 327),
    tlc_case!("SilentRedo", 0),
    tlc_case!("UnsafeScope", 0),
    tlc_case!("StalePromotion", 0),
    tlc_case!("Reconcile", 5680),
    tlc_case!("UnsafeRecheck", 0),
    tlc_case!("Adoption", 353),
    tlc_case!("Stranded", 0),
    tlc_case!("LaunchFence", 26),
    tlc_case!("UnsafeLaunchFence", 0),
    tlc_case!("FactoryService", 84),
    tlc_case!("UnsafeService", 0),
    tlc_case!("PromptRotation", 112),
    tlc_case!("UnsafePromptRotation", 0),
    tlc_case!("IssueGate", 43),
    tlc_case!("CodexRead", 2880),
    tlc_case!("CodexSignals", 316),
    tlc_case!("OwnershipDeadline", 123),
    tlc_case!("MissedDeadline", 0),
    tlc_case!("Continuation", 40),
    tlc_case!("TrustAdvice", 0),
    tlc_case!("StopRecovery", 144),
    tlc_case!("MissedTimer", 0),
    tlc_case!("LegacyStop", 0),
    tlc_case!("FailureJournal", 300),
    tlc_case!("LostFailure", 0),
    tlc_case!("ErasedFailure", 0),
    tlc_case!("LifecycleProgress", 608),
    tlc_case!("MissedDependencyWake", 0),
    tlc_case!("ExecutorProgress", 246),
    tlc_case!("Orphan", 0),
    tlc_case!("Stale", 0),
    tlc_case!("RefillProgress", 7296),
    tlc_case!("StrandRefill", 0),
    tlc_case!("ForgetRefill", 0),
    tlc_case!("SerialRefill", 0),
    tlc_case!("FloorProgress", 632),
    tlc_case!("NoWatchdog", 0),
    tlc_case!("FalseGreen", 0),
    tlc_case!("FaultRecovery", 74),
    tlc_case!("SilentFault", 0),
    tlc_case!("UnsafeAdmission", 0),
    tlc_case!("FrozenProbe", 0),
    tlc_case!("ObserverProgress", 289),
    tlc_case!("RestartFirst", 0),
    tlc_case!("Queue0", 32),
    tlc_case!("Queue1", 3744),
    tlc_case!("Queue2", 13728),
    tlc_case!("Delivery", 1888),
    tlc_case!("CandidateQa", 31724),
    tlc_case!("SkippedCandidateQa", 0),
    tlc_case!("StaleCandidateQa", 0),
    tlc_case!("UnverifiedCandidatePromotion", 0),
    tlc_case!("LostCandidatePromotion", 0),
    tlc_case!("CandidateDrift", 572),
    tlc_case!("RetainedDriftQa", 0),
    tlc_case!("DriftBeforeReconcile", 0),
    tlc_case!("DriftAbandonsOwner", 0),
    tlc_case!("CandidateBatchProof", 6537),
    tlc_case!("PartialCandidateReceipt", 0),
    tlc_case!("MixedGuestReceipt", 0),
    tlc_case!("SharedCriterionArtifact", 0),
    tlc_case!("DirtyCandidateScenario", 0),
    tlc_case!("Blind", 0),
];

struct TlcOutput {
    case: TlcCase,
    status: String,
    log: String,
    stderr: String,
    directory: PathBuf,
    passed: bool,
}

struct TlcWorkspace {
    spec: &'static str,
    config: String,
    directory: PathBuf,
}

#[derive(Clone, Copy)]
enum VerificationTask {
    QueueRefinement,
    Case(usize, TlcCase),
    DeliveryRefinement,
}

enum VerificationOutput {
    QueueRefinement(String),
    Case(TlcOutput),
    DeliveryRefinement(String),
}

fn run_bounded<T, R, F>(items: &[T], limit: usize, run: F) -> Vec<Result<R, String>>
where
    T: Sync,
    R: Send,
    F: Fn(&T) -> Result<R, String> + Sync,
{
    if items.is_empty() {
        return Vec::new();
    }

    let worker_count = limit.max(1).min(items.len());
    let next = AtomicUsize::new(0);
    let (sender, receiver) = mpsc::channel();
    thread::scope(|scope| {
        let handles = (0..worker_count)
            .map(|_| {
                let sender = sender.clone();
                let next = &next;
                let run = &run;
                scope.spawn(move || loop {
                    let index = next.fetch_add(1, Ordering::Relaxed);
                    let Some(item) = items.get(index) else {
                        break;
                    };
                    let result = catch_unwind(AssertUnwindSafe(|| run(item)))
                        .unwrap_or_else(|_| Err("verification worker panicked".to_string()));
                    if sender.send((index, result)).is_err() {
                        break;
                    }
                })
            })
            .collect::<Vec<_>>();
        drop(sender);

        let mut results = std::iter::repeat_with(|| None)
            .take(items.len())
            .collect::<Vec<Option<Result<R, String>>>>();
        for (index, result) in receiver {
            results[index] = Some(result);
        }
        for handle in handles {
            let _ = handle.join();
        }
        results
            .into_iter()
            .map(|result| {
                result.unwrap_or_else(|| {
                    Err("verification worker exited before returning a result".to_string())
                })
            })
            .collect()
    })
}

fn spec_for(case: &str) -> &'static str {
    match case {
        "Admission" => "Admission.tla",
        "WorkerQA" | "StaleQA" => "WorkerQA.tla",
        "QaRepair" | "UnsafeQaRepair" => "QaRepair.tla",
        "GuestQueue" | "GuestRace" => "GuestQueue.tla",
        "WorkerPool" | "CoupledPool" => "WorkerPool.tla",
        "MacSlots" | "DirtyMac" => "MacSlots.tla",
        "Artifacts" => "Artifacts.tla",
        "RoleDispatch" => "RoleDispatch.tla",
        "Attention" => "Attention.tla",
        "Wake" => "Wake.tla",
        "Foreman" => "Foreman.tla",
        "Reconcile" | "UnsafeRecheck" => "Reconcile.tla",
        "Adoption" | "Stranded" => "Adoption.tla",
        "TaskRecovery" => "TaskRecovery.tla",
        "McpRecovery" | "UnsafeMcpRecovery" | "StrandedMcpRecovery" => "McpRecovery.tla",
        "WorkerRecovery" | "SilentRedo" | "UnsafeScope" | "StalePromotion" => "WorkerRecovery.tla",
        "LaunchFence" | "UnsafeLaunchFence" => "LaunchFence.tla",
        "FactoryService" | "UnsafeService" => "FactoryService.tla",
        "PromptRotation" | "UnsafePromptRotation" => "PromptRotation.tla",
        "IssueGate" => "IssueGate.tla",
        "CodexRead" => "CodexRead.tla",
        "CodexSignals" => "CodexSignals.tla",
        "OwnershipDeadline" | "MissedDeadline" => "OwnershipDeadline.tla",
        "Continuation" | "TrustAdvice" => "Continuation.tla",
        "StopRecovery" | "LegacyStop" | "MissedTimer" => "StopRecovery.tla",
        "ObserverProgress" | "RestartFirst" => "ObserverProgress.tla",
        "FaultRecovery" | "SilentFault" | "UnsafeAdmission" | "FrozenProbe" => "FaultRecovery.tla",
        "LifecycleProgress" | "MissedDependencyWake" => "LifecycleProgress.tla",
        "ExecutorProgress" | "Stale" | "Orphan" => "ExecutorProgress.tla",
        "RefillProgress" | "SerialRefill" | "StrandRefill" | "ForgetRefill" => "RefillProgress.tla",
        "FloorProgress" | "NoWatchdog" | "FalseGreen" => "FloorProgress.tla",
        "FailureJournal" | "LostFailure" | "ErasedFailure" => "FailureJournal.tla",
        "Delivery" => "Delivery.tla",
        "CandidateQa"
        | "SkippedCandidateQa"
        | "StaleCandidateQa"
        | "UnverifiedCandidatePromotion"
        | "LostCandidatePromotion" => "CandidateQa.tla",
        "CandidateDrift" | "RetainedDriftQa" | "DriftBeforeReconcile" | "DriftAbandonsOwner" => {
            "CandidateDrift.tla"
        }
        "CandidateBatchProof"
        | "PartialCandidateReceipt"
        | "MixedGuestReceipt"
        | "SharedCriterionArtifact"
        | "DirtyCandidateScenario" => "CandidateBatchProof.tla",
        _ => "Queue.tla",
    }
}

// Require the actual repeating suffix to show a confirmed integration
// receipt and a viable consumer ignored even on its own service turn.
fn missed_dependency_wake(log: &str) -> bool {
    let Some((trace, back)) = log.rsplit_once("\nBack to state ") else {
        return false;
    };
    let Some((number, _)) = back.split_once(": <Tick ") else {
        return false;
    };
    let Some((_, cycle)) = trace.rsplit_once(&format!("\nState {number}: ")) else {
        return false;
    };
    trace.contains("Temporal properties were violated.")
        && cycle.contains(r#"turn = "Service""#)
        && cycle.contains(r#"turn = "Peer""#)
        && cycle.split("\nState ").all(|state| {
            state.contains("reply = TRUE")
                && state.contains(r#"step |-> "Waiting""#)
                && state.contains("input |-> 0,")
                && state.contains("writes |-> 1,")
                && (1..=3).any(|n| state.contains(&format!("merged |-> {n},")))
        })
}

fn candidate_counterexample(case: &str) -> Option<(&'static str, &'static [&'static str])> {
    Some(match case {
        "SkippedCandidateQa" => ("Ordered", &["State 6: <Freeze "]),
        "StaleCandidateQa" => ("ExactEvidence", &["State 9: <Repair "]),
        "UnverifiedCandidatePromotion" => ("Protected", &["State 7: <Arm "]),
        "LostCandidatePromotion" => ("Protected", &["State 11: <WriteMain ", "State 12: <Crash "]),
        "RetainedDriftQa" => ("FreshAfterDrift", &["State 5: <ObserveDrift "]),
        "DriftBeforeReconcile" => ("OutstandingWrite", &["State 8: <Requalify "]),
        "DriftAbandonsOwner" => ("Ownership", &["State 5: <Requalify "]),
        "PartialCandidateReceipt" => ("CompleteReceipt", &["State 4: <Close "]),
        "MixedGuestReceipt" => ("BoundArtifacts", &["State 9: <Receive "]),
        "SharedCriterionArtifact" => ("BoundArtifacts", &["State 7: <Receive "]),
        "DirtyCandidateScenario" => ("CompleteReceipt", &["State 5: <Close "]),
        _ => return None,
    })
}

fn case_passes(case: TlcCase, status: &ExitStatus, log: &str) -> bool {
    if let Some((invariant, trace)) = candidate_counterexample(case.name) {
        status.code() == Some(12)
            && log.contains(&format!("Invariant {invariant} is violated."))
            && trace.iter().all(|action| log.contains(action))
    } else if matches!(case.name, "SilentRedo" | "UnsafeScope" | "StalePromotion") {
        status.code() == Some(12) && worker_recovery::counterexample(case.name, log)
    } else if case.name == "StrandedMcpRecovery" {
        log.contains("Invariant Consistent is violated")
            && !status.success()
            && log.contains("not_found")
            && log.contains("retry_once")
    } else if case.name == "UnsafeMcpRecovery" {
        status.code() == Some(12)
            && log.contains("Invariant Safety is violated.")
            && log.contains("State 5: <Fail")
            && log.contains("\"backoff\"")
    } else if case.name == "GuestRace" {
        status.code() == Some(12)
            && log.contains("Invariant Ordered is violated.")
            && log.contains("State 2: <Overtake")
    } else if case.name == "UnsafeQaRepair" {
        status.code() == Some(12)
            && log.contains("Invariant Safe is violated.")
            && log.contains("State 2: <Observe")
    } else if matches!(case.name, "LostFailure" | "ErasedFailure") {
        status.code() == Some(12) && log.contains("Invariant Inspectable is violated.")
    } else if matches!(case.name, "Orphan" | "Stale") {
        status.code() == Some(13)
            && log.contains("Temporal properties were violated.")
            && log.contains("Back to state")
            && if case.name == "Orphan" {
                log.contains("dirty = {1}") && log.contains("step = \"scan\"")
            } else {
                log.contains("decision = <<1, 0>>")
            }
    } else if case.name == "MissedDependencyWake" {
        status.code() == Some(13) && missed_dependency_wake(log)
    } else if case.name == "SerialRefill" {
        status.code() == Some(13)
            && log.contains("Temporal properties were violated.")
            && log.contains("peer = TRUE")
            && log.contains("step = \"Scan\"")
            && log.contains("Back to state")
    } else if matches!(case.name, "ForgetRefill" | "StrandRefill") {
        let stalled = if case.name == "ForgetRefill" {
            "Confirm"
        } else {
            "Refresh"
        };
        status.code() == Some(12)
            && log.contains("Invariant WithinBudget is violated.")
            && log.contains(&format!("step = \"{stalled}\""))
            && log.contains("gap = 41")
    } else if case.name == "NoWatchdog" {
        status.code() == Some(12) && log.contains("Invariant NoDeadlock is violated")
    } else if case.name == "FalseGreen" {
        status.code() == Some(12) && log.contains("Invariant Visible is violated")
    } else if case.name == "SilentFault" {
        status.code() == Some(12) && log.contains("Invariant Classified is violated.")
    } else if case.name == "UnsafeAdmission" {
        status.code() == Some(12) && log.contains("Invariant Bounded is violated.")
    } else if case.name == "FrozenProbe" {
        status.code() == Some(11) && log.contains("Deadlock reached.")
    } else if case.name == "MissedDeadline" {
        status.code() == Some(12)
            && log.contains("Invariant Deadline is violated.")
            && log.contains("age = 120")
    } else if case.name == "RestartFirst" {
        status.code() == Some(13)
            && log.contains("Temporal properties were violated.")
            && log.contains("broken = {1}")
            && log.contains("unread = 1..5")
    } else if case.name == "TrustAdvice" {
        status.code() == Some(12)
            && log.contains("Invariant Safe is violated.")
            && log.contains("State 5: <Dispatch")
    } else if case.name == "MissedTimer" {
        status.code() == Some(13)
            && log.contains("Temporal properties were violated")
            && log.contains(r#"history = "Timer""#)
            && log.contains("available = TRUE")
            && log.contains("matchedQuietReads = 0")
    } else if case.name == "LegacyStop" {
        status.code() == Some(13)
            && log.contains("Temporal properties were violated")
            && log.contains("matchedQuietReads = 2")
    } else if case.name == "UnsafeRecheck" {
        status.code() == Some(12)
            && log.contains("Invariant Safety is violated.")
            && log.contains("State 2:")
            && (log.contains("mode = \"Unverified\"")
                || log.contains("mode = \"UnverifiedProjection\"")
                || log.contains("mode = \"UnverifiedCarry\"")
                || log.contains("mode = \"UnverifiedQA\"")
                || log.contains("mode = \"UnverifiedContinuation\""))
            && log.contains("phase = \"Claimed\"")
    } else if case.name == "UnsafeLaunchFence" {
        status.code() == Some(12)
            && log.contains("Invariant Safety is violated.")
            && log.contains("State 2: <UnsafeNext")
            && log.contains("claim = FALSE")
            && log.contains("bound = FALSE")
    } else if case.name == "UnsafeService" {
        status.code() == Some(12)
            && log.contains("Invariant Safety is violated.")
            && log.contains("State 8:")
            && log.contains("trace = <<1, 2, 3, 4, 5, 12, 13>>")
            && log.contains("external = 2")
    } else if case.name == "UnsafePromptRotation" {
        status.code() == Some(12)
            && log.contains("Invariant Safety is violated.")
            && log.contains("State 4: <UnsafeCommit")
            && log.contains("fault = \"protection\"")
            && log.contains("pin = \"new\"")
    } else if case.name == "Stranded" {
        status.code() == Some(13)
            && log.contains("Temporal properties were violated.")
            && log.contains("State 4: <Block")
            && log.contains("State 5: Stuttering")
            && log.contains("issueTip = \"Child\"")
            && log.contains("taskTip = \"Child\"")
            && log.contains("head = \"Old\"")
    } else if case.name == "CoupledPool" {
        status.code() == Some(13)
            && log.contains("Temporal properties were violated.")
            && log.contains("started = 2")
            && log.contains("Back to state")
    } else if case.name == "DirtyMac" {
        status.code() == Some(12)
            && log.contains("Invariant Safety is violated.")
            && log.contains("State 4: <Acquire")
    } else if case.name == "StaleQA" {
        status.code() == Some(12)
            && log.contains("Invariant Safety is violated.")
            && log.contains("frozen = 1")
            && log.contains("promoted = 2")
    } else if case.name == "Blind" {
        status.code() == Some(12)
            && log.contains("Invariant OneWorker is violated.")
            && log.contains("State 7:")
            && log.contains("\"Duplicate\"")
    } else {
        status.success()
            && log.contains("Model checking completed. No error has been found.")
            && log.contains(&format!(
                ", {} distinct states found, 0 states left on queue.",
                case.distinct
            ))
    }
}

fn prepare_case(case: TlcCase, root: &Path, temp: &Path) -> Result<TlcWorkspace, String> {
    let spec = spec_for(case.name);
    let config = format!("{}.cfg", case.name);
    let directory = temp.join(case.name);
    fs::create_dir(&directory).map_err(|error| format!("{}: {error}", case.name))?;
    for name in [spec, &config, "Contract.tla"] {
        fs::copy(root.join(name), directory.join(name))
            .map_err(|error| format!("{}: {error}", case.name))?;
    }
    if spec == "StopRecovery.tla" {
        fs::copy(
            root.join("CodexSignals.tla"),
            directory.join("CodexSignals.tla"),
        )
        .map_err(|error| format!("{}: {error}", case.name))?;
    }
    if spec == "WorkerRecovery.tla" {
        fs::copy(
            root.join("TaskRecovery.tla"),
            directory.join("TaskRecovery.tla"),
        )
        .map_err(|error| format!("{}: {error}", case.name))?;
    }
    let java_temp = directory.join("java-tmp");
    fs::create_dir(&java_temp).map_err(|error| format!("{}: {error}", case.name))?;
    Ok(TlcWorkspace {
        spec,
        config,
        directory,
    })
}

fn run_case(case: TlcCase, root: &Path, jar: &Path, temp: &Path) -> Result<TlcOutput, String> {
    let workspace = prepare_case(case, root, temp)?;
    let java_temp = workspace.directory.join("java-tmp");
    let output = Command::new("java")
        .current_dir(&workspace.directory)
        .arg(format!("-Djava.io.tmpdir={}", java_temp.display()))
        .args(["-XX:+UseParallelGC", "-Xmx1g", "-cp"])
        .arg(jar)
        .args([
            "tlc2.TLC",
            "-workers",
            "1",
            "-fp",
            "0",
            "-seed",
            "42",
            "-dump",
            "vectors",
            "-config",
            &workspace.config,
            workspace.spec,
        ])
        .output()
        .map_err(|error| format!("{}: {error}", case.name))?;
    let log = String::from_utf8(output.stdout)
        .map_err(|error| format!("{}: invalid TLC output: {error}", case.name))?;
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    let passed = case_passes(case, &output.status, &log);
    Ok(TlcOutput {
        case,
        status: output.status.to_string(),
        log,
        stderr,
        directory: workspace.directory,
        passed,
    })
}

fn verify_case_output(
    case: &TlcOutput,
    admission_dump: Option<&Path>,
) -> Result<(), Box<dyn Error>> {
    let vectors = case.directory.join("vectors.dump");
    match case.case.name {
        "QaRepair" => executor::repair(&vectors)?,
        "ExecutorProgress" => executor::verify(&vectors)?,
        "FaultRecovery" => health::verify(&vectors)?,
        "Admission" => {
            admission::verify(&vectors)?;
            if let Some(output) = admission_dump {
                fs::copy(&vectors, output)?;
            }
        }
        "Artifacts" => artifacts::verify(&vectors)?,
        "RoleDispatch" => roles::verify(&vectors)?,
        "Attention" => attention::verify(&vectors)?,
        "Wake" => wake::verify(&vectors)?,
        "Foreman" => foreman::verify(&vectors)?,
        "TaskRecovery" => recovery::verify(&vectors)?,
        "McpRecovery" => {
            // Compare TLC with a separately compiled real stdio server and
            // disposable scheduler, including the executor claim boundary.
            let result = Command::new(env!("CARGO"))
                .current_dir(env!("CARGO_MANIFEST_DIR"))
                .args([
                    "test",
                    "--locked",
                    "-p",
                    "factory-mcp",
                    "--test",
                    "stdio",
                    "exhausted_code_retry_is_one_shot",
                    "--",
                    "--exact",
                ])
                .env("FACTORY_MCP_VECTORS", &vectors)
                .output()?;
            let stdout = String::from_utf8_lossy(&result.stdout);
            if !result.status.success() || !stdout.contains("1 passed") {
                return Err(format!(
                    "MCP recovery mismatch: {stdout} {}",
                    String::from_utf8_lossy(&result.stderr)
                )
                .into());
            }
            println!("All 14 MCP recovery projections match real stdio and scheduler claims");
        }
        "WorkerRecovery" => worker_recovery::verify(&vectors)?,
        "FactoryService" => service::verify(&vectors)?,
        "IssueGate" => issue_gate::verify(&vectors)?,
        "CodexRead" => codex::verify_reads(&vectors)?,
        "CodexSignals" => codex::verify(&vectors)?,
        _ => {}
    }
    Ok(())
}

fn admission_only(
    output: Option<&Path>,
    mode: Option<&std::ffi::OsStr>,
) -> Result<bool, &'static str> {
    match mode {
        None => Ok(false),
        Some(flag) if flag == "--admission-only" && output.is_some() => Ok(true),
        _ => Err("expected JAR [DUMP [--admission-only]]"),
    }
}

fn main() -> Result<(), Box<dyn Error>> {
    let jar = env::args_os()
        .nth(1)
        .ok_or("provide the path to tla2tools.jar")?;
    let bytes = fs::read(jar)?;
    if format!("{:x}", Sha256::digest(&bytes)) != SHA256 {
        return Err("unexpected TLA+ tool digest".into());
    }
    let temp = tempfile::tempdir()?;
    let jar = temp.path().join("tla2tools.jar");
    fs::write(&jar, bytes)?;
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../formal/factory");
    let admission_dump = env::args_os().nth(2).map(PathBuf::from);
    let mode = env::args_os().nth(3);
    if env::args_os().nth(4).is_some() {
        return Err("unexpected model runner argument".into());
    }
    if admission_only(admission_dump.as_deref(), mode.as_deref())? {
        // The mutation shard never consumes another job's unverified artifact.
        // Run this one small model again with the same jar and Rust comparison.
        let admission = CASES
            .iter()
            .find(|c| c.name == "Admission")
            .ok_or("missing Admission case")?;
        let output = run_case(*admission, &root, &jar, temp.path())?;
        if !output.passed {
            return Err(format!(
                "unexpected Admission result: {} {}",
                output.status, output.stderr
            )
            .into());
        }
        verify_case_output(&output, admission_dump.as_deref())?;
        println!("Verified and exported {}", output.case.name);
        return Ok(());
    }
    let mut tasks = Vec::with_capacity(CASES.len() + 2);
    tasks.push(VerificationTask::QueueRefinement);
    tasks.extend(
        CASES
            .iter()
            .take(3)
            .enumerate()
            .map(|(index, case)| VerificationTask::Case(index, *case)),
    );
    tasks.push(VerificationTask::DeliveryRefinement);
    tasks.extend(
        CASES
            .iter()
            .enumerate()
            .skip(3)
            .map(|(index, case)| VerificationTask::Case(index, *case)),
    );
    println!(
        "Running {} TLC cases and 2 refinements with a maximum of {} isolated processes",
        CASES.len(),
        TLC_CONCURRENCY
    );
    let outputs = run_bounded(&tasks, TLC_CONCURRENCY, |task| match task {
        VerificationTask::QueueRefinement => queue::verify(&root, &jar)
            .map(VerificationOutput::QueueRefinement)
            .map_err(|error| format!("Queue refinement: {error}")),
        VerificationTask::Case(_, case) => {
            run_case(*case, &root, &jar, temp.path()).map(VerificationOutput::Case)
        }
        VerificationTask::DeliveryRefinement => delivery::verify(&root, &jar)
            .map(VerificationOutput::DeliveryRefinement)
            .map_err(|error| format!("Delivery refinement: {error}")),
    });
    let mut failures = Vec::new();
    let mut case_outputs = std::iter::repeat_with(|| None)
        .take(CASES.len())
        .collect::<Vec<Option<Result<TlcOutput, String>>>>();
    let mut queue_summary = None;
    let mut delivery_summary = None;
    for (task, output) in tasks.into_iter().zip(outputs) {
        match (task, output) {
            (
                VerificationTask::QueueRefinement,
                Ok(VerificationOutput::QueueRefinement(summary)),
            ) => queue_summary = Some(summary),
            (
                VerificationTask::DeliveryRefinement,
                Ok(VerificationOutput::DeliveryRefinement(summary)),
            ) => delivery_summary = Some(summary),
            (VerificationTask::Case(index, _), Ok(VerificationOutput::Case(output))) => {
                case_outputs[index] = Some(Ok(output));
            }
            (VerificationTask::QueueRefinement, Err(error))
            | (VerificationTask::DeliveryRefinement, Err(error)) => failures.push(error),
            (VerificationTask::Case(index, _), Err(error)) => {
                case_outputs[index] = Some(Err(error));
            }
            _ => failures.push("verification task returned the wrong result type".to_string()),
        }
    }
    for (case, output) in CASES.iter().zip(case_outputs) {
        match output.unwrap_or_else(|| Err("TLC case produced no result".to_string())) {
            Ok(output) => {
                println!("--- {} ---\n{}", output.case.name, output.log);
                eprint!("{}", output.stderr);
                if !output.passed {
                    failures.push(format!(
                        "unexpected TLC result for {}: {}",
                        output.case.name, output.status
                    ));
                    continue;
                }
                if let Err(error) = verify_case_output(&output, admission_dump.as_deref()) {
                    failures.push(format!("{}: {error}", output.case.name));
                }
            }
            Err(error) => failures.push(format!("{}: {error}", case.name)),
        }
    }
    if let Some(summary) = queue_summary {
        println!("{summary}");
    }
    if let Some(summary) = delivery_summary {
        println!("{summary}");
    }
    if !failures.is_empty() {
        return Err(failures.join("\n").into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Barrier;

    #[cfg(unix)]
    #[test]
    fn legacy_trace_must_end_with_the_expected_temporal_counterexample() {
        use std::os::unix::process::ExitStatusExt;
        let case = tlc_case!("LegacyStop", 0);
        let log = "Temporal properties were violated.\nmatchedQuietReads = 2";
        for status in [0, 42 << 8, 15, 12 << 8] {
            assert!(!case_passes(case, &ExitStatus::from_raw(status), log));
        }
        let expected = ExitStatus::from_raw(13 << 8);
        assert!(case_passes(case, &expected, log));
        assert!(!case_passes(
            case,
            &expected,
            "Temporal properties were violated."
        ));
    }

    #[test]
    fn only_an_explicit_admission_export_can_select_a_single_model() {
        assert!(!admission_only(None, None).unwrap());
        assert!(!admission_only(Some("vectors".as_ref()), None).unwrap());
        assert!(
            admission_only(Some("vectors".as_ref()), Some("--admission-only".as_ref())).unwrap()
        );
        assert!(admission_only(None, Some("--admission-only".as_ref())).is_err());
        assert!(admission_only(Some("vectors".as_ref()), Some("--unknown".as_ref())).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn missed_wake_requires_an_available_receipt_throughout_the_cycle() {
        use std::os::unix::process::ExitStatusExt;
        let case = tlc_case!("MissedDependencyWake", 0);
        assert_eq!(spec_for(case.name), "LifecycleProgress.tla");
        let state = r#"reply = TRUE
step |-> "Waiting", input |-> 0, writes |-> 1, merged |-> 2,"#;
        let log = format!(
            "Temporal properties were violated.\nState 1: <Read ...>\n{state}\nturn = \"Peer\"\nState 2: <Tick ...>\n{state}\nturn = \"Service\"\nBack to state 1: <Tick ...>"
        );
        let status = ExitStatus::from_raw(13 << 8);
        assert!(case_passes(case, &status, &log));
        assert!(!case_passes(case, &ExitStatus::from_raw(12 << 8), &log));
        for (from, to) in [
            ("Back to state 1", "Back to state 3"),
            ("Back to state", "Stuttering"),
            (": <Tick ", ": <Crash "),
            ("Service", "Peer"),
            ("reply = TRUE", "reply = FALSE"),
            ("merged |-> 2", "merged |-> 0"),
            ("input |-> 0", "input |-> 2"),
            ("Waiting", "Ready"),
        ] {
            assert!(!case_passes(
                case,
                &status,
                &log.replacen(from, to, if from == ": <Tick " { 2 } else { 1 })
            ));
        }
    }

    #[test]
    fn case_inventory_is_preserved() {
        assert_eq!(CASES.len(), 84);
        let mut names = std::collections::HashSet::new();
        assert!(CASES.iter().all(|case| names.insert(case.name)));
    }

    #[cfg(unix)]
    #[test]
    fn candidate_mutations_require_expected_action_and_invariant() {
        use std::os::unix::process::ExitStatusExt;

        let mutations = CASES.iter().filter_map(|case| {
            candidate_counterexample(case.name).map(|expectations| (*case, expectations))
        });
        let mut count = 0;
        for (case, (invariant, actions)) in mutations {
            count += 1;
            let expected_exit = ExitStatus::from_raw(12 << 8);
            let invariant = format!("Invariant {invariant} is violated.");
            let log = format!("{invariant}\n{}", actions.join("\n"));
            assert!(case_passes(case, &expected_exit, &log));
            assert!(!case_passes(case, &ExitStatus::from_raw(0), &log));
            assert!(!case_passes(
                case,
                &expected_exit,
                &log.replace(&invariant, "")
            ));
            for action in actions {
                assert!(!case_passes(case, &expected_exit, &log.replace(action, "")));
            }
        }
        assert_eq!(count, 11);
    }

    #[test]
    fn concurrent_cases_get_independent_model_and_temp_directories() {
        let source = tempfile::tempdir().unwrap();
        let temp = tempfile::tempdir().unwrap();
        fs::write(source.path().join("Queue.tla"), "model").unwrap();
        fs::write(source.path().join("Contract.tla"), "contract").unwrap();
        fs::write(source.path().join("Queue0.cfg"), "first").unwrap();
        fs::write(source.path().join("Queue1.cfg"), "second").unwrap();
        let cases = [tlc_case!("Queue0", 32), tlc_case!("Queue1", 3744)];
        let workspaces = run_bounded(&cases, 2, |case| {
            prepare_case(*case, source.path(), temp.path())
        });
        let first = workspaces[0].as_ref().unwrap();
        let second = workspaces[1].as_ref().unwrap();

        assert_ne!(first.directory, second.directory);
        assert_ne!(
            first.directory.join("java-tmp"),
            second.directory.join("java-tmp")
        );
        assert_eq!(
            fs::read_to_string(first.directory.join("Queue0.cfg")).unwrap(),
            "first"
        );
        assert_eq!(
            fs::read_to_string(second.directory.join("Queue1.cfg")).unwrap(),
            "second"
        );
        assert_eq!(
            fs::read_to_string(first.directory.join("Queue.tla")).unwrap(),
            "model"
        );
        assert_eq!(
            fs::read_to_string(second.directory.join("Queue.tla")).unwrap(),
            "model"
        );

        fs::write(first.directory.join("vectors.dump"), "first output").unwrap();
        assert!(!second.directory.join("vectors.dump").exists());
    }

    #[test]
    fn bounded_runner_preserves_order_and_respects_the_limit() {
        let items = [0, 1, 2, 3, 4, 5, 6, 7];
        let barrier = Barrier::new(TLC_CONCURRENCY);
        let active = AtomicUsize::new(0);
        let maximum = AtomicUsize::new(0);
        let results = run_bounded(&items, TLC_CONCURRENCY, |item| {
            let current = active.fetch_add(1, Ordering::SeqCst) + 1;
            maximum.fetch_max(current, Ordering::SeqCst);
            barrier.wait();
            active.fetch_sub(1, Ordering::SeqCst);
            Ok(*item)
        });

        assert_eq!(maximum.load(Ordering::SeqCst), TLC_CONCURRENCY);
        assert_eq!(results, items.into_iter().map(Ok).collect::<Vec<_>>());
    }

    #[test]
    fn failures_propagate_without_skipping_sibling_cases() {
        let items = [0, 1, 2, 3, 4];
        let completed = AtomicUsize::new(0);
        let results = run_bounded(&items, 2, |item| {
            completed.fetch_add(1, Ordering::SeqCst);
            if *item == 2 {
                Err("synthetic TLC failure".to_string())
            } else {
                Ok(*item)
            }
        });

        assert_eq!(completed.load(Ordering::SeqCst), items.len());
        assert_eq!(results[0], Ok(0));
        assert_eq!(results[1], Ok(1));
        assert_eq!(results[2], Err("synthetic TLC failure".to_string()));
        assert_eq!(results[3], Ok(3));
        assert_eq!(results[4], Ok(4));
    }

    #[test]
    fn empty_inventory_with_zero_limit_is_empty() {
        let items: [usize; 0] = [];
        let results: Vec<Result<usize, String>> = run_bounded(&items, 0, |item| Ok(*item));
        assert!(results.is_empty());
    }

    #[test]
    fn zero_limit_runs_nonempty_inventory_serially() {
        let items = [1, 2, 3];
        let active = AtomicUsize::new(0);
        let maximum = AtomicUsize::new(0);
        let results = run_bounded(&items, 0, |item| {
            let current = active.fetch_add(1, Ordering::SeqCst) + 1;
            maximum.fetch_max(current, Ordering::SeqCst);
            active.fetch_sub(1, Ordering::SeqCst);
            Ok(*item)
        });

        assert_eq!(maximum.load(Ordering::SeqCst), 1);
        assert_eq!(results, items.into_iter().map(Ok).collect::<Vec<_>>());
    }

    #[test]
    fn worker_panics_are_reported_without_skipping_remaining_items() {
        let items = [0, 1, 2];
        let completed = AtomicUsize::new(0);
        let results = run_bounded(&items, 2, |item| {
            completed.fetch_add(1, Ordering::SeqCst);
            if *item == 0 {
                panic!("synthetic worker panic");
            }
            Ok(*item)
        });

        assert_eq!(completed.load(Ordering::SeqCst), items.len());
        assert_eq!(results[0], Err("verification worker panicked".to_string()));
        assert_eq!(results[1], Ok(1));
        assert_eq!(results[2], Ok(2));
    }
}
