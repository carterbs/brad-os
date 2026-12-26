//! A worker may keep a tested candidate, including after a rejected evidence
//! submission. Follow journal parents only, never a SHA suggested in feedback.
use super::*;
use crate::factory::{codex::Binding, RunPhase};

pub(in crate::factory) fn prior_submission(s: &Snapshot, id: u64) -> Option<u64> {
    let run = s.runs.get(&id)?;
    let issue = s.issues.get(&run.issue)?;
    let task = issue.tasks.get(&run.key)?;
    let tree = s.proofs.get(&id)?.tree.as_deref()?;
    if issue.revision != run.revision
        || issue.pr.is_some()
        || s.paused.contains(&run.issue)
        || task.spec.kind != Kind::Code
        || task.spec.contract.is_none()
        || issue
            .tasks
            .values()
            .filter(|t| t.spec.kind == Kind::Code)
            .count()
            != 1
        || s.assigned_sources.get(&id) != Some(&issue.head)
    {
        return None;
    }
    let mut n = id;
    loop {
        let prev = s.runs.get(&n)?.parent.filter(|p| *p < n)?;
        let p = s.runs.get(&prev)?;
        if p.issue != run.issue
            || p.key != run.key
            || p.revision != run.revision
            || p.deps != run.deps
            || p.stopped.is_none()
            || p.quarantine.is_some()
            || s.attention.contains(&prev)
            || s.recovering.contains(&prev)
            || s.assigned_sources.get(&prev) != Some(&issue.head)
            || Binding::restore(p.session.as_deref()?).ok()?.run() != prev
        {
            return None;
        }
        match &p.phase {
            RunPhase::Stopped(kind) if kind == "Continue" => n = prev,
            RunPhase::Stopped(kind) if kind == "Submitted" => {
                let proof = s.proofs.get(&prev)?;
                proof.validate(&task.spec, &issue.head).ok()?;
                return (proof.tree.as_deref() == Some(tree)).then_some(prev);
            }
            _ => return None,
        }
    }
}

// Read-only preflight through the same GitHub and broker gates as Check.
// No effect or receipt is added to the journal.
pub(in crate::factory) fn verified_submission(
    p: &Policy,
    s: &Snapshot,
    run: u64,
    head: &str,
    read: impl FnMut(&str) -> Option<Value>,
) -> Option<String> {
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch: read,
    };
    let Receipt::Verified {
        candidate: Some(sha),
    } = api.candidate(p, s, run, head, None)?
    else {
        return None;
    };
    let r = s.runs.get(&run)?;
    if api.tip(&format!("factory/issue-{}", r.issue))? != sha {
        return None;
    }
    (crate::factory::vm::proof::verified(s, run, &sha) == Ok(true)).then_some(sha)
}

pub(super) struct Origin {
    pub(super) sha: String,
    pub(super) commit: Value,
    pub(super) refs: Vec<(String, String)>,
    pub(super) retained: bool,
}
impl<F: FnMut(&str) -> Option<Value>> Api<'_, F> {
    // Recheck the original publication and each exact task ref at both gates.
    // Metadata commits must be one-parent children with identical contents.
    pub(super) fn origin(
        &mut self,
        s: &Snapshot,
        run: u64,
        parent: &str,
        sha: &str,
        commit: Value,
    ) -> Option<Origin> {
        let mut out = Origin {
            sha: sha.into(),
            commit,
            refs: Vec::new(),
            retained: false,
        };
        let mut id = run;
        loop {
            let ps = out.commit["parents"].as_array()?;
            let Some(first) = ps.first().and_then(|p| oid(&p["sha"])) else {
                break;
            };
            if first == parent {
                break;
            }
            if ps.len() == 2
                && crate::factory::service::resolution::pins(s, id)
                    .is_some_and(|(_, tip, _)| tip == first)
            {
                out.retained = self.retained_parent(s, id, first, oid(&ps[1]["sha"])?)?;
                break;
            }
            if self.repo != BRADOS || self.base != INTEGRATION {
                break;
            }
            let Some(prior) = prior_submission(s, id) else {
                break;
            };
            let name = format!("factory/task-{}-{prior}", s.runs.get(&run)?.issue);
            let previous = self.tip(&name)?;
            if previous != out.sha {
                if ps.len() != 1 || previous != first {
                    break;
                }
                let meta = self.read(&format!("git/commits/{previous}"))?;
                if meta["sha"] != previous
                    || meta["tree"]["sha"] != out.commit["tree"]["sha"]
                    || qa_record(&meta).is_none()
                {
                    break;
                }
                out.commit = meta;
                out.sha = previous.clone();
            }
            out.refs.push((name, previous));
            id = prior;
        }
        Some(out)
    }
}
