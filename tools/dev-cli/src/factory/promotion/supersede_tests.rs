//! A disposable remote, real scheduler snapshot and the same request path as the operator.
use super::*;
use crate::factory::{decide, fixtures, hash, store::Store, Phase, Snapshot};
use serde_json::{json, Value};

#[test]
fn dependency_closed_supersession_survives_interrupted_publish() {
    scenario(true);
}

#[test]
fn clean_release_delta_needs_no_worker() {
    scenario(false);
}

fn scenario(conflict: bool) {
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
    batch::with_provider(&config, true, |_| {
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
    let app = "ios/BradOS/App.swift";
    let other = "ios/BradOS/Watch.swift";
    run(&["checkout", "-qb", "release"]);
    commit(root, other, "keep", "release-only").unwrap();
    let previous = commit(root, app, "release", "second release-only").unwrap();
    run(&["push", "origin", &format!("HEAD:{branch}")]);
    let mut state = initial.clone();
    state.preview =
        batch::preview(root, &f.main_sha, old, &previous, &initial.preview.commits).unwrap();
    state.promotion_pr.as_mut().unwrap().head_sha = previous.clone();
    let prior = state.preview.identity();
    let archive = d.join(&prior);
    fs::create_dir(&archive).unwrap();
    let candidate = crate::factory::release_qa::Candidate::freeze(
        &snapshot,
        &f.main_sha,
        &previous,
        state.preview.commits.clone(),
    )
    .unwrap();
    fs::write(archive.join("candidate.json"), json!(candidate).to_string()).unwrap();
    fs::write(archive.join("qa-report.json"), "failed").unwrap();
    fs::write(&active, json!(state).to_string()).unwrap();
    run(&["checkout", "-q", "main"]);
    fs::create_dir(root.join("tools")).unwrap();
    let main = commit(root, "tools/helper", "protected", "tooling").unwrap();
    run(&["push", "origin", "main"]);
    run(&["checkout", "-q", "integration"]);
    run(&["merge", "--no-ff", "-m", "protected sync", "main"]);
    let base = commit(root, "tools/helper", "unrelated", "later tooling").unwrap();
    let product = if conflict {
        app
    } else {
        "ios/BradOS/Feature.swift"
    };
    let merge = |id, file: &str, value: &str| {
        let name = format!("issue-{id}");
        run(&["checkout", "-qb", &name]);
        let head = commit(root, file, value, "product").unwrap();
        run(&["checkout", "-q", "integration"]);
        run(&["merge", "--no-ff", "-m", "merge", &name]);
        (head, run(&["rev-parse", "HEAD"]))
    };
    fs::create_dir_all(root.join("ios/BradOS")).unwrap();
    let (head, through) = merge(2, product, "new");
    let mut item = issue(2);
    item.phase = Phase::Merged(through.clone());
    item.pr = Some("24".into());
    item.head = head.clone();
    snapshot.issues.insert(2, item);
    run(&["checkout", "-qb", "worker"]);
    commit(root, other, "keep", "carry").unwrap();
    let worker = commit(root, app, "combined", "resolve").unwrap();
    run(&["checkout", "-q", "integration"]);
    run(&["merge", "--no-ff", "-m", "worker repair", "worker"]);
    let repair = run(&["rev-parse", "HEAD"]);
    run(&["push", "origin", "integration"]);
    let mut fix = issue(3);
    fix.phase = Phase::Merged(repair.clone());
    fix.pr = Some("25".into());
    fix.head = worker.clone();
    fix.intent.outcome = format!("Reconcile {previous} and {through}");
    fix.digest = hash(&fix.intent);
    snapshot.issues.insert(3, fix);
    persist(&snapshot);
    let provider = |_: String| {
        let mut g = MockGitHub::new(&f);
        let mut pr = state.promotion_pr.clone().unwrap();
        pr.head_sha = remote();
        if !conflict || pr.head_sha != previous {
            pr.base_sha = main.clone();
        }
        g.pr = Some(pr.clone());
        for (id, base, head, merged) in
            [(2, &base, &head, &through), (3, &through, &worker, &repair)]
        {
            g.extra_prs.push(PullRequest {
                number: id + 22,
                state: "closed".into(),
                merged: true,
                head_ref: format!("factory/issue-{id}"),
                head_sha: head.clone(),
                base_ref: "integration".into(),
                base_sha: base.clone(),
                merge_sha: Some(merged.clone()),
                ..pr.clone()
            });
        }
        g
    };
    let args = format!(
        "supersede --config {} --pr 23 --batch {prior} --through {through} --issues 1,2",
        config.display()
    );
    let split = |s: &str| s.split_whitespace().map(String::from).collect::<Vec<_>>();
    let check = |s: &str| batch::supersede::run(&split(s), provider);
    for bad in [
        "supersede",
        &args.replace("1,2", "1,3"),
        &args.replace(&prior, "stale"),
        &args.replace(&through, "HEAD"),
        &format!("{args} --execute"),
    ] {
        assert!(check(bad).is_err());
    }
    fs::write(archive.join("hold.json"), "owner").unwrap();
    assert!(check(&args).is_err());
    fs::remove_file(archive.join("hold.json")).unwrap();
    assert!(batch::supersede::run(&split(&args), |b| {
        let mut g = provider(b);
        g.gate_check = "failure".into();
        g
    })
    .is_err());
    let mut request = args.clone();
    if !conflict {
        // An extra receipt cannot override a clean result.
        assert!(check(&format!("{args} --resolution {repair}")).is_err());
        assert!(batch::supersede::run(&split(&args), |b| {
            let mut g = provider(b);
            g.extra_prs[0].head_sha = previous.clone();
            g
        })
        .is_err());
        assert!(batch::supersede::run(&split(&args), |b| {
            let mut g = provider(b);
            g.pr.as_mut().unwrap().base_sha = through.clone();
            g
        })
        .is_err());
    }
    if conflict {
        let blocked = check(&args).unwrap();
        assert_eq!(blocked["conflicts"], json!([app]));
        assert!(blocked.get("plan").is_none());
        assert!(check(&format!("{args} --publish stale")).is_err());
        request = format!("{args} --resolution {repair}");
        let mut drift = snapshot.clone();
        let item = drift.issues.get_mut(&3).unwrap();
        item.intent.outcome = format!("Unrelated fix for {through}");
        item.digest = hash(&item.intent);
        persist(&drift);
        assert!(check(&request).unwrap_err().contains("worker"));
        persist(&snapshot);
        for name in ["dot.json", "sent.json", "evidence.json"] {
            fs::write(archive.join(name), "pending").unwrap();
            assert!(check(&request).is_err());
            fs::remove_file(archive.join(name)).unwrap();
        }
    }
    let plan = check(&request).unwrap();
    assert_eq!(plan["published"], false);
    let new = plan["head"].as_str().unwrap();
    assert_eq!(remote(), previous);
    assert_eq!(run(&["show", &format!("{new}:{other}")]), "keep");
    assert_eq!(
        run(&["show", &format!("{new}:{app}")]),
        if conflict { "combined" } else { "release" }
    );
    assert_eq!(run(&["show", &format!("{new}:tools/helper")]), "protected");
    let publish = format!("{request} --publish {}", plan["plan"].as_str().unwrap());
    assert!(check(&format!("{request} --publish wrong")).is_err());
    if conflict {
        let calls = std::cell::Cell::new(0);
        assert!(batch::supersede::run(&split(&publish), |b| {
            let mut g = provider(b);
            if calls.replace(1) > 0 {
                g.pr = None;
            }
            g
        })
        .is_err());
        assert_eq!(remote(), new);
        assert_eq!(load(), state);
        let proof = d
            .join(plan["batch"].as_str().unwrap())
            .join("supersession.json");
        let receipt = fs::read(&proof).unwrap();
        fs::write(&proof, "{}").unwrap();
        assert!(check(&publish).is_err());
        fs::write(&proof, receipt).unwrap();
        let foreign = proof.with_file_name("dot.json");
        fs::write(&foreign, "old authorization").unwrap();
        assert!(check(&publish).is_err());
        fs::remove_file(foreign).unwrap();
    }
    assert_eq!(check(&publish).unwrap()["published"], true);
    assert!(check(&publish).is_err());
    let frozen = load();
    assert_eq!(frozen.issues, vec![1, 2]);
    assert_eq!(frozen.preview.integration_sha, new);
    assert_eq!(frozen.preview.main_sha, main);
    assert!(
        frozen.candidate_qa.is_none() && frozen.dot_marker.is_none() && frozen.release.is_none()
    );
    let fresh = d.join(frozen.preview.identity());
    for file in [
        "qa-report.json",
        "receipt.json",
        "dot.json",
        "evidence.json",
    ] {
        assert!(!fresh.join(file).exists());
    }
    assert_eq!(
        fs::read_to_string(archive.join("qa-report.json")).unwrap(),
        "failed"
    );
    assert_eq!(
        serde_json::from_slice::<Value>(&fs::read(archive.join("superseded.json")).unwrap())
            .unwrap(),
        json!(state)
    );
    for _ in 0..2 {
        let error = batch::with_provider(&config, true, provider).unwrap_err();
        assert!(
            error.contains("review") || error.contains("factory-batch-test"),
            "{error}"
        );
        assert_eq!(load().writes.promotion_merge, 0);
        assert_eq!(load().writes.testflight_upload, 0);
    }
    if !conflict {
        run(&["checkout", "-q", "main"]);
        commit(root, "tools/helper", "changed", "advance main").unwrap();
        run(&["push", "origin", "main"]);
        assert!(batch::with_provider(&config, true, provider)
            .unwrap_err()
            .contains("stale"));
    }
    fs::write(
        fresh.join("supersession.json"),
        r#"{"scope":{"through":"wrong"}}"#,
    )
    .unwrap();
    assert!(batch::with_provider(&config, true, provider).is_err());
    fs::remove_file(fresh.join("supersession.json")).unwrap();
    assert!(batch::with_provider(&config, true, provider)
        .unwrap_err()
        .contains("supersession"));
}
