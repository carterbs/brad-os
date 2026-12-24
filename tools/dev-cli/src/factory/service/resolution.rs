//! One bounded worker-owned resolution per approved task revision. A diagnostic
//! selects a check, never a commit, permission, approval or shell command.
use super::*;

#[cfg(test)]
mod tests;
pub(super) mod verification;

pub(in crate::factory) fn dedicated_verification(s: &Snapshot, id: u64) -> bool {
    verification::assignment(s, id).is_some() || refill::required(s, s.runs[&id].parent)
}

const REASSESS: &str = "Reassess verified worker evidence ";
// Reopen one exhausted, already submitted task only when today's ordinary
// host checks accept the exact publication. The copy never grants credit.
// Resolve uses the normal versioned mailbox and dispatches the worker.
fn reassess(
    s: &Snapshot,
    p: &Policy,
    at: u64,
    mut verify: impl FnMut(&Snapshot, u64, &str) -> Option<String>,
) -> Option<Envelope> {
    if !s.recovering.is_empty() {
        return None;
    }
    for (&id, i) in &s.issues {
        if i.phase != Phase::Active
            || i.pr.is_some()
            || i.intent.artifact.is_some()
            || !settled(s, id)
        {
            continue;
        }
        for (key, t) in &i.tasks {
            let (Some(run), Status::Blocked(reason)) = (t.last, &t.status) else {
                continue;
            };
            if !matches!(
                reason.as_str(),
                "rebuild candidate with the current issue head as its first parent"
                    | "missing or mismatched host VM evidence for exact tree"
            ) || s.feedback.get(&run) != Some(reason)
                || t.spec.kind != Kind::Code
                || t.spec.contract.is_none()
                || t.repairs != p.repair_limit
                || t.retries != 0
                || s.assigned_sources.get(&run) != Some(&i.head)
                || s.attention.contains(&run)
                || i.tasks.iter().any(|(k, v)| {
                    k != key
                        && (v.spec.kind == Kind::Code
                            || !matches!(v.status, Status::Waiting | Status::Satisfied(_)))
                })
                || !s.fits_recovery(p, id, &t.spec)
            {
                continue;
            }
            let r = s.runs.get(&run)?;
            if !matches!(&r.phase,RunPhase::Stopped(v) if v=="Submitted")
                || !r
                    .session
                    .as_deref()
                    .is_some_and(|session| Binding::restore(session).is_ok_and(|b| b.run() == run))
                || s.runs.iter().any(|(n, old)| {
                    old.issue == id
                        && old.key == *key
                        && old.revision == i.revision
                        && s.feedback.get(n).is_some_and(|v| v.starts_with(REASSESS))
                })
            {
                continue;
            }
            let mut view = s.clone();
            view.get(id).ok()?.tasks.get_mut(key)?.status = Status::Checking(run);
            if view.checked_proof(run).is_none() {
                continue;
            }
            let Some(sha) = verify(&view, run, &i.head).filter(|v| github::valid_sha(v)) else {
                continue;
            };
            let reason=format!("{REASSESS}{sha} from run {run}. The prior submission is eligible for your independent assessment. Read back the issue and prior task refs and verify the exact tree and previous evidence. Decide whether further testing is necessary. If sufficient, publish only your absent task ref at the unchanged commit, read back both refs, then submit your own observations. Do not repeat checks solely for a new attempt. Preserve review and CI. If ownership or evidence is uncertain, report the exception to the foreman.");
            return Some(Envelope {
                source: "worker-reassessment".into(),
                id: format!("reassess-{run}-{}", s.version),
                schema: 1,
                actor: Actor::Dot,
                expected: Some(s.version),
                at,
                command: Command::Resolve {
                    issue: id,
                    key: Some(key.clone()),
                    reason,
                },
            });
        }
    }
    None
}

const PREFIX: &str = "Worker resolution ";
const PLAN: &str = "Reassess the blocker against the approved outcome and current repository. Choose the implementation and tests within the agreed scope. Preserve earlier restrictions. A retry does not grant permission, change a required input, or authorize a prerequisite. If a product decision or new access is still needed, identify it and stop.";
const MERGE: &str = "You own reconciliation and publication. Re-fetch and verify both tips, prior work and the absent task ref. Preserve the issue history and integrate the pinned integration commit into it privately. Resolve conflicts yourself within allowed_paths, preserving current behavior. Compare the entire final delta to that commit. Keep root Cargo.lock identical to that commit if outside scope. Verify the combined tree. A clean advance of integration alone requires no repeat validation. Keep the same tested tree and parents. Publish exactly one tested two-parent merge under the current assignment rules. An old instruction to wait for a host bundle, a separate reconciliation receipt or a second single-parent commit is superseded. The protected review and proof gates still apply. Never rewrite history, publish an empty change or bypass a test.";
const SUITE: &str = " The protected base includes the broker test with anonymous control sockets. Run the full suite there under ordinary worker permissions. Keep all restart assertions and record the results.";

