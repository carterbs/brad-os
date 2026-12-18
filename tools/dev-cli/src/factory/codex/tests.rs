use super::*;
use crate::factory::{fixtures::*, Model, Status};
use proptest::prelude::*;

fn answer(outcome: &str, reason: &str) -> Value {
    let text = json!({"outcome":outcome,"reason":reason}).to_string();
    json!({"id":"worker","status":{"type":"idle"},"turns":[{"id":"turn","status":"completed","error":null,
        "items":[{"type":"agentMessage","id":"msg","text":text}]}]})
}

#[test]
fn reconcile_after_restart_requires_same_session_and_fresh_post_stop_evidence() {
    for blocked in [true, false] {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("project.db");
        let mut db = Store::open(&path, policy()).unwrap();
        db.apply(&agree(1)).unwrap();
        let binding = Binding::new(2, "worker".into(), "turn".into()).unwrap();
        for (run, report) in [(1, Report::Plan(plan())), (2, binding.started(Model::Luna))] {
            let (id, _) = db.claim_runtime().unwrap().unwrap();
            db.apply(&Envelope {
                source: "runtime".into(),
                actor: Actor::Provider,
                id,
                expected: None,
                schema: 1,
                at: run,
                command: Command::Observe { run, report },
            })
            .unwrap();
        }
        let stale = Binding::new(2, "worker".into(), "stale".into()).unwrap();
        assert!(stale
            .observe(&mut db, Ownership::Stopped, 3, || panic!())
            .is_err());
        let (_, change) = binding
            .observe(&mut db, Ownership::Unresolved, 3, || {
                Ok(answer("submitted", ""))
            })
            .unwrap();
        assert_eq!(change.unwrap().state.claims().len(), 1);
        drop(db);
        let mut db = Store::open_existing(&path, policy()).unwrap();
        let binding =
            Binding::restore(db.snapshot().unwrap().runs[&2].session.as_ref().unwrap()).unwrap();
        crate::factory::runtime::recover(&mut db, 4).unwrap();
        let active = json!({"id":"worker","status":{"type":"active","activeFlags":["waitingOnApproval"]},
            "turns":[{"id":"turn","status":"inProgress","items":[]}]});
        let (signal, change) = binding
            .observe(&mut db, Ownership::Unresolved, 4, || Ok(active))
            .unwrap();
        assert!(matches!(signal, Signal::Attention(_)));
        let state = change.unwrap().state;
        assert!(state.recovering.is_empty());
        assert_eq!(state.claims().len(), 1);
        for snapshot in [Err("EOF".into()), Ok(Value::Null)] {
            let (signal, change) = binding
                .observe(&mut db, Ownership::Stopped, 4, || snapshot)
                .unwrap();
            assert!(matches!(signal, Signal::Uncertain(_)));
            assert_eq!(change.unwrap().state.claims().len(), 1);
        }
        let result = if blocked {
            answer("blocked", "private detail")
        } else {
            answer("submitted", "")
        };
        let response = json!({"id":"factory-read-1","result":{"thread":result}}).to_string() + "\n";
        let version = include_str!("CODEX_VERSION").trim();
        let init = json!({"userAgent":format!("factory/{version} (test)")});
        let mut client = Client::new(response.as_bytes(), Vec::new(), &init).unwrap();
        let (signal, change) = binding
            .reconcile(&mut db, &mut client, Ownership::Stopped, 5)
            .unwrap();
        let state = change.unwrap().state;
        assert!(state.claims().is_empty());
        let task = &state.issues[&1].tasks["a"];
        if blocked {
            assert_eq!(signal, Signal::Blocked("private detail".into()));
            assert!(matches!(task.status, Status::Blocked(_)));
            assert!(!json!(state).to_string().contains("private detail"));
        } else {
            assert_eq!(signal, Signal::Submitted);
            assert_eq!(task.status, Status::Checking(2));
        }
        assert!(binding
            .observe(&mut db, Ownership::Stopped, 6, || panic!())
            .unwrap()
            .1
            .is_none());
        db.verify_replay().unwrap();
    }
}

proptest! {
    #[test]
    fn no_terminal_result_without_ownership_or_for_another_turn(id in ".{0,48}", blocked in any::<bool>()){
        let snapshot=if blocked{answer("blocked","input")}else{answer("submitted","")};
        prop_assert_eq!(classify(&snapshot,"worker","turn").report(Ownership::Unresolved),Report::Unknown);
        prop_assume!(id!="turn");
        prop_assert_eq!(classify(&snapshot,"worker",&id).report(Ownership::Stopped),Report::Unknown);
    }
}
