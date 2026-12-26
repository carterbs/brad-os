use super::*;
use crate::factory::async_qa::evidence::{Evidence, Observation, TrustedProof};
use crate::factory::{decide, fixtures, Actor, Envelope, Rejection};

const ISSUE: u64 = 7;
const BUG: u64 = 8;
const CRITERION: &str = "History opens the selected workout";

fn sha(c: char) -> String {
    c.to_string().repeat(40)
}

fn defect() -> Defect {
    Defect {
        summary: "History opens the previous workout".into(),
        expected: "Selected workout".into(),
        observed: "Previous workout".into(),
        reproduction: vec![
            "Seed two completed workouts".into(),
            "Select the latest".into(),
        ],
    }
}

fn report(run: u64, commit: char, tree: char, failure: Option<Defect>) -> Evidence {
    let artifacts = BTreeSet::from(["1".repeat(64)]);
    let result = match failure {
        Some(defect) => Observation::Failed { defect, artifacts },
        None => Observation::Passed {
            observation: "The selected workout opens with the expected working sets".into(),
            artifacts,
        },
    };
    Evidence {
        commit: sha(commit),
        tree: sha(tree),
        qa_run: run,
        observations: BTreeMap::from([(ISSUE, BTreeMap::from([(CRITERION.into(), result)]))]),
    }
}

fn verified(report: &Evidence) -> VerifiedEvidence<'_> {
    let trust = TrustedProof {
        commit: report.commit.clone(),
        tree: report.tree.clone(),
        qa_run: report.qa_run,
        checks_passed: true,
        artifacts: BTreeSet::from(["1".repeat(64)]),
        product_failures: BTreeSet::new(),
        batch: None,
    };
    report
        .verify(
            &report.commit,
            &report.tree,
            report.qa_run,
            &BTreeMap::from([(ISSUE, BTreeSet::from([CRITERION.into()]))]),
            &trust,
        )
        .unwrap()
}

fn observe(ledger: &mut Defects, run: u64) -> String {
    ledger
        .record(&verified(&report(run, 'a', 'b', Some(defect()))))
        .unwrap()
        .pop()
        .unwrap()
}

fn apply(state: &Snapshot, actor: Actor, command: Command) -> Snapshot {
    decide(
        state,
        &Envelope {
            actor,
            expected: Some(state.version),
            source: format!("{actor:?}"),
            id: format!("qa-defect-{}", state.version),
            command,
            ..fixtures::agree(1)
        },
        &fixtures::policy(),
    )
    .unwrap()
    .state
}

fn approve(proposal: &PendingProposal) -> Snapshot {
    let state = apply(&Snapshot::default(), Actor::Worker, proposal.command());
    assert!(state.issues.is_empty());
    let mut agreement = fixtures::agree(BUG as u32).command;
    if let Command::Agree {
        intent,
        digest,
        proposal: link,
        ..
    } = &mut agreement
    {
        *intent = Intent::from_proposal(&proposal.text).unwrap();
        *digest = hash(intent);
        *link = Some(proposal.key.clone());
    }
    apply(&state, Actor::Dot, agreement)
}

fn extends(a: &str, b: &str) -> Result<bool, String> {
    Ok(a.as_bytes()[0] <= b.as_bytes()[0])
}

fn boot() -> (Defects, String, PendingProposal, Snapshot) {
    let mut ledger = Defects::default();
    let key = observe(&mut ledger, 2);
    let proposal = ledger.proposals(&Snapshot::default()).unwrap().remove(0);
    let state = approve(&proposal);
    (ledger, key, proposal, state)
}

#[test]
fn repeat_and_uncertain_proposal_responses_do_not_create_duplicate_work() {
    let mut ledger = Defects::default();
    let id = observe(&mut ledger, 2);
    assert_eq!(ledger.origin(&id), Some(ISSUE));
    assert_eq!(ledger.origin("missing"), None);
    let empty = Snapshot::default();
    let before = ledger.proposals(&empty).unwrap();
    assert_eq!(observe(&mut ledger, 2), id);
    let mut paraphrase = defect();
    paraphrase.summary = "Incorrect workout on History tap".into();
    paraphrase.observed = "  previous  WORKOUT ".into();
    assert_eq!(
        ledger
            .record(&verified(&report(3, 'c', 'd', Some(paraphrase.clone()))))
            .unwrap(),
        [id.clone()]
    );
    assert_eq!(ledger.proposals(&empty).unwrap(), before);
    let saved = serde_json::to_string(&ledger).unwrap();
    assert_eq!(serde_json::from_str::<Defects>(&saved).unwrap(), ledger);

    assert!(ledger
        .record(&verified(&report(3, 'c', 'd', Some(defect()))))
        .is_err());
    assert!(ledger
        .record(&verified(&report(2, 'a', 'b', Some(defect()))))
        .is_err());
    assert_eq!(serde_json::to_string(&ledger).unwrap(), saved);

    let state = apply(&empty, Actor::Worker, before[0].command());
    assert!(ledger.proposals(&state).unwrap().is_empty());
    let retried = apply(&state, Actor::Worker, before[0].command());
    assert_eq!(state.proposals, retried.proposals);
    assert!(retried.issues.is_empty() && retried.runs.is_empty());

    paraphrase.observed = "App quits".into();
    ledger
        .record(&verified(&report(4, 'c', 'd', Some(paraphrase))))
        .unwrap();
    assert_eq!(ledger.proposals(&retried).unwrap().len(), 1);
    assert_eq!(ledger.entries.len(), 2);
}

