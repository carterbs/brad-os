use super::*;
use crate::factory::fixtures::{agree, policy};
use crate::factory::service::ownership::tests::stopped;

fn code(reason: &str) -> Snapshot {
    let mut s = stopped(Kind::Code, true);
    s.get(1).unwrap().tasks.get_mut("a").unwrap().status = Status::Blocked(reason.into());
    s
}

fn plan() -> Snapshot {
    let mut input = agree(1);
    if let Command::Agree { head, .. } = &mut input.command {
        *head = "a".repeat(40)
    }
    let mut s = decide(&Snapshot::default(), &input, &policy())
        .unwrap()
        .state;
    let b = Binding::new(1, "thread".into(), "turn".into()).unwrap();
    s.observe(&policy(), 1, b.started(policy().planner.model))
        .unwrap();
    s.observe(
        &policy(),
        1,
        Report::Blocked("Planner requires intervention".into()),
    )
    .unwrap();
    s
}

fn select(s: &Snapshot, q: &str) -> Option<Envelope> {
    choose(
        s,
        &policy(),
        7,
        |_, _| Some(q.into()),
        |_, _, _| Some(("a".repeat(40), "b".repeat(40))),
    )
}

#[test]
fn a_single_fresh_worker_owns_the_resolution_without_approving_scope() {
    for (s, q) in [
        (
            code("Codex reported a blocker"),
            "Already published, eight conflicts with integration",
        ),
        (
            code(decisions::MISSING),
            "PREREQUISITE: AF_UNIX supervisor bind EPERM",
        ),
        (
            plan(),
            "Do we need to add an importer with a shared identifier?",
        ),
    ] {
        let request = select(&s, q).unwrap();
        let mut next = decide(&s, &request, &policy()).unwrap().state;
        let n = *next.runs.keys().next_back().unwrap();
        let parent = next.runs[&n].parent.unwrap();
        assert_eq!(next.runs[&n].key, s.runs[&parent].key);
        assert_eq!(next.issues[&1].digest, s.issues[&1].digest);
        assert_eq!(next.issues[&1].head, s.issues[&1].head);
        assert_eq!(
            next.runs.values().filter(|r| r.stopped.is_none()).count(),
            1
        );
        assert!(decide(&next, &request, &policy()).is_err());
        assert!(next.feedback[&parent].starts_with(PREFIX));
        if next.runs[&n].key != "plan" {
            assert!(next.feedback[&parent].contains("pinned integration commit"));
            assert!(next.feedback[&parent].contains("no repeat validation"));
        }
        let mut packet = json!({});
        attach(&next, n, &mut packet);
        assert_eq!(packet["worker_resolution"]["integration"], "b".repeat(40));
        assert_eq!(packet["worker_resolution"]["issue_tip"], "a".repeat(40));
        assert_eq!(packet["worker_resolution"]["stopped_run"], parent);
        assert!(pins(&next, n).is_some());
        let mut stale = next.clone();
        stale
            .feedback
            .insert(parent, "Worker resolution fake head".into());
        assert!(pins(&stale, n).is_none());
        stale.runs.get_mut(&parent).unwrap().revision += 1;
        assert!(pins(&stale, n).is_none());
        assert!(!next.feedback[&parent].contains(q));
        let role = next.issues[&1].tasks[&next.runs[&n].key].spec.model;
        next.observe(
            &policy(),
            n,
            Binding::new(n, "fresh".into(), "new".into())
                .unwrap()
                .started(role),
        )
        .unwrap();
        let Status::Blocked(why) = s.issues[&1].tasks[&next.runs[&n].key].status.clone() else {
            panic!()
        };
        next.observe(&policy(), n, Report::Blocked(why)).unwrap();
        assert!(select(&next, q).is_none());
    }
}

