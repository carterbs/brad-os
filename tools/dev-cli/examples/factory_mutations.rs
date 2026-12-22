//! Focused mutation tests for scheduler transitions.
//! See ../factory-mutations.md for the failure contract.
use std::{
    error::Error,
    fs,
    path::{Path, PathBuf},
    process::{Command, Output},
};

#[path = "verify_factory/admission.rs"]
mod admission;
type Result<T> = std::result::Result<T, Box<dyn Error>>;
const SOURCE: &str = "tools/dev-cli/src/factory";

struct Mutation {
    name: &'static str,
    file: &'static str,
    original: &'static str,
    replacement: &'static str,
    test: &'static str,
    test_file: &'static str,
    // Unique snippet beginning at the specific assertion we expect to kill this mutant.
    assertion: &'static str,
}

const MUTATIONS: &[Mutation] = &[
    Mutation {
        name: "strand a completed worker after a timer",
        file: "service/observe.rs",
        original: r#"Some("sleep") => {"#,
        replacement: r#"Some("unrecognizedTimer") => {"#,
        test: "factory::service::observe::tests::completed_timer_releases_escalated_writer_only_after_two_quiet_reads",
        test_file: "service/observe.rs",
        assertion: "assert_eq!(after.runs[&2].stopped.is_some(), !busy);",
    },
    Mutation {
        name: "attempt to delete a running guest",
        file: "vm/host.rs",
        original: r#"info["State"] == "stopped" && info["Running"] == false && permit.active()"#,
        replacement: "permit.active()",
        test: "factory::vm::host::restart_reclaims_only_confirmed_stopped_disks",
        test_file: "vm/host.rs",
        assertion: r#"assert!(!root.join("unexpected").exists());"#,
    },
    Mutation {
        name: "admit a changed pool with an obsolete guest receipt",
        file: "vm/qualification.rs",
        original: "is_ok_and(|r| r == v)",
        replacement: "is_ok_and(|_| true)",
        test: "factory::vm::qualification::changed_pool_or_unrelated_journey_cannot_qualify",
        test_file: "vm/qualification.rs",
        assertion: "assert!(!qualified(root));\n        assert!(record",
    },
    Mutation {
        name: "adopt after publication moved",
        file: "reconcile.rs",
        original: "remote.observe(r)? == (tip, base)",
        replacement: "true",
        test: "factory::reconcile::tests::adopt_only_the_confirmed_blocked_publication",
        test_file: "reconcile/tests.rs",
        assertion: "assert!(execute(&mut db, &r, &mut moved).is_err());",
    },
    Mutation {
        name: "release a Codex claim before worker stop",
        file: "codex/mod.rs",
        original: "(Ownership::Stopped, Self::Submitted) => Report::Submitted,",
        replacement: "(_, Self::Submitted) => Report::Submitted,",
        test: "factory::codex::tests::reconcile_after_restart_requires_same_session_and_fresh_post_stop_evidence",
        test_file: "codex/tests.rs",
        assertion: "assert_eq!(change.unwrap().state.claims().len(), 1);\n        drop(db);",
    },
    Mutation {
        name: "over-admit by one runner slot",
        file: "queue.rs",
        original: "runner.limit = runner.limit.min(*v);",
        replacement: "runner.limit = runner.limit.min(v.saturating_add(1));",
        test: "factory::queue::tests::recorded_capacity_applies_during_refill_and_diagnostics",
        test_file: "queue.rs",
        assertion: "assert_eq!(\n            s.wait_reason(&p, 1, \"plan\"),",
    },
    Mutation {
        name: "release ownership after losing the receipt",
        file: "queue.rs",
        original: "r.phase = RunPhase::Unknown;",
        replacement: "r.phase = RunPhase::Unknown; r.stopped = Some(self.now);",
        test: "factory::queue::tests::unknown_occupies_one_of_five_until_final_receipt",
        test_file: "queue.rs",
        assertion: "assert_eq!(s.runs.len(), 5);\n        assert!(s",
    },
    Mutation {
        name: "reserve without dispatch",
        file: "queue.rs",
        original: "self.emit(Effect::Launch {",
        replacement: "drop(Effect::Launch {",
        test: "factory::control_tests::proposal_is_inert_and_can_be_promoted_once",
        test_file: "control_tests.rs",
        assertion: "assert!(s\n        .pending\n        .values()\n        .any(|e| matches!(e,Effect::Launch",
    },
    Mutation {
        name: "merge without evidence for the current attempt",
        file: "integration.rs",
        original: "verified_tasks.get(k)==Some(&r)",
        replacement: "verified_tasks.get(k).is_none_or(|observed|observed==&r)",
        test: "factory::tests::guarded_merge_cancellation_and_reconciliation",
        test_file: "tests.rs",
        assertion: "assert!(decide(\n        &s,\n        &input(\n            &s,\n            Command::Receipt {\n                key: gate.clone(),",
    },
    Mutation {
        name: "advance the release boundary during processing",
        file: "delivery.rs",
        original: "Some(PollGroup(id))",
        replacement: "self.boundary = Some(b.sha.clone()); Some(PollGroup(id))",
        test: "factory::delivery::tests::freeze_and_reconcile",
        test_file: "delivery/tests.rs",
        assertion: r#"assert_eq!(l.boundary.as_deref(), Some("m0"));"#,
    },
    Mutation {
        name: "ignore a stricter main review policy",
        file: "github/protection.rs",
        original: "main_reviews != reviews",
        replacement: "false",
        test: "factory::store::cutover::tests::paired_review_policy_and_capabilities",
        test_file: "store/cutover/tests.rs",
        assertion: r#"assert!(!accepts("main", true, stricter));"#,
    },
    Mutation {
        name: "skip the CI baseline",
        file: "github/cutover.rs",
        original: "!api.contains(&main, BASELINE)",
        replacement: "false",
        test: "factory::store::cutover::tests::only_proven_descendants",
        test_file: "store/cutover/tests.rs",
        assertion: "assert!(verify(&newer, &ahead, \"ahead\", false, true).is_none());",
    },
    Mutation {
        name: "accept diverged integration",
        file: "github/cutover.rs",
        original: "!api.contains(&integration, &main)",
        replacement: "false",
        test: "factory::store::cutover::tests::only_proven_descendants",
        test_file: "store/cutover/tests.rs",
        assertion: "assert!(verify(BASELINE, &ahead, \"diverged\", true, true).is_none());",
    },
    Mutation {
        name: "commit despite changed evidence",
        file: "store/cutover.rs",
        original: "refs()? == proof",
        replacement: "true",
        test: "factory::store::cutover::tests::pin_only_migration_preserves_approved_work",
        test_file: "store/cutover/tests.rs",
        assertion: "assert!(raced.is_err());",
    },
];

