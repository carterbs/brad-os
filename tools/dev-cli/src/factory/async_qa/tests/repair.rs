use super::*;
use crate::factory::{github::CHECKS, store::Store, Actor, Command, Envelope, Intent};
use defects::PendingProposal;
use evidence::{product_scope, Defect};
use promote::{fixture::LocalRemote, Action, Local, Progress, Remote};
use serde_json::{json, Value};
use std::{
    io::Write,
    os::unix::fs::PermissionsExt,
    path::Path,
    process::{Command as Process, Stdio},
};

fn agree(db: &mut Store, pending: &PendingProposal, state: &Snapshot, head: &str) -> Snapshot {
    let mut command = fixtures::agree(8).command;
    if let Command::Agree {
        intent,
        digest,
        proposal,
        head: assigned,
        ..
    } = &mut command
    {
        *intent = Intent::from_proposal(&pending.text).unwrap();
        *digest = hash(intent);
        *proposal = Some(pending.key.clone());
        *assigned = head.into();
    }
    db.apply(&Envelope {
        actor: Actor::Dot,
        expected: Some(state.version),
        at: state.now,
        command,
        ..fixtures::agree(8)
    })
    .unwrap()
    .state
}

fn git(repo: &Path, args: &[&str], input: &str) -> String {
    let mut child = Process::new("git")
        .current_dir(repo)
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(input.as_bytes())
        .unwrap();
    let output = child.wait_with_output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap().trim().to_owned()
}

fn observation(repo: &Path, reference: &str, value: Value) {
    let blob = git(repo, &["hash-object", "-w", "--stdin"], &value.to_string());
    git(repo, &["update-ref", reference, &blob], "");
}

fn green(repo: &Path, sha: &str) {
    observation(
        repo,
        &format!("refs/factory/qualification/ci/{sha}"),
        json!({"commit":sha,"passed":CHECKS}),
    );
}

fn save(root: &Path, qa: Coordinator) {
    journal::transact(root, |_: Option<Coordinator>| Ok((qa, ()))).unwrap();
}