#[test]
fn no_new_work_on_a_hold_or_without_ownership_and_evidence() {
    let s = code("Codex reported a blocker");
    let q = "integration conflict";
    for change in [
        |s: &mut Snapshot| {
            s.paused.insert(1);
        },
        |s: &mut Snapshot| {
            s.attention.insert(2);
        },
        |s: &mut Snapshot| {
            s.recovering.insert(2);
        },
        |s: &mut Snapshot| {
            s.runs.get_mut(&2).unwrap().quarantine = Some("unknown".into());
        },
        |s: &mut Snapshot| {
            s.get(1).unwrap().revision += 1;
        },
        |s: &mut Snapshot| {
            s.get(1).unwrap().head = "c".repeat(40);
        },
        |s: &mut Snapshot| {
            s.get(1).unwrap().pr = Some("9".into());
        },
        |s: &mut Snapshot| {
            s.get(1).unwrap().tasks.get_mut("a").unwrap().retries = 2;
        },
        |s: &mut Snapshot| {
            s.get(1).unwrap().tasks.get_mut("deliver").unwrap().status =
                Status::Blocked(decisions::CHOICE.into());
        },
        |s: &mut Snapshot| {
            s.pending.insert("write".into(), Effect::Observe { run: 2 });
        },
        |s: &mut Snapshot| {
            s.get(1).unwrap().tasks.get_mut("a").unwrap().spec.contract = None;
        },
        |s: &mut Snapshot| {
            s.capacity = Some((0, Default::default()));
        },
    ] {
        let mut changed = s.clone();
        change(&mut changed);
        assert!(choose(
            &changed,
            &policy(),
            7,
            |_, _| Some(q.into()),
            |_, _, _| panic!("unsafe remote probe")
        )
        .is_none());
    }
    for reason in [
        "Provider safety flag",
        decisions::CHOICE,
        "retry budget exhausted",
        "Worker exhausted continuation budget",
    ] {
        assert!(select(&code(reason), q).is_none());
    }
    for q in [
        "",
        "INTENT_CONFLICT: integration conflict",
        "Provider safety flag",
        "integration conflict, ambiguous write",
        "unrelated",
    ] {
        assert!(select(&s, q).is_none());
    }
    assert!(select(
        &code(decisions::MISSING),
        "PREREQUISITE: new product permission"
    )
    .is_none());
    assert!(select(&plan(), "INTENT_CONFLICT: product choice").is_none());
    assert!(choose(&s, &policy(), 7, |_, _| None, |_, _, _| panic!()).is_none());
    assert!(choose(&s, &policy(), 7, |_, _| Some(q.into()), |_, _, _| None).is_none());
    let mut held = plan();
    held.paused.insert(1);
    assert!(choose(&held, &policy(), 7, |_, _| panic!(), |_, _, _| panic!()).is_none());
}

#[test]
fn a_durable_planner_stop_is_guided_through_the_normal_mailbox() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = Store::open(&dir.path().join("project.db"), policy()).unwrap();
    db.service_init("test").unwrap();
    let at = now().unwrap();
    let mut request = Envelope { at, ..agree(1) };
    if let Command::Agree { head, .. } = &mut request.command {
        *head = "a".repeat(40);
    }
    db.apply(&request).unwrap();
    let (key, _) = db.service_claim().unwrap().unwrap();
    let binding = Binding::new(1, "plan".into(), "turn".into()).unwrap();
    db.bind(&key, &serde_json::to_string(&binding).unwrap())
        .unwrap();
    let report = |n, report| Envelope {
        at,
        actor: Actor::Provider,
        id: format!("report-{n}"),
        command: Command::Observe { run: 1, report },
        ..agree(1)
    };
    db.apply(&report(1, binding.started(policy().planner.model)))
        .unwrap();
    db.record_question(1, "No existing second provider")
        .unwrap();
    db.apply(&report(
        2,
        Report::Blocked("Planner requires intervention".into()),
    ))
    .unwrap();
    let s = db.snapshot().unwrap();
    let read = |path: &str, _: Instant| {
        if path.contains("/protection") {
            return github::fixture_protection(path);
        }
        if path.contains("/matching-refs/") {
            return Some(json!([]));
        }
        if path.ends_with("/heads/integration") {
            return Some(
                json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":"b".repeat(40)}}),
            );
        }
        path.contains("/compare/")
            .then(|| json!({"status":"ahead","merge_base_commit":{"sha":"a".repeat(40)}}))
    };
    let mut mismatch = s.clone();
    mismatch.runs.get_mut(&1).unwrap().session = None;
    assert!(live(&mismatch, &policy(), &db, at, |_, _| panic!()).is_none());
    let guide = live(&s, &policy(), &db, at, read).unwrap();
    db.enqueue(&guide).unwrap();
    db.enqueue(&guide).unwrap();
    assert_eq!(db.ingress_count().unwrap(), 1);
    assert!(db.consume().unwrap());
    let next = db.snapshot().unwrap();
    assert_eq!(next.runs[&2].parent, Some(1));
    assert_eq!(next.issues[&1].intent, s.issues[&1].intent);
    assert!(live(&next, &policy(), &db, at, |_, _| panic!()).is_none());
    db.verify_replay().unwrap();
}