fn copy_sources(from: &Path, to: &Path) -> Result<()> {
    fs::create_dir_all(to)?;
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let dest = to.join(entry.file_name());
        let kind = entry.file_type()?;
        if kind.is_dir() {
            copy_sources(&entry.path(), &dest)?;
        } else if kind.is_file()
            && (entry.file_name() == "CODEX_VERSION"
                || entry.file_name() == "refresh.py"
                || entry.file_name() == "synthetic.plist"
                || entry.file_name() == "Journey.yml"
                || entry.path().extension().is_some_and(|ext| ext == "rs"))
        {
            fs::copy(entry.path(), dest)?;
        }
    }
    Ok(())
}

#[test]
fn stage_includes_all_factory_prompts() -> Result<()> {
    let temp = tempfile::tempdir()?;
    stage(temp.path())?;
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/prompts");
    let dest = temp.path().join("factory/prompts");
    for prompt in fs::read_dir(source)? {
        let prompt = prompt?;
        if prompt.file_type()?.is_file() && prompt.path().extension().is_some_and(|e| e == "md") {
            let staged = dest.join(prompt.file_name());
            assert!(staged.is_file(), "missing prompt {staged:?}");
            assert_eq!(fs::read(prompt.path())?, fs::read(staged)?);
        }
    }
    Ok(())
}

