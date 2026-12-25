//! Rebuild the executor's work list from the durable snapshot. A time limit
//! prompts another read. Only a terminal observation releases a generation.
use super::*;
#[cfg(test)]
mod tests;

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub struct NextAction {
    pub issue: u64,
    pub revision: u64,
    pub task: Option<String>,
    pub generation: Option<u64>,
    pub action: Action,
}
#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub enum Action {
    Dispatch,
    Observe,
    Reconcile,
    Drain,
    InspectStopped,
    CheckEvidence,
    ConfirmPublication,
    ReadPr,
    CheckGate,
    ConfirmMerge,
    VerifySource,
    WaitForInput(ExternalInput),
    Replan(ExternalInput),
    WaitForTask(String),
    Refill,
    RetryAt(u64),
    Capacity(String),
    Held,
    Decision,
}
impl Snapshot {
    /// Only a closed, acyclic graph of waits can inherit a blocker. Check every
    /// open task, so one blocked branch cannot hide an independent runnable root.
    pub(super) fn release_idle(&self) -> bool {
        self.attention.is_empty()
            && self.recovering.is_empty()
            && self.runs.values().all(|r| {
                // A cancelled issue retains the identity mismatch for audit after termination.
                r.stopped.is_some()
                    && matches!(r.phase, RunPhase::Stopped(_))
                    && (r.quarantine.is_none()
                        || self
                            .issues
                            .get(&r.issue)
                            .is_some_and(|i| i.phase == Phase::Cancelled))
            })
            && self
                .reconciliations
                .values()
                .all(|c| c.observed_base.is_some())
            && self
                .pending
                .values()
                .all(|e| matches!(e, Effect::Release(_)))
            && self.issues.iter().all(|(&id, i)| match i.phase {
                Phase::Merged(_) | Phase::Verified | Phase::Cancelled => true,
                Phase::Active | Phase::Planning | Phase::Blocked(_) => self.held_for_release(id, i),
                Phase::Candidate | Phase::Merging | Phase::Cancelling => false,
            })
    }

    fn held_for_release(&self, id: u64, i: &Issue) -> bool {
        let graph = i.tasks.iter().map(|(k, t)| (k, &t.spec)).collect();
        if plan::check_dependencies(&graph).is_err() {
            return false;
        }
        let mut held = matches!(i.phase, Phase::Blocked(_));
        let mut available = None;
        for (key, task) in &i.tasks {
            // Admission excludes stale references and cycles across issues.
            // A retry must use its frozen receipts, never a newer producer.
            if let Some(contract) = task.spec.contract.as_ref().filter(|c| !c.inputs.is_empty()) {
                if task.last.is_some() {
                    if self.resolved_inputs(id, &task.spec).is_none() {
                        return false;
                    }
                } else {
                    let inputs = available
                        .get_or_insert_with(|| self.available_inputs(id).into_iter().collect());
                    if !contract.inputs.is_subset(inputs) {
                        return false;
                    }
                }
            }
            match task.status {
                Status::Satisfied(_) => continue,
                Status::Blocked(_)
                    if !task
                        .last
                        .is_some_and(|n| service::ownership::eligible(self, id, key, n)) => {}
                Status::Waiting => match self.pending_input(id, task) {
                    Some(Action::WaitForInput(_)) => {}
                    None if task
                        .spec
                        .deps
                        .iter()
                        .any(|k| !matches!(i.tasks[k].status, Status::Satisfied(_))) => {}
                    _ => return false,
                },
                _ => return false,
            }
            held = true;
        }
        held
    }