#[test]
fn unsettled_work_blocks_recovery_only_for_the_affected_issue() {
    let mut s = code("Codex reported a blocker");
    for pending in [
        Effect::Check {
            run: 2,
            parent: "a".into(),
        },
        Effect::Publish {
            run: 2,
            parent: "a".into(),
            candidate: "b".into(),
        },
        Effect::Cancel { run: 2 },
        Effect::Pr {
            issue: 1,
            head: "a".into(),
        },
        Effect::Gate {
            issue: 1,
            head: "a".into(),
        },
        Effect::Merge {
            issue: 1,
            head: "a".into(),
            base: "b".into(),
            pr: "1".into(),
        },
        Effect::Launch {
            run: 3,
            issue: 1,
            head: "a".into(),
            spec: Box::new(crate::factory::fixtures::spec()),
            runner: "local".into(),
            resume: None,
        },
    ] {
        s.pending.insert("effect".into(), pending);
        assert!(!settled(&s, 1));
        assert!(settled(&s, 99));
    }
}

#[test]
fn one_independent_plan_can_correct_a_resumed_threads_assumption() {
    let s = plan();
    let q = "Missing second provider. Is a new integration required?";
    let mut next = decide(&s, &select(&s, q).unwrap(), &policy())
        .unwrap()
        .state;
    next.observe(
        &policy(),
        2,
        Binding::new(2, "thread".into(), "resumed".into())
            .unwrap()
            .started(policy().planner.model),
    )
    .unwrap();
    next.observe(
        &policy(),
        2,
        Report::Blocked("Planner requires intervention".into()),
    )
    .unwrap();
    // A resumed conversation is not an independent assessment.
    let retry = select(&next, q).unwrap();
    let mut fresh = decide(&next, &retry, &policy()).unwrap().state;
    let mut prompt = json!({"task":{"kind":"Planning"}});
    attach(&fresh, 3, &mut prompt);
    let prior = Binding::new(2, "thread".into(), "resumed".into()).unwrap();
    assert_eq!(worker_thread(&mut prompt, Some(&prior), false, false), None);
    fresh
        .observe(
            &policy(),
            3,
            Binding::new(3, "thread".into(), "last".into())
                .unwrap()
                .started(policy().planner.model),
        )
        .unwrap();
    fresh
        .observe(
            &policy(),
            3,
            Report::Blocked("Planner requires intervention".into()),
        )
        .unwrap();
    assert!(
        select(&fresh, q).is_none(),
        "even a buggy provider cannot loop"
    );
    let mut stale = next.clone();
    stale.runs.get_mut(&1).unwrap().session = None;
    assert!(select(&stale, q).is_none());
    next.paused.insert(1);
    assert!(select(&next, q).is_none());
}