fn stage(workspace: &Path) -> Result<()> {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let prompts = Path::new("factory/prompts");
    fs::create_dir_all(workspace.join(prompts))?;
    // Mirror the prompt inputs compiled into the host. Never follow links.
    for entry in fs::read_dir(root.join(prompts))? {
        let entry = entry?;
        if entry.file_type()?.is_file() && entry.path().extension().is_some_and(|e| e == "md") {
            fs::copy(
                entry.path(),
                workspace.join(prompts).join(entry.file_name()),
            )?;
        }
    }
    fs::create_dir_all(workspace.join("tools/dev-cli/tests/fixtures"))?;
    for file in [
        "tools/dev-cli/tests/fixtures/KeychainJourney.swift",
        "Cargo.toml",
        "Cargo.lock",
        "factory/agents.toml",
    ] {
        fs::copy(root.join(file), workspace.join(file))?;
    }
    // Keep workspace membership and the lockfile identical in the staged checkout.
    let mcp = Path::new("factory/mcp");
    copy_sources(
        &root.join(mcp).join("src"),
        &workspace.join(mcp).join("src"),
    )?;
    fs::copy(
        root.join(mcp).join("Cargo.toml"),
        workspace.join(mcp).join("Cargo.toml"),
    )?;
    for package in ["arch-lint", "brados-cli", "dev-cli"] {
        let path = Path::new("tools").join(package);
        let src = root.join(&path);
        let dest = workspace.join(&path);
        copy_sources(&src.join("src"), &dest.join("src"))?;
        fs::copy(src.join("Cargo.toml"), dest.join("Cargo.toml"))?;
    }
    Ok(())
}

// Cargo fingerprints are not an isolation boundary between copies of the
// same package. Never let a staged crate write into the invoking checkout.
fn isolated_cargo(workspace: &Path, subcommand: &str) -> Command {
    let mut cmd = Command::new(env!("CARGO"));
    cmd.current_dir(workspace)
        .env_remove("CARGO_TARGET_DIR")
        .env_remove("CARGO_BUILD_BUILD_DIR")
        .env("CARGO_PROFILE_TEST_DEBUG", "0")
        .env("CARGO_PROFILE_DEV_DEBUG", "0")
        .env("CARGO_INCREMENTAL", "1")
        .args([
            subcommand,
            "--locked",
            "--offline",
            "-p",
            "dev-cli",
            "--target-dir",
        ])
        .arg(workspace.join("target"));
    cmd
}

fn test(workspace: &Path, cases: &[Mutation]) -> Result<Output> {
    Ok(isolated_cargo(workspace, "test")
        .arg("--lib")
        .args(["--", "--exact", "--test-threads=1", "--format=pretty"])
        .args(cases.iter().map(|c| c.test))
        .env("CARGO_TERM_COLOR", "never")
        .env("RUST_BACKTRACE", "0")
        .output()?)
}

fn unique(source: &str, needle: &str) -> Result<usize> {
    let mut matches = source.match_indices(needle);
    match (matches.next(), matches.next()) {
        (Some((index, _)), None) => Ok(index),
        _ => Err(format!("expected exactly one source match for {needle:?}").into()),
    }
}

