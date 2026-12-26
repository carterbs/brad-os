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

#[test]
fn only_an_empty_legacy_reassessment_can_be_completed_once_by_a_new_verifier() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("report");
    let mut db = Store::open(&path, policy()).unwrap();
    let (_, first) = legacy(&mut db);
    db.ingest_reading(&first, None, &mut refs).unwrap();
    // The old thread returned the prior wire format, with no observations.
    let (op, Effect::Launch { spec, .. }) = db.service_claim().unwrap().unwrap() else {
        panic!()
    };
    let b = Binding::new(8, "thread-7".into(), "second".into()).unwrap();
    db.bind(&op, &json!(b).to_string()).unwrap();
    apply(
        &mut db,
        Command::Observe {
            run: 8,
            report: b.started(spec.model),
        },
    );
    let mut sample = db
        .snapshot()
        .unwrap()
        .usage
        .samples()
        .find(|v| v.run == 7)
        .unwrap()
        .clone();
    sample.seq = 2;
    sample.run = 8;
    sample.codex.as_mut().unwrap().id = "second".into();
    apply(&mut db, Command::Usage(sample));
    finding(&mut db, 8, "", 0, 0);
    let before = db.snapshot().unwrap();
    assert!(
        matches!(&before.issues[&1].tasks["a"].status, Status::Blocked(s) if s.contains("missing stable defect"))
    );
    let mut request = first.clone();
    request.expected = Some(before.version);
    request.at = before.now;
    request.source = "operator-complete-finding".into();
    request.id = "finish-observations".into();
    let Command::RecoverTask { action, .. } = &mut request.command else {
        panic!()
    };
    let Recovery::RecheckFinding(mut proof) = action.clone() else {
        panic!()
    };
    proof.review = 8;
    *action = Recovery::CompleteFinding(proof);
    assert!(db.enqueue(&request).is_err());
    let mut fake = request.clone();
    fake.source = first.source;
    assert!(decide(&before, &fake, &policy()).is_err());
    for mutate in [
        |s: &mut Snapshot| {
            s.paused.insert(1);
        },
        |s: &mut Snapshot| {
            s.feedback.remove(&7);
        },
        |s: &mut Snapshot| {
            s.feedback.remove(&8);
        },
        |s: &mut Snapshot| {
            s.feedback.insert(8, "invalid".into());
        },
        |s: &mut Snapshot| {
            s.runs.get_mut(&8).unwrap().parent = None;
        },
        |s: &mut Snapshot| {
            s.assigned_sources.insert(7, "f".repeat(40));
        },
        |s: &mut Snapshot| {
            s.runs.get_mut(&7).unwrap().session = None;
        },
        |s: &mut Snapshot| {
            s.runs.get_mut(&7).unwrap().quarantine = Some("wait".into());
        },
        |s: &mut Snapshot| {
            s.usage = Usage::default();
        },
        |s: &mut Snapshot| {
            s.feedback.insert(
                8,
                s.feedback[&8].replace("\"defect\":\"\"", "\"defect\":\"repeat\""),
            );
        },
        |s: &mut Snapshot| {
            s.feedback.insert(
                8,
                s.feedback[&8].replace("\"previous\":0", "\"previous\":5"),
            );
        },
        |s: &mut Snapshot| {
            s.issues
                .get_mut(&1)
                .unwrap()
                .tasks
                .get_mut("a")
                .unwrap()
                .status = Status::Blocked("other".into());
        },
    ] {
        let mut s = before.clone();
        mutate(&mut s);
        assert!(decide(&s, &request, &policy()).is_err());
    }
    assert!(db.ingest_reading(&request, None, &mut |_| None).is_err());
    let t = db.ingest_reading(&request, None, &mut refs).unwrap();
    assert_eq!(
        db.ingest_reading(&request, None, &mut |_| panic!())
            .unwrap(),
        t
    );
    assert_eq!(t.state.runs[&9].parent, Some(8));
    assert_eq!(t.state.runs[&9].deps, before.runs[&8].deps);
    assert_eq!(t.state.usage, before.usage);
    assert_eq!(t.state.feedback[&7], before.feedback[&7]);
    assert_eq!(t.state.issues[&1].tasks["a"].repairs, 2);
    assert_eq!(t.state.review_history(9, "a")["previous"], 5);
    assert_eq!(t.state.repair_launch_stop(9), None);
    assert!(t.state.feedback[&8].contains("reproduced"));
    drop(db);
    let mut db = Store::open_existing(&path, policy()).unwrap();
    db.verify_replay().unwrap();
    start(&mut db, 9, 0);
    finding(&mut db, 9, "distinct", 5, 600);
    let s = db.snapshot().unwrap();
    assert_eq!(s.issues[&1].tasks["a"].status, Status::Assigned(10));
    assert_eq!(s.issues[&1].tasks["a"].repairs, 3);
    assert_eq!(s.assigned_sources[&10], before.issues[&1].head);
    assert!(s.feedback[&6].contains("distinct"));
    let mut changed = request;
    changed.expected = Some(s.version);
    changed.id = "again".into();
    assert!(db.ingest_reading(&changed, None, &mut refs).is_err());
    db.verify_replay().unwrap();
}
