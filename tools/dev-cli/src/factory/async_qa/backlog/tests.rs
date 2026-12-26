use super::*;

fn oid(value: u64) -> String {
    format!("{value:040x}")
}

fn baseline() -> Baseline {
    Baseline {
        head: oid(1),
        main: oid(900),
        tree: oid(1001),
        evidence_digest: "a".repeat(64),
    }
}

fn obligation(issue: u64, merged_at: u64) -> Obligation {
    let intent = Intent {
        artifact: None,
        outcome: format!("Expected behavior for issue {issue}"),
        constraints: "Preserve existing behavior".into(),
        criteria: BTreeSet::from([
            "Open and render".into(),
            "Preserve state on relaunch".into(),
        ]),
    };
    Obligation {
        issue,
        intent_digest: hash(&intent),
        intent,
        paths: BTreeSet::from(["ios/BradOS".into()]),
        implementation_head: oid(3000 + issue),
        merged_at,
    }
}

fn commit(number: u64, issues: &[u64], merged_at: u64) -> Commit {
    Commit {
        oid: oid(number),
        first_parent: oid(number - 1),
        tree: oid(1000 + number),
        obligations: issues
            .iter()
            .map(|&issue| obligation(issue, merged_at))
            .collect(),
    }
}

fn begin() -> Backlog {
    Backlog::from_baseline(baseline()).unwrap()
}

fn landed(candidate: &Candidate, main: u64) -> Promotion {
    Promotion {
        candidate_id: candidate.id(),
        previous_main: candidate.main.clone(),
        head: oid(main),
        tree: candidate.tree.clone(),
        parents: vec![candidate.main.clone(), candidate.head.clone()],
        evidence_digest: "b".repeat(64),
    }
}

fn restart(state: &Backlog) -> Backlog {
    serde_json::from_slice(&serde_json::to_vec(state).unwrap()).unwrap()
}

#[test]
fn baseline_needs_exact_identity_and_evidence() {
    let mut baseline = baseline();
    for bad in ["missing".into(), "g".repeat(64)] {
        baseline.evidence_digest = bad;
        assert!(Backlog::from_baseline(baseline.clone()).is_err());
    }
    baseline.evidence_digest = "a".repeat(64);
    baseline.main = "main".into();
    assert!(Backlog::from_baseline(baseline).is_err());
    let mut state = begin();
    assert_eq!(state.integration_base(), oid(1));
    assert_eq!(state.integration_tip(), oid(1));
    assert_eq!(state.main(), oid(900));
    assert_eq!(state.pending_features(), 0);
    assert_eq!(state.pending_commits(), 0);
    assert_eq!(state.oldest_pending_at(), None);
    assert!(state.active().is_none());
    assert!(state.plan(800).unwrap().is_none());
}

#[test]
fn first_parent_batches_preserve_cap_maintenance_order_and_replay() {
    let mut state = begin();
    let initial = [
        commit(2, &[], 10),
        commit(3, &[15, 11], 12),
        commit(4, &[14, 12], 13),
        commit(5, &[13], 14),
        commit(6, &[], 15),
        commit(7, &[16], 16),
    ];
    state.ingest(&initial[..3]).unwrap();
    state.ingest(&initial[1..]).unwrap();
    assert_eq!(state.pending_features(), 6);
    assert_eq!(state.pending_commits(), 6);
    assert_eq!(state.oldest_pending_at(), Some(12));
    let candidate = state.plan(17).unwrap().unwrap().clone();
    assert_eq!(candidate.base, oid(1));
    assert_eq!(candidate.main, oid(900));
    assert_eq!(candidate.head, oid(6));
    assert_eq!(candidate.tree, oid(1006));
    assert_eq!(candidate.source(), oid(6));
    assert_eq!(candidate.revision, 1);
    assert_eq!(candidate.commits, initial[..5]);
    assert_eq!(
        candidate
            .obligations()
            .map(|item| item.issue)
            .collect::<Vec<_>>(),
        [15, 11, 14, 12, 13]
    );
    assert_eq!(state.queued(), &initial[5..]);
    let elapsed = commit(8, &[17], 600);
    state.ingest(std::slice::from_ref(&elapsed)).unwrap();
    assert_eq!(state.queued(), [initial[5].clone(), elapsed]);
    let mut recovered = restart(&state);
    recovered.ingest(&initial).unwrap();
    assert_eq!(recovered, state);
    assert_eq!(recovered.plan(1_000).unwrap(), Some(&candidate));

    let receipt = landed(&candidate, 901);
    recovered.confirm_promotion(&receipt).unwrap();
    recovered.confirm_promotion(&receipt).unwrap();
    let mut conflicting = receipt.clone();
    conflicting.head = oid(902);
    assert!(recovered.confirm_promotion(&conflicting).is_err());
    assert_eq!(recovered.main(), oid(901));
    assert_eq!(recovered.integration_base(), oid(6));
    assert_eq!(recovered.integration_tip(), oid(8));
    assert_eq!(recovered.pending_features(), 2);
    assert_eq!(recovered.pending_commits(), 2);
    assert!(recovered.active().is_none());
    assert!(recovered.plan(615).unwrap().is_none());
    let next = recovered.plan(616).unwrap().unwrap();
    assert_eq!(next.head, oid(8));
    assert_eq!(next.main, oid(901));
}

