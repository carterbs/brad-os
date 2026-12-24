use super::*;

fn current(s: &Snapshot, id: u64) -> Result<(&Run, &Task), String> {
    let r = s.runs.get(&id).ok_or("missing run")?;
    let i = s.issues.get(&r.issue).ok_or("missing run issue")?;
    let t = i.tasks.get(&r.key).ok_or("missing run task")?;
    require(
        i.revision == r.revision && t.last == Some(id),
        "stale generation",
    )?;
    require(
        r.deps.len() == t.spec.deps.len()
            && t.spec.deps.iter().all(|k| {
                i.tasks.get(k).is_some_and(
                    |d| matches!(d.status,Status::Satisfied(v) if r.deps.get(k)==Some(&v)),
                )
            }),
        "stale prerequisite",
    )?;
    Ok((r, t))
}

fn routed_spec(task: &Task) -> Spec {
    let mut spec = task.spec.clone();
    if let Some(settings) = &task.settings_override {
        spec.model = settings.model;
        spec.effort = settings.effort.clone();
    }
    spec
}

fn settings_match(s: &Snapshot, run: &Run, task: &Task, id: u64) -> bool {
    match (
        task.settings_override.as_ref(),
        run.override_request.as_deref(),
    ) {
        (None, None) => {
            run.model == task.spec.model
                && run.effort == task.spec.effort
                && run.expected_provider_model.is_none()
        }
        (Some(settings), Some(request_id)) => {
            let request = s.overrides.get(request_id);
            let target_matches = request.is_some_and(|request| match request.target {
                OverrideTarget::Running { run: previous } => {
                    request.previous_run == Some(previous)
                        && run.parent == Some(previous)
                        && request.checkpoint_digest.is_some()
                }
                OverrideTarget::Stopped { run: previous } => {
                    request.previous_run == Some(previous) && run.parent == Some(previous)
                }
                OverrideTarget::Queued => request.previous_run == run.parent,
            });
            let request_matches = request.is_some_and(|request| {
                request.request_id == request_id
                    && request.actor == Actor::Dot
                    && request.issue == run.issue
                    && request.task == run.key
                    && request.successor_run == Some(id)
                    && request.settings == *settings
                    && matches!(
                        request.status,
                        OverrideStatus::SuccessorLaunching | OverrideStatus::SuccessorRunning
                    )
            });
            settings.request_id == request_id
                && request_matches
                && target_matches
                && run.model == settings.model
                && run.effort == settings.effort
                && run.expected_provider_model.as_deref() == Some(settings.provider_model.as_str())
        }
        _ => false,
    }
}

fn tasks(s: &Snapshot, p: &Policy) -> Result<(), String> {
    let mut decisions = BTreeSet::new();
    for carry in s.reconciliations.values().filter_map(|c|c.request.revision_carry.as_ref()) {
        require(nonempty(&carry.owner_decision) && decisions.insert(&carry.owner_decision),"duplicate revision carry owner decision")?;
    }
    let mut prs = BTreeSet::new();
    let digest = hash(p);
    for (&issue, i) in &s.issues {
        require(
            i.digest == hash(&i.intent)
                && i.policy_digest == digest
                && nonempty(&i.decision)
                && decisions.insert(&i.decision)
                && i.previous_decisions.iter().all(|d| decisions.insert(d)),
            "invalid agreement binding",
        )?;
        i.routing.validate(p)?;
        for t in i.tasks.values() {
            let mut expected = t.spec.clone();
            i.routing.apply(&mut expected);
            require(expected == t.spec, "inconsistent task routing")?;
        }
        if let Some(pr) = &i.pr {
            require(prs.insert(pr) && nonempty(pr), "duplicate PR")?;
        }
        if let Some(g) = &i.graph {
            let plan = Plan {
                project: s.project.clone(),
                digest: i.digest.clone(),
                tasks: i.tasks.values().map(|t| t.spec.clone()).collect(),
            };
            require(
                plan.validate(p, &i.intent).as_ref() == Ok(g),
                "invalid graph hash",
            )?;
        } else {
            require(
                i.tasks.len() == 1
                    && i.tasks
                        .get(&p.planner.key)
                        .is_some_and(|t| t.spec == i.routing.planner(p)),
                "invalid planning task",
            )?;
        }
        if i.phase == Phase::Verified {
            require(
                i.pr.is_none()
                    && i.tasks
                        .values()
                        .all(|t| matches!(t.spec.kind, Kind::Check | Kind::Review)),
                "coding issue without merge",
            )?;
        }
        for (key, t) in &i.tasks {
            require(*key == t.spec.key, "task key mismatch")?;
            if matches!(
                i.phase,
                Phase::Candidate | Phase::Merging | Phase::Merged(_) | Phase::Verified
            ) {
                require(
                    matches!(t.status, Status::Satisfied(_)),
                    "candidate missing evidence",
                )?;
            }
            match t.status {
                Status::Assigned(id)
                | Status::Checking(id)
                | Status::Integrating(id)
                | Status::Satisfied(id) => {
                    let (r, _) = current(s, id)?;
                    require(r.issue == issue && r.key == *key, "wrong task generation")?;
                    if matches!(t.status, Status::Assigned(_)) {
                        require(
                            r.stopped.is_none()
                                || matches!(i.phase, Phase::Cancelled | Phase::Cancelling),
                            "assigned stopped run",
                        )?;
                    } else {
                        require(
                            r.stopped.is_some() && r.quarantine.is_none(),
                            "unverified task result",
                        )?;
                    }
                }
                _ => {}
            }
        }
    }
    Ok(())
}

