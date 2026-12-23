//! A historical hosted measurement predates the candidate. Preserve only
//! that read-only dependency. The candidate still needs independent review.
use super::*;

pub(in crate::factory) const KEY: &str = "hosted-baseline";

pub(in crate::factory) fn eligible(s: &Snapshot, i: &Issue, r: &Run, x: &Resolution) -> bool {
    let Some(n) = r.deps.get(KEY) else {
        return false;
    };
    let Some(check) = i.tasks.get(KEY) else {
        return false;
    };
    let Some(old) = s.runs.get(n) else {
        return false;
    };
    let Some(parent) = r.parent else { return false };
    let Some(previous) = s.runs.get(&parent) else {
        return false;
    };
    let Some((review_key, review)) = i.tasks.iter().find(|(_, t)| t.spec.kind == Kind::Review)
    else {
        return false;
    };
    let Some(gate) = i.tasks.values().find(|t| t.spec.kind == Kind::Integration) else {
        return false;
    };
    i.tasks.len() == 4
        && service::tooling_requirements(i, r)
        && x.tip == i.head
        && x.prior.is_none()
        && x.verification_method.is_some()
        && r.deps.len() == 1
        && i.tasks[&r.key].spec.deps == BTreeSet::from([KEY.into()])
        && (if i.pr.is_some() {
            previous.issue == r.issue
                && previous.key == r.key
                && previous.revision == r.revision
                && previous.stopped.is_some()
                && previous.quarantine.is_none()
                && !s.attention.contains(&parent)
                && !s.recovering.contains(&parent)
                && previous.phase == RunPhase::Stopped("Submitted".into())
                && x.intermediate.is_none()
        } else {
            service::conflict::ancestor(s, r, parent)
        })
        && previous.deps == r.deps
        && previous.session.is_some()
        && previous.started.is_some()
        && check.spec.paths.is_empty()
        && check.spec.deps.is_empty()
        && check.last == Some(*n)
        && old.issue == r.issue
        && old.key == KEY
        && old.revision == i.revision
        && old.session.is_some()
        && old.started.is_some()
        && old.stopped.is_some()
        && old.quarantine.is_none()
        && !s.attention.contains(n)
        && !s.recovering.contains(n)
        && old.phase == RunPhase::Stopped("Submitted".into())
        && review.spec.review.as_ref() == Some(&r.key)
        && review.spec.deps.contains(&r.key)
        && gate.spec.deps.contains(review_key)
        && gate.spec.deps.contains(&r.key)
        && review.status == Status::Waiting
        && gate.status == Status::Waiting
}

// Published Code was launched on its parent. Only the downstream review
// and integration saw its submitted head. Preserve no candidate approval.
pub(in crate::factory) fn published_history(
    tx: &rusqlite::Connection,
    s: &Snapshot,
    x: &ProjectConflict,
) -> Result<(), String> {
    let i = &s.issues[&x.issue];
    for (key, t) in &i.tasks {
        if key == &x.key {
            continue;
        }
        let Status::Satisfied(n) = t.status else {
            return Err("unsatisfied prerequisite".into());
        };
        let r = s.runs.get(&n).ok_or("unknown historical run")?;
        require(
            t.last == Some(n)
                && r.issue == x.issue
                && r.revision == x.revision
                && &r.key == key
                && r.phase == RunPhase::Stopped("Submitted".into())
                && r.stopped.is_some()
                && (key == KEY || r.deps.get(&x.key) == Some(&x.run)),
            "unverified downstream history",
        )?;
        let head = if matches!(t.spec.kind, Kind::Review | Kind::Check) {
            let head: String = tx
                .query_row(
                    "SELECT head FROM service_reports WHERE run=? AND length(trim(report))>0",
                    [n],
                    |row| row.get(0),
                )
                .map_err(|_| "missing baseline or independent review")?;
            require(key == KEY || head == x.head, "wrong review head")?;
            head
        } else {
            x.head.clone()
        };
        store::service::retry_launch(tx, s, n, &head)?;
    }
    Ok(())
}

