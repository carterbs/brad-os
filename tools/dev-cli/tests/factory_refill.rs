//! Exercise the operator protocol against disposable state and a bare Git remote.
use std::path::Path;
use std::process::Command;

fn slots(dir: &Path, args: &[&str]) -> bool {
    Command::new(env!("CARGO_BIN_EXE_factory-slots"))
        .arg("--state-dir")
        .arg(dir)
        .args(args)
        .output()
        .unwrap()
        .status
        .success()
}

fn git(dir: &Path, args: &[&str]) -> std::process::Output {
    Command::new("git")
        .current_dir(dir)
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE")
        .args(args)
        .output()
        .unwrap()
}

fn claim(dir: &Path, token: &str) -> bool {
    let dest = format!("refs/heads/factory/cloud-{token}");
    let push = git(
        dir,
        &[
            "push",
            "--porcelain",
            &format!("--force-with-lease={dest}:"),
            "origin",
            &format!("HEAD:{dest}"),
        ],
    );
    push.status.success()
        && String::from_utf8(push.stdout)
            .unwrap()
            .lines()
            .any(|line| line.split('\t').take(2).eq(["*", &format!("HEAD:{dest}")]))
}

#[test]
fn refill_one_opening_without_restarting_the_other_workers() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    for args in [
        &["init", "--bare", "remote.git"][..],
        &["init", "local"],
        &["-C", "local", "remote", "add", "origin", "../remote.git"],
        &[
            "-C",
            "local",
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "--allow-empty",
            "-m",
            "synthetic integration",
        ],
    ] {
        assert!(git(dir, args).status.success());
    }
    let repo = dir.join("local");
    let queue = [
        ("1", "a"),
        ("2", "b"),
        ("3", "c"),
        ("4", "d"),
        ("5", "e"),
        ("6", "f"),
        ("7", "g"),
    ];
    let refill = || {
        queue
            .iter()
            .filter(|(n, t)| slots(dir, &["reserve", n, t]))
            .copied()
            .collect::<Vec<_>>()
    };
    assert!(slots(dir, &["tick", "sol"]));
    assert!(!slots(dir, &["tick", "overlap"]));
    assert_eq!(refill(), queue[..5]);
    assert!(slots(dir, &["end-tick", "sol"]));
    let winners = std::thread::scope(|s| {
        let one = s.spawn(|| claim(&repo, "a"));
        let two = s.spawn(|| claim(&repo, "a"));
        usize::from(one.join().unwrap()) + usize::from(two.join().unwrap())
    });
    assert_eq!(winners, 1);
    assert!(!claim(&repo, "a"));
    assert!(claim(&repo, "b"));
    assert!(claim(&repo, "c"));
    // Three running and two queued still occupy all five slots.
    assert!(slots(dir, &["tick", "next"]));
    assert!(slots(dir, &["qa", "1", "a"]));
    assert!(!slots(dir, &["release", "1", "wrong"]));
    assert!(refill().is_empty());
    // Simulate verified termination and handoff of a, then terminal failure of b.
    assert!(slots(dir, &["release", "1", "a"]));
    assert!(slots(dir, &["reserve", "6", "f"]));
    assert!(claim(&repo, "f"));
    assert!(!slots(dir, &["reserve", "7", "g"]));
    assert!(slots(dir, &["release", "2", "b"]));
    assert!(slots(dir, &["reserve", "7", "g"]));
    assert!(slots(dir, &["end-tick", "next"]));
    let state: serde_json::Value =
        serde_json::from_slice(&std::fs::read(dir.join("state.json")).unwrap()).unwrap();
    assert_eq!(state["slots"].as_object().unwrap().len(), 5);
    for (issue, token) in &queue[2..] {
        assert_eq!(state["slots"][issue]["token"], *token);
    }
}

use serde_json::{json, Value};
use std::io::Write;
use std::process::Stdio;

fn id(n: u64) -> String {
    format!("abcdef12-1111-4444-8888-{n:012}")
}

fn queued(n: u64) -> Value {
    let pins = json!({"parent":"a".repeat(64),"child":"b".repeat(64),"manifest":"c".repeat(64),
        "base":"d".repeat(40),"revision":null});
    json!({"issue":n,"uuid":id(n),"scope":[format!("src/{n}")],
        "owner":{"state":"queued","priority":2,"ready":true,"approved":true,
        "dependencies_met":true,"cloud_safe":true,"dispatch":pins,"current":pins}})
}