fn live(s: &Snapshot, p: &Policy) -> Result<(), String> {
    let mut slots = BTreeSet::new();
    let mut tasks = BTreeSet::new();
    let mut resources = BTreeSet::new();
    let mut pools = BTreeMap::new();
    for (&id, r) in &s.runs {
        require(
            r.stopped.is_some() == matches!(r.phase, RunPhase::Stopped(_)),
            "inconsistent termination",
        )?;
        if r.stopped.is_some() {
            continue;
        }
        let pool = p.runners.get(&r.runner).ok_or("unknown runner")?;
        let n = pools.entry(&r.runner).or_insert(0usize);
        *n += 1;
        require(
            *n <= pool.limit as usize
                && r.slot < p.limit
                && slots.insert(r.slot)
                && tasks.insert((r.issue, &r.key)),
            "conflicting live claim",
        )?;
        require(
            r.resources.iter().all(|k| resources.insert(k)),
            "exclusive resource overlap",
        )?;
        if r.phase != RunPhase::Draining {
            let (_, t) = current(s, id)?;
            require(
                t.status == Status::Assigned(id)
                    && t.spec.runners.contains(&r.runner)
                    && r.resources == t.spec.resources
                    && settings_match(s, r, t, id),
                "invalid assignment",
            )?;
        }
    }
    Ok(())
}

