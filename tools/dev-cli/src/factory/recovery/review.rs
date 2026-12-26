//! An independent finding is terminal for both runs. Authorize just the
//! original writer to address it. Never grant acceptance or change scope.
use super::*;

// The original run is superseded atomically. Its existing feedback survives
// older snapshot writers. A matching note can only deny, never grant a retry.
const USED: &str = "One authorized repair after independent review ";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReviewedRepair {
    pub review: u64,
    pub revision: u64,
    pub digest: String,
    pub head: String,
    pub rationale: String,
}

impl ReviewedRepair {
    pub(super) fn resolve(
        &self,
        s: &Snapshot,
        issue: u64,
        key: &str,
        run: u64,
        action: &Recovery,
    ) -> Result<Command, String> {
        let recheck = !matches!(action, Recovery::ReviewOnce(_));
        let complete = matches!(action, Recovery::CompleteFinding(_));
        let i = s.issues.get(&issue).ok_or("unknown issue")?;
        let t = i.tasks.get(key).ok_or("unknown writer")?;
        let reviewer = s.runs.get(&self.review).ok_or("unknown review")?;
        let review = i.tasks.get(&reviewer.key).ok_or("obsolete review")?;
        let binding = |id, outcome: &str| {
            let r = s.runs.get(&id)?;
            let b = codex::Binding::restore(r.session.as_deref()?).ok()?;
            (r.issue == issue
                && r.revision == i.revision
                && r.started.is_some()
                && r.stopped.is_some()
                && b.run() == id
                && matches!(&r.phase,RunPhase::Stopped(reason) if reason == outcome))
            .then_some(b)
        };
        let writer = binding(run, "Submitted").ok_or("unconfirmed submission")?;
        let inspector = binding(self.review, "Finding").ok_or("unconfirmed finding")?;
        let finding = s.feedback.get(&run).ok_or("missing finding")?;
        let blocked = if complete {
            format!("Repair stopped (missing stable defect identity). {finding}")
        } else {
            finding.clone()
        };
        require(
            i.phase == Phase::Active
                && i.pr.is_none()
                && i.intent.artifact.is_none()
                && i.revision == self.revision
                && i.digest == self.digest
                && i.head == self.head
                && s.recovering.is_empty()
                && service::resolution::settled(s, issue)
                && i.tasks
                    .values()
                    .filter(|v| v.spec.kind == Kind::Code)
                    .count()
                    == 1
                && t.spec.kind == Kind::Code
                && t.retries == 0
                && s.runs[&run].key == key
                && s.proof_owner(run).is_some()
                && i.tasks.iter().all(|(k, task)| {
                    k == key || matches!(task.status, Status::Waiting | Status::Satisfied(_))
                })
                && matches!(&t.status, Status::Blocked(text) if text == &blocked)
                && (recheck
                    || !s.runs.iter().any(|(n, r)| {
                        r.issue == issue
                            && r.key == key
                            && r.revision == i.revision
                            && s.feedback.get(n).is_some_and(|note| note.starts_with(USED))
                    })),
            "requires a settled, unused reviewed submission",
        )?;
        require(
            writer.thread() != inspector.thread()
                && self.review > run
                && review.spec.kind == Kind::Review
                && review.spec.review.as_deref() == Some(key)
                && review.last == Some(self.review)
                && review.status == Status::Waiting
                && reviewer.deps.keys().eq(review.spec.deps.iter())
                && reviewer.deps.get(key) == Some(&run)
                && reviewer.deps.iter().all(|(k, n)| {
                    k == key
                        || i.tasks
                            .get(k)
                            .is_some_and(|v| v.status == Status::Satisfied(*n))
                })
                && s.assigned_sources.get(&self.review) == Some(&self.head)
                && finding
                    .strip_prefix(&format!("Finding from {}: ", reviewer.key))
                    .is_some_and(responsibility::safe_note)
                && responsibility::safe_note(&self.rationale),
            "requires exact independent finding and bounded guidance",
        )?;
        let assigned = s.assigned_sources.get(&run).ok_or("missing source")?;
        s.proofs
            .get(&run)
            .ok_or("missing evidence")?
            .validate(&t.spec, assigned)?;
        if recheck {
            require(
                reviewer.quarantine.is_none()
                    && review.spec.contract.is_some()
                    && review.retries == 0
                    && s.legacy_review_eligible(self.review, run, key, complete),
                "requires a metered, unresolved legacy finding on a changed candidate",
            )?;
            // Preserve both findings. A new inspector must determine whether
            // this outstanding report is a repeat or demonstrates progress.
            return Ok(Command::Resolve {
                issue,
                key: Some(reviewer.key.clone()),
                reason: format!(
                    "{}{} on the assigned head. Reassess the open finding below. Compare it to the previous defect in repair_history. Reuse the original evidence where sufficient and verify any missing facts. Submit only if the assigned criteria pass. Otherwise report the finding with the defect identity and any verified prior fix.\n{finding}",
                    review_progress::RECHECK, self.review
                ),
            });
        }
        let reason = format!(
            "{USED}{} for run {run} at {}. Address the finding and submit for fresh review. {}\n{finding}",
            self.review, self.head, self.rationale
        );
        require(reason.len() <= 4096, "feedback exceeds 4096 bytes")?;
        Ok(Command::Resolve {
            issue,
            key: Some(key.into()),
            reason,
        })
    }
}
