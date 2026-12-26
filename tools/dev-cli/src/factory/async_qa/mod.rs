//! Host-owned asynchronous QA. Shadow observations can never certify a release.
pub mod backlog;
pub mod defects;
mod drift;
pub mod evidence;
pub mod ingest;
pub mod journal;
mod lifecycle;
pub mod pipeline;
pub mod promote;
mod qualification;
pub mod runtime;
pub mod shadow;
pub mod status;
pub mod worker;

use super::{hash, promotion::MainQaClearance, Policy, Snapshot};
use backlog::{Backlog, Baseline, Candidate, Commit, Promotion, Repair};
use defects::Defects;
use evidence::{Evidence, TrustedProof};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
#[cfg(test)]
use std::collections::BTreeSet;

/// This record belongs to the operator. A worker may submit only Evidence.
/// Hold the journal lock across each transition, never across a worker turn.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Coordinator {
    queue: Backlog,
    activation: Option<(String, u64)>,
    #[serde(default)]
    last_poll: Option<u64>,
    /// An observed main move fences the old candidate even if the new
    /// protected predecessor cannot yet be qualified.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    drift_fence: Option<String>,
    sent: BTreeMap<String, promote::Action>,
    defects: Defects,
    sequence: u64,
    active_run: Option<u64>,
    dispatch: runtime::Dispatch,
    // Keep independent attempt identities across repairs and inconclusive runs.
    reports: BTreeMap<u64, (String, Evidence)>,
    clearance: Option<String>,
    delivered_to_main: BTreeMap<String, MainQaClearance>,
}

impl Coordinator {
    pub fn new(baseline: Baseline) -> Result<Self, String> {
        Ok(Self {
            queue: Backlog::from_baseline(baseline)?,
            activation: None,
            last_poll: None,
            drift_fence: None,
            sent: BTreeMap::new(),
            defects: Defects::default(),
            sequence: 0,
            active_run: None,
            dispatch: Default::default(),
            reports: BTreeMap::new(),
            clearance: None,
            delivered_to_main: BTreeMap::new(),
        })
    }

    pub fn enqueue(&mut self, delta: &[Commit], now: u64) -> Result<(), String> {
        self.queue.ingest(delta)?;
        self.queue.plan(now)?;
        Ok(())
    }

    pub fn candidate(&self) -> Result<&Candidate, String> {
        self.queue
            .active()
            .ok_or_else(|| "no active QA batch".into())
    }

    /// Reopening an armed claim never redispatches it. Only observed termination
    /// of that exact run permits retirement after an uncertain launch.
    pub fn claim(&mut self) -> Result<(Candidate, u64), String> {
        let c = self.candidate()?;
        if self.drift_fence.is_some()
            || self.active_run.is_some()
            || self.cleared()
            || c.missing_carries().next().is_some()
        {
            return Err("candidate is already claimed, cleared or missing a repair".into());
        }
        let c = c.clone();
        self.sequence = self
            .sequence
            .checked_add(1)
            .ok_or("QA sequence exhausted")?;
        self.dispatch = Default::default();
        self.active_run = Some(self.sequence);
        Ok((c, self.sequence))
    }
    fn retire(&mut self, run: u64) -> Result<(), String> {
        if self.active_run != Some(run) {
            return Err("wrong QA owner".into());
        }
        self.active_run = None;
        Ok(())
    }
    pub fn cleared(&self) -> bool {
        self.clearance.is_some() && self.drift_fence.is_none()
    }

    pub fn finish(
        &mut self,
        report: &Evidence,
        host: &TrustedProof,
        includes: impl Fn(&str, &str) -> Result<bool, String>,
    ) -> Result<(), String> {
        let c = self.candidate()?;
        let run = self
            .active_run
            .filter(|_| self.drift_fence.is_none())
            .ok_or("no current QA worker for this candidate")?;
        let criteria = c
            .obligations()
            .map(|o| (o.issue, o.intent.criteria.clone()))
            .collect();
        let verified = report.verify(&c.head, &c.tree, run, &criteria, host)?;
        let mut defects = self.defects.clone();
        defects.record(&verified)?;
        defects.record_retest(&verified, includes)?;
        let digest = verified.digest();
        let passed = verified.passed() && defects.blockers(&verified).is_empty();
        self.reports.insert(run, (digest.clone(), report.clone()));
        self.defects = defects;
        self.clearance = passed.then_some(digest);
        self.active_run = None;
        Ok(())
    }
    pub fn proposals(&self, s: &Snapshot) -> Result<Vec<defects::PendingProposal>, String> {
        self.defects.proposals(s)
    }

    /// Queue only ordinary inert worker proposals. The normal scheduler still
    /// owns acceptance, rejection, scope and dispatch. A lost reply is recovered
    /// by checking the mailbox before generating another timestamp.
    pub(in crate::factory) fn submit_proposals(
        &self,
        db: &mut super::store::Store,
        s: &Snapshot,
    ) -> Result<(), String> {
        const SOURCE: &str = "candidate-qa";
        for proposal in self.proposals(s)? {
            let command = proposal.command();
            if let Some((old, status)) = db.mailbox_status(SOURCE, &proposal.key)? {
                if old.command != command
                    || old.actor != super::Actor::Worker
                    || status == "rejected"
                {
                    return Err("candidate defect mailbox conflict".into());
                }
                continue;
            }
            db.enqueue(&super::Envelope {
                source: SOURCE.into(),
                id: proposal.key,
                actor: super::Actor::Worker,
                expected: None,
                at: s.now,
                schema: 1,
                command,
            })?;
        }
        Ok(())
    }

    /// Caller provides observations of both protected branches, not worker claims.
    pub fn repair(
        &mut self,
        repair: Repair,
        linked_issue: u64,
        s: &Snapshot,
        includes: impl Fn(&str, &str) -> Result<bool, String>,
    ) -> Result<(), String> {
        if self.drift_fence.is_some() || self.active_run.is_some() || self.cleared() {
            return Err("cannot change a running or cleared candidate".into());
        }
        let id = self.candidate()?.id();
        let mut defects = self.defects.clone();
        let key = &repair.defect_digest;
        if defects.origin(key) != Some(repair.issue) {
            return Err("repair belongs to a different feature".into());
        }
        defects.record_fix(key, linked_issue, &repair.head, &repair.tree, s, &includes)?;
        defects.record_propagation(key, &repair.forward_integration, includes)?;
        self.queue.revise(&id, repair)?;
        self.defects = defects;
        Ok(())
    }
    /// A protected read-back precedes this transition. Persist the result before
    /// exporting the receipt so a crash cannot authorize a different tree.
    fn confirm(&mut self, observed: &Promotion) -> Result<MainQaClearance, String> {
        let c = self.candidate()?;
        if !self.cleared() || self.clearance.as_ref() != Some(&observed.evidence_digest) {
            return Err("unverified promotion receipt".into());
        }
        let record = MainQaClearance {
            repository: "carterbs/brad-os".into(),
            commit: observed.head.clone(),
            tree: c.tree.clone(),
            candidate: c.head.clone(),
            evidence_digest: observed.evidence_digest.clone(),
        };
        self.queue.confirm_promotion(observed)?;
        self.delivered_to_main
            .insert(record.commit.clone(), record.clone());
        self.clearance = None;
        Ok(record)
    }
}
#[cfg(test)]
mod tests;