// Carry the verified tips across private continuations. Never use a worker's
// free-form result, a sibling's handoff or an older revision as a parent pin.
pub(in crate::factory) fn pins(s: &Snapshot, run: u64) -> Option<(u64, &str, &str)> {
    let r = s.runs.get(&run)?;
    let mut n = run;
    loop {
        let prior = s.runs.get(&n)?.parent.filter(|p| *p < n)?;
        let before = s.runs.get(&prior)?;
        if before.issue != r.issue || before.key != r.key || before.revision != r.revision {
            return None;
        }
        match &before.phase {
            RunPhase::Stopped(why) if why == "Continue" => n = prior,
            RunPhase::Stopped(why) if why == "blocked" => {
                let header = s
                    .feedback
                    .get(&prior)?
                    .lines()
                    .next()?
                    .strip_prefix(PREFIX)?;
                let (tip, base) = header.split_once(' ')?;
                return (github::valid_sha(tip) && github::valid_sha(base))
                    .then_some((prior, tip, base));
            }
            _ => return None,
        }
    }
}

pub(super) fn attach(s: &Snapshot, run: u64, packet: &mut Value) {
    if let Some((stopped, tip, base)) = pins(s, run) {
        packet["worker_resolution"] =
            json!({"stopped_run":stopped,"issue_tip":tip,"integration":base});
    }
    if packet["task"]["kind"] != "Planning" {
        return;
    }
    // A fresh planner cannot read the prior conversation. The immediate
    // parent's feedback is already in the packet. Keep older guidance on
    // this exact planning lineage, without replaying automated retry text.
    let Some(current) = s.runs.get(&run) else {
        return;
    };
    let mut history = Vec::new();
    let mut child = run;
    while let Some(id) = s.runs[&child].parent.filter(|id| *id < child) {
        let Some(prior) = s.runs.get(&id) else { break };
        if prior.issue != current.issue
            || prior.revision != current.revision
            || prior.key != current.key
        {
            break;
        }
        if child != run && matches!(&prior.phase, RunPhase::Stopped(reason) if reason == "blocked")
        {
            if let Some(note) = s.feedback.get(&id).filter(|note| !note.starts_with(PREFIX)) {
                history.push(json!({"run":id, "guidance":note}));
            }
        }
        child = id;
    }
    if !history.is_empty() {
        history.reverse();
        packet["prior_planner_guidance"] = Value::Array(history);
    }
}

pub(super) fn live(
    s: &Snapshot,
    p: &Policy,
    db: &Store,
    at: u64,
    mut read: impl FnMut(&str, Instant) -> Option<Value>,
) -> Option<Envelope> {
    let deadline = Instant::now() + Duration::from_secs(30);
    choose(
        s,
        p,
        at,
        |n, head| {
            db.check_retry_launch(s, n, head).ok()?;
            db.question(n).ok()?
        },
        |run, plan, suite| {
            github::resolution_target(s, run, plan, suite, |path| read(path, deadline))
        },
    )
    .or_else(|| {
        reassess(s, p, at, |view, run, head| {
            db.check_retry_launch(view, run, head).ok()?;
            let until = Instant::now() + Duration::from_secs(45);
            github::verified_submission(p, view, run, head, |path| read(path, until))
        })
    })
    .or_else(|| {
        verification::choose(
            s,
            p,
            at,
            |n, why| guest::verified(db, s, n, why).is_some(),
            |path| read(path, deadline),
        )
    })
}

pub(in crate::factory) fn settled(s: &Snapshot, id: u64) -> bool {
    !s.paused.contains(&id)
        && !s.runs.iter().any(|(n, r)| {
            r.issue == id
                && (r.stopped.is_none() || r.quarantine.is_some() || s.attention.contains(n))
        })
        && !s
            .reconciliations
            .values()
            .any(|c| c.request.issue == id && c.observed_base.is_none())
        && !s.pending.values().any(|e| match e {
            Effect::Check { run, .. }
            | Effect::Publish { run, .. }
            | Effect::Observe { run }
            | Effect::Cancel { run } => s.runs.get(run).is_none_or(|r| r.issue == id),
            Effect::Launch { issue, .. }
            | Effect::Pr { issue, .. }
            | Effect::Gate { issue, .. }
            | Effect::Merge { issue, .. } => *issue == id,
            Effect::Release(_) => false,
        })
}

