use super::*;

type Criteria = BTreeMap<u64, BTreeSet<String>>;
const CRITERION: &str = "history is selectable";

fn setup() -> (Evidence, Criteria, TrustedProof) {
    let commit = "a".repeat(40);
    let tree = "b".repeat(40);
    let artifacts = BTreeSet::from(["c".repeat(64)]);
    let observations = BTreeMap::from([(
        3,
        BTreeMap::from([(
            CRITERION.into(),
            Observation::Passed {
                observation: "Selected a completed workout and saw its working sets".into(),
                artifacts: artifacts.clone(),
            },
        )]),
    )]);
    let criteria = BTreeMap::from([(3, BTreeSet::from([CRITERION.into()]))]);
    (
        Evidence {
            commit: commit.clone(),
            tree: tree.clone(),
            qa_run: 17,
            observations,
        },
        criteria,
        TrustedProof {
            commit,
            tree,
            qa_run: 17,
            checks_passed: true,
            artifacts,
            product_failures: BTreeSet::new(),
            batch: None,
        },
    )
}

fn finding() -> Defect {
    Defect {
        summary: "History opens the wrong workout".into(),
        expected: "Selected workout and working sets".into(),
        observed: "The previous workout appears".into(),
        reproduction: vec![
            "Seed two completed workouts".into(),
            "Open the newest workout in History".into(),
        ],
    }
}

fn verify<'a>(
    evidence: &'a Evidence,
    criteria: &Criteria,
    trust: &TrustedProof,
) -> Result<VerifiedEvidence<'a>, String> {
    evidence.verify(&"a".repeat(40), &"b".repeat(40), 17, criteria, trust)
}

fn observation(evidence: &mut Evidence) -> &mut Observation {
    evidence
        .observations
        .get_mut(&3)
        .unwrap()
        .get_mut(CRITERION)
        .unwrap()
}

#[test]
fn complete_evidence_binds_the_candidate_to_the_host_observation() {
    let (evidence, criteria, mut trust) = setup();
    let proof = verify(&evidence, &criteria, &trust).unwrap();
    assert_eq!(
        (proof.commit(), proof.tree(), proof.qa_run()),
        (evidence.commit.as_str(), evidence.tree.as_str(), 17),
    );
    assert!(proof.passed());
    assert!(proof.criterion_passed(3, CRITERION));
    assert!(!proof.criterion_passed(4, CRITERION));
    assert!(!proof.criterion_passed(3, "history"));
    assert_eq!(proof.defects().count(), 0);
    let digest = proof.digest();
    assert_eq!(digest.len(), 64);
    let decoded = serde_json::from_str(&serde_json::to_string(&evidence).unwrap()).unwrap();
    assert_eq!(
        verify(&decoded, &criteria, &trust).unwrap().digest(),
        digest
    );

    trust.checks_passed = false;
    let proof = verify(&evidence, &criteria, &trust).unwrap();
    assert!(proof.criterion_passed(3, CRITERION));
    assert!(!proof.passed());
    assert_ne!(proof.digest(), digest);
}

#[test]
fn rejects_report_and_host_proof_for_stale_commit_tree_or_turn() {
    let (original, criteria, trusted) = setup();
    for (commit, tree, qa_run) in [
        ("d".repeat(40), original.tree.clone(), 17),
        (original.commit.clone(), "e".repeat(40), 17),
        (original.commit.clone(), original.tree.clone(), 18),
    ] {
        let mut evidence = original.clone();
        evidence.commit = commit.clone();
        evidence.tree = tree.clone();
        evidence.qa_run = qa_run;
        assert!(verify(&evidence, &criteria, &trusted).is_err());

        let mut trust = trusted.clone();
        trust.commit = commit;
        trust.tree = tree;
        trust.qa_run = qa_run;
        assert!(verify(&original, &criteria, &trust).is_err());
    }

    for (commit, tree, run) in [
        ("not-a-sha".into(), original.tree.clone(), 17),
        (original.commit.clone(), "B".repeat(40), 17),
        (original.commit.clone(), original.tree.clone(), 0),
    ] {
        let evidence = Evidence {
            commit: commit.clone(),
            tree: tree.clone(),
            qa_run: run,
            ..original.clone()
        };
        let trust = TrustedProof {
            commit: commit.clone(),
            tree: tree.clone(),
            qa_run: run,
            ..trusted.clone()
        };
        assert!(evidence
            .verify(&commit, &tree, run, &criteria, &trust)
            .is_err());
    }
}

