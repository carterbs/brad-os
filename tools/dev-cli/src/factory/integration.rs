use super::*;

impl Snapshot {
    pub(super) fn writing(&self, id: u64) -> bool {
        self.pending.values().any(|e| match e {
            Effect::Publish { run, .. } => self.runs[run].issue == id,
            Effect::Merge { issue, .. } | Effect::Pr { issue, .. } => *issue == id,
            _ => false,
        })
    }
    fn invalidate(&mut self, id: u64, keys: &BTreeSet<String>) -> Result<(), String> {
        self.drain(id, keys)?;
        self.pending.retain(|_, e| match e {
            Effect::Check { run, .. } => {
                let r = &self.runs[run];
                r.issue != id || !keys.contains(&r.key)
            }
            Effect::Gate { issue, .. } => *issue != id,
            _ => true,
        });
        Ok(())
    }
    pub(super) fn control(&mut self, p: &Policy, c: Command) -> Result<(), String> {
        use Command::*;
        if let Amend { decision, .. } = &c {
            require(
                nonempty(decision) && !self.consumed(decision),
                "missing or consumed decision",
            )?;
        }
        let id = match &c {
            Amend { issue, .. } => *issue,
            Revise { issue, .. } | Hold { issue, .. } | Resolve { issue, .. } | Cancel(issue) => {
                *issue
            }
            _ => return Err("unsupported control".into()),
        };
        let paused = self.paused.contains(&id);
        let i = self.get(id)?;
        require(
            !matches!(
                i.phase,
                Phase::Merged(_) | Phase::Cancelled | Phase::Cancelling
            ),
            "closed issue",
        )?;
        let keys = i.tasks.keys().cloned().collect();
        match c {
            Amend {
                intent,
                decision,
                digest,
                ..
            } => {
                intent.validate()?;
                require(
                    hash(&intent) == digest && i.digest != digest,
                    "invalid changed intent",
                )?;
                require(
                    !self.rejects_decision(&decision, None, &intent),
                    "proposal or decision was rejected",
                )?;
                require(!self.writing(id), "reconcile outstanding writes first")?;
                self.invalidate(id, &keys)?;
                let i = self.get(id)?;
                i.previous_decisions
                    .insert(std::mem::replace(&mut i.decision, decision));
                i.intent = intent;
                i.routing = Routing::default();
                i.digest = digest;
                i.graph = None;
                i.revision = i.revision.checked_add(1).ok_or("revision overflow")?;
                i.phase = Phase::Planning;
                i.tasks =
                    BTreeMap::from([(p.planner.key.clone(), Task::new(i.routing.planner(p)))]);
                self.paused.remove(&id);
                self.events.push(format!("issue {id} intent amended"));
            }
            Revise { mut plan, .. } => {
                i.routing.route_plan(&mut plan)?;
                require(i.phase != Phase::Planning, "await planner")?;
                let digest = plan.validate(p, &i.intent)?;
                if i.graph.as_ref() == Some(&digest) {
                    return Ok(());
                }
                require(!self.writing(id), "reconcile outstanding writes first")?;
                self.invalidate(id, &keys)?;
                self.accept(id, plan, p)?;
                self.paused.remove(&id);
            }
            Hold { reason, .. } => {
                require(nonempty(&reason), "reason required")?;
                self.paused.insert(id);
                self.invalidate(id, &keys)?;
                for task in self.get(id)?.tasks.values_mut() {
                    if matches!(task.status, Status::Assigned(_)) {
                        task.status = Status::Waiting;
                    }
                }
                self.events.push(format!("issue {id} held: {reason}"));
            }
            Resolve { key, reason, .. } => {
                require(nonempty(&reason), "resolution required")?;
                if let Some(k) = key {
                    let t = i.tasks.get_mut(&k).ok_or("unknown task")?;
                    require(
                        matches!(t.status, Status::Blocked(_)),
                        "task is not blocked",
                    )?;
                    let prior = t.last.ok_or("blocked task has no prior attempt")?;
                    t.status = Status::Waiting;
                    t.retries = 0;
                    t.repairs = 0;
                    // An invalid graph blocks both the bootstrap task and issue.
                    if t.spec.kind == Kind::Planning && matches!(i.phase, Phase::Blocked(_)) {
                        i.phase = Phase::Planning;
                    }
                    self.feedback.insert(prior, reason.clone());
                } else {
                    require(
                        paused || matches!(i.phase, Phase::Blocked(_)),
                        "issue is not paused or blocked",
                    )?;
                    if matches!(i.phase, Phase::Blocked(_)) {
                        if i.graph.is_some() {
                            i.phase = Phase::Active;
                        } else {
                            i.phase = Phase::Planning;
                            i.tasks = BTreeMap::from([(
                                p.planner.key.clone(),
                                Task::new(i.routing.planner(p)),
                            )]);
                        }
                    }
                    self.paused.remove(&id);
                }
                self.events.push(format!("issue {id} resolved: {reason}"));
            }
            Cancel(_) => {
                i.phase = Phase::Cancelling;
                self.invalidate(id, &keys)?;
                self.events
                    .push(format!("issue {id} cancellation requested"));
            }
            _ => unreachable!(),
        }
        Ok(())
    }

