use super::*;

fn legacy(db: &mut Store) -> (Snapshot, Envelope) {
    planned(db, 0);
    for writer in [2, 4, 6] {
        publish(db, writer);
        usage(db, writer + 1, 500);
        apply(
            db,
            Command::Observe {
                run: writer + 1,
                report: Report::Finding {
                    task: "a".into(),
                    reason: format!("old finding {writer}"),
                },
            },
        );
    }
    let s = db.snapshot().unwrap();
    let i = &s.issues[&1];
    let request = Envelope {
        command: Command::RecoverTask {
            issue: 1,
            key: "a".into(),
            run: 6,
            action: Recovery::RecheckFinding(ReviewedRepair {
                revision: i.revision,
                head: i.head.clone(),
                digest: i.digest.clone(),
                review: 7,
                rationale: "Check the regression on the same head.".into(),
            }),
        },
        source: "operator-recheck-finding".into(),
        expected: Some(s.version),
        at: s.now,
        ..agree(1)
    };
    (s, request)
}

fn refs(path: &str) -> Option<Value> {
    let head = format!("{:040x}", 6);
    let path = path
        .replace("factory/task-1-6", "factory/task-1-4")
        .replace(&head, &"c".repeat(40));
    let r = response(&path, "")?;
    Some(
        serde_json::from_str(
            &r.to_string()
                .replace(&"c".repeat(40), &head)
                .replace(&"a".repeat(40), &format!("{:040x}", 4))
                .replace(&"b".repeat(40), &format!("{:040x}", 106))
                .replace("factory/task-1-4", "factory/task-1-6"),
        )
        .unwrap(),
    )
}

#[test]
fn legacy_limit_rechecks_once_then_only_verifier_progress_earns_a_repair() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db");
    let mut db = Store::open(&path, policy()).unwrap();
    let (before, request) = legacy(&mut db);
    assert!(db.enqueue(&request).is_err());
    assert!(db.ingest_reading(&request, None, &mut |_| None).is_err());
    assert_eq!(db.snapshot().unwrap(), before);
    let result = db.ingest_reading(&request, None, &mut refs).unwrap();
    assert_eq!(
        db.ingest_reading(&request, None, &mut |_| panic!())
            .unwrap(),
        result
    );
    let s = result.state;
    assert_eq!(s.issues[&1].tasks["a"].repairs, 2);
    assert_eq!(s.issues[&1].tasks["review"].status, Status::Assigned(8));
    assert_eq!(s.runs[&8].parent, Some(7));
    assert_eq!(s.runs[&8].deps, s.runs[&7].deps);
    assert_eq!(s.assigned_sources[&8], before.issues[&1].head);
    assert_eq!(s.issues[&1].tasks["a"].status, Status::Satisfied(6));
    assert!(s.feedback[&7].contains("old finding 6"));
    assert_eq!(s.feedback[&6], before.feedback[&6]);
    assert_eq!(s.proofs, before.proofs);
    assert_eq!(s.usage, before.usage);
    assert_eq!(s.review_history(8, "a")["previous"], 5);
    assert_eq!(s.repair_launch_stop(8), None);
    drop(db);
    let mut db = Store::open_existing(&path, policy()).unwrap();
    db.verify_replay().unwrap();
    start(&mut db, 8, 0);
    finding(&mut db, 8, "other-failure", 5, 500);
    let s = db.snapshot().unwrap();
    assert_eq!(s.issues[&1].tasks["a"].status, Status::Assigned(9));
    assert_eq!(s.issues[&1].tasks["a"].repairs, 3);
    assert_eq!(s.issues[&1].tasks["review"].status, Status::Waiting);
    assert_eq!(s.runs[&9].parent, Some(6));
    db.verify_replay().unwrap();
}

#[test]
fn recheck_cannot_reset_or_reinterpret_a_current_report() {
    let mut db = Store::open(Path::new(":memory:"), policy()).unwrap();
    let (s, request) = legacy(&mut db);
    for change in [
        |v: &mut Snapshot| {
            v.paused.insert(1);
        },
        |v: &mut Snapshot| {
            v.usage = Usage::default();
        },
        |v: &mut Snapshot| {
            v.feedback.insert(7, "already reviewed".into());
        },
        |v: &mut Snapshot| {
            v.feedback
                .insert(5, "earlier review has structured evidence".into());
        },
        |v: &mut Snapshot| {
            v.proofs.get_mut(&6).unwrap().tree = v.proofs[&4].tree.clone();
        },
        |v: &mut Snapshot| {
            v.assigned_sources.insert(5, v.issues[&1].head.clone());
        },
        |v: &mut Snapshot| {
            v.runs.get_mut(&7).unwrap().quarantine = Some("waiting".into());
        },
        |v: &mut Snapshot| {
            v.runs.get_mut(&6).unwrap().session = None;
        },
        |v: &mut Snapshot| {
            v.issues
                .get_mut(&1)
                .unwrap()
                .tasks
                .get_mut("a")
                .unwrap()
                .repairs = 1;
        },
    ] {
        let mut v = s.clone();
        change(&mut v);
        assert!(decide(&v, &request, &policy()).is_err());
    }
    for change in [
        |r: &mut Envelope| r.expected = None,
        |r: &mut Envelope| r.at += 1,
        |r: &mut Envelope| r.source = "foreman-mcp".into(),
    ] {
        let mut r = request.clone();
        change(&mut r);
        assert!(decide(&s, &r, &policy()).is_err());
    }
    let mut no_slots = policy();
    no_slots.limit = 0;
    assert!(decide(&s, &request, &no_slots).is_err());
    let mut s = s;
    s.feedback.insert(
        4,
        format!(
            "One authorized repair after independent review 5\n{}",
            s.feedback[&4]
        ),
    );
    let next = decide(&s, &request, &policy()).unwrap().state;
    assert_eq!(next.issues[&1].tasks["review"].status, Status::Assigned(8));
    assert_eq!(next.feedback[&4], s.feedback[&4]);
}