#[test]
fn rejects_missing_extra_and_empty_criteria() {
    let (mut evidence, mut criteria, trust) = setup();
    criteria.get_mut(&3).unwrap().insert("can go back".into());
    assert!(verify(&evidence, &criteria, &trust).is_err());
    let observed = evidence.observations.remove(&3).unwrap();
    evidence.observations.insert(4, observed.clone());
    assert!(verify(&evidence, &criteria, &trust).is_err());
    evidence.observations.insert(3, observed);
    assert!(verify(&evidence, &criteria, &trust).is_err());

    for (issue, names) in [
        (0, BTreeSet::from(["one".into()])),
        (3, BTreeSet::new()),
        (3, BTreeSet::from([" ".into()])),
    ] {
        let criteria = BTreeMap::from([(issue, names)]);
        assert!(verify(&evidence, &criteria, &trust).is_err());
    }
    assert!(verify(&evidence, &BTreeMap::new(), &trust).is_err());

    let (mut evidence, criteria, trust) = setup();
    let extra = observation(&mut evidence).clone();
    evidence
        .observations
        .get_mut(&3)
        .unwrap()
        .insert("unassigned".into(), extra);
    assert!(verify(&evidence, &criteria, &trust).is_err());
}

#[test]
fn rejects_blank_pass_and_untrusted_or_malformed_artifact_references() {
    let (mut evidence, criteria, mut trust) = setup();
    for text in [" ", " n/a "] {
        *observation(&mut evidence) = Observation::Passed {
            observation: text.into(),
            artifacts: trust.artifacts.clone(),
        };
        assert!(verify(&evidence, &criteria, &trust).is_err());
    }

    for artifacts in [
        BTreeSet::new(),
        BTreeSet::from(["f".repeat(64)]),
        BTreeSet::from(["/private/path".into()]),
    ] {
        *observation(&mut evidence) = Observation::Passed {
            observation: "Verified the selected item".into(),
            artifacts,
        };
        assert!(verify(&evidence, &criteria, &trust).is_err());
    }
    trust.artifacts.insert("/private/path".into());
    assert!(verify(&evidence, &criteria, &trust).is_err());
}

#[test]
fn failed_criteria_provide_defects_without_passing_the_candidate() {
    let (mut evidence, criteria, trust) = setup();
    let defect = finding();
    *observation(&mut evidence) = Observation::Failed {
        defect: defect.clone(),
        artifacts: trust.artifacts.clone(),
    };
    let proof = verify(&evidence, &criteria, &trust).unwrap();
    assert!(!proof.passed());
    assert!(!proof.criterion_passed(3, CRITERION));
    assert_eq!(
        proof.defects().collect::<Vec<_>>(),
        [(3, CRITERION, &defect, &trust.artifacts)],
    );

    for incomplete in [
        Defect {
            summary: String::new(),
            ..defect.clone()
        },
        Defect {
            expected: String::new(),
            ..defect.clone()
        },
        Defect {
            observed: " ".into(),
            ..defect.clone()
        },
        Defect {
            observed: defect.expected.clone(),
            ..defect.clone()
        },
        Defect {
            reproduction: Vec::new(),
            ..defect.clone()
        },
        Defect {
            reproduction: vec![" ".into()],
            ..defect.clone()
        },
    ] {
        *observation(&mut evidence) = Observation::Failed {
            defect: incomplete,
            artifacts: trust.artifacts.clone(),
        };
        assert!(verify(&evidence, &criteria, &trust).is_err());
    }
    *observation(&mut evidence) = Observation::Failed {
        defect,
        artifacts: BTreeSet::new(),
    };
    assert!(verify(&evidence, &criteria, &trust).is_err());
}

