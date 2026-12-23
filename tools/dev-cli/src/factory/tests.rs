use super::{fixtures::*, *};
use proptest::prelude::*;

fn input(s: &Snapshot, command: Command) -> Envelope {
    Envelope {
        source: "executor".into(),
        id: s.version.to_string(),
        actor: Actor::Provider,
        expected: Some(s.version),
        at: s.now,
        schema: 1,
        command,
    }
}
fn step(s: &mut Snapshot, c: Command) {
    *s = decide(s, &input(s, c), &policy()).unwrap().state;
}
fn observe(s: &mut Snapshot, run: u64, report: Report) {
    step(s, Command::Observe { run, report });
}
fn setup(graph: Plan) -> Snapshot {
    let mut s = decide(&Snapshot::default(), &agree(1), &policy())
        .unwrap()
        .state;
    observe(&mut s, 1, Report::Plan(graph));
    s
}
fn receipt(s: &mut Snapshot, result: Receipt) {
    assert_eq!(s.pending.len(), 1);
    let key = s.pending.keys().next().unwrap().clone();
    step(s, Command::Receipt { key, result });
}
fn candidate(s: &mut Snapshot) {
    observe(s, 2, Report::Submitted);
    receipt(
        s,
        Receipt::Verified {
            candidate: Some("tip".into()),
        },
    );
    receipt(s, Receipt::Published("tip".into()));
}
fn evidence() -> Receipt {
    Receipt::Evidence {
        base: "base".into(),
        checks: policy().checks,
        acceptance: intent().criteria,
        protected: true,
        verified_tasks: BTreeMap::from([("a".into(), 2)]),
    }
}

#[test]
fn guarded_merge_cancellation_and_reconciliation() {
    let mut s = setup(plan());
    candidate(&mut s);
    receipt(&mut s, Receipt::PullRequest("pr1".into()));
    let gate = s.pending.keys().next().unwrap().clone();
    let mut bad = evidence();
    if let Receipt::Evidence { verified_tasks, .. } = &mut bad {
        verified_tasks.clear();
    }
    assert!(decide(
        &s,
        &input(
            &s,
            Command::Receipt {
                key: gate.clone(),
                result: bad
            }
        ),
        &policy()
    )
    .is_err());
    receipt(&mut s, evidence());
    receipt(&mut s, Receipt::BaseChanged);
    assert!(decide(
        &s,
        &input(
            &s,
            Command::Receipt {
                key: gate,
                result: evidence()
            }
        ),
        &policy()
    )
    .is_err());
    receipt(&mut s, evidence());
    receipt(&mut s, Receipt::Unknown);
    assert_eq!(s.issues[&1].phase, Phase::Merging);
    let mut cancel = input(&s, Command::Cancel(1));
    cancel.actor = Actor::Dot;
    s = decide(&s, &cancel, &policy()).unwrap().state;
    assert_eq!(s.issues[&1].phase, Phase::Cancelling);
    receipt(&mut s, Receipt::Merged("m1".into()));
    assert_eq!(s.issues[&1].phase, Phase::Merged("m1".into()));
    step(
        &mut s,
        Command::Release(ReleaseInput::Baseline("base".into())),
    );
    step(
        &mut s,
        Command::Release(ReleaseInput::Commit {
            parent: "base".into(),
            sha: "m1".into(),
            change: MainChange::Issue(1),
        }),
    );
}

#[test]
fn feedback_reopens_implementer_and_invalidates_review() {
    let mut graph = plan();
    graph.tasks.push(Spec {
        key: "b".into(),
        deps: BTreeSet::from(["a".into()]),
        kind: Kind::Review,
        review: Some("a".into()),
        ..spec()
    });
    let mut s = setup(graph);
    candidate(&mut s);
    assert_eq!(s.runs[&3].deps["a"], 2);
    observe(&mut s, 3, Report::Submitted);
    receipt(&mut s, Receipt::Failed("boundary".into()));
    let t = &s.issues[&1].tasks["a"];
    assert_eq!((t.retries, t.repairs, t.last), (0, 1, Some(4)));
    assert_eq!(s.feedback[&2], "boundary");
    assert_eq!(s.issues[&1].tasks["b"].status, Status::Waiting);
    observe(&mut s, 4, Report::Submitted);
    receipt(
        &mut s,
        Receipt::Verified {
            candidate: Some("new".into()),
        },
    );
    receipt(&mut s, Receipt::Published("new".into()));
    observe(&mut s, 5, Report::Submitted);
    receipt(&mut s, Receipt::Verified { candidate: None });
    assert_eq!(s.issues[&1].phase, Phase::Candidate);
    let feedback = || Command::Feedback {
        issue: 1,
        key: "a".into(),
        reason: "new finding".into(),
    };
    let stale = input(&s, feedback());
    // PR creation must be reconciled before repair.
    receipt(&mut s, Receipt::PullRequest("42".into()));
    assert!(decide(&s, &stale, &policy()).is_err());
    step(&mut s, feedback());
    observe(&mut s, 6, Report::Submitted);
    receipt(&mut s, Receipt::Failed("still broken".into()));
    assert!(matches!(s.issues[&1].tasks["a"].status, Status::Blocked(_)));
}

