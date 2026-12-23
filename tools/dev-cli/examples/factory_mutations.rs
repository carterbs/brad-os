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
const SYNTHETIC_WRONG_DECISIONS: usize = 320;
const SYNTHETIC_COUNTEREXAMPLE: &str =
    "TLC decision [0, 0, 0, 0, 0, 0, 1, 0], Rust launches [] and claims []";
const OVER_ADMISSION_COUNTEREXAMPLE: &str =
    r#"TLC decision [0, 0, 0, 1, 0, 0, 0, 0], Rust launches [2] and claims [(\"2/plan\", 0)]"#;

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
        name: "accept an observation for a different source",
        file: "proof.rs",
        original: "self.head == assigned && github::valid_sha(assigned)",
        replacement: "github::valid_sha(assigned)",
        test: "factory::proof::tests::only_concrete_observations_for_the_exact_assignment_are_accepted",
        test_file: "proof.rs",
        assertion: "assert!(p.validate(&spec, &sha('f')).is_err());",
    },
    Mutation {
        name: "strand a consumer after verified delivery without a PR",
        file: "inputs.rs",
        original: "(Phase::Verified, Destination::Verified) if i.pr.is_none() => None,",
        replacement: "(Phase::Verified, Destination::Verified) if i.pr.is_none() => return None,",
        test: "factory::inputs::tests::verified_receipt_wakes_consumer_and_survives_restart_and_revision",
        test_file: "inputs.rs",
        assertion: r#"assert_eq!(s.issues[&2].tasks["a"].status, Status::Assigned(4));"#,
    },
    Mutation {
        name: "lose the checkpoint on the next assignment",
        file: "queue.rs",
        original: "let parent = task.last;",
        replacement: "let parent = None;",
        test: "factory::responsibility::tests::checkpoint_continues_without_charging_repairs_or_trusting_prose",
        test_file: "responsibility.rs",
        assertion: "assert_eq!(s.runs[&3].parent",
    },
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

fn fresh_workspace(parent: &Path, name: &str) -> Result<PathBuf> {
    let workspace = parent.join(name);
    fs::create_dir(&workspace)?;
    stage(&workspace)?;
    Ok(workspace)
}

fn synthetic_wrong_decisions(dump: &str, count: usize) -> Result<String> {
    let mut changed = 0;
    let mut lines = Vec::new();
    for line in dump.lines() {
        if changed >= count || !line.starts_with("decision = <<") {
            lines.push(line.to_string());
            continue;
        }
        let vector = line
            .strip_prefix("decision = <<")
            .and_then(|value| value.strip_suffix(">>"))
            .ok_or("unrecognized TLC admission state")?;
        let mut values = vector
            .split(", ")
            .map(str::parse::<u32>)
            .collect::<std::result::Result<Vec<_>, _>>()?;
        if values.len() != 8 {
            return Err("invalid admission vector".into());
        }
        values[6] = u32::from(values[6] == 0);
        lines.push(format!(
            "decision = <<{}>>",
            values
                .into_iter()
                .map(|value| value.to_string())
                .collect::<Vec<_>>()
                .join(", ")
        ));
        changed += 1;
    }
    if changed != count {
        return Err(format!("expected {count} decisions, found {changed}").into());
    }
    let mut output = lines.join("\n");
    if dump.ends_with('\n') {
        output.push('\n');
    }
    Ok(output)
}