    pub(super) fn repair(
        &mut self,
        p: &Policy,
        id: u64,
        key: String,
        reason: String,
    ) -> Result<(), String> {
        self.repair_after_review(p, id, key, reason, review_progress::Decision::Ordinary)
    }

    pub(super) fn repair_after_review(
        &mut self,
        p: &Policy,
        id: u64,
        key: String,
        reason: String,
        decision: review_progress::Decision,
    ) -> Result<(), String> {
        use review_progress::Decision;
        require(
            nonempty(&reason) && !self.writing(id),
            "findings required and outstanding writes must be reconciled",
        )?;
        let i = self.get(id)?;
        require(
            matches!(i.phase, Phase::Active | Phase::Candidate | Phase::Verified),
            "issue not repairable",
        )?;
        let run = i
            .tasks
            .get(&key)
            .and_then(|t| t.last)
            .ok_or("missing prior run")?;
        let mut affected = BTreeSet::from([key.clone()]);
        loop {
            let n = affected.len();
            for (k, t) in &i.tasks {
                if !affected.is_disjoint(&t.spec.deps) {
                    affected.insert(k.clone());
                }
            }
            if n == affected.len() {
                break;
            }
        }
        self.invalidate(id, &affected)?;
        let i = self.get(id)?;
        i.phase = Phase::Active;
        for k in affected {
            i.tasks.get_mut(&k).unwrap().status = Status::Waiting;
        }
        let t = i.tasks.get_mut(&key).unwrap();
        if let Decision::Stop(why) = decision {
            t.status = Status::Blocked(format!("Repair stopped ({why}). {reason}"));
            self.events
                .push(format!("Dot: issue {id} task {key} stopped: {why}"));
        } else if p.repair_limit == 0
            || (t.repairs >= p.repair_limit && decision != Decision::Progress)
        {
            t.status = Status::Blocked(reason.clone());
            self.events
                .push(format!("Dot: issue {id} task {key} repair limit"));
        } else {
            t.repairs = t.repairs.checked_add(1).ok_or("repair count overflow")?;
            if decision == Decision::Progress {
                self.events.push(format!(
                    "issue {id} task {key} previous fix independently verified"
                ));
            }
        }
        self.feedback.insert(run, reason);
        Ok(())
    }