#[test]
fn real_git_compare_and_swap_rebuilds_loser() {
    let dir = tempfile::tempdir().unwrap();
    let git = |args: &[&str]| {
        let out = std::process::Command::new("git")
            .current_dir(dir.path())
            .env("GIT_AUTHOR_NAME", "test")
            .env("GIT_AUTHOR_EMAIL", "a@test")
            .env("GIT_COMMITTER_NAME", "test")
            .env("GIT_COMMITTER_EMAIL", "a@test")
            .args(args)
            .output()
            .unwrap();
        out.status
            .success()
            .then(|| String::from_utf8(out.stdout).unwrap().trim().to_owned())
    };
    git(&["init", "-q"]).unwrap();
    let tree = git(&["write-tree"]).unwrap();
    let base = git(&["commit-tree", &tree, "-m", "root"]).unwrap();
    let branch = "refs/heads/issue";
    git(&["update-ref", branch, &base]).unwrap();
    let commit =
        |parent: &str, msg: &str| git(&["commit-tree", &tree, "-p", parent, "-m", msg]).unwrap();
    let mut graph = plan();
    graph.tasks.push(Spec {
        key: "b".into(),
        ..spec()
    });
    let mut a = agree(1);
    if let Command::Agree { head, .. } = &mut a.command {
        *head = base.clone();
    }
    let mut s = decide(&Snapshot::default(), &a, &policy()).unwrap().state;
    observe(&mut s, 1, Report::Plan(graph));
    observe(&mut s, 2, Report::Submitted);
    observe(&mut s, 3, Report::Submitted);
    for key in s.pending.clone().into_keys() {
        let candidate = commit(&base, &key);
        step(
            &mut s,
            Command::Receipt {
                key,
                result: Receipt::Verified {
                    candidate: Some(candidate),
                },
            },
        );
    }
    for (key, e) in s.pending.clone() {
        let Effect::Publish {
            candidate, parent, ..
        } = e
        else {
            panic!()
        };
        let result = if git(&["update-ref", branch, &candidate, &parent]).is_some() {
            Receipt::Published(candidate)
        } else {
            Receipt::LostRace
        };
        step(&mut s, Command::Receipt { key, result });
    }
    let winner = git(&["rev-parse", branch]).unwrap();
    assert!(matches!(s.pending.values().next(),Some(Effect::Check{parent,..}) if parent==&winner));
    let combined = commit(&winner, "rebuilt");
    receipt(
        &mut s,
        Receipt::Verified {
            candidate: Some(combined.clone()),
        },
    );
    git(&["update-ref", branch, &combined, &winner]).unwrap();
    receipt(&mut s, Receipt::Published(combined.clone()));
    assert_eq!(s.issues[&1].head, combined);
    assert_eq!(s.issues[&1].phase, Phase::Candidate);
}

