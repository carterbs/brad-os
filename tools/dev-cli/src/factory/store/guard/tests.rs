use super::*;
use crate::factory::fixtures::{agree, plan, policy};
use tempfile::tempdir;

fn provider(id: u32, command: Command) -> Envelope {
    Envelope {
        actor: Actor::Provider,
        source: "provider".into(),
        command,
        ..agree(id)
    }
}

#[test]
fn fail_closed_before_dispatch_across_connections_and_restart() {
    let dir = tempdir().unwrap();
    let path = dir.path().join("db");
    let mut a = Store::open(&path, policy()).unwrap();
    let mut b = Store::open_existing(&path, policy()).unwrap();
    a.apply(&agree(1)).unwrap();
    let mut state = a.snapshot().unwrap();
    state.runs.get_mut(&1).unwrap().revision += 1;
    a.conn
        .execute(
            "UPDATE project SET snapshot=?",
            [serde_json::to_string(&state).unwrap()],
        )
        .unwrap();
    assert!(a.claim_runtime().is_err());
    assert!(b.claim().is_err());
    assert!(b.apply(&agree(2)).is_err());
    drop((a, b));
    let mut db = Store::open_existing(&path, policy()).unwrap();
    assert!(db.needs_attention().unwrap());
    let incident = db.incident().unwrap().unwrap();
    assert_eq!(incident.reason, "stale generation");
    assert_eq!(incident.replay().unwrap_err(), incident.reason);
    assert!(incident.input.is_none());
    assert_eq!(incident.outbox.len(), 1);
    assert!(db.sent().unwrap().is_empty());
    assert!(db.claim().is_err());
    assert!(db.verify_replay().is_err());
    assert_eq!(
        db.events(0, 100)
            .unwrap()
            .iter()
            .filter(|e| e.summary.starts_with("Dot:"))
            .count(),
        1
    );
}

#[test]
fn candidate_failure_preserves_counterexample_but_never_commits_it() {
    let dir = tempdir().unwrap();
    let path = dir.path().join("db");
    let p = policy();
    let mut db = Store::open(&path, p.clone()).unwrap();
    let old = db.apply(&agree(1)).unwrap().state;
    let input = agree(2);
    let mut bad = decide(&old, &input, &p).unwrap();
    bad.state.runs.get_mut(&2).unwrap().slot = 0;
    let tx = db
        .conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    assert!(after(tx, &p, &old, &input, &bad).is_err());
    assert_eq!(db.snapshot().unwrap(), old);
    let record = db.incident().unwrap().unwrap();
    assert_eq!(record.replay().unwrap_err(), record.reason);
    let before = serde_json::from_str(record.snapshot.as_ref().unwrap()).unwrap();
    let next = record.proposed.unwrap().state;
    assert_eq!(next, bad.state);
    assert_eq!(
        checks::transition(
            &before,
            &next,
            &record.policy,
            record.input.as_ref().unwrap()
        )
        .unwrap_err(),
        record.reason
    );
    assert_eq!(record.claims, old.claims());
    assert_eq!(record.outbox.len(), 1);
    assert!(db.apply(&input).is_err());
}

#[test]
fn dynamic_limits_constrain_admission_only() {
    let p = policy();
    let a = decide(&Snapshot::default(), &agree(1), &p).unwrap().state;
    let b = decide(&a, &agree(2), &p).unwrap().state;
    let mut invalid = b.clone();
    invalid.capacity = Some((1, BTreeMap::new()));
    assert!(checks::transition(&a, &invalid, &p, &agree(2)).is_err());
    invalid.capacity = Some((2, BTreeMap::from([("local".to_owned(), 1)])));
    assert!(checks::transition(&a, &invalid, &p, &agree(2)).is_err());
    let reduced = Envelope {
        command: Command::Capacity {
            limit: 0,
            runners: BTreeMap::new(),
        },
        expected: Some(2),
        ..agree(3)
    };
    let c = decide(&b, &reduced, &p).unwrap().state;
    checks::transition(&b, &c, &p, &reduced).unwrap();
    let mut invalid = c.clone();
    invalid.pending.clear();
    assert!(checks::snapshot(&invalid, &p).is_err());
    let mut invalid = c.clone();
    for r in invalid.runs.values_mut() {
        r.phase = RunPhase::Draining;
        r.resources.insert("simulator".into());
    }
    assert_eq!(
        checks::snapshot(&invalid, &p).unwrap_err(),
        "exclusive resource overlap"
    );
}