fn effects(s: &Snapshot) -> Result<(), String> {
    let mut launches = BTreeSet::new();
    let mut release = false;
    for e in s.pending.values() {
        match e {
            Effect::Launch {
                run,
                issue,
                spec,
                runner,
                ..
            } => {
                let (r, t) = current(s, *run)?;
                let assigned_spec = routed_spec(t);
                require(
                    launches.insert(*run)
                        && r.phase == RunPhase::Launching
                        && r.issue == *issue
                        && r.runner == *runner
                        && assigned_spec == **spec
                        && settings_match(s, r, t, *run)
                        && !s.paused.contains(issue)
                        && matches!(s.issues[issue].phase, Phase::Planning | Phase::Active),
                    "stale launch",
                )?;
            }
            Effect::Cancel { run } | Effect::Observe { run } => require(
                s.runs.get(run).is_some_and(|r| r.stopped.is_none()),
                "stale control effect",
            )?,
            Effect::Checkpoint { run, request_id } => {
                let (r, t) = current(s, *run)?;
                let request = s.overrides.get(request_id);
                require(
                    matches!(r.phase, RunPhase::Running | RunPhase::Unknown)
                        && r.issue > 0
                        && t.status == Status::Assigned(*run)
                        && t.pending_override.as_deref() == Some(request_id)
                        && request.is_some_and(|request| {
                            request.previous_run == Some(*run)
                                && request.status == OverrideStatus::CheckpointRequested
                        })
                        && !s.attention.contains(run)
                        && matches!(s.issues[&r.issue].phase, Phase::Planning | Phase::Active),
                    "stale checkpoint request",
                )?;
            }
            Effect::Check { run, .. } => require(
                current(s, *run)?.1.status == Status::Checking(*run),
                "stale check",
            )?,
            Effect::Publish { run, .. } => require(
                current(s, *run)?.1.status == Status::Integrating(*run),
                "stale publication",
            )?,
            Effect::Pr { issue, head }
            | Effect::Gate { issue, head }
            | Effect::Merge { issue, head, .. } => {
                let i = s.issues.get(issue).ok_or("missing candidate")?;
                require(
                    i.head == *head
                        && i.tasks
                            .values()
                            .all(|t| matches!(t.status, Status::Satisfied(_))),
                    "stale candidate",
                )?;
                if let Effect::Merge { pr, base, .. } = e {
                    require(
                        i.pr.as_ref() == Some(pr)
                            && nonempty(base)
                            && matches!(i.phase, Phase::Merging | Phase::Cancelling),
                        "stale merge",
                    )?;
                }
            }
            Effect::Release(op) => {
                let b = s.ledger.active.as_ref().ok_or("unfrozen release")?;
                require(
                    !release && b.sha == op.sha && b.failure.is_none() && b.access.is_none(),
                    "invalid release operation",
                )?;
                release = true;
                match &op.action {
                    ReleaseAction::MacQa => {}
                    ReleaseAction::Upload(id)
                    | ReleaseAction::Lookup(id)
                    | ReleaseAction::PollGroup(id) => require(
                        b.build.as_ref() == Some(id) && b.qa.as_deref().is_some_and(nonempty),
                        "untested build",
                    )?,
                }
            }
        }
    }
    require(
        s.runs
            .iter()
            .all(|(id, r)| (r.phase == RunPhase::Launching) == launches.contains(id)),
        "missing launch",
    )?;
    require(release == s.ledger.pending(), "missing release effect")
}

pub(super) fn snapshot(s: &Snapshot, p: &Policy) -> Result<(), String> {
    if s.version == 0 {
        return require(s == &Snapshot::default(), "invalid genesis");
    }
    require(s.project == p.project, "wrong project")?;
    require(
        s.attention.iter().all(|id| {
            s.runs.get(id).is_some_and(|r| {
                r.phase == RunPhase::Running && r.stopped.is_none() && r.session.is_some()
            })
        }),
        "invalid live attention",
    )?;
    tasks(s, p)?;
    live(s, p)?;
    effects(s)?;
    let mut distributed = BTreeSet::new();
    for b in s.ledger.archive.iter().chain(s.ledger.active.iter()) {
        let members: BTreeSet<_> = b.issues.iter().collect();
        require(
            !members.is_empty()
                && members.len() == b.issues.len()
                && members.iter().all(|id| {
                    s.issues
                        .get(id)
                        .is_some_and(|i| matches!(i.phase, Phase::Merged(_)))
                }),
            "invalid batch membership",
        )?;
        if b.access.is_some() {
            require(
                b.build.is_some()
                    && b.qa.is_some()
                    && members.iter().all(|id| distributed.insert(**id)),
                "invalid distribution",
            )?;
        }
    }
    Ok(())
}

