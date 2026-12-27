//! Present independently collected evidence to the same isolated QA worker.
//! A receipt is useful only for the criteria the trusted journey exercises.
use super::*;
use crate::factory::{
    async_qa::evidence::{Evidence, Observation, TrustedProof},
    codex::{socket::CandidateContinuation, Binding},
};
use std::collections::BTreeMap;

#[cfg(test)]
mod tests;

/// Authored by the host from a reviewed journey and its observed result.
/// The assignment model cannot populate this structure from its own output.
#[derive(Clone, Serialize)]
pub(in crate::factory) struct CriterionReceipt {
    pub observed: String,
    pub artifacts: BTreeSet<String>,
    pub supports_pass: bool,
}

type Receipts = BTreeMap<u64, BTreeMap<String, CriterionReceipt>>;

pub(in crate::factory) struct Review {
    source: PathBuf,
    prompt: String,
    schema: Value,
    receipts: Receipts,
}

impl<R, T> Running<R, T> {
    /// Keep the exploratory binding for broker provenance. Do not allow the
    /// receipt review turn to obtain a new lease or run another journey.
    pub(in crate::factory) fn receipt_review(
        &self,
        exploration: &Evidence,
        proof: &TrustedProof,
        receipts: Receipts,
    ) -> Result<Review, String> {
        self.prepared.review(exploration, proof, receipts)
    }
}

impl Prepared {
    fn review(
        &self,
        exploration: &Evidence,
        proof: &TrustedProof,
        receipts: Receipts,
    ) -> Result<Review, String> {
        self.verify()?;
        let Batch {
            commit, tree, run, ..
        } = &self.batch;
        if (proof.commit.as_str(), proof.tree.as_str(), proof.qa_run)
            != (commit.as_str(), tree.as_str(), *run)
        {
            return Err("receipt review proof belongs to another QA assignment".into());
        }
        let criteria: BTreeMap<_, _> = self
            .batch
            .features
            .iter()
            .map(|feature| (feature.issue, feature.criteria.clone()))
            .collect();
        let diagnostic = TrustedProof {
            commit: commit.clone(),
            tree: tree.clone(),
            qa_run: *run,
            checks_passed: false,
            artifacts: BTreeSet::new(),
            product_failures: BTreeSet::new(),
            batch: None,
        };
        exploration.verify(commit, tree, *run, &criteria, &diagnostic)?;
        for (issue, observations) in &receipts {
            for (criterion, receipt) in observations {
                if !criteria
                    .get(issue)
                    .is_some_and(|assigned| assigned.contains(criterion))
                    || receipt.observed.trim().is_empty()
                    || receipt.artifacts.is_empty()
                    || !proof
                        .artifacts_for_issue(*issue)
                        .is_some_and(|digests| receipt.artifacts.is_subset(digests))
                    || (proof.warm_manifest_digest().is_some()
                        && proof.passed_for_issue(*issue) != Some(receipt.supports_pass))
                {
                    return Err("receipt review requires matching criterion evidence".into());
                }
            }
        }
        let packet = json!({
            "task": "Review the independently collected scripted evidence. Your exploratory work is finished. Do not call simulator tools or execute scripts. Return a result for every criterion. Cite only the trusted evidence scoped to that criterion. Mark an unsupported result inconclusive.",
            "candidate": self.batch,
            "exploratory_observations": exploration.observations,
            "criterion_receipts": receipts
        });
        let schema = self.batch.schema(|issue, criterion| {
            let artifacts = receipts.get(&issue).and_then(|row| row.get(criterion));
            observation(artifacts.map(|r| (&r.artifacts, r.supports_pass)))
        });
        Ok(Review {
            source: self.source.clone(),
            prompt: packet.to_string(),
            schema,
            receipts,
        })
    }
}

impl Review {
    pub(in crate::factory) fn socket_continuation<'a>(
        &'a self,
        original: &'a Binding,
        model: &'a str,
        effort: &'a str,
    ) -> CandidateContinuation<'a> {
        CandidateContinuation {
            original,
            source: &self.source,
            model,
            effort,
            prompt: &self.prompt,
            schema: self.schema.clone(),
        }
    }

    /// Structured output alone cannot enforce the receipt scope. Verify this
    /// before passing the report to the coordinator's independent acceptance.
    pub(in crate::factory) fn verify_scope(&self, report: &Evidence) -> Result<(), String> {
        for (issue, observations) in &report.observations {
            for (criterion, result) in observations {
                let (artifacts, passing) = match result {
                    Observation::Passed { artifacts, .. } => (artifacts, true),
                    Observation::Failed { artifacts, .. } => (artifacts, false),
                    Observation::Inconclusive { .. } => continue,
                };
                if artifacts.is_empty()
                    || !self
                        .receipts
                        .get(issue)
                        .and_then(|row| row.get(criterion))
                        .is_some_and(|receipt| {
                            (!passing || receipt.supports_pass)
                                && artifacts.is_subset(&receipt.artifacts)
                        })
                {
                    return Err(
                        "candidate QA result cited evidence for a different criterion".into(),
                    );
                }
            }
        }
        Ok(())
    }
}
