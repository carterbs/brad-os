//! Continuous refill and attempt ownership. All times are supplied by the snapshot.
use super::*;

#[path = "admission.rs"]
mod admission;
use admission::rank;

// Constructed from live runs on each decision. New reservations immediately
// consume all of their resources, even before the executor sees the effects.
#[derive(Default)]
struct Occupied {
    slots: BTreeSet<u32>,
    tasks: BTreeSet<(u64, String)>,
    resources: BTreeSet<String>,
    runners: BTreeMap<String, usize>,
}

impl Occupied {
    fn reserve(
        &mut self,
        slot: u32,
        issue: u64,
        key: &str,
        runner: &str,
        resources: &BTreeSet<String>,
    ) -> Result<(), String> {
        if !self.slots.insert(slot)
            || !self.tasks.insert((issue, key.to_owned()))
            || !self.resources.is_disjoint(resources)
        {
            return Err("conflicting live claims".into());
        }
        self.resources.extend(resources.iter().cloned());
        *self.runners.entry(runner.into()).or_default() += 1;
        Ok(())
    }

    fn fit<'a>(
        &self,
        issue: u64,
        spec: &'a Spec,
        policy: &Policy,
        limit: u32,
    ) -> Result<(u32, &'a str), &'static str> {
        let slot = admission::slot(
            self.slots.len(),
            limit,
            self.tasks.contains(&(issue, spec.key.clone())),
            !self.resources.is_disjoint(&spec.resources),
            |slot| self.slots.contains(&slot),
        )?;
        let runner = spec
            .runners
            .iter()
            .find(|name| {
                policy.runners.get(*name).is_some_and(|runner| {
                    admission::runner_fits(
                        self.runners.get(*name).copied().unwrap_or_default(),
                        runner.limit,
                        runner.models.contains(&spec.model),
                        runner.efforts.contains(&spec.effort),
                    )
                })
            })
            .ok_or("no approved runner available")?;
        Ok((slot, runner))
    }
}

impl Snapshot {
    fn effective_policy(&self, p: &Policy) -> Result<Policy, String> {
        let mut effective = p.clone();
        if let Some((limit, runners)) = &self.capacity {
            effective.limit = (*limit).min(p.limit);
            for (k, v) in runners {
                let runner = effective.runners.get_mut(k).ok_or("unknown runner")?;
                runner.limit = runner.limit.min(*v);
            }
        }
        Ok(effective)
    }

    fn occupied(&self) -> Result<Occupied, String> {
        let mut live = Occupied::default();
        for run in self.runs.values().filter(|r| r.stopped.is_none()) {
            live.reserve(run.slot, run.issue, &run.key, &run.runner, &run.resources)?;
        }

        Ok(live)
    }

    // Use the ordinary slot, runner, model and resource checks before
    // reopening a stopped task. The reducer repeats admission on commit.
    pub(super) fn fits_recovery(&self, policy: &Policy, id: u64, spec: &Spec) -> bool {
        let (Ok(p), Ok(live)) = (self.effective_policy(policy), self.occupied()) else {
            return false;
        };
        !self
            .issues
            .get(&id)
            .is_some_and(service::decisions::pending)
            && live.fit(id, spec, &p, p.limit).is_ok()
    }

