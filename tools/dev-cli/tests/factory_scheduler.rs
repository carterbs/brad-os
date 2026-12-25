#[path = "../src/factory/github/protection_fixture.rs"]
mod protection_fixture;
use serde_json::{json, Value};
use std::{
    io::Write,
    path::Path,
    process::{Command, Output, Stdio},
};

fn invoke(db: &Path, op: &str, args: &[&str], input: Value) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_factory-scheduler"))
        .arg(op)
        .arg(db)
        .arg(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/factory-policy.example.json"
        ))
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    if !input.is_null() {
        child
            .stdin
            .take()
            .unwrap()
            .write_all(input.to_string().as_bytes())
            .unwrap();
    }
    child.wait_with_output().unwrap()
}

fn ok(output: Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn init_is_exclusive_and_missing_or_empty_state_fails_closed() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("store");
    assert!(!invoke(&db, "snapshot", &[], Value::Null).status.success());
    assert!(!db.exists());
    assert_eq!(ok(invoke(&db, "init", &[], Value::Null))["version"], 0);
    assert!(!invoke(&db, "init", &[], Value::Null).status.success());
    let empty = dir.path().join("empty");
    std::fs::write(&empty, []).unwrap();
    assert!(!invoke(&empty, "snapshot", &[], Value::Null)
        .status
        .success());
}

#[test]
fn reload_recover_and_verify_an_isolated_copy() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("store");
    let backup = dir.path().join("backup");
    ok(invoke(&db, "init", &[], Value::Null));
    let proposal = json!({"source":"local","actor":"Dot","schema":1,"id":"p","expected":0,"at":1,
        "command":{"Propose":{"key":"a","text":"Sample"}}});
    let response = ok(invoke(&db, "apply", &[], proposal.clone()));
    assert_eq!(ok(invoke(&db, "apply", &[], proposal)), response);
    assert_eq!(response["state"]["proposals"]["a"], "Sample");
    let events = ok(invoke(&db, "events", &["0", "1"], Value::Null));
    assert_eq!(events[0]["sequence"], 1);
    let recovered = ok(invoke(&db, "recover", &["5000"], Value::Null));
    assert_eq!(recovered["state"]["now"], 5000);
    let args = [backup.to_str().unwrap()];
    ok(invoke(&db, "backup", &args, Value::Null));
    assert!(!invoke(&db, "backup", &args, Value::Null).status.success());
    assert_eq!(
        ok(invoke(&backup, "snapshot", &[], Value::Null)),
        recovered["state"]
    );
    assert_eq!(
        ok(invoke(&backup, "verify-replay", &[], Value::Null)),
        json!({"verified":true})
    );
}

