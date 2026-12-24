//! A disposable remote, real scheduler snapshot and the same request path as the operator.
use super::*;
use crate::factory::{decide, fixtures, hash, store::Store, Phase, Snapshot};
use serde_json::{json, Value};

#[test]
fn dependency_closed_supersession_survives_interrupted_publish() {
    scenario(Scenario::Conflict);
}

#[test]
fn clean_release_delta_needs_no_worker() {
    scenario(Scenario::Clean);
}

#[test]
fn later_disjoint_edit_to_a_resolution_file_stays_out_of_frozen_product() {
    scenario(Scenario::LaterEdit);
}

#[test]
fn existing_tooling_merge_is_verified_and_retained_on_retry() {
    scenario(Scenario::Synced);
}

#[test]
fn protected_project_refresh_uses_only_the_original_verified_submission() {
    scenario(Scenario::Refreshed);
}

#[test]
fn replace_a_closed_batch_freezes_the_full_pinned_tip_once() {
    scenario(Scenario::Replace);
}

enum Scenario {
    Replace,
    Clean,
    Conflict,
    LaterEdit,
    Synced,
    Refreshed,
}

fn scenario(case: Scenario) {
    let conflict = !matches!(case, Scenario::Clean);
    let advance = matches!(
        case,
        Scenario::LaterEdit | Scenario::Synced | Scenario::Refreshed | Scenario::Replace
    );
    let sync = matches!(
        case,
        Scenario::Synced | Scenario::Refreshed | Scenario::Replace
    );
    let refresh = matches!(case, Scenario::Refreshed);
    let f = fixture().unwrap();
    let root = &f.root;
    let run = |args: &[&str]| git(root, args).unwrap();
    // Model the ignored dependency link present in a trusted checkout.
    fs::create_dir(root.join("node_modules")).unwrap();
    fs::write(root.join(".git/info/exclude"), "node_modules\n").unwrap();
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
    let app = if refresh {
        fs::create_dir_all(root.join("ios/BradOS/BradOS.xcodeproj")).unwrap();
        "ios/BradOS/BradOS.xcodeproj/project.pbxproj"
    } else {
        "ios/BradOS/App.swift"
    };
    let other = "ios/BradOS/Watch.swift";
    run(&["checkout", "-qb", "release"]);
    commit(root, other, "keep", "release-only").unwrap();
    // The release may have picked up newer main tooling between repairs.
    let held_main = if !conflict {
        run(&["checkout", "-q", "main"]);
        fs::create_dir(root.join("tools")).unwrap();
        let sync = commit(root, "tools/helper", "prior sync", "main tooling").unwrap();
        run(&["checkout", "-q", "release"]);
        run(&["merge", "--no-ff", "-m", "sync between repairs", "main"]);
        sync
    } else {
        f.main_sha.clone()
    };
    let previous = commit(root, app, "release", "second release-only").unwrap();
    run(&["push", "origin", &format!("HEAD:{branch}")]);
    let mut state = initial.clone();
    state.preview =
        batch::preview(root, &held_main, old, &previous, &initial.preview.commits).unwrap();
    state.promotion_pr.as_mut().unwrap().base_sha = held_main.clone();
    state.promotion_pr.as_mut().unwrap().head_sha = previous.clone();
    let prior = state.preview.identity();
    let archive = d.join(&prior);
    fs::create_dir(&archive).unwrap();
    let candidate = crate::factory::release_qa::Candidate::freeze(
        &snapshot,
        &held_main,
        &previous,
        state.preview.commits.clone(),
    )
    .unwrap();
    fs::write(archive.join("candidate.json"), json!(candidate).to_string()).unwrap();
    fs::write(archive.join("qa-report.json"), "failed").unwrap();
    fs::write(&active, json!(state).to_string()).unwrap();
    run(&["checkout", "-q", "main"]);
    fs::create_dir_all(root.join("tools")).unwrap();
    commit(root, "tools/helper", "protected", "tooling").unwrap();
    run(&["push", "origin", "main"]);
    let published = if sync {
        run(&["checkout", "-q", "release"]);
        run(&["merge", "--no-ff", "-m", "sync protected tooling", "main"]);
        run(&["push", "origin", &format!("HEAD:{branch}")]);
        remote()
    } else {
        previous.clone()
    };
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
    let original = if advance {
        "new\nmiddle\noriginal"
    } else {
        "new"
    };
    let resolved = if advance {
        "combined\nmiddle\noriginal"
    } else {
        "combined"
    };
    fs::create_dir_all(root.join(app).parent().unwrap()).unwrap();
    let (head, through) = merge(2, product, original);
    let mut item = issue(2);
    item.phase = Phase::Merged(through.clone());
    item.pr = Some("24".into());
    item.head = head.clone();
    snapshot.issues.insert(2, item);
    run(&["checkout", "-qb", "worker"]);
    fs::write(root.join(other), "keep").unwrap();
    run(&["add", other]);
    let submitted = commit(root, app, resolved, "resolve").unwrap();
    run(&["checkout", "-q", "integration"]);
    let merge_base = if refresh {
        commit(root, app, "later", "overlapping project").unwrap()
    } else if advance {
        commit(root, app, "new\nmiddle\nlater", "later product").unwrap()
    } else {
        through.clone()
    };
    let worker = if refresh {
        run(&["checkout", "-q", "worker"]);
        assert!(git(root, &["merge", "--no-ff", "-m", "refresh", "integration"]).is_err());
        let result = commit(root, app, "combined\nmiddle\nlater", "regenerate").unwrap();
        run(&["checkout", "-q", "integration"]);
        result
    } else {
        submitted.clone()
    };
    run(&["merge", "--no-ff", "-m", "worker repair", "worker"]);
    let repair = run(&["rev-parse", "HEAD"]);
    run(&["push", "origin", "integration"]);
    let mut fix = issue(3);
    fix.phase = Phase::Merged(repair.clone());
    fix.pr = Some("25".into());
    fix.head = worker.clone();
    fix.intent.outcome = format!("Reconcile {previous} and {through}");
    fix.digest = hash(&fix.intent);
    if refresh {
        worker_receipts(&mut snapshot, &mut fix, &through, &submitted, &worker, root);
    }
    snapshot.issues.insert(3, fix);
    persist(&snapshot);
    let provider = |_: String| {
        let mut g = MockGitHub::new(&f);
        let mut pr = state.promotion_pr.clone().unwrap();
        pr.head_sha = remote();
        if !conflict || pr.head_sha != previous {
            pr.base_sha = run(&["rev-parse", "main"]);
        }
        g.pr = Some(pr.clone());
        for (id, base, head, merged) in [
            (2, &base, &head, &through),
            (3, &merge_base, &worker, &repair),
        ] {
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
    if matches!(case, Scenario::Replace) {
        let tip = commit(root, "tools/helper", "new", "tooling after last receipt").unwrap();
        run(&["push", "origin", "integration"]);
        let main = run(&["rev-parse", "main"]);
        let args = format!("replace --config {} --pr 23 --batch {prior} --previous {published} --base {main} --through {tip}", config.display());
        let split = |s: &str| s.split_whitespace().map(String::from).collect::<Vec<_>>();
        let request = |s: &str, status: &str, merged: bool| {
            batch::replace::run(&split(s), |b| {
                if b != state.preview.branch() {
                    return MockGitHub::new(&f);
                }
                let mut g = provider(b);
                let pr = g.pr.as_mut().unwrap();
                pr.state = status.into();
                pr.merged = merged;
                g
            })
        };
        let replace = |s: &str| request(s, "closed", false);
        for bad in [
            "replace",
            &args.replace(&tip, "HEAD"),
            &args.replace(&prior, "old"),
            &args.replace(&published, old),
            &args.replace(&main, old),
            &args.replace(&tip, &repair),
            &args.replace("--pr 23", "--pr 24"),
        ] {
            assert!(replace(bad).is_err());
        }
        assert!(request(&args, "open", false).is_err());
        assert!(request(&args, "closed", true).is_err());
        for name in ["hold.json", "dot.json"] {
            fs::write(archive.join(name), "hold").unwrap();
            assert!(replace(&args).is_err());
            fs::remove_file(archive.join(name)).unwrap();
        }
        // Interrupt the final atomic save. Refuse pre-existing evidence on retry.
        let tmp = d.join("active.tmp");
        fs::write(&tmp, "busy").unwrap();
        assert!(replace(&args).is_err());
        fs::remove_file(tmp).unwrap();
        let pending: Value =
            serde_json::from_slice(&fs::read(archive.join("replacement-plan.json")).unwrap())
                .unwrap();
        let stray = d
            .join(pending["scope"]["batch"].as_str().unwrap())
            .join("receipt.json");
        fs::write(&stray, "unrelated").unwrap();
        assert!(replace(&args).is_err());
        fs::remove_file(stray).unwrap();
        assert_eq!(state, load());
        let result = replace(&args).unwrap();
        let next = load();
        assert_eq!(result["head"], tip);
        assert_eq!(next.preview.sync_sha, tip);
        assert_eq!(next.preview.integration_sha, tip);
        assert_ne!(next.preview.branch(), state.preview.branch());
        assert_eq!(next.issues, vec![1, 2, 3]);
        assert!(
            next.promotion_pr.is_none() && next.candidate_qa.is_none() && next.dot_marker.is_none()
        );
        assert_eq!(next.writes, WriteCounts::default());
        assert_eq!(
            fs::read_to_string(archive.join("qa-report.json")).unwrap(),
            "failed"
        );
        assert_eq!(
            serde_json::from_slice::<PromotionState>(
                &fs::read(archive.join("retired.json")).unwrap()
            )
            .unwrap(),
            state
        );
        assert!(replace(&args).is_err());
        let new_dir = d.join(next.preview.identity());
        assert!(!new_dir.join("receipt.json").exists());
        let proof = new_dir.join("replacement.json");
        let bytes = fs::read(&proof).unwrap();
        fs::write(&proof, "{}").unwrap();
        assert!(batch::with_provider(&config, true, provider).is_err());
        fs::write(&proof, bytes).unwrap();
        commit(root, "tools/helper", "moved", "later unrelated").unwrap();
        run(&["push", "origin", "integration"]);
        batch::with_provider(&config, true, |branch| {
            assert_eq!(branch, next.preview.branch());
            let mut g = MockGitHub::new(&f);
            g.create_mode = "accepted";
            g
        })
        .unwrap();
        let opened = load();
        assert_eq!(opened.writes.promotion_pr_create, 1);
        assert_eq!(opened.promotion_pr.as_ref().unwrap().head_sha, tip);
        assert_eq!(opened.writes.promotion_merge, 0);
        assert_eq!(opened.writes.testflight_upload, 0);
        // A scoped fix after replacement must keep the pinned prefix, even
        // with a newer tooling commit between the receipt and the old tip.
        let base = run(&["rev-parse", "HEAD"]);
        run(&["checkout", "-qb", "narrow"]);
        let head = commit(root, "ios/BradOS/Narrow.swift", "fix", "narrow repair").unwrap();
        run(&["checkout", "-q", "integration"]);
        run(&["merge", "--no-ff", "-m", "verified fix", "narrow"]);
        let source = run(&["rev-parse", "HEAD"]);
        run(&["push", "origin", "integration"]);
        let mut fix = issue(4);
        fix.phase = Phase::Merged(source.clone());
        fix.pr = Some("26".into());
        fix.head = head.clone();
        fix.intent.outcome = format!("Repair frozen release {tip}");
        fix.digest = hash(&fix.intent);
        snapshot.issues.insert(4, fix);
        persist(&snapshot);
        let check = |args: &str| {
            batch::repair::run(&split(args), |b| {
                let mut g = MockGitHub::new(&f);
                let mut pr = opened.promotion_pr.clone().unwrap();
                pr.head_sha = run(&["ls-remote", "origin", &format!("refs/heads/{b}")])
                    .split_whitespace()
                    .next()
                    .unwrap()
                    .to_owned();
                g.pr = Some(pr.clone());
                g.extra_prs.push(PullRequest {
                    number: 26,
                    state: "closed".into(),
                    merged: true,
                    head_ref: "factory/issue-4".into(),
                    head_sha: head.clone(),
                    base_ref: "integration".into(),
                    base_sha: base.clone(),
                    merge_sha: Some(source.clone()),
                    ..pr
                });
                g
            })
        };
        let cmd = format!(
            "repair --config {} --pr 23 --previous {tip} --merge {source}",
            config.display()
        );
        let plan = check(&cmd).unwrap();
        let receipt = check(&format!(
            "{cmd} --publish {}",
            plan["plan"].as_str().unwrap()
        ))
        .unwrap();
        assert_eq!(receipt["published"], true);
        let repaired = load();
        assert_eq!(repaired.issues, opened.issues);
        assert_eq!(repaired.preview.sync_sha, tip);
        assert_ne!(repaired.preview.integration_sha, tip);
        let after = d.join(repaired.preview.identity());
        let blocked = batch::with_provider(&config, true, |_| {
            let mut g = MockGitHub::new(&f);
            g.pr = repaired.promotion_pr.clone();
            g.gate_check = "failure".into();
            g
        })
        .unwrap_err();
        assert!(
            blocked.contains("required check has not passed"),
            "{blocked}"
        );
        assert!(!after.join("receipt.json").exists());
        return;
    }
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
    if refresh {
        for id in [1, 3] {
            let mut bad = snapshot.clone();
            bad.proofs.get_mut(&id).unwrap().tree = Some("a".repeat(40));
            persist(&bad);
            assert!(check(&request).is_err());
        }
        let corruptions: [fn(&mut Snapshot); 5] = [
            |s| s.runs.get_mut(&2).unwrap().issue = 2,
            |s| {
                s.runs.remove(&1);
            },
            |s| {
                s.assigned_sources.remove(&2);
            },
            |s| {
                s.proofs.remove(&3);
            },
            |s| s.runs.get_mut(&2).unwrap().parent = Some(3),
        ];
        for corrupt in corruptions {
            let mut wrong = snapshot.clone();
            corrupt(&mut wrong);
            persist(&wrong);
            assert!(check(&request).is_err());
        }
        persist(&snapshot);
    }
    let plan = check(&request).unwrap();
    if sync {
        // Exact parents alone cannot authorize a hand-edited tree.
        let forged = run(&[
            "commit-tree",
            &format!("{previous}^{{tree}}"),
            "-p",
            &previous,
            "-p",
            "main",
            "-m",
            "unexpected tree",
        ]);
        run(&["push", "origin", &format!("+{forged}:{branch}")]);
        assert!(check(&request).is_err());
        assert_eq!(load(), state);
        run(&["push", "origin", &format!("+{published}:{branch}")]);
    }
    assert_eq!(plan["published"], false);
    let new = plan["head"].as_str().unwrap();
    assert_eq!(remote(), published);
    assert_eq!(run(&["rev-parse", &format!("{new}^1")]), published);
    assert_eq!(run(&["show", &format!("{new}:{other}")]), "keep");
    assert_eq!(
        run(&["show", &format!("{new}:{app}")]),
        if conflict { resolved } else { "release" }
    );
    assert_eq!(run(&["show", &format!("{new}:tools/helper")]), "protected");
    if advance {
        assert_eq!(
            run(&["show", &format!("{repair}:{app}")]),
            "combined\nmiddle\nlater"
        );
        assert!(git(root, &["merge-base", "--is-ancestor", &merge_base, new]).is_err());
    }
    let mut publish = format!("{request} --publish {}", plan["plan"].as_str().unwrap());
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
        run(&["checkout", "-q", "main"]);
        let moved = commit(root, "tools/helper", "again", "advance after lost response").unwrap();
        run(&["push", "origin", "main"]);
        let retry = check(&publish).unwrap();
        assert_eq!(retry["reconciled"], new);
        assert_eq!(retry["published"], false);
        assert_eq!(retry["base"], moved);
        assert_ne!(retry["plan"], plan["plan"]);
        assert_eq!(remote(), new);
        publish = format!("{request} --publish {}", retry["plan"].as_str().unwrap());
    }
    assert_eq!(check(&publish).unwrap()["published"], true);
    assert!(check(&publish).is_err());
    let frozen = load();
    assert_eq!(frozen.issues, vec![1, 2]);
    assert_eq!(frozen.preview.integration_sha, remote());
    assert_eq!(frozen.preview.main_sha, run(&["rev-parse", "main"]));
    if conflict {
        assert_eq!(run(&["rev-parse", &format!("{}^1", remote())]), new);
        assert_eq!(
            run(&["diff", "--name-only", new, &remote()]),
            "tools/helper"
        );
    } else {
        assert_eq!(remote(), new);
    }
    assert!(
        frozen.candidate_qa.is_none() && frozen.dot_marker.is_none() && frozen.release.is_none()
    );
    let mut fresh = d.join(frozen.preview.identity());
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
    if !conflict {
        // A later exact repair must not fall back to the original threshold.
        let (follow, merged) = merge(4, "ios/BradOS/Next.swift", "later fix");
        run(&["push", "origin", "integration"]);
        let mut item = issue(4);
        item.pr = Some("26".into());
        item.phase = Phase::Merged(merged.clone());
        item.head = follow.clone();
        item.intent.outcome = format!("Repair {new}");
        item.digest = hash(&item.intent);
        snapshot.issues.insert(4, item);
        persist(&snapshot);
        let repair_provider = |b| {
            let mut g = provider(b);
            g.extra_prs.push(PullRequest {
                number: 26,
                head_ref: "factory/issue-4".into(),
                head_sha: follow.clone(),
                base_sha: repair.clone(),
                merge_sha: Some(merged.clone()),
                ..g.extra_prs[0].clone()
            });
            g
        };
        let input = format!(
            "repair --config {} --pr 23 --previous {new} --merge {merged}",
            config.display()
        );
        let retry = |s: &str| batch::repair::run(&split(s), repair_provider);
        let verified = retry(&input).unwrap();
        let apply = format!("{input} --publish {}", verified["plan"].as_str().unwrap());
        assert_eq!(retry(&apply).unwrap()["published"], true);
        let repaired = load();
        assert_eq!(repaired.issues, frozen.issues);
        assert_eq!(repaired.preview.integration_sha, verified["head"]);
        assert!(repaired.candidate_qa.is_none());
        fresh = d.join(repaired.preview.identity());
        assert!(fresh.join("supersession.json").is_file());
    }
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

fn worker_receipts(
    s: &mut Snapshot,
    issue: &mut crate::factory::Issue,
    base: &str,
    first: &str,
    final_head: &str,
    root: &Path,
) {
    use crate::factory::{Run, RunPhase, Status, Task, TaskProof};
    let spec = fixtures::spec();
    for (id, head, tip) in [(1, base, first), (2, first, first), (3, first, final_head)] {
        s.assigned_sources.insert(id, head.to_owned());
        s.runs.insert(
            id,
            Run {
                waited: 0,
                quarantine: None,
                issue: 3,
                key: spec.key.clone(),
                runner: "local".into(),
                slot: 0,
                parent: (id > 1).then_some(id - 1),
                session: None,
                model: spec.model.clone(),
                resources: Default::default(),
                phase: RunPhase::Stopped(if id == 2 { "blocked" } else { "Submitted" }.into()),
                assigned: 1,
                started: Some(1),
                stopped: Some(2),
                revision: issue.revision,
                deps: Default::default(),
            },
        );
        if id != 2 {
            s.proofs.insert(
                id,
                TaskProof {
                    head: head.to_owned(),
                    tree: Some(git(root, &["rev-parse", &format!("{tip}^{{tree}}")]).unwrap()),
                    observations: Default::default(),
                },
            );
        }
    }
    issue.tasks.insert(
        spec.key.clone(),
        Task {
            spec,
            status: Status::Satisfied(3),
            last: Some(3),
            retries: 0,
            repairs: 1,
        },
    );
}
