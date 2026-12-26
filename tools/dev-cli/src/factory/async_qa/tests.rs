use super::*;
use crate::factory::{fixtures, hash};
use backlog::{Commit, Obligation};
use evidence::Observation;

pub(super) fn private() -> tempfile::TempDir {
    use std::os::unix::fs::PermissionsExt;
    tempfile::Builder::new()
        .permissions(PermissionsExt::from_mode(0o700))
        .tempdir_in(std::env::temp_dir().canonicalize().unwrap())
        .unwrap()
}
fn oid(n: u64) -> String {
    format!("{n:040x}")
}
pub(super) fn feature(n: u64) -> Commit {
    let intent = fixtures::intent();
    Commit {
        oid: oid(n),
        first_parent: oid(n - 1),
        tree: oid(n + 100),
        obligations: vec![Obligation {
            issue: n,
            intent_digest: hash(&intent),
            intent,
            paths: BTreeSet::from(["src/filter.swift".into()]),
            implementation_head: oid(n + 200),
            merged_at: n,
        }],
    }
}
pub(super) fn new() -> Coordinator {
    Coordinator::new(Baseline {
        head: oid(1),
        main: oid(1),
        tree: oid(101),
        evidence_digest: "a".repeat(64),
    })
    .unwrap()
}
pub(super) fn evidence(c: &Candidate, run: u64) -> (Evidence, TrustedProof) {
    let digest = "e".repeat(64);
    let observations = c
        .obligations()
        .map(|o| {
            (
                o.issue,
                o.intent
                    .criteria
                    .iter()
                    .map(|criterion| {
                        (
                            criterion.clone(),
                            Observation::Passed {
                                observation: "Correct filtered history at midnight".into(),
                                artifacts: BTreeSet::from([digest.clone()]),
                            },
                        )
                    })
                    .collect(),
            )
        })
        .collect();
    (
        Evidence {
            commit: c.head.clone(),
            tree: c.tree.clone(),
            qa_run: run,
            observations,
        },
        TrustedProof {
            commit: c.head.clone(),
            tree: c.tree.clone(),
            qa_run: run,
            checks_passed: true,
            artifacts: BTreeSet::from([digest]),
            product_failures: BTreeSet::new(),
            batch: None,
        },
    )
}
#[test]
fn durable_batch_keeps_new_merges_separate_and_rejects_stale_workers() {
    let dir = private();
    let root = dir.path().canonicalize().unwrap();
    let (c, run) = journal::transact(&root, |_: Option<Coordinator>| {
        let mut qa = new();
        assert!(qa.claim().is_err());
        qa.enqueue(&(2..=6).map(feature).collect::<Vec<_>>(), 7)?;
        let assigned = qa.claim()?;
        Ok((qa, assigned))
    })
    .unwrap();
    let mut qa: Coordinator = journal::read(&root).unwrap().unwrap();
    assert_eq!(c.obligations().count(), 5);
    assert!(qa.claim().is_err());
    qa.enqueue(&[feature(7)], 9).unwrap();
    let (mut report, mut trusted) = evidence(&c, run);
    report.tree = oid(999);
    assert!(qa.finish(&report, &trusted, |_, _| Ok(true)).is_err());
    report.tree = c.tree.clone();
    trusted.artifacts.clear();
    assert!(qa.finish(&report, &trusted, |_, _| Ok(true)).is_err());
    assert!(qa.retire(run + 1).is_err());
    qa.retire(run).unwrap();
    let (_, next) = qa.claim().unwrap();
    assert_ne!(run, next);
    let (old, prior) = evidence(&c, run);
    assert!(qa.finish(&old, &prior, |_, _| Ok(true)).is_err());
    let (mut report, trusted) = evidence(&c, next);
    let criterion = report
        .observations
        .get_mut(&2)
        .unwrap()
        .get_mut("inclusive")
        .unwrap();
    *criterion = Observation::Inconclusive {
        reason: "Simulator unavailable".into(),
    };
    qa.finish(&report, &trusted, |_, _| Ok(true)).unwrap();
    assert!(!qa.cleared());
    let (_, last) = qa.claim().unwrap();
    let (report, trusted) = evidence(&c, last);
    qa.finish(&report, &trusted, |_, _| Ok(true)).unwrap();
    assert!(qa.cleared());
    assert!(qa.claim().is_err());
    let mut promotion = backlog::Promotion {
        candidate_id: c.id(),
        previous_main: c.main.clone(),
        head: oid(777),
        tree: oid(666),
        parents: vec![c.main.clone(), c.head.clone()],
        evidence_digest: qa.clearance.clone().unwrap(),
    };
    assert!(qa.confirm(&promotion).is_err());
    promotion.tree = c.tree.clone();
    let receipt = qa.confirm(&promotion).unwrap();
    assert_eq!(receipt.commit, oid(777));
    assert!(!qa.cleared());
    assert!(qa.confirm(&promotion).is_err());
    qa.enqueue(&[], 700).unwrap();
    assert_eq!(qa.claim().unwrap().0.obligations().next().unwrap().issue, 7);
}
mod repair;