proptest! {
 #![proptest_config(ProptestConfig::with_cases(64))]
 #[test]
 fn replay_across_checkpoints(trace in prop::collection::vec((0..6u8,0..300u64),1..50)){
 let mut s=Snapshot::default();
 for n in 1..=6{s=decide(&s,&agree(n),&policy()).unwrap().state;}
 for (which,at) in trace{
 let run=s.runs.len() as u64;
 let cmd=match which{
 0=>Command::Tick,
 1=>Command::Observe{run,report:Report::Transient},
 2=>Command::Observe{run,report:Report::Unknown},
 3=>Command::Observe{run,report:Report::Plan(plan())},
 4=>Command::Observe{run:1,report:Report::Cancelled},
 _=>Command::Recover};
 let mut envelope=input(&s,cmd);envelope.at=at;
 let checkpoint=serde_json::from_slice(&serde_json::to_vec(&s).unwrap()).unwrap();
 let next=decide(&s,&envelope,&policy()).unwrap();
 prop_assert_eq!(&next,&decide(&checkpoint,&envelope,&policy()).unwrap());
 prop_assert!(next.state.now>=s.now);
 s=next.state;
 let claims=s.claims();
 prop_assert!(claims.len()<=5);
 prop_assert_eq!(claims.iter().map(|x|x.1).collect::<BTreeSet<_>>().len(),claims.len());
 }
 }
}

#[test]
fn new_agreement_fences_old_results_and_cannot_be_reused() {
    let mut s = setup(plan());
    let intent = Intent {
        artifact: None,
        outcome: "Different scope".into(),
        ..intent()
    };
    let mut cmd = input(
        &s,
        Command::Amend {
            issue: 1,
            digest: hash(&intent),
            intent,
            decision: "new".into(),
        },
    );
    assert!(decide(&s, &cmd, &policy()).is_err());
    cmd.actor = Actor::Dot;
    s = decide(&s, &cmd, &policy()).unwrap().state;
    assert_eq!(s.runs[&2].phase, RunPhase::Draining);
    observe(&mut s, 2, Report::Submitted);
    assert_eq!(s.issues[&1].phase, Phase::Planning);
    assert_eq!(s.runs[&3].model, Model::Sol);
    let mut replay = agree(2);
    if let Command::Agree { decision, .. } = &mut replay.command {
        *decision = "decision-1".into();
    }
    assert!(decide(&s, &replay, &policy()).is_err());
}

#[test]
fn capacity_reduction_preserves_existing_claims_and_wait_order() {
    let mut s = Snapshot::default();
    for n in 1..=6 {
        s = decide(&s, &agree(n), &policy()).unwrap().state;
    }
    let resize = |s: &mut Snapshot, n| {
        let mut cmd = input(
            s,
            Command::Capacity {
                limit: n,
                runners: BTreeMap::from([("local".into(), n)]),
            },
        );
        cmd.actor = Actor::Dot;
        *s = decide(s, &cmd, &policy()).unwrap().state;
    };
    resize(&mut s, 0);
    assert_eq!(s.claims().len(), 5);
    observe(&mut s, 1, Report::Transient);
    assert!(s.wait_reason(&policy(), 6, "plan").is_some());
    resize(&mut s, 5);
    assert_eq!(s.runs[&6].issue, 6);
}

#[test]
fn feedback_before_send_retracts_merge_transactionally() {
    let mut db = store::Store::open(std::path::Path::new(":memory:"), policy()).unwrap();
    let mut s = db.apply(&agree(1)).unwrap().state;
    for report in [Report::Plan(plan()), Report::Submitted] {
        let run = s.version;
        s = db
            .apply(&input(&s, Command::Observe { run, report }))
            .unwrap()
            .state;
    }
    for result in [
        Receipt::Verified {
            candidate: Some("tip".into()),
        },
        Receipt::Published("tip".into()),
        Receipt::PullRequest("42".into()),
        evidence(),
    ] {
        let key = s.pending.keys().next().unwrap().clone();
        s = db
            .apply(&input(&s, Command::Receipt { key, result }))
            .unwrap()
            .state;
    }
    assert_eq!(s.issues[&1].phase, Phase::Merging);
    let feedback = Command::Feedback {
        issue: 1,
        key: "a".into(),
        reason: "new finding".into(),
    };
    let updated = db.apply(&input(&s, feedback)).unwrap();
    assert_eq!(updated.state.issues[&1].phase, Phase::Active);
    assert!(matches!(
        db.claim().unwrap(),
        Some((_, Effect::Launch { run: 3, .. }))
    ));
    db.verify_replay().unwrap();
}

