//! Pure QA backlog transitions. The host verifies Git, merge records,
//! private QA evidence and protected writes before supplying observations.
//! Persist successful transitions atomically.
use crate::factory::{github::valid_sha, hash, Intent};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

pub const MAX_FEATURES: usize = 5;
pub const BATCH_WAIT_SECONDS: u64 = 600;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Baseline {
    /// Qualified first-parent commit on integration.
    pub head: String,
    /// Confirmed protected main with the exact same source tree.
    pub main: String,
    pub tree: String,
    pub evidence_digest: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Obligation {
    pub issue: u64,
    pub intent_digest: String,
    pub intent: Intent,
    pub paths: BTreeSet<String>,
    pub implementation_head: String,
    /// Persisted authoritative merge or observation time.
    pub merged_at: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Commit {
    pub oid: String,
    pub first_parent: String,
    pub tree: String,
    /// Empty only for independently verified maintenance.
    pub obligations: Vec<Obligation>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Repair {
    pub issue: u64,
    pub head: String,
    pub first_parent: String,
    pub tree: String,
    pub defect_digest: String,
    /// Verified first-parent integration commit containing this repair.
    pub forward_integration: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Carrier {
    pub head: String,
    pub tree: String,
    /// Ordered parents of the trusted merge commit.
    pub parents: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Candidate {
    pub base: String,
    pub main: String,
    pub head: String,
    pub tree: String,
    pub commits: Vec<Commit>,
    pub revision: u64,
    pub repairs: Vec<Repair>,
    /// Earlier certified repairs that the selected integration prefix lacks.
    pub required_carry: Vec<Repair>,
    pub carried: BTreeSet<String>,
    pub carrier: Option<Carrier>,
}

impl Candidate {
    pub fn id(&self) -> String {
        hash(self)
    }

    pub fn source(&self) -> &str {
        self.commits.last().map_or(&self.base, |commit| &commit.oid)
    }

    pub fn obligations(&self) -> impl Iterator<Item = &Obligation> {
        self.commits.iter().flat_map(|commit| &commit.obligations)
    }

    pub fn missing_carries(&self) -> impl Iterator<Item = &Repair> {
        self.required_carry
            .iter()
            .filter(|repair| !self.carried.contains(&repair.defect_digest))
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Promotion {
    pub candidate_id: String,
    pub previous_main: String,
    /// Actual protected main commit after the confirmed update.
    pub head: String,
    pub tree: String,
    pub parents: Vec<String>,
    pub evidence_digest: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Backlog {
    baseline: Baseline,
    commits: Vec<Commit>,
    covered: usize,
    active: Option<Candidate>,
    promotions: Vec<Promotion>,
    /// Observed protected predecessor awaiting QA of the rebuilt candidate.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    requalified_main: Option<String>,
    /// Main may contain protected work outside integration. Every later
    /// candidate must retain it through the exact certified merge tree.
    #[serde(default)]
    preserve_protected_main: bool,
    /// Certified repairs to preserve until the covered prefix includes them.
    unpropagated: BTreeMap<String, Repair>,
}

fn valid_digest(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || matches!(byte, b'a'..=b'f'))
}

impl Obligation {
    fn verifies(&self) -> bool {
        self.issue != 0
            && self.merged_at != 0
            && self.intent.artifact.is_none()
            && !self.intent.outcome.trim().is_empty()
            && !self.intent.criteria.is_empty()
            && self
                .intent
                .criteria
                .iter()
                .all(|criterion| !criterion.trim().is_empty())
            && self.intent_digest == hash(&self.intent)
            && valid_sha(&self.implementation_head)
    }
}

impl Backlog {
    pub(super) fn matches_baseline(&self, tree: &str, evidence: &str) -> bool {
        self.requalified_main.is_none()
            && self.baseline.tree == tree
            && self.baseline.evidence_digest == evidence
    }
    pub fn from_baseline(baseline: Baseline) -> Result<Self, String> {
        if !valid_sha(&baseline.head)
            || !valid_sha(&baseline.main)
            || !valid_sha(&baseline.tree)
            || !valid_digest(&baseline.evidence_digest)
        {
            return Err("qualified baseline identity or evidence is invalid".into());
        }
        Ok(Self {
            baseline,
            commits: Vec::new(),
            covered: 0,
            active: None,
            promotions: Vec::new(),
            requalified_main: None,
            preserve_protected_main: false,
            unpropagated: BTreeMap::new(),
        })
    }

    pub fn integration_tip(&self) -> &str {
        self.commits
            .last()
            .map_or(&self.baseline.head, |commit| &commit.oid)
    }

    pub fn integration_base(&self) -> &str {
        self.covered
            .checked_sub(1)
            .map_or(&self.baseline.head, |index| &self.commits[index].oid)
    }

    pub fn main(&self) -> &str {
        self.requalified_main.as_deref().unwrap_or_else(|| {
            self.promotions
                .last()
                .map_or(&self.baseline.main, |promotion| &promotion.head)
        })
    }

    pub fn pending_features(&self) -> usize {
        self.commits[self.covered..]
            .iter()
            .map(|commit| commit.obligations.len())
            .sum()
    }

    pub fn pending_commits(&self) -> usize {
        self.commits.len() - self.covered
    }

    pub fn queued(&self) -> &[Commit] {
        let active_count = self.active().map_or(0, |candidate| candidate.commits.len());
        &self.commits[self.covered + active_count..]
    }

    pub fn active(&self) -> Option<&Candidate> {
        self.active.as_ref()
    }

    /// Accept an ordered append or replay of a consistent segment of observed
    /// first-parent history. Validate the whole segment before mutating state.
    pub fn ingest(&mut self, observations: &[Commit]) -> Result<(), String> {
        let known: BTreeMap<_, _> = self
            .commits
            .iter()
            .map(|commit| (commit.oid.as_str(), commit))
            .collect();
        let mut issues: BTreeSet<_> = self
            .commits
            .iter()
            .flat_map(|commit| commit.obligations.iter().map(|obligation| obligation.issue))
            .collect();
        let mut visited = BTreeSet::new();
        let mut tip = self.integration_tip();
        let mut previous = None;
        let mut append = Vec::new();
        for commit in observations {
            if commit.oid == self.baseline.head
                || !visited.insert(commit.oid.as_str())
                || previous.is_some_and(|oid| commit.first_parent != oid)
            {
                return Err("nonconsecutive integration history".into());
            }
            previous = Some(commit.oid.as_str());
            if let Some(existing) = known.get(commit.oid.as_str()) {
                if *existing != commit {
                    return Err("integration commit metadata changed".into());
                }
                continue;
            }
            if commit.first_parent != tip || !valid_sha(&commit.oid) || !valid_sha(&commit.tree) {
                return Err("integration history diverges from the verified tip".into());
            }
            if commit.obligations.len() > MAX_FEATURES
                || commit
                    .obligations
                    .iter()
                    .any(|obligation| !obligation.verifies() || !issues.insert(obligation.issue))
            {
                return Err("invalid or duplicate QA obligation".into());
            }
            tip = &commit.oid;
            append.push(commit.clone());
        }
        self.commits.extend(append);
        Ok(())
    }

    /// Freeze the largest eligible consecutive prefix once the cap can be met
    /// or the oldest selected feature reaches the wait deadline.
    pub fn plan(&mut self, now: u64) -> Result<Option<&Candidate>, String> {
        if self.active.is_some() {
            return Ok(self.active());
        }
        let pending = &self.commits[self.covered..];
        let mut count = 0;
        let mut cutoff = 0;
        let mut oldest = u64::MAX;
        for commit in pending {
            let total = count + commit.obligations.len();
            if total > MAX_FEATURES {
                break;
            }
            count = total;
            cutoff += 1;
            if let Some(earliest) = commit.obligations.iter().map(|item| item.merged_at).min() {
                oldest = oldest.min(earliest);
            }
        }
        if count == 0 {
            return Ok(None);
        }
        if oldest > now {
            return Err("QA backlog contains an observation from the future".into());
        }
        if count < MAX_FEATURES && cutoff == pending.len() && now - oldest < BATCH_WAIT_SECONDS {
            return Ok(None);
        }
        let commits = &pending[..cutoff];
        let head = &commits[cutoff - 1];
        let required_carry = self
            .unpropagated
            .values()
            .filter(|repair| {
                !commits
                    .iter()
                    .any(|commit| commit.oid == repair.forward_integration)
            })
            .cloned()
            .collect();
        self.active = Some(Candidate {
            base: self.integration_base().to_owned(),
            main: self.main().to_owned(),
            head: head.oid.clone(),
            tree: head.tree.clone(),
            commits: commits.to_vec(),
            revision: 1,
            repairs: Vec::new(),
            required_carry,
            carried: BTreeSet::new(),
            carrier: None,
        });
        Ok(self.active())
    }

    /// Change the tested candidate while preserving its integration prefix.
    /// The caller verifies the reproduction and protected repair.
    pub fn revise(&mut self, candidate_id: &str, repair: Repair) -> Result<&Candidate, String> {
        let candidate = self.active.as_mut().ok_or("no active QA candidate")?;
        let current_issue = candidate
            .obligations()
            .any(|item| item.issue == repair.issue);
        let forward_observed = self.commits[self.covered + candidate.commits.len()..]
            .iter()
            .any(|commit| commit.oid == repair.forward_integration);
        if candidate.id() != candidate_id
            || repair.first_parent != candidate.head
            || !valid_sha(&repair.head)
            || repair.head == candidate.head
            || !valid_sha(&repair.tree)
            || repair.tree == candidate.tree
            || !valid_digest(&repair.defect_digest)
            || candidate
                .repairs
                .iter()
                .any(|prior| prior.head == repair.head)
            || !current_issue
            || !forward_observed
        {
            return Err(
                "repair does not match the candidate or verified integration history".into(),
            );
        }
        candidate.revision = next_revision(candidate.revision)?;
        candidate.head = repair.head.clone();
        candidate.tree = repair.tree.clone();
        candidate.carrier = None;
        candidate.repairs.push(repair);
        Ok(candidate)
    }

    /// Bind a merge commit with identical source and both required parents.
    pub fn attach_carrier(
        &mut self,
        candidate_id: &str,
        carrier: Carrier,
    ) -> Result<&Candidate, String> {
        let candidate = self.active.as_mut().ok_or("no active QA candidate")?;
        if candidate.missing_carries().next().is_some() || carrier.tree != candidate.tree {
            return Err(
                "ordinary carrier must preserve the candidate tree and prior repairs".into(),
            );
        }
        Self::bind_carrier(candidate, candidate_id, carrier)?;
        Ok(candidate)
    }

    /// The host verifies the clean Git merge with the entire previous
    /// certified main. This preserves repair chains that the selected
    /// integration prefix has yet to reach.
    pub fn attach_carried(
        &mut self,
        candidate_id: &str,
        carrier: Carrier,
        carried: BTreeSet<String>,
    ) -> Result<&Candidate, String> {
        let candidate = self.active.as_mut().ok_or("no active QA candidate")?;
        let missing: BTreeSet<_> = candidate
            .missing_carries()
            .map(|repair| repair.defect_digest.clone())
            .collect();
        if missing.is_empty() || carried != missing {
            return Err("carry receipt must cover every outstanding certified repair".into());
        }
        Self::bind_carrier(candidate, candidate_id, carrier)?;
        candidate.carried.extend(carried);
        Ok(candidate)
    }

    pub(super) fn preserves_main(&self) -> bool {
        self.preserve_protected_main
    }

    pub(super) fn attach_preserved_main(
        &mut self,
        candidate_id: &str,
        carrier: Carrier,
        carried: BTreeSet<String>,
    ) -> Result<&Candidate, String> {
        if !self.preserves_main() {
            return Err("protected main has no preservation requirement".into());
        }
        let candidate = self.active.as_mut().ok_or("no active QA candidate")?;
        let missing = candidate
            .missing_carries()
            .map(|repair| repair.defect_digest.clone())
            .collect();
        if carried != missing {
            return Err("carry receipt must cover every outstanding certified repair".into());
        }
        Self::bind_carrier(candidate, candidate_id, carrier)?;
        candidate.carried.extend(carried);
        Ok(candidate)
    }

    fn bind_carrier(
        candidate: &mut Candidate,
        candidate_id: &str,
        carrier: Carrier,
    ) -> Result<(), String> {
        if candidate.id() != candidate_id
            || candidate.carrier.is_some()
            || !valid_sha(&carrier.head)
            || carrier.head == candidate.main
            || carrier.head == candidate.head
            || !valid_sha(&carrier.tree)
            || carrier.parents != [candidate.main.as_str(), candidate.head.as_str()]
        {
            return Err("carrier does not match the exact candidate and main ancestry".into());
        }
        candidate.revision = next_revision(candidate.revision)?;
        candidate.head = carrier.head.clone();
        candidate.tree = carrier.tree.clone();
        candidate.carrier = Some(carrier);
        Ok(())
    }

    /// Replace the exact candidate after the host proves a trusted protected
    /// descendant and a clean two-parent merge. Keep the integration prefix
    /// and its repair history.
    pub(super) fn requalify_main(
        &mut self,
        candidate_id: &str,
        previous_main: &str,
        new_main: &str,
        carrier: Carrier,
        carried: BTreeSet<String>,
    ) -> Result<&Candidate, String> {
        let candidate = self.active.as_mut().ok_or("no active QA candidate")?;
        let missing: BTreeSet<_> = candidate
            .missing_carries()
            .map(|repair| repair.defect_digest.clone())
            .collect();
        if candidate.id() != candidate_id
            || candidate.main != previous_main
            || !valid_sha(new_main)
            || new_main == previous_main
            || new_main == candidate.head
            || !valid_sha(&carrier.head)
            || carrier.head == new_main
            || carrier.head == candidate.head
            || !valid_sha(&carrier.tree)
            || carrier.parents != [new_main, candidate.head.as_str()]
            || carried != missing
        {
            return Err("new protected main or replacement candidate does not match".into());
        }
        candidate.revision = next_revision(candidate.revision)?;
        candidate.main = new_main.to_owned();
        candidate.head = carrier.head.clone();
        candidate.tree = carrier.tree.clone();
        candidate.carrier = Some(carrier);
        candidate.carried.extend(carried);
        self.requalified_main = Some(new_main.to_owned());
        self.preserve_protected_main = true;
        Ok(candidate)
    }

    /// Advance coverage only after the caller verifies the QA receipt, CI and
    /// the protected main update.
    pub fn confirm_promotion(&mut self, promotion: &Promotion) -> Result<(), String> {
        if let Some(previous) = self
            .promotions
            .iter()
            .find(|entry| entry.candidate_id == promotion.candidate_id)
        {
            return if previous == promotion {
                Ok(())
            } else {
                Err("conflicting promotion receipt".into())
            };
        }
        let candidate = self.active.as_ref().ok_or("no active QA candidate")?;
        let was_known_main = promotion.head == self.main()
            || promotion.head == self.baseline.main
            || self
                .promotions
                .iter()
                .any(|main| main.head == promotion.head);
        let exact_head_or_merge = promotion.head == candidate.head
            || promotion.parents == [candidate.main.as_str(), candidate.head.as_str()];
        if promotion.candidate_id != candidate.id()
            || promotion.previous_main != candidate.main
            || promotion.tree != candidate.tree
            || !valid_sha(&promotion.head)
            || was_known_main
            || !valid_digest(&promotion.evidence_digest)
            || !exact_head_or_merge
            || candidate.missing_carries().next().is_some()
        {
            return Err("promotion does not match the qualified candidate and main".into());
        }
        let active = self.active.take().expect("validated active candidate");
        self.covered += active.commits.len();
        for repair in active.repairs {
            self.unpropagated
                .insert(repair.defect_digest.clone(), repair);
        }
        self.unpropagated.retain(|_, repair| {
            !active
                .commits
                .iter()
                .any(|commit| commit.oid == repair.forward_integration)
        });
        self.promotions.push(promotion.clone());
        self.requalified_main = None;
        Ok(())
    }

    pub fn oldest_pending_at(&self) -> Option<u64> {
        self.commits[self.covered..]
            .iter()
            .flat_map(|commit| commit.obligations.iter().map(|item| item.merged_at))
            .min()
    }
}

fn next_revision(current: u64) -> Result<u64, String> {
    current
        .checked_add(1)
        .ok_or_else(|| "QA candidate revision overflow".into())
}

#[cfg(test)]
mod tests;