#[test]
fn respects_deadline_and_preserves_indivisible_merges() {
    let mut state = begin();
    state.ingest(&[commit(2, &[], 1)]).unwrap();
    assert!(state.plan(999).unwrap().is_none());
    state.ingest(&[commit(3, &[1, 2, 3, 4], 1_000)]).unwrap();
    assert!(state.plan(999).is_err());
    assert!(state.plan(1_599).unwrap().is_none());
    state.ingest(&[commit(4, &[5, 6], 1_599)]).unwrap();
    let candidate = state.plan(1_599).unwrap().unwrap();
    assert_eq!(candidate.source(), oid(3));
    assert_eq!(candidate.commits.len(), 2);
    assert_eq!(candidate.obligations().count(), 4);
}

#[test]
fn malformed_or_conflicting_input_cannot_partially_advance_history() {
    let mut state = begin();
    let first = commit(2, &[9], 2);
    state.ingest(std::slice::from_ref(&first)).unwrap();
    let saved = state.clone();
    let mut changed = first.clone();
    changed.obligations[0].merged_at += 1;
    let mut rewrite = commit(3, &[], 3);
    rewrite.first_parent = oid(1);
    let mut malformed_tree = commit(3, &[], 3);
    malformed_tree.tree = "unknown".into();
    let mut intent_mismatch = commit(4, &[10], 4);
    intent_mismatch.obligations[0].intent.constraints.clear();
    let mut missing_criterion = commit(4, &[10], 4);
    missing_criterion.obligations[0].intent.criteria = BTreeSet::from(["  ".into()]);
    missing_criterion.obligations[0].intent_digest = hash(&missing_criterion.obligations[0].intent);
    for invalid in [
        vec![commit(1, &[], 1)],
        vec![first.clone(), first],
        vec![changed],
        vec![rewrite],
        vec![malformed_tree],
        vec![commit(3, &[9], 3)],
        vec![commit(3, &[1, 2, 3, 4, 5, 6], 3)],
        vec![commit(3, &[0], 3)],
        vec![commit(3, &[10], 0)],
        vec![commit(3, &[], 3), intent_mismatch],
        vec![commit(3, &[], 3), missing_criterion],
        vec![commit(3, &[], 3), commit(5, &[], 5)],
    ] {
        assert!(state.ingest(&invalid).is_err(), "{invalid:?}");
        assert_eq!(state, saved);
    }
}

