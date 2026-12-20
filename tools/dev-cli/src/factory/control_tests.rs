//! Public transition tests. Nothing here constructs an intermediate snapshot.
use super::{fixtures::*, *};

fn input(s: &Snapshot, actor: Actor, command: Command) -> Envelope {
    Envelope {
        actor,
        source: format!("{actor:?}"),
        id: format!("input-{}", s.version),
        command,
        expected: Some(s.version),
        ..agree(1)
    }
}

fn apply(s: &Snapshot, actor: Actor, c: Command) -> Result<Snapshot, String> {
    decide(s, &input(s, actor, c), &policy()).map(|t| t.state)
}

fn dot(s: &Snapshot, c: Command) -> Snapshot {
    apply(s, Actor::Dot, c).unwrap()
}

fn report(s: &Snapshot, run: u64, report: Report) -> Snapshot {
    apply(s, Actor::Provider, Command::Observe { run, report }).unwrap()
}

fn planning() -> Snapshot {
    dot(&Snapshot::default(), agree(1).command)
}
fn active() -> Snapshot {
    report(&planning(), 1, Report::Plan(plan()))
}

fn resolve(key: Option<&str>) -> Command {
    Command::Resolve {
        issue: 1,
        key: key.map(String::from),
        reason: "dependency restored".into(),
    }
}

fn assert_assigned(s: &Snapshot, key: &str, run: u64) {
    assert_eq!(s.issues[&1].tasks[key].status, Status::Assigned(run));
    assert_eq!(s.claims().len(), 1);
    assert!(s
        .pending
        .values()
        .any(|e| matches!(e,Effect::Launch{run:id,..} if *id==run)));
}

#[test]
fn proposal_is_inert_and_can_be_promoted_once() {
    let proposal = |text: &str| Command::Propose {
        key: "p".into(),
        text: text.into(),
    };
    let mut s = Snapshot::default();
    for _ in 0..2 {
        s = apply(&s, Actor::Worker, proposal("filter")).unwrap();
        assert_eq!(s.proposals.len(), 1);
        assert!(s.issues.is_empty() && s.runs.is_empty() && s.pending.is_empty());
    }
    for text in ["", "different"] {
        assert!(apply(&s, Actor::Worker, proposal(text)).is_err());
    }
    let linked = |id, key: &str| {
        let mut c = agree(id).command;
        if let Command::Agree { proposal, .. } = &mut c {
            *proposal = Some(key.into());
        }
        c
    };
    assert!(apply(&s, Actor::Dot, linked(1, "unknown")).is_err());
    let s = dot(&s, linked(1, "p"));
    let s = dot(&s, linked(1, "p"));
    assert_eq!(s.links["p"], 1);
    assert_eq!(s.issues.len(), 1);
    assert_assigned(&s, "plan", 1);
    assert!(apply(&s, Actor::Dot, linked(2, "p")).is_err());
}

#[test]
fn rejects_changed_agreement_missing_fields_and_reused_decision() {
    for i in 0..7 {
        let mut c = agree(1).command;
        let Command::Agree {
            digest,
            decision,
            priority,
            head,
            intent,
            ..
        } = &mut c
        else {
            unreachable!()
        };
        match i {
            0 => digest.clear(),
            1 => decision.clear(),
            2 => *priority = 4,
            3 => head.clear(),
            4 => intent.constraints.push('!'),
            5 => {
                intent.outcome.clear();
                *digest = hash(intent);
            }
            _ => {
                intent.criteria.clear();
                *digest = hash(intent);
            }
        }
        assert!(
            apply(&Snapshot::default(), Actor::Dot, c).is_err(),
            "case {i}"
        );
    }
    let s = planning();
    let mut c = agree(1).command;
    if let Command::Agree { issue, .. } = &mut c {
        *issue = 2;
    }
    assert!(apply(&s, Actor::Dot, c).is_err());
    let mut c = agree(2).command;
    if let Command::Agree { issue, .. } = &mut c {
        *issue = 1;
    }
    assert!(apply(&s, Actor::Dot, c).is_err());
}

