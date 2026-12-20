//! Receipts bind an exact failed attempt, including after a later retry.
//! Never interpret a live question as a terminal provider observation.
use super::*;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Recovery {
    Guide {
        rationale: String,
        options: Option<[String; 2]>,
    },
    Revise {
        current_digest: String,
        proposal: String,
        digest: String,
        owner_decision: String,
    },
}

impl Snapshot {
    pub(super) fn confirm_blocked(&self, issue: u64, key: &str, run: u64) -> Result<(), String> {
        let i = self.issues.get(&issue).ok_or("unknown issue")?;
        let t = i.tasks.get(key).ok_or("unknown task")?;
        let r = self.runs.get(&run).ok_or("unknown run")?;
        require(
            matches!(i.phase, Phase::Planning | Phase::Active)
                && matches!(t.status, Status::Blocked(_))
                && t.last == Some(run)
                && r.issue == issue
                && r.key == key
                && r.revision == i.revision
                && matches!(&r.phase,RunPhase::Stopped(reason) if reason=="blocked")
                && r.started.is_some()
                && r.stopped.is_some()
                && r.quarantine.is_none()
                && r.session
                    .as_deref()
                    .and_then(|s| codex::Binding::restore(s).ok())
                    .is_some_and(|b| b.run() == run)
                && !self.attention.contains(&run)
                && !self.recovering.contains(&run)
                && !self.runs.values().any(|other| {
                    other.issue == issue && other.key == key && other.stopped.is_none()
                }),
            "requires the current confirmed stopped blocked attempt",
        )
    }
    /// Read-only preflight. The reducer repeats this on the transaction snapshot.
    pub fn recovery_command(
        &self,
        issue: u64,
        key: &str,
        run: u64,
        action: &Recovery,
    ) -> Result<Command, String> {
        self.confirm_blocked(issue, key, run)?;
        require(
            !self.paused.contains(&issue),
            "requires the current confirmed stopped blocked attempt",
        )?;
        let i = &self.issues[&issue];
        match action {
            Recovery::Guide { rationale, options } => {
                let mut reason = rationale.clone();
                require(nonempty(rationale), "missing rationale")?;
                if let Some([a, b]) = options {
                    require(
                        nonempty(a) && nonempty(b) && a.trim() != b.trim(),
                        "need two distinct suggestions",
                    )?;
                    reason.push_str(&format!("\nOptional approaches. Choose based on evidence or use another in-scope solution.\n1. {a}\n2. {b}"));
                }
                require(reason.len() <= 4096, "feedback exceeds 4096 bytes")?;
                Ok(Command::Resolve {
                    issue,
                    key: Some(key.into()),
                    reason,
                })
            }
            Recovery::Revise {
                current_digest,
                proposal,
                digest,
                owner_decision,
            } => {
                require(
                    i.digest == *current_digest
                        && i.digest != *digest
                        && i.pr.is_none()
                        && !self.links.contains_key(proposal)
                        && nonempty(owner_decision)
                        && !self.consumed(owner_decision)
                        && !self.runs.iter().any(|(id, other)| {
                            other.issue == issue
                                && (other.stopped.is_none()
                                    || !matches!(other.phase, RunPhase::Stopped(_))
                                    || self.recovering.contains(id)
                                    || self.attention.contains(id))
                        }),
                    "revision needs a fresh decision, changed scope and a settled issue",
                )?;
                let text = self
                    .proposals
                    .get(proposal)
                    .ok_or("missing revision proposal")?;
                let intent: Intent = serde_json::from_str(text)
                    .map_err(|_| "revision requires a structured intent")?;
                intent.validate()?;
                require(hash(&intent) == *digest, "revision digest mismatch")?;
                require(
                    !self.rejects_decision(owner_decision, Some(proposal), &intent),
                    "proposal or decision was rejected",
                )?;
                Ok(Command::Amend {
                    issue,
                    intent,
                    digest: digest.clone(),
                    decision: owner_decision.clone(),
                })
            }
        }
    }
}
