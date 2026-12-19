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
fn reconciliation_hook_rejects_absent_or_additional_updates() {
    let temp = tempfile::tempdir().unwrap();
    let exe = env!("CARGO_BIN_EXE_factory-reconcile");
    assert!(Command::new(exe).arg("--help").status().unwrap().success());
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