fn admissions(old: &Snapshot, new: &Snapshot, p: &Policy, input: &Envelope) -> Result<(), String> {
    for (id, r) in &old.runs {
        let next = new.runs.get(id).ok_or("deleted run")?;
        require(
            r.issue == next.issue
                && r.key == next.key
                && r.slot == next.slot
                && r.runner == next.runner
                && r.revision == next.revision
                && r.deps == next.deps
                && r.parent == next.parent
                && r.model == next.model,
            "mutated assignment",
        )?;
        require(
            old.assigned_sources.get(id) == new.assigned_sources.get(id)
                && old.consumed_inputs.get(id) == new.consumed_inputs.get(id),
            "mutated assignment inputs",
        )?;
        if old.proofs.get(id) != new.proofs.get(id) {
            require(
                old.proofs.get(id).is_none()
                    && matches!(&input.command,Command::Observe{run,report:Report::Proven(proof)}
                if run==id && new.checked_proof(*id)==Some(proof)),
                "unverified proof mutation",
            )?;
        }
        if r.stopped.is_some() {
            require(next == r, "altered terminal run")?;
        } else if next.stopped.is_some() {
            require(
                matches!(&input.command,Command::Observe{run,report} if run==id&&!matches!(report,Report::Unknown|Report::Escalate|Report::Started{..}))
                    || matches!(&input.command, Command::Restart { unsent, execution: Some(execution) }
                        if input.actor == Actor::Provider && input.expected == Some(old.version)
                        && old.execution.as_ref() != Some(execution) && new.execution.as_ref() == Some(execution)
                        && unsent.contains(id) && r.phase == RunPhase::Launching
                        && r.started.is_none() && r.session.is_none() && r.quarantine.is_none()
                        && old.pending.values().any(|e| matches!(e, Effect::Launch { run, spec, .. }
                            if run == id && spec.kind != Kind::Planning))
                        && next.stopped == Some(new.now)
                        && next.phase == RunPhase::Stopped("unsent-reconfigured".into()))
                    || matches!(&input.command,Command::RetireUnbound(a)
                        if input.actor==Actor::Dot && input.expected==Some(old.version)
                        && a.run==*id && a.issue==r.issue && a.key==r.key
                        && a.slot==r.slot && a.revision==r.revision && nonempty(&a.inactive_confirmation)
                        && r.phase==RunPhase::Escalated && r.session.is_none() && r.started.is_none()
                        && r.quarantine.is_none() && next.phase==RunPhase::Stopped("owner-abandoned".into())),
                "unconfirmed stop",
            )?;
        }
    }
    let live: Vec<_> = new.runs.values().filter(|r| r.stopped.is_none()).collect();
    for (id, r) in new
        .runs
        .iter()
        .filter(|(id, _)| !old.runs.contains_key(*id))
    {
        require(
            old.runs.last_key_value().is_none_or(|(last, _)| id > last)
                && new.recovering.is_empty()
                && r.phase == RunPhase::Launching,
            "invalid admission generation",
        )?;
        let issue = &new.issues[&r.issue];
        let spec = &issue.tasks[&r.key].spec;
        require(
            new.execution.is_none() || spec.kind == Kind::Planning || spec.contract.is_some(),
            "cannot launch an unprojected assignment",
        )?;
        if let Some(contract) = &issue.tasks[&r.key].spec.contract {
            let inputs = new
                .consumed_inputs
                .get(id)
                .map(Vec::as_slice)
                .unwrap_or_default();
            let pinned = r.parent.and_then(|n| old.consumed_inputs.get(&n));
            require(
                new.assigned_sources.get(id) == Some(&issue.head)
                    && !new.needs_source(r.issue)
                    && inputs.iter().map(|v| &v.input).eq(&contract.inputs)
                    && match pinned {
                        Some(prior) => prior.as_slice() == inputs,
                        None => inputs
                            .iter()
                            .all(|v| new.delivered_input(r.issue, &v.input).as_ref() == Some(v)),
                    },
                "unverified assignment inputs",
            )?;
        }
        if let Some((limit, pools)) = &new.capacity {
            require(
                live.len() <= *limit as usize && r.slot < *limit,
                "global admission limit",
            )?;
            if let Some(max) = pools.get(&r.runner) {
                require(
                    live.iter().filter(|x| x.runner == r.runner).count() <= *max as usize,
                    "runner admission limit",
                )?;
            }
        }
        require(p.runners.contains_key(&r.runner), "unknown runner")?;
    }
    Ok(())
}