    fn pending_input(&self, id: u64, t: &Task) -> Option<Action> {
        let i = &self.issues[&id];
        let source = self.needs_source(id);
        let contract = t.spec.contract.as_ref()?;
        let inputs = i
            .tasks
            .values()
            .filter_map(|peer| peer.spec.contract.as_ref())
            .flat_map(|c| &c.inputs)
            .filter(|edge| {
                source && matches!(edge.output, OutputKind::Change | OutputKind::Integration)
            })
            .chain(contract.inputs.iter().filter(|_| {
                !t.last
                    .is_some_and(|n| self.consumed_inputs.contains_key(&n))
            }));
        let mut pending = None;
        for edge in inputs {
            if self.delivered_input(id, edge).is_some() {
                continue;
            }
            if self.issues.get(&edge.issue).is_none_or(|producer| {
                producer.revision != edge.revision
                    || matches!(producer.phase, Phase::Cancelled | Phase::Cancelling)
                    || (!self.paused.contains(&edge.issue)
                        && matches!(producer.phase, Phase::Verified | Phase::Merged(_)))
            }) {
                return Some(Action::Replan(edge.clone()));
            }
            pending.get_or_insert_with(|| Action::WaitForInput(edge.clone()));
        }
        pending.or_else(|| source.then_some(Action::VerifySource))
    }
    // A dependency can be revised or cancelled before the first assignment.
    // Never silently substitute a different revision or reopen a frozen receipt.
    pub(super) fn block_stale_inputs(&mut self) {
        let mut invalid = Vec::new();
        for (&id, i) in &self.issues {
            if i.phase != Phase::Active || self.paused.contains(&id) {
                continue;
            }
            for (key, t) in &i.tasks {
                if t.spec.contract.is_some()
                    && matches!(
                        t.status,
                        Status::Waiting | Status::Ready { .. } | Status::Backoff(_)
                    )
                {
                    if let Some(Action::Replan(edge)) = self.pending_input(id, t) {
                        invalid.push((id, key.clone(), edge));
                    }
                }
            }
        }
        for (id, key, edge) in invalid {
            let reason = format!(
                "Replan unavailable input {}@{} task {}",
                edge.issue, edge.revision, edge.task
            );
            self.issues
                .get_mut(&id)
                .unwrap()
                .tasks
                .get_mut(&key)
                .unwrap()
                .status = Status::Blocked(reason.clone());
            self.events
                .push(format!("issue {id} task {key} blocked: {reason}"));
        }
    }
    fn task_action(&self, p: &Policy, id: u64, t: &Task) -> Option<Action> {
        let i = &self.issues[&id];
        let key = &t.spec.key;
        Some(match t.status {
            Status::Satisfied(_) => return None,
            Status::Assigned(n) if self.attention.contains(&n) => Action::Decision,
            Status::Assigned(n) => match self.runs[&n].phase {
                RunPhase::Draining => Action::Drain,
                RunPhase::Launching if !self.paused.contains(&id) => Action::Dispatch,
                RunPhase::Launching => Action::Held,
                RunPhase::Running => Action::Observe,
                RunPhase::Unknown | RunPhase::Escalated => Action::Reconcile,
                RunPhase::Stopped(_) => Action::Decision,
            },
            Status::Integrating(_) => Action::ConfirmPublication,
            _ if self.paused.contains(&id) => Action::Held,
            Status::Checking(_) => Action::CheckEvidence,
            Status::Backoff(at) => Action::RetryAt(at),
            Status::Blocked(_)
                if t.last
                    .is_some_and(|run| service::ownership::eligible(self, id, key, run)) =>
            {
                Action::InspectStopped
            }
            Status::Blocked(_) => self
                .pending_input(id, t)
                .filter(|a| matches!(a, Action::Replan(_)))
                .unwrap_or(Action::Decision),
            Status::Ready { .. } => self
                .wait_reason(p, id, key)
                .map(|why| Action::Capacity(why.into()))
                .unwrap_or(Action::Refill),
            Status::Waiting => {
                if let Some(a) = self.pending_input(id, t) {
                    a
                } else if let Some(k) = t
                    .spec
                    .deps
                    .iter()
                    .find(|k| !matches!(i.tasks[*k].status, Status::Satisfied(_)))
                {
                    Action::WaitForTask(k.clone())
                } else if !self.recovering.is_empty() {
                    Action::Capacity("reconciling claims".into())
                } else {
                    Action::Refill
                }
            }
        })
    }
    pub fn next_actions(&self, p: &Policy) -> Vec<NextAction> {
        let mut actions = Vec::new();
        for (&id, i) in &self.issues {
            let next = match i.phase {
                Phase::Cancelled | Phase::Verified | Phase::Merged(_) => continue,
                Phase::Merging => Action::ConfirmMerge,
                Phase::Cancelling => Action::Drain,
                Phase::Blocked(_) => Action::Decision,
                Phase::Candidate if self.paused.contains(&id) => Action::Held,
                Phase::Candidate if i.pr.is_some() => Action::CheckGate,
                Phase::Candidate => Action::ReadPr,
                Phase::Planning | Phase::Active => {
                    for (key, t) in &i.tasks {
                        if let Some(action) = self.task_action(p, id, t) {
                            actions.push(NextAction {
                                issue: id,
                                revision: i.revision,
                                task: Some(key.clone()),
                                generation: t.last,
                                action,
                            });
                        }
                    }
                    continue;
                }
            };
            actions.push(NextAction {
                issue: id,
                revision: i.revision,
                task: None,
                generation: None,
                action: next,
            });
        }
        actions
    }
    pub(super) fn needs_tick(&self, p: &Policy, at: u64) -> bool {
        self.next_actions(p).iter().any(|step| match step.action {
            Action::RetryAt(until) => until <= at,
            Action::Refill => true,
            _ => false,
        })
    }
}
