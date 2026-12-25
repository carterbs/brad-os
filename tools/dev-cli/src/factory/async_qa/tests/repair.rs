use super::*;
use crate::factory::{decide, Actor, Command, Envelope, Intent};
use defects::PendingProposal;
use evidence::Defect;

fn apply(state: &Snapshot, actor: Actor, command: Command) -> Snapshot {
    decide(
        state,
        &Envelope {
            actor,
            expected: Some(state.version),
            source: format!("{actor:?}"),
            id: format!("candidate-repair-{}", state.version),
            command,
            ..fixtures::agree(1)
        },
        &fixtures::policy(),
    )
    .unwrap()
    .state
}

fn link(pending: &PendingProposal, submitted: &Snapshot) -> Snapshot {
    let mut command = fixtures::agree(8).command;
    if let Command::Agree {
        intent,
        digest,
        proposal,
        ..
    } = &mut command
    {
        *intent = Intent::from_proposal(&pending.text).unwrap();
        *digest = hash(intent);
        *proposal = Some(pending.key.clone());
    }
    apply(submitted, Actor::Dot, command)
}

fn fixture_ancestry(base: &str, head: &str) -> Result<bool, String> {
    Ok(base == oid(6) && head == oid(700) || base == oid(700) && head == oid(8))
}

#[test]
fn failed_candidate_requires_linked_repair_propagation_and_exact_reverification() {
    let mut qa = new();
    qa.enqueue(&(2..=6).map(feature).collect::<Vec<_>>(), 7)
        .unwrap();
    let (candidate, run) = qa.claim().unwrap();
    let (mut failed, host) = evidence(&candidate, run);
    failed.observations.get_mut(&2).unwrap().insert(
        "inclusive".into(),
        Observation::Failed {
            defect: Defect {
                summary: "Missing midnight workouts".into(),
                expected: "Midnight workout included in the selected date".into(),
                observed: "Midnight workout missing".into(),
                reproduction: vec![
                    "Seed a workout at midnight".into(),
                    "Select the date in History".into(),
                ],
            },
            artifacts: host.artifacts.clone(),
        },
    );
    let state = Snapshot::default();
    qa.finish(&failed, &host, fixture_ancestry).unwrap();
    assert!(!qa.cleared());
    let pending = qa.proposals(&state).unwrap().remove(0);
    let dir = private();
    let path = dir.path().join("factory.db");
    let mut db = crate::factory::store::Store::open(&path, fixtures::policy()).unwrap();
    qa.submit_proposals(&mut db, &state).unwrap();
    drop(db);
    let mut db = crate::factory::store::Store::open(&path, fixtures::policy()).unwrap();
    qa.submit_proposals(&mut db, &state).unwrap();
    assert_eq!(db.ingress_count().unwrap(), 1);
    assert!(db.consume().unwrap());
    let observed = db.snapshot().unwrap();
    assert_eq!(observed.proposals.get(&pending.key), Some(&pending.text));
    assert!(observed.issues.is_empty());
    qa.submit_proposals(&mut db, &observed).unwrap();
    assert_eq!(db.ingress_count().unwrap(), 0);
    let (_, repeat) = qa.claim().unwrap();
    let (apparently_clean, trust) = evidence(&candidate, repeat);
    qa.finish(&apparently_clean, &trust, fixture_ancestry)
        .unwrap();
    assert!(!qa.cleared());

    // Recover the same proposal after the existing scheduler accepted it
    // but before the transport returned a response.
    let raw = serde_json::to_string(&qa).unwrap();
    let mut qa: Coordinator = serde_json::from_str(&raw).unwrap();
    assert_eq!(qa.proposals(&state).unwrap(), [pending.clone()]);
    let submitted = apply(&state, Actor::Worker, pending.command());
    assert!(qa.proposals(&submitted).unwrap().is_empty());
    assert!(submitted.issues.is_empty());
    let approved = link(&pending, &submitted);

    let fix = Repair {
        issue: 2,
        head: oid(700),
        first_parent: candidate.head.clone(),
        tree: oid(701),
        defect_digest: pending.defect.clone(),
        forward_integration: oid(8),
    };
    assert!(qa
        .repair(fix.clone(), 8, &submitted, fixture_ancestry)
        .is_err());
    assert!(qa
        .repair(fix.clone(), 8, &approved, fixture_ancestry)
        .is_err());

    let next = feature(7);
    let mut propagated = feature(8);
    let approved_intent = approved.issues[&8].intent.clone();
    propagated.obligations[0].intent_digest = hash(&approved_intent);
    propagated.obligations[0].intent = approved_intent;
    qa.enqueue(&[next, propagated], 9).unwrap();
    let mut wrong_scope = fix.clone();
    wrong_scope.issue = 3;
    assert!(qa
        .repair(wrong_scope, 8, &approved, fixture_ancestry)
        .is_err());

    assert!(qa
        .repair(fix.clone(), 8, &approved, |base, head| {
            Ok(base == oid(6) && head == oid(700))
        })
        .is_err());
    assert_eq!(qa.candidate().unwrap(), &candidate);
    qa.repair(fix, 8, &approved, fixture_ancestry).unwrap();

    let (repaired, rerun) = qa.claim().unwrap();
    assert_eq!(repaired.head, oid(700));
    assert_eq!(repaired.tree, oid(701));
    assert_ne!(repaired.id(), candidate.id());
    assert_eq!(repaired.obligations().count(), 5);
    assert!(qa.finish(&failed, &host, fixture_ancestry).is_err());
    let (mut passed, host) = evidence(&repaired, rerun);
    passed.tree = candidate.tree.clone();
    assert!(qa.finish(&passed, &host, fixture_ancestry).is_err());
    passed.tree = repaired.tree.clone();
    qa.finish(&passed, &host, fixture_ancestry).unwrap();
    assert!(qa.cleared());

    let mut promoted = Promotion {
        candidate_id: repaired.id(),
        previous_main: repaired.main.clone(),
        head: oid(800),
        tree: candidate.tree,
        parents: vec![repaired.main, repaired.head.clone()],
        evidence_digest: qa.clearance.clone().unwrap(),
    };
    assert!(qa.confirm(&promoted).is_err());
    promoted.tree = repaired.tree;
    let receipt = qa.confirm(&promoted).unwrap();
    assert_eq!(receipt.commit, oid(800));
    assert_eq!(receipt.candidate, oid(700));
    qa.enqueue(&[], 700).unwrap();
    let (next, _) = qa.claim().unwrap();
    assert_eq!(next.main, oid(800));
    assert_eq!(
        next.obligations().map(|o| o.issue).collect::<Vec<_>>(),
        [7, 8]
    );
}