#[test]
fn gate_failure_repairs_existing_issue_and_closed_pr_waits_for_resolution() {
    let mut s = setup(plan());
    candidate(&mut s);
    receipt(&mut s, Receipt::PullRequest("7".into()));
    let mut repair = s.clone();
    receipt(&mut repair, Receipt::Failed("ci failed".into()));
    assert_eq!(repair.issues[&1].phase, Phase::Active);
    assert_eq!(repair.issues[&1].pr.as_deref(), Some("7"));
    assert_eq!(repair.feedback[&2], "ci failed");
    assert_eq!(repair.issues[&1].tasks["a"].status, Status::Assigned(3));
    receipt(&mut s, Receipt::PrClosed);
    assert!(matches!(s.issues[&1].phase, Phase::Blocked(_)));
    assert!(s.pending.is_empty());
    let mut resolve = input(
        &s,
        Command::Resolve {
            issue: 1,
            key: None,
            reason: "reopened".into(),
        },
    );
    resolve.actor = Actor::Dot;
    s = decide(&s, &resolve, &policy()).unwrap().state;
    assert!(matches!(
        s.pending.values().next(),
        Some(Effect::Gate { issue: 1, .. })
    ));
}

#[test]
fn attention_is_provider_only_durable_and_edge_triggered() {
    use crate::factory::store::Store;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("attention.db");
    let mut db = Store::open(&path, policy()).unwrap();
    let s = db.apply(&agree(1)).unwrap().state;
    assert!(serde_json::to_value(&s).unwrap().get("attention").is_none());
    let waiting = Command::Attention {
        run: 1,
        waiting: true,
    };
    assert!(decide(&s, &input(&s, waiting.clone()), &policy()).is_err());
    let s = db
        .apply(&input(
            &s,
            Command::Observe {
                run: 1,
                report: Report::Started {
                    session: "worker".into(),
                    model: Model::Sol,
                },
            },
        ))
        .unwrap()
        .state;
    for actor in [Actor::Dot, Actor::Worker] {
        let unauthorized = Envelope {
            actor,
            ..input(&s, waiting.clone())
        };
        assert_eq!(
            decide(&s, &unauthorized, &policy()).unwrap_err(),
            "unauthorized"
        );
    }
    let first = db.apply(&input(&s, waiting.clone())).unwrap();
    assert_eq!(first.events, ["Dot: run 1 awaiting input"]);
    assert_eq!(first.state.claims(), s.claims());
    drop(db);
    let mut db = Store::open_existing(&path, policy()).unwrap();
    let s = db.snapshot().unwrap();
    assert_eq!(s.attention, BTreeSet::from([1]));
    let again = db.apply(&input(&s, waiting)).unwrap();
    assert!(again.events.is_empty());
    let clear = Command::Attention {
        run: 1,
        waiting: false,
    };
    let cleared = db.apply(&input(&again.state, clear.clone())).unwrap();
    assert_eq!(cleared.events, ["Dot: run 1 attention cleared"]);
    assert!(cleared.state.attention.is_empty());
    assert_eq!(cleared.state.claims(), s.claims());
    assert!(db
        .apply(&input(&cleared.state, clear))
        .unwrap()
        .events
        .is_empty());
    db.verify_replay().unwrap();
}

#[test]
fn attention_clears_on_loss_of_running_status_without_releasing_live_claims() {
    let mut s = setup(plan());
    let started = Report::Started {
        session: "worker".into(),
        model: Model::Luna,
    };
    observe(&mut s, 2, started.clone());
    let waiting = Command::Attention {
        run: 2,
        waiting: true,
    };
    step(&mut s, waiting.clone());
    observe(&mut s, 2, started);
    assert_eq!(s.attention, BTreeSet::from([2]));
    for command in [
        Command::Recover,
        Command::Cancel(1),
        Command::Hold {
            issue: 1,
            reason: "pause".into(),
        },
        Command::Observe {
            run: 2,
            report: Report::Unknown,
        },
        Command::Observe {
            run: 2,
            report: Report::Started {
                session: "wrong".into(),
                model: Model::Luna,
            },
        },
        Command::Observe {
            run: 2,
            report: Report::Submitted,
        },
    ] {
        let mut env = input(&s, command);
        if matches!(env.command, Command::Hold { .. } | Command::Cancel(_)) {
            env.actor = Actor::Dot;
        }
        let transition = decide(&s, &env, &policy()).unwrap();
        let after = transition.state;
        assert!(transition
            .events
            .iter()
            .any(|e| e == "Dot: run 2 attention cleared"));
        assert!(after.attention.is_empty());
        if after.runs[&2].stopped.is_none() {
            assert_eq!(after.claims(), s.claims());
        }
        assert!(decide(&after, &input(&after, waiting.clone()), &policy()).is_err());
    }
}