#[test]
fn exhausted_evidence_submission_gets_one_worker_assessment_only_after_host_confirmation() {
    let mut s = code("rebuild candidate with the current issue head as its first parent");
    let reason = "rebuild candidate with the current issue head as its first parent";
    s.feedback.insert(2, reason.into());
    s.runs.get_mut(&2).unwrap().phase = RunPhase::Stopped("Submitted".into());
    s.get(1).unwrap().tasks.get_mut("a").unwrap().repairs = policy().repair_limit;
    let spec = &s.issues[&1].tasks["a"].spec;
    s.proofs.insert(
        2,
        TaskProof {
            head: "a".repeat(40),
            tree: Some("b".repeat(40)),
            observations: spec
                .criteria
                .iter()
                .map(|c| (c.clone(), "checked against actual behavior".into()))
                .collect(),
        },
    );
    let attempt = |s: &Snapshot, pass: bool| {
        reassess(s, &policy(), s.now, |view, n, head| {
            assert_eq!(head, "a".repeat(40));
            assert_eq!(n, 2);
            assert!(view.checked_proof(n).is_some());
            pass.then(|| "c".repeat(40))
        })
    };
    assert!(attempt(&s, false).is_none());
    let request = attempt(&s, true).unwrap();
    let next = decide(&s, &request, &policy()).unwrap().state;
    assert_eq!(next.runs[&3].parent, Some(2));
    assert_eq!(next.issues[&1].head, s.issues[&1].head);
    assert_eq!(next.proofs[&2], s.proofs[&2]);
    assert!(next.feedback[&2].starts_with(REASSESS));
    assert!(decide(&next, &request, &policy()).is_err());
    assert!(attempt(&next, true).is_none());
    for change in [
        |v: &mut Snapshot| {
            v.paused.insert(1);
        },
        |v: &mut Snapshot| {
            v.proofs.remove(&2);
        },
        |v: &mut Snapshot| {
            v.feedback.insert(2, "different failure".into());
        },
        |v: &mut Snapshot| v.runs.get_mut(&2).unwrap().session = None,
        |v: &mut Snapshot| v.runs.get_mut(&2).unwrap().quarantine = Some("uncertain".into()),
        |v: &mut Snapshot| {
            v.attention.insert(2);
        },
        |v: &mut Snapshot| {
            v.recovering.insert(2);
        },
        |v: &mut Snapshot| v.get(1).unwrap().pr = Some("9".into()),
        |v: &mut Snapshot| v.get(1).unwrap().tasks.get_mut("a").unwrap().repairs = 0,
        |v: &mut Snapshot| v.get(1).unwrap().head = "f".repeat(40),
        |v: &mut Snapshot| v.runs.get_mut(&2).unwrap().phase = RunPhase::Stopped("blocked".into()),
        |v: &mut Snapshot| {
            v.runs.insert(0, v.runs[&2].clone());
            v.feedback.insert(0, REASSESS.into());
        },
    ] {
        let mut v = s.clone();
        change(&mut v);
        assert!(attempt(&v, true).is_none());
    }
}

#[test]
fn fresh_planner_retains_scope_limits_across_a_reset_and_automatic_retry() {
    let mut s = plan();
    for (n, note) in [
        (1, "Only examine the two agreed sources."),
        (2, "Proposal only. No implementation."),
        (3, "Reassess the blocker."),
    ] {
        let guide = Envelope {
            id: format!("guide-{n}"),
            expected: Some(s.version),
            command: Command::RecoverTask {
                issue: 1,
                key: "plan".into(),
                run: n,
                action: Recovery::Guide {
                    rationale: note.into(),
                    options: None,
                },
            },
            ..agree(1)
        };
        s = decide(&s, &guide, &policy()).unwrap().state;
        let binding = Binding::new(n + 1, "planner".into(), format!("turn-{n}")).unwrap();
        s.observe(&policy(), n + 1, binding.started(policy().planner.model))
            .unwrap();
        s.observe(
            &policy(),
            n + 1,
            Report::Blocked("Planner requires intervention".into()),
        )
        .unwrap();
    }
    let retry = select(&s, "Can the existing implementation handle this?").unwrap();
    let next = decide(&s, &retry, &policy()).unwrap().state;
    let packet = |state: &Snapshot, run| {
        let mut packet = json!({"task":{"kind":"Planning"}});
        attach(state, run, &mut packet);
        packet
    };
    let expected = json!([
        {"run":1, "guidance":"Only examine the two agreed sources."},
        {"run":2, "guidance":"Proposal only. No implementation."},
        {"run":3, "guidance":"Reassess the blocker."}
    ]);
    assert_eq!(packet(&next, 5)["prior_planner_guidance"], expected);
    assert_eq!(
        packet(&next, 4)["prior_planner_guidance"],
        json!(&expected.as_array().unwrap()[..2])
    );
    assert_eq!(next.issues[&1].intent, s.issues[&1].intent);
    assert!(!next.feedback[&4].contains("multi-source imports"));
    for change in [
        |r: &mut Run| r.issue += 1,
        |r: &mut Run| r.key = "sibling".into(),
        |r: &mut Run| r.revision += 1,
        |r: &mut Run| r.parent = Some(3),
    ] {
        let mut other = next.clone();
        change(other.runs.get_mut(&3).unwrap());
        let prior = packet(&other, 5);
        assert!(prior["prior_planner_guidance"]
            .as_array()
            .is_none_or(|rows| rows.len() <= 1));
    }
    assert!(packet(&next, 99).get("prior_planner_guidance").is_none());
    let mut unbound = next.clone();
    unbound.runs.remove(&3);
    assert!(packet(&unbound, 5).get("prior_planner_guidance").is_none());
    let mut automated = next.clone();
    automated.feedback.insert(3, next.feedback[&4].clone());
    assert_eq!(
        packet(&automated, 5)["prior_planner_guidance"],
        json!(&expected.as_array().unwrap()[..2])
    );
    let mut ordinary = json!({"task":{"kind":"Code"}});
    attach(&next, 5, &mut ordinary);
    assert!(ordinary.get("prior_planner_guidance").is_none());
}