#[test]
fn authority_and_stale_version_guards_precede_mutation() {
    let s = active();
    for c in [
        Command::Cancel(1),
        resolve(None),
        Command::Revise {
            issue: 1,
            plan: plan(),
        },
        Command::Hold {
            issue: 1,
            reason: "scope".into(),
        },
    ] {
        for actor in [Actor::Worker, Actor::Provider] {
            assert!(apply(&s, actor, c.clone()).is_err());
        }
        for expected in [None, Some(0)] {
            let mut request = input(&s, Actor::Dot, c.clone());
            request.expected = expected;
            assert!(decide(&s, &request, &policy()).is_err());
        }
    }
    for actor in [Actor::Worker, Actor::Provider] {
        assert!(apply(&s, actor, agree(2).command).is_err());
    }
    for actor in [Actor::Worker, Actor::Dot] {
        assert!(apply(
            &s,
            actor,
            Command::Observe {
                run: 2,
                report: Report::Submitted
            }
        )
        .is_err());
    }
    for mutate in [
        |e: &mut Envelope| e.schema = 0,
        |e: &mut Envelope| e.id.clear(),
        |e: &mut Envelope| e.source.clear(),
    ] {
        let mut e = input(&s, Actor::Dot, Command::Cancel(1));
        mutate(&mut e);
        assert!(decide(&s, &e, &policy()).is_err());
    }
    assert_assigned(&s, "a", 2);
}

#[test]
fn hold_waits_for_confirmed_stop_and_discards_old_artifacts() {
    let s = active();
    assert!(apply(
        &s,
        Actor::Dot,
        Command::Hold {
            issue: 1,
            reason: "".into()
        }
    )
    .is_err());
    let held = dot(
        &s,
        Command::Hold {
            issue: 1,
            reason: "scope clarification".into(),
        },
    );
    assert!(held.paused.contains(&1));
    assert_eq!(held.runs[&2].phase, RunPhase::Draining);
    assert!(held
        .pending
        .values()
        .all(|e| matches!(e, Effect::Cancel { run: 2 })));
    let stopped = report(&held, 2, Report::Submitted);
    assert!(stopped.pending.is_empty() && stopped.claims().is_empty());
    assert_assigned(&dot(&stopped, resolve(None)), "a", 3);
    let resumed = dot(&held, resolve(None));
    assert_eq!(resumed.runs.len(), 2);
    assert_assigned(&report(&resumed, 2, Report::Cancelled), "a", 3);
}

#[test]
fn blocked_plans_and_tasks_need_resolution_before_retry() {
    let mut invalid = plan();
    invalid.tasks.push(spec());
    let s = report(&planning(), 1, Report::Plan(invalid));
    assert!(matches!(s.issues[&1].phase, Phase::Blocked(_)));
    assert!(s.pending.is_empty());
    let s = dot(&s, resolve(None));
    assert_assigned(&s, "plan", 2);
    let s = report(&s, 2, Report::Plan(plan()));
    assert!(apply(&s, Actor::Dot, resolve(Some("a"))).is_err());
    let s = report(&s, 3, Report::Blocked("dependency".into()));
    assert!(s.pending.is_empty());
    assert!(apply(&s, Actor::Dot, resolve(Some("other"))).is_err());
    assert_assigned(&dot(&s, resolve(Some("a"))), "a", 4);
}

fn revised() -> Command {
    let mut p = plan();
    p.tasks[0].objective.push_str(" with tests");
    Command::Revise { issue: 1, plan: p }
}

#[test]
fn identical_revision_is_inert_changed_revision_fences_old_generation() {
    let old = active();
    let same = dot(
        &old,
        Command::Revise {
            issue: 1,
            plan: plan(),
        },
    );
    assert_eq!(same.issues, old.issues);
    assert_eq!(same.pending, old.pending);
    let mut changed_intent = plan();
    changed_intent.digest.clear();
    assert!(apply(
        &same,
        Actor::Dot,
        Command::Revise {
            issue: 1,
            plan: changed_intent
        }
    )
    .is_err());
    let new = dot(&same, revised());
    assert_eq!(new.issues[&1].revision, 2);
    assert_eq!(new.runs[&2].phase, RunPhase::Draining);
    assert_eq!(new.runs.len(), 2);
    let fresh = report(&new, 2, Report::Submitted);
    assert_assigned(&fresh, "a", 3);
    assert_eq!(fresh.runs[&3].revision, 2);
    assert_eq!(fresh.runs[&3].parent, None);
    let late = report(&fresh, 2, Report::Transient);
    assert_eq!(late.issues, fresh.issues);
    assert_eq!(late.pending, fresh.pending);
}

#[test]
fn revision_retracts_unsatisfied_checks_but_requires_reconciliation_of_writes() {
    let s = report(&active(), 2, Report::Submitted);
    let key = s
        .pending
        .iter()
        .find(|(_, e)| matches!(e, Effect::Check { run: 2, .. }))
        .unwrap()
        .0
        .clone();
    let receipt = Command::Receipt {
        key,
        result: Receipt::Verified {
            candidate: Some("sha".into()),
        },
    };
    let revised_state = dot(&s, revised());
    assert!(apply(&revised_state, Actor::Provider, receipt.clone()).is_err());
    assert_assigned(&revised_state, "a", 3);
    let publishing = apply(&s, Actor::Provider, receipt).unwrap();
    assert!(apply(&publishing, Actor::Dot, revised()).is_err());
}