#[test]
fn distinguishes_inconclusive_outcomes_without_creating_bugs() {
    let (mut evidence, criteria, trust) = setup();
    *observation(&mut evidence) = Observation::Inconclusive {
        reason: "Simulator disconnected after startup".into(),
    };
    let proof = verify(&evidence, &criteria, &trust).unwrap();
    assert!(!proof.passed());
    assert_eq!(proof.defects().count(), 0);
    *observation(&mut evidence) = Observation::Inconclusive {
        reason: "  ".into(),
    };
    assert!(verify(&evidence, &criteria, &trust).is_err());
}

#[test]
fn worker_report_uses_explicit_status_and_rejects_asserted_host_proof() {
    let (original, criteria, trust) = setup();
    let mut json = serde_json::to_value(original).unwrap();
    assert_eq!(json["observations"]["3"][CRITERION]["status"], "passed");
    let evidence = serde_json::from_value(json.clone()).unwrap();
    assert!(verify(&evidence, &criteria, &trust).unwrap().passed());
    json["checks_passed"] = serde_json::json!(true);
    assert!(serde_json::from_value::<Evidence>(json.clone()).is_err());
    json.as_object_mut().unwrap().remove("checks_passed");
    json["observations"]["3"][CRITERION]["status"] = serde_json::json!("unknown");
    assert!(serde_json::from_value::<Evidence>(json).is_err());
}

#[test]
fn rejects_contradictory_duplicate_issue_or_criterion() {
    let (report, _, _) = setup();
    let json = serde_json::to_string(&report).unwrap();
    let prefix = format!(
        r#"{{"commit":"{}","tree":"{}","qa_run":17,"observations":"#,
        report.commit, report.tree
    );
    let inconclusive = r#"{"status":"inconclusive","reason":"Not tested"}"#;
    let observation = serde_json::to_string(&report.observations[&3][CRITERION]).unwrap();
    let duplicate_criterion = format!(
        r#"{prefix}{{"3":{{"{CRITERION}":{inconclusive},"{CRITERION}":{observation}}}}}}}"#
    );
    let duplicate_issue = format!(
        r#"{prefix}{{"3":{{"{CRITERION}":{inconclusive}}},"3":{{"{CRITERION}":{observation}}}}}}}"#
    );
    assert!(serde_json::from_str::<Evidence>(&json).is_ok());
    let invalid = format!("{prefix}[]}}");
    assert!(serde_json::from_str::<Evidence>(&invalid)
        .unwrap_err()
        .to_string()
        .contains("unique QA observations"));
    for duplicate in [duplicate_criterion, duplicate_issue] {
        assert!(serde_json::from_str::<serde_json::Value>(&duplicate).is_ok());
        assert!(serde_json::from_str::<Evidence>(&duplicate)
            .unwrap_err()
            .to_string()
            .contains("duplicate QA observation"));
    }
}

