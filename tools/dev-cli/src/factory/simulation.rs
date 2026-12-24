//! Script external outcomes, never the next assignment. Each step consumes
//! an actual journal effect with its real operation key and issue identity.
use super::{fixtures::*, *};

fn simulate(count: u32, durable: bool) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("simulation.db");
    let mut store = durable.then(|| store::Store::open(&path, policy()).unwrap());
    let mut state = Snapshot::default();
    let apply = |store: &mut Option<store::Store>, s: &mut Snapshot, e: Envelope| {
        let expected = decide(s, &e, &policy()).unwrap().state;
        if let Some(db) = store.as_mut() {
            assert_eq!(db.apply(&e).unwrap().state, expected);
        }
        *s = expected;
    };
    let activation = Envelope {
        source: "runtime".into(),
        id: "priority-recover/0/0".into(),
        actor: Actor::Provider,
        command: Command::Recover,
        ..agree(1)
    };
    apply(&mut store, &mut state, activation);
    assert!(state.strict_priority);
    // First worker loses its connection and the second needs a human.
    for id in 1..=count + 2 {
        apply(&mut store, &mut state, agree(id));
    }
    let mut receipts = BTreeSet::new();
    let mut retries = BTreeSet::new();
    let mut pushed = BTreeMap::new();
    let mut refreshed = BTreeSet::new();
    let mut repaired = BTreeSet::new();
    let mut queue = std::collections::VecDeque::new();
    let mut merged = BTreeSet::new();
    let mut lost = BTreeSet::new();
    let mut refills = 0;
    for step in 1..=count * 32 + 80 {
        if merged.len() == count as usize {
            break;
        }
        let active = state.claims().len();
        let before = state.runs.len();
        assert!(active <= 5);
        let effect = state
            .pending
            .iter()
            .find(|(_, e)| !matches!(e, Effect::Observe { run: 1 } | Effect::Release(_)))
            .map(|(k, e)| (k.clone(), e.clone()));
        let mut c = Command::Tick;
        if let Some((key, e)) = effect {
            if let Some(db) = store.as_mut() {
                if !db.sent().unwrap().iter().any(|(k, _)| k == &key) {
                    loop {
                        let (actual, dispatched) =
                            db.claim().unwrap().expect("missing durable dispatch");
                        if matches!(dispatched, Effect::Observe { run: 1 } | Effect::Release(_)) {
                            continue;
                        }
                        assert_eq!((actual, dispatched), (key.clone(), e.clone()));
                        break;
                    }
                } else {
                    assert!(
                        lost.contains(&key),
                        "only reconcile a previously sent write"
                    );
                }
            }
            let receipt = |result| Command::Receipt {
                key: key.clone(),
                result,
            };
            c = match e {
                Effect::Launch {
                    run, issue, spec, ..
                } => {
                    assert!(receipts.insert(key.clone()), "duplicate launch");
                    let report = match (issue, spec.kind) {
                        (1, _) => Report::Unknown,
                        (2, _) => Report::Blocked("owner decision".into()),
                        (_, Kind::Planning) => {
                            let mut g = plan();
                            g.tasks[0].paths = BTreeSet::from([format!("src/feature{issue}")]);
                            let mut verify = spec_for_check();
                            verify.deps.insert("a".into());
                            g.tasks.push(verify);
                            Report::Plan(g)
                        }
                        (_, Kind::Code) if issue % 4 == 0 && retries.insert(issue) => {
                            Report::Transient
                        }
                        (_, Kind::Code | Kind::Check) => Report::Submitted,
                        _ => panic!("unexpected worker"),
                    };
                    Command::Observe { run, report }
                }
                Effect::Check { run, .. } => {
                    let r = &state.runs[&run];
                    receipt(Receipt::Verified {
                        candidate: (r.key == "a").then(|| format!("tree-{run}")),
                    })
                }
                Effect::Publish { run, candidate, .. } => {
                    // First response lost after a successful write. A later
                    // read observes the original write without issuing another.
                    if let Some(prev) = pushed.get(&key) {
                        assert_eq!(prev, &candidate);
                    } else {
                        pushed.insert(key.clone(), candidate.clone());
                    }
                    if run % 3 == 0 && lost.insert(key.clone()) {
                        receipt(Receipt::Unknown)
                    } else {
                        receipt(Receipt::Published(candidate))
                    }
                }
                Effect::Pr { issue, .. } => receipt(Receipt::PullRequest(issue.to_string())),
                Effect::Gate { issue, .. } => {
                    if issue % 5 == 0 && repaired.insert(issue) {
                        receipt(Receipt::Failed("test regression".into()))
                    } else {
                        queue.push_back(issue);
                        let tasks = &state.issues[&issue].tasks;
                        let verified_tasks = tasks
                            .iter()
                            .map(|(k, t)| {
                                let Status::Satisfied(n) = t.status else {
                                    panic!("unchecked task")
                                };
                                (k.clone(), n)
                            })
                            .collect();
                        receipt(Receipt::Evidence {
                            base: format!("base-{}", merged.len()),
                            checks: policy().checks,
                            acceptance: intent().criteria,
                            protected: true,
                            verified_tasks,
                        })
                    }
                }
                Effect::Merge { issue, .. } => {
                    assert_eq!(queue.pop_front(), Some(issue), "merge queue reordered");
                    if issue % 3 == 0 && refreshed.insert(issue) {
                        receipt(Receipt::BaseChanged)
                    } else {
                        assert!(merged.insert(issue));
                        receipt(Receipt::Merged(format!("merge-{issue}")))
                    }
                }
                _ => panic!("unexpected effect {e:?}"),
            };
        }
        let input = Envelope {
            actor: Actor::Provider,
            source: "simulation".into(),
            id: step.to_string(),
            expected: Some(state.version),
            at: state.now + 1,
            schema: 1,
            command: c,
        };
        apply(&mut store, &mut state, input);
        if active == 5 && state.runs.len() > before {
            refills += 1;
        }
        assert!(state.runs[&1].stopped.is_none());
        assert!(state.runs.values().filter(|r| r.issue == 1).count() == 1);
    }
    assert_eq!(merged.len(), count as usize);
    assert!(
        refills >= 5
            && !lost.is_empty()
            && !repaired.is_empty()
            && !refreshed.is_empty()
            && !retries.is_empty()
    );
    assert!(queue.is_empty());
    assert_eq!(state.claims().len(), 1);
    assert!(state
        .issues
        .iter()
        .all(|(n, i)| *n <= 2 || matches!(i.phase, Phase::Merged(_))));
    if let Some(db) = store {
        drop(db);
        let db = store::Store::open_existing(&path, policy()).unwrap();
        db.verify_replay().unwrap();
        assert_eq!(db.snapshot().unwrap(), state);
    }
    println!("{} simulated merges, {refills} immediate refills, {} lost publication replies, {} CI repairs, {} base changes",merged.len(),lost.len(),repaired.len(),refreshed.len());
}
fn spec_for_check() -> Spec {
    Spec {
        key: "verify".into(),
        kind: Kind::Check,
        paths: BTreeSet::new(),
        ..spec()
    }
}
#[test]
fn hundred_issues_keep_moving_with_two_broken_peers() {
    simulate(100, false);
}
#[test]
fn mixed_failures_replay_through_sqlite() {
    simulate(8, true);
}
