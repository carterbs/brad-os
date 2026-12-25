use super::*;
use crate::factory::{
    Actor, Command, Destination, Envelope, ExternalInput, Kind, OutputKind, Report, Spec, Status,
    TaskContract,
};

fn edge(issue: u64) -> ExternalInput {
    ExternalInput {
        issue,
        revision: 1,
        task: "integration".into(),
        output: OutputKind::Integration,
    }
}

fn observe(db: &mut Store, run: u64, report: Report, at: u64) -> Snapshot {
    db.apply(&Envelope {
        actor: Actor::Provider,
        source: "fixture".into(),
        id: format!("stop-{run}"),
        command: Command::Observe { run, report },
        at,
        ..fixtures::agree(1)
    })
    .unwrap()
    .state
}

fn plan(db: &mut Store, id: u32, inputs: &[ExternalInput], at: u64) -> Snapshot {
    let mut request = fixtures::agree(id);
    request.at = at;
    let state = db.apply(&request).unwrap().state;
    let run = state.issues[&u64::from(id)].tasks["plan"].last.unwrap();
    let mut graph = fixtures::plan();
    graph.tasks[0].contract = Some(TaskContract {
        inputs: inputs.iter().cloned().collect(),
        output: OutputKind::Change,
        delivery: Destination::Integration,
    });
    graph.tasks.push(Spec {
        key: "integration".into(),
        kind: Kind::Integration,
        deps: BTreeSet::from(["a".into()]),
        paths: BTreeSet::new(),
        criteria: BTreeSet::new(),
        contract: Some(TaskContract {
            inputs: BTreeSet::new(),
            output: OutputKind::Integration,
            delivery: Destination::Integration,
        }),
        ..fixtures::spec()
    });
    observe(db, run, Report::Plan(graph), at)
}

fn held(a: &Automatic) -> (Store, Policy, Snapshot) {
    let mut p = fixtures::policy();
    p.idle = 300;
    p.release_count = 10;
    fs::write(&a.policy, serde_json::to_vec(&p).unwrap()).unwrap();
    let mut db = Store::open(&a.database, p.clone()).unwrap();
    let producer = plan(&mut db, 1, &[], 10);
    let run = producer.issues[&1].tasks["a"].last.unwrap();
    plan(&mut db, 2, &[edge(1)], 20);
    plan(&mut db, 3, &[edge(2)], 30);
    let s = observe(&mut db, run, Report::Blocked("owner decision".into()), 40);
    assert!(s.claims().is_empty());
    assert!(!s.ledger.quiet(1000, p.idle));
    assert!(s.issues[&3]
        .tasks
        .values()
        .all(|t| t.status == Status::Waiting));
    db.verify_replay().unwrap();
    (db, p, s)
}

#[test]
fn blocked_chain_without_scheduler_ticks_and_activity_restart() {
    let (_dir, c, remote) = repository();
    let a = c.automatic.as_ref().unwrap();
    let (mut db, p, s) = held(a);
    assert!(!Observation::new(&s, &p, 339).quiet);
    assert!(Observation::new(&s, &p, 340).quiet);
    git(
        &c.root,
        &[
            "config",
            &format!("url.{remote}.insteadOf"),
            "https://github.com/org/project.git",
        ],
    );
    advance(&c, &remote);
    let result = run(&c, true).unwrap();
    assert_eq!(result["idle"], true);
    assert_eq!(result["issues"], 0);
    assert!(git(&c.root, &["ls-remote", "--tags", &remote]).is_empty());
    assert_eq!(db.snapshot().unwrap(), s);

    let active = plan(&mut db, 4, &[], 350);
    assert!(!a.observe().unwrap().quiet);
    let run = active.issues[&4].tasks["a"].last.unwrap();
    let stopped = observe(&mut db, run, Report::Blocked("hold".into()), 360);
    assert!(!Observation::new(&stopped, &p, 659).quiet);
    assert!(Observation::new(&stopped, &p, 660).quiet);
    db.verify_replay().unwrap();
}

