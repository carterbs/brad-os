use super::*;
use crate::factory::fixtures::*;

fn initial() -> Snapshot {
    decide(&Snapshot::default(), &agree(1), &policy())
        .unwrap()
        .state
}
fn action(s: &Snapshot) -> Action {
    s.next_actions(&policy()).remove(0).action
}
#[test]
fn claim_generation_fences_retries_even_on_escalation() {
    let mut s = initial();
    assert_eq!(action(&s), Action::Dispatch);
    for (phase, expected) in [
        (RunPhase::Running, Action::Observe),
        (RunPhase::Unknown, Action::Reconcile),
        (RunPhase::Escalated, Action::Reconcile),
        (RunPhase::Draining, Action::Drain),
    ] {
        s.runs.get_mut(&1).unwrap().phase = phase;
        assert_eq!(action(&s), expected);
        assert_eq!(s.next_actions(&policy())[0].generation, Some(1));
        assert!(!s.needs_tick(&policy(), u64::MAX));
    }
    s.runs.get_mut(&1).unwrap().phase = RunPhase::Running;
    s.attention.insert(1);
    assert_eq!(action(&s), Action::Decision);
}
#[test]
fn waits_are_named_and_only_retry_when_due() {
    let mut s = initial();
    s.observe(&policy(), 1, Report::Transient).unwrap();
    assert_eq!(action(&s), Action::RetryAt(30));
    assert!(!s.needs_tick(&policy(), 29));
    assert!(s.needs_tick(&policy(), 30));
    s.paused.insert(1);
    assert_eq!(action(&s), Action::Held);
    assert!(!s.needs_tick(&policy(), 30));
    s.paused.clear();
    s.issues
        .get_mut(&1)
        .unwrap()
        .tasks
        .get_mut("plan")
        .unwrap()
        .status = Status::Waiting;
    assert!(s.needs_tick(&policy(), 0));
    s.issues
        .get_mut(&1)
        .unwrap()
        .tasks
        .get_mut("plan")
        .unwrap()
        .status = Status::Ready { since: 0, seq: 0 };
    s.capacity = Some((0, BTreeMap::new()));
    assert!(matches!(action(&s), Action::Capacity(_)));
    s.capacity = None;
    assert_eq!(action(&s), Action::Refill);
    for (phase, expected) in [
        (Phase::Blocked("owner".into()), Action::Decision),
        (Phase::Cancelling, Action::Drain),
        (Phase::Merging, Action::ConfirmMerge),
        (Phase::Candidate, Action::ReadPr),
    ] {
        s.issues.get_mut(&1).unwrap().phase = phase;
        assert_eq!(action(&s), expected);
    }
    s.issues.get_mut(&1).unwrap().pr = Some("7".into());
    assert_eq!(action(&s), Action::CheckGate);
    for phase in [
        Phase::Verified,
        Phase::Merged("sha".into()),
        Phase::Cancelled,
    ] {
        s.issues.get_mut(&1).unwrap().phase = phase;
        assert!(s.next_actions(&policy()).is_empty());
    }
}
#[test]
fn cancelled_or_superseded_input_requires_replanning_instead_of_a_permanent_wait() {
    let mut s = initial();
    s.observe(&policy(), 1, Report::Transient).unwrap();
    let mut source = s.issues[&1].clone();
    source.phase = Phase::Active;
    source.revision = 1;
    let mut consumer = source.clone();
    let task = consumer.tasks.get_mut("plan").unwrap();
    task.last = None;
    task.status = Status::Waiting;
    let edge = ExternalInput {
        issue: 2,
        revision: 1,
        task: "plan".into(),
        output: OutputKind::Evidence,
    };
    task.spec.contract = Some(TaskContract {
        inputs: BTreeSet::from([edge.clone()]),
        delivery: Destination::Verified,
        output: OutputKind::Evidence,
    });
    s.issues.insert(1, consumer);
    s.issues.insert(2, source);
    assert_eq!(action(&s), Action::WaitForInput(edge.clone()));
    s.issues.get_mut(&2).unwrap().revision = 2;
    assert_eq!(action(&s), Action::Replan(edge.clone()));
    s.issues.get_mut(&2).unwrap().revision = 1;
    s.issues.get_mut(&2).unwrap().phase = Phase::Cancelled;
    assert_eq!(action(&s), Action::Replan(edge));
    s.refill(&policy()).unwrap();
    assert!(
        matches!(&s.issues[&1].tasks["plan"].status, Status::Blocked(reason) if reason.contains("2@1"))
    );
    assert!(s.claims().is_empty());
}