#[test]
fn provider_rejections_do_not_quarantine_and_delivery_requires_current_evidence() {
    let dir = tempdir().unwrap();
    let p = Policy {
        release_count: 1,
        ..policy()
    };
    let mut db = Store::open(&dir.path().join("db"), p.clone()).unwrap();
    assert!(db
        .apply(&provider(
            0,
            Command::Observe {
                run: 1,
                report: Report::Submitted
            }
        ))
        .is_err());
    assert!(db.incident().unwrap().is_none());
    db.apply(&provider(
        1,
        Command::Release(ReleaseInput::Baseline("base".into())),
    ))
    .unwrap();
    db.apply(&agree(1)).unwrap();
    for (run, report) in [(1, Report::Plan(plan())), (2, Report::Submitted)] {
        db.claim().unwrap().unwrap();
        db.apply(&provider(1 + run as u32, Command::Observe { run, report }))
            .unwrap();
    }
    let gate = Receipt::Evidence {
        base: "base".into(),
        acceptance: plan().tasks[0].criteria.clone(),
        protected: true,
        checks: p.checks.clone(),
        verified_tasks: BTreeMap::from([("a".into(), 2)]),
    };
    for (n, result) in [
        Receipt::Verified {
            candidate: Some("tip".into()),
        },
        Receipt::Published("tip".into()),
        Receipt::PullRequest("pr".into()),
        gate,
        Receipt::Merged("sha".into()),
    ]
    .into_iter()
    .enumerate()
    {
        let (key, _) = db.claim().unwrap().unwrap();
        let old = db.snapshot().unwrap();
        let next = db
            .apply(&provider(4 + n as u32, Command::Receipt { key, result }))
            .unwrap()
            .state;
        if n >= 3 {
            assert!(checks::transition(&old, &next, &p, &provider(0, Command::Tick)).is_err());
        }
    }
    db.apply(&provider(
        9,
        Command::Release(ReleaseInput::Commit {
            parent: "base".into(),
            sha: "sha".into(),
            change: MainChange::Issue(1),
        }),
    ))
    .unwrap();
    for (n, status) in [
        ReleaseStatus::Verified {
            build: "build".into(),
            report: "pass".into(),
        },
        ReleaseStatus::Processing,
        ReleaseStatus::TesterAccess("receipt".into()),
    ]
    .into_iter()
    .enumerate()
    {
        let (_, Effect::Release(operation)) = db.claim().unwrap().unwrap() else {
            panic!("missing release")
        };
        let old = db.snapshot().unwrap();
        let next = db
            .apply(&provider(
                10 + n as u32,
                Command::Release(ReleaseInput::Receipt { operation, status }),
            ))
            .unwrap()
            .state;
        if n == 0 {
            let mut invalid = next.clone();
            invalid.ledger.active.as_mut().unwrap().qa = None;
            assert!(checks::snapshot(&invalid, &p).is_err());
        }
        if n == 2 {
            assert!(checks::transition(&old, &next, &p, &provider(0, Command::Tick)).is_err());
        }
    }
    db.verify_replay().unwrap();
    assert_eq!(
        db.snapshot().unwrap().ledger.boundary.as_deref(),
        Some("sha")
    );
}

#[test]
fn version_one_migration_retains_ambiguous_launch() {
    let dir = tempdir().unwrap();
    let path = dir.path().join("db");
    let mut db = Store::open(&path, policy()).unwrap();
    let state = db.apply(&agree(1)).unwrap().state;
    let launch = db.claim_runtime().unwrap().unwrap();
    db.conn
        .execute_batch("DROP TABLE incident; PRAGMA user_version=1;")
        .unwrap();
    drop(db);
    let mut db = Store::open_existing(&path, policy()).unwrap();
    assert!(db.incident().unwrap().is_none());
    assert_eq!(db.sent().unwrap(), vec![launch]);
    assert!(db.claim().unwrap().is_none());
    assert_eq!(state, db.snapshot().unwrap());
    db.verify_replay().unwrap();
}

#[test]
fn old_plan_drain_does_not_authorize_stale_dependencies() {
    let dir = tempdir().unwrap();
    let path = dir.path().join("db");
    let p = policy();
    let mut db = Store::open(&path, p.clone()).unwrap();
    db.apply(&agree(1)).unwrap();
    db.claim().unwrap().unwrap();
    let mut graph = plan();
    let mut child = graph.tasks[0].clone();
    child.key = "b".into();
    child.deps.insert("a".into());
    graph.tasks.push(child);
    let planned = db
        .apply(&provider(
            2,
            Command::Observe {
                run: 1,
                report: Report::Plan(graph),
            },
        ))
        .unwrap()
        .state;
    let mut bad = planned.clone();
    bad.runs.get_mut(&2).unwrap().deps.insert("b".into(), 1);
    assert_eq!(
        checks::snapshot(&bad, &p).unwrap_err(),
        "stale prerequisite"
    );
    let mut intent = crate::factory::fixtures::intent();
    intent.outcome = "New outcome".into();
    let amendment = Envelope {
        expected: Some(planned.version),
        command: Command::Amend {
            issue: 1,
            digest: hash(&intent),
            intent,
            decision: "decision-2".into(),
        },
        ..agree(3)
    };
    let amended = db.apply(&amendment).unwrap().state;
    assert_eq!(amended.runs[&2].phase, RunPhase::Draining);
    assert_eq!(amended.issues[&1].phase, Phase::Planning);
    db.apply(&provider(
        4,
        Command::Observe {
            run: 2,
            report: Report::Submitted,
        },
    ))
    .unwrap();
    db.verify_replay().unwrap();
    assert!(db.incident().unwrap().is_none());
}

