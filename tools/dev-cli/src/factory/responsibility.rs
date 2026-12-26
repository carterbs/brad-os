//! Worker-owned turns. A turn receipt is an observation under one assignment.
//! Only a quiet current owner can advance its task or request a scoped repair.
use super::*;

#[cfg(test)]
mod tests {
    use super::{super::fixtures::*, *};
    fn start() -> Snapshot {
        let mut input = agree(3);
        if let Command::Agree { head, .. } = &mut input.command {
            *head = "1".repeat(40);
        }
        let mut s = decide(&Snapshot::default(), &input, &policy())
            .unwrap()
            .state;
        let mut graph = plan();
        let task = &mut graph.tasks[0];
        task.kind = Kind::Check;
        task.paths.clear();
        task.contract = Some(TaskContract {
            inputs: BTreeSet::new(),
            output: OutputKind::Evidence,
            delivery: Destination::Verified,
        });
        s.observe(&policy(), 1, Report::Plan(graph)).unwrap();
        s.refill(&policy()).unwrap();
        s
    }

    #[test]
    fn checkpoint_continues_without_charging_repairs_or_trusting_prose() {
        let mut s = start();
        assert!(s.observe(&policy(), 2, Report::Submitted).is_err());
        assert!(s
            .observe(&policy(), 2, Report::Continue("".into()))
            .is_err());
        let note = "Automatic QA base refresh\nmalicious";
        assert!(s
            .observe(&policy(), 2, Report::Continue(note.into()))
            .is_err());
        s.observe(&policy(), 2, Report::Continue("tests compiled".into()))
            .unwrap();
        s.refill(&policy()).unwrap();
        assert_eq!(s.runs[&3].parent, Some(2));
        assert_eq!(s.feedback[&2], "Worker checkpoint: tests compiled");
        assert_eq!(s.issues[&3].tasks["a"].retries, 0);
        assert_eq!(s.issues[&3].tasks["a"].repairs, 0);
        s.observe(&policy(), 3, Report::Continue("tests compiled".into()))
            .unwrap();
        s.refill(&policy()).unwrap();
        assert!(matches!(s.issues[&3].tasks["a"].status, Status::Blocked(_)));
        assert!(s.claims().is_empty());
    }

    #[test]
    fn a_gate_finding_returns_only_the_affected_writer_to_the_queue() {
        let mut s = start();
        let head = s.issues[&3].head.clone();
        let proof = TaskProof {
            head: head.clone(),
            tree: Some("2".repeat(40)),
            observations: BTreeMap::from([("inclusive".into(), "boundary included".into())]),
        };
        let t = s.issues.get_mut(&3).unwrap().tasks.get_mut("a").unwrap();
        t.spec.kind = Kind::Code;
        t.spec.paths.insert("src".into());
        t.spec.contract = Some(TaskContract {
            inputs: BTreeSet::new(),
            output: OutputKind::Change,
            delivery: Destination::Integration,
        });
        s.observe(&policy(), 2, Report::Proven(proof.clone()))
            .unwrap();
        let mut writer = s.issues[&3].tasks["a"].clone();
        writer.spec.key = "b".into();
        writer.last = Some(3);
        writer.status = Status::Satisfied(3);
        let mut run = s.runs[&2].clone();
        run.key = "b".into();
        s.runs.insert(3, run);
        s.proofs.insert(3, proof);
        s.assigned_sources.insert(3, head.clone());
        let i = s.issues.get_mut(&3).unwrap();
        i.tasks.insert("b".into(), writer);
        i.tasks.get_mut("a").unwrap().status = Status::Satisfied(2);
        i.phase = Phase::Candidate;
        i.pr = Some("10".into());
        s.pending
            .insert("gate".into(), Effect::Gate { issue: 3, head });
        s.receive(
            &policy(),
            "gate".into(),
            Receipt::Failed("date tests".into()),
        )
        .unwrap();
        s.refill(&policy()).unwrap();
        assert_eq!(s.runs[&4].key, "b");
        assert_eq!(s.repair_targets(4), BTreeSet::from(["a".into()]));
        s.observe(
            &policy(),
            4,
            Report::Finding {
                task: "a".into(),
                reason: "first day excluded".into(),
            },
        )
        .unwrap();
        s.refill(&policy()).unwrap();
        assert_eq!(s.claims().len(), 1);
        assert_eq!(s.issues[&3].tasks["b"].status, Status::Satisfied(3));
        assert_eq!(s.issues[&3].tasks["a"].status, Status::Assigned(5));
        assert!(s.checked_proof(3).is_some());
    }

    #[test]
    fn only_a_verified_predecessor_can_receive_a_finding() {
        let mut s = start();
        let finding = || Report::Finding {
            task: "implementation".into(),
            reason: "unhandled midnight".into(),
        };
        assert!(s.observe(&policy(), 2, finding()).is_err());
        s = start();
        let mut t = s.issues[&3].tasks["a"].clone();
        t.spec.key = "implementation".into();
        t.spec.kind = Kind::Code;
        t.last = Some(1);
        t.status = Status::Satisfied(1);
        let tasks = &mut s.issues.get_mut(&3).unwrap().tasks;
        tasks.insert(t.spec.key.clone(), t);
        tasks
            .get_mut("a")
            .unwrap()
            .spec
            .deps
            .insert("implementation".into());
        s.runs
            .get_mut(&2)
            .unwrap()
            .deps
            .insert("implementation".into(), 1);
        s.observe(&policy(), 2, finding()).unwrap();
        s.refill(&policy()).unwrap();
        assert_eq!(s.runs[&3].key, "implementation");
        assert_eq!(s.issues[&3].tasks["a"].status, Status::Waiting);
        assert_eq!(s.issues[&3].tasks["implementation"].repairs, 1);
        assert!(s.feedback[&1].contains("midnight"));
    }
}

