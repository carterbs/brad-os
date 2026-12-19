use super::*;
use crate::factory::fixtures::policy;
use ReleaseInput::*;

fn commit(id: u64) -> ReleaseInput {
    Commit {
        parent: format!("m{}", id - 1),
        sha: format!("m{id}"),
        change: MainChange::Issue(id),
    }
}
fn policy_two() -> Policy {
    let mut p = policy();
    p.release_count = 2;
    p.idle = 10;
    p
}
fn step(l: &mut Ledger, input: ReleaseInput) -> Option<ReleaseEffect> {
    l.step(1, false, &policy_two(), Some(input)).unwrap().0
}
fn ledger() -> Ledger {
    let mut l = Ledger::default();
    step(&mut l, Baseline("m0".into()));
    for i in (1..=4).rev() {
        l.merged(i, format!("m{i}")).unwrap();
    }
    step(&mut l, commit(1));
    l
}
fn report(e: &ReleaseEffect, status: ReleaseStatus) -> ReleaseInput {
    Receipt {
        operation: e.clone(),
        status,
    }
}
fn verified() -> ReleaseStatus {
    ReleaseStatus::Verified {
        build: "b".into(),
        report: "qa".into(),
    }
}
#[test]
fn freeze_and_reconcile() {
    let mut l = ledger();
    let qa = step(&mut l, commit(2)).unwrap();
    assert_eq!(qa.sha, "m2");
    assert_eq!(l.active.as_ref().unwrap().issues, vec![1, 2]);
    assert!(step(&mut l, Demand).is_none());
    for i in 3..=4 {
        assert!(step(&mut l, commit(i)).is_none());
    }
    let upload = step(&mut l, report(&qa, verified())).unwrap();
    let mut l: Ledger = serde_json::from_str(&serde_json::to_string(&l).unwrap()).unwrap();
    let query = step(&mut l, report(&upload, ReleaseStatus::Unknown)).unwrap();
    assert_eq!(query.action, ReleaseAction::Lookup("b".into()));
    let poll = step(&mut l, report(&query, ReleaseStatus::Processing)).unwrap();
    assert_eq!(l.boundary.as_deref(), Some("m0"));
    let available = report(&poll, ReleaseStatus::TesterAccess("receipt".into()));
    let (next, events) = l
        .step(2, false, &policy_two(), Some(available.clone()))
        .unwrap();
    assert_eq!(next.unwrap().sha, "m4");
    assert_eq!(l.boundary.as_deref(), Some("m2"));
    assert_eq!(
        events
            .iter()
            .filter(|s| s.starts_with("release.available"))
            .count(),
        1
    );
    assert!(l.step(3, false, &policy_two(), Some(available)).is_err());
}
#[test]
fn supersede_failed_build() {
    let mut l = ledger();
    let qa = step(&mut l, Demand).unwrap();
    assert!(l
        .step(
            1,
            false,
            &policy_two(),
            Some(report(&qa, ReleaseStatus::Processing))
        )
        .is_err());
    step(&mut l, report(&qa, ReleaseStatus::Failed("test".into())));
    assert!(!l.pending());
    let retry = step(&mut l, Retry).unwrap();
    assert_ne!(retry, qa);
    assert_eq!(retry.sha, qa.sha);
    assert!(l
        .step(2, false, &policy_two(), Some(report(&qa, verified())))
        .is_err());
    step(&mut l, report(&retry, ReleaseStatus::Failed("test".into())));
    assert!(l.step(3, false, &policy_two(), Some(Supersede)).is_err());
    step(&mut l, commit(2));
    let revised = step(&mut l, Supersede).unwrap();
    assert_eq!(revised.sha, "m2");
    assert_eq!(l.active.unwrap().issues, vec![1, 2]);
}
#[test]
fn idle_is_debounced_and_rechecked() {
    let mut l = ledger();
    for (now, idle) in [(1, true), (10, true), (11, false), (12, true), (21, true)] {
        assert!(l.step(now, idle, &policy_two(), None).unwrap().0.is_none());
    }
    assert_eq!(
        l.step(22, true, &policy_two(), Some(Demand))
            .unwrap()
            .0
            .unwrap()
            .sha,
        "m1"
    );
    assert_eq!(l.active.unwrap().triggers, vec!["idle", "demand"]);
}
#[test]
fn history_guards() {
    let mut l = ledger();
    assert!(l.merged(1, "m1".into()).is_ok());
    assert!(l.merged(1, "m2".into()).is_err());
    assert!(l.step(1, false, &policy_two(), Some(commit(3))).is_err());
    step(
        &mut l,
        Commit {
            parent: "m1".into(),
            sha: "unrelated".into(),
            change: MainChange::Other("docs".into()),
        },
    );
    step(
        &mut l,
        Commit {
            parent: "unrelated".into(),
            sha: "revert".into(),
            change: MainChange::Revert(1),
        },
    );
    assert!(step(&mut l, Demand).is_none());
}