#[test]
fn cancellation_drains_unknown_owner_and_closes_permanently() {
    let s = dot(&planning(), Command::Cancel(1));
    let s = report(&s, 1, Report::Unknown);
    assert_eq!(s.issues[&1].phase, Phase::Cancelling);
    assert_eq!(s.claims().len(), 1);
    assert!(!s
        .pending
        .values()
        .any(|e| matches!(e, Effect::Launch { .. })));
    let s = report(&s, 1, Report::Plan(plan()));
    assert_eq!(s.issues[&1].phase, Phase::Cancelled);
    assert!(s.pending.is_empty() && s.claims().is_empty());
    assert!(s.issues[&1].graph.is_none());
    assert!(apply(&s, Actor::Dot, resolve(None)).is_err());
    assert!(apply(&s, Actor::Dot, revised()).is_err());
}

#[test]
fn issue_resolution_cannot_acknowledge_a_live_wait_or_task_blocker() {
    let s = report(
        &planning(),
        1,
        Report::Started {
            session: "session".into(),
            model: Model::Sol,
        },
    );
    let waiting = apply(
        &s,
        Actor::Provider,
        Command::Attention {
            run: 1,
            waiting: true,
        },
    )
    .unwrap();
    assert!(apply(&waiting, Actor::Dot, resolve(None)).is_err());
    let blocked = report(&waiting, 1, Report::Blocked("missing dependency".into()));
    assert!(apply(&blocked, Actor::Dot, resolve(None)).is_err());
    let resumed = dot(&blocked, resolve(Some("plan")));
    assert_assigned(&resumed, "plan", 2);
    assert_eq!(resumed.runs[&2].parent, Some(1));
    assert_eq!(resumed.feedback[&1], "dependency restored");
}

#[test]
fn resolving_a_task_preserves_an_independent_issue_hold() {
    let blocked = report(&active(), 2, Report::Blocked("missing dependency".into()));
    let held = dot(
        &blocked,
        Command::Hold {
            issue: 1,
            reason: "scope review".into(),
        },
    );
    let fixed = dot(&held, resolve(Some("a")));
    assert!(fixed.paused.contains(&1));
    assert!(fixed.pending.is_empty() && fixed.claims().is_empty());
    assert_eq!(fixed.issues[&1].tasks["a"].status, Status::Waiting);
    let resumed = dot(
        &fixed,
        Command::Resolve {
            issue: 1,
            key: None,
            reason: "scope unchanged".into(),
        },
    );
    assert_assigned(&resumed, "a", 3);
    assert_eq!(resumed.runs[&3].parent, Some(2));
    assert_eq!(resumed.feedback[&2], "dependency restored");
    assert!(apply(&resumed, Actor::Dot, resolve(None)).is_err());
}

#[test]
fn keyed_invalid_plan_resolution_reopens_planning_with_feedback() {
    let mut invalid = plan();
    invalid.tasks.clear();
    let blocked = report(&planning(), 1, Report::Plan(invalid));
    let resumed = dot(&blocked, resolve(Some("plan")));
    assert_eq!(resumed.issues[&1].phase, Phase::Planning);
    assert_assigned(&resumed, "plan", 2);
    assert_eq!(resumed.runs[&2].parent, Some(1));
    assert_eq!(resumed.feedback[&1], "dependency restored");
}

fn rejection(text: &str, decision: &str, proposal: Option<&str>) -> Command {
    Command::Reject {
        decision: decision.into(),
        proposal: proposal.map(str::to_owned),
        idea: text.into(),
        rationale: "Outside the agreed product scope".into(),
    }
}

fn agreement(text: &str, decision: &str, proposal: Option<&str>) -> Command {
    let intent = Intent::from_proposal(text).unwrap();
    Command::Agree {
        routing: Default::default(),
        issue: 1,
        digest: hash(&intent),
        intent,
        decision: decision.into(),
        priority: 1,
        head: "main".into(),
        proposal: proposal.map(str::to_owned),
    }
}