#[test]
fn proposal_conflict_and_owner_rejection_never_dispatch_work() {
    let (ledger, _, proposal, _) = boot();
    let mut snapshot = Snapshot::default();
    snapshot.links.insert(proposal.key.clone(), BUG);
    assert!(ledger.proposals(&snapshot).is_err());
    snapshot
        .proposals
        .insert(proposal.key.clone(), "Different proposal".into());
    assert!(ledger.proposals(&snapshot).is_err());

    snapshot.proposals.clear();
    snapshot.links.clear();
    snapshot.rejections.insert(
        "decision".into(),
        Rejection {
            proposal: Some(proposal.key),
            idea: proposal.text,
            rationale: "Existing approved repair".into(),
            decided_on: "2026-12-25".into(),
        },
    );
    assert!(ledger.proposals(&snapshot).unwrap().is_empty());
    assert!(snapshot.issues.is_empty());
}

#[test]
fn proposals_respect_the_existing_port_limit_and_keep_private_reproduction() {
    let mut ledger = Defects::default();
    let mut failure = defect();
    failure.reproduction.push("é".repeat(2100));
    let source = Source {
        commit: sha('a'),
        tree: sha('b'),
        qa_run: 2,
    };
    let id = ledger
        .record_one(ISSUE, CRITERION, &failure, &source, BTreeSet::new())
        .unwrap();
    let p = ledger.proposals(&Snapshot::default()).unwrap().remove(0);
    assert!(p.text.len() <= 4096);
    assert_eq!(ledger.entries[&id].first.report, failure);
    let intent = Intent::from_proposal(&p.text).unwrap();
    assert!(intent.criteria.contains(CRITERION));
    assert!(intent.constraints.contains("QA run 2"));

    let large_criterion = "é".repeat(2100);
    let id = ledger
        .record_one(ISSUE, &large_criterion, &failure, &source, BTreeSet::new())
        .unwrap();
    assert_eq!(ledger.entries[&id].criterion, large_criterion);
    let text = &ledger.entries[&id].proposal;
    assert!(text.len() <= 4096);
    assert!(Intent::from_proposal(text).is_ok());
}

#[test]
fn fix_requires_exact_adoption_and_verified_ancestry() {
    let (mut ledger, key, proposal, state) = boot();
    for (key, bug, commit, tree) in [
        ("unknown", BUG, 'c', 'd'),
        (&key, ISSUE, 'c', 'd'),
        (&key, BUG, 'z', 'd'),
        (&key, BUG, 'c', 'z'),
        (&key, BUG, 'a', 'd'),
    ] {
        assert!(ledger
            .record_fix(key, bug, &sha(commit), &sha(tree), &state, extends)
            .is_err());
    }
    let mut missing = state.clone();
    missing.links.remove(&proposal.key);
    let mut altered = state.clone();
    altered
        .issues
        .get_mut(&BUG)
        .unwrap()
        .intent
        .outcome
        .push_str(" broaden scope");
    let mut digest = state.clone();
    digest.issues.get_mut(&BUG).unwrap().digest = "other".into();
    let mut cancelled = state.clone();
    cancelled.issues.get_mut(&BUG).unwrap().phase = Phase::Cancelled;
    for snapshot in [&missing, &altered, &digest, &cancelled] {
        assert!(ledger
            .record_fix(&key, BUG, &sha('c'), &sha('d'), snapshot, extends)
            .is_err());
    }
    assert!(ledger
        .record_fix(&key, BUG, &sha('c'), &sha('d'), &state, |_, _| Ok(false))
        .is_err());

    ledger
        .record_fix(&key, BUG, &sha('c'), &sha('d'), &state, extends)
        .unwrap();
    ledger
        .record_fix(&key, BUG, &sha('c'), &sha('d'), &state, |_, _| {
            panic!("replay")
        })
        .unwrap();
    assert!(ledger
        .record_fix(&key, BUG, &sha('c'), &sha('e'), &state, extends)
        .is_err());
    assert!(ledger
        .record_fix(&key, BUG, &sha('b'), &sha('e'), &state, extends)
        .is_err());
    ledger
        .record_fix(&key, BUG, &sha('e'), &sha('f'), &state, extends)
        .unwrap();
    assert_eq!(
        ledger.entries[&key].repair.as_ref().unwrap().commit,
        sha('e')
    );
}

