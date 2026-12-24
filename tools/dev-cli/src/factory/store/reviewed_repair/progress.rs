use super::*;

fn usage(db: &mut Store, run: u64, tokens: u64) {
    apply(
        db,
        Command::Usage(Sample {
            codex: Some(
                serde_json::from_value(json!({"model":"approved","id":"verified","total":null}))
                    .unwrap(),
            ),
            run,
            source: "codex".into(),
            session: format!("thread-{run}"),
            seq: 1,
            cumulative: false,
            included_cached: true,
            included_reasoning: true,
            currency: "USD".into(),
            price_version: "unpriced".into(),
            counters: Counters {
                input: Some(tokens - 1),
                cached: Some(1),
                output: Some(1),
                reasoning: Some(1),
                ..Counters::default()
            },
            missing: Some("no charge".into()),
        }),
    );
}

fn publish(db: &mut Store, n: u64) {
    let base = db.snapshot().unwrap().issues[&1].head.clone();
    let next = format!("{n:040x}");
    start(db, n, 0);
    usage(db, n, 1000);
    let proof = TaskProof {
        head: base,
        tree: Some(format!("{:040x}", 100 + n)),
        observations: spec()
            .criteria
            .into_iter()
            .map(|c| (c, "checked".into()))
            .collect(),
    };
    apply(
        db,
        Command::Observe {
            run: n,
            report: Report::Proven(proof),
        },
    );
    receipt(
        db,
        Receipt::Verified {
            candidate: Some(next.clone()),
        },
    );
    receipt(db, Receipt::Published(next));
    start(db, n + 1, 0);
}

fn finding(db: &mut Store, n: u64, defect: &str, previous: u64, tokens: u64) {
    if tokens > 0 {
        usage(db, n, tokens);
    }
    let report=serde_json::from_value(json!({"ReviewedFinding":{
        "task":"a","reason":format!("reproduced {defect} at {n}"),"defect":defect,
        "previous":previous,"retest":if previous==0{""}else{"Prior regression now passes on this head"}
    }})).unwrap();
    apply(db, Command::Observe { run: n, report });
}

#[test]
fn new_defects_with_observed_fixes_continue_past_two_and_repeat_stops_after_restart() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("journal");
    let mut db = Store::open(&path, policy()).unwrap();
    planned(&mut db, 0);
    for (run, defect, previous) in [
        (2, "empty-checkpoint", 0),
        (4, "resume-loss", 3),
        (6, "lost-reply", 5),
    ] {
        publish(&mut db, run);
        finding(&mut db, run + 1, defect, previous, 900);
        let state = db.snapshot().unwrap();
        let issue = &state.issues[&1];
        assert_eq!(issue.tasks["a"].status, Status::Assigned(run + 2));
        assert_eq!(state.runs[&(run + 2)].parent, Some(run));
        assert_eq!(issue.tasks["review"].status, Status::Waiting);
        assert_eq!(state.assigned_sources[&(run + 2)], issue.head);
    }
    drop(db);
    let mut db = Store::open_existing(&path, policy()).unwrap();
    db.verify_replay().unwrap();
    publish(&mut db, 8);
    finding(&mut db, 9, "empty-checkpoint", 7, 100);
    let s = db.snapshot().unwrap();
    assert!(
        matches!(&s.issues[&1].tasks["a"].status,Status::Blocked(why) if why.contains("repeat"))
    );
    assert!(s.claims().is_empty());
    db.verify_replay().unwrap();
}

fn active_review() -> Store {
    let mut db = Store::open(Path::new(":memory:"), policy()).unwrap();
    planned(&mut db, 0);
    publish(&mut db, 2);
    finding(&mut db, 3, "empty-checkpoint", 0, 900);
    publish(&mut db, 4);
    db
}

#[test]
fn exact_token_boundary_counts_writer_and_inspector_without_double_counting_cache_or_reasoning() {
    let remaining = review_progress::TOKEN_LIMIT - 1900;
    for (tokens, stop) in [
        (remaining - 1, None),
        (remaining, Some("budget reached")),
        (remaining + 1, Some("budget reached")),
        (0, Some("usage unavailable")),
    ] {
        let mut db = active_review();
        finding(&mut db, 5, "resume-loss", 3, tokens);
        let s = db.snapshot().unwrap();
        let t = &s.issues[&1].tasks["a"];
        if let Some(why) = stop {
            assert!(
                matches!(&t.status,Status::Blocked(reason) if reason.contains(why)),
                "{:?}",
                t.status
            );
            assert_eq!(t.repairs, 1);
            assert!(s.claims().is_empty());
            assert!(s.events.is_empty());
        } else {
            assert_eq!(t.status, Status::Assigned(6));
            assert_eq!(t.repairs, 2);
        }
        db.verify_replay().unwrap();
    }
}