fn delivery(old: &Snapshot, new: &Snapshot, p: &Policy, input: &Envelope) -> Result<(), String> {
    for (k, e) in &new.pending {
        if let Some(prior) = old.pending.get(k) {
            require(prior == e, "effect mutated")?;
            continue;
        }
        if let Effect::Merge {
            issue, head, base, ..
        } = e
        {
            let Command::Receipt {
                key,
                result:
                    Receipt::Evidence {
                        base: tested,
                        checks,
                        acceptance,
                        protected: true,
                        verified_tasks,
                    },
            } = &input.command
            else {
                return Err("merge without evidence".into());
            };
            let i = &new.issues[issue];
            let gate = Effect::Gate {
                issue: *issue,
                head: head.clone(),
            };
            let current=i.tasks.iter().all(|(k,t)| {
                matches!(t.status, Status::Satisfied(id) if verified_tasks.get(k) == Some(&id))
            });
            require(
                old.pending.get(key) == Some(&gate)
                    && base == tested
                    && p.checks.is_subset(checks)
                    && i.intent.criteria.is_subset(acceptance)
                    && current,
                "invalid merge evidence",
            )?;
        }
    }
    for (id, i) in &new.issues {
        match old.issues.get(id) {
            None => require(
                input.actor == Actor::Dot
                    && matches!(&input.command,
                Command::Agree{issue,decision,digest,routing,..} if routing==&i.routing && issue==id && decision==&i.decision && digest==&i.digest),
                "issue without agreement",
            )?,
            Some(previous) => {
                if previous.routing != i.routing && previous.digest == i.digest {
                    require(
                        input.actor == Actor::Dot
                            && input.expected == Some(old.version)
                            && matches!(&input.command, Command::SetTaskModel{issue,..} if issue == id),
                        "unauthorized routing change",
                    )?;
                }
                if previous.digest != i.digest || previous.decision != i.decision {
                    let authorized = match &input.command {
                        Command::Amend {
                            issue,
                            decision,
                            digest,
                            ..
                        } => issue == id && decision == &i.decision && digest == &i.digest,
                        Command::RecoverTask {
                            issue,
                            key,
                            run,
                            action:
                                Recovery::Revise {
                                    proposal,
                                    current_digest,
                                    digest,
                                    owner_decision,
                                },
                        } => issue == id
                            && input.expected == Some(old.version)
                            && current_digest == &previous.digest
                            && digest == &i.digest
                            && owner_decision == &i.decision
                            && !old.consumed(owner_decision)
                            && !old.links.contains_key(proposal)
                            && new.links.get(proposal) == Some(id)
                            && old
                                .proposals
                                .get(proposal)
                                .and_then(|t| serde_json::from_str::<Intent>(t).ok())
                                .as_ref()
                                == Some(&i.intent)
                            && previous.tasks.get(key).is_some_and(|t| {
                                t.last == Some(*run) && matches!(t.status, Status::Blocked(_))
                            }) && old.runs.get(run).is_some_and(|r| {
                            r.issue == *id
                                && &r.key == key
                                && r.revision == previous.revision
                                && r.stopped.is_some()
                                && matches!(&r.phase,RunPhase::Stopped(reason) if reason=="blocked")
                        })
                            && previous.revision.checked_add(1) == Some(i.revision)
                            && i.previous_decisions.contains(&previous.decision)
                            && i.graph.is_none()
                            && i.phase == Phase::Planning,
                        _ => false,
                    };
                    require(
                        input.actor == Actor::Dot && authorized,
                        "intent without agreement",
                    )?;
                }
                if matches!(previous.phase, Phase::Merged(_)) {
                    require(previous == i, "altered merged issue")?;
                }
                if previous.head != i.head
                    && matches!(input.command, Command::ReconcileIssueHead { .. })
                {
                    let Command::ReconcileIssueHead {
                        request: r,
                        observed_base: Some(base),
                    } = &input.command
                    else {
                        return Err("missing reconciliation confirmation".into());
                    };
                    require(
                        input.actor == Actor::Reconciler
                            && r.delivery_ref == reconcile::DELIVERY_REF
                            && !r.service_pin.is_empty()
                            && r.issue == *id
                            && previous.head == r.head
                            && i.head == r.candidate
                            && previous.pr == i.pr
                            && previous.digest == i.digest
                            && (r.adoption.is_some()
                                || old
                                    .reconciliations
                                    .get(&r.id)
                                    .is_some_and(|c| c.observed_base.is_none() && c.request == *r))
                            && new.reconciliations.get(&r.id).is_some_and(|c| {
                                c.observed_base.as_ref() == Some(base) && c.request == *r
                            })
                            && new.paused.contains(id)
                            && i.phase == Phase::Active
                            && i.tasks.values().all(|t| {
                                t.spec.kind == Kind::Code
                                    || !matches!(t.status, Status::Satisfied(_))
                                    || (t.spec.key == reconcile::baseline::KEY
                                        && t.spec.kind == Kind::Check
                                        && t.spec.paths.is_empty()
                                        && previous.tasks.get(&t.spec.key) == Some(t)
                                        && r.resolution.as_ref().is_some_and(|a| {
                                            old.runs.get(&a.run).is_some_and(|run| {
                                                run.issue == *id
                                                    && run.revision == i.revision
                                                    && run.deps.get(&t.spec.key) == t.last.as_ref()
                                                    && i.tasks.get(&run.key).is_some_and(|writer| {
                                                        writer.status == Status::Satisfied(a.run)
                                                    })
                                            })
                                        }))
                            }),
                        "unverified reconciliation",
                    )?;
                } else if previous.head != i.head
                    && matches!(&input.command, Command::BindInputs { .. })
                {
                    require(
                        matches!(&input.command, Command::BindInputs{issue,revision,head,base,merges}
                        if input.actor==Actor::Provider && issue==id && *revision==previous.revision
                        && previous.head==*head && i.head==*base && github::valid_sha(base)
                        && old.ready_to_bind(*id).as_ref()==Some(merges) && new.bound_revision.get(id)==Some(revision)),
                        "unverified dependency head",
                    )?;
                } else if previous.head != i.head {
                    let Command::Receipt {
                        key,
                        result: Receipt::Published(sha) | Receipt::PublishedRepair(sha, _),
                    } = &input.command
                    else {
                        return Err("unverified issue head".into());
                    };
                    require(
                        matches!(old.pending.get(key),Some(Effect::Publish{run,parent,candidate})
                        if old.runs.get(run).is_some_and(|r|r.issue==*id)
                        && parent==&previous.head && candidate==sha && sha==&i.head),
                        "publication parent or candidate changed",
                    )?;
                }
            }
        }
        if let Phase::Merged(sha) = &i.phase {
            if old.issues.get(id).is_some_and(|prev| prev.phase == i.phase) {
                continue;
            }
            require(
                matches!(&input.command,Command::Receipt{key,result:Receipt::Merged(v)} if v==sha&&matches!(old.pending.get(key),Some(Effect::Merge{issue,..}) if issue==id)),
                "unconfirmed merge",
            )?;
        }
    }
    require(
        new.ledger.archive.starts_with(&old.ledger.archive),
        "altered release archive",
    )?;
    if let (Some(a), Some(b)) = (&old.ledger.active, &new.ledger.active) {
        if a.sha == b.sha {
            require(a.issues == b.issues, "frozen membership changed")?;
        }
    }
    if old.ledger.boundary.is_some() && new.ledger.boundary != old.ledger.boundary {
        let a = old.ledger.active.as_ref().ok_or("boundary without batch")?;
        let Command::Release(ReleaseInput::Receipt {
            operation,
            status: ReleaseStatus::TesterAccess(receipt),
        }) = &input.command
        else {
            return Err("unverified release boundary".into());
        };
        require(
            new.ledger.boundary.as_ref() == Some(&a.sha)
                && operation.sha == a.sha
                && nonempty(receipt)
                && old
                    .pending
                    .values()
                    .any(|e| matches!(e,Effect::Release(op) if op==operation))
                && matches!(&operation.action, ReleaseAction::PollGroup(build) if Some(build)==a.build.as_ref()),
            "unverified release boundary",
        )?;
    }
    Ok(())
}