#[test]
fn releases_need_current_retest_and_fix_propagation() {
    let (mut ledger, key, _, state) = boot();
    assert!(ledger.record_propagation(&key, &sha('e'), extends).is_err());
    let failed = report(2, 'a', 'b', Some(defect()));
    assert_eq!(ledger.blockers(&verified(&failed)), [key.clone()]);
    ledger
        .record_retest(&verified(&report(3, 'c', 'd', None)), extends)
        .unwrap();
    ledger
        .record_fix(&key, BUG, &sha('c'), &sha('d'), &state, extends)
        .unwrap();
    for (run, commit, tree) in [(2, 'c', 'd'), (3, 'c', 'b'), (3, 'a', 'b')] {
        assert!(ledger
            .record_retest(&verified(&report(run, commit, tree, None)), extends)
            .is_err());
    }
    let passed = report(3, 'c', 'd', None);
    let passed = verified(&passed);
    ledger.record_retest(&passed, extends).unwrap();
    ledger
        .record_retest(&passed, |_, _| panic!("replay"))
        .unwrap();
    assert_eq!(ledger.blockers(&passed), [key.clone()]);
    assert!(ledger.record_propagation(&key, &sha('b'), extends).is_err());
    assert!(ledger.record_propagation(&key, &sha('z'), extends).is_err());
    ledger.record_propagation(&key, &sha('f'), extends).unwrap();
    ledger.record_propagation(&key, &sha('f'), extends).unwrap();
    assert!(ledger.blockers(&passed).is_empty());

    let advanced = report(4, 'e', 'f', None);
    let advanced = verified(&advanced);
    assert_eq!(ledger.blockers(&advanced), [key.clone()]);
    ledger.record_retest(&advanced, extends).unwrap();
    assert!(ledger.blockers(&advanced).is_empty());
    assert!(ledger.record_retest(&passed, extends).is_err());
    assert!(ledger
        .record_fix(&key, BUG, &sha('e'), &sha('f'), &state, extends)
        .is_err());
}

#[test]
fn repeat_failure_reopens_or_updates_the_current_repair() {
    let (mut ledger, key, proposal, state) = boot();
    ledger
        .record_fix(&key, BUG, &sha('c'), &sha('d'), &state, extends)
        .unwrap();
    let pass = report(3, 'c', 'd', None);
    ledger.record_retest(&verified(&pass), extends).unwrap();

    let contradictory = report(3, 'c', 'd', Some(defect()));
    assert!(ledger.record(&verified(&contradictory)).is_err());
    let failed = report(4, 'e', 'f', Some(defect()));
    assert_eq!(ledger.record(&verified(&failed)).unwrap(), [key.clone()]);
    assert!(ledger.proposals(&state).unwrap().is_empty());
    assert!(ledger.entries[&key]
        .repair
        .as_ref()
        .unwrap()
        .retest
        .is_none());
    assert_eq!(ledger.entries[&key].latest.source.qa_run, 4);

    let pass = report(5, 'e', 'f', None);
    ledger.record_retest(&verified(&pass), extends).unwrap();
    ledger.record_propagation(&key, &sha('f'), extends).unwrap();
    let recurrence = report(6, 'f', 'a', Some(defect()));
    assert_eq!(
        ledger.record(&verified(&recurrence)).unwrap(),
        [key.clone()]
    );
    let pending = ledger.proposals(&state).unwrap().remove(0);
    assert_ne!(pending.key, proposal.key);
    assert_eq!(pending.defect, key);
    assert_eq!(ledger.entries[&key].previous_repairs.len(), 1);
    assert!(ledger.entries[&key].repair.is_none());
}

#[test]
fn inconclusive_retest_keeps_the_existing_defect_open() {
    let (mut ledger, key, _, state) = boot();
    ledger
        .record_fix(&key, BUG, &sha('c'), &sha('d'), &state, extends)
        .unwrap();
    ledger.record_propagation(&key, &sha('f'), extends).unwrap();
    let mut unavailable = report(3, 'c', 'd', None);
    unavailable.observations.get_mut(&ISSUE).unwrap().insert(
        CRITERION.into(),
        Observation::Inconclusive {
            reason: "Simulator stopped before History opened".into(),
        },
    );
    let proof = verified(&unavailable);
    assert!(!proof.passed());
    assert!(ledger.record(&proof).unwrap().is_empty());
    ledger.record_retest(&proof, extends).unwrap();
    assert!(!ledger.entries[&key].closed());
    assert!(ledger.proposals(&state).unwrap().is_empty());
}

#[test]
fn first_failed_retest_after_propagation_reopens_once() {
    let (mut ledger, key, old, state) = boot();
    ledger
        .record_fix(&key, BUG, &sha('c'), &sha('d'), &state, extends)
        .unwrap();
    ledger.record_propagation(&key, &sha('f'), extends).unwrap();
    let failed = report(3, 'c', 'd', Some(defect()));
    for _ in 0..2 {
        let proof = verified(&failed);
        ledger.record(&proof).unwrap();
        ledger.record_retest(&proof, extends).unwrap();
        assert!(ledger.awaiting_repair());
        assert_eq!(ledger.entries[&key].previous_repairs.len(), 1);
        let pending = ledger.proposals(&state).unwrap();
        assert_eq!(pending.len(), 1);
        assert_ne!(pending[0].key, old.key);
        assert_eq!(pending[0].defect, key);
        assert!(ledger.linked_repair(&state, BUG).is_none());
    }
}
