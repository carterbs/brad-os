//! Admit independently verified CI and scripted guest artifacts. Exploratory
//! simulator responses remain useful diagnostics and do not enter this set.
use super::TrustedProof;
use crate::factory::{
    async_qa::{
        backlog::Candidate,
        promote::{Github, Remote},
    },
    codex::Binding,
    github::valid_sha,
    vm::{
        proof,
        supervisor::{self, candidate},
    },
};
use std::{path::Path, time::Instant};

/// The caller confirms that the QA turn has stopped and retains the matching
/// enrollment until the resulting report and any promotion are recorded.
pub(in crate::factory) fn collect(
    candidate: &Candidate,
    enrollment: &candidate::Enrollment,
    deadline: Instant,
) -> Result<TrustedProof, String> {
    let mut github = Github::until(deadline, None);
    collect_at(
        &supervisor::pool(),
        candidate,
        enrollment,
        "git@github.com:carterbs/brad-os.git",
        |commit| github.checks_passed(commit),
    )
}

pub(in crate::factory) fn collect_at(
    pool: &Path,
    candidate: &Candidate,
    enrollment: &candidate::Enrollment,
    remote: &str,
    ci: impl FnOnce(&str) -> Result<bool, String>,
) -> Result<TrustedProof, String> {
    if enrollment.commit() != candidate.head || enrollment.tree() != candidate.tree {
        return Err("candidate enrollment belongs to a different revision".into());
    }
    let binding = candidate::binding_for_proof(pool, enrollment)
        .map_err(|_| "candidate has no matching broker binding")?;
    collect_with(
        &candidate.head,
        &candidate.tree,
        enrollment.qa_run(),
        &binding,
        ci,
        |run, binding, commit, tree| {
            if let Some(expected) = enrollment.plan_digest() {
                let batch = proof::candidate_batch(pool, run, binding, commit, tree, remote)?;
                if batch
                    .as_ref()
                    .is_some_and(|batch| batch.manifest_digest != expected)
                {
                    return Err("candidate batch manifest differs from its enrollment".into());
                }
                // Missing or interrupted warm receipts can supply only an
                // inconclusive report. A prior single receipt cannot fill in.
                return Ok((proof::CandidateArtifacts::default(), batch));
            }
            proof::candidate_artifacts(pool, run, binding, commit, tree, remote)
                .map(|legacy| (legacy, None))
        },
    )
}

fn collect_with(
    commit: &str,
    tree: &str,
    qa_run: u64,
    binding: &Binding,
    ci: impl FnOnce(&str) -> Result<bool, String>,
    artifacts: impl FnOnce(
        u64,
        &str,
        &str,
        &str,
    )
        -> Result<(proof::CandidateArtifacts, Option<proof::BatchArtifacts>), String>,
) -> Result<TrustedProof, String> {
    let run = candidate::broker_id(qa_run).ok_or("invalid QA run identity")?;
    if !valid_sha(commit) || !valid_sha(tree) {
        return Err("invalid QA candidate identity".into());
    }
    if binding.run() != run {
        return Err("VM broker binding belongs to another QA run".into());
    }
    let session = serde_json::to_string(binding).map_err(|_| "cannot encode QA binding")?;
    let checks_passed = ci(commit)?;
    let (receipt, batch) = artifacts(run, &session, commit, tree)?;
    Ok(TrustedProof {
        commit: commit.into(),
        tree: tree.into(),
        qa_run,
        checks_passed,
        artifacts: receipt.digests,
        product_failures: receipt.product_failures,
        batch,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;

    #[test]
    fn collects_host_receipt_from_authenticated_broker_run_and_ci_for_the_pinned_commit() {
        let commit = "a".repeat(40);
        let tree = "b".repeat(40);
        let digest = "c".repeat(64);
        let broker_run = (1 << 63) | 2;
        let binding = Binding::new(broker_run, "thread".into(), "turn".into()).unwrap();
        let serialized = serde_json::to_string(&binding).unwrap();
        let result = collect_with(
            &commit,
            &tree,
            2,
            &binding,
            |queried| {
                assert_eq!(queried, commit);
                Ok(true)
            },
            |run, session, sha, tested| {
                assert_eq!(
                    (run, session, sha, tested),
                    (
                        broker_run,
                        serialized.as_str(),
                        commit.as_str(),
                        tree.as_str()
                    )
                );
                Ok((
                    proof::CandidateArtifacts {
                        digests: BTreeSet::from([digest.clone()]),
                        product_failures: BTreeSet::new(),
                    },
                    None,
                ))
            },
        )
        .unwrap();
        assert_eq!(
            result,
            TrustedProof {
                commit,
                tree,
                qa_run: 2,
                checks_passed: true,
                artifacts: BTreeSet::from([digest]),
                product_failures: BTreeSet::new(),
                batch: None,
            },
        );
    }

    #[test]
    fn rejects_unbound_runs_and_unavailable_proof() {
        let sha = "a".repeat(40);
        let binding = Binding::new((1 << 63) | 1, "thread".into(), "turn".into()).unwrap();
        let ordinary = Binding::new(1, "thread".into(), "turn".into()).unwrap();
        for (run, binding) in [
            (0, &binding),
            (1, &ordinary),
            (2, &binding),
            ((1 << 63) | 1, &binding),
        ] {
            assert!(collect_with(
                &sha,
                &sha,
                run,
                binding,
                |_| panic!(),
                |_, _, _, _| panic!()
            )
            .is_err());
        }
        assert!(collect_with(
            "invalid commit",
            &sha,
            1,
            &binding,
            |_| panic!(),
            |_, _, _, _| panic!()
        )
        .is_err());
        assert!(collect_with(
            &sha,
            &sha,
            1,
            &binding,
            |_| Err("unavailable CI".into()),
            |_, _, _, _| panic!()
        )
        .is_err());
        assert!(collect_with(
            &sha,
            &sha,
            1,
            &binding,
            |_| Ok(true),
            |_, _, _, _| Err("unavailable receipt".into())
        )
        .is_err());
        let trust = collect_with(
            &sha,
            &sha,
            1,
            &binding,
            |_| Ok(false),
            |_, _, _, _| Ok((proof::CandidateArtifacts::default(), None)),
        )
        .unwrap();
        assert!(!trust.checks_passed);
        assert!(trust.artifacts.is_empty());
    }
}
