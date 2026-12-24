use super::*;
// Shared by the miniature history and operator replay against a disposable copy.
// Never contacts a provider. Only the conflict worker can produce real QA.
pub(super) fn exercise_carried_proposal(
    db: &mut Store,
    original: &Request,
    publisher: u64,
    tip: String,
    base: String,
) {
    let id = original.issue;
    let key = "contract-revision";
    let stopped = db.snapshot().unwrap().issues[&id].tasks[key].last.unwrap();
    let x = Resolution {
        tip: tip.clone(),
        base: base.clone(),
        prior: Some(publisher),
        intermediate: None,
        verification_method: Some(
            "Recompute only the Revision literal and test the merged tree.".into(),
        ),
    };
    let input = |db: &Store, actor, command| {
        let state = db.snapshot().unwrap();
        Envelope {
            source: if actor == Actor::Dot {
                "foreman-mcp"
            } else {
                "factory-service"
            }
            .into(),
            id: format!("offline-carried-{}", state.version),
            actor,
            expected: Some(state.version),
            at: state.now,
            schema: 1,
            command,
        }
    };
    let guide = Command::RecoverTask {
        issue: id,
        key: key.into(),
        run: stopped,
        action: Recovery::Guide {
            rationale: service::conflict::feedback(&x),
            options: None,
        },
    };
    let assigned = db.apply(&input(db, Actor::Dot, guide)).unwrap().state;
    let worker = assigned.issues[&id].tasks[key].last.unwrap();
    assert_ne!(worker, stopped);
    let (op, effect) = db.service_claim().unwrap().unwrap();
    assert!(
        matches!(effect, Effect::Launch{run,head,..} if run==worker && head==original.candidate)
    );
    db.check_carried(&assigned, worker, &x).unwrap();
    let mut bad = x.clone();
    bad.tip = "d".repeat(40);
    assert!(db.check_carried(&assigned, worker, &bad).is_err());
    let mut broken = assigned.clone();
    broken
        .reconciliations
        .get_mut(&original.id)
        .unwrap()
        .observed_base = None;
    assert!(db.check_carried(&broken, worker, &x).is_err());
    let mut broken = assigned.clone();
    broken.feedback.remove(&publisher);
    assert!(db.check_carried(&broken, worker, &x).is_err());
    let mut broken = assigned.clone();
    broken.runs.get_mut(&publisher).unwrap().session = None;
    assert!(db.check_carried(&broken, worker, &x).is_err());
    let binding =
        codex::Binding::new(worker, "offline-proposal".into(), "fixture-only".into()).unwrap();
    db.bind(&op, &serde_json::to_string(&binding).unwrap())
        .unwrap();
    for report in [
        binding.started(assigned.runs[&worker].model),
        Report::Blocked("fixture proposal".into()),
    ] {
        db.apply(&input(
            db,
            Actor::Provider,
            Command::Observe {
                run: worker,
                report,
            },
        ))
        .unwrap();
    }
    db.apply(&input(
        db,
        Actor::Dot,
        Command::Hold {
            issue: id,
            reason: "offline proposal".into(),
        },
    ))
    .unwrap();
    let r = Request {
        revision_carry: None,
        head: original.candidate.clone(),
        base: base.clone(),
        candidate: "a".repeat(40),
        tree: "b".repeat(40),
        id: "offline-recovery".into(),
        resolution: Some(Proposal {
            log: "a".repeat(64),
            run: worker,
            target: x,
        }),
        version: db.snapshot().unwrap().version,
        ..original.clone()
    };
    let mut remote = Fake {
        tip: tip.clone(),
        integration: base,
        pushes: 0,
        lose: true,
    };
    assert_eq!(execute(db, &r, &mut remote).unwrap_err(), "connection lost");
    remote.tip = tip;
    assert!(execute(db, &r, &mut remote)
        .unwrap_err()
        .contains("do not resend"));
    remote.tip = r.candidate.clone();
    execute(db, &r, &mut remote).unwrap();
    execute(db, &r, &mut remote).unwrap();
    assert_eq!(remote.pushes, 1);
    let done = db.snapshot().unwrap();
    assert_eq!(
        done.issues[&id].tasks[key].status,
        Status::Satisfied(worker)
    );
    assert_eq!(done.issues[&id].pr, original.pr);
    assert_eq!(done.issues[&id].head, r.candidate);
    db.verify_replay().unwrap();
    println!("offline replay: published worker {publisher}, blocked successor {stopped}, proposal {worker}, one simulated push, confirmed PR {:?}",original.pr);
}

#[test]
fn operator_carried_replay() {
    let Some(src) = std::env::var_os("BRAD_CARRY_HISTORY") else {
        return;
    };
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("copy.db");
    std::fs::copy(src, &path).unwrap();
    let conn = rusqlite::Connection::open(&path).unwrap();
    let policy: String = conn
        .query_row("SELECT policy FROM project", [], |r| r.get(0))
        .unwrap();
    drop(conn);
    let mut db = Store::open_existing(&path, serde_json::from_str(&policy).unwrap()).unwrap();
    db.verify_replay().unwrap();
    let state = db.snapshot().unwrap();
    let n = std::env::var("BRAD_CARRY_PUBLISHER")
        .unwrap()
        .parse::<u64>()
        .unwrap();
    let original = state.recheck_receipt(state.runs[&n].parent).unwrap();
    exercise_carried_proposal(
        &mut db,
        original,
        n,
        std::env::var("BRAD_CARRY_TIP").unwrap(),
        std::env::var("BRAD_CARRY_BASE").unwrap(),
    );
}