#[test]
fn owner_retirement_is_exact_serialized_and_replayable() {
    for mode in ["bound", "fenced", "reported", "pending", "legacy"] {
        let dir = tempdir().unwrap();
        let path = dir.path().join("db");
        let mut db = Store::open(&path, policy()).unwrap();
        db.service_init("digest").unwrap();
        db.apply(&agree(1)).unwrap();
        db.service_claim().unwrap().unwrap();
        db.apply(&provider(
            1,
            Command::Observe {
                run: 1,
                report: Report::Plan(plan()),
            },
        ))
        .unwrap();
        let (operation, _) = if mode == "fenced" {
            db.guarded_claim(|| true)
        } else {
            db.service_claim()
        }
        .unwrap()
        .unwrap();
        for (n, report) in [(2, Report::Unknown), (3, Report::Escalate)] {
            db.apply(&provider(n, Command::Observe { run: 2, report }))
                .unwrap();
        }
        let s = db.snapshot().unwrap();
        let r = &s.runs[&2];
        let request = OwnerRetirement {
            issue: 1,
            key: r.key.clone(),
            run: 2,
            revision: r.revision,
            slot: r.slot,
            head: "main".into(),
            operation: operation.clone(),
            digest: s.issues[&1].digest.clone(),
            inactive_confirmation: "owner message".into(),
        };
        let input = Envelope {
            expected: Some(s.version),
            command: Command::RetireUnbound(request.clone()),
            ..agree(9)
        };
        for bad in [
            Envelope {
                actor: Actor::Provider,
                ..input.clone()
            },
            Envelope {
                expected: None,
                ..input.clone()
            },
            Envelope {
                expected: Some(0),
                ..input.clone()
            },
            Envelope {
                command: Command::RetireUnbound(OwnerRetirement {
                    inactive_confirmation: String::new(),
                    ..request.clone()
                }),
                ..input.clone()
            },
        ] {
            assert!(decide(&s, &bad, &policy()).is_err());
        }
        let mut held = s.clone();
        held.paused.insert(1);
        assert!(decide(&held, &input, &policy()).is_err());
        for bad in [
            OwnerRetirement {
                operation: "wrong".into(),
                ..request.clone()
            },
            OwnerRetirement {
                head: "wrong".into(),
                ..request.clone()
            },
            OwnerRetirement {
                slot: 9,
                ..request.clone()
            },
        ] {
            assert!(db
                .apply(&Envelope {
                    id: format!("bad-{bad:?}"),
                    command: Command::RetireUnbound(bad),
                    ..input.clone()
                })
                .is_err());
        }
        assert!(db.enqueue(&input).is_err());
        if mode == "reported" {
            db.save_report(2, "main", "result", false).unwrap();
        }
        if mode == "pending" {
            db.enqueue(&agree(6)).unwrap();
        }
        if mode == "bound" {
            db.bind(&operation, "late").unwrap();
        }
        if mode != "legacy" {
            assert!(db.apply(&input).is_err());
            assert_eq!(db.snapshot().unwrap(), s);
            continue;
        }
        let mut peer = Store::open_existing(&path, policy()).unwrap();
        let next = db.apply(&input).unwrap().state;
        assert_eq!(next.runs[&3].parent, None);
        assert_eq!(
            next.runs[&2].phase,
            RunPhase::Stopped("owner-abandoned".into())
        );
        assert_eq!(peer.apply(&input).unwrap().state, next);
        assert!(peer.bind(&operation, "late").is_err());
        assert!(peer.save_report(2, "main", "late", false).is_err());
        assert!(peer
            .apply(&Envelope {
                id: "duplicate".into(),
                expected: Some(next.version),
                ..input
            })
            .is_err());
        peer.apply(&provider(
            4,
            Command::Observe {
                run: 2,
                report: Report::Submitted,
            },
        ))
        .unwrap();
        assert_eq!(
            peer.snapshot().unwrap().issues[&1].tasks["a"].status,
            Status::Assigned(3)
        );
        peer.verify_replay().unwrap();
    }
}