#[test]
fn two_protected_batches_use_independent_proofs_and_survive_restart() {
    use promote::{fixture::LocalRemote, Action, Progress, Remote};
    let mut remote = LocalRemote::new();
    let journal_dir = private();
    let receipts = private();
    let root = journal_dir.path();
    let base = remote.tip("main").unwrap().unwrap();
    let mut previous = base.clone();
    let mut qa = Coordinator::new(Baseline {
        head: base.clone(),
        main: base.clone(),
        tree: remote.commit(&base).unwrap().tree,
        evidence_digest: "f".repeat(64),
    })
    .unwrap();
    assert!(qa.export(receipts.path(), remote.path()).is_err());
    let mut policy = fixtures::policy();
    policy.project = "brados-live".into();
    let mut baseline = MainQaClearance {
        repository: "carterbs/brad-os".into(),
        commit: base.clone(),
        candidate: base.clone(),
        tree: remote.commit(&base).unwrap().tree,
        evidence_digest: "b".repeat(64),
    };
    assert!(qa.enroll(&policy, 500, &baseline).is_err());
    baseline.evidence_digest = "f".repeat(64);
    qa.enroll(&policy, 500, &baseline).unwrap();
    assert!(qa.enroll(&policy, 500, &baseline).is_err());
    assert!(!qa.allows_deferred(&policy, 499));
    assert!(qa.allows_deferred(&policy, 500));
    assert!(!qa.allows_deferred(&fixtures::policy(), 500));
    for n in 1..=2 {
        let (head, tree) = remote.add_integration(&format!("batch {n}"));
        let mut delta = feature(n + 1);
        delta.first_parent = previous;
        delta.oid = head.clone();
        delta.tree = tree.clone();
        previous = head.clone();
        qa.enqueue(&[delta], 700).unwrap();
        let pin = qa.pin(remote.path()).unwrap().clone();
        assert_eq!(pin.carrier.is_some(), n == 2);
        assert_eq!(pin.tree, tree);
        assert_eq!(qa.pin(remote.path()).unwrap(), &pin);
        journal::transact(root, |_: Option<Coordinator>| Ok((qa, ()))).unwrap();
        use pipeline::{Consumer, Next};
        let repo = remote.path().to_owned();
        let maintenance = BTreeSet::new();
        let consumer = Consumer {
            directory: root,
            database: &root.join("never-open"),
            policy: &policy,
            repository: &repo,
            maintenance: &maintenance,
            receipts: receipts.path(),
        };
        let poll = |r: &mut LocalRemote, proof: Option<&TrustedProof>| {
            consumer.step(r, &head, &Snapshot::default(), 700, |_| {
                proof.cloned().ok_or("missing proof".into())
            })
        };
        assert!(matches!(
            poll(&mut remote, None).unwrap(),
            Next::Promotion(Progress::Action(Action::PublishRef(_)))
        ));
        assert!(matches!(
            poll(&mut remote, None).unwrap(),
            Next::Promotion(Progress::Action(Action::OpenPull(_)))
        ));
        assert!(matches!(
            poll(&mut remote, None).unwrap(),
            Next::Promotion(Progress::AwaitChecks)
        ));
        remote.mark_green(&pin.head);
        assert!(matches!(poll(&mut remote,None).unwrap(),Next::Verify(key) if key==pin.id()));
        let (c, run) = journal::transact(root, |old: Option<Coordinator>| {
            let mut qa = old.unwrap();
            let assignment = qa.claim()?;
            assert!(qa.pin(remote.path()).is_err());
            Ok((qa, assignment))
        })
        .unwrap();
        assert!(matches!(poll(&mut remote,None).unwrap(),Next::Assigned(n) if n==run));
        let (report, trusted) = evidence(&c, run);
        journal::transact(root, |old: Option<Coordinator>| {
            let mut qa = old.unwrap();
            qa.finish(&report, &trusted, |_, _| Ok(false))?;
            Ok((qa, ()))
        })
        .unwrap();
        let mut stale = trusted.clone();
        stale.checks_passed = false;
        assert!(poll(&mut remote, None).is_err());
        assert!(poll(&mut remote, Some(&stale)).is_err());
        assert!(matches!(
            poll(&mut remote, Some(&trusted)).unwrap(),
            Next::Promotion(Progress::Action(Action::MergePull { .. }))
        ));
        assert!(matches!(
            poll(&mut remote, Some(&trusted)).unwrap(),
            Next::Promotion(Progress::AwaitChecks)
        ));
        let merged = remote.tip("main").unwrap().unwrap();
        remote.mark_green(&merged);
        assert!(matches!(
            poll(&mut remote, Some(&trusted)).unwrap(),
            Next::Promotion(Progress::Promoted(_))
        ));
        assert!(matches!(poll(&mut remote, None).unwrap(), Next::Collecting));
        qa = journal::read(root).unwrap().unwrap();
        let current = remote.tip("main").unwrap().unwrap();
        assert_eq!(qa.queue.main(), current);
        for _ in 0..2 {
            qa.export(receipts.path(), remote.path()).unwrap();
        }
        let exported: MainQaClearance = serde_json::from_slice(
            &std::fs::read(receipts.path().join(format!("{current}.json"))).unwrap(),
        )
        .unwrap();
        assert_eq!(exported.candidate, pin.head);
        assert_eq!(exported.tree, tree);
    }
}
