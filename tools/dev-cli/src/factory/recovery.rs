//! Receipts bind an exact failed attempt, including after a later retry.
//! Never interpret a live question as a terminal provider observation.
use super::*;

mod review;
pub use review::ReviewedRepair;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Recovery {
    ReviewOnce(ReviewedRepair),
    RecheckFinding(ReviewedRepair),
    CompleteFinding(ReviewedRepair),
    RetryOnce {
        revision: u64,
        digest: String,
        head: String,
        readiness: String,
        rationale: String,
    },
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
        self.confirm_stop(issue, key, run, false)
    }

    fn confirm_stop(&self, issue: u64, key: &str, run: u64, retry: bool) -> Result<(), String> {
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
                && r.stopped.is_some()
                && r.quarantine.is_none()
                && (if retry {
                    i.phase == Phase::Active && t.spec.kind == Kind::Code
                    && i.intent.artifact.is_none()
                    && t.retries == 2
                    && matches!(&t.status,Status::Blocked(reason) if reason=="retry budget exhausted")
                    && matches!(&r.phase,RunPhase::Stopped(reason) if reason=="Transient")
                    // Automatic backoff never writes feedback. A successor of
                    // a manually released exhaustion cannot buy another retry.
                    && r.parent.is_some_and(|n| !self.feedback.contains_key(&n))
                } else {
                    matches!(&r.phase,RunPhase::Stopped(reason) if reason=="blocked")
                        || (matches!(&r.phase, RunPhase::Stopped(reason) if reason == "Submitted")
                            && self.recheck_receipt(Some(run)).is_some_and(|receipt| {
                                receipt
                                    .recheck
                                    .as_ref()
                                    .is_some_and(|recheck| recheck.published_conflict.is_some())
                            }))
                })
                && match (r.started, r.session.as_deref()) {
                    (None, None) => retry,
                    (Some(_), Some(s)) => codex::Binding::restore(s).is_ok_and(|b| b.run() == run),
                    _ => false,
                }
                && !self.attention.contains(&run)
                && !self.recovering.contains(&run)
                && !self.runs.values().any(|other| {
                    other.issue == issue && other.key == key && other.stopped.is_none()
                }),
            "requires the current confirmed stopped blocked attempt",
        )
    }
    /// Eligibility only. No authority or readiness is inferred from this view.
    pub fn stopped_recovery(&self, issue: u64, key: &str, run: u64) -> Option<&'static str> {
        if self.paused.contains(&issue) {
            return None;
        }
        if self.confirm_blocked(issue, key, run).is_ok() {
            return Some("guidance");
        }
        self.confirm_stop(issue, key, run, true)
            .ok()
            .map(|_| "retry_once")
    }

    /// Read-only preflight. The reducer repeats this on the transaction snapshot.
    pub fn recovery_command(
        &self,
        issue: u64,
        key: &str,
        run: u64,
        action: &Recovery,
    ) -> Result<Command, String> {
        if !matches!(
            action,
            Recovery::ReviewOnce(_) | Recovery::RecheckFinding(_) | Recovery::CompleteFinding(_)
        ) {
            self.confirm_stop(
                issue,
                key,
                run,
                matches!(action, Recovery::RetryOnce { .. }),
            )?;
        }
        require(
            !self.paused.contains(&issue),
            "requires the current confirmed stopped blocked attempt",
        )?;
        let i = self.issues.get(&issue).ok_or("unknown issue")?;
        match action {
            Recovery::ReviewOnce(request)
            | Recovery::RecheckFinding(request)
            | Recovery::CompleteFinding(request) => request.resolve(self, issue, key, run, action),
            Recovery::RetryOnce {
                revision,
                digest,
                head,
                readiness,
                rationale,
            } => {
                require(
                    i.revision == *revision
                        && i.digest == *digest
                        && i.head == *head
                        && nonempty(readiness)
                        && nonempty(rationale),
                    "retry needs current scope and verified readiness",
                )?;
                let reason = format!("One authorized retry. Readiness: {readiness}\n{rationale}");
                require(reason.len() <= 4096, "feedback exceeds 4096 bytes")?;
                Ok(Command::Resolve {
                    issue,
                    key: Some(key.into()),
                    reason,
                })
            }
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

#[cfg(test)]
mod tests {
    use super::{super::fixtures::*, *};

    #[test]
    fn retry_preserves_other_claims_and_never_releases_a_hold() {
        let step = |s: &Snapshot, actor, command, at| {
            decide(
                s,
                &Envelope {
                    actor,
                    command,
                    at,
                    expected: Some(s.version),
                    ..agree(1)
                },
                &policy(),
            )
            .unwrap()
            .state
        };
        let mut s = Snapshot::default();
        // Two unrelated unbound launches stay reserved throughout recovery.
        for id in [280, 281, 1] {
            s = step(&s, Actor::Dot, agree(id).command, 0);
        }
        s = step(
            &s,
            Actor::Provider,
            Command::Observe {
                run: 3,
                report: Report::Plan(plan()),
            },
            0,
        );
        for (run, at) in [(4, 30), (5, 150), (6, 150)] {
            s = step(
                &s,
                Actor::Provider,
                Command::Observe {
                    run,
                    report: Report::Transient,
                },
                s.now,
            );
            s = step(&s, Actor::Provider, Command::Tick, at);
        }
        let i = &s.issues[&1];
        let action = Recovery::RetryOnce {
            revision: i.revision,
            digest: i.digest.clone(),
            head: i.head.clone(),
            readiness: "qualification passed".into(),
            rationale: "preflight restored".into(),
        };
        let recover = Command::RecoverTask {
            issue: 1,
            key: "a".into(),
            run: 6,
            action: action.clone(),
        };
        let held = step(
            &s,
            Actor::Dot,
            Command::Hold {
                issue: 1,
                reason: "release hold".into(),
            },
            150,
        );
        assert!(held.recovery_command(1, "a", 6, &action).is_err());
        assert_eq!(held.stopped_recovery(1, "a", 6), None);
        for n in [1, 2] {
            assert!(s
                .recovery_command(s.runs[&n].issue, "plan", n, &action)
                .is_err());
        }
        for phase in [
            RunPhase::Unknown,
            RunPhase::Running,
            RunPhase::Escalated,
            RunPhase::Draining,
            RunPhase::Stopped("blocked".into()),
        ] {
            let mut bad = s.clone();
            bad.runs.get_mut(&6).unwrap().phase = phase;
            assert!(bad.recovery_command(1, "a", 6, &action).is_err());
        }
        for id in [280, 281] {
            let mut bad = s.clone();
            bad.runs.get_mut(&6).unwrap().session = Some(
                serde_json::to_string(
                    &codex::Binding::new(id, "other".into(), "turn".into()).unwrap(),
                )
                .unwrap(),
            );
            assert!(bad.recovery_command(1, "a", 6, &action).is_err());
        }
        let next = step(&s, Actor::Dot, recover, 150);
        for n in [1, 2, 6] {
            assert_eq!(next.runs[&n], s.runs[&n]);
        }
        for id in [280, 281] {
            assert_eq!(next.issues[&id], s.issues[&id]);
        }
        assert_eq!(next.ledger, s.ledger);
        assert_eq!(next.runs[&7].parent, Some(6));
        assert_eq!(next.issues[&1].head, i.head);
        assert_eq!(next.issues[&1].digest, i.digest);
        assert_eq!(next.issues[&1].graph, i.graph);
    }
}
