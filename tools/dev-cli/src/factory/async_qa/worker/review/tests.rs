use super::*;
use crate::factory::async_qa::worker::tests::{batch, private_jobs, source};

#[test]
fn review_only_exposes_authenticated_criterion_evidence() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let repo = root.join("repo");
    fs::create_dir(&repo).unwrap();
    let (commit, tree) = source(&repo);
    let jobs = private_jobs(&root);
    let prepared = prepare_batch(batch(commit.clone(), tree.clone()), &repo, &jobs).unwrap();
    let inconclusive = Observation::Inconclusive {
        reason: "Reached the first frame. Waiting for scripted evidence.".into(),
    };
    let exploration = Evidence {
        commit: commit.clone(),
        tree: tree.clone(),
        qa_run: 55,
        observations: BTreeMap::from([
            (
                701,
                BTreeMap::from([
                    ("opens history".into(), inconclusive.clone()),
                    ("preserves filters".into(), inconclusive.clone()),
                ]),
            ),
            (
                702,
                BTreeMap::from([("opens camera fallback".into(), inconclusive)]),
            ),
        ]),
    };
    let digest = "a".repeat(64);
    let proof = TrustedProof {
        commit,
        tree,
        qa_run: 55,
        checks_passed: true,
        product_failures: BTreeSet::new(),
        batch: None,
        artifacts: BTreeSet::from([digest.clone()]),
    };
    let receipt = CriterionReceipt {
        observed: "History opened after selecting the workout".into(),
        artifacts: BTreeSet::from([digest.clone()]),
        supports_pass: true,
    };
    let receipts = BTreeMap::from([(701, BTreeMap::from([("opens history".into(), receipt)]))]);
    let review = prepared
        .review(&exploration, &proof, receipts.clone())
        .unwrap();
    assert_eq!(review.source, prepared.source);
    assert!(review.prompt.contains(&digest));
    let validators =
        &review.schema["properties"]["observations"]["properties"]["701"]["properties"];
    assert!(validators["opens history"]["anyOf"].is_array());
    assert!(validators["preserves filters"]["anyOf"].is_null());
    let mut result = exploration.clone();
    let passed = Observation::Passed {
        observation: "History opened".into(),
        artifacts: BTreeSet::from([digest]),
    };
    result
        .observations
        .get_mut(&701)
        .unwrap()
        .insert("opens history".into(), passed.clone());
    review.verify_scope(&result).unwrap();
    let mut failures = receipts.clone();
    failures
        .get_mut(&701)
        .unwrap()
        .get_mut("opens history")
        .unwrap()
        .supports_pass = false;
    let failures = prepared.review(&exploration, &proof, failures).unwrap();
    assert!(failures.verify_scope(&result).is_err());
    result
        .observations
        .get_mut(&701)
        .unwrap()
        .insert("preserves filters".into(), passed);
    assert!(review.verify_scope(&result).is_err());

    let mut unscoped = proof.clone();
    unscoped.artifacts.clear();
    assert!(prepared
        .review(&exploration, &unscoped, receipts.clone())
        .is_err());
    unscoped.qa_run = 54;
    assert!(prepared.review(&exploration, &unscoped, receipts).is_err());
}
