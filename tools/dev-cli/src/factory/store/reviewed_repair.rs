use super::*;
use crate::factory::{codex::Binding, fixtures::*};
use serde_json::{json, Value};

const FINDING: &str = "Finding from review: lost reply interrupts the successor";

fn apply(db: &mut Store, command: Command) {
    let state = db.snapshot().unwrap();
    db.apply(&Envelope {
        source: "provider".into(),
        id: state.version.to_string(),
        actor: Actor::Provider,
        expected: Some(state.version),
        command,
        ..agree(1)
    })
    .unwrap();
}

fn start(db: &mut Store, id: u64, skip: u64) {
    let (operation, effect) = db.service_claim().unwrap().unwrap();
    let Effect::Launch { run, spec, .. } = effect else {
        panic!()
    };
    assert_eq!(run, id);
    let b = Binding::new(run, format!("thread-{run}"), "verified".into()).unwrap();
    if skip != id {
        db.bind(&operation, &json!(b).to_string()).unwrap();
    }
    apply(
        db,
        Command::Observe {
            run,
            report: b.started(spec.model),
        },
    );
}

fn receipt(db: &mut Store, result: Receipt) {
    let key = db.snapshot().unwrap().pending.into_keys().next().unwrap();
    apply(db, Command::Receipt { key, result });
}

mod progress;

fn planned(db: &mut Store, skip: u64) {
    db.service_init("reviewed-repair").unwrap();
    let mut initial = agree(1);
    if let Command::Agree { head, .. } = &mut initial.command {
        *head = "a".repeat(40);
    }
    db.apply(&initial).unwrap();
    start(db, 1, skip);
    let mut graph = plan();
    graph.tasks.push(Spec {
        key: "review".into(),
        kind: Kind::Review,
        paths: BTreeSet::new(),
        review: Some("a".into()),
        deps: BTreeSet::from(["a".into()]),
        ..spec()
    });
    graph.tasks.push(Spec {
        key: "deliver".into(),
        kind: Kind::Integration,
        paths: BTreeSet::new(),
        criteria: BTreeSet::new(),
        deps: BTreeSet::from(["a".into(), "review".into()]),
        ..spec()
    });
    for t in &mut graph.tasks {
        t.contract = Some(TaskContract::for_job(
            t.kind.clone(),
            &intent(),
            true,
            BTreeSet::new(),
        ));
    }
    apply(
        db,
        Command::Observe {
            run: 1,
            report: Report::Plan(graph),
        },
    );
}

fn journal(db: &mut Store, skip: u64) -> (Snapshot, Envelope) {
    planned(db, skip);
    for run in 2..=4 {
        start(db, run, skip);
        let proof = TaskProof {
            head: "a".repeat(40),
            tree: Some("b".repeat(40)),
            observations: spec()
                .criteria
                .into_iter()
                .map(|c| (c, "verified".into()))
                .collect(),
        };
        apply(
            db,
            Command::Observe {
                run,
                report: Report::Proven(proof),
            },
        );
        if run < 4 {
            receipt(db, Receipt::Failed("repair required".into()));
        }
    }
    receipt(
        db,
        Receipt::Verified {
            candidate: Some("c".repeat(40)),
        },
    );
    receipt(db, Receipt::Published("c".repeat(40)));
    start(db, 5, skip);
    apply(
        db,
        Command::Observe {
            run: 5,
            report: Report::Finding {
                task: "a".into(),
                reason: "lost reply interrupts the successor".into(),
            },
        },
    );
    let s = db.snapshot().unwrap();
    let i = &s.issues[&1];
    let action = Recovery::ReviewOnce(ReviewedRepair {
        revision: i.revision,
        head: i.head.clone(),
        digest: i.digest.clone(),
        review: 5,
        rationale: "Reproduce the lost reply and preserve verified settings.".into(),
    });
    let input = Envelope {
        command: Command::RecoverTask {
            issue: 1,
            key: "a".into(),
            run: 4,
            action,
        },
        source: "operator-reviewed-repair".into(),
        expected: Some(s.version),
        at: s.now,
        ..agree(1)
    };
    (s, input)
}

fn reviewed() -> (Snapshot, Envelope) {
    journal(
        &mut Store::open(Path::new(":memory:"), policy()).unwrap(),
        0,
    )
}