pub(super) fn transition(
    old: &Snapshot,
    new: &Snapshot,
    p: &Policy,
    input: &Envelope,
) -> Result<(), String> {
    require(
        old.version.checked_add(1) == Some(new.version) && new.now == old.now.max(input.at),
        "invalid sequence or clock",
    )?;
    require(
        old.issues.keys().all(|id| new.issues.contains_key(id)),
        "deleted issue",
    )?;
    // A claim cannot be installed, released or rewritten by another command.
    if let Command::ReconcileIssueHead {
        request: r,
        observed_base,
    } = &input.command
    {
        let before = old.issues.get(&r.issue).ok_or("missing held issue")?;
        let after = &new.issues[&r.issue];
        if let Some(carry) = &r.revision_carry {
            let task = before.tasks.get(&carry.task).ok_or("missing revision carry task")?;
            require(r.adoption.is_none() && r.recheck.is_none() && r.resolution.is_none()
                && before.pr.is_some() && before.revision.checked_sub(1) == Some(carry.previous_revision)
                && old.confirm_blocked(r.issue, &carry.task, carry.run).is_ok()
                && task.spec.kind == Kind::Code
                && task.spec.paths == BTreeSet::from([reconcile::CARRY_CONTRACT.into()])
                && carry.conflicts == BTreeSet::from([reconcile::CARRY_CONTRACT.into(), reconcile::CARRY_PROJECT.into()])
                && after.tasks.get(&carry.task) == Some(task)
                && after.graph == before.graph && after.revision == before.revision,
                "invalid revision carry guard")?;
        }
        if let Some(a) = &r.recheck {
            if let Some(c) = &a.correction {
                let mut expected = before.clone();
                let paths = &mut expected
                    .tasks
                    .get_mut(&a.task)
                    .ok_or("missing corrected task")?
                    .spec
                    .paths;
                require(
                    before.graph.as_ref() == Some(&c.previous_graph)
                        && old.confirm_blocked(r.issue, &a.task, a.run).is_ok()
                        && old.runs[&a.run].parent == Some(a.published_run)
                        && paths.remove(reconcile::correction::OLD)
                        && paths.insert(reconcile::correction::NEW.into()),
                    "unexpected scope change",
                )?;
                if let Some(base) = observed_base {
                    expected.head = r.candidate.clone();
                    expected.graph = after.graph.clone();
                    require(
                        base == &r.base && after.graph.is_some() && after == &expected,
                        "invalid scope receipt",
                    )?;
                } else {
                    require(!old.consumed(&c.owner_decision), "owner decision consumed")?;
                }
            }
        }
        let mut expected = old.reconciliations.clone();
        let prior = expected.insert(
            r.id.clone(),
            reconcile::Claim {
                request: r.clone(),
                observed_base: observed_base.clone(),
            },
        );
        require(
            input.actor == Actor::Reconciler
                && r.delivery_ref == reconcile::DELIVERY_REF
                && !r.service_pin.is_empty()
                && input.expected == Some(old.version)
                && old.paused.contains(&r.issue)
                && old.paused == new.paused
                && old.runs == new.runs
                && old.pending == new.pending
                && old.ledger == new.ledger
                && before.digest == r.intent
                && before.head == r.head
                && before.pr == r.pr
                && old.project == r.project
                && new.reconciliations == expected
                && match (&r.adoption, observed_base) {
                    (Some(a), Some(base)) => {
                        let mut expected_issue = before.clone();
                        expected_issue.head = r.candidate.clone();
                        let t = expected_issue
                            .tasks
                            .get_mut(&a.task)
                            .ok_or("missing task")?;
                        let blocked = matches!(t.status, Status::Blocked(_))
                            && t.last == Some(a.run)
                            && t.spec.kind == Kind::Code;
                        if a.submitted.is_some() {
                            require(
                                old.runs.get(&a.run).is_some_and(|v| v.parent == Some(a.publisher()))
                                    && old.runs.get(&a.publisher()).is_some_and(|v| {
                                        v.issue == r.issue && v.key == a.task
                                            && v.revision == before.revision
                                            && v.phase == RunPhase::Stopped("Submitted".into())
                                    })
                                    && a.tested_tree == r.tree,
                                "wrong submitted owner or tested tree",
                            )?;
                        }
                        t.last = Some(a.publisher());
                        t.status = Status::Satisfied(a.publisher());
                        blocked
                            && before.pr.is_none()
                            && prior.is_none()
                            && old.version == r.version
                            && base == &r.base
                            && after == &expected_issue
                            && old.confirm_blocked(r.issue, &a.task, a.run).is_ok()
                    }
                    (Some(_), None) => false,
                    (None, None) => prior.is_none() && old.version == r.version && before == after,
                    (None, Some(_)) => {
                        prior.is_some_and(|c| c.observed_base.is_none() && c.request == *r)
                            && after.head == r.candidate
                            && after.head != before.head
                    }
                },
            "invalid reconciliation claim or receipt",
        )?;
    } else {
        require(
            old.reconciliations == new.reconciliations,
            "changed reconciliation ledger",
        )?;
        for c in old
            .reconciliations
            .values()
            .filter(|c| c.observed_base.is_none())
        {
            let id = c.request.issue;
            require(
                new.paused.contains(&id) && old.issues.get(&id) == new.issues.get(&id),
                "lost reconciliation fence",
            )?;
        }
    }
    snapshot(new, p)?;
    admissions(old, new, p, input)?;
    delivery(old, new, p, input)
}