// Previous executors resumed the same planner thread. Only an independently
// bound new thread counts as a fresh assessment. Never repeat a second guide.
fn spent(s: &Snapshot, run: u64, plan: bool) -> bool {
    let current = &s.runs[&run];
    let mut prior = s.runs.iter().filter(|(n, r)| {
        r.issue == current.issue
            && r.revision == current.revision
            && r.key == current.key
            && s.feedback.get(n).is_some_and(|v| v.starts_with(PREFIX))
    });
    let Some((&id, old)) = prior.next() else {
        return false;
    };
    if !plan || prior.next().is_some() || current.parent != Some(id) || pins(s, run).is_none() {
        return true;
    }
    let binding = |r: &Run| r.session.as_deref().and_then(|v| Binding::restore(v).ok());
    !matches!((binding(old),binding(current)), (Some(a),Some(b))
        if a.run()==id && b.run()==run && a.thread()==b.thread() && a.turn()!=b.turn())
}

fn choose(
    s: &Snapshot,
    p: &Policy,
    at: u64,
    mut evidence: impl FnMut(u64, &str) -> Option<String>,
    mut target: impl FnMut(u64, bool, bool) -> Option<(String, String)>,
) -> Option<Envelope> {
    if !s.recovering.is_empty() {
        return None;
    }
    let mut choices = Vec::new();
    for (&id, i) in &s.issues {
        if !matches!(i.phase, Phase::Planning | Phase::Active)
            || i.pr.is_some()
            || i.intent.artifact.is_some()
            || !github::valid_sha(&i.head)
            || !settled(s, id)
        {
            continue;
        }
        for (key, t) in &i.tasks {
            let (Status::Blocked(why), Some(run)) = (&t.status, t.last) else {
                continue;
            };
            let plan = t.spec.kind == Kind::Planning
                && i.phase == Phase::Planning
                && why == "Planner requires intervention";
            let suite = why == decisions::MISSING;
            let writer = t.spec.kind == Kind::Code
                && t.spec.contract.is_some()
                && !t.spec.paths.is_empty()
                && i.phase == Phase::Active
                && (why == "Codex reported a blocker" || suite)
                && s.assigned_sources.get(&run) == Some(&i.head);
            if !(plan || writer)
                || t.retries != 0
                || t.repairs != 0
                || s.proofs.contains_key(&run)
                || s.confirm_blocked(id, key, run).is_err()
                || i.tasks.iter().any(|(k, other)| {
                    k != key
                        && (other.spec.kind == Kind::Code
                            || !matches!(other.status, Status::Waiting | Status::Satisfied(_)))
                })
                || spent(s, run, plan)
            {
                continue;
            }
            let Some(q) = evidence(run, &i.head) else {
                continue;
            };
            let lower = q.to_ascii_lowercase();
            if q.trim().is_empty()
                || [
                    "provider safety",
                    "intent_conflict:",
                    "ambiguous write",
                    "unknown ownership",
                    "uncertain publication",
                ]
                .iter()
                .any(|v| lower.contains(v))
            {
                continue;
            }
            if suite {
                if !(lower.contains("af_unix")
                    && lower.contains("supervisor")
                    && lower.contains("eperm")
                    && lower.contains("bind"))
                {
                    continue;
                }
            } else if decisions::decision_kind(&q).is_some()
                || (writer
                    && !(lower.contains("integration")
                        && (lower.contains("conflict") || lower.contains("reconcil"))))
            {
                continue;
            }
            let mut view = s.clone();
            view.get(id).ok()?.tasks.get_mut(key)?.status = Status::Waiting;
            if view.fits_recovery(p, id, &t.spec) {
                choices.push((i.priority, run, id, key, plan, suite));
            }
        }
    }
    choices.sort_unstable();
    for (_, run, issue, key, plan, suite) in choices {
        let Some((tip, base)) = target(run, plan, suite) else {
            continue;
        };
        let steps = if plan { PLAN } else { MERGE };
        let extra = if suite { SUITE } else { "" };
        let rationale = format!("{PREFIX}{tip} {base}\n{steps}{extra}");
        return Some(Envelope {
            source: "worker-resolution".into(),
            id: format!("resolve-{run}-{}", s.version),
            schema: 1,
            actor: Actor::Dot,
            at,
            expected: Some(s.version),
            command: Command::RecoverTask {
                issue,
                key: key.clone(),
                run,
                action: Recovery::Guide {
                    rationale,
                    options: None,
                },
            },
        });
    }
    None
}