#[test]
fn ambiguous_upload_requires_lookup_before_retry() {
    let mut l = ledger();
    let qa = step(&mut l, Demand).unwrap();
    let upload = step(&mut l, report(&qa, verified())).unwrap();
    assert!(l
        .step(
            3,
            false,
            &policy_two(),
            Some(report(&upload, ReleaseStatus::Absent))
        )
        .is_err());
    let lookup = step(&mut l, report(&upload, ReleaseStatus::Unknown)).unwrap();
    let retry = step(&mut l, report(&lookup, ReleaseStatus::Absent)).unwrap();
    assert_eq!(retry.action, upload.action);
    assert_ne!(retry.attempt, upload.attempt);
}

#[test]
fn never_ship_reverted_work_by_freezing_before_the_revert() {
    let mut l = ledger();
    let mut p = policy_two();
    p.release_count = 3;
    l.step(1, false, &p, Some(commit(2))).unwrap();
    l.step(
        1,
        false,
        &p,
        Some(Commit {
            parent: "m2".into(),
            sha: "fix".into(),
            change: MainChange::Revert(1),
        }),
    )
    .unwrap();
    assert_eq!(step(&mut l, Demand).unwrap().sha, "fix");
    assert_eq!(l.active.unwrap().issues, vec![2]);
}

#[test]
fn demand_is_privileged_and_release_receipts_replace_the_pending_effect() {
    use crate::factory::{decide, fixtures::agree, Actor, Command, Effect, Snapshot};
    let state = Snapshot {
        ledger: ledger(),
        ..Snapshot::default()
    };
    let mut input = agree(1);
    input.command = Command::Release(Demand);
    assert!(decide(&state, &input, &policy_two()).is_err());
    input.expected = Some(0);
    input.actor = Actor::Provider;
    assert!(decide(&state, &input, &policy_two()).is_err());
    input.actor = Actor::Dot;
    let frozen = decide(&state, &input, &policy_two()).unwrap().state;
    let Some(Effect::Release(qa)) = frozen.pending.values().next() else {
        panic!("expected release QA")
    };
    input.id = "qa-receipt".into();
    input.expected = Some(1);
    input.command = Command::Release(report(qa, verified()));
    assert!(decide(&frozen, &input, &policy_two()).is_err());
    input.actor = Actor::Provider;
    let upload = decide(&frozen, &input, &policy_two()).unwrap().state;
    assert_eq!(upload.pending.len(), 1);
    assert!(matches!(
        upload.pending.values().next(),
        Some(Effect::Release(ReleaseEffect {
            action: ReleaseAction::Upload(_),
            ..
        }))
    ));
}

#[test]
fn demand_for_later_inclusions_survives_distribution() {
    let mut l = ledger();
    let qa = step(&mut l, commit(2)).unwrap();
    step(&mut l, commit(3));
    step(&mut l, Demand);
    let upload = step(&mut l, report(&qa, verified())).unwrap();
    let poll = step(&mut l, report(&upload, ReleaseStatus::Processing)).unwrap();
    let next = step(
        &mut l,
        report(&poll, ReleaseStatus::TesterAccess("ok".into())),
    )
    .unwrap();
    assert_eq!(next.sha, "m3");
    assert_eq!(l.active.unwrap().issues, vec![3]);
}

#[test]
fn manual_demand_freezes_an_unrelated_promotion_commit() {
    let mut l = Ledger::default();
    step(&mut l, Baseline("main-before".into()));
    step(
        &mut l,
        Commit {
            parent: "main-before".into(),
            sha: "promotion-merge".into(),
            change: MainChange::Other("integration promotion".into()),
        },
    );
    let qa = step(&mut l, Demand).unwrap();
    assert_eq!(qa.sha, "promotion-merge");
    assert!(l.active.as_ref().unwrap().issues.is_empty());
    let upload = step(&mut l, report(&qa, verified())).unwrap();
    assert_eq!(upload.action, ReleaseAction::Upload("b".into()));
    let poll = step(&mut l, report(&upload, ReleaseStatus::Processing)).unwrap();
    let result = step(
        &mut l,
        report(
            &poll,
            ReleaseStatus::TesterAccess("internal group receipt".into()),
        ),
    );
    assert!(result.is_none());
    assert_eq!(l.boundary.as_deref(), Some("promotion-merge"));
}
