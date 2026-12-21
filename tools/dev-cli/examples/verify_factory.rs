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

use sha2::{Digest, Sha256};
use std::{env, error::Error, fs, path::Path, process::Command};

const SHA256: &str = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88";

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
    // Pin reachable counts to catch accidental weakening of Next or a vacuous Init.
    // The queue counts also match the independent Rust exploration.
    for (case, distinct) in [
        ("Admission", 1152),
        ("Artifacts", 4104),
        ("WorkerQA", 111),
        ("QaRepair", 144),
        ("UnsafeQaRepair", 0),
        ("WorkerPool", 16),
        ("GuestQueue", 6),
        ("GuestRace", 0),
        ("CoupledPool", 0),
        ("MacSlots", 608),
        ("DirtyMac", 0),
        ("StaleQA", 0),
        ("RoleDispatch", 45),
        ("Attention", 40),
        ("Wake", 46080),
        ("Foreman", 128),
        ("TaskRecovery", 3072),
        ("Reconcile", 1552),
        ("UnsafeRecheck", 0),
        ("Adoption", 353),
        ("Stranded", 0),
        ("FactoryService", 84),
        ("UnsafeService", 0),
        ("PromptRotation", 112),
        ("UnsafePromptRotation", 0),
        ("IssueGate", 43),
        ("CodexRead", 2880),
        ("CodexSignals", 316),
        ("OwnershipDeadline", 123),
        ("MissedDeadline", 0),
        ("Continuation", 40),
        ("TrustAdvice", 0),
        ("StopRecovery", 144),
        ("MissedTimer", 0),
        ("LegacyStop", 0),
        ("FailureJournal", 300),
        ("LostFailure", 0),
        ("ErasedFailure", 0),
        ("ExecutorProgress", 246),
        ("Orphan", 0),
        ("Stale", 0),
        ("RefillProgress", 7296),
        ("StrandRefill", 0),
        ("ForgetRefill", 0),
        ("SerialRefill", 0),
        ("FloorProgress", 632),
        ("NoWatchdog", 0),
        ("FalseGreen", 0),
        ("FaultRecovery", 74),
        ("SilentFault", 0),
        ("UnsafeAdmission", 0),
        ("FrozenProbe", 0),
        ("ObserverProgress", 289),
        ("RestartFirst", 0),
        ("Queue0", 32),
        ("Queue1", 3744),
        ("Queue2", 13728),
        ("Delivery", 1888),
        ("Blind", 0),
    ] {
        let spec = match case {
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
            "FactoryService" | "UnsafeService" => "FactoryService.tla",
            "PromptRotation" | "UnsafePromptRotation" => "PromptRotation.tla",
            "IssueGate" => "IssueGate.tla",
            "CodexRead" => "CodexRead.tla",
            "CodexSignals" => "CodexSignals.tla",
            "OwnershipDeadline" | "MissedDeadline" => "OwnershipDeadline.tla",
            "Continuation" | "TrustAdvice" => "Continuation.tla",
            "StopRecovery" | "LegacyStop" | "MissedTimer" => "StopRecovery.tla",
            "ObserverProgress" | "RestartFirst" => "ObserverProgress.tla",
            "FaultRecovery" | "SilentFault" | "UnsafeAdmission" | "FrozenProbe" => {
                "FaultRecovery.tla"
            }
            "ExecutorProgress" | "Stale" | "Orphan" => "ExecutorProgress.tla",
            "RefillProgress" | "SerialRefill" | "StrandRefill" | "ForgetRefill" => {
                "RefillProgress.tla"
            }
            "FloorProgress" | "NoWatchdog" | "FalseGreen" => "FloorProgress.tla",
            "FailureJournal" | "LostFailure" | "ErasedFailure" => "FailureJournal.tla",
            "Delivery" => "Delivery.tla",
            _ => "Queue.tla",
        };
        let config = format!("{case}.cfg");
        let dir = temp.path().join(case);
        fs::create_dir(&dir)?;
        for name in [spec, &config, "Contract.tla"] {
            fs::copy(root.join(name), dir.join(name))?;
        }
        if spec == "StopRecovery.tla" {
            fs::copy(root.join("CodexSignals.tla"), dir.join("CodexSignals.tla"))?;
        }
        let output = Command::new("java")
            .current_dir(&dir)
            .args(["-XX:+UseParallelGC", "-Xmx1g", "-cp"])
            .arg(&jar)
            .args([
                "tlc2.TLC", "-workers", "1", "-fp", "0", "-seed", "42", "-dump", "vectors",
                "-config", &config, spec,
            ])
            .output()?;
        let log = String::from_utf8(output.stdout)?;
        println!("--- {case} ---\n{log}");
        eprint!("{}", String::from_utf8_lossy(&output.stderr));
        let passed = if case == "GuestRace" {
            output.status.code() == Some(12)
                && log.contains("Invariant Ordered is violated.")
                && log.contains("State 2: <Overtake")
        } else if case == "UnsafeQaRepair" {
            output.status.code() == Some(12)
                && log.contains("Invariant Safe is violated.")
                && log.contains("State 2: <Observe")
        } else if matches!(case, "LostFailure" | "ErasedFailure") {
            output.status.code() == Some(12) && log.contains("Invariant Inspectable is violated.")
        } else if matches!(case, "Orphan" | "Stale") {
            output.status.code() == Some(13)
                && log.contains("Temporal properties were violated.")
                && log.contains("Back to state")
                && if case == "Orphan" {
                    log.contains("dirty = {1}") && log.contains("step = \"scan\"")
                } else {
                    log.contains("decision = <<1, 0>>")
                }
        } else if case == "SerialRefill" {
            output.status.code() == Some(13)
                && log.contains("Temporal properties were violated.")
                && log.contains("peer = TRUE")
                && log.contains("step = \"Scan\"")
                && log.contains("Back to state")
        } else if matches!(case, "ForgetRefill" | "StrandRefill") {
            let stalled = if case == "ForgetRefill" {
                "Confirm"
            } else {
                "Refresh"
            };
            output.status.code() == Some(12)
                && log.contains("Invariant WithinBudget is violated.")
                && log.contains(&format!("step = \"{stalled}\""))
                && log.contains("gap = 41")
        } else if case == "NoWatchdog" {
            output.status.code() == Some(12) && log.contains("Invariant NoDeadlock is violated")
        } else if case == "FalseGreen" {
            output.status.code() == Some(12) && log.contains("Invariant Visible is violated")
        } else if case == "SilentFault" {
            output.status.code() == Some(12) && log.contains("Invariant Classified is violated.")
        } else if case == "UnsafeAdmission" {
            output.status.code() == Some(12) && log.contains("Invariant Bounded is violated.")
        } else if case == "FrozenProbe" {
            output.status.code() == Some(11) && log.contains("Deadlock reached.")
        } else if case == "MissedDeadline" {
            output.status.code() == Some(12)
                && log.contains("Invariant Deadline is violated.")
                && log.contains("age = 120")
        } else if case == "RestartFirst" {
            output.status.code() == Some(13)
                && log.contains("Temporal properties were violated.")
                && log.contains("broken = {1}")
                && log.contains("unread = 1..5")
        } else if case == "TrustAdvice" {
            output.status.code() == Some(12)
                && log.contains("Invariant Safe is violated.")
                && log.contains("State 5: <Dispatch")
        } else if case == "MissedTimer" {
            output.status.code() == Some(13)
                && log.contains("Temporal properties were violated")
                && log.contains(r#"history = "Timer""#)
                && log.contains("available = TRUE")
                && log.contains("matchedQuietReads = 0")
        } else if case == "LegacyStop" {
            !output.status.success()
                && log.contains("Temporal properties were violated")
                && log.contains("matchedQuietReads = 2")
        } else if case == "UnsafeRecheck" {
            output.status.code() == Some(12)
                && log.contains("Invariant Safety is violated.")
                && log.contains("State 2:")
                && log.contains("mode = \"Unverified\"")
                && log.contains("phase = \"Claimed\"")
        } else if case == "UnsafeService" {
            output.status.code() == Some(12)
                && log.contains("Invariant Safety is violated.")
                && log.contains("State 8:")
                && log.contains("trace = <<1, 2, 3, 4, 5, 12, 13>>")
                && log.contains("external = 2")
        } else if case == "UnsafePromptRotation" {
            output.status.code() == Some(12)
                && log.contains("Invariant Safety is violated.")
                && log.contains("State 4: <UnsafeCommit")
                && log.contains("fault = \"protection\"")
                && log.contains("pin = \"new\"")
        } else if case == "Stranded" {
            output.status.code() == Some(13)
                && log.contains("Temporal properties were violated.")
                && log.contains("State 4: <Block")
                && log.contains("State 5: Stuttering")
                && log.contains("issueTip = \"Child\"")
                && log.contains("taskTip = \"Child\"")
                && log.contains("head = \"Old\"")
        } else if case == "CoupledPool" {
            output.status.code() == Some(13)
                && log.contains("Temporal properties were violated.")
                && log.contains("started = 2")
                && log.contains("Back to state")
        } else if case == "DirtyMac" {
            output.status.code() == Some(12)
                && log.contains("Invariant Safety is violated.")
                && log.contains("State 4: <Acquire")
        } else if case == "StaleQA" {
            output.status.code() == Some(12)
                && log.contains("Invariant Safety is violated.")
                && log.contains("frozen = 1")
                && log.contains("promoted = 2")
        } else if case == "Blind" {
            output.status.code() == Some(12)
                && log.contains("Invariant OneWorker is violated.")
                && log.contains("State 7:")
                && log.contains("\"Duplicate\"")
        } else {
            output.status.success()
                && log.contains("Model checking completed. No error has been found.")
                && log.contains(&format!(
                    ", {distinct} distinct states found, 0 states left on queue."
                ))
        };
        if passed && case == "QaRepair" {
            executor::repair(&dir.join("vectors.dump"))?;
        }
        if passed && case == "ExecutorProgress" {
            executor::verify(&dir.join("vectors.dump"))?;
        }
        if passed && case == "FaultRecovery" {
            health::verify(&dir.join("vectors.dump"))?;
        }
        if passed && case == "Admission" {
            let vectors = dir.join("vectors.dump");
            admission::verify(&vectors)?;
            if let Some(output) = env::args_os().nth(2) {
                fs::copy(&vectors, output)?;
            }
        }
        if passed && case == "Artifacts" {
            artifacts::verify(&dir.join("vectors.dump"))?;
        }
        if passed && case == "RoleDispatch" {
            roles::verify(&dir.join("vectors.dump"))?;
        }
        if passed && case == "Attention" {
            attention::verify(&dir.join("vectors.dump"))?;
        }
        if passed && case == "Wake" {
            wake::verify(&dir.join("vectors.dump"))?;
        }
        if passed && case == "Foreman" {
            foreman::verify(&dir.join("vectors.dump"))?;
        }
        if passed && case == "TaskRecovery" {
            recovery::verify(&dir.join("vectors.dump"))?;
        }
        if passed && case == "FactoryService" {
            service::verify(&dir.join("vectors.dump"))?;
        }
        if passed && case == "IssueGate" {
            issue_gate::verify(&dir.join("vectors.dump"))?;
        }
        if passed && case == "CodexRead" {
            codex::verify_reads(&dir.join("vectors.dump"))?;
        }
        if passed && case == "CodexSignals" {
            codex::verify(&dir.join("vectors.dump"))?;
        }
        if !passed {
            return Err(format!("unexpected TLC result for {case}: {}", output.status).into());
        }
    }
    queue::verify(&root, &jar)?;
    delivery::verify(&root, &jar)?;
    Ok(())
}