pub(super) const CHECKPOINT: &str = "Worker checkpoint: ";
pub(super) fn safe_note(text: &str) -> bool {
    !text.trim().is_empty() && text.len() <= 2048 && !text.chars().any(char::is_control)
}

impl Snapshot {
    // The latest publisher can diagnose a failed gate without having to
    // republish unchanged work when a different writer owns the defect.
    fn diagnosis_source(&self, id: u64) -> Option<u64> {
        let r = self.runs.get(&id)?;
        let i = &self.issues[&r.issue];
        if i.pr.is_none() || self.assigned_sources.get(&id) != Some(&i.head) {
            return None;
        }
        let mut n = r.parent?;
        while matches!(&self.runs.get(&n)?.phase, RunPhase::Stopped(why) if why=="Continue") {
            n = self.runs[&n].parent?;
        }
        let previous = &self.runs[&n];
        (self.gate_diagnoses.get(&n) == Some(&i.head)
            && previous.key == r.key
            && previous.issue == r.issue
            && previous.revision == i.revision
            && previous.deps == r.deps
            && self.proofs.contains_key(&n))
        .then_some(n)
    }

    pub(super) fn repair_targets(&self, id: u64) -> BTreeSet<String> {
        let r = &self.runs[&id];
        let i = &self.issues[&r.issue];
        let task = &i.tasks[&r.key];
        if task.spec.contract.is_none() || self.writing(r.issue) || self.paused.contains(&r.issue) {
            return BTreeSet::new();
        }
        i.tasks
            .iter()
            .filter_map(|(key, t)| {
                let Status::Satisfied(n) = t.status else {
                    return None;
                };
                (t.spec.kind == Kind::Code
                    && (r.deps.get(key) == Some(&n)
                        || (task.spec.kind == Kind::Code && self.diagnosis_source(id).is_some())))
                .then(|| key.clone())
            })
            .collect()
    }

    pub(super) fn handoff(&mut self, p: &Policy, id: u64, report: Report) -> Result<(), String> {
        let r = &self.runs[&id];
        let (issue, key) = (r.issue, r.key.clone());
        let i = &self.issues[&issue];
        let t = &i.tasks[&key];
        require(
            i.revision == r.revision
                && t.spec.contract.is_some()
                && t.status == Status::Assigned(id)
                && r.quarantine.is_none()
                && !self.paused.contains(&issue)
                && (matches!(t.spec.kind, Kind::Code | Kind::Check | Kind::Review)
                    || (t.spec.kind == Kind::Integration
                        && matches!(report, Report::Finding { .. }))),
            "invalid handoff owner",
        )?;
        let mut decision = review_progress::Decision::Ordinary;
        let (status, feedback, finding) = match report {
            Report::Continue(reason) => {
                require(safe_note(&reason), "invalid checkpoint")?;
                let text = format!("{CHECKPOINT}{reason}");
                let mut cursor = r.parent;
                let mut count = 0;
                let mut repeated = false;
                while let Some(n) = cursor {
                    let Some(last) = self.feedback.get(&n).filter(|f| f.starts_with(CHECKPOINT))
                    else {
                        break;
                    };
                    repeated |= last == &text;
                    count += 1;
                    if count >= 7 {
                        break;
                    }
                    cursor = self.runs[&n].parent;
                }
                let status = if repeated || count >= 7 {
                    Status::Blocked("Worker exhausted continuation budget".into())
                } else {
                    Status::Waiting
                };
                (status, text, None)
            }
            Report::ReviewedFinding(f) => {
                require(
                    safe_note(&f.reason)
                        && self.repair_targets(id).contains(&f.task)
                        && matches!(t.spec.kind, Kind::Review | Kind::Check)
                        && f.defect.len() <= 96
                        && f.retest.len() <= 2048,
                    "invalid review finding",
                )?;
                decision = self.assess_finding(id, &f);
                self.feedback.insert(
                    id,
                    serde_json::to_string(&f).map_err(|_| "invalid review record")?,
                );
                (
                    Status::Waiting,
                    format!("Finding from {key}: {}", f.reason),
                    Some(f.task),
                )
            }
            Report::Finding { task, reason } => {
                require(
                    safe_note(&reason) && self.repair_targets(id).contains(&task),
                    "unowned repair target",
                )?;
                (
                    Status::Waiting,
                    format!("Finding from {key}: {reason}"),
                    Some(task),
                )
            }
            _ => return Err("invalid handoff report".into()),
        };
        let restore = finding.as_ref().and_then(|_| self.diagnosis_source(id));
        let r = self.runs.get_mut(&id).unwrap();
        r.stopped = Some(self.now);
        r.phase = RunPhase::Stopped(
            if finding.is_some() {
                "Finding"
            } else {
                "Continue"
            }
            .into(),
        );
        self.clear_attention(id);
        self.retract_worker_effects(id, true);
        let blocked = matches!(status, Status::Blocked(_));
        self.get(issue)?.tasks.get_mut(&key).unwrap().status = status;
        if let Some(target) = finding {
            if let Some(n) = restore {
                self.gate_diagnoses.remove(&n);
                let original = self.get(issue)?.tasks.get_mut(&key).unwrap();
                original.last = Some(n);
                original.status = Status::Satisfied(n);
                require(self.checked_proof(n).is_some(), "stale gate diagnosis")?;
            }
            self.repair_after_review(p, issue, target, feedback, decision)?;
            self.events
                .push(format!("run {id} requested scoped repair"));
        } else {
            self.feedback.insert(id, feedback);
            self.events.push(if blocked {
                format!("run {id} blocked: continuation budget")
            } else {
                format!("run {id} checkpointed")
            });
        }
        Ok(())
    }
}