#[test]
fn offline_integration_cutover_uses_original_pin_and_only_fixture_refs() {
    use dev_cli::factory::{agents::Agents, hash, store::Store, Policy};
    use std::{fs, os::unix::fs::PermissionsExt};
    let executable = env!("CARGO_BIN_EXE_factory-integration-cutover");
    assert!(Command::new(executable)
        .arg("--help")
        .status()
        .unwrap()
        .success());
    assert!(!Command::new(executable)
        .stderr(Stdio::null())
        .status()
        .unwrap()
        .success());
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let db = root.join("project.db");
    let cli = Path::new(env!("CARGO_MANIFEST_DIR"));
    let manifest = cli.join("../../factory/agents.toml");
    let policy = cli.join("factory-policy.example.json");
    let mut p: Policy = serde_json::from_slice(&fs::read(&policy).unwrap()).unwrap();
    p.checks = ["Factory safety (TLC and Rust)".into()]
        .into_iter()
        .collect();
    let policy = root.join("policy.json");
    fs::write(&policy, serde_json::to_vec(&p).unwrap()).unwrap();
    let mut store = Store::open(&db, p).unwrap();
    let a = Agents::load(&manifest).unwrap();
    let pin = |base: &str| {
        hash(&(
            &root,
            hash(&(&a.repo, base, &a.endpoint, &a.roles)),
            Value::Null,
            false,
            include_str!("../src/factory/codex/CODEX_VERSION"),
        ))
    };
    store.service_init(&pin("main")).unwrap();
    let gh = root.join("gh");
    fs::write(&gh, "#!/bin/sh\nexec /bin/cat \"$FIXTURE/$6.json\"\n").unwrap();
    fs::set_permissions(&gh, fs::Permissions::from_mode(0o700)).unwrap();
    let repo = root.join("repos/carterbs/brad-os");
    fs::create_dir_all(repo.join("branches/integration")).unwrap();
    fs::create_dir_all(repo.join("git/ref/heads")).unwrap();
    let main = "15946e883bf4bb83bbe40aef92602b2c798ec706";
    let integration = "cf05fb4681f08f5cc8049f4e7e9508e216e55847";
    fs::create_dir_all(repo.join("branches/main")).unwrap();
    fs::create_dir_all(repo.join("git/commits")).unwrap();
    fs::create_dir_all(repo.join("compare")).unwrap();
    for (name, sha, tree) in [
        ("main", main, "ef2eda5a7361239b07bbb351d4398799285cf7d3"),
        (
            "integration",
            integration,
            "f7ba464fc0970b59ac628c69ec7d8330893fe895",
        ),
    ] {
        fs::write(
            repo.join(format!("git/ref/heads/{name}.json")),
            json!({"ref":format!("refs/heads/{name}"),"object":{"type":"commit","sha":sha}})
                .to_string(),
        )
        .unwrap();
        fs::write(
            repo.join(format!("git/commits/{sha}.json")),
            json!({"sha":sha,"tree":{"sha":tree}}).to_string(),
        )
        .unwrap();
    }
    let compare = repo.join(format!("compare/{main}...{integration}.json"));
    fs::write(
        &compare,
        json!({"status":"ahead","merge_base_commit":{"sha":main}}).to_string(),
    )
    .unwrap();
    let ci = include_str!("../../../.github/workflows/ci.yml");
    assert!(ci.contains("  pull_request:\n    branches: [main, integration]"));
    // The timer checks the merged integration SHA before publishing a tag.
    assert!(ci.contains("  push:\n    branches: [main, integration]\n    tags: ['**']\n"));
    let checks = ci
        .lines()
        .filter_map(|l| l.strip_prefix("    name: "))
        .map(|context| json!({"context":context,"app_id":15368}))
        .collect::<Vec<_>>();
    assert_eq!(checks.len(), 5);
    let invoke_cutover = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_factory-integration-cutover"))
            .env_clear()
            .envs(std::env::var_os("LLVM_PROFILE_FILE").map(|v| ("LLVM_PROFILE_FILE", v)))
            .env("PATH", &root)
            .env("FIXTURE", &root)
            .args([&db, &policy, &manifest, &root])
            .args(args)
            .output()
            .unwrap()
    };
    let call = |digest: Option<&str>| match digest {
        Some(id) => invoke_cutover(&["manual", "-", id]),
        None => invoke_cutover(&["manual", "-"]),
    };
    assert!(!call(None).status.success());
    assert!(!invoke_cutover(&["bogus", "-"]).status.success());
    assert!(!invoke_cutover(&["protected", "missing-rates"])
        .status
        .success());
    assert!(!invoke_cutover(&["manual", "-", "a", "b"]).status.success());
    for branch in ["integration", "main"] {
        for suffix in ["", "/required_pull_request_reviews"] {
            let path = format!("repos/carterbs/brad-os/branches/{branch}/protection{suffix}");
            let file = root.join(format!("{path}.json"));
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            assert!(!call(None).status.success());
            fs::write(
                file,
                protection_fixture::response(&path, &checks)
                    .unwrap()
                    .to_string(),
            )
            .unwrap();
        }
    }
    let plan = ok(call(None));
    assert_eq!(plan["proof"]["main"], main);
    assert_eq!(plan["proof"]["integration"], integration);
    assert_eq!(plan["executable_sha256"].as_str().unwrap().len(), 64);
    let valid = fs::read(&compare).unwrap();
    fs::write(
        &compare,
        json!({"status":"diverged","merge_base_commit":{"sha":main}}).to_string(),
    )
    .unwrap();
    assert!(!call(Some(plan["approval"].as_str().unwrap()))
        .status
        .success());
    fs::write(&compare, valid).unwrap();
    assert_eq!(plan["old"], pin("main"));
    assert_eq!(plan["new"], pin("integration"));
    assert_eq!(plan["applied"], false);
    store.service_init(&pin("main")).unwrap();
    let receipt = ok(call(Some(plan["approval"].as_str().unwrap())));
    assert_eq!(receipt["applied"], true);
    store.service_init(&pin("integration")).unwrap();
    store.verify_replay().unwrap();
}

#[test]
fn reconciliation_hook_rejects_absent_or_additional_updates() {
    let temp = tempfile::tempdir().unwrap();
    let exe = env!("CARGO_BIN_EXE_factory-reconcile");
    assert!(Command::new(exe).arg("--help").status().unwrap().success());
    assert!(!Command::new(exe).status().unwrap().success());
    for (mode, rates) in [("invalid", "-"), ("protected", "missing-rates")] {
        let cli = Path::new(env!("CARGO_MANIFEST_DIR"));
        let result = Command::new(exe)
            .current_dir(temp.path())
            .arg("absent.db")
            .arg(cli.join("factory-policy.example.json"))
            .arg(cli.join("../../factory/agents.toml"))
            .args([".", mode, rates, "request", "bundle", "evidence"])
            .output()
            .unwrap();
        assert!(!result.status.success());
        assert!(!temp.path().join("absent.db").exists());
    }
    let hook = temp.path().join("pre-push");
    std::os::unix::fs::symlink(exe, &hook).unwrap();
    let expected = "a a refs/heads/factory/issue-1 b\n";
    for input in [
        expected,
        "",
        "a a refs/heads/factory/issue-1 0\n",
        "a a refs/heads/main b\n",
        &expected.repeat(2),
    ] {
        let mut child = Command::new(&hook)
            .env("BRAD_EXPECT", expected)
            .stdin(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(input.as_bytes())
            .unwrap();
        assert_eq!(child.wait().unwrap().success(), input == expected);
    }
}

#[test]
fn factory_safety_cannot_pass_a_skipped_or_failed_prerequisite() {
    let ci = include_str!("../../../.github/workflows/ci.yml");
    let gate = ci
        .split_once("  factory-verification:\n")
        .unwrap()
        .1
        .split_once("  validate:\n")
        .unwrap()
        .0;
    assert!(gate.contains("if: ${{ always() }}"));
    assert!(gate.contains("run: test \"$ALL_PASSED\" = true"));
    for name in [
        "factory-models",
        "factory-runtime",
        "factory-protocol",
        "factory-proofs",
        "factory-mutants",
    ] {
        assert!(ci.contains(&format!("  {name}:\n")));
        assert!(gate.contains(&format!("needs.{name}.result == 'success'")));
    }
    assert!(ci.contains("fail-fast: false"));
    assert!(!ci.contains("continue-on-error: true"));
}
