use super::*;
use crate::factory::fixtures::*;
use serde_json::json;

fn manifest() -> Agents {
    Agents::load(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml")).unwrap()
}
fn protection() -> serde_json::Value {
    json!({"required_pull_request_reviews":{},"enforce_admins":{"enabled":true},"allow_deletions":{"enabled":false},"allow_force_pushes":{"enabled":false},"required_status_checks":{"strict":true,"checks":github::CHECKS.iter().map(|name|json!({"context":name,"app_id":15368})).collect::<Vec<_>>()}})
}
#[test]
fn exact_classic_protection() {
    assert!(github::protected(&protection()));
    for (pointer, bad) in [
        ("/required_pull_request_reviews", json!(null)),
        ("/required_status_checks/strict", json!(false)),
        ("/required_status_checks/checks/0/app_id", json!(42)),
        ("/required_status_checks/checks/1/context", json!("unknown")),
        ("/allow_force_pushes/enabled", json!(true)),
        ("/allow_deletions/enabled", json!(null)),
        ("/enforce_admins/enabled", json!(false)),
    ] {
        let mut p = protection();
        *p.pointer_mut(pointer).unwrap() = bad;
        assert!(!github::protected(&p), "{pointer}");
    }
}
#[test]
fn pin_only_migration_preserves_approved_work() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("db");
    let agents = manifest();
    let config = Cutover {
        workspace: root.path(),
        agents: &agents,
        rates: None,
        merge: false,
    };
    let (old, new) = config.pins().unwrap();
    assert_ne!(old, new);
    let mut db = Store::open(&path, policy()).unwrap();
    db.service_init(&old).unwrap();
    assert_eq!(
        db.service_init(&new).unwrap_err(),
        "service configuration digest mismatch"
    );
    let open = |a| {
        crate::factory::service::Service::open(&path, policy(), a, root.path(), None, false)
            .err()
            .unwrap()
    };
    assert_eq!(
        open(agents.clone()),
        "service configuration digest mismatch"
    );
    let mut stale = agents.clone();
    stale.base = "main".into();
    assert_eq!(open(stale), "BradOS issue delivery requires integration");
    let mut agreement = agree(1);
    agreement.at = 1;
    db.enqueue(&agreement).unwrap();
    let refs = || Ok("a".repeat(40));
    let check = |apply: Option<&str>| config.run(&path, policy(), apply, refs);
    assert!(check(None).is_err());
    db.consume().unwrap();
    assert!(check(None).is_err());
    let send = |db: &mut Store, actor, command| {
        let s = db.snapshot().unwrap();
        db.apply(&Envelope {
            actor,
            command,
            source: "test".into(),
            id: s.version.to_string(),
            expected: Some(s.version),
            schema: 1,
            at: 1,
        })
        .unwrap();
    };
    send(
        &mut db,
        Actor::Provider,
        Command::Observe {
            run: 1,
            report: Report::Blocked("owner".into()),
        },
    );
    send(
        &mut db,
        Actor::Dot,
        Command::Hold {
            issue: 1,
            reason: "cutover".into(),
        },
    );
    let before = db.snapshot().unwrap();
    let lock = crate::factory::service::executor_lock(&path).unwrap();
    assert!(check(None).is_err());
    drop(lock);
    let plan = check(None).unwrap();
    db.service_init(&old).unwrap();
    assert!(check(Some("stale")).is_err());
    assert!(config
        .run(&path, policy(), Some(&plan.approval), || Ok("b".repeat(40)))
        .is_err());
    let wrong = Cutover {
        merge: true,
        rates: None,
        ..config
    };
    assert!(wrong.run(&path, policy(), None, refs).is_err());
    let receipt = check(Some(&plan.approval)).unwrap();
    assert!(receipt.applied);
    assert_eq!(receipt.new, new);
    assert!(check(Some(&plan.approval)).unwrap().applied);
    assert!(db.service_init(&old).is_err());
    db.service_init(&new).unwrap();
    assert_eq!(before, db.snapshot().unwrap());
    db.verify_replay().unwrap();
}