#[test]
fn rejection_is_private_durable_history_without_scheduling_or_release_effects() {
    let text = serde_json::to_string(&fixtures::intent()).unwrap();
    let proposal = Command::Propose {
        key: "pilot".into(),
        text: text.clone(),
    };
    let proposed = apply(&Snapshot::default(), Actor::Worker, proposal).unwrap();
    let before = proposed.clone();
    let mut envelope = input(
        &proposed,
        Actor::Dot,
        rejection(&text, "declined-1", Some("pilot")),
    );
    envelope.at = 951_782_400;
    let transition = decide(&proposed, &envelope, &policy()).unwrap();
    let rejected = transition.state;
    assert_eq!(rejected.version, before.version + 1);
    assert_eq!(rejected.issues, before.issues);
    assert_eq!(rejected.runs, before.runs);
    assert_eq!(rejected.claims(), before.claims());
    assert_eq!(rejected.pending, before.pending);
    assert_eq!(rejected.links, before.links);
    assert_eq!(rejected.ledger, before.ledger);
    assert_eq!(rejected.proposals, before.proposals);
    assert!(transition.events.is_empty());
    assert_eq!(rejected.rejections.len(), 1);
    assert_eq!(rejected.rejections["declined-1"].idea, text);
    assert_eq!(
        rejected.rejections["declined-1"].rationale,
        "Outside the agreed product scope"
    );
    assert_eq!(rejected.rejections["declined-1"].decided_on, "2000-02-29");
    assert_eq!(
        rejected.rejections["declined-1"].proposal.as_deref(),
        Some("pilot")
    );
    assert!(apply(
        &rejected,
        Actor::Dot,
        agreement(
            &rejected.rejections["declined-1"].idea,
            "fresh-ref",
            Some("pilot")
        )
    )
    .is_err());
    assert!(apply(
        &rejected,
        Actor::Dot,
        Command::Propose {
            key: "new-key".into(),
            text: text.clone(),
        }
    )
    .is_err());
}

#[test]
fn rejection_requires_current_dot_decision_and_exact_unlinked_proposal() {
    let text = serde_json::to_string(&fixtures::intent()).unwrap();
    let proposed = apply(
        &Snapshot::default(),
        Actor::Worker,
        Command::Propose {
            key: "pilot".into(),
            text: text.clone(),
        },
    )
    .unwrap();
    let command = rejection(&text, "declined-2", Some("pilot"));
    assert!(apply(&proposed, Actor::Worker, command.clone()).is_err());
    let mut stale = input(&proposed, Actor::Dot, command.clone());
    stale.expected = Some(0);
    assert!(decide(&proposed, &stale, &policy()).is_err());
    assert!(apply(
        &proposed,
        Actor::Dot,
        rejection("changed proposal text", "declined-2", Some("pilot"))
    )
    .is_err());
    let linked = apply(
        &proposed,
        Actor::Dot,
        agreement(&text, "approved", Some("pilot")),
    )
    .unwrap();
    assert!(apply(&linked, Actor::Dot, command).is_err());
    assert!(apply(
        &linked,
        Actor::Dot,
        rejection(&text, "approved", Some("pilot"))
    )
    .is_err());
    for seconds in [u64::MAX, 0] {
        let result = utc_date(seconds);
        if seconds == 0 {
            assert_eq!(result.unwrap(), "1970-01-01");
        } else {
            assert!(result.is_err());
        }
    }
}

#[test]
fn approval_and_rejection_races_have_one_terminal_winner() {
    let text = serde_json::to_string(&fixtures::intent()).unwrap();
    let proposed = apply(
        &Snapshot::default(),
        Actor::Worker,
        Command::Propose {
            key: "pilot".into(),
            text: text.clone(),
        },
    )
    .unwrap();
    let accept = agreement(&text, "approved-race", Some("pilot"));
    let reject = rejection(&text, "declined-race", Some("pilot"));

    let rejected_first = apply(&proposed, Actor::Dot, reject.clone()).unwrap();
    assert!(decide(
        &rejected_first,
        &input(&proposed, Actor::Dot, accept.clone()),
        &policy()
    )
    .is_err());
    assert!(apply(&rejected_first, Actor::Dot, accept.clone()).is_err());
    assert!(rejected_first.issues.is_empty() && rejected_first.runs.is_empty());

    let approved_first = apply(&proposed, Actor::Dot, accept).unwrap();
    assert!(decide(
        &approved_first,
        &input(&proposed, Actor::Dot, reject.clone()),
        &policy()
    )
    .is_err());
    assert!(apply(&approved_first, Actor::Dot, reject).is_err());
    assert_eq!(approved_first.issues.len(), 1);
    assert!(approved_first.rejections.is_empty());
}