fn response(path: &str, fault: &str) -> Option<Value> {
    if let Some(v) = github::fixture_protection(path) {
        return Some(v);
    }
    let head = "c".repeat(40);
    let tree = "b".repeat(40);
    if let Some(name) = path.split_once("git/ref/heads/").map(|p| p.1) {
        assert!(matches!(name, "factory/issue-1" | "factory/task-1-4"));
        let sha = if name == fault { "e".repeat(40) } else { head };
        return Some(
            json!({"ref":format!("refs/heads/{name}"),"object":{"type":"commit","sha":sha}}),
        );
    }
    if path.ends_with(&format!("git/commits/{head}")) {
        let parent = if fault == "parent" { "b" } else { "a" };
        let candidate = if fault == "tree" {
            "e".repeat(40)
        } else {
            tree
        };
        let mut commit = json!({"sha":head,"parents":[{"sha":parent.repeat(40)}],
                    "tree":{"sha":candidate},"message":format!("QA-Tree: {candidate}\nQA-Tests: verified\nQA-Review: verified\nQA-UI: headless")});
        if fault == "merge" {
            commit["parents"]
                .as_array_mut()
                .unwrap()
                .push(json!({"sha":"a".repeat(40)}));
        }
        if fault == "evidence" {
            commit["message"] = json!("");
        }
        return Some(commit);
    }
    assert!(path.contains("/pulls?state=all&head="));
    Some(if fault == "pull" {
        json!([{}])
    } else {
        json!([])
    })
}

#[test]
fn only_the_reviewed_writer_can_repair_once_without_resetting_limits() {
    let (s, input) = reviewed();
    let next = decide(&s, &input, &policy()).unwrap().state;
    assert_eq!(next.issues[&1].tasks["a"].repairs, policy().repair_limit);
    assert_eq!(next.issues[&1].tasks["a"].status, Status::Assigned(6));
    assert_eq!(next.runs[&6].parent, Some(4));
    assert_eq!(next.assigned_sources[&6], s.issues[&1].head);
    assert_eq!(next.issues[&1].tasks["review"].status, Status::Waiting);
    assert!(next.feedback[&4].contains(FINDING));
    assert!(next.feedback[&4].contains("preserve verified settings"));
    assert_eq!(next.issues[&1].graph, s.issues[&1].graph);
    assert_eq!(next.proofs, s.proofs);
    assert_eq!(next.ledger.active, s.ledger.active);
    assert!(decide(&next, &input, &policy()).is_err());
}

#[test]
fn fails_closed_on_stale_authority_or_inexact_ownership() {
    let (state, request) = reviewed();
    for invalid in [
        |s: &mut Snapshot| {
            s.paused.insert(1);
        },
        |s: &mut Snapshot| s.get(1).unwrap().phase = Phase::Cancelling,
        |s: &mut Snapshot| s.get(1).unwrap().phase = Phase::Cancelled,
        |s: &mut Snapshot| s.get(1).unwrap().pr = Some("9".into()),
        |s: &mut Snapshot| s.get(1).unwrap().head = "d".repeat(40),
        |s: &mut Snapshot| s.get(1).unwrap().revision += 1,
        |s: &mut Snapshot| s.get(1).unwrap().digest.clear(),
        |s: &mut Snapshot| s.get(1).unwrap().tasks.get_mut("a").unwrap().repairs -= 1,
        |s: &mut Snapshot| s.get(1).unwrap().tasks.get_mut("a").unwrap().retries = 1,
        |s: &mut Snapshot| s.get(1).unwrap().tasks.get_mut("review").unwrap().last = None,
        |s: &mut Snapshot| {
            s.get(1)
                .unwrap()
                .tasks
                .get_mut("review")
                .unwrap()
                .spec
                .review = None
        },
        |s: &mut Snapshot| {
            s.get(1).unwrap().tasks.get_mut("review").unwrap().status = Status::Satisfied(5)
        },
        |s: &mut Snapshot| {
            s.runs.get_mut(&5).unwrap().deps.insert("a".into(), 1);
        },
        |s: &mut Snapshot| {
            s.attention.insert(4);
        },
        |s: &mut Snapshot| {
            s.recovering.insert(5);
        },
        |s: &mut Snapshot| {
            s.feedback.insert(4, "synthetic finding".into());
        },
        |s: &mut Snapshot| {
            s.proofs.remove(&4);
        },
        |s: &mut Snapshot| {
            s.proofs.get_mut(&4).unwrap().tree = None;
        },
        |s: &mut Snapshot| {
            s.assigned_sources.remove(&4);
        },
        |s: &mut Snapshot| {
            s.assigned_sources.insert(5, "d".repeat(40));
        },
        |s: &mut Snapshot| {
            s.runs.get_mut(&5).unwrap().session = Some(
                serde_json::to_string(&Binding::new(5, "thread-4".into(), "other".into()).unwrap())
                    .unwrap(),
            )
        },
        |s: &mut Snapshot| {
            s.pending
                .insert("unsettled".into(), Effect::Observe { run: 5 });
        },
        |s: &mut Snapshot| {
            s.runs.insert(0, s.runs[&4].clone());
            s.feedback
                .insert(0, "One authorized repair after independent review 1".into());
        },
    ] {
        let mut s = state.clone();
        invalid(&mut s);
        assert!(decide(&s, &request, &policy()).is_err());
    }
    for id in [4, 5] {
        for invalid in [
            |r: &mut Run| r.session = None,
            |r: &mut Run| r.phase = RunPhase::Stopped("blocked".into()),
            |r: &mut Run| r.quarantine = Some("uncertain".into()),
            |r: &mut Run| r.stopped = None,
            |r: &mut Run| r.revision += 1,
            |r: &mut Run| r.issue = 2,
        ] {
            let mut s = state.clone();
            invalid(s.runs.get_mut(&id).unwrap());
            assert!(decide(&s, &request, &policy()).is_err());
        }
    }
    for invalid in [
        |v: &mut Envelope| v.actor = Actor::Provider,
        |v: &mut Envelope| v.source = "automatic".into(),
        |v: &mut Envelope| v.expected = None,
        |v: &mut Envelope| v.expected = Some(0),
        |v: &mut Envelope| v.at += 1,
    ] {
        let mut v = request.clone();
        invalid(&mut v);
        assert!(decide(&state, &v, &policy()).is_err());
    }
    let mut guide = request.clone();
    let Command::RecoverTask { action, .. } = &mut guide.command else {
        panic!()
    };
    *action = Recovery::Guide {
        rationale: "reset".into(),
        options: None,
    };
    assert!(decide(&state, &guide, &policy()).is_err());
    let mut full = policy();
    full.limit = 0;
    assert!(decide(&state, &request, &full).is_err());
}