#[test]
fn quarantined_attempt_needs_both_termination_and_cancellation_after_restart() {
    for cancel_first in [false, true] {
        let (_dir, c, _) = repository();
        let a = c.automatic.as_ref().unwrap();
        let (mut db, p, _) = held(a);
        let mut request = fixtures::agree(4);
        request.at = 50;
        let state = db.apply(&request).unwrap().state;
        let run = state.issues[&4].tasks["plan"].last.unwrap();
        let mismatch = Report::Started {
            session: "worker".into(),
            model: crate::factory::Model::Luna,
        };
        let draining = observe(&mut db, run, mismatch, 60);
        assert!(draining.runs[&run].quarantine.is_some());
        assert!(!draining.claims().is_empty());
        drop(db);

        let cancel = (Actor::Dot, Command::Cancel(4));
        let stop = (
            Actor::Provider,
            Command::Observe {
                run,
                report: Report::Cancelled,
            },
        );
        let steps = if cancel_first {
            [cancel, stop]
        } else {
            [stop, cancel]
        };
        for (at, (actor, command)) in [70, 80].into_iter().zip(steps) {
            let mut db = Store::open(&a.database, p.clone()).unwrap();
            db.verify_replay().unwrap();
            assert!(!a.observe().unwrap().quiet);
            let s = db
                .apply(&Envelope {
                    actor,
                    command,
                    at,
                    id: format!("settle-{at}"),
                    expected: Some(db.snapshot().unwrap().version),
                    ..fixtures::agree(4)
                })
                .unwrap()
                .state;
            if at == 70 {
                assert_eq!(s.claims().is_empty(), !cancel_first);
                assert!(!s.release_idle());
            }
        }

        let db = Store::open(&a.database, p.clone()).unwrap();
        db.verify_replay().unwrap();
        let s = Store::release_snapshot(&a.database, &p).unwrap();
        assert_eq!(s.issues[&4].phase, Phase::Cancelled);
        assert!(s.claims().is_empty() && s.runs[&run].quarantine.is_some());
        assert!(!Observation::new(&s, &p, 379).quiet);
        assert!(Observation::new(&s, &p, 380).quiet);
        assert!(a.observe().unwrap().quiet);

        // Cancellation alone cannot substitute for evidence of termination.
        let mut missing = s.clone();
        missing.runs.get_mut(&run).unwrap().stopped = None;
        assert!(!missing.release_idle());
        let mut unknown = s.clone();
        unknown.runs.get_mut(&run).unwrap().phase = crate::factory::RunPhase::Unknown;
        assert!(!unknown.release_idle());
        let mut orphan = s;
        orphan.issues.remove(&4);
        assert!(!orphan.release_idle());
    }
}

#[test]
fn uncertain_work_cannot_inherit_a_blocker() {
    use crate::factory::{Effect, RunPhase};
    let (_dir, c, _) = repository();
    let (_, p, base) = held(c.automatic.as_ref().unwrap());
    let mut paused = base.clone();
    paused.paused.insert(1);
    assert!(Observation::new(&paused, &p, 500).quiet);
    let busy = |s: &Snapshot| assert!(!Observation::new(s, &p, 500).quiet);
    for status in [
        Status::Ready { since: 10, seq: 1 },
        Status::Assigned(2),
        Status::Checking(2),
        Status::Integrating(2),
        Status::Backoff(900),
        Status::Waiting,
    ] {
        let mut s = base.clone();
        s.issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("a")
            .unwrap()
            .status = status;
        busy(&s);
    }
    for phase in [
        RunPhase::Launching,
        RunPhase::Running,
        RunPhase::Unknown,
        RunPhase::Escalated,
        RunPhase::Draining,
    ] {
        let mut s = base.clone();
        let run = s.runs.get_mut(&2).unwrap();
        run.stopped = None;
        run.phase = phase;
        busy(&s);
    }
    for mutate in [
        (|s: &mut Snapshot| {
            s.attention.insert(2);
        }) as fn(&mut Snapshot),
        |s| {
            s.recovering.insert(2);
        },
        |s| {
            s.runs.get_mut(&2).unwrap().quarantine = Some("unresolved".into());
        },
        |s| {
            s.pending
                .insert("unknown".into(), Effect::Observe { run: 2 });
        },
        |s| {
            s.issues.get_mut(&1).unwrap().phase = Phase::Merging;
        },
        |s| {
            s.issues.get_mut(&1).unwrap().phase = Phase::Cancelled;
        },
        |s| {
            s.issues.get_mut(&1).unwrap().phase = Phase::Verified;
        },
        |s| {
            s.issues.get_mut(&1).unwrap().revision += 1;
        },
        |s| {
            s.issues.remove(&1);
        },
        |s| {
            s.issues
                .get_mut(&2)
                .unwrap()
                .tasks
                .get_mut("a")
                .unwrap()
                .last = Some(2);
        },
        |s| {
            // A local blocker must not hide an unrelated runnable sibling.
            let i = s.issues.get_mut(&1).unwrap();
            i.tasks.get_mut("integration").unwrap().spec.deps.clear();
        },
    ] {
        let mut s = base.clone();
        mutate(&mut s);
        busy(&s);
    }
    for key in ["integration", "absent"] {
        let mut s = base.clone();
        let t = s.issues.get_mut(&1).unwrap().tasks.get_mut("a").unwrap();
        t.spec.deps.insert(key.into());
        busy(&s);
    }
    for input in [
        edge(3), // 3 already depends on 2
        edge(999),
        ExternalInput {
            task: "absent".into(),
            ..edge(1)
        },
        ExternalInput {
            output: OutputKind::Evidence,
            ..edge(1)
        },
    ] {
        let mut s = base.clone();
        let t = s.issues.get_mut(&2).unwrap().tasks.get_mut("a").unwrap();
        t.spec.contract.as_mut().unwrap().inputs.insert(input);
        busy(&s);
    }
}