#[test]
fn scoped_revision_replaces_the_graph_and_fences_old_results() {
    let mut graph = plan();
    let mut dependent = spec();
    dependent.key = "after".into();
    dependent.deps.insert("a".into());
    graph.tasks.push(dependent);
    let s = report(&planning(), 1, Report::Plan(graph));
    let b = codex::Binding::new(2, "task".into(), "first".into()).unwrap();
    let s = report(&s, 2, b.started(Model::Luna));
    let s = report(&s, 2, Report::Blocked("scope".into()));
    assert_eq!(s.issues[&1].tasks["after"].status, Status::Waiting);
    let mut revised = intent();
    revised.constraints = "Synthetic fixtures only".into();
    let s = dot(
        &s,
        Command::Propose {
            key: "new".into(),
            text: serde_json::to_string(&revised).unwrap(),
        },
    );
    let action = Command::RecoverTask {
        issue: 1,
        key: "a".into(),
        run: 2,
        action: Recovery::Revise {
            current_digest: hash(&intent()),
            proposal: "new".into(),
            digest: hash(&revised),
            owner_decision: "fresh".into(),
        },
    };
    let next = dot(&s, action.clone());
    assert_eq!(next.issues[&1].tasks.len(), 1);
    assert_eq!(next.issues[&1].revision, s.issues[&1].revision + 1);
    assert!(next.issues[&1].graph.is_none());
    assert_eq!(next.issues[&1].head, s.issues[&1].head);
    assert_eq!(next.runs[&2], s.runs[&2]);
    assert_assigned(&next, "plan", 3);
    assert!(apply(&next, Actor::Dot, action).is_err());
    let late = report(&next, 2, Report::Submitted);
    assert_assigned(&late, "plan", 3);
    assert_eq!(late.issues[&1], next.issues[&1]);
}

#[test]
fn foreman_routes_seed_and_stopped_task_without_replacing_graph_or_claims() {
    let mut seed = agree(1);
    let Command::Agree { routing, .. } = &mut seed.command else {
        unreachable!()
    };
    let route = |model| Route {
        model,
        effort: None,
    };
    routing.by_kind.insert(Kind::Code, route(Model::Sol));
    routing.by_task.insert("a".into(), route(Model::Astra));
    let planned = decide(&Snapshot::default(), &seed, &policy())
        .unwrap()
        .state;
    let running = report(&planned, 1, Report::Plan(plan()));
    assert_eq!(running.runs[&2].model, Model::Astra);
    let change = Command::SetTaskModel {
        issue: 1,
        key: "a".into(),
        route: route(Model::Sol),
    };
    assert!(apply(&running, Actor::Dot, change.clone()).is_err());
    let stopped = report(&running, 2, Report::Blocked("review".into()));
    for actor in [Actor::Worker, Actor::Provider, Actor::Reconciler] {
        assert!(apply(&stopped, actor, change.clone()).is_err());
    }
    let mut bad = input(&stopped, Actor::Dot, change.clone());
    for version in [None, Some(0)] {
        bad.expected = version;
        assert!(decide(&stopped, &bad, &policy()).is_err());
    }
    let mut unsupported = policy();
    unsupported
        .runners
        .get_mut("local")
        .unwrap()
        .models
        .remove(&Model::Sol);
    assert!(decide(
        &stopped,
        &input(&stopped, Actor::Dot, change.clone()),
        &unsupported
    )
    .is_err());
    let updated = dot(&stopped, change);
    assert_eq!(updated.runs, stopped.runs);
    assert_eq!(updated.issues[&1].revision, stopped.issues[&1].revision);
    assert_ne!(updated.issues[&1].graph, stopped.issues[&1].graph);
    assert_eq!(
        updated.issues[&1].tasks["a"].status,
        stopped.issues[&1].tasks["a"].status
    );
    let resumed = dot(&updated, resolve(Some("a")));
    assert_eq!(resumed.runs[&3].model, Model::Sol);
    assert_eq!(resumed.runs[&3].parent, Some(2));
}

#[test]
fn bad_seeds_never_silently_fall_back() {
    let mut seed = agree(1);
    let Command::Agree { routing, .. } = &mut seed.command else {
        unreachable!()
    };
    routing.by_task.insert(
        "missing".into(),
        Route {
            model: Model::Astra,
            effort: None,
        },
    );
    let s = dot(&Snapshot::default(), seed.command.clone());
    let blocked = report(&s, 1, Report::Plan(plan()));
    assert!(
        matches!(&blocked.issues[&1].phase,Phase::Blocked(reason) if reason.contains("missing"))
    );
    assert!(blocked.claims().is_empty());
    let Command::Agree { routing, .. } = &mut seed.command else {
        unreachable!()
    };
    routing.by_kind.insert(
        Kind::Code,
        Route {
            model: Model::Sol,
            effort: Some("bogus".into()),
        },
    );
    assert!(decide(&Snapshot::default(), &seed, &policy()).is_err());
}