// Check the persistent provider bindings and report inside the same immediate
// transaction as the claim or confirmation. Feedback alone is not a grant.
pub(in crate::factory) fn provenance(
    tx: &rusqlite::Connection,
    s: &Snapshot,
    req: &Request,
    a: &Proposal,
) -> Result<(), String> {
    let run = s.runs.get(&a.run).ok_or("unknown proposal run")?;
    if run.deps.is_empty() {
        return Ok(());
    }
    let n = *run.deps.get(KEY).ok_or("missing baseline")?;
    let parent = run.parent.ok_or("missing stopped writer")?;
    let (head, report): (String, String) = tx
        .query_row(
            "SELECT head,report FROM service_reports WHERE run=?",
            [n],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .map_err(|_| "missing historical report")?;
    require(nonempty(&report), "empty historical report")?;
    if let Some(pr) = &req.pr {
        store::service::retry_launch(tx, s, n, &head)?;
        store::service::retry_launch(tx, s, a.run, &req.head)?;
        return published_origin(tx, a.run, run, &a.target, pr);
    }
    for (id, h) in [(n, &head), (parent, &req.head), (a.run, &req.head)] {
        store::service::retry_launch(tx, s, id, h)?;
    }
    let command = Command::RecoverTask {
        issue: req.issue,
        key: run.key.clone(),
        run: parent,
        action: Recovery::Guide {
            rationale: service::conflict::feedback(&a.target),
            options: None,
        },
    };
    let approved: bool = tx
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM inbox WHERE source='foreman-mcp'
        AND json_extract(observed,'$.actor')='Dot' AND substr(response,1,6)='{\"Ok\":'
        AND json_extract(observed,'$.command')=?)",
            [serde_json::to_string(&command).unwrap()],
            |row| row.get(0),
        )
        .map_err(|_| "missing foreman recovery")?;
    require(approved, "unverified foreman proposal")
}

pub(in crate::factory) fn preflight(
    state: &Snapshot,
    run: u64,
    x: &Resolution,
    mut fetch: impl FnMut(&str) -> Option<serde_json::Value>,
) -> Option<()> {
    let r = state.runs.get(&run)?;
    let i = state.issues.get(&r.issue)?;
    let stopped = r.parent?;
    if let Some(pr) = &i.pr {
        if !eligible(state, i, r, x)
            || i.tasks[&r.key].last != Some(run)
            || state.paused.contains(&r.issue)
            || state.attention.contains(&run)
        {
            return None;
        }
        service::conflict::unpublished(r.issue, run, &mut fetch)?;
        return github::published_baseline_refs(r.issue, stopped, pr, &i.tasks[&r.key], x, fetch);
    }
    let retained = state.runs.get(&stopped)?.parent?;
    if !eligible(state, i, r, x)
        || !service::conflict::ancestor(state, r, retained)
        || state.runs[&retained].deps != r.deps
        || i.tasks[&r.key].last != Some(run)
        || state.paused.contains(&r.issue)
        || state.attention.contains(&run)
    {
        return None;
    }
    for id in [run, stopped, retained] {
        service::conflict::unpublished(r.issue, id, &mut fetch)?;
    }
    github::baseline_refs(r.issue, &i.tasks[&r.key], x, &mut fetch)
}

// Check the actual dispatch cause both before the worker receives a prompt
// and when its retired binding is presented with a publication receipt.
pub(in crate::factory) fn published_origin(
    tx: &rusqlite::Connection,
    id: u64,
    worker: &Run,
    target: &Resolution,
    pr: &str,
) -> Result<(), String> {
    let body: String = tx
        .query_row(
            "SELECT i.observed FROM inbox i JOIN outbox o ON o.cause=i.seq
 WHERE i.source='host-projection' AND o.launch=? AND o.sent=1
 AND substr(i.response,1,6)='{\"Ok\":'",
            [id.to_string()],
            |row| row.get(0),
        )
        .map_err(|_| "missing published projection")?;
    let envelope: Envelope =
        serde_json::from_str(&body).map_err(|_| "invalid published projection")?;
    require(
        envelope.actor == Actor::Dot
            && matches!(envelope.command,Command::ProjectConflict(x)
 if x.issue==worker.issue && x.revision==worker.revision && x.key==worker.key
 && Some(x.run)==worker.parent && x.head==target.tip && x.base==target.base && x.pr==pr),
        "unverified published projection",
    )
}