// Cargo fingerprints are not an isolation boundary between copies of the
// same package. Never let a staged crate write into the invoking checkout.
fn isolated_cargo(workspace: &Path, subcommand: &str) -> Command {
    let mut cmd = Command::new(env!("CARGO"));
    cmd.current_dir(workspace)
        .env_remove("CARGO_TARGET_DIR")
        .env_remove("CARGO_BUILD_BUILD_DIR")
        // Keep dependency profiles compatible. Only local relinks omit symbols.
        .args(["--config", "profile.test.package.dev-cli.debug=0"])
        .args(["--config", "profile.dev.package.dev-cli.debug=0"])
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

// Copy ordinary files into a fresh directory. Never hard-link or follow
// symlinks back into the original checkout.
fn copy_artifact(from: &Path, to: &Path) -> Result<()> {
    let kind = from.symlink_metadata()?.file_type();
    if kind.is_dir() {
        fs::create_dir(to)?;
        for entry in fs::read_dir(from)? {
            let entry = entry?;
            copy_artifact(&entry.path(), &to.join(entry.file_name()))?;
        }
    } else if kind.is_file() {
        fs::copy(from, to)?;
        fs::File::open(to)?.set_modified(from.metadata()?.modified()?)?;
    }
    Ok(())
}

// Only Cargo's registry packages are eligible. In particular never copy
// local package fingerprints, examples, incremental caches or test programs.
fn seed_dependencies(source: &Path, workspace: &Path) -> Result<()> {
    let lock =
        fs::read_to_string(workspace.join("Cargo.lock"))?.parse::<toml_edit::DocumentMut>()?;
    let mut registry = std::collections::BTreeSet::new();
    let mut local = std::collections::BTreeSet::new();
    for package in lock["package"]
        .as_array_of_tables()
        .ok_or("invalid lockfile")?
    {
        let names = if package
            .get("source")
            .and_then(|v| v.as_str())
            .is_some_and(|s| s.starts_with("registry+"))
        {
            &mut registry
        } else {
            &mut local
        };
        let name = package["name"].as_str().ok_or("invalid package")?;
        let crate_name = name.replace('-', "_");
        names.extend([name.to_owned(), format!("lib{crate_name}"), crate_name]);
    }
    registry.retain(|name| !local.contains(name));
    for dir in [".fingerprint", "build", "deps"] {
        let path = source.join(dir);
        if !path.try_exists()? || !path.symlink_metadata()?.is_dir() {
            continue;
        }
        let dest = workspace.join("target/debug").join(dir);
        fs::create_dir_all(&dest)?;
        for entry in fs::read_dir(path)? {
            let entry = entry?;
            let file = entry.file_name();
            let name = file.to_string_lossy();
            // Cargo 1.100 groups outputs by package, then hash.
            if dir == "build" && registry.contains(name.as_ref()) {
                copy_artifact(&entry.path(), &dest.join(file))?;
                continue;
            }
            let Some((package, suffix)) = name.rsplit_once('-') else {
                continue;
            };
            let hash = suffix.split('.').next().unwrap_or_default();
            if registry.contains(package)
                && hash.len() == 16
                && hash.bytes().all(|b| b.is_ascii_hexdigit())
            {
                copy_artifact(&entry.path(), &dest.join(file))?;
            }
        }
    }
    Ok(())
}

fn test(workspace: &Path, cases: &[&Mutation]) -> Result<Output> {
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

fn verify(workspace: &Path, cases: &[&Mutation], mutation: Option<&Mutation>) -> Result<()> {
    let output = test(workspace, cases)?;
    let stdout = String::from_utf8(output.stdout)?;
    let stderr = String::from_utf8(output.stderr)?;
    if mutation.is_none() {
        eprintln!(
            "Baseline build: {} packages compiled",
            stderr.matches("Compiling ").count()
        );
    }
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
fn differential_matches(
    exit_code: Option<i32>,
    stderr: &str,
    expected_counterexample: Option<&str>,
) -> bool {
    match expected_counterexample {
        Some(expected) => exit_code == Some(1) && stderr.contains(expected),
        None => exit_code == Some(0),
    }
}

fn differential(
    workspace: &Path,
    dump: &Path,
    expected_counterexample: Option<&str>,
) -> Result<()> {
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
    if !differential_matches(result.status.code(), &stderr, expected_counterexample) {
        return Err(format!("unexpected TLC differential result: {stderr}").into());
    }
    if let Some(expected) = expected_counterexample {
        println!("Expected counterexample: {expected}");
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
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let workspace = fresh_workspace(temp.path(), "baseline")?;
    if std::env::var_os("FACTORY_SEED_DEPENDENCIES").as_deref() == Some(std::ffi::OsStr::new("1")) {
        seed_dependencies(&root.join("target/debug"), &workspace)?;
    }
    println!("Checking unmodified scheduler");
    verify(&workspace, &mutations, None)?;
    if let Some(path) = &dump {
        differential(&workspace, path, None)?;
        let wrong = temp.path().join("synthetic-admission-320.dump");
        fs::write(
            &wrong,
            synthetic_wrong_decisions(&fs::read_to_string(path)?, SYNTHETIC_WRONG_DECISIONS)?,
        )?;
        differential(&workspace, &wrong, Some(SYNTHETIC_COUNTEREXAMPLE))?;
        println!("Rejected {SYNTHETIC_WRONG_DECISIONS} incorrect synthetic admission decisions");
    }
    for m in mutations {
        println!("Injecting fault: {}", m.name);
        stage(&workspace)?;
        let source = workspace.join(SOURCE).join(m.file);
        let original = fs::read_to_string(&source)?;
        let index = unique(&original, m.original)?;
        if original[..index].contains("#[cfg(test)]\nmod tests {") {
            return Err("mutation must target production code".into());
        }
        fs::write(&source, original.replacen(m.original, m.replacement, 1))?;
        verify(&workspace, &[m], Some(m))?;
        if m.original.starts_with("runner.limit =") {
            if let Some(path) = &dump {
                differential(
                    &workspace,
                    path,
                    Some(OVER_ADMISSION_COUNTEREXAMPLE),
                )?;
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
        println!("Killed by {}", m.test);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{
        differential_matches, fresh_workspace, isolated_cargo, selection, synthetic_wrong_decisions,
        MUTATIONS, OVER_ADMISSION_COUNTEREXAMPLE, SYNTHETIC_COUNTEREXAMPLE,
    };
    use std::collections::BTreeSet;

    #[test]
    fn only_private_copies_of_registry_dependencies_enter_the_stage() -> super::Result<()> {
        use std::fs;
        let original = tempfile::tempdir()?;
        let stage = tempfile::tempdir()?;
        super::stage(stage.path())?;
        let source = original.path();
        let dependency = "deps/libregex-0123456789abcdef.rlib";
        let fingerprint = ".fingerprint/regex-0123456789abcdef/lib-regex";
        let excluded = [
            "deps/libdev_cli-0123456789abcdef.rlib",
            "deps/libregex-bad.rlib",
            ".fingerprint/dev-cli-0123456789abcdef/dep-lib-dev_cli",
            "build/dev-cli-0123456789abcdef/out/data",
            "build/dev-cli/0123456789abcdef/out/data",
            "deps/unknown",
            "incremental/regex-0123456789abcdef",
            "examples/probe",
        ];
        let grouped = "build/regex/0123456789abcdef/out/file";
        for path in [dependency, fingerprint, grouped]
            .into_iter()
            .chain(excluded)
        {
            let file = source.join(path);
            fs::create_dir_all(file.parent().unwrap())?;
            fs::write(file, "original")?;
        }
        #[cfg(unix)]
        std::os::unix::fs::symlink(source, source.join("deps/libregex-1123456789abcdef.rlib"))?;
        // A colliding registry entry must never allow a local workspace crate.
        let lock = stage.path().join("Cargo.lock");
        let contents = fs::read_to_string(&lock)?;
        fs::write(
            lock,
            format!("{contents}\n[[package]]\nname = 'dev-cli'\nsource = 'registry+test'\n"),
        )?;
        super::seed_dependencies(source, stage.path())?;
        let target = stage.path().join("target/debug");
        for path in excluded
            .into_iter()
            .chain(["deps/libregex-1123456789abcdef.rlib"])
        {
            assert!(
                target.join(path).symlink_metadata().is_err(),
                "unexpected artifact {path}"
            );
        }
        for path in [dependency, fingerprint, grouped] {
            assert_eq!(fs::read(target.join(path))?, b"original");
            fs::write(target.join(path), "changed")?;
            assert_eq!(fs::read(source.join(path))?, b"original");
        }
        Ok(())
    }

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
            assert_eq!(selected.len(), if shard == 0 { 1 } else { 4 });
            for item in selected {
                assert_eq!(item.original.starts_with("runner.limit ="), shard == 0);
                assert!(all.insert(item.name));
            }
        }
        assert_eq!(all.len(), MUTATIONS.len());
        assert_eq!(all.len(), 17);
        assert_eq!(selection(vec![]).unwrap().0.len(), 17);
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

    #[test]
    fn staging_restores_unmodified_sources_before_the_next_mutation() {
        let parent = tempfile::tempdir().unwrap();
        let workspace = fresh_workspace(parent.path(), "baseline").unwrap();
        let source = std::path::Path::new("tools/dev-cli/src/factory/queue.rs");
        let original = std::fs::read_to_string(workspace.join(source)).unwrap();
        std::fs::write(workspace.join(source), "mutated source").unwrap();
        super::stage(&workspace).unwrap();
        assert_eq!(std::fs::read_to_string(workspace.join(source)).unwrap(), original);
        assert!(fresh_workspace(parent.path(), "baseline").is_err());
    }

    #[test]
    fn synthetic_wrong_decisions_changes_exactly_the_requested_rows() {
        let source = "decision = <<0, 0, 0, 0, 0, 0, 0, 0>>\n".repeat(322);
        let changed = synthetic_wrong_decisions(&source, 320).unwrap();
        assert_eq!(changed.lines().count(), 322);
        assert_eq!(
            changed
                .lines()
                .take(320)
                .filter(|line| line.ends_with(", 1, 0>>"))
                .count(),
            320
        );
        assert!(changed
            .lines()
            .skip(320)
            .all(|line| line.ends_with(", 0, 0>>")));
    }

    #[test]
    fn synthetic_wrong_decisions_rejects_malformed_or_incomplete_input() {
        assert!(synthetic_wrong_decisions("decision = <<0, 0>>\n", 1).is_err());
        assert!(synthetic_wrong_decisions("decision = <<bad>>\n", 1).is_err());
    }

    #[test]
    fn differential_controls_require_the_exact_counterexample() {
        assert!(differential_matches(Some(0), "", None));
        assert!(!differential_matches(Some(1), "", None));
        assert!(differential_matches(
            Some(1),
            &format!("Error: {SYNTHETIC_COUNTEREXAMPLE}"),
            Some(SYNTHETIC_COUNTEREXAMPLE)
        ));
        assert!(!differential_matches(
            Some(1),
            &format!("Error: {OVER_ADMISSION_COUNTEREXAMPLE}"),
            Some(SYNTHETIC_COUNTEREXAMPLE)
        ));
        assert!(!differential_matches(
            Some(1),
            &format!("Error: {SYNTHETIC_COUNTEREXAMPLE}"),
            Some(OVER_ADMISSION_COUNTEREXAMPLE)
        ));
    }
}