#[test]
fn progress_is_bound_to_exact_subject_independent_reviewer_and_previous_generation() {
    use review_progress::Decision::*;
    let mut db = active_review();
    usage(&mut db, 5, 100);
    let s = db.snapshot().unwrap();
    let f = ReviewedFinding {
        task: "a".into(),
        reason: "resume lost checkpoint".into(),
        defect: "resume-loss".into(),
        previous: 3,
        retest: "empty checkpoint regression rejected on repaired tree".into(),
    };
    let history = s.review_history(5, "a");
    assert_eq!(history["previous"], 3);
    assert_eq!(history["findings"][0]["defect"], "empty-checkpoint");
    assert_eq!(history["findings"][0]["writer"], 2);
    let mut check = s.clone();
    check
        .get(1)
        .unwrap()
        .tasks
        .get_mut("review")
        .unwrap()
        .spec
        .kind = Kind::Check;
    assert_eq!(check.assess_finding(5, &f), Progress);
    let mut other_revision = s.clone();
    other_revision.runs.get_mut(&3).unwrap().revision += 1;
    assert_eq!(other_revision.review_history(5, "a")["previous"], 0);
    assert!(matches!(other_revision.assess_finding(5, &f), Stop(_)));
    assert_eq!(s.assess_finding(5, &f), Progress);
    for change in [
        |v: &mut ReviewedFinding| v.task = "different".into(),
        |v: &mut ReviewedFinding| v.previous = 0,
        |v: &mut ReviewedFinding| v.previous = 2,
        |v: &mut ReviewedFinding| v.defect = "empty-checkpoint".into(),
        |v: &mut ReviewedFinding| v.defect.clear(),
        |v: &mut ReviewedFinding| v.defect = "Not stable".into(),
        |v: &mut ReviewedFinding| v.retest.clear(),
        |v: &mut ReviewedFinding| v.reason = "REPRODUCED EMPTY-CHECKPOINT AT 3".into(),
    ] {
        let mut bad = f.clone();
        change(&mut bad);
        assert!(matches!(s.assess_finding(5, &bad), Stop(_)));
    }
    for change in [
        |v: &mut Snapshot| v.runs.get_mut(&5).unwrap().session = None,
        |v: &mut Snapshot| {
            v.runs.get_mut(&5).unwrap().session =
                Some(json!(Binding::new(5, "thread-4".into(), "t".into()).unwrap()).to_string())
        },
        |v: &mut Snapshot| v.runs.get_mut(&4).unwrap().session = None,
        |v: &mut Snapshot| v.runs.get_mut(&4).unwrap().quarantine = Some("unverified".into()),
        |v: &mut Snapshot| {
            v.get(1)
                .unwrap()
                .tasks
                .get_mut("review")
                .unwrap()
                .spec
                .review = None
        },
        |v: &mut Snapshot| v.get(1).unwrap().pr = Some("5".into()),
        |v: &mut Snapshot| {
            v.assigned_sources.insert(5, "d".repeat(40));
        },
        |v: &mut Snapshot| {
            v.assigned_sources.insert(3, v.issues[&1].head.clone());
        },
        |v: &mut Snapshot| {
            v.proofs.get_mut(&4).unwrap().tree = v.proofs[&2].tree.clone();
        },
        |v: &mut Snapshot| {
            v.proofs.remove(&2);
        },
        |v: &mut Snapshot| {
            v.proofs.remove(&4);
        },
        |v: &mut Snapshot| v.usage = Usage::default(),
    ] {
        let mut bad = s.clone();
        change(&mut bad);
        assert!(matches!(bad.assess_finding(5, &f), Stop(_)));
    }
}