#[test]
fn product_failure_receipt_supports_only_a_defect_for_its_own_criterion() {
    let (mut evidence, criteria, mut trust) = setup();
    trust.product_failures = BTreeSet::from([product_scope(3, CRITERION)]);
    assert!(
        verify(&evidence, &criteria, &trust).is_err(),
        "failed script cannot supply a pass"
    );
    *observation(&mut evidence) = Observation::Failed {
        defect: finding(),
        artifacts: trust.artifacts.clone(),
    };
    let verified = verify(&evidence, &criteria, &trust).unwrap();
    assert!(!verified.passed());
    assert_eq!(verified.defects().count(), 1);
    trust.product_failures = BTreeSet::from([product_scope(4, CRITERION)]);
    assert!(
        verify(&evidence, &criteria, &trust).is_err(),
        "another issue cannot borrow the receipt"
    );
    trust.product_failures = BTreeSet::from([product_scope(3, "another criterion")]);
    assert!(
        verify(&evidence, &criteria, &trust).is_err(),
        "another criterion cannot borrow the receipt"
    );
    *observation(&mut evidence) = Observation::Inconclusive {
        reason: "failure not identified for this criterion".into(),
    };
    assert!(verify(&evidence, &criteria, &trust)
        .unwrap()
        .defects()
        .next()
        .is_none());
}

#[test]
fn batched_candidate_cannot_share_artifacts_or_pass_failed_features() {
    use crate::factory::vm::proof::CandidateArtifacts;

    let (mut evidence, mut criteria, mut trust) = setup();
    let original_pass = evidence.observations[&3][CRITERION].clone();
    let first = "d".repeat(64);
    let second = "e".repeat(64);
    *observation(&mut evidence) = Observation::Passed {
        observation: "The selected history opened".into(),
        artifacts: BTreeSet::from([first.clone()]),
    };
    criteria.insert(4, BTreeSet::from([CRITERION.into()]));
    evidence.observations.insert(
        4,
        BTreeMap::from([(
            CRITERION.into(),
            Observation::Failed {
                defect: finding(),
                artifacts: BTreeSet::from([second.clone()]),
            },
        )]),
    );
    let receipt = BatchArtifacts {
        receipt_digest: "1".repeat(64),
        manifest_digest: "2".repeat(64),
        cases: BTreeMap::from([
            (
                3,
                CandidateArtifacts {
                    digests: BTreeSet::from([first.clone()]),
                    product_failures: BTreeSet::new(),
                },
            ),
            (
                4,
                CandidateArtifacts {
                    digests: BTreeSet::from([second.clone()]),
                    product_failures: BTreeSet::from([product_scope(4, CRITERION)]),
                },
            ),
        ]),
    };
    trust.batch = Some(receipt.clone());
    assert_eq!(
        trust.warm_manifest_digest(),
        Some(receipt.manifest_digest.as_str())
    );
    assert_eq!(trust.passed_for_issue(3), Some(true));
    assert_eq!(trust.passed_for_issue(4), Some(false));
    assert_eq!(trust.passed_for_issue(5), None);
    let proof = verify(&evidence, &criteria, &trust).unwrap();
    assert!(proof.criterion_passed(3, CRITERION));
    assert!(!proof.passed());
    assert_eq!(proof.defects().next().unwrap().0, 4);

    let digest = proof.digest();
    trust.batch.as_mut().unwrap().receipt_digest = "3".repeat(64);
    assert_ne!(
        digest,
        verify(&evidence, &criteria, &trust).unwrap().digest()
    );
    let mut crossed = evidence.clone();
    *observation(&mut crossed) = Observation::Passed {
        observation: "The selected history opened".into(),
        artifacts: BTreeSet::from([second.clone()]),
    };
    assert!(verify(&crossed, &criteria, &trust).is_err());

    let mut false_pass = evidence.clone();
    false_pass.observations.get_mut(&4).unwrap().insert(
        CRITERION.into(),
        Observation::Passed {
            observation: "Wrongly classified".into(),
            artifacts: BTreeSet::from([second.clone()]),
        },
    );
    assert!(verify(&false_pass, &criteria, &trust).is_err());
    *observation(&mut evidence) = original_pass;
    assert!(
        verify(&evidence, &criteria, &trust).is_err(),
        "legacy proofs cannot fill a warm case"
    );
    trust.batch.as_mut().unwrap().cases.remove(&4);
    assert!(verify(&false_pass, &criteria, &trust).is_err());
}
