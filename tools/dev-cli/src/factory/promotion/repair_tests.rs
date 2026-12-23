//! A disposable remote, real scheduler snapshot and the same request path as the operator.
use super::*;
use crate::factory::{decide, fixtures, hash, store::Store, Phase, Snapshot};
use serde_json::{json, Value};

#[test]
fn repair_requires_exact_receipts_and_new_evidence() {
    interrupted(false)
}

#[test]
fn interrupted_push_then_new_main_requires_a_fresh_plan() {
    interrupted(true)
}

fn interrupted(advance: bool) {
    let f = fixture().unwrap();
    let root = &f.root;
    let run = |args: &[&str]| git(root, args).unwrap();
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(d, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let db = d.join("test.db");
    let policy_file = d.join("policy.json");
    let config = d.join("config.json");
    let mut policy = fixtures::policy();
    policy.release_count = 1;
    fs::write(&policy_file, serde_json::to_vec(&policy).unwrap()).unwrap();
    drop(Store::open(&db, policy.clone()).unwrap());
    fs::write(
        &config,
        json!({"directory":d,"database":db,"policy":policy_file,"root":root}).to_string(),
    )
    .unwrap();
    let mut snapshot = Snapshot::default();
    let issue = |id| {
        decide(&Snapshot::default(), &fixtures::agree(id), &policy)
            .unwrap()
            .state
            .issues
            .remove(&(id as u64))
            .unwrap()
    };
    let mut first = issue(1);
    let old = &f.integration_sha;
    first.phase = Phase::Merged(old.clone());
    snapshot.issues.insert(1, first);
    let persist = |s: &Snapshot| {
        rusqlite::Connection::open(&db)
            .unwrap()
            .execute(
                "UPDATE project SET snapshot=?",
                [serde_json::to_string(s).unwrap()],
            )
            .unwrap();
    };
    persist(&snapshot);
    let started = batch::with_provider(&config, true, |_| {
        let mut g = MockGitHub::new(&f);
        g.create_mode = "accepted";
        g
    })
    .unwrap();
    let active = d.join("active.json");
    let load = || serde_json::from_slice::<PromotionState>(&fs::read(&active).unwrap()).unwrap();
    let initial = load();
    let old_dir = d.join(initial.preview.identity());
    fs::write(old_dir.join("receipt.json"), "original").unwrap();
    let branch = format!("refs/heads/{}", initial.preview.branch());
    let remote = || {
        run(&["ls-remote", "origin", &branch])
            .split_whitespace()
            .next()
            .unwrap()
            .to_owned()
    };
    fs::create_dir_all(root.join("ios/BradOS")).unwrap();
    let unrelated = commit(root, "unrelated", "later work", "later issue").unwrap();
    run(&["checkout", "-q", "-b", "fix"]);
    let head = commit(root, "ios/BradOS/App.swift", "fix", "repair").unwrap();
    run(&["checkout", "-q", "integration"]);
    run(&["merge", "--no-ff", "-m", "merge fix", "fix"]);
    let merged = run(&["rev-parse", "HEAD"]);
    run(&["push", "origin", "integration"]);
    run(&["checkout", "-q", "main"]);
    fs::create_dir_all(root.join("tools")).unwrap();
    let main = commit(root, "tools/helper", "update", "protected tooling").unwrap();
    run(&["push", "origin", "main"]);
    let mut fix = issue(2);
    fix.phase = Phase::Merged(merged.clone());
    fix.pr = Some("24".into());
    fix.head = head.clone();
    fix.intent.outcome = format!("Repair frozen release {old}");
    fix.digest = hash(&fix.intent);
    snapshot.issues.insert(2, fix);
    let provider = |_: String| {
        let mut g = MockGitHub::new(&f);
        let mut pr = initial.promotion_pr.clone().unwrap();
        pr.head_sha = remote();
        pr.base_sha = run(&["rev-parse", "main"]);
        g.pr = Some(pr.clone());
        g.extra_prs.push(PullRequest {
            number: 24,
            state: "closed".into(),
            merged: true,
            head_ref: "factory/issue-2".into(),
            head_sha: head.clone(),
            base_ref: "integration".into(),
            base_sha: unrelated.clone(),
            merge_sha: Some(merged.clone()),
            ..pr
        });
        g
    };
    let args = format!(
        "repair --config {} --pr 23 --previous {old} --merge {merged}",
        config.display()
    );
    let split = |s: &str| s.split_whitespace().map(str::to_string).collect::<Vec<_>>();
    let check = |s: &str| batch::repair::run(&split(s), provider);
    for bad in [
        "repair",
        &args.replace(old, "HEAD"),
        &args.replace("23 ", "0 "),
        &format!("{args} --execute"),
    ] {
        assert!(check(bad).is_err());
    }
    assert!(check(&args).is_err());
    persist(&snapshot);
    assert!(check(&args.replace("--pr 23", "--pr 25")).is_err());
    assert!(batch::repair::run(&split(&args), |b| {
        let mut g = provider(b);
        g.extra_prs[0].head_repository = "fork".into();
        g
    })
    .is_err());
    let mut wrong = snapshot.clone();
    wrong.issues.get_mut(&2).unwrap().intent.outcome = "unrelated".into();
    let wrong_issue = wrong.issues.get_mut(&2).unwrap();
    wrong_issue.digest = hash(&wrong_issue.intent);
    persist(&wrong);
    assert!(check(&args).unwrap_err().contains("unrelated"));
    wrong.issues.remove(&1);
    persist(&wrong);
    assert!(check(&args).is_err());
    persist(&snapshot);
    let plan = check(&args).unwrap();
    assert_eq!(check(&args).unwrap(), plan);
    assert_eq!(plan["published"], false);
    assert_ne!(plan["manifest"], started["manifest"]);
    assert_eq!(plan["base"], main);
    assert_eq!(remote(), *old);
    assert_eq!(load(), initial);
    assert!(check(&format!("{args} --publish {}", "0".repeat(64))).is_err());
    let publish = format!("{args} --publish {}", plan["plan"].as_str().unwrap());
    for lock in ["sent.json", "dot.json", "hold.json"] {
        fs::write(old_dir.join(lock), "held").unwrap();
        assert!(check(&publish).is_err());
        fs::remove_file(old_dir.join(lock)).unwrap();
    }
    let new_dir = d.join(plan["batch"].as_str().unwrap());
    fs::create_dir_all(&new_dir).unwrap();
    fs::write(new_dir.join("receipt.json"), "stale").unwrap();
    assert!(check(&publish).is_err());
    fs::remove_file(new_dir.join("receipt.json")).unwrap();
    fs::write(new_dir.join("repair.json"), b"{}").unwrap();
    assert!(check(&publish).is_err());
    fs::remove_file(new_dir.join("repair.json")).unwrap();
    assert_eq!(remote(), *old);
    let lost = batch::repair::run(&split(&publish), |b| {
        let mut g = provider(b);
        g.pr.as_mut().unwrap().head_sha = old.clone();
        g
    });
    assert!(lost.is_err());
    assert_eq!(remote(), plan["head"].as_str().unwrap());
    assert_eq!(load(), initial);
    if advance {
        let published = remote();
        let moved = commit(root, "tools/helper", "later", "advance after push").unwrap();
        run(&["push", "origin", "main"]);
        let receipt = new_dir.join("repair.json");
        let saved = fs::read(&receipt).unwrap();
        fs::write(&receipt, "{}").unwrap();
        assert!(check(&publish).is_err());
        fs::write(&receipt, saved).unwrap();
        let refreshed = check(&publish).unwrap();
        assert_eq!(refreshed["reconciled"], published);
        assert_eq!(refreshed["published"], false);
        assert_eq!(refreshed["base"], moved);
        assert_ne!(refreshed["plan"], plan["plan"]);
        assert_eq!(remote(), published);
        assert_eq!(load(), initial);
        let fresh = format!("{args} --publish {}", refreshed["plan"].as_str().unwrap());
        assert_eq!(check(&fresh).unwrap()["published"], true);
        assert_eq!(run(&["rev-parse", &format!("{}^1", remote())]), published);
        assert_eq!(
            run(&["diff", "--name-only", &published, &remote()]),
            "tools/helper"
        );
        assert_eq!(load().preview.main_sha, moved);
        batch::check_refs(root, &load().preview).unwrap();
        return;
    }
    let result = check(&publish).unwrap();
    assert_eq!(result["published"], true);
    assert!(check(&publish).is_err());
    let next = load();
    assert_eq!(next.preview.integration_sha, remote());
    assert_eq!(next.issues, initial.issues);
    assert_eq!(next.writes, initial.writes);
    assert!(next.candidate_qa.is_none());
    assert!(!next.preview.commits.contains(&unrelated));
    assert_eq!(
        run(&["diff", "--name-only", old, &remote()]),
        "ios/BradOS/App.swift\ntools/helper"
    );
    assert_eq!(run(&["rev-parse", "HEAD"]), main);
    assert_eq!(fs::read(old_dir.join("receipt.json")).unwrap(), b"original");
    assert!(old_dir.join("superseded.json").is_file());
    let report: Value =
        serde_json::from_slice(&fs::read(new_dir.join("repair.json")).unwrap()).unwrap();
    assert_eq!(report["merge"], merged);
    assert!(!new_dir.join("receipt.json").exists());
    assert!(!new_dir.join("evidence.json").exists());
    batch::check_refs(root, &next.preview).unwrap();
    // A second tooling sync walks across the older sync and the repair.
    run(&["checkout", "-q", "-b", "test-branch", &remote()]);
    let path = "ios/BradOS/App.swift";
    let previous = commit(root, path, "another fix", "linear repair").unwrap();
    run(&["checkout", "-q", "main"]);
    let newer = commit(root, "tools/helper", "next", "more tooling").unwrap();
    run(&["checkout", "-q", "test-branch"]);
    run(&["merge", "--no-ff", "-m", "sync", "main"]);
    let sync = run(&["rev-parse", "HEAD"]);
    let history = |base: &str, tip: &str| batch::repair::lineage(root, base, old, tip);
    let tail = history(&newer, &sync).unwrap();
    assert_eq!(tail.len(), 4);
    let forged = run(&[
        "commit-tree",
        &format!("{previous}^{{tree}}"),
        "-p",
        &previous,
        "-p",
        &newer,
        "-m",
        "omit tooling",
    ]);
    assert!(history(&newer, &forged).is_err());
    run(&["checkout", "--detach", &sync]);
    let mut tip = sync.clone();
    for i in 0..14 {
        tip = commit(root, path, &format!("repair {i}"), "fix").unwrap();
    }
    assert!(history(&newer, &tip).unwrap_err().contains("too many"));
    run(&["checkout", "test-branch"]);
    assert_eq!(tail[2], previous);
    assert!(history(&main, &sync).is_err());
    let bad = commit(root, "outside", "oops", "not a repair").unwrap();
    assert!(history(&newer, &bad).is_err());
    run(&["checkout", "-q", "main"]);
    let product = commit(root, "product-change", "oops", "product on main").unwrap();
    run(&["checkout", "-q", "test-branch"]);
    run(&["merge", "--no-ff", "-m", "product", "main"]);
    assert!(history(&product, &run(&["rev-parse", "HEAD"]))
        .unwrap_err()
        .contains("outside tooling"));
}

#[test]
fn replay_rejects_conflicts_missing_files_and_non_app_changes() {
    let f = fixture().unwrap();
    let root = &f.root;
    fs::create_dir_all(root.join("ios/BradOS")).unwrap();
    let file = "ios/BradOS/App.swift";
    let base = commit(root, file, "later API", "dependency").unwrap();
    let change = commit(root, file, "fixed API", "fix").unwrap();
    let replay = |old: &str, merge: &str| batch::repair::replay(root, old, &base, merge);
    assert!(replay(&f.integration_sha, &change)
        .unwrap_err()
        .contains("worker"));
    git(root, &["checkout", "--detach", &base]).unwrap();
    let drift = commit(root, file, "different", "divergent app").unwrap();
    assert!(replay(&drift, &change).is_err());
    let outside = commit(root, "tools.txt", "extra", "scope").unwrap();
    assert!(replay(&base, &outside).is_err());
    assert!(replay(&base, &base).is_err());
    // No conflict markers, but a missing delta is not an exact replay.
    assert!(replay(&change, &change).unwrap_err().contains("worker"));
    assert_eq!(
        replay(&base, &change).unwrap(),
        git(root, &["rev-parse", &format!("{change}^{{tree}}")]).unwrap()
    );
}