#[test]
fn held_chain_still_requires_exact_green_ci_and_stable_activity() {
    let (_dir, c, remote) = repository();
    let (_, p, mut s) = held(c.automatic.as_ref().unwrap());
    let head = advance(&c, &remote);
    let mut merged = s.issues[&1].clone();
    merged.phase = Phase::Merged(head.clone());
    merged.pr = Some("42".into());
    let code = merged.tasks.get_mut("a").unwrap();
    code.status = Status::Satisfied(8);
    code.last = Some(8);
    let delivery = merged.tasks.get_mut("integration").unwrap();
    let mut run = s.runs[&2].clone();
    run.issue = 4;
    run.phase = crate::factory::RunPhase::Stopped("submitted".into());
    s.runs.insert(8, run.clone());
    run.key = "integration".into();
    let n = 9;
    delivery.status = Status::Satisfied(n);
    delivery.last = Some(n);
    s.runs.insert(n, run);
    s.issues.insert(4, merged);
    let t = s.issues.get_mut(&2).unwrap().tasks.get_mut("a").unwrap();
    t.spec.contract.as_mut().unwrap().inputs.insert(edge(4));
    assert!(s.delivered_input(2, &edge(4)).is_some());
    let mut bindable = s.clone();
    let t = bindable
        .issues
        .get_mut(&2)
        .unwrap()
        .tasks
        .get_mut("a")
        .unwrap();
    t.spec.contract.as_mut().unwrap().inputs.remove(&edge(1));
    assert!(bindable.ready_to_bind(2).is_some());
    assert!(!Observation::new(&bindable, &p, 350).quiet);
    let mut resumed = s.clone();
    resumed.now = 345;
    let fresh = || Ok(Observation::new(&s, &p, 350));
    let checks = |sha: &str, conclusion: &str| {
        json!({"total_count":1, "check_runs":[
            {"id":1,"name":"test","app":{"id":12},"head_sha":sha,"status":"completed","conclusion":conclusion}
        ]})
    };
    for page in [
        json!({"total_count":0,"check_runs":[]}),
        checks(&"b".repeat(40), "success"),
        checks(&head, "failure"),
    ] {
        let result = cycle(
            &c,
            &remote,
            true,
            fresh,
            |sha| checked(&c.checks, sha, &page),
            never,
        );
        assert!(result.is_err() || result.unwrap()["state"] == "waiting_for_ci");
    }
    let green = |sha: &str| checked(&c.checks, sha, &checks(&head, "success"));
    let result = cycle(&c, &remote, false, fresh, green, never).unwrap();
    assert_eq!(result["state"], "ready");
    assert_eq!(result["issues"], 1);
    let first = std::cell::Cell::new(true);
    let refreshed = || {
        if first.replace(false) {
            fresh()
        } else {
            Ok(Observation::new(&resumed, &p, 350))
        }
    };
    assert!(cycle(&c, &remote, true, refreshed, green, never)
        .unwrap_err()
        .contains("activity changed"));
    assert!(git(&c.root, &["ls-remote", "--tags", &remote]).is_empty());
    let progress: Progress =
        serde_json::from_slice(&fs::read(c.directory.join("automatic.json")).unwrap()).unwrap();
    assert!(progress.pending.is_none());
}
