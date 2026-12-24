use super::*;

impl Snapshot {
    /// The store computes `unsent` from the active outbox while holding the
    /// same write transaction as the restart. A missing provider receipt
    /// alone is never sufficient evidence to release a slot.
    pub(in crate::factory) fn activate(
        &mut self,
        execution: Execution,
        unsent: &BTreeSet<u64>,
    ) -> Result<(), String> {
        if self.execution.as_ref() == Some(&execution) {
            return Ok(());
        }
        for &id in unsent {
            let r = self.runs.get_mut(&id).ok_or("missing unsent run")?;
            let i = self
                .issues
                .get_mut(&r.issue)
                .ok_or("missing unsent issue")?;
            let t = i.tasks.get_mut(&r.key).ok_or("missing unsent task")?;
            require(
                r.phase == RunPhase::Launching
                    && r.started.is_none()
                    && r.session.is_none()
                    && r.stopped.is_none()
                    && r.quarantine.is_none()
                    && r.revision == i.revision
                    && t.last == Some(id)
                    && t.status == Status::Assigned(id)
                    && self
                        .pending
                        .values()
                        .any(|e| matches!(e, Effect::Launch {run, ..} if *run == id)),
                "expected a current, unsent launch",
            )?;
            // Bootstrap planning is resolved by the dispatcher and has no
            // accepted graph to replace.
            if t.spec.kind == Kind::Planning {
                continue;
            }
            r.phase = RunPhase::Stopped("unsent-reconfigured".into());
            r.stopped = Some(self.now);
            // Keep last, including its frozen input receipts, as the parent
            // of any subsequent assignment. This is not a failed attempt.
            t.status = Status::Waiting;
            self.retract_worker_effects(id, true);
            self.events.push(format!(
                "run {id} unsent, requeued after factory configuration change"
            ));
        }
        self.execution = Some(execution);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::{agents::Agents, fixtures::*, runtime::recover_current, store::Store};
    use std::path::Path;

    fn agents() -> Agents {
        Agents::load(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml"))
            .unwrap()
    }

    fn queued(db: &mut Store) -> Snapshot {
        db.apply(&agree(1)).unwrap();
        db.claim_runtime().unwrap().unwrap();
        db.apply(&Envelope {
            actor: Actor::Provider,
            id: "planned".into(),
            command: Command::Observe {
                run: 1,
                report: Report::Plan(plan()),
            },
            ..agree(1)
        })
        .unwrap()
        .state
    }

    #[test]
    fn upgrade_retires_only_unsent_work_and_keeps_the_planner() {
        let dir = tempfile::tempdir().unwrap();
        let mut db = Store::open(&dir.path().join("db"), policy()).unwrap();
        queued(&mut db);
        let before = db.apply(&agree(2)).unwrap().state;
        let agents = agents();
        let s = recover_current(&mut db, 5, &agents).unwrap().state;
        assert_eq!(s.runs[&2].stopped, Some(5));
        assert_eq!(
            s.runs[&2].phase,
            RunPhase::Stopped("unsent-reconfigured".into())
        );
        assert_eq!(s.runs[&3], before.runs[&3]);
        assert_eq!(s.runs.len(), 4);
        assert_eq!(s.issues[&1].tasks["a"].status, Status::Assigned(4));
        assert_eq!(s.issues[&1].tasks["a"].retries, 0);
        assert!(s.issues[&1].tasks["a"].spec.contract.is_some());
        assert_eq!(s.claims().len(), 2);
        assert!(s.recovering.is_empty());

        let again = recover_current(&mut db, 6, &agents).unwrap().state;
        assert_eq!(again.runs, s.runs);
        assert_eq!(again.pending, s.pending);
        for expected in [3, 4] {
            assert!(
                matches!(db.claim_runtime().unwrap(), Some((_, Effect::Launch {run, ..})) if run == expected)
            );
        }
        assert!(db.claim_runtime().unwrap().is_none());
        assert!(db.launch_key(2).unwrap().is_none());
        db.verify_replay().unwrap();
    }

    #[test]
    fn upgrade_reconciles_dispatched_work_even_without_a_provider_receipt() {
        let dir = tempfile::tempdir().unwrap();
        let mut db = Store::open(&dir.path().join("db"), policy()).unwrap();
        let before = queued(&mut db);
        let (key, _) = db.claim_runtime().unwrap().unwrap();
        let agents = agents();
        let s = recover_current(&mut db, 2, &agents).unwrap().state;
        assert_eq!(s.issues[&1], before.issues[&1]);
        assert_eq!(s.runs[&2].phase, RunPhase::Unknown);
        assert_eq!(s.runs[&2].stopped, None);
        assert_eq!(s.recovering, BTreeSet::from([2]));
        assert_eq!(db.launch_key(2).unwrap(), Some(key));
        assert!(matches!(
            db.claim_runtime().unwrap(),
            Some((_, Effect::Observe { run: 2 }))
        ));
        assert!(db.claim_runtime().unwrap().is_none());

        let mut forged = before;
        forged.runs.get_mut(&2).unwrap().started = Some(1);
        let mut stale = s.clone();
        for state in [&mut forged, &mut stale] {
            state.execution = None;
            assert!(state
                .activate(Execution::from_agents(&agents), &BTreeSet::from([2]))
                .is_err());
            assert!(state.runs[&2].stopped.is_none());
        }
        db.verify_replay().unwrap();
    }
}