#[test]
fn promotion_checks_active_candidate_and_exact_main_result() {
    let mut state = begin();
    state.ingest(&[commit(2, &[1], 10)]).unwrap();
    let draft = state.plan(610).unwrap().unwrap().clone();
    let mut direct = landed(&draft, 2);
    direct.parents = vec![oid(1)];
    assert!(begin().confirm_promotion(&direct).is_err());
    let success = landed(&draft, 901);
    let mut defects = Vec::new();
    let mut edit = success.clone();
    edit.previous_main = oid(902);
    defects.push(edit);
    let mut edit = success.clone();
    edit.tree = oid(999);
    defects.push(edit);
    let mut edit = success.clone();
    edit.parents.reverse();
    defects.push(edit);
    let mut edit = success.clone();
    edit.evidence_digest.clear();
    defects.push(edit);
    let mut edit = success.clone();
    edit.head = draft.main.clone();
    defects.push(edit);
    let mut edit = success.clone();
    edit.candidate_id = "stale".into();
    defects.push(edit);
    for invalid in defects {
        assert!(state.confirm_promotion(&invalid).is_err());
        assert_eq!(state.active(), Some(&draft));
    }
    state.confirm_promotion(&direct).unwrap();
    assert_eq!(state.main(), draft.head);
}

#[test]
fn carrier_requires_ordered_parents_and_identical_tree() {
    let mut state = begin();
    state.ingest(&[commit(2, &[1], 10)]).unwrap();
    let draft = state.plan(610).unwrap().unwrap().clone();
    let carrier = Carrier {
        head: oid(901),
        tree: draft.tree.clone(),
        parents: vec![draft.main.clone(), draft.head.clone()],
    };
    let mut bad = carrier.clone();
    bad.parents.reverse();
    assert!(state.attach_carrier(&draft.id(), bad).is_err());
    let mut bad = carrier.clone();
    bad.tree = oid(444);
    assert!(state.attach_carrier(&draft.id(), bad).is_err());
    let qualified = state
        .attach_carrier(&draft.id(), carrier.clone())
        .unwrap()
        .clone();
    assert_eq!(qualified.source(), draft.source());
    assert_eq!(qualified.tree, draft.tree);
    assert_eq!(qualified.head, carrier.head);
    assert_eq!(qualified.revision, 2);
    assert_eq!(qualified.carrier, Some(carrier.clone()));
    assert_ne!(qualified.id(), draft.id());
    assert!(state.attach_carrier(&qualified.id(), carrier).is_err());
    assert!(state.confirm_promotion(&landed(&draft, 902)).is_err());
    state.confirm_promotion(&landed(&qualified, 902)).unwrap();
}