#[test]
fn missing_protection_never_claims_a_launch_or_accepts_drift() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = Store::open(&dir.path().join("db"), policy()).unwrap();
    assert!(db.guarded_claim(|| panic!("no launch")).unwrap().is_none());
    db.apply(&agree(1)).unwrap();
    assert!(db.guarded_claim(|| false).unwrap().is_none());
    assert!(db.sent().unwrap().is_empty());
    assert!(matches!(
        db.guarded_claim(|| true).unwrap(),
        Some((_, Effect::Launch { .. }))
    ));
    for (main, allowed) in [('a', true), ('b', false)] {
        let tip = github::checked_base(|path| match path {
            "repos/carterbs/brad-os/branches/integration/protection" => Some(protection()),
            "repos/carterbs/brad-os/git/ref/heads/integration" => Some(
                json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":"a".repeat(40)}}),
            ),
            "repos/carterbs/brad-os/git/ref/heads/main" => Some(
                json!({"ref":"refs/heads/main","object":{"type":"commit","sha":main.to_string().repeat(40)}}),
            ),
            _ => None,
        });
        assert_eq!(tip.is_some(), allowed);
    }
}

#[test]
fn awaiting_input_and_submitted_check_stay_intact() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("db");
    let agents = manifest();
    let config = Cutover {
        workspace: root.path(),
        agents: &agents,
        rates: None,
        merge: false,
    };
    let mut db = Store::open(&path, policy()).unwrap();
    db.service_init(&config.pins().unwrap().0).unwrap();
    db.apply(&agree(1)).unwrap();
    db.apply(&agree(2)).unwrap();
    for command in [
        Command::Observe {
            run: 1,
            report: Report::Started {
                session: "fixture".into(),
                model: Model::Sol,
            },
        },
        Command::Attention {
            run: 1,
            waiting: true,
        },
        Command::Observe {
            run: 2,
            report: Report::Plan(plan()),
        },
        Command::Observe {
            run: 3,
            report: Report::Submitted,
        },
    ] {
        let s = db.snapshot().unwrap();
        db.apply(&Envelope {
            command,
            id: s.version.to_string(),
            source: "fixture".into(),
            actor: Actor::Provider,
            at: 0,
            schema: 1,
            expected: Some(s.version),
        })
        .unwrap();
    }
    let before = db.snapshot().unwrap();
    assert!(before.attention.contains(&1));
    assert!(before
        .pending
        .values()
        .any(|e| matches!(e, Effect::Check { run: 3, .. })));
    assert!(config
        .run(&path, policy(), Some("refuse"), || panic!(
            "no provider calls"
        ))
        .is_err());
    assert_eq!(db.snapshot().unwrap(), before);
    // A hold on the stopped sibling issue retires the observation only.
    // Lifting it must ask again. The unrelated live turn keeps ownership.
    let old_key = before
        .pending
        .iter()
        .find(|(_, e)| matches!(e, Effect::Check { run: 3, .. }))
        .unwrap()
        .0;
    let mut control = |command| {
        let s = db.snapshot().unwrap();
        db.apply(&Envelope {
            command,
            actor: Actor::Dot,
            source: "fixture".into(),
            id: s.version.to_string(),
            at: 0,
            expected: Some(s.version),
            schema: 1,
        })
        .unwrap()
        .state
    };
    let held = control(Command::Hold {
        issue: 2,
        reason: "cutover".into(),
    });
    assert!(!held.pending.contains_key(old_key));
    assert_eq!(held.issues[&2].tasks["a"].status, Status::Checking(3));
    assert_eq!(held.runs, before.runs);
    assert_eq!(held.attention, before.attention);
    let resumed = control(Command::Resolve {
        issue: 2,
        key: None,
        reason: "repeat observation".into(),
    });
    assert!(resumed.pending.iter().any(|(key, e)| key != old_key
        && matches!(e,Effect::Check{run:3,parent} if parent==&before.issues[&2].head)));
    db.verify_replay().unwrap();
}
