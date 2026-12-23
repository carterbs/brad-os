use super::*;
use crate::factory::fixtures::*;

fn current(model: Model) -> Execution {
    Execution {
        manifest: "fixture".into(),
        roles: [Kind::Code, Kind::Check, Kind::Review, Kind::Integration]
            .into_iter()
            .map(|k| (k, (model, "medium".to_owned())))
            .collect(),
    }
}

fn legacy() -> Snapshot {
    let mut s = decide(&Snapshot::default(), &agree(3), &policy())
        .unwrap()
        .state;
    s.observe(&policy(), 1, Report::Plan(plan())).unwrap();
    s.execution = Some(current(Model::Sol));
    s
}

#[test]
fn derives_delivery_and_routes_again_on_configuration_change() {
    let mut s = legacy();
    s.project_execution(&policy()).unwrap();
    let i = &s.issues[&3];
    assert_eq!(i.tasks.len(), 2);
    assert_eq!(i.tasks["a"].spec.model, Model::Sol);
    assert_eq!(
        i.tasks["a"].spec.contract.as_ref().unwrap().output,
        OutputKind::Change
    );
    let delivery = &i.tasks["integration"];
    assert_eq!(delivery.spec.deps, BTreeSet::from(["a".to_owned()]));
    assert!(delivery.spec.paths.is_empty());
    let before = i.clone();
    s.execution = Some(current(Model::Astra));
    s.project_execution(&policy()).unwrap();
    let i = &s.issues[&3];
    assert_eq!(i.tasks["a"].spec.model, Model::Astra);
    assert_ne!(i.graph, before.graph);
    assert_eq!(i.digest, before.digest);
    assert_eq!(i.revision, before.revision);
    let projected = s.clone();
    s.project_execution(&policy()).unwrap();
    assert_eq!(s, projected);
}

#[test]
fn preserve_delivery_only_requirements_holds_and_existing_blocks() {
    let mut s = legacy();
    let i = s.issues.get_mut(&3).unwrap();
    let mut check = Task::new(Spec {
        key: "verify".into(),
        kind: Kind::Check,
        paths: BTreeSet::new(),
        ..spec()
    });
    check.status = Status::Satisfied(12);
    i.tasks.insert("verify".into(), check);
    i.tasks.get_mut("a").unwrap().status = Status::Satisfied(11);
    i.intent.criteria.insert("orphan".into());
    i.digest = hash(&i.intent);
    let mut last = Task::new(Spec {
        key: "ship".into(),
        kind: Kind::Integration,
        paths: BTreeSet::new(),
        criteria: BTreeSet::from(["orphan".into()]),
        ..spec()
    });
    last.status = Status::Blocked("Provider safety flag".into());
    i.tasks.insert("ship".into(), last.clone());
    s.paused.insert(3);
    let held = s.clone();
    s.project_execution(&policy()).unwrap();
    assert_eq!(held, s);
    s.paused.clear();
    s.project_execution(&policy()).unwrap();
    let i = &s.issues[&3];
    assert_eq!(i.tasks["verify"].status, Status::Waiting);
    assert_eq!(i.tasks["verify"].spec.criteria, i.intent.criteria);
    assert_eq!(i.tasks["ship"].status, last.status);
    assert!(i.tasks["ship"].spec.criteria.is_empty());
    assert!(matches!(i.tasks["a"].status, Status::Blocked(_)));
    assert!(s.proofs.is_empty());
}

#[test]
fn a_sent_claim_fences_legacy_siblings_until_settled() {
    let mut s = legacy();
    s.execution = None;
    s.refill(&policy()).unwrap();
    s.execution = Some(current(Model::Sol));
    let i = s.issues.get_mut(&3).unwrap();
    i.tasks.insert(
        "other".into(),
        Task::new(Spec {
            key: "other".into(),
            ..spec()
        }),
    );
    s.project_execution(&policy()).unwrap();
    s.refill(&policy()).unwrap();
    assert_eq!(s.claims().len(), 1);
    s.observe(&policy(), 2, Report::Blocked("safety".into()))
        .unwrap();
    s.project_execution(&policy()).unwrap();
    s.refill(&policy()).unwrap();
    assert!(s.issues[&3]
        .tasks
        .values()
        .all(|t| t.spec.contract.is_some()));
    assert_eq!(
        s.issues[&3].tasks["a"].status,
        Status::Blocked("safety".into())
    );
    assert_eq!(s.assigned_sources.get(&3), Some(&s.issues[&3].head));
}

#[test]
fn explicit_route_wins_and_invalid_projection_stops_only_its_issue() {
    let mut s = legacy();
    s.issues.get_mut(&3).unwrap().routing.by_task.insert(
        "a".into(),
        Route {
            model: Model::Astra,
            effort: None,
        },
    );
    s.project_execution(&policy()).unwrap();
    assert_eq!(s.issues[&3].tasks["a"].spec.model, Model::Astra);
    s.execution.as_mut().unwrap().roles.remove(&Kind::Code);
    s.project_execution(&policy()).unwrap();
    assert!(matches!(s.issues[&3].phase, Phase::Blocked(_)));
}
