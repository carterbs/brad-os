//! A single broker-owned batch receipt with independently validated results.
//! The private newest receipt binds the plan, order, archive and worker turn.
use super::*;
use crate::factory::vm::batch::{BatchPlan, BatchReply};
use std::collections::BTreeMap;

const VERSION: u8 = 1;
const MAX_TRANSCRIPT: usize = 10 * MAX_REPLY + 4 * MAX_TEST;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct BatchTranscript<Plan, Reply> {
    batch_version: u8,
    run: u64,
    binding: String,
    tree: String,
    archive: String,
    plan: Plan,
    reply: Reply,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(in crate::factory) struct BatchArtifacts {
    pub receipt_digest: String,
    pub manifest_digest: String,
    pub cases: BTreeMap<u64, CandidateArtifacts>,
}

pub(in crate::factory::vm) fn record_batch(
    root: &Path,
    id: u64,
    session: &str,
    tree: &str,
    archive: &[u8],
    plan: &BatchPlan,
    reply: &BatchReply,
) -> io::Result<()> {
    require(
        supervisor::candidate::is_id(id) && !session.is_empty() && valid_sha(tree),
        "invalid candidate batch receipt binding",
    )?;
    plan.validate().map_err(Error::other)?;
    reply.validate(plan).map_err(Error::other)?;
    let bytes = serde_json::to_vec(&BatchTranscript {
        batch_version: VERSION,
        run: id,
        binding: hex(session.as_bytes()),
        tree: tree.into(),
        archive: hex(archive),
        plan,
        reply,
    })?;
    require(
        bytes.len() <= MAX_TRANSCRIPT,
        "candidate batch receipt too large",
    )?;
    persist(&path(root, id), &bytes)
}

// Xcode distinguishes test from test-without-building. Neither banner
// substitutes for a complete result bundle on the journey simulator.
pub(in crate::factory::vm) fn batch_passed(swift: &str, evidence: &Evidence) -> bool {
    validate_evidence(swift, evidence).is_ok()
        && (!hosted_requested(swift.as_bytes())
            || evidence
                .log
                .rsplit_once("\nBradOSTests hosted suite\n")
                .is_some_and(|(_, section)| {
                    section.lines().any(|line| {
                        matches!(
                            line,
                            "** TEST EXECUTE SUCCEEDED **" | "** TEST SUCCEEDED **"
                        )
                    })
                }))
}

/// A qualified plan is validated again at readback. A single bad result can
/// support neither a pass nor a defect, while other cases remain usable.
fn case_artifacts(swift: &str, evidence: &Evidence) -> Result<CandidateArtifacts, String> {
    let product_failures = if evidence.passed {
        if !batch_passed(swift, evidence) {
            return Ok(CandidateArtifacts::default());
        }
        BTreeSet::new()
    } else {
        match validate_product_failure(swift, evidence) {
            Ok(scopes) => scopes,
            Err(_) => return Ok(CandidateArtifacts::default()),
        }
    };
    Ok(CandidateArtifacts {
        digests: artifact_digests(evidence)?,
        product_failures,
    })
}

pub(in crate::factory) fn candidate_batch(
    root: &Path,
    id: u64,
    session: &str,
    sha: &str,
    tree: &str,
    remote: &str,
) -> Result<Option<BatchArtifacts>, String> {
    if !supervisor::candidate::is_id(id)
        || session.is_empty()
        || !valid_sha(sha)
        || !valid_sha(tree)
    {
        return Err("invalid candidate batch receipt binding".into());
    }
    let dir = path(root, id);
    let Ok((receipt_digest, bytes)) = read_receipt(&dir, MAX_TRANSCRIPT) else {
        return Ok(None);
    };
    // Legacy single-journey receipts remain supported for their original path.
    let Ok(t) = serde_json::from_slice::<BatchTranscript<BatchPlan, BatchReply>>(&bytes) else {
        return Ok(None);
    };
    if t.batch_version != VERSION
        || t.run != id
        || t.binding != hex(session.as_bytes())
        || t.tree != tree
    {
        return Err("candidate batch owner, version or tree changed".into());
    }
    t.plan
        .validate()
        .map_err(|_| "invalid stored candidate batch plan")?;
    t.reply
        .validate(&t.plan)
        .map_err(|_| "incomplete stored candidate batch reply")?;
    let git = GitSource::fetch(sha, remote)?;
    let metadata = git.metadata(sha)?;
    let (actual_tree, _) = metadata.split_once('\n').ok_or("missing candidate tree")?;
    if actual_tree != tree || hex(&git.run(&archive_args(tree, true))?) != t.archive {
        return Err("candidate batch archive differs from verified Git source".into());
    }
    let cases = t
        .plan
        .scenarios
        .iter()
        .zip(&t.reply.scenarios)
        .map(|(scenario, result)| {
            case_artifacts(&scenario.swift, &result.evidence).map(|proof| (scenario.issue, proof))
        })
        .collect::<Result<BTreeMap<_, _>, _>>()?;
    Ok(Some(BatchArtifacts {
        receipt_digest,
        manifest_digest: t.plan.digest(),
        cases,
    }))
}

#[cfg(test)]
mod tests;