fn verify(workspace: &Path, mutation: Option<&Mutation>) -> Result<()> {
    let cases = mutation.map_or(MUTATIONS, std::slice::from_ref);
    let output = test(workspace, cases)?;
    let stdout = String::from_utf8(output.stdout)?;
    let stderr = String::from_utf8(output.stderr)?;
    let passed = if let Some(m) = mutation {
        let path = format!("{SOURCE}/{}", m.test_file);
        let source = fs::read_to_string(workspace.join(&path))?;
        let offset = unique(&source, m.assertion)?;
        let line = source[..offset].bytes().filter(|&b| b == b'\n').count() + 1;
        let log = format!("{stdout}\n{stderr}");
        output.status.code() == Some(101)
            && stdout.contains(&format!("test {} ... FAILED", m.test))
            && stdout.contains("test result: FAILED. 0 passed; 1 failed;")
            && log.contains(&format!("panicked at {path}:{line}:"))
            && log.contains("assertion")
    } else {
        output.status.success()
            && cases
                .iter()
                .all(|m| stdout.contains(&format!("test {} ... ok", m.test)))
    };
    if !passed {
        return Err(format!(
            "unexpected test outcome ({})\n{stdout}\n{stderr}",
            output.status
        )
        .into());
    }
    Ok(())
}

// Run the exact same production-vs-TLC comparison inside the isolated build.
// A compiler error, a broken baseline or an incomplete dump cannot kill a mutant.
fn differential(workspace: &Path, dump: &Path, mutated: bool) -> Result<()> {
    let examples = workspace.join("tools/dev-cli/examples");
    fs::create_dir_all(examples.join("verify_factory"))?;
    fs::copy(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("examples/verify_factory/admission.rs"),
        examples.join("verify_factory/admission.rs"),
    )?;
    fs::write(
        examples.join("probe.rs"),
        r#"#[path="verify_factory/admission.rs"] mod admission;
fn main()->Result<(),Box<dyn std::error::Error>> {
    admission::verify(std::path::Path::new(&std::env::args_os().nth(1).unwrap()))
}"#,
    )?;
    let result = isolated_cargo(workspace, "run")
        .args(["--example", "probe"])
        .arg("--")
        .arg(dump)
        .output()?;
    let stderr = String::from_utf8(result.stderr)?;
    if mutated {
        if result.status.code() != Some(1)
            || !stderr.contains("TLC decision")
            || !stderr.contains("Rust launches")
        {
            return Err(format!("missing TLC counterexample: {stderr}").into());
        }
        println!(
            "Expected counterexample: {}",
            stderr.lines().last().unwrap_or_default()
        );
    } else if !result.status.success() {
        return Err(format!("TLC baseline failed: {stderr}").into());
    }
    Ok(())
}

// Shard zero owns the TLC differential and must receive its fresh dump.
// All other jobs independently stage and test their own unmodified baseline.
fn selection(args: Vec<std::ffi::OsString>) -> Result<(Vec<&'static Mutation>, Option<PathBuf>)> {
    let (shard, dump) = match args.as_slice() {
        [] => (None, None),
        [file] if !file.to_string_lossy().starts_with('-') => (None, Some(PathBuf::from(file))),
        [flag, id, file] if flag == "--shard" && id == "0" => (Some(0), Some(PathBuf::from(file))),
        [flag, id] if flag == "--shard" => {
            let n = id.to_str().ok_or("invalid shard")?.parse::<usize>()?;
            if !(1..=4).contains(&n) {
                return Err(
                    "expected mutation shard 1 through 4 or shard 0 with an admission dump".into(),
                );
            }
            (Some(n), None)
        }
        _ => return Err("expected [dump] or --shard N [dump for shard 0]".into()),
    };
    let mut index = 0;
    let mut selected = vec![];
    for mutation in MUTATIONS {
        let group = if mutation.original.starts_with("runner.limit =") {
            0
        } else {
            let n = 1 + index % 4;
            index += 1;
            n
        };
        if shard.is_none_or(|n| n == group) {
            selected.push(mutation);
        }
    }
    if selected.is_empty() {
        return Err("empty mutation shard".into());
    }
    Ok((selected, dump))
}