#[test]
fn legacy_review_requires_new_retest_and_can_never_supply_its_own_clearance() {
    use review_progress::Decision::*;
    let mut db = active_review();
    usage(&mut db, 5, 500);
    let mut s = db.snapshot().unwrap();
    s.feedback.remove(&3);
    let f = ReviewedFinding {
        task: "a".into(),
        reason: "new failure".into(),
        defect: "resume-loss".into(),
        previous: 3,
        retest: "old regression now passes on the new head".into(),
    };
    assert_eq!(
        s.review_history(5, "a")["findings"][0]["reason"],
        "reproduced empty-checkpoint at 3"
    );
    assert_eq!(s.assess_finding(5, &f), Progress);
    s.feedback.remove(&2);
    assert!(matches!(s.assess_finding(5, &f), Stop(_)));
}

#[test]
fn a_continuation_cannot_launch_another_paid_turn_after_spending_the_budget() {
    let mut db = Store::open(Path::new(":memory:"), policy()).unwrap();
    planned(&mut db, 0);
    publish(&mut db, 2);
    finding(&mut db, 3, "empty-checkpoint", 0, 500);
    assert!(db.snapshot().unwrap().repair_launch_stop(4).is_none());
    start(&mut db, 4, 0);
    usage(&mut db, 4, review_progress::TOKEN_LIMIT - 500);
    assert!(db.snapshot().unwrap().repair_launch_stop(4).is_none());
    apply(
        &mut db,
        Command::Observe {
            run: 4,
            report: Report::Continue("checkpoint after fix".into()),
        },
    );
    let s = db.snapshot().unwrap();
    assert_eq!(s.repair_launch_stop(5), Some("repair token budget reached"));
    assert!(s.runs[&5].started.is_none());
    let mut review = s.clone();
    let r = review.runs.get_mut(&5).unwrap();
    r.key = "review".into();
    r.deps.insert("a".into(), 4);
    review.get(1).unwrap().tasks.get_mut("a").unwrap().status = Status::Satisfied(4);
    assert_eq!(
        review.repair_launch_stop(5),
        Some("repair token budget reached")
    );
    let mut missing = s.clone();
    missing.usage = Usage::default();
    assert_eq!(
        missing.repair_launch_stop(5),
        Some("repair usage unavailable")
    );
    let mut legacy = s.clone();
    legacy.feedback.remove(&3);
    assert_eq!(legacy.repair_launch_stop(5), None);
}

#[test]
fn unknown_duplicate_or_mismatched_usage_fails_closed() {
    let mut db = active_review();
    usage(&mut db, 5, 100);
    let s = db.snapshot().unwrap();
    let f = ReviewedFinding {
        task: "a".into(),
        reason: "resume lost checkpoint".into(),
        defect: "resume-loss".into(),
        previous: 3,
        retest: "old regression verified".into(),
    };
    let sample = s.usage.samples().find(|v| v.run == 5).unwrap().clone();
    for change in [
        |v: &mut Sample| v.included_cached = false,
        |v: &mut Sample| v.included_reasoning = false,
        |v: &mut Sample| v.session = "other".into(),
        |v: &mut Sample| v.source = "other".into(),
        |v: &mut Sample| v.codex = None,
        |v: &mut Sample| v.seq = 3,
        |v: &mut Sample| v.counters.output = Some(0),
        |v: &mut Sample| v.counters.input = None,
        |v: &mut Sample| v.counters.input = Some(u64::MAX),
        |v: &mut Sample| {
            v.codex = Some(
                serde_json::from_value(json!({"model":"approved","id":"wrong","total":null}))
                    .unwrap(),
            )
        },
    ] {
        let mut bad = s.clone();
        bad.usage = Usage::default();
        for v in s.usage.samples().filter(|v| v.run != 5) {
            bad.usage.record(v.clone()).unwrap();
        }
        let mut changed = sample.clone();
        change(&mut changed);
        bad.usage.record(changed).unwrap();
        assert_eq!(
            bad.assess_finding(5, &f),
            review_progress::Decision::Stop("repair usage unavailable")
        );
    }
    let mut extra = s;
    let mut duplicate = sample;
    duplicate.seq += 1;
    duplicate.codex.as_mut().unwrap().id = "another-turn".into();
    extra.usage.record(duplicate).unwrap();
    assert_eq!(
        extra.assess_finding(5, &f),
        review_progress::Decision::Stop("repair usage unavailable")
    );
}

mod recheck;
