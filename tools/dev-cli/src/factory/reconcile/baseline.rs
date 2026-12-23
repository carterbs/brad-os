//! A historical hosted measurement predates the candidate. Preserve only
//! that read-only dependency. The candidate still needs independent review.
use super::*;

pub(in crate::factory) const KEY: &str = "hosted-baseline";

pub(super) fn eligible(s: &Snapshot, i: &Issue, r: &Run, x: &Resolution) -> bool {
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
        && service::tooling_checks(i, r)
        && x.tip == i.head
        && x.prior.is_none()
        && x.verification_method.is_some()
        && r.deps.len() == 1
        && i.tasks[&r.key].spec.deps == BTreeSet::from([KEY.into()])
        && service::conflict::ancestor(s, r, parent)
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