#[test]
fn failed_candidate_requires_linked_repair_propagation_and_exact_reverification() {
    let mut history = LocalRemote::new();
    let repo = history.path().canonicalize().unwrap();
    std::fs::set_permissions(&repo, std::fs::Permissions::from_mode(0o700)).unwrap();
    observation(
        &repo,
        "refs/factory/qualification/policy",
        json!({"version":1,"required_reviews":1,"checks":CHECKS}),
    );
    let mut remote = Local::open(&repo).unwrap();
    let main = remote.tip("main").unwrap().unwrap();
    let mut previous = main.clone();
    let journal_dir = private();
    let root = journal_dir.path();
    let receipts = private();
    let clearance = MainQaClearance {
        repository: "carterbs/brad-os".into(),
        commit: main.clone(),
        candidate: main.clone(),
        tree: remote.commit(&main).unwrap().tree,
        evidence_digest: "f".repeat(64),
    };
    let mut qa = Coordinator::new(Baseline {
        head: main.clone(),
        main: main.clone(),
        tree: clearance.tree.clone(),
        evidence_digest: clearance.evidence_digest.clone(),
    })
    .unwrap();
    let mut policy = fixtures::policy();
    policy.project = "brados-live".into();
    qa.enroll(&policy, 1, &clearance).unwrap();
    let mut add = |n| {
        let (head, tree) = history.add_integration(&format!("fixture work for issue {n}"));
        let mut result = feature(n);
        result.oid = head.clone();
        result.tree = tree;
        result.first_parent = std::mem::replace(&mut previous, head.clone());
        result.obligations[0].implementation_head = head;
        result
    };
    qa.enqueue(&(2..=6).map(&mut add).collect::<Vec<_>>(), 7)
        .unwrap();
    save(root, qa);
    assert!(matches!(
        Coordinator::advance(root, &mut remote, None).unwrap(),
        Progress::Action(Action::PublishRef(_))
    ));
    assert!(matches!(
        Coordinator::advance(root, &mut remote, None).unwrap(),
        Progress::Action(Action::OpenPull(_))
    ));
    let mut qa: Coordinator = journal::read(root).unwrap().unwrap();
    let (candidate, run) = qa.claim().unwrap();
    green(&repo, &candidate.head);
    let (mut failed, mut host) = evidence(&candidate, run);
    let criterion = "inclusive";
    for observed in failed
        .observations
        .values_mut()
        .flat_map(BTreeMap::values_mut)
    {
        *observed = Observation::Inconclusive {
            reason: "The failed assertion stopped the scripted check before this criterion.".into(),
        };
    }
    failed.observations.get_mut(&2).unwrap().insert(
        criterion.into(),
        Observation::Failed {
            defect: Defect {
                summary: "Missing midnight workouts".into(),
                expected: "Midnight workout included in the selected date".into(),
                observed: "Midnight workout missing".into(),
                reproduction: vec![
                    "Seed a workout at midnight".into(),
                    "Select the date in History".into(),
                ],
            },
            artifacts: host.artifacts.clone(),
        },
    );
    let ancestry = |base: &str, head: &str| promote::includes(&repo, base, head);
    host.product_failures.insert(product_scope(3, criterion));
    assert!(qa.finish(&failed, &host, ancestry).is_err());
    host.product_failures = BTreeSet::from([product_scope(2, criterion)]);
    qa.finish(&failed, &host, ancestry).unwrap();
    assert!(!qa.cleared());
    save(root, qa);
    assert!(matches!(
        Coordinator::advance(root, &mut remote, Some(&host)).unwrap(),
        Progress::AwaitQa
    ));
    assert_eq!(remote.tip("main").unwrap(), Some(main.clone()));

    let db_path = root.join("factory.db");
    let mut db = Store::open(&db_path, policy.clone()).unwrap();
    let empty = db.snapshot().unwrap();
    let qa: Coordinator = journal::read(root).unwrap().unwrap();
    let pending = qa.proposals(&empty).unwrap().remove(0);
    qa.submit_proposals(&mut db, &empty).unwrap();
    drop(db);
    // Reopen both stores as after a lost response. No second write is queued.
    let mut db = Store::open(&db_path, policy.clone()).unwrap();
    let mut qa: Coordinator = journal::read(root).unwrap().unwrap();
    assert_eq!(qa.proposals(&empty).unwrap(), [pending.clone()]);
    qa.submit_proposals(&mut db, &empty).unwrap();
    assert_eq!(db.ingress_count().unwrap(), 1);
    assert!(db.consume().unwrap());
    let submitted = db.snapshot().unwrap();
    assert_eq!(submitted.proposals.get(&pending.key), Some(&pending.text));
    assert!(submitted.issues.is_empty());
    qa.submit_proposals(&mut db, &submitted).unwrap();
    assert_eq!(db.ingress_count().unwrap(), 0);

    // The local fix commit is propagated to protected integration. QA still
    // requires an authorized issue link and a fresh receipt before promotion.
    let mut forward_merge = add(8);
    let later = add(9);
    let integration =
        promote::verify_fix_integration(&candidate.head, &forward_merge.oid, &mut remote).unwrap();
    assert_eq!(integration, later.oid);
    let fix = Repair {
        issue: 2,
        head: forward_merge.oid.clone(),
        first_parent: candidate.head.clone(),
        tree: forward_merge.tree.clone(),
        defect_digest: pending.defect.clone(),
        forward_integration: integration,
    };
    assert!(qa.repair(fix.clone(), 8, &submitted, ancestry).is_err());
    let approved = agree(&mut db, &pending, &submitted, &forward_merge.oid);
    assert_eq!(approved, db.snapshot().unwrap());
    assert_eq!(approved.links[&pending.key], 8);
    assert!(qa.repair(fix.clone(), 8, &approved, ancestry).is_err());
    let intent = approved.issues[&8].intent.clone();
    forward_merge.obligations[0].intent_digest = hash(&intent);
    forward_merge.obligations[0].intent = intent;
    // A separate branch from the frozen head can be merged after unrelated
    // work. The candidate must include only the fix, never its merge parent.
    let make = |parents: &[&str]| {
        let mut args = vec![
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "-c",
            "commit.gpgSign=false",
            "commit-tree",
            &later.tree,
        ];
        for parent in parents {
            args.extend(["-p", parent]);
        }
        git(&repo, &args, "independent work")
    };
    let other = make(&[&candidate.head]);
    for valid in [false, true] {
        let mut alternate: Coordinator = journal::read(root).unwrap().unwrap();
        let mut adjacent = later.clone();
        adjacent.first_parent = candidate.head.clone();
        adjacent.oid = other.clone();
        let mut merged = forward_merge.clone();
        merged.first_parent = other.clone();
        merged.tree = later.tree.clone();
        merged.oid = if valid {
            make(&[&other, &fix.head])
        } else {
            make(&[&other])
        };
        let mut receipt = approved.clone();
        receipt.issues.get_mut(&8).unwrap().phase =
            crate::factory::Phase::Merged(merged.oid.clone());
        alternate.enqueue(&[adjacent, merged], 10).unwrap();
        assert_eq!(alternate.reconcile_repairs(&repo, &receipt).is_ok(), valid);
        if valid {
            assert_eq!(alternate.candidate().unwrap().head, fix.head);
            assert_eq!(alternate.candidate().unwrap().tree, fix.tree);
        } else {
            assert_eq!(alternate.candidate().unwrap(), &candidate);
        }
    }
    qa.enqueue(&[forward_merge, later], 10).unwrap();
    let mut wrong_scope = fix.clone();
    wrong_scope.issue = 3;
    assert!(qa.repair(wrong_scope, 8, &approved, ancestry).is_err());
    let mut unpropagated = fix.clone();
    unpropagated.forward_integration = candidate.head.clone();
    assert!(qa.repair(unpropagated, 8, &approved, ancestry).is_err());
    assert_eq!(qa.candidate().unwrap(), &candidate);
    save(root, qa);
    let consumer = pipeline::Consumer {
        directory: root,
        database: &db_path,
        repository: &repo,
        policy: &policy,
        maintenance: &BTreeSet::new(),
        receipts: receipts.path(),
    };
    let tip = remote.tip("integration").unwrap().unwrap();
    let mut poll =
        |snapshot| consumer.step(&mut remote, &tip, snapshot, 12, |_| panic!("old evidence"));
    assert!(matches!(
        poll(&approved).unwrap(),
        pipeline::Next::Repair(_)
    ));
    let mut merged = approved.clone();
    merged.issues.get_mut(&8).unwrap().phase = crate::factory::Phase::Merged(fix.head.clone());
    let mut wrong = merged.clone();
    wrong.issues.get_mut(&8).unwrap().head = candidate.head.clone();
    assert!(poll(&wrong).is_err());
    assert!(matches!(
        poll(&merged).unwrap(),
        pipeline::Next::Promotion(Progress::Action(Action::PublishRef(_)))
    ));
    assert!(matches!(
        Coordinator::advance(root, &mut remote, None).unwrap(),
        Progress::Action(Action::OpenPull(_))
    ));
    let mut qa: Coordinator = journal::read(root).unwrap().unwrap();
    let (repaired, rerun) = qa.claim().unwrap();
    assert_ne!(repaired.id(), candidate.id());
    assert_eq!(repaired.obligations().count(), 5);
    assert!(qa.finish(&failed, &host, ancestry).is_err());
    let (passed, trusted) = evidence(&repaired, rerun);
    let mut missing = trusted.clone();
    missing.artifacts.clear();
    assert!(qa.finish(&passed, &missing, ancestry).is_err());
    qa.finish(&passed, &trusted, ancestry).unwrap();
    save(root, qa);

    green(&repo, &repaired.head);
    let review = format!("refs/factory/qualification/pulls/{}", repaired.id());
    let mut row: Value =
        serde_json::from_str(&git(&repo, &["cat-file", "blob", &review], "")).unwrap();
    row["approved"] = json!(true);
    observation(&repo, &review, row);
    assert!(matches!(
        Coordinator::advance(root, &mut remote, None).unwrap(),
        Progress::AwaitQa
    ));
    for stale in [&host, &missing] {
        assert!(Coordinator::advance(root, &mut remote, Some(stale)).is_err());
    }
    assert_eq!(remote.tip("main").unwrap(), Some(main));
    assert!(matches!(
        Coordinator::advance(root, &mut remote, Some(&trusted)).unwrap(),
        Progress::Action(Action::MergePull { .. })
    ));
    assert!(matches!(
        Coordinator::advance(root, &mut remote, Some(&trusted)).unwrap(),
        Progress::AwaitChecks
    ));
    let promoted = remote.tip("main").unwrap().unwrap();
    let mut remote = Local::open(&repo).unwrap();
    assert!(Coordinator::advance(root, &mut remote, None).is_err());
    let qa: Coordinator = journal::read(root).unwrap().unwrap();
    assert!(qa.export(receipts.path(), &repo).is_err());
    green(&repo, &promoted);
    assert!(matches!(
        Coordinator::advance(root, &mut remote, Some(&trusted)).unwrap(),
        Progress::Promoted(_)
    ));
    let mut qa: Coordinator = journal::read(root).unwrap().unwrap();
    for _ in 0..2 {
        qa.export(receipts.path(), &repo).unwrap();
    }
    assert_eq!(std::fs::read_dir(receipts.path()).unwrap().count(), 1);
    let receipt: MainQaClearance = serde_json::from_slice(
        &std::fs::read(receipts.path().join(format!("{promoted}.json"))).unwrap(),
    )
    .unwrap();
    assert_eq!(receipt.commit, promoted);
    assert_eq!(receipt.candidate, repaired.head);
    assert_eq!(receipt.tree, repaired.tree);
    assert_eq!(remote.commit(&promoted).unwrap().tree, repaired.tree);
    qa.enqueue(&[], 700).unwrap();
    let (next, _) = qa.claim().unwrap();
    assert_eq!(next.main, promoted);
    assert_eq!(
        next.obligations().map(|o| o.issue).collect::<Vec<_>>(),
        [8, 9]
    );
    db.verify_replay().unwrap();
}