fn main() -> Result<()> {
    let args = std::env::args_os().skip(1).collect::<Vec<_>>();
    if let [mode, path] = args.as_slice() {
        if mode == "--check-clean" {
            return admission::verify(Path::new(path));
        }
    }
    let (mutations, dump) = selection(args)?;
    let dump = dump.map(fs::canonicalize).transpose()?;
    let temp = tempfile::tempdir()?;
    let workspace = temp.path();
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    stage(workspace)?;
    println!("Checking unmodified scheduler");
    verify(workspace, None)?;
    if let Some(path) = &dump {
        differential(workspace, path, false)?;
    }
    for m in mutations {
        println!("Injecting fault: {}", m.name);
        let source = workspace.join(SOURCE).join(m.file);
        let original = fs::read_to_string(&source)?;
        let index = unique(&original, m.original)?;
        if original[..index].contains("#[cfg(test)]\nmod tests {") {
            return Err("mutation must target production code".into());
        }
        fs::write(&source, original.replacen(m.original, m.replacement, 1))?;
        verify(workspace, Some(m))?;
        if m.original.starts_with("runner.limit =") {
            if let Some(path) = &dump {
                differential(workspace, path, true)?;
                // Before restoring the mutant or tearing its workspace down,
                // build a clean verifier in the original target. A leak from
                // staged Cargo outputs must fail the same 1,152 decisions.
                if !Command::new(env!("CARGO"))
                    .current_dir(&root)
                    .args([
                        "run",
                        "--locked",
                        "--offline",
                        "-p",
                        "dev-cli",
                        "--example",
                        "factory_mutations",
                        "--",
                        "--check-clean",
                    ])
                    .arg(path)
                    .status()?
                    .success()
                {
                    return Err("mutated artifacts contaminated the clean admission check".into());
                }
                println!("Clean checkout still matches all admission decisions");
            }
        }
        fs::write(source, original)?;
        println!("Killed by {}", m.test);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{isolated_cargo, selection, MUTATIONS};
    use std::collections::BTreeSet;

    #[test]
    fn every_production_fault_runs_exactly_once_across_ci() {
        let mut all = BTreeSet::new();
        let workflow = include_str!("../../../.github/workflows/ci.yml");
        assert!(workflow.contains("shard: [0, 1, 2, 3, 4]"));
        for shard in 0..=4 {
            let mut args = vec!["--shard".to_string(), shard.to_string()];
            if shard == 0 {
                args.push("vectors.dump".into());
            }
            let (selected, dump) = selection(args.iter().map(Into::into).collect()).unwrap();
            assert_eq!(dump.is_some(), shard == 0);
            assert!((1..=4).contains(&selected.len()));
            for item in selected {
                assert_eq!(item.original.starts_with("runner.limit ="), shard == 0);
                assert!(all.insert(item.name));
            }
        }
        assert_eq!(all.len(), MUTATIONS.len());
        assert_eq!(all.len(), 14);
        assert_eq!(selection(vec![]).unwrap().0.len(), 14);
        assert!(selection(vec!["vectors.dump".into()]).unwrap().1.is_some());
    }

    #[test]
    fn invalid_or_incomplete_shard_cannot_succeed() {
        for args in [
            "--shard",
            "--shard 0",
            "--shard 5",
            "--shard 2 dump",
            "--shard invalid",
            "--shard 0 dump extra",
            "--unknown",
        ] {
            assert!(
                selection(args.split_whitespace().map(Into::into).collect()).is_err(),
                "{args}"
            );
        }
    }
    #[test]
    fn test_and_differential_commands_ignore_the_parent_target() {
        let stage = tempfile::tempdir().unwrap();
        for action in ["test", "run"] {
            let cmd = isolated_cargo(stage.path(), action);
            let args = cmd.get_args().collect::<Vec<_>>();
            assert_eq!(
                args.last().unwrap(),
                &stage.path().join("target").as_os_str()
            );
            assert_eq!(args[args.len() - 2], "--target-dir");
            for name in ["CARGO_TARGET_DIR", "CARGO_BUILD_BUILD_DIR"] {
                assert!(cmd
                    .get_envs()
                    .any(|(key, value)| key == name && value.is_none()));
            }
        }
    }
}
