//! Product defects reported by independent QA. The host persists this ledger
//! with candidate state before polling or issuing a proposal. Only verified
//! factory snapshots prove adoption. Proposal retries reuse the stable key
//! and exact text even after an uncertain response.
use super::evidence::{Defect, VerifiedEvidence};
use crate::factory::{github::valid_sha, hash, Command, Intent, Phase, Snapshot};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Defects {
    entries: BTreeMap<String, Entry>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Source {
    commit: String,
    tree: String,
    qa_run: u64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Finding {
    source: Source,
    report: Defect,
    artifacts: BTreeSet<String>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Entry {
    issue: u64,
    criterion: String,
    first: Finding,
    latest: Finding,
    proposal: String,
    repair: Option<Repair>,
    previous_repairs: Vec<Repair>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Repair {
    issue: u64,
    commit: String,
    tree: String,
    retest: Option<Source>,
    propagated_to: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct PendingProposal {
    pub defect: String,
    pub key: String,
    pub text: String,
}

impl PendingProposal {
    pub fn command(&self) -> Command {
        Command::Propose {
            key: self.key.clone(),
            text: self.text.clone(),
        }
    }
}

impl Entry {
    fn key(&self, defect: &str) -> String {
        format!("qa-defect-{defect}-{}", self.previous_repairs.len())
    }

    fn closed(&self) -> bool {
        self.repair
            .as_ref()
            .is_some_and(|v| v.retest.is_some() && v.propagated_to.is_some())
    }
}

fn normalized(text: &str) -> String {
    text.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn proposal(issue: u64, criterion: &str, finding: &Finding, defect: &Defect) -> String {
    // Text is private. Do not copy attachments or payloads into issue intent.
    let mut intent = Intent {
        artifact: None,
        outcome: format!("Fix QA defect in issue #{issue}: {}", defect.summary),
        constraints: format!(
            "Keep the repair within the original approval. Tested commit {}. Expected: {}. Observed: {}. Reproduce: {}.",
            finding.source.commit,
            defect.expected,
            defect.observed,
            defect.reproduction.join(" → "),
        ),
        criteria: BTreeSet::from([criterion.to_owned()]),
    };
    let text = serde_json::to_string(&intent).expect("serializable QA defect intent");
    if text.len() <= 4096 {
        return text;
    }
    // The existing proposal port limits text to 4096 bytes. Keep exact
    // criteria whenever possible and point back to preserved QA evidence.
    intent.outcome = format!("Fix the reproduced QA defect in issue #{issue}.");
    intent.constraints = format!(
        "Keep the repair within the original approval. See private reproduction in QA run {} at commit {}.",
        finding.source.qa_run, finding.source.commit
    );
    let text = serde_json::to_string(&intent).expect("serializable QA defect intent");
    if text.len() <= 4096 {
        return text;
    }
    intent.criteria = BTreeSet::from([format!(
        "Reproduce the defect recorded in QA run {}, then verify the original acceptance criterion in issue #{}.",
        finding.source.qa_run, issue
    )]);
    serde_json::to_string(&intent).expect("serializable QA defect intent")
}

impl Defects {
    pub(super) fn awaiting_repair(&self) -> bool {
        self.entries.values().any(|entry| entry.repair.is_none())
    }

    pub(super) fn linked_repair(&self, state: &Snapshot, issue: u64) -> Option<String> {
        self.entries.iter().find_map(|(digest, entry)| {
            (entry.repair.is_none() && state.links.get(&entry.key(digest)) == Some(&issue))
                .then(|| digest.clone())
        })
    }

    pub fn origin(&self, key: &str) -> Option<u64> {
        self.entries.get(key).map(|entry| entry.issue)
    }

    /// Accept evidence only for the currently assigned candidate. The caller
    /// verifies candidate ownership and report freshness before applying it.
    pub fn record(&mut self, proof: &VerifiedEvidence) -> Result<Vec<String>, String> {
        let source = source(proof);
        // Apply one evidence report atomically even if a later record is stale.
        let mut next = self.clone();
        let mut keys = Vec::new();
        for (issue, criterion, defect, artifacts) in proof.defects() {
            keys.push(next.record_one(issue, criterion, defect, &source, artifacts.clone())?);
        }
        *self = next;
        Ok(keys)
    }

    fn record_one(
        &mut self,
        issue: u64,
        criterion: &str,
        defect: &Defect,
        source: &Source,
        artifacts: BTreeSet<String>,
    ) -> Result<String, String> {
        // Rewording the title or adding reproduction steps does not make the
        // same failing contract a new bug. Different actual failures stay separate.
        let id = hash(&(
            issue,
            criterion,
            normalized(&defect.expected),
            normalized(&defect.observed),
        ));
        let finding = Finding {
            source: source.clone(),
            report: defect.clone(),
            artifacts,
        };
        if let Some(entry) = self.entries.get_mut(&id) {
            if source.qa_run < entry.latest.source.qa_run
                || (source.qa_run == entry.latest.source.qa_run && finding != entry.latest)
            {
                return Err("conflicting or stale defect evidence".into());
            }
            if finding == entry.latest {
                return Ok(id);
            }
            if let Some(repair) = &entry.repair {
                if repair
                    .retest
                    .as_ref()
                    .is_some_and(|tested| source.qa_run <= tested.qa_run)
                {
                    return Err("defect evidence conflicts with its retest".into());
                }
                // A propagated fix has already consumed its authorized issue.
                // Even its first failed retest needs a new proposal.
                if repair.propagated_to.is_some() {
                    entry.previous_repairs.extend(entry.repair.take());
                    entry.proposal = proposal(issue, criterion, &finding, defect);
                } else if let Some(repair) = entry.repair.as_mut() {
                    repair.retest = None;
                }
            }
            entry.latest = finding;
        } else {
            self.entries.insert(
                id.clone(),
                Entry {
                    issue,
                    criterion: criterion.to_owned(),
                    proposal: proposal(issue, criterion, &finding, defect),
                    first: finding.clone(),
                    latest: finding,
                    repair: None,
                    previous_repairs: Vec::new(),
                },
            );
        }
        Ok(id)
    }

    /// Generate only ordinary inert proposals. Proposal readback, owner
    /// acceptance and any resulting scheduling belong to the existing factory.
    pub fn proposals(&self, state: &Snapshot) -> Result<Vec<PendingProposal>, String> {
        let mut pending = Vec::new();
        for (id, entry) in &self.entries {
            let key = entry.key(id);
            if let Some(text) = state.proposals.get(&key) {
                if text != &entry.proposal {
                    return Err("QA defect proposal readback conflict".into());
                }
            } else if state.links.contains_key(&key) {
                return Err("QA defect link without its proposal".into());
            } else if !entry.closed() && !state.rejects_proposal(&key, &entry.proposal) {
                pending.push(PendingProposal {
                    defect: id.clone(),
                    key,
                    text: entry.proposal.clone(),
                });
            }
        }
        Ok(pending)
    }

    /// Call after observing a protected merge for the linked bug issue. The
    /// trusted caller must supply the observed exact SHA/tree and ancestry.
    /// The factory snapshot authenticates the accepted repair scope.
    pub fn record_fix(
        &mut self,
        key: &str,
        issue: u64,
        commit: &str,
        tree: &str,
        state: &Snapshot,
        includes: impl Fn(&str, &str) -> Result<bool, String>,
    ) -> Result<(), String> {
        let entry = self.entries.get_mut(key).ok_or("unknown QA defect")?;
        let proposal_key = entry.key(key);
        let intent = Intent::from_proposal(&entry.proposal)?;
        let repair_issue = state.issues.get(&issue).ok_or("unknown QA repair issue")?;
        if issue == entry.issue
            || state.proposals.get(&proposal_key) != Some(&entry.proposal)
            || state.links.get(&proposal_key) != Some(&issue)
            || state.rejects_proposal(&proposal_key, &entry.proposal)
            || repair_issue.intent != intent
            || repair_issue.digest != hash(&intent)
            || matches!(
                repair_issue.phase,
                Phase::Cancelling | Phase::Cancelled | Phase::Blocked(_)
            )
        {
            return Err("missing or conflicting approval for the QA repair".into());
        }
        if !valid_sha(commit) || !valid_sha(tree) {
            return Err("invalid QA repair commit or tree".into());
        }
        if let Some(repair) = &entry.repair {
            if (repair.issue, repair.commit.as_str(), repair.tree.as_str()) == (issue, commit, tree)
            {
                return Ok(());
            }
            if entry.closed()
                || repair.issue != issue
                || repair.commit == commit
                || !includes(&repair.commit, commit)?
            {
                return Err("QA repair changed without extending the previous repair".into());
            }
        }
        if commit == entry.latest.source.commit || !includes(&entry.latest.source.commit, commit)? {
            return Err("QA repair does not extend the failing candidate".into());
        }
        entry.repair = Some(Repair {
            issue,
            commit: commit.to_owned(),
            tree: tree.to_owned(),
            retest: None,
            propagated_to: None,
        });
        Ok(())
    }

    /// Passing a criterion can qualify its repair even when another
    /// criterion remains open. The candidate's full evidence has its own gate.
    pub fn record_retest(
        &mut self,
        proof: &VerifiedEvidence,
        includes: impl Fn(&str, &str) -> Result<bool, String>,
    ) -> Result<(), String> {
        let tested = source(proof);
        let mut next = self.clone();
        for entry in next.entries.values_mut() {
            let Some(repair) = &mut entry.repair else {
                continue;
            };
            if proof.criterion_passed(entry.issue, &entry.criterion) {
                if tested.qa_run <= entry.latest.source.qa_run {
                    return Err("QA repair retest predates the defect".into());
                }
                if let Some(last) = &repair.retest {
                    if last == &tested {
                        continue;
                    }
                    if tested.qa_run <= last.qa_run {
                        return Err("QA repair retest is stale or conflicting".into());
                    }
                }
                let covers_fix = if repair.commit == tested.commit {
                    repair.tree == tested.tree
                } else {
                    includes(&repair.commit, &tested.commit)?
                };
                if !covers_fix {
                    return Err("QA repair retest does not include its fix".into());
                }
                repair.retest = Some(tested.clone());
            }
        }
        *self = next;
        Ok(())
    }

    /// Propagate the original commit through the candidate ancestry. Supply
    /// the protected integration ref from a fresh authenticated observation.
    pub fn record_propagation(
        &mut self,
        key: &str,
        integration: &str,
        includes: impl FnOnce(&str, &str) -> Result<bool, String>,
    ) -> Result<(), String> {
        let repair = self
            .entries
            .get_mut(key)
            .and_then(|entry| entry.repair.as_mut())
            .ok_or("unknown QA repair")?;
        if !valid_sha(integration) || !includes(&repair.commit, integration)? {
            return Err("integration does not contain the QA repair".into());
        }
        if repair.propagated_to.is_none() {
            repair.propagated_to = Some(integration.to_owned());
        }
        Ok(())
    }

    /// Include every defect associated with this candidate's issues. A
    /// historical retest cannot make a different candidate eligible.
    pub fn blockers(&self, proof: &VerifiedEvidence) -> Vec<String> {
        let tested = source(proof);
        self.entries
            .iter()
            .filter(|(_, entry)| {
                let covers = proof.criterion_passed(entry.issue, &entry.criterion);
                let failed = proof.defects().any(|(issue, criterion, _, _)| {
                    issue == entry.issue && criterion == entry.criterion
                });
                (covers || failed)
                    && !entry.repair.as_ref().is_some_and(|repair| {
                        repair.propagated_to.is_some() && repair.retest.as_ref() == Some(&tested)
                    })
            })
            .map(|(key, _)| key.clone())
            .collect()
    }
}

fn source(evidence: &VerifiedEvidence) -> Source {
    Source {
        commit: evidence.commit().to_owned(),
        tree: evidence.tree().to_owned(),
        qa_run: evidence.qa_run(),
    }
}

#[cfg(test)]
#[path = "defects/tests.rs"]
mod tests;
