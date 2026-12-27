//! Durable external actions. Never hold the journal lock during GitHub I/O.
use super::*;
use crate::factory::promotion::persist_main_qa_clearance;
use promote::{Action, Progress, RemoteWriter, Target};
use std::path::Path;

impl Coordinator {
    /// Persist at a drained, qualified baseline. A shadow cursor cannot be used.
    pub fn enroll(
        &mut self,
        policy: &Policy,
        first_planner: u64,
        baseline: &MainQaClearance,
    ) -> Result<(), String> {
        policy.validate()?;
        if first_planner == 0
            || self.activation.is_some()
            || self.sequence != 0
            || self.queue.pending_commits() != 0
            || policy.project != "brados-live"
            || baseline.repository != "carterbs/brad-os"
            || baseline.commit != self.queue.main()
            || baseline.candidate != self.queue.integration_base()
            || !self
                .queue
                .matches_baseline(&baseline.tree, &baseline.evidence_digest)
        {
            return Err("QA activation requires a matching certified baseline".into());
        }
        self.activation = Some((hash(policy), first_planner));
        Ok(())
    }

    pub fn allows_deferred(&self, policy: &Policy, planner_run: u64) -> bool {
        self.activation.as_ref().is_some_and(|(digest, first)| {
            *first > 0 && planner_run >= *first && hash(policy) == *digest
        })
    }

    /// A journal proves enrollment, but not that an independent consumer is running.
    pub(in crate::factory) fn consumer_ready(
        &self,
        policy: &Policy,
        planner: u64,
        now: u64,
    ) -> bool {
        self.drift_fence.is_none()
            && self.allows_deferred(policy, planner)
            && self
                .last_poll
                .and_then(|at| now.checked_sub(at))
                .is_some_and(|age| age < 120)
    }

    pub(in crate::factory) fn record_poll(
        &mut self,
        policy: &Policy,
        now: u64,
    ) -> Result<(), String> {
        if self.drift_fence.is_some()
            || now == 0
            || !self.allows_deferred(policy, u64::MAX)
            || self.last_poll.is_some_and(|at| at > now)
        {
            return Err("consumer clock or enrollment changed".into());
        }
        self.last_poll = Some(now);
        Ok(())
    }

    pub(super) fn target(&self) -> Result<Target, String> {
        let c = self.candidate()?;
        Ok(Target {
            candidate_id: c.id(),
            predecessor: c.main.clone(),
            head: c.head.clone(),
            tree: c.tree.clone(),
        })
    }

    /// Pin the source tree before publication or testing. A prior main merge
    /// wrapper needs a two-parent candidate for strict protected CI.
    pub fn pin(&mut self, repo: &Path) -> Result<&Candidate, String> {
        let c = self.candidate()?;
        if self.drift_fence.is_some() || self.active_run.is_some() || self.cleared() {
            return Err("cannot repin after launch".into());
        }
        if c.carrier.is_some() || c.main == c.base || !c.repairs.is_empty() {
            return self.candidate();
        }
        let id = c.id();
        if self.queue.preserves_main() {
            let (carrier, carried) = promote::preserve_main(repo, c)?;
            self.queue.attach_preserved_main(&id, carrier, carried)
        } else if c.missing_carries().next().is_some() {
            let (carrier, carried) = promote::carry_forward(repo, c)?;
            self.queue.attach_carried(&id, carrier, carried)
        } else {
            let carrier = promote::carrier(repo, &self.target()?, &c.base)?;
            self.queue.attach_carrier(&id, carrier)
        }
    }

    /// Read back after a lost response. An identical action cannot be sent
    /// twice, even when the first write returned an error or a timeout.
    pub(super) fn arm(&mut self, target: &Target, action: &Action) -> Result<(), String> {
        if self.drift_fence.is_some() || self.target()? != *target {
            return Err("candidate advanced during preflight".into());
        }
        let kind = match action {
            Action::PublishRef(_) => 0,
            Action::OpenPull(_) => 1,
            Action::MergePull { .. } => 2,
            Action::AuthorizeMerge { .. } => 3,
        };
        let key = hash(&(target, kind));
        if self.sent.contains_key(&key) {
            return Err("uncertain promotion requires readback".into());
        }
        self.sent.insert(key, action.clone());
        Ok(())
    }

    /// The verified proof must be collected again after a restart. Never
    /// reconstruct proof authority from the worker report alone.
    pub fn advance(
        dir: &Path,
        remote: &mut impl RemoteWriter,
        trust: Option<&TrustedProof>,
    ) -> Result<Progress, String> {
        let state: Self = journal::read(dir)?.ok_or("uninitialized QA coordinator")?;
        if state.drift_fence.is_some() {
            return Err("protected main needs requalification".into());
        }
        let target = state.target()?;
        let candidate = state.candidate()?;
        if candidate.missing_carries().next().is_some() {
            return Err("missing earlier release fixes".into());
        }
        let proof = match (&state.clearance, trust) {
            (Some(saved), Some(host)) => {
                let (digest, report) = state
                    .reports
                    .get(&state.sequence)
                    .ok_or("missing verified QA report")?;
                let criteria = candidate
                    .obligations()
                    .map(|o| (o.issue, o.intent.criteria.clone()))
                    .collect();
                let proof = report.verify(
                    &candidate.head,
                    &candidate.tree,
                    state.sequence,
                    &criteria,
                    host,
                )?;
                if !proof.passed()
                    || *digest != proof.digest()
                    || digest != saved
                    || !state.defects.blockers(&proof).is_empty()
                {
                    return Err("QA receipt has changed".into());
                }
                Some(proof)
            }
            _ => None,
        };
        let progress = promote::plan(&target, proof.as_ref(), remote)?;
        match &progress {
            Progress::Action(action) => {
                promote::execute(&target, proof.as_ref(), action, remote, |action| {
                    journal::transact(dir, |current: Option<Self>| {
                        let mut current = current.ok_or("lost QA coordinator")?;
                        if current.clearance != state.clearance {
                            return Err("QA changed before write".into());
                        }
                        current.arm(&target, action)?;
                        Ok((current, ()))
                    })
                })?
            }
            Progress::Promoted(observation) => journal::transact(dir, |current: Option<Self>| {
                let mut current = current.ok_or("lost QA coordinator")?;
                current.confirm(observation)?;
                Ok((current, ()))
            })?,
            _ => {}
        }
        Ok(progress)
    }

    /// Re-exporting the same exact receipt after a crash is safe.
    pub fn export(&self, dir: &Path, repo: &Path) -> Result<(), String> {
        let receipt = self
            .delivered_to_main
            .get(self.queue.main())
            .ok_or("no confirmed main promotion")?;
        persist_main_qa_clearance(dir, repo, receipt)
    }
}