#[test]
fn exact_refs_and_protected_publication_are_required_without_retesting_integration() {
    let (s, _) = reviewed();
    let mut paths = Vec::new();
    let check = |omit: Option<usize>, paths: &mut Vec<String>, fault: &str| {
        let mut index = 0;
        github::reviewed_candidate(&s, 4, |path| {
            let n = index;
            index += 1;
            paths.push(path.to_owned());
            if omit == Some(n) {
                return None;
            }
            response(path, fault)
        })
    };
    assert!(check(None, &mut paths, "").is_some());
    for n in 0..paths.len() {
        assert!(check(Some(n), &mut Vec::new(), "").is_none());
    }
    for fault in [
        "factory/issue-1",
        "factory/task-1-4",
        "parent",
        "tree",
        "merge",
        "evidence",
        "pull",
    ] {
        assert!(check(None, &mut Vec::new(), fault).is_none(), "{fault}");
    }
}

#[test]
fn rollback_on_missing_binding_or_mail_then_exactly_one_after_restart() {
    for skip in [0, 4, 5, 9] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("review.db");
        let mut db = Store::open(&path, policy()).unwrap();
        let (s, request) = journal(&mut db, skip);
        assert!(db.enqueue(&request).is_err());
        if skip == 9 {
            let cancel = Envelope {
                command: Command::Cancel(1),
                expected: Some(s.version),
                ..agree(7)
            };
            db.enqueue(&cancel).unwrap();
        }
        assert!(db.ingest_reading(&request, None, &mut |_| None).is_err());
        let result = db.ingest_reading(&request, None, &mut |path| response(path, ""));
        if skip != 0 {
            assert!(result.is_err());
            assert_eq!(db.snapshot().unwrap(), s);
            continue;
        }
        let next = result.unwrap();
        drop(db);
        let mut db = Store::open_existing(&path, policy()).unwrap();
        assert_eq!(
            db.ingest_reading(&request, None, &mut |_| panic!("no repeated lookup"))
                .unwrap(),
            next
        );
        assert_eq!(db.snapshot().unwrap(), next.state);
        db.verify_replay().unwrap();
        start(&mut db, 6, 0);
        assert!(db.service_claim().unwrap().is_none());
        let mut proof = next.state.proofs[&4].clone();
        proof.head = "c".repeat(40);
        proof.tree = Some("d".repeat(40));
        apply(
            &mut db,
            Command::Observe {
                run: 6,
                report: Report::Proven(proof),
            },
        );
        receipt(
            &mut db,
            Receipt::Verified {
                candidate: Some("e".repeat(40)),
            },
        );
        receipt(&mut db, Receipt::Published("e".repeat(40)));
        start(&mut db, 7, 0);
        assert_eq!(db.snapshot().unwrap().runs[&7].deps["a"], 6);
        apply(
            &mut db,
            Command::Observe {
                run: 7,
                report: Report::Finding {
                    task: "a".into(),
                    reason: "lost reply interrupts the successor".into(),
                },
            },
        );
        let blocked = db.snapshot().unwrap();
        assert_eq!(
            blocked.issues[&1].tasks["a"].status,
            Status::Blocked(FINDING.into())
        );
        let mut repeat = request;
        repeat.id = "repeat".into();
        repeat.expected = Some(blocked.version);
        let Command::RecoverTask {
            run,
            action: Recovery::ReviewOnce(a),
            ..
        } = &mut repeat.command
        else {
            panic!()
        };
        *run = 6;
        a.review = 7;
        a.head = "e".repeat(40);
        assert!(db
            .ingest_reading(&repeat, None, &mut |_| panic!("already used"))
            .is_err());
        assert_eq!(db.snapshot().unwrap(), blocked);
        db.verify_replay().unwrap();
    }
}