    pub(super) fn advance(&mut self) -> Result<(), String> {
        let mut effects = vec![];
        for (&id, i) in &mut self.issues {
            if i.phase == Phase::Cancelling {
                if !self
                    .runs
                    .values()
                    .any(|r| r.issue == id && r.stopped.is_none())
                    && !self.pending.values().any(|e| match e {
                        Effect::Merge { issue, .. } | Effect::Pr { issue, .. } => *issue == id,
                        Effect::Publish { run, .. } => self.runs[run].issue == id,
                        _ => false,
                    })
                {
                    i.phase = Phase::Cancelled;
                }
                continue;
            }
            if self.paused.contains(&id) {
                continue;
            }
            if i.phase == Phase::Active {
                for t in i.tasks.values() {
                    if let Status::Checking(run) = t.status {
                        if !self
                            .pending
                            .values()
                            .any(|e| matches!(e,Effect::Check{run:r,..} if *r==run))
                        {
                            effects.push(Effect::Check {
                                run,
                                parent: i.head.clone(),
                            });
                        }
                    }
                }
                if i.tasks
                    .values()
                    .all(|t| matches!(t.status, Status::Satisfied(_)))
                {
                    i.phase = if i.pr.is_none()
                        && i.tasks
                            .values()
                            .all(|t| matches!(t.spec.kind, Kind::Check | Kind::Review))
                    {
                        self.events.push(format!("issue {id} evidence verified"));
                        Phase::Verified
                    } else {
                        Phase::Candidate
                    };
                }
            }
            if i.phase == Phase::Candidate
                && !self
                    .pending
                    .values()
                    .any(|e| matches!(e,Effect::Pr{issue,..}|Effect::Gate{issue,..} if *issue==id))
            {
                let head = i.head.clone();
                effects.push(if i.pr.is_some() {
                    Effect::Gate { issue: id, head }
                } else {
                    Effect::Pr { issue: id, head }
                });
            }
        }
        for e in effects {
            self.emit(e);
        }
        Ok(())
    }