    /// Diagnose a skipped ready task using the same admission checks as refill.
    pub fn wait_reason(&self, p: &Policy, id: u64, key: &str) -> Option<&'static str> {
        let task = self.issues.get(&id)?.tasks.get(key)?;
        if !matches!(task.status, Status::Ready { .. }) {
            return None;
        }
        if self.paused.contains(&id) {
            return Some("issue held");
        }
        if !self.recovering.is_empty() {
            return Some("reconciling claims");
        }
        let Ok(p) = self.effective_policy(p) else {
            return Some("invalid runner limits");
        };
        match self.occupied() {
            Ok(live) => live.fit(id, &task.spec, &p, p.limit).err(),
            Err(_) => Some("conflicting live claims"),
        }
    }

    pub(super) fn refill(&mut self, p: &Policy) -> Result<(), String> {
        if p.aging == 0 {
            return Err("zero aging interval".into());
        }
        self.block_stale_inputs();
        let p = &self.effective_policy(p)?;
        let mut live = self.occupied()?;
        let mut ready = Vec::new();
        let mut resolved = BTreeMap::new();
        for (&id, issue) in &self.issues {
            if !matches!(issue.phase, Phase::Active)
                || self.paused.contains(&id)
                || self.needs_source(id)
            {
                continue;
            }
            for (key, t) in &issue.tasks {
                if t.spec.contract.is_some()
                    && matches!(
                        t.status,
                        Status::Waiting | Status::Ready { .. } | Status::Backoff(_)
                    )
                {
                    if let Some(inputs) = self.resolved_inputs(id, &t.spec) {
                        resolved.insert((id, key.clone()), inputs);
                    }
                }
            }
        }
        for (&id, issue) in &mut self.issues {
            if self.paused.contains(&id)
                || (self.execution.is_some()
                    && issue.phase == Phase::Active
                    && issue.tasks.values().any(|t| t.spec.contract.is_none()))
                || !matches!(issue.phase, Phase::Planning | Phase::Active)
            {
                continue;
            }
            let done: BTreeMap<_, _> = issue
                .tasks
                .iter()
                .filter_map(|(key, task)| match task.status {
                    Status::Satisfied(run) => Some((key.clone(), run)),
                    _ => None,
                })
                .collect();
            for (key, task) in &mut issue.tasks {
                if task.spec.contract.is_some() && !resolved.contains_key(&(id, key.clone())) {
                    continue;
                }
                if !task.spec.deps.iter().all(|k| done.contains_key(k)) {
                    continue;
                }
                if matches!(task.status, Status::Waiting)
                    || matches!(task.status, Status::Backoff(until) if until <= self.now)
                {
                    task.status = Status::Ready {
                        since: self.now,
                        seq: self.version,
                    };
                }
                if let Status::Ready { since, seq } = task.status {
                    ready.push((
                        if self.strict_priority {
                            u64::from(issue.priority)
                        } else {
                            rank(issue.priority, since, self.now, p.aging)
                        },
                        seq,
                        id,
                        key.clone(),
                        since,
                    ));
                }
            }
        }
        ready.sort_unstable();
        for (_, _, id, key, since) in ready {
            let fresh = self.recheck_launch_without_resume(self.issues[&id].tasks[&key].last);
            let issue = self.issues.get_mut(&id).ok_or("missing issue")?;
            let task = &issue.tasks[&key];
            let Ok((slot, runner)) = live.fit(id, &task.spec, p, p.limit) else {
                continue;
            };
            let runner = runner.to_owned();
            let spec = task.spec.clone();
            let parent = task.last;
            let resume = parent
                .and_then(|prior| self.runs.get(&prior))
                .filter(|r| {
                    !fresh
                        && (self.execution.is_none()
                            || task.spec.kind == Kind::Planning
                            || parent.is_some_and(|n| self.assigned_sources.contains_key(&n)))
                        && r.runner == runner
                        && r.model == spec.model
                        && r.revision == issue.revision
                        && r.quarantine.is_none()
                        && p.runners[&runner].resume
                })
                .and_then(|r| r.session.clone());
            let deps = spec
                .deps
                .iter()
                .map(|k| match issue.tasks[k].status {
                    Status::Satisfied(r) => Ok((k.clone(), r)),
                    _ => Err("missing prerequisite"),
                })
                .collect::<Result<_, _>>()?;
            let run = self
                .runs
                .last_key_value()
                .map_or(0, |(&i, _)| i)
                .checked_add(1)
                .ok_or("run overflow")?;
            live.reserve(slot, id, &key, &runner, &spec.resources)?;
            self.runs.insert(
                run,
                Run {
                    issue: id,
                    key: key.clone(),
                    slot,
                    runner: runner.clone(),
                    parent,
                    session: None,
                    model: spec.model,
                    resources: spec.resources.clone(),
                    phase: RunPhase::Launching,
                    assigned: self.now,
                    started: None,
                    stopped: None,
                    revision: issue.revision,
                    deps,
                    waited: self.now.saturating_sub(since),
                    quarantine: None,
                },
            );
            let task = issue.tasks.get_mut(&key).ok_or("missing task")?;
            task.status = Status::Assigned(run);
            task.last = Some(run);
            let head = issue.head.clone();
            if let Some(inputs) = resolved.remove(&(id, key.clone())) {
                self.assigned_sources.insert(run, head.clone());
                if !inputs.is_empty() {
                    self.consumed_inputs.insert(run, inputs);
                }
            }
            self.emit(Effect::Launch {
                run,
                issue: id,
                spec: Box::new(spec),
                runner,
                head,
                resume,
            });
        }
        Ok(())
    }

    pub(super) fn clear_attention(&mut self, run: u64) {
        if self.attention.remove(&run) {
            self.events
                .push(format!("Dot: run {run} attention cleared"));
        }
    }

    pub(super) fn retract_worker_effects(&mut self, id: u64, stopped: bool) {
        self.pending.retain(|_, e| match e {
            Effect::Launch { run, .. } | Effect::Observe { run } => *run != id,
            Effect::Cancel { run } => !stopped || *run != id,
            _ => true,
        });
    }

    pub(super) fn drain(&mut self, issue: u64, keys: &BTreeSet<String>) -> Result<(), String> {
        let mut cancel = Vec::new();
        for (&id, r) in &mut self.runs {
            if r.issue == issue
                && keys.contains(&r.key)
                && r.stopped.is_none()
                && r.phase != RunPhase::Draining
            {
                r.phase = RunPhase::Draining;
                cancel.push(id);
            }
        }
        for run in cancel {
            self.clear_attention(run);
            self.retract_worker_effects(run, false);
            self.emit(Effect::Cancel { run });
        }
        Ok(())
    }

    pub(super) fn observe(&mut self, p: &Policy, run: u64, report: Report) -> Result<(), String> {
        let r = self.runs.get(&run).ok_or("unknown run")?;
        if r.stopped.is_some() {
            return Ok(());
        }
        let draining = r.phase == RunPhase::Draining;
        let report = match report {
            Report::Continue(_) | Report::Finding { .. } | Report::ReviewedFinding(_)
                if draining || r.quarantine.is_some() =>
            {
                Report::Cancelled
            }
            Report::Continue(_) | Report::Finding { .. } | Report::ReviewedFinding(_) => {
                return self.handoff(p, run, report)
            }
            Report::Proven(_) if draining || r.quarantine.is_some() => Report::Cancelled,
            Report::Proven(proof) => {
                self.record_proof(run, proof)?;
                Report::Submitted
            }
            Report::Submitted
                if !draining
                    && self.assigned_sources.contains_key(&run)
                    && self.issues[&r.issue].tasks[&r.key].spec.kind != Kind::Integration =>
            {
                return Err("missing criterion receipts".into())
            }
            other => other,
        };
        let r = self.runs.get_mut(&run).unwrap();
        match report {
            Report::Escalate => {
                if r.phase == RunPhase::Unknown {
                    r.phase = RunPhase::Escalated;
                    self.events
                        .push(format!("Dot: run {run} ownership escalated"));
                }
                Ok(())
            }
            Report::Unknown => {
                if r.phase == RunPhase::Escalated {
                    return Ok(());
                }
                if !draining {
                    r.phase = RunPhase::Unknown;
                }
                self.clear_attention(run);
                self.retract_worker_effects(run, false);
                self.events.push(format!("run {run} ownership unknown"));
                self.emit(Effect::Observe { run });
                Ok(())
            }
            Report::Started { session, model } => {
                let mismatch = model != r.model
                    || session.trim().is_empty()
                    || r.session.as_ref().is_some_and(|s| s != &session);
                if mismatch {
                    r.quarantine = Some("unverified runtime identity".into());
                    r.phase = RunPhase::Draining;
                    self.clear_attention(run);
                    self.events.push(format!("run {run} quarantined"));
                } else {
                    r.session = Some(session);
                    r.started.get_or_insert(self.now);
                    if !draining {
                        r.phase = RunPhase::Running;
                    }
                }
                self.retract_worker_effects(run, false);
                if draining {
                    // A late start can race cancellation. Keep observing until stopped.
                    self.emit(Effect::Observe { run });
                } else if mismatch {
                    self.emit(Effect::Cancel { run });
                }
                Ok(())
            }
            terminal => {
                r.stopped = Some(self.now);
                r.phase = RunPhase::Stopped(match &terminal {
                    Report::Plan(_) => "plan".into(),
                    Report::Blocked(_) => "blocked".into(),
                    _ => format!("{terminal:?}"),
                });
                let id = r.issue;
                let key = r.key.clone();
                let revision = r.revision;
                let quarantine = r.quarantine.clone();
                self.clear_attention(run);
                self.retract_worker_effects(run, true);
                let issue = self.issues.get_mut(&id).ok_or("missing issue")?;
                if issue.revision != revision || (draining && quarantine.is_none()) {
                    return Ok(());
                }
                let task = issue.tasks.get_mut(&key).ok_or("missing task")?;
                if task.status != Status::Assigned(run) {
                    return Ok(());
                }
                let planner = task.spec.kind == Kind::Planning;
                task.status = match terminal {
                    _ if quarantine.is_some() => Status::Blocked(quarantine.unwrap_or_default()),
                    Report::Plan(plan) if planner => {
                        task.status = Status::Blocked("invalid plan".into());
                        return self.accept(id, plan, p);
                    }
                    Report::Submitted if !planner => Status::Checking(run),
                    Report::Transient if task.retries < 2 => {
                        let delay = if task.retries == 0 { 30 } else { 120 };
                        task.retries += 1;
                        self.now
                            .checked_add(delay)
                            .map(Status::Backoff)
                            .unwrap_or_else(|| Status::Blocked("retry deadline overflow".into()))
                    }
                    Report::Transient => Status::Blocked("retry budget exhausted".into()),
                    Report::Blocked(reason) => Status::Blocked(reason),
                    Report::Cancelled => Status::Blocked("worker cancelled".into()),
                    _ => Status::Blocked("unexpected worker result".into()),
                };
                if let Status::Blocked(reason) = &task.status {
                    self.events.push(format!("run {run} blocked: {reason}"));
                }
                Ok(())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::*;
    fn advance_trace(state: &mut Snapshot, p: &Policy, command: Command, delta: u64) {
        let actor = match command {
            Command::Capacity { .. } | Command::Cancel(_) => Actor::Dot,
            _ => Actor::Provider,
        };
        let terminal = match &command {
            Command::Observe {
                run,
                report: Report::Submitted | Report::Transient | Report::Plan(_),
            } => Some(*run),
            _ => None,
        };
        let input = Envelope {
            source: "trace".into(),
            id: state.version.to_string(),
            actor,
            schema: 1,
            expected: Some(state.version),
            at: state.now + delta,
            command,
        };
        let next = decide(state, &input, p).unwrap().state;
        // A receipt can retire only its own claim. Delayed callbacks cannot
        // change a terminal outcome or displace a replacement in the same slot.
        for (id, old) in &state.runs {
            let new = &next.runs[id];
            if old.stopped.is_some() {
                assert_eq!(new, old);
            } else {
                assert_eq!(new.stopped.is_some(), terminal == Some(*id));
                assert_eq!((new.slot, &new.runner), (old.slot, &old.runner));
            }
        }

        let mut slots = BTreeSet::new();
        let mut tasks = BTreeSet::new();
        let mut resources = BTreeSet::new();
        for (id, run) in next.runs.iter().filter(|(_, r)| r.stopped.is_none()) {
            assert!(slots.insert(run.slot));
            assert!(tasks.insert((run.issue, &run.key)));
            for resource in &run.resources {
                assert!(resources.insert(resource));
            }
            if state.runs.contains_key(id) {
                continue;
            }
            let issue = &next.issues[&run.issue];
            assert_eq!(issue.phase, Phase::Active);
            assert_eq!(run.revision, issue.revision);
            let task = &issue.tasks[&run.key];
            assert_eq!(task.status, Status::Assigned(*id));
            assert_eq!(run.deps.len(), task.spec.deps.len());
            for key in &task.spec.deps {
                assert_eq!(issue.tasks[key].status, Status::Satisfied(run.deps[key]));
            }
            let (limit, local) = next
                .capacity
                .as_ref()
                .map(|(n, map)| (*n, map["local"]))
                .unwrap_or((5, 5));
            assert!(next.claims().len() <= limit.min(local) as usize);
            assert!(next
                .pending
                .values()
                .any(|e| matches!(e,Effect::Launch{run,..} if run==id)));
        }
        *state = next;
    }

    fn trace_command(s: &Snapshot, choice: u8, index: usize) -> Command {
        let live: Vec<_> = s
            .runs
            .iter()
            .filter(|(_, r)| r.stopped.is_none())
            .map(|(&id, _)| id)
            .collect();
        let run = live.get(index % live.len().max(1)).copied().unwrap_or(1);
        let issue = 1 + (index % 2) as u64;
        match choice {
            0 => Command::Recover,
            1 => Command::Capacity {
                limit: (index % 6) as u32,
                runners: BTreeMap::from([("local".into(), ((index / 6) % 6) as u32)]),
            },
            2 => Command::Observe {
                run,
                report: Report::Unknown,
            },
            3 => Command::Observe {
                run,
                report: Report::Transient,
            },
            4 => Command::Observe {
                run: (index % s.runs.len()) as u64 + 1,
                report: Report::Submitted,
            },
            5 if s.issues[&issue].phase == Phase::Active => Command::Cancel(issue),
            6 => Command::Observe {
                run,
                report: Report::Started {
                    session: format!("session-{run}"),
                    model: Model::Luna,
                },
            },
            7..=9 => s
                .pending
                .iter()
                .find(|(_, e)| matches!(e, Effect::Check { .. }))
                .map(|(key, _)| Command::Receipt {
                    key: key.clone(),
                    result: if choice == 7 {
                        Receipt::Failed("repair".into())
                    } else {
                        Receipt::Verified { candidate: None }
                    },
                })
                .unwrap_or(Command::Tick),
            _ => Command::Observe {
                run,
                report: Report::Submitted,
            },
        }
    }

    proptest::proptest! {
        #![proptest_config(proptest::test_runner::Config::with_cases(96))]
        #[test]
        fn real_reducer_preserves_ownership_and_dependency_evidence(
            trace in proptest::collection::vec((0u8..13,0usize..256,0u64..151), 1..65),
        ) {
            let (mut s,p)=queue(2);
            let mut graph=plan();
            graph.tasks[0].kind=Kind::Check;
            graph.tasks[0].resources.insert("simulator".into());
            graph.tasks.push(Spec{key:"b".into(),kind:Kind::Check,deps:BTreeSet::from(["a".into()]),..spec()});
            graph.tasks.push(Spec{key:"c".into(),kind:Kind::Check,..spec()});
            for run in 1..=2 {
                advance_trace(&mut s,&p,Command::Observe{run,report:Report::Plan(graph.clone())},0);
            }
            assert_eq!(s.claims().len(),3);
            for (choice,index,delta) in trace {
                let command=trace_command(&s,choice,index);
                advance_trace(&mut s,&p,command,delta);
            }
        }
    }

    proptest::proptest! {
        // Exercise the actual admission algorithm over mixed runner claims,
        // limit reductions and simultaneous requests for exclusive resources.
        #[test]
        fn admission_preserves_limits(
            limit in 0..9u32,
            local in 0..6u32,
            cloud in 0..6u32,
            requests in proptest::collection::vec((0u8..3, proptest::bool::ANY), 1..24),
        ) {
            let mut p = policy();
            p.limit = 0;
            let mut s = Snapshot::default();
            for (i, (runner, exclusive)) in requests.iter().enumerate() {
                let id = i as u32 + 1;
                s = decide(&s, &agree(id), &p).unwrap().state;
                let spec = &mut s.issues.get_mut(&u64::from(id)).unwrap().tasks.get_mut("plan").unwrap().spec;
                spec.runners = match runner {
                    0 => vec!["local".into()],
                    1 => vec!["cloud".into()],
                    _ => vec!["local".into(), "cloud".into()],
                };
                if *exclusive {
                    spec.resources.insert("simulator".into());
                }
            }
            p.limit = limit;
            p.runners.get_mut("local").unwrap().limit = local;
            p.runners.insert("cloud".into(), Runner {limit:cloud, ..p.runners["local"].clone()});
            s.refill(&p).unwrap();
            let slots: BTreeSet<_> = s.runs.values().map(|r|r.slot).collect();
            assert_eq!(slots.len(),s.runs.len());
            assert!(slots.iter().all(|slot| *slot<limit));
            let mut counts=BTreeMap::new();
            let mut resources=BTreeSet::new();
            for r in s.runs.values() {
                let task=&s.issues[&r.issue].tasks[&r.key];
                assert!(task.spec.runners.contains(&r.runner));
                let count=counts.entry(&r.runner).or_insert(0u32);
                *count+=1;
                assert!(*count<=p.runners[&r.runner].limit);
                for resource in &r.resources {
                    assert!(resources.insert(resource));
                }
            }
            let held=s.clone();
            p.limit=0;
            s.refill(&p).unwrap();
            assert_eq!(s,held);
        }
    }

    #[test]
    fn legacy_replay_retains_original_reservations() {
        priority_order(false);
    }
    #[test]
    fn urgent_work_always_precedes_old_lower_priority_work() {
        priority_order(true);
    }
    fn priority_order(strict: bool) {
        let (mut s, p) = queue(6);
        assert_eq!(
            s.wait_reason(&p, 6, "plan"),
            Some("global capacity exhausted")
        );
        assert_eq!(s.wait_reason(&p, 1, "plan"), None);
        s.strict_priority = strict;
        s.issues.get_mut(&6).unwrap().priority = 3;
        for i in 7..10 {
            let mut urgent = agree(i);
            urgent.at = u64::from(i - 6) * 60;
            if let Command::Agree { priority, .. } = &mut urgent.command {
                *priority = 0;
            }
            s = decide(&s, &urgent, &p).unwrap().state;
            s.observe(&p, (i - 6).into(), Report::Cancelled).unwrap();
            s.refill(&p).unwrap();
        }
        assert_eq!(s.runs[&6].issue, 7);
        assert_eq!(s.runs[&7].issue, 8);
        if strict {
            assert_eq!(s.runs[&8].issue, 9);
            assert_eq!(s.runs[&8].waited, 0);
            return;
        }
        assert_eq!(s.runs[&8].issue, 6);
        assert_eq!(s.runs[&8].waited, 180);
    }

    #[test]
    fn a_retry_can_resume_a_confirmed_session_under_a_new_run_id() {
        let (mut s, p) = queue(1);
        s.observe(
            &p,
            1,
            Report::Started {
                session: "abc".into(),
                model: Model::Sol,
            },
        )
        .unwrap();
        assert_eq!(s.runs[&1].phase, RunPhase::Running);
        s.observe(&p, 1, Report::Transient).unwrap();
        s.now = 30;
        s.refill(&p).unwrap();
        assert!(s
            .pending
            .values()
            .any(|e| matches!(e,Effect::Launch{run:2,resume:Some(session),..} if session=="abc")));
        s.observe(&p, 2, Report::Blocked("needs context".into()))
            .unwrap();
        assert_eq!(
            s.issues[&1].tasks["plan"].status,
            Status::Blocked("needs context".into())
        );
    }

    #[test]
    fn incompatible_result_and_overflow_block_without_a_new_claim() {
        let (mut s, p) = queue(2);
        s.now = u64::MAX;
        s.observe(&p, 1, Report::Transient).unwrap();
        s.observe(&p, 2, Report::Submitted).unwrap();
        s.refill(&p).unwrap();
        for i in [1, 2] {
            assert!(matches!(
                s.issues[&i].tasks["plan"].status,
                Status::Blocked(_)
            ));
        }
        assert!(s.claims().is_empty());
    }

    #[test]
    fn escalation_survives_unknown_reads_and_holds_capacity_until_stop() {
        let (mut s, p) = queue(6);
        for report in [Report::Unknown, Report::Escalate, Report::Unknown] {
            s.observe(&p, 1, report).unwrap();
        }
        assert_eq!(s.runs[&1].phase, RunPhase::Escalated);
        s.refill(&p).unwrap();
        assert_eq!(s.runs.len(), 5);
        s.observe(&p, 1, Report::Blocked("Stopped".into())).unwrap();
        s.refill(&p).unwrap();
        assert_eq!(s.runs[&6].slot, s.runs[&1].slot);
    }
    #[test]
    fn unknown_occupies_one_of_five_until_final_receipt() {
        let (mut s, p) = queue(6);
        assert_eq!(s.runs.len(), 5);
        s.observe(&p, 1, Report::Unknown).unwrap();
        s.refill(&p).unwrap();
        assert_eq!(s.runs.len(), 5);
        assert!(s
            .pending
            .values()
            .any(|e| matches!(e, Effect::Observe { run: 1 })));
        s.version += 1;
        s.observe(&p, 1, Report::Plan(plan())).unwrap();
        s.refill(&p).unwrap();
        assert_eq!(s.runs.len(), 6);
        assert_eq!(s.runs[&6].issue, 6);
        assert_eq!(s.runs[&6].slot, s.runs[&1].slot);
        s.observe(&p, 1, Report::Transient).unwrap();
        assert_eq!(s.runs[&6].phase, RunPhase::Launching);
    }

    #[test]
    fn same_model_retries_back_off_then_block() {
        let (mut s, p) = queue(1);
        for (id, due) in [(1, 30), (2, 150)] {
            s.observe(&p, id, Report::Transient).unwrap();
            s.now = due - 1;
            s.refill(&p).unwrap();
            assert_eq!(s.runs.len() as u64, id);
            s.now = due;
            s.refill(&p).unwrap();
            assert_eq!(s.runs[&(id + 1)].model, Model::Sol);
            assert_eq!(s.runs[&(id + 1)].parent, Some(id));
            assert_eq!(s.runs[&(id + 1)].assigned, due);
        }
        s.observe(&p, 3, Report::Transient).unwrap();
        s.refill(&p).unwrap();
        assert!(matches!(
            s.issues[&1].tasks["plan"].status,
            Status::Blocked(_)
        ));
        assert_eq!(s.runs.len(), 3);
    }

    #[test]
    fn mismatched_model_never_satisfies_work() {
        let (mut s, p) = queue(1);
        s.observe(
            &p,
            1,
            Report::Started {
                session: "x".into(),
                model: Model::Luna,
            },
        )
        .unwrap();
        assert_eq!(s.runs[&1].phase, RunPhase::Draining);
        assert!(s
            .pending
            .values()
            .any(|e| matches!(e, Effect::Cancel { run: 1 })));
        s.observe(&p, 1, Report::Plan(plan())).unwrap();
        assert!(matches!(
            s.issues[&1].tasks["plan"].status,
            Status::Blocked(_)
        ));
        assert!(s.issues[&1].graph.is_none());
    }

    #[test]
    fn draining_fences_replaced_task_and_late_stop() {
        let (mut s, p) = queue(1);
        s.drain(1, &BTreeSet::from(["plan".into()])).unwrap();
        s.issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("plan")
            .unwrap()
            .status = Status::Waiting;
        s.observe(&p, 1, Report::Unknown).unwrap();
        s.refill(&p).unwrap();
        assert_eq!(s.runs.len(), 1);
        assert!(!s
            .pending
            .values()
            .any(|e| matches!(e, Effect::Launch { .. })));
        s.observe(&p, 1, Report::Plan(plan())).unwrap();
        s.refill(&p).unwrap();
        assert_eq!(s.runs.len(), 2);
        assert!(s.issues[&1].graph.is_none());
        assert_eq!(s.issues[&1].tasks["plan"].status, Status::Assigned(2));
    }

    #[test]
    fn busy_runner_and_exclusive_resource_do_not_block_other_work() {
        let mut p = policy();
        p.runners.get_mut("local").unwrap().limit = 1;
        p.runners.insert("cloud".into(), p.runners["local"].clone());
        let mut task = spec();
        let mut live = Occupied::default();
        let simulator = BTreeSet::from(["simulator".to_owned()]);
        live.reserve(4, 1, "a", "local", &simulator).unwrap();
        assert_eq!(
            live.fit(2, &task, &p, 5),
            Err("no approved runner available")
        );
        task.runners.push("cloud".into());
        assert_eq!(live.fit(1, &task, &p, 5), Err("prior attempt still active"));
        assert_eq!(live.fit(2, &task, &p, 1), Err("global capacity exhausted"));
        assert_eq!(live.fit(2, &task, &p, 2), Ok((0, "cloud")));
        task.resources = simulator.clone();
        assert_eq!(
            live.fit(2, &task, &p, 5),
            Err("exclusive resource occupied")
        );
        assert!(live.reserve(0, 2, "a", "cloud", &simulator).is_err());
    }

    fn queue(n: u32) -> (Snapshot, Policy) {
        let p = policy();
        let mut s = Snapshot::default();
        for i in 1..=n {
            s = decide(&s, &agree(i), &p).unwrap().state;
        }
        (s, p)
    }

    #[test]
    fn recorded_capacity_applies_during_refill_and_diagnostics() {
        let mut s = Snapshot {
            capacity: Some((3, BTreeMap::from([("local".into(), 0)]))),
            ..Default::default()
        };
        let p = policy();
        s = decide(&s, &agree(1), &p).unwrap().state;
        assert_eq!(
            s.wait_reason(&p, 1, "plan"),
            Some("no approved runner available")
        );
        assert!(s.runs.is_empty());
        s.capacity = None;
        s.refill(&p).unwrap();
        assert_eq!(s.runs.len(), 1);
    }

    #[test]
    fn aging_has_exact_boundaries_and_saturates() {
        assert_eq!(rank(3, 10, 39, 10), 1);
        assert_eq!(rank(3, 10, 40, 10), 0);
        assert_eq!(rank(2, 10, u64::MAX, 1), 0);
        assert_eq!(rank(3, 10, 9, 1), 3);
    }
}