fn run(leases: &[Value], free: usize) -> Option<Value> {
    let mut child = Command::new(env!("CARGO_BIN_EXE_factory-refill"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let request = json!({"integration":"d".repeat(40),"free_agents":free,"leases":leases});
    child
        .stdin
        .take()
        .unwrap()
        .write_all(request.to_string().as_bytes())
        .unwrap();
    let output = child.wait_with_output().unwrap();
    if !output.status.success() {
        assert!(output.stdout.is_empty());
        assert_eq!(output.status.code(), Some(1));
        return None;
    }
    Some(serde_json::from_slice(&output.stdout).unwrap())
}

#[test]
fn all_five_launch_then_refill_only_after_reconciled_replacement() {
    let mut batch: Vec<_> = (1..=5).rev().map(queued).collect();
    assert_eq!(
        run(&batch, 5).unwrap()["launch"],
        json!([id(1), id(2), id(3), id(4), id(5)])
    );
    batch[0]["owner"] = json!({"state":"claimed"});
    batch[1]["owner"] = json!({"state":"running","thread":"one"});
    let plan = run(&batch, 3).unwrap();
    assert_eq!(plan["claimed"], json!([id(5)]));
    assert_eq!(plan["running"], json!([id(4)]));
    assert_eq!(plan["launch"], json!([id(1), id(2), id(3)]));
    batch[0]["owner"] = json!({"state":"interrupted"});
    batch[2]["owner"] = json!({"state":"terminal","stopped":true,"withdrawn":true,"settled":false,"receipt":{"issue":3,"uuid":id(3),"evidence":"synthetic PR result"}});
    assert_eq!(run(&batch, 4).unwrap()["held"], json!([id(5), id(3)]));
    batch[2]["owner"]["settled"] = json!(true);
    assert_eq!(run(&batch, 4).unwrap()["terminal"], json!([id(3)]));
    batch[2]["owner"]["receipt"]["uuid"] = json!(id(4));
    assert_eq!(run(&batch, 4).unwrap()["held"], json!([id(5), id(3)]));
    batch[2]["owner"]["receipt"]["uuid"] = json!(id(3));
    batch.push(queued(6));
    assert!(run(&batch, 4).is_none());
    batch.remove(2); // Sol verified the receipt and removed this exact token from its ledger.
    assert_eq!(
        run(&batch, 4).unwrap()["launch"],
        json!([id(1), id(2), id(6)])
    );
}

#[test]
fn gates_and_order_apply_to_each_independent_candidate() {
    let mut batch: Vec<_> = (1..=5).map(queued).collect();
    batch[0]["owner"]["approved"] = json!(false);
    batch[1]["owner"]["dependencies_met"] = json!(false);
    batch[2]["owner"]["current"]["revision"] = json!("e".repeat(40));
    batch[3]["owner"]["dispatch"]["base"] = json!("f".repeat(40));
    batch[3]["owner"]["current"]["base"] = json!("f".repeat(40));
    let plan = run(&batch, 5).unwrap();
    assert_eq!(plan["launch"], json!([id(5)]));
    for (n, reason) in [
        (1, "approval"),
        (2, "dependencies"),
        (3, "stale"),
        (4, "stale"),
    ] {
        assert_eq!(plan["deferred"][id(n)], reason);
    }
    let mut batch = vec![queued(85), queued(97), queued(98), queued(99), queued(100)];
    batch[1]["owner"]["priority"] = json!(1);
    batch[1]["scope"] = json!(["src/98/file"]);
    batch[3]["owner"] = json!({"state":"running","thread":"two"});
    batch[3]["scope"] = json!(["src/100"]);
    let plan = run(&batch, 3).unwrap();
    assert_eq!(plan["launch"], json!([id(97)]));
    assert_eq!(plan["deferred"][id(85)], "ineligible");
    assert_eq!(plan["deferred"][id(98)], "overlap");
    assert_eq!(plan["deferred"][id(100)], "overlap");
    batch[2]["scope"] = json!(["src/980"]);
    batch[2]["owner"]["priority"] = json!(0);
    assert_eq!(run(&batch, 1).unwrap()["launch"], json!([id(98)]));
    assert_eq!(run(&batch, 2).unwrap()["launch"], json!([id(98), id(97)]));
}

#[test]
fn ambiguous_ownership_and_incomplete_input_stop_dispatch() {
    for (field, value) in [
        ("uuid", json!(id(1).to_uppercase())),
        ("issue", json!(1)),
        ("scope", json!(["../src"])),
        ("uuid", json!("bad")),
        ("owner", json!({"state":"unknown"})),
    ] {
        let mut other = queued(2);
        other[field] = value;
        assert!(run(&[queued(1), other], 5).is_none());
    }
    let mut batch = [queued(1), queued(2)];
    for entry in &mut batch {
        entry["owner"] = json!({"state":"running","thread":"same"});
    }
    assert!(run(&batch, 3).is_none());
}