#[test]
fn cancelled_and_held_planners_survive_migration_and_automatic_recovery() {
    let agents =
        Agents::load(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml"))
            .unwrap();
    for control in [
        Command::Cancel(1),
        Command::Hold {
            issue: 1,
            reason: "owner hold".into(),
        },
    ] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("project.db");
        let mut db = Store::open(&path, policy()).unwrap();
        let mut agreed = agree(1);
        if let Command::Agree { head, .. } = &mut agreed.command {
            *head = "a".repeat(40);
        }
        db.apply(&agreed).unwrap();
        db.claim_runtime().unwrap().unwrap();
        let b = Binding::new(1, "planner".into(), "turn".into()).unwrap();
        for (id, report) in [
            ("started", b.started(policy().planner.model)),
            (
                "blocked",
                Report::Blocked("Planner requires intervention".into()),
            ),
        ] {
            db.apply(&Envelope {
                id: id.into(),
                actor: Actor::Provider,
                command: Command::Observe { run: 1, report },
                ..agree(1)
            })
            .unwrap();
        }
        let blocked = db.snapshot().unwrap();
        let mut retry = select(&blocked, "How can the worker resolve this?").unwrap();
        assert!(blocked.execution.is_none());
        let cancelled = matches!(control, Command::Cancel(_));
        let protected = db
            .apply(&Envelope {
                id: "owner-stop".into(),
                expected: Some(blocked.version),
                command: control,
                ..agree(1)
            })
            .unwrap()
            .state;
        assert_eq!(protected.issues[&1].phase == Phase::Cancelled, cancelled);
        assert_eq!(protected.paused.contains(&1), !cancelled);
        assert!(db.apply(&retry).is_err());
        drop(db);
        let mut db = Store::open_existing(&path, policy()).unwrap();
        for at in [10, 11] {
            let state = runtime::recover_current(&mut db, at, &agents)
                .unwrap()
                .state;
            assert!(state.execution.is_some());
            assert_eq!(state.issues, protected.issues);
            assert_eq!(state.paused, protected.paused);
            assert_eq!(state.runs, blocked.runs);
            assert!(state.pending.is_empty());
            assert!(state.stopped_recovery(1, "plan", 1).is_none());
            assert!(select(&state, "How can the worker resolve this?").is_none());
            retry.id = format!("reset-{at}");
            retry.expected = Some(state.version);
            retry.at = at;
            assert!(db.apply(&retry).is_err());
            assert_eq!(db.snapshot().unwrap(), state);
        }
        db.verify_replay().unwrap();
    }
}