    pub(super) fn receive(
        &mut self,
        p: &Policy,
        key: String,
        result: Receipt,
    ) -> Result<(), String> {
        use Effect::*;
        use Receipt::*;
        let e = self.pending.get(&key).ok_or("obsolete receipt")?.clone();
        if result == Unknown {
            self.events.push(format!("Dot: reconcile {key}"));
            return Ok(());
        }
        self.pending.remove(&key);
        let result =
            if let (Effect::Publish { run, .. }, PublishedRepair(sha, repair)) = (&e, &result) {
                let r = &self.runs[run];
                let i = &self.issues[&r.issue];
                require(
                    r.revision == i.revision
                        && i.tasks[&r.key].status == Status::Integrating(*run)
                        && self.allows_repair(p, *run, repair)
                        && !self.qa_repairs.contains_key(run),
                    "invalid QA repair",
                )?;
                self.qa_repairs.insert(*run, repair.clone());
                Published(sha.clone())
            } else {
                result
            };
        match (e, result) {
            (Check { run, parent }, Verified { candidate }) => {
                let r = &self.runs[&run];
                let i = self.issues.get_mut(&r.issue).unwrap();
                let t = i.tasks.get_mut(&r.key).unwrap();
                require(t.status == Status::Checking(run), "obsolete check")?;
                if parent != i.head {
                    return Ok(());
                }
                if t.spec.kind == Kind::Code {
                    let candidate = candidate
                        .filter(|s| nonempty(s) && s != &parent)
                        .ok_or("missing candidate")?;
                    t.status = Status::Integrating(run);
                    self.emit(Publish {
                        run,
                        parent,
                        candidate,
                    });
                } else {
                    t.status = Status::Satisfied(run);
                }
            }
            (Check { run, parent }, Failed(_))
                if self.issues[&self.runs[&run].issue].head != parent => {}
            (Publish { run, .. }, Failed(_))
                if self.issues[&self.runs[&run].issue].phase == Phase::Cancelling =>
            {
                self.events.push(format!(
                    "run {run} publication rejected during cancellation"
                ));
            }
            (Check { run, .. } | Publish { run, .. }, Failed(reason)) => {
                let r = &self.runs[&run];
                let t = &self.issues[&r.issue].tasks[&r.key];
                let target = if t.spec.contract.is_some() && reason == STALE_PROOF {
                    r.key.clone()
                } else {
                    t.spec.review.clone().unwrap_or_else(|| r.key.clone())
                };
                self.repair(p, r.issue, target, reason)?;
            }
            (
                Publish {
                    run,
                    parent,
                    candidate,
                },
                Published(sha),
            ) => {
                let r = &self.runs[&run];
                let i = self.issues.get_mut(&r.issue).unwrap();
                require(i.head == parent && candidate == sha, "unexpected issue ref")?;
                i.head = sha;
                i.tasks.get_mut(&r.key).unwrap().status = Status::Satisfied(run);
                self.events.push(format!("run {run} integrated"));
            }
            (Publish { run, .. }, LostRace | Absent) => {
                let r = &self.runs[&run];
                self.issues
                    .get_mut(&r.issue)
                    .unwrap()
                    .tasks
                    .get_mut(&r.key)
                    .unwrap()
                    .status = Status::Checking(run);
            }
            (Pr { issue, .. }, PullRequest(pr)) => {
                require(
                    nonempty(&pr) && !self.issues.values().any(|i| i.pr.as_ref() == Some(&pr)),
                    "invalid PR identity",
                )?;
                self.get(issue)?.pr = Some(pr);
            }
            (
                Gate { issue, head },
                Evidence {
                    base,
                    checks,
                    acceptance,
                    protected,
                    verified_tasks,
                },
            ) => {
                if self.issues[&issue]
                    .tasks
                    .values()
                    .any(|t| t.spec.contract.is_some())
                {
                    require(
                        self.accepted_criteria(issue).as_ref() == Some(&acceptance),
                        "missing criterion receipts",
                    )?;
                }
                let i = self.get(issue)?;
                require(
                    i.head == head
                        && protected
                        && i.tasks.iter().all(|(k,t)|matches!(t.status,Status::Satisfied(r) if verified_tasks.get(k)==Some(&r)))
                        && nonempty(&base)
                        && p.checks.is_subset(&checks)
                        && i.intent.criteria.is_subset(&acceptance),
                    "missing current evidence or enforcement",
                )?;
                i.phase = Phase::Merging;
                let pr = i.pr.clone().ok_or("missing PR")?;
                self.emit(Merge {
                    issue,
                    head,
                    base,
                    pr,
                });
            }
            (Gate { issue, .. } | Pr { issue, .. } | Merge { issue, .. }, PrClosed) => {
                let i = self.get(issue)?;
                if i.phase != Phase::Cancelling {
                    i.phase = Phase::Blocked("PR closed without merge".into());
                    self.events.push(format!("Dot: issue {issue} PR closed"));
                }
            }
            (Gate { issue, .. }, Failed(reason))
                if reason.starts_with(service::decisions::SCOPE) =>
            {
                self.get(issue)?.phase = Phase::Blocked(reason);
                self.events
                    .push(format!("Dot: issue {issue} conflict scope decision"));
            }
            (Gate { issue, head }, Failed(reason)) => {
                let i = self.get(issue)?;
                let key = i
                    .tasks
                    .iter()
                    .filter(|(_, t)| t.spec.kind == Kind::Code)
                    .max_by_key(|(_, t)| t.last)
                    .map(|(k, _)| k.clone())
                    .ok_or("missing repair target")?;
                if let Status::Satisfied(run) = i.tasks[&key].status {
                    if i.tasks[&key].spec.contract.is_some()
                        && i.head == head
                        && self.checked_proof(run).is_some()
                    {
                        self.gate_diagnoses.insert(run, head);
                    }
                }
                self.repair(p, issue, key, reason)?;
            }
            (Merge { issue, .. }, Merged(sha)) => {
                require(nonempty(&sha), "missing inclusion")?;
                self.ledger.merged(issue, sha.clone())?;
                self.get(issue)?.phase = Phase::Merged(sha);
                self.events.push(format!("issue {issue} merged"));
            }
            (Pr { issue, .. } | Merge { issue, .. } | Gate { issue, .. }, BaseChanged | Absent) => {
                let i = self.get(issue)?;
                if i.phase != Phase::Cancelling {
                    i.phase = Phase::Candidate;
                }
            }
            _ => return Err("receipt does not match effect".into()),
        }
        Ok(())
    }
}
