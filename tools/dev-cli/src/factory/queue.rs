//! Continuous refill and attempt ownership. All times are supplied by the snapshot.
use super::*;

fn provider_token(value: &str) -> bool {
    (1..=128).contains(&value.len())
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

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
    /// Preflight a model handoff against one exact task generation or queue
    /// state. The reducer repeats this check while consuming the mailbox entry.
    pub fn validate_override(
        &self,
        p: &Policy,
        issue: u64,
        key: &str,
        target: &OverrideTarget,
        model: Model,
        effort: &str,
        provider_model: &str,
        reason: &str,
    ) -> Result<Option<u64>, String> {
        let current = self.issues.get(&issue).ok_or("unknown issue")?;
        let task = current.tasks.get(key).ok_or("unknown task")?;
        require(
            matches!(current.phase, Phase::Planning | Phase::Active)
                && !self.paused.contains(&issue)
                && task.pending_override.is_none()
                && reason.trim().len() > 0
                && reason.len() <= 4096
                && provider_token(provider_model)
                && (1..=16).contains(&effort.len())
                && !effort.chars().any(char::is_control)
                && task.spec.runners.iter().any(|runner| {
                    p.runners.get(runner).is_some_and(|cap| {
                        cap.models.contains(&model) && cap.efforts.contains(effort)
                    })
                }),
            "unsupported or ineligible task override",
        )?;
        let stopped_attempt = |run: u64| -> Result<(), String> {
            let attempt = self.runs.get(&run).ok_or("unknown run")?;
            require(
                task.last == Some(run)
                    && matches!(task.status, Status::Blocked(_) | Status::Backoff(_) | Status::Ready { .. })
                    && attempt.issue == issue
                    && attempt.key == key
                    && attempt.revision == current.revision
                    && attempt.started.is_some()
                    && attempt.stopped.is_some()
                    && matches!(attempt.phase, RunPhase::Stopped(_))
                    && attempt.quarantine.is_none()
                    && attempt
                        .session
                        .as_deref()
                        .and_then(|value| codex::Binding::restore(value).ok())
                        .is_some_and(|binding| binding.run() == run)
                    && !self.attention.contains(&run)
                    && !self.recovering.contains(&run)
                    && !self.runs.values().any(|other| {
                        other.issue == issue && other.key == key && other.stopped.is_none()
                    }),
                "requires the exact confirmed stopped task run",
            )
        };
        match target {
            OverrideTarget::Queued => {
                require(
                    (matches!(task.status, Status::Ready { .. })
                        || matches!(task.status, Status::Backoff(until) if until <= self.now))
                        && !self.runs.values().any(|run| {
                            run.issue == issue && run.key == key && run.stopped.is_none()
                        }),
                    "requires an eligible queued task",
                )?;
                Ok(task.last)
            }
            OverrideTarget::Stopped { run } => {
                stopped_attempt(*run)?;
                Ok(Some(*run))
            }
            OverrideTarget::Running { run } => {
                let attempt = self.runs.get(run).ok_or("unknown run")?;
                require(
                    task.last == Some(*run)
                        && task.status == Status::Assigned(*run)
                        && attempt.issue == issue
                        && attempt.key == key
                        && attempt.revision == current.revision
                        && attempt.phase == RunPhase::Running
                        && attempt.started.is_some()
                        && attempt.stopped.is_none()
                        && attempt.quarantine.is_none()
                        && attempt
                            .session
                            .as_deref()
                            .and_then(|value| codex::Binding::restore(value).ok())
                            .is_some_and(|binding| binding.run() == *run)
                        && !self.attention.contains(run)
                        && !self.recovering.contains(run),
                    "requires the exact bound running task",
                )?;
                Ok(Some(*run))
            }
        }
    }

    pub(super) fn override_task(
        &mut self,
        input: &Envelope,
        p: &Policy,
        issue: u64,
        key: &str,
        target: OverrideTarget,
        model: Model,
        effort: String,
        provider_model: String,
        reason: String,
    ) -> Result<(), String> {
        let previous_run = self.validate_override(
            p,
            issue,
            key,
            &target,
            model,
            &effort,
            &provider_model,
            &reason,
        )?;
        require(
            !self.overrides.contains_key(&input.id),
            "override request already recorded",
        )?;
        let settings = TaskSettingsOverride {
            request_id: input.id.clone(),
            model,
            effort,
            provider_model,
        };
        let active_run = match target {
            OverrideTarget::Running { run } => Some(run),
            _ => None,
        };
        let status = if active_run.is_some() {
            OverrideStatus::CheckpointRequested
        } else {
            OverrideStatus::Queued
        };
        self.overrides.insert(
            input.id.clone(),
            OverrideRequest {
                request_id: input.id.clone(),
                issue,
                task: key.into(),
                actor: input.actor,
                expected_version: input.expected.unwrap_or_default(),
                target,
                settings: settings.clone(),
                reason,
                status,
                previous_run,
                successor_run: None,
                checkpoint_digest: None,
                actual_tier: None,
                actual_model: None,
                actual_effort: None,
            },
        );
        let current = self.issues.get_mut(&issue).ok_or("unknown issue")?;
        let task = current.tasks.get_mut(key).ok_or("unknown task")?;
        if let Some(run) = active_run {
            task.pending_override = Some(input.id.clone());
            self.emit(Effect::Checkpoint {
                run,
                request_id: input.id.clone(),
            });
        } else {
            let since = match task.status {
                Status::Ready { since, .. } => since,
                _ => self.now,
            };
            task.settings_override = Some(settings);
            task.pending_override = None;
            task.status = Status::Ready {
                since,
                seq: self.version,
            };
        }
        Ok(())
    }

    pub(super) fn checkpoint_attempt(&mut self, run: u64, request_id: &str) -> Result<(), String> {
        let attempt = self.runs.get(&run).ok_or("unknown checkpoint run")?;
        let request = self.overrides.get(request_id).ok_or("unknown override request")?;
        require(
            request.status == OverrideStatus::CheckpointRequested
                && request.previous_run == Some(run)
                && request.target == OverrideTarget::Running { run }
                && self.issues.get(&request.issue).is_some_and(|issue| {
                    issue.tasks.get(&request.task).is_some_and(|task| {
                        task.pending_override.as_deref() == Some(request_id)
                            && task.status == Status::Assigned(run)
                    })
                })
                && attempt.stopped.is_none()
                && attempt.phase == RunPhase::Running
                && attempt.session.is_some()
                && self.pending.values().any(|effect| {
                    matches!(effect, Effect::Checkpoint { run: pending_run, request_id: pending_request }
                        if *pending_run == run && pending_request == request_id)
                }),
            "obsolete checkpoint attempt",
        )?;
        self.overrides.get_mut(request_id).ok_or("unknown override request")?.status =
            OverrideStatus::CheckpointSending;
        // Spend the durable one-shot before touching the provider. If the
        // reply is ambiguous or the process crashes, recovery only observes
        // this exact binding and never sends another interrupt.
        self.pending.retain(|_, effect| {
            !matches!(
                effect,
                Effect::Checkpoint {
                    run: pending_run,
                    request_id: pending_request,
                } if *pending_run == run && pending_request == request_id
            )
        });
        Ok(())
    }

    pub(super) fn checkpoint_ack(&mut self, run: u64, request_id: &str) -> Result<(), String> {
        let attempt = self.runs.get(&run).ok_or("unknown checkpoint run")?;
        let request = self
            .overrides
            .get_mut(request_id)
            .ok_or("unknown override request")?;
        require(
            request.status == OverrideStatus::CheckpointSending
                && request.previous_run == Some(run)
                && request.target == OverrideTarget::Running { run }
                && self.issues.get(&request.issue).is_some_and(|issue| {
                    issue.tasks.get(&request.task).is_some_and(|task| {
                        task.pending_override.as_deref() == Some(request_id)
                            && task.status == Status::Assigned(run)
                    })
                })
                && attempt.stopped.is_none()
                && attempt.session.is_some(),
            "obsolete checkpoint acknowledgement",
        )?;
        request.status = OverrideStatus::CheckpointSent;
        Ok(())
    }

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
            let fresh = self.recheck_parent(self.issues[&id].tasks[&key].last);
            let issue = self.issues.get_mut(&id).ok_or("missing issue")?;
            let task = &issue.tasks[&key];
            let mut spec = task.spec.clone();
            if let Some(settings) = &task.settings_override {
                spec.model = settings.model;
                spec.effort = settings.effort.clone();
            }
            let Ok((slot, runner)) = live.fit(id, &spec, p, p.limit) else {
                continue;
            };
            let runner = runner.to_owned();
            let parent = task.last;
            let resume = parent.and_then(|prior| {
                let r = self.runs.get(&prior)?;
                let can_resume = !fresh
                    && (self.execution.is_none()
                        || task.spec.kind == Kind::Planning
                        || parent.is_some_and(|n| self.assigned_sources.contains_key(&n)))
                    && r.runner == runner
                    && (r.model == spec.model || task.settings_override.is_some())
                    && r.revision == issue.revision
                    && r.quarantine.is_none()
                    && r.stopped.is_some()
                    && r.session
                        .as_deref()
                        .and_then(|value| codex::Binding::restore(value).ok())
                        .is_some_and(|binding| binding.run() == prior)
                    && p.runners[&runner].resume;
                can_resume.then(|| r.session.clone()).flatten()
            });
            let checkpoint_requires_resume = parent
                .and_then(|prior| self.runs.get(&prior))
                .is_some_and(|prior| prior.checkpoint_digest.is_some());
            if checkpoint_requires_resume && resume.is_none() {
                let request_id = task
                    .settings_override
                    .as_ref()
                    .map(|settings| settings.request_id.clone());
                issue.tasks.get_mut(&key).ok_or("missing task")?.status =
                    Status::Blocked("runner cannot resume the verified checkpoint".into());
                if let Some(request_id) = request_id {
                    if let Some(request) = self.overrides.get_mut(&request_id) {
                        request.status = OverrideStatus::Blocked;
                    }
                }
                self.events.push(format!(
                    "task {}:{} blocked because its runner cannot resume the verified checkpoint",
                    id, key
                ));
                continue;
            }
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
            let override_request = task
                .settings_override
                .as_ref()
                .map(|settings| settings.request_id.clone());
            let expected_provider_model = task
                .settings_override
                .as_ref()
                .map(|settings| settings.provider_model.clone());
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
                    effort: spec.effort.clone(),
                    expected_provider_model,
                    actual_provider_model: None,
                    actual_effort: None,
                    override_request: override_request.clone(),
                    checkpoint_digest: None,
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
            if let Some(request_id) = override_request {
                if let Some(request) = self.overrides.get_mut(&request_id) {
                    request.successor_run = Some(run);
                    request.status = OverrideStatus::SuccessorLaunching;
                }
            }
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
        let keep_checkpoint = !stopped
            && self.runs.get(&id).is_some_and(|run| {
                run.phase != RunPhase::Draining
                    && self
                        .issues
                        .get(&run.issue)
                        .and_then(|issue| issue.tasks.get(&run.key))
                        .and_then(|task| task.pending_override.as_deref())
                        .is_some()
            });
        self.pending.retain(|_, e| match e {
            Effect::Launch { run, .. } | Effect::Observe { run } => *run != id,
            Effect::Checkpoint { run, .. } => *run != id || keep_checkpoint,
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
            let pending = self.runs.get(&run).and_then(|attempt| {
                self.issues
                    .get_mut(&attempt.issue)
                    .and_then(|issue| issue.tasks.get_mut(&attempt.key))
                    .and_then(|task| task.pending_override.take())
            });
            if let Some(request_id) = pending {
                if let Some(request) = self.overrides.get_mut(&request_id) {
                    request.status = OverrideStatus::Cancelled;
                }
            }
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
            Report::Continue(_) | Report::Finding { .. } if draining || r.quarantine.is_some() => {
                Report::Cancelled
            }
            Report::Continue(_) | Report::Finding { .. } => return self.handoff(p, run, report),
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
                    || r.session.as_ref().is_some_and(|s| s != &session)
                    || r.override_request.is_some();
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
            Report::StartedSettings {
                session,
                model,
                provider_model,
                effort,
            } => {
                let (mismatch, request_id) = {
                    let r = self.runs.get_mut(&run).ok_or("unknown run")?;
                    r.actual_provider_model = Some(provider_model.clone());
                    r.actual_effort = Some(effort.clone());
                    let mismatch = model != r.model
                        || effort != r.effort
                        || !provider_token(&provider_model)
                        || r.expected_provider_model
                            .as_ref()
                            .is_some_and(|expected| expected != &provider_model)
                        || session.trim().is_empty()
                        || r.session.as_ref().is_some_and(|s| s != &session);
                    if mismatch {
                        r.quarantine = Some("unverified runtime identity".into());
                        r.phase = RunPhase::Draining;
                    } else {
                        r.session = Some(session);
                        r.started.get_or_insert(self.now);
                        if !draining {
                            r.phase = RunPhase::Running;
                        }
                    }
                    (mismatch, r.override_request.clone())
                };
                if mismatch {
                    self.clear_attention(run);
                    self.events.push(format!("run {run} quarantined"));
                }
                if let Some(request_id) = request_id {
                    if let Some(request) = self.overrides.get_mut(&request_id) {
                        request.actual_tier = Some(model);
                        request.actual_model = Some(provider_model);
                        request.actual_effort = Some(effort);
                        request.status = if mismatch {
                            OverrideStatus::Blocked
                        } else {
                            OverrideStatus::SuccessorRunning
                        };
                    }
                }
                self.retract_worker_effects(run, false);
                if draining {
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
                    Report::Checkpointed { .. } => "checkpointed".into(),
                    Report::Blocked(_) => "blocked".into(),
                    _ => format!("{terminal:?}"),
                });
                let id = r.issue;
                let key = r.key.clone();
                let revision = r.revision;
                let quarantine = r.quarantine.clone();
                let waited = r.waited;
                let previous_session = r.session.clone();
                let override_request = r.override_request.clone();
                let final_override_status = match &terminal {
                    Report::Submitted => OverrideStatus::Completed,
                    Report::Cancelled => OverrideStatus::Cancelled,
                    _ => OverrideStatus::Blocked,
                };
                if let Report::Checkpointed { session, digest } = &terminal {
                    require(
                        !draining
                            && quarantine.is_none()
                            && previous_session.as_ref() == Some(session)
                            && Some(session.as_str())
                                .and_then(|value| codex::Binding::restore(value).ok())
                                .is_some_and(|binding| binding.run() == run)
                            && digest.len() == 64
                            && digest
                                .bytes()
                                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()),
                        "invalid checkpoint receipt",
                    )?;
                }
                self.clear_attention(run);
                self.retract_worker_effects(run, true);
                let issue = self.issues.get_mut(&id).ok_or("missing issue")?;
                if issue.revision != revision || (draining && quarantine.is_none()) {
                    if draining && quarantine.is_none() {
                        if let Some(request_id) = override_request.as_deref() {
                            if let Some(request) = self.overrides.get_mut(request_id) {
                                if request.status != OverrideStatus::Blocked {
                                    request.status = final_override_status;
                                }
                            }
                        }
                    }
                    return Ok(());
                }
                let task = issue.tasks.get_mut(&key).ok_or("missing task")?;
                if task.status != Status::Assigned(run) {
                    return Ok(());
                }
                if let Report::Checkpointed { digest, .. } = terminal {
                    let request_id = task
                        .pending_override
                        .clone()
                        .ok_or("checkpoint without a pending override")?;
                    let request = self
                        .overrides
                        .get_mut(&request_id)
                        .ok_or("checkpoint override unavailable")?;
                    require(
                        request.previous_run == Some(run)
                            && request.target == (OverrideTarget::Running { run })
                            && matches!(
                                request.status,
                                OverrideStatus::CheckpointRequested
                                    | OverrideStatus::CheckpointSending
                                    | OverrideStatus::CheckpointSent
                            ),
                        "checkpoint does not match the current override",
                    )?;
                    request.checkpoint_digest = Some(digest.clone());
                    request.status = OverrideStatus::CheckpointVerified;
                    let settings = request.settings.clone();
                    task.settings_override = Some(settings);
                    task.pending_override = None;
                    task.status = Status::Ready {
                        since: self.now.saturating_sub(waited),
                        seq: self.version,
                    };
                    self.runs.get_mut(&run).ok_or("missing run")?.checkpoint_digest =
                        Some(digest);
                    return Ok(());
                }
                if let Some(request_id) = task.pending_override.take() {
                    if let Some(request) = self.overrides.get_mut(&request_id) {
                        request.status = if matches!(&terminal, Report::Cancelled) {
                            OverrideStatus::Cancelled
                        } else {
                            OverrideStatus::Blocked
                        };
                    }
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
                    Report::Checkpointed { .. } => {
                        Status::Blocked("checkpoint was not eligible for handoff".into())
                    }
                    _ => Status::Blocked("unexpected worker result".into()),
                };
                if let Status::Blocked(reason) = &task.status {
                    self.events.push(format!("run {run} blocked: {reason}"));
                }
                if let Some(request_id) = override_request {
                    if let Some(request) = self.overrides.get_mut(&request_id) {
                        if request.status != OverrideStatus::Blocked {
                            request.status = final_override_status;
                        }
                    }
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
        let binding = codex::Binding::new(1, "retry-thread".into(), "retry-turn".into()).unwrap();
        s.observe(
            &p,
            1,
            Report::Started {
                session: serde_json::to_string(&binding).unwrap(),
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
            .any(|e| matches!(e,Effect::Launch{run:2,resume:Some(session),..} if session==&serde_json::to_string(&binding).unwrap())));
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

    fn apply_as(
        state: &Snapshot,
        policy: &Policy,
        id: &str,
        actor: Actor,
        command: Command,
        expected: Option<u64>,
    ) -> Result<Snapshot, String> {
        decide(
            state,
            &Envelope {
                source: "override-test".into(),
                id: id.into(),
                actor,
                expected,
                at: state.now + 1,
                schema: 1,
                command,
            },
            policy,
        )
        .map(|change| change.state)
    }

    #[test]
    fn active_override_holds_claim_until_bound_checkpoint_then_launches_one_successor() {
        let (mut state, mut policy) = queue(2);
        policy.runners.get_mut("local").unwrap().efforts.insert("high".into());
        state = apply_as(
            &state,
            &policy,
            "plan-one",
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Plan(plan()),
            },
            None,
        )
        .unwrap();
        let code_run = 3;
        let code_binding = codex::Binding::new(
            code_run,
            "task-thread".into(),
            "luna-turn".into(),
        )
        .unwrap();
        let other_binding = codex::Binding::new(
            2,
            "other-thread".into(),
            "other-turn".into(),
        )
        .unwrap();
        state = apply_as(
            &state,
            &policy,
            "start-code",
            Actor::Provider,
            Command::Observe {
                run: code_run,
                report: code_binding.started_settings(Model::Luna, "gpt-5.4-mini", "medium"),
            },
            None,
        )
        .unwrap();
        state = apply_as(
            &state,
            &policy,
            "start-other",
            Actor::Provider,
            Command::Observe {
                run: 2,
                report: other_binding.started_settings(Model::Sol, "gpt-5.4", "medium"),
            },
            None,
        )
        .unwrap();
        let target = OverrideTarget::Running { run: code_run };
        assert!(state
            .validate_override(&policy, 1, "a", &target, Model::Astra, "xhigh", "gpt-5.4", "reason")
            .is_err());
        assert!(state
            .validate_override(
                &policy,
                1,
                "a",
                &OverrideTarget::Stopped { run: code_run },
                Model::Astra,
                "high",
                "gpt-5.4",
                "reason",
            )
            .is_err());
        let mut unknown_owner = state.clone();
        unknown_owner.runs.get_mut(&code_run).unwrap().phase = RunPhase::Unknown;
        assert!(unknown_owner
            .validate_override(&policy, 1, "a", &target, Model::Astra, "high", "gpt-5.4", "reason")
            .is_err());
        let mut attention = state.clone();
        attention.attention.insert(code_run);
        assert!(attention
            .validate_override(&policy, 1, "a", &target, Model::Astra, "high", "gpt-5.4", "reason")
            .is_err());
        let mut missing_binding = state.clone();
        missing_binding.runs.get_mut(&code_run).unwrap().session = None;
        assert!(missing_binding
            .validate_override(&policy, 1, "a", &target, Model::Astra, "high", "gpt-5.4", "reason")
            .is_err());
        let version = state.version;
        let command = Command::OverrideTask {
            issue: 1,
            task: "a".into(),
            target: OverrideTarget::Running { run: code_run },
            model: Model::Astra,
            effort: "high".into(),
            provider_model: "gpt-5.4".into(),
            reason: "Stalled after a verified checkpoint request".into(),
        };
        state = apply_as(
            &state,
            &policy,
            "override-live",
            Actor::Dot,
            command.clone(),
            Some(version),
        )
        .unwrap();
        assert_eq!(state.claims().len(), 2);
        assert_eq!(state.runs[&code_run].phase, RunPhase::Running);
        assert_eq!(state.issues[&1].tasks["a"].spec.model, Model::Luna);
        assert_eq!(state.overrides["override-live"].status, OverrideStatus::CheckpointRequested);
        assert!(state.pending.values().any(|effect| matches!(
            effect,
            Effect::Checkpoint { run: 3, request_id } if request_id == "override-live"
        )));

        let uncertain = apply_as(
            &state,
            &policy,
            "checkpoint-ownership-unknown",
            Actor::Provider,
            Command::Observe {
                run: code_run,
                report: Report::Unknown,
            },
            None,
        )
        .unwrap();
        assert_eq!(uncertain.runs[&code_run].phase, RunPhase::Unknown);
        assert!(uncertain.runs[&code_run].stopped.is_none());
        assert_eq!(uncertain.claims().len(), 2);
        assert_eq!(
            uncertain.overrides["override-live"].status,
            OverrideStatus::CheckpointRequested
        );
        assert!(uncertain.pending.values().any(|effect| matches!(
            effect,
            Effect::Checkpoint { run, request_id }
                if *run == code_run && request_id == "override-live"
        )));

        let without_checkpoint = apply_as(
            &state,
            &policy,
            "checkpoint-missing",
            Actor::Provider,
            Command::Observe {
                run: code_run,
                report: Report::Blocked("stop without verified checkpoint".into()),
            },
            None,
        )
        .unwrap();
        assert!(without_checkpoint.runs[&code_run].stopped.is_some());
        assert_eq!(without_checkpoint.claims().len(), 1);
        assert_eq!(
            without_checkpoint.overrides["override-live"].status,
            OverrideStatus::Blocked
        );
        assert!(without_checkpoint.overrides["override-live"].successor_run.is_none());
        assert!(without_checkpoint.issues[&1].tasks["a"].settings_override.is_none());

        state = apply_as(
            &state,
            &policy,
            "checkpoint-attempted",
            Actor::Provider,
            Command::CheckpointAttempt {
                run: code_run,
                request_id: "override-live".into(),
            },
            None,
        )
        .unwrap();
        assert_eq!(state.overrides["override-live"].status, OverrideStatus::CheckpointSending);
        assert!(state.pending.values().all(|effect| !matches!(
            effect,
            Effect::Checkpoint { run, request_id }
                if *run == code_run && request_id == "override-live"
        )));
        let unresolved_send = apply_as(
            &state,
            &policy,
            "checkpoint-send-unknown",
            Actor::Provider,
            Command::Observe {
                run: code_run,
                report: Report::Unknown,
            },
            None,
        )
        .unwrap();
        assert_eq!(unresolved_send.claims().len(), 2);
        assert_eq!(
            unresolved_send.overrides["override-live"].status,
            OverrideStatus::CheckpointSending
        );
        assert!(unresolved_send.pending.values().all(|effect| !matches!(
            effect,
            Effect::Checkpoint { run, request_id }
                if *run == code_run && request_id == "override-live"
        )));
        state = apply_as(
            &state,
            &policy,
            "checkpoint-acknowledged",
            Actor::Provider,
            Command::CheckpointAck {
                run: code_run,
                request_id: "override-live".into(),
            },
            None,
        )
        .unwrap();
        state = apply_as(
            &state,
            &policy,
            "restart",
            Actor::Provider,
            Command::Recover,
            None,
        )
        .unwrap();
        assert_eq!(state.claims().len(), 2);
        let code_session = serde_json::to_string(&code_binding).unwrap();
        assert_eq!(state.runs[&code_run].session.as_deref(), Some(code_session.as_str()));
        assert!(state.overrides["override-live"].checkpoint_digest.is_none());
        assert_eq!(state.overrides["override-live"].status, OverrideStatus::CheckpointSent);

        state = apply_as(
            &state,
            &policy,
            "reconciled-running",
            Actor::Provider,
            Command::Observe {
                run: code_run,
                report: code_binding.started_settings(Model::Luna, "gpt-5.4-mini", "medium"),
            },
            None,
        )
        .unwrap();
        state = apply_as(
            &state,
            &policy,
            "reconciled-other",
            Actor::Provider,
            Command::Observe {
                run: 2,
                report: other_binding.started_settings(Model::Sol, "gpt-5.4", "medium"),
            },
            None,
        )
        .unwrap();
        let mut no_resume_policy = policy.clone();
        no_resume_policy.runners.get_mut("local").unwrap().resume = false;
        let no_resume = apply_as(
            &state,
            &no_resume_policy,
            "checkpoint-no-resume",
            Actor::Provider,
            Command::Observe {
                run: code_run,
                report: Report::Checkpointed {
                    session: code_session.clone(),
                    digest: "b".repeat(64),
                },
            },
            None,
        )
        .unwrap();
        assert!(no_resume.runs[&code_run].checkpoint_digest.is_some());
        assert!(no_resume.overrides["override-live"].checkpoint_digest.is_some());
        assert_eq!(no_resume.overrides["override-live"].status, OverrideStatus::Blocked);
        assert!(no_resume.overrides["override-live"].successor_run.is_none());
        assert!(matches!(
            no_resume.issues[&1].tasks["a"].status,
            Status::Blocked(ref reason) if reason.contains("cannot resume")
        ));
        assert!(no_resume.pending.values().all(|effect| !matches!(
            effect,
            Effect::Launch { run, .. } if *run != 2
        )));
        assert_eq!(no_resume.claims().len(), 1);
        let digest = "a".repeat(64);
        state = apply_as(
            &state,
            &policy,
            "checkpoint-confirmed",
            Actor::Provider,
            Command::Observe {
                run: code_run,
                report: Report::Checkpointed {
                    session: serde_json::to_string(&code_binding).unwrap(),
                    digest: digest.clone(),
                },
            },
            None,
        )
        .unwrap();
        assert_eq!(state.claims().len(), 2);
        assert_eq!(state.runs[&code_run].phase, RunPhase::Stopped("checkpointed".into()));
        assert_eq!(state.overrides["override-live"].checkpoint_digest, Some(digest));
        assert_eq!(state.overrides["override-live"].successor_run, Some(4));
        assert_eq!(state.overrides["override-live"].status, OverrideStatus::SuccessorLaunching);
        assert_eq!(state.runs[&4].parent, Some(code_run));
        assert_eq!(state.runs[&4].model, Model::Astra);
        assert_eq!(state.runs[&4].effort, "high");
        assert_eq!(state.runs[&4].expected_provider_model.as_deref(), Some("gpt-5.4"));
        assert_eq!(state.issues[&1].tasks["a"].spec.model, Model::Luna);
        assert_eq!(state.issues[&1].tasks["a"].spec.effort, "medium");
        let other_session = serde_json::to_string(&other_binding).unwrap();
        assert_eq!(state.runs[&2].session.as_deref(), Some(other_session.as_str()));
        assert_eq!(state.runs[&2].phase, RunPhase::Running);
        assert_eq!(
            state.pending.values().filter(|effect| matches!(effect, Effect::Launch { run: 4, .. })).count(),
            1
        );

        let old = state.clone();
        let after_late = apply_as(
            &state,
            &policy,
            "late-old-turn",
            Actor::Provider,
            Command::Observe {
                run: code_run,
                report: Report::Submitted,
            },
            None,
        )
        .unwrap();
        assert_eq!(after_late.runs[&4], old.runs[&4]);
        assert_eq!(after_late.runs[&3], old.runs[&3]);

        let mut stale = command;
        if let Command::OverrideTask { model, .. } = &mut stale {
            *model = Model::Sol;
        }
        assert_eq!(
            apply_as(&state, &policy, "stale-override", Actor::Dot, stale, Some(version))
                .unwrap_err(),
            "stale version"
        );
        let unauthorized = apply_as(
            &state,
            &policy,
            "unauthorized",
            Actor::Worker,
            Command::OverrideTask {
                issue: 1,
                task: "a".into(),
                target: OverrideTarget::Running { run: 4 },
                model: Model::Sol,
                effort: "medium".into(),
                provider_model: "gpt-5.4".into(),
                reason: "no authority".into(),
            },
            Some(state.version),
        );
        assert_eq!(unauthorized.unwrap_err(), "unauthorized");
    }

    #[test]
    fn queued_override_is_task_scoped_and_waits_for_normal_capacity_admission() {
        let (mut state, mut policy) = queue(1);
        policy.runners.get_mut("local").unwrap().efforts.insert("high".into());
        state.capacity = Some((0, BTreeMap::from([("local".into(), 0)])));
        state = apply_as(
            &state,
            &policy,
            "plan-one",
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Plan(plan()),
            },
            None,
        )
        .unwrap();
        assert!(matches!(state.issues[&1].tasks["a"].status, Status::Ready { .. }));
        let base_spec = state.issues[&1].tasks["a"].spec.clone();
        let version = state.version;
        state = apply_as(
            &state,
            &policy,
            "override-queued",
            Actor::Dot,
            Command::OverrideTask {
                issue: 1,
                task: "a".into(),
                target: OverrideTarget::Queued,
                model: Model::Astra,
                effort: "high".into(),
                provider_model: "gpt-5.4".into(),
                reason: "Use the approved capable provider".into(),
            },
            Some(version),
        )
        .unwrap();
        assert_eq!(state.issues[&1].tasks["a"].spec, base_spec);
        assert_eq!(
            state.issues[&1].tasks["a"].settings_override.as_ref().unwrap().model,
            Model::Astra
        );
        assert!(state.runs.values().all(|run| run.key != "a"));
        assert_eq!(state.overrides["override-queued"].status, OverrideStatus::Queued);

        state = apply_as(
            &state,
            &policy,
            "capacity-restored",
            Actor::Dot,
            Command::Capacity {
                limit: 5,
                runners: BTreeMap::from([("local".into(), 5)]),
            },
            Some(state.version),
        )
        .unwrap();
        assert_eq!(state.runs.len(), 2);
        assert_eq!(state.runs[&2].model, Model::Astra);
        assert_eq!(state.runs[&2].effort, "high");
        assert_eq!(state.overrides["override-queued"].successor_run, Some(2));
        assert_eq!(state.overrides["override-queued"].status, OverrideStatus::SuccessorLaunching);
    }

    #[test]
    fn confirmed_stopped_override_resumes_only_the_exact_bound_attempt() {
        let (mut state, mut policy) = queue(1);
        policy.runners.get_mut("local").unwrap().efforts.insert("high".into());
        state = apply_as(
            &state,
            &policy,
            "plan-stopped",
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Plan(plan()),
            },
            None,
        )
        .unwrap();
        let original = codex::Binding::new(2, "stopped-thread".into(), "stopped-turn".into())
            .unwrap();
        state = apply_as(
            &state,
            &policy,
            "start-stopped",
            Actor::Provider,
            Command::Observe {
                run: 2,
                report: original.started_settings(Model::Luna, "gpt-5.4-mini", "medium"),
            },
            None,
        )
        .unwrap();
        state = apply_as(
            &state,
            &policy,
            "stop-stopped",
            Actor::Provider,
            Command::Observe {
                run: 2,
                report: Report::Blocked("stalled after verified work".into()),
            },
            None,
        )
        .unwrap();
        let original_spec = state.issues[&1].tasks["a"].spec.clone();
        let target = OverrideTarget::Stopped { run: 2 };
        assert_eq!(
            state
                .validate_override(
                    &policy,
                    1,
                    "a",
                    &target,
                    Model::Astra,
                    "high",
                    "gpt-5.4",
                    "resume from verified stop",
                )
                .unwrap(),
            Some(2)
        );
        assert!(state
            .validate_override(
                &policy,
                1,
                "a",
                &OverrideTarget::Stopped { run: 1 },
                Model::Astra,
                "high",
                "gpt-5.4",
                "stale attempt",
            )
            .is_err());

        state = apply_as(
            &state,
            &policy,
            "override-stopped",
            Actor::Dot,
            Command::OverrideTask {
                issue: 1,
                task: "a".into(),
                target,
                model: Model::Astra,
                effort: "high".into(),
                provider_model: "gpt-5.4".into(),
                reason: "Resume the confirmed stopped task with the selected settings.".into(),
            },
            Some(state.version),
        )
        .unwrap();
        assert_eq!(state.runs[&2].phase, RunPhase::Stopped("blocked".into()));
        assert_eq!(state.runs[&3].parent, Some(2));
        assert_eq!(state.runs[&3].model, Model::Astra);
        assert_eq!(state.runs[&3].effort, "high");
        assert_eq!(state.runs[&3].expected_provider_model.as_deref(), Some("gpt-5.4"));
        assert!(state.pending.values().any(|effect| matches!(
            effect,
            Effect::Launch { run: 3, resume: Some(session), .. }
                if session == &serde_json::to_string(&original).unwrap()
        )));
        assert_eq!(state.issues[&1].tasks["a"].spec, original_spec);
        assert_eq!(state.overrides["override-stopped"].successor_run, Some(3));
        assert_eq!(state.overrides["override-stopped"].status, OverrideStatus::SuccessorLaunching);
        assert_eq!(
            state.pending.values().filter(|effect| matches!(effect, Effect::Launch { run: 3, .. })).count(),
            1
        );
    }

    #[test]
    fn mismatched_successor_provider_settings_block_and_keep_the_claim() {
        let (mut state, mut policy) = queue(1);
        policy.runners.get_mut("local").unwrap().efforts.insert("high".into());
        state.capacity = Some((0, BTreeMap::from([("local".into(), 0)])));
        state = apply_as(
            &state,
            &policy,
            "plan-mismatch",
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Plan(plan()),
            },
            None,
        )
        .unwrap();
        state = apply_as(
            &state,
            &policy,
            "override-mismatch",
            Actor::Dot,
            Command::OverrideTask {
                issue: 1,
                task: "a".into(),
                target: OverrideTarget::Queued,
                model: Model::Astra,
                effort: "high".into(),
                provider_model: "gpt-5.4".into(),
                reason: "Use the approved provider capability.".into(),
            },
            Some(state.version),
        )
        .unwrap();
        state = apply_as(
            &state,
            &policy,
            "capacity-restored-mismatch",
            Actor::Dot,
            Command::Capacity {
                limit: 5,
                runners: BTreeMap::from([("local".into(), 5)]),
            },
            Some(state.version),
        )
        .unwrap();
        let binding = codex::Binding::new(2, "mismatch-thread".into(), "mismatch-turn".into())
            .unwrap();
        state = apply_as(
            &state,
            &policy,
            "mismatched-start",
            Actor::Provider,
            Command::Observe {
                run: 2,
                report: binding.started_settings(Model::Astra, "gpt-5.4-mini", "high"),
            },
            None,
        )
        .unwrap();
        assert_eq!(state.runs[&2].phase, RunPhase::Draining);
        assert!(state.runs[&2].quarantine.is_some());
        assert_eq!(state.runs[&2].actual_provider_model.as_deref(), Some("gpt-5.4-mini"));
        assert_eq!(state.runs[&2].actual_effort.as_deref(), Some("high"));
        assert_eq!(state.overrides["override-mismatch"].status, OverrideStatus::Blocked);
        assert_eq!(state.overrides["override-mismatch"].actual_model.as_deref(), Some("gpt-5.4-mini"));
        assert_eq!(state.claims().len(), 1);
        assert!(state.pending.values().any(|effect| matches!(effect, Effect::Cancel { run: 2 })));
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