#[test]
fn certified_fix_carries_until_its_forward_merge_is_covered() {
    let mut state = begin();
    state.ingest(&[commit(2, &[1], 10)]).unwrap();
    let original = state.plan(610).unwrap().unwrap().clone();
    let mut late: Vec<_> = (3..=8).map(|i| commit(i, &[i - 1], 611)).collect();
    late.extend([commit(9, &[], 612), commit(10, &[], 613)]);
    state.ingest(&late).unwrap();

    let repair = Repair {
        issue: 1,
        head: oid(800),
        first_parent: original.head.clone(),
        tree: oid(1800),
        defect_digest: "d".repeat(64),
        forward_integration: oid(9),
    };
    assert!(begin().revise(&original.id(), repair.clone()).is_err());
    let mut unpropagated = repair.clone();
    unpropagated.forward_integration = oid(11);
    assert!(state.revise(&original.id(), unpropagated).is_err());
    let mut unrelated = repair.clone();
    unrelated.issue = 999;
    assert!(state.revise(&original.id(), unrelated).is_err());
    let corrected = state
        .revise(&original.id(), repair.clone())
        .unwrap()
        .clone();
    assert!(state.revise(&original.id(), repair).is_err());
    let latest_repair = Repair {
        head: oid(801),
        first_parent: corrected.head.clone(),
        tree: oid(1801),
        forward_integration: oid(10),
        ..corrected.repairs[0].clone()
    };
    let corrected = state
        .revise(&corrected.id(), latest_repair.clone())
        .unwrap()
        .clone();
    assert_eq!(corrected.source(), original.source());
    assert_eq!(corrected.revision, 3);
    assert_eq!(corrected.repairs.len(), 2);
    assert!(state.confirm_promotion(&landed(&original, 901)).is_err());
    state.confirm_promotion(&landed(&corrected, 901)).unwrap();

    let mut state = restart(&state);
    let next = state.plan(613).unwrap().unwrap().clone();
    assert_eq!(next.source(), oid(7));
    assert_eq!(next.obligations().count(), 5);
    assert_eq!(next.missing_carries().collect::<Vec<_>>(), [&latest_repair]);
    assert!(state.confirm_promotion(&landed(&next, 902)).is_err());
    assert!(state
        .attach_carrier(
            &next.id(),
            Carrier {
                head: oid(802),
                tree: next.tree.clone(),
                parents: vec![next.main.clone(), next.head.clone()],
            }
        )
        .is_err());
    let arbitrary = Repair {
        head: oid(803),
        first_parent: next.head.clone(),
        tree: oid(1803),
        ..latest_repair.clone()
    };
    assert!(state.revise(&next.id(), arbitrary).is_err());
    let carrier = Carrier {
        head: oid(803),
        tree: oid(1803),
        parents: vec![next.main.clone(), next.head.clone()],
    };
    assert!(state
        .attach_carried(&next.id(), carrier.clone(), BTreeSet::new())
        .is_err());
    assert!(state
        .attach_carried(
            &next.id(),
            carrier.clone(),
            BTreeSet::from(["unrelated".into()])
        )
        .is_err());
    let corrected_next = state
        .attach_carried(
            &next.id(),
            carrier.clone(),
            BTreeSet::from([latest_repair.defect_digest]),
        )
        .unwrap()
        .clone();
    assert_ne!(corrected_next.id(), next.id());
    assert_eq!(corrected_next.source(), next.source());
    assert_eq!(corrected_next.head, carrier.head);
    assert_eq!(corrected_next.tree, carrier.tree);
    assert_eq!(corrected_next.missing_carries().count(), 0);
    state
        .confirm_promotion(&landed(&corrected_next, 902))
        .unwrap();
    let includes_fix = state.plan(1_211).unwrap().unwrap().clone();
    assert_eq!(includes_fix.source(), oid(10));
    assert!(includes_fix.required_carry.is_empty());
    state
        .confirm_promotion(&landed(&includes_fix, 903))
        .unwrap();
    assert!(state.unpropagated.is_empty());
}

#[test]
fn revision_counter_exhaustion_is_refused() {
    assert!(next_revision(u64::MAX).is_err());
}

#[test]
fn drift_requalification_keeps_exact_prefix_and_only_carries_trusted_ancestry() {
    let mut state = begin();
    state.ingest(&[commit(2, &[1], 10)]).unwrap();
    let captured = state.plan(610).unwrap().unwrap().clone();
    let new_main = oid(902);
    let carrier = Carrier {
        head: oid(903),
        tree: oid(1903),
        parents: vec![new_main.clone(), captured.head.clone()],
    };
    let id = captured.id();
    assert!(state
        .attach_preserved_main(&id, carrier.clone(), BTreeSet::new())
        .is_err());
    let mut wrong = carrier.clone();
    wrong.parents.reverse();
    assert!(state
        .requalify_main(&id, &captured.main, &new_main, wrong, BTreeSet::new())
        .is_err());
    assert!(state
        .requalify_main(
            "a stale id",
            &captured.main,
            &new_main,
            carrier.clone(),
            BTreeSet::new()
        )
        .is_err());
    assert!(state
        .requalify_main(
            &id,
            &captured.main,
            &new_main,
            carrier.clone(),
            BTreeSet::from(["unexpected".into()])
        )
        .is_err());
    let rebuilt = state
        .requalify_main(&id, &captured.main, &new_main, carrier, BTreeSet::new())
        .unwrap()
        .clone();
    assert_eq!(rebuilt.source(), captured.source());
    assert_eq!(rebuilt.commits, captured.commits);
    assert_eq!(rebuilt.main, new_main);
    assert!(state.preserves_main());
    assert_eq!(restart(&state), state);
    assert!(state.confirm_promotion(&landed(&captured, 904)).is_err());
    state.confirm_promotion(&landed(&rebuilt, 904)).unwrap();
    assert_eq!(state.main(), oid(904));
    assert_eq!(state.integration_base(), captured.source());
    assert!(state.preserves_main());
}
