//! A private operator grant selects one transition from a specific accepted
//! plan. It never changes the scheduler snapshot, retry lineage or evidence.
use super::*;

pub(super) fn migration_key(issue: u64, i: &Issue, task: &Spec, parent: Option<u64>) -> String {
    // For a first assignment with external integration inputs, the scheduler
    // binds a new source only after every required merge is verified.
    let bind_later = parent.is_none()
        && task.contract.as_ref().is_some_and(|c| {
            c.inputs
                .iter()
                .any(|e| matches!(e.output, OutputKind::Integration | OutputKind::Change))
        });
    hash(&(
        "candidate-migration-v1",
        issue,
        &i.policy_digest,
        &i.digest,
        &i.graph,
        i.revision,
        task,
        parent,
        (!bind_later).then_some(&i.head),
    ))
}

pub(super) fn migrated(s: &Snapshot, run: u64, policy: &Policy, private: &Path) -> bool {
    let Some(r) = s.runs.get(&run) else {
        return false;
    };
    let i = &s.issues[&r.issue];
    let t = &i.tasks[&r.key];
    if policy.project != s.project
        || i.policy_digest != hash(policy)
        || i.pr.is_some()
        || i.graph.is_none()
        || t.status != Status::Assigned(run)
        || t.last != Some(run)
        || r.phase != RunPhase::Launching
        || r.session.is_some()
        || r.started.is_some()
        || r.stopped.is_some()
        || r.quarantine.is_some()
        || s.assigned_sources.get(&run) != Some(&i.head)
        || s.needs_source(r.issue)
        || s.resolved_inputs(r.issue, &t.spec).is_none()
        || !post_merge_qa_eligible(s, run, true)
    {
        return false;
    }
    let stopped = |n: &u64, old: &Run| {
        old.issue == r.issue
            && old.session.is_some()
            && old.stopped.is_some()
            && old.quarantine.is_none()
            && !s.attention.contains(n)
            && !s.recovering.contains(n)
    };
    let history = || {
        s.runs
            .range(..run)
            .rev()
            .filter(|(_, old)| old.issue == r.issue)
    };
    if !history().any(|(n, old)| {
        old.key == policy.planner.key
            && old.revision.checked_add(1) == Some(i.revision)
            && stopped(n, old)
            && matches!(&old.phase,RunPhase::Stopped(reason) if reason=="plan")
    }) {
        return false;
    }
    match history().find(|(_, old)| old.key == r.key && old.revision == r.revision) {
        Some((n, old))
            if r.parent == Some(*n)
                && stopped(n, old)
                && matches!(&old.phase,RunPhase::Stopped(reason) if reason=="blocked" || reason=="Cancelled")
                && s.assigned_sources.get(n) == Some(&i.head) =>
        {
            ()
        }
        None if r.parent.is_none() => (),
        _ => return false,
    }
    let key = migration_key(r.issue, i, &t.spec, r.parent);
    matches!(async_qa::journal::read::<std::collections::BTreeSet<String>>(&private.join("candidate-migrations")), Ok(Some(grants)) if grants.contains(&key))
}