#[test]
fn missing_prerequisite_waits_for_an_explicit_foreman_decision() {
    for reason in [service::decisions::MISSING, service::decisions::CHOICE] {
        let mut s = setup(plan());
        let key = s.runs[&2].key.clone();
        observe(&mut s, 2, Report::Blocked(reason.into()));
        assert!(!s.fits_recovery(&policy(), 1, &s.issues[&1].tasks[&key].spec));
        let mut request = input(
            &s,
            Command::Resolve {
                issue: 1,
                key: Some(key.clone()),
                reason: "Use the existing approved route".into(),
            },
        );
        request.actor = Actor::Dot;
        let next = decide(&s, &request, &policy()).unwrap().state;
        assert!(!service::decisions::pending(&next.issues[&1]));
        assert_eq!(next.feedback[&2], "Use the existing approved route");
    }
}

#[test]
fn unsupported_conflict_requests_a_scope_decision_without_launching_a_writer() {
    let mut s = setup(plan());
    candidate(&mut s);
    receipt(&mut s, Receipt::PullRequest("7".into()));
    let why = "Conflict scope review required: combined file has two owners";
    receipt(&mut s, Receipt::Failed(why.into()));
    assert_eq!(s.issues[&1].phase, Phase::Blocked(why.into()));
    assert!(s.pending.is_empty() && s.claims().is_empty());
    assert_eq!(s.issues[&1].pr.as_deref(), Some("7"));
}

#[test]
fn projected_conflict_requires_exact_held_gate_and_fresh_admission() {
    let mut s = setup(plan());
    s.strict_priority = true;
    candidate(&mut s);
    receipt(&mut s, Receipt::PullRequest("7".into()));
    receipt(&mut s,Receipt::Failed(format!("{}issue 1 against integration {}. issue changes extend beyond the implementation task's approved paths",service::decisions::SCOPE,"a".repeat(40))));
    s.issues.get_mut(&1).unwrap().head = "b".repeat(40);
    let a = ProjectConflict {
        issue: 1,
        key: "a".into(),
        run: 2,
        revision: s.issues[&1].revision,
        pr: "7".into(),
        head: "b".repeat(40),
        base: "c".repeat(40),
        snapshot: "d".repeat(40),
    };
    let mut req = input(&s, Command::ProjectConflict(a.clone()));
    assert!(decide(&s, &req, &policy()).is_err());
    req.actor = Actor::Dot;
    for bad in [
        ProjectConflict {
            run: 1,
            ..a.clone()
        },
        ProjectConflict {
            pr: "9".into(),
            ..a.clone()
        },
        ProjectConflict {
            snapshot: a.base.clone(),
            ..a.clone()
        },
    ] {
        assert!(decide(
            &s,
            &Envelope {
                command: Command::ProjectConflict(bad),
                ..req.clone()
            },
            &policy()
        )
        .is_err());
    }
    for n in 0..5 {
        let mut bad = s.clone();
        match n {
            0 => {
                bad.paused.insert(1);
            }
            1 => bad.capacity = Some((0, BTreeMap::new())),
            2 => bad.issues.get_mut(&1).unwrap().phase = Phase::Blocked("other".into()),
            3 => {
                bad.issues
                    .get_mut(&1)
                    .unwrap()
                    .tasks
                    .get_mut("a")
                    .unwrap()
                    .repairs = policy().repair_limit
            }
            _ => bad.runs.get_mut(&2).unwrap().quarantine = Some("unsafe".into()),
        }
        assert!(decide(&bad, &req, &policy()).is_err());
    }
    let next = decide(&s, &req, &policy()).unwrap().state;
    assert_eq!(next.issues[&1].tasks["a"].status, Status::Assigned(3));
    assert_eq!(next.issues[&1].tasks["a"].repairs, 1);
    assert_eq!(next.issues[&1].pr, s.issues[&1].pr);
    assert_eq!(next.runs[&3].parent, Some(2));
    assert!(service::conflict::target(&next, &next.runs[&3])
        .unwrap()
        .verification_method
        .unwrap()
        .contains(&a.snapshot));
    assert!(decide(&next, &req, &policy()).is_err());
}
