//! Host-only decision. "Stopped" closes the scheduler claim, and does not
//! attest a provider receipt, cancellation, or a never-sent operation.
use super::*;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OwnerRetirement {
    pub issue: u64,
    pub key: String,
    pub run: u64,
    pub revision: u64,
    pub slot: u32,
    pub head: String,
    pub operation: String,
    pub digest: String,
    /// Reference to the owner's explicit inactivity confirmation and reset decision.
    pub inactive_confirmation: String,
}

impl OwnerRetirement {
    pub(super) fn retire(&self, s: &mut Snapshot) -> Result<(), String> {
        let i = s.issues.get_mut(&self.issue).ok_or("missing issue")?;
        let t = i.tasks.get_mut(&self.key).ok_or("missing task")?;
        let r = s.runs.get_mut(&self.run).ok_or("missing run")?;
        require(
            nonempty(&self.inactive_confirmation)
                && self.inactive_confirmation.len() <= 512
                && !s.paused.contains(&self.issue)
                && s.recovering.is_empty()
                && !s.attention.contains(&self.run)
                && i.phase == Phase::Active
                && i.pr.is_none()
                && i.intent.artifact.is_none()
                && i.digest == self.digest
                && i.head == self.head
                && i.revision == self.revision
                && t.spec.kind == Kind::Code
                && t.status == Status::Assigned(self.run)
                && t.last == Some(self.run)
                && r.issue == self.issue
                && r.key == self.key
                && r.slot == self.slot
                && r.revision == self.revision
                && r.phase == RunPhase::Escalated
                && r.started.is_none()
                && r.session.is_none()
                && r.stopped.is_none()
                && r.quarantine.is_none()
                && s.pending
                    .values()
                    .any(|e| matches!(e,Effect::Observe{run} if *run==self.run)),
            "requires owner confirmation for current escalated unbound Code claim",
        )?;
        r.phase = RunPhase::Stopped("owner-abandoned".into());
        r.stopped = Some(s.now);
        t.last = None;
        t.status = Status::Waiting;
        s.pending
            .retain(|_, e| !matches!(e,Effect::Observe{run} if *run==self.run));
        s.events.push(format!(
            "issue {} run {} abandoned on owner confirmation of inactivity, launch {}",
            self.issue, self.run, self.operation
        ));
        Ok(())
    }
}
