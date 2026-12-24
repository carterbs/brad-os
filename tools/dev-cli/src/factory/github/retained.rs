//! Observe a retained publication without changing the journaled source.
//! The worker still owes a fresh, fully verified two-parent candidate.
use super::*;
use crate::factory::RunPhase;
use base64::{engine::general_purpose::STANDARD, Engine};

const SUPERVISOR: &str = "tools/dev-cli/src/factory/vm/supervisor.rs";

pub(in crate::factory) fn resolution_target(
    s: &Snapshot,
    run: u64,
    plan: bool,
    suite: bool,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<(String, String)> {
    let r = s.runs.get(&run)?;
    let i = s.issues.get(&r.issue)?;
    protection::integration(&mut fetch)?;
    if plan {
        let base = private_base(r.issue, &i.head, fetch)?;
        return (base != i.head).then(|| (i.head.clone(), base));
    }
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch: &mut fetch,
    };
    let tip = api.tip(&format!("factory/issue-{}", r.issue))?;
    let base = api.tip(INTEGRATION)?;
    if api.relation(&base, &tip)? != "diverged"
        || (tip != i.head && !api.retained_parent(s, run, &tip, &base)?)
    {
        return None;
    }
    if suite {
        // A worker diagnostic can suggest a missing capability but only the
        // independently protected input can establish that it is available.
        let file = api.read(&format!("contents/{SUPERVISOR}?ref={base}"))?;
        if file["type"] != "file"
            || file["encoding"] != "base64"
            || STANDARD
                .decode(file["content"].as_str()?.replace('\n', ""))
                .ok()?
                .as_slice()
                != include_bytes!("../vm/supervisor.rs")
        {
            return None;
        }
    }
    let mut observed = i.clone();
    observed.head = tip.clone();
    if api.tip(INTEGRATION)? != base || !recovery_refs(r.issue, &observed, run, false, fetch) {
        return None;
    }
    Some((tip, base))
}

impl<F: FnMut(&str) -> Option<Value>> Api<'_, F> {
    // A fast-forward alone is insufficient. The prior task ref must still
    // attest to the exact submitted generation in this same revision.
    pub(super) fn retained_parent(
        &mut self,
        s: &Snapshot,
        run: u64,
        tip: &str,
        base: &str,
    ) -> Option<bool> {
        let r = s.runs.get(&run)?;
        let i = s.issues.get(&r.issue)?;
        if self.repo != BRADOS
            || self.base != INTEGRATION
            || i.pr.is_some()
            || i.tasks
                .values()
                .filter(|t| t.spec.kind == Kind::Code)
                .count()
                != 1
            || s.assigned_sources.get(&run) != Some(&i.head)
            || i.revision != r.revision
            || s.paused.contains(&r.issue)
        {
            return Some(false);
        }
        let mut n = run;
        loop {
            let Some(prev) = s.runs.get(&n)?.parent.filter(|p| *p < n) else {
                return Some(false);
            };
            let prior = s.runs.get(&prev)?;
            if prior.issue != r.issue
                || prior.revision != r.revision
                || prior.key != r.key
                || prior.deps != r.deps
                || prior.stopped.is_none()
                || prior.quarantine.is_some()
                || s.recovering.contains(&prev)
                || s.attention.contains(&prev)
            {
                return Some(false);
            }
            match &prior.phase {
                RunPhase::Stopped(status) if status == "Submitted" => {
                    if self.tip(&format!("factory/task-{}-{prev}", r.issue))? != tip {
                        return Some(false);
                    }
                    break;
                }
                RunPhase::Stopped(status) if matches!(status.as_str(), "blocked" | "Continue") => {
                    n = prev
                }
                _ => return Some(false),
            }
        }
        // Accept exactly a direct child or a repair after a merge with a
        // protected ancestor. No unknown chain of intermediate writes.
        let parents = self.parents(tip)?;
        let [first] = parents.as_slice() else {
            return Some(false);
        };
        if first != &i.head {
            let merge = self.parents(first)?;
            let [old, upstream] = merge.as_slice() else {
                return Some(false);
            };
            if old != &i.head || self.relation(upstream, base)? != "ahead" {
                return Some(false);
            }
        }
        Some(self.relation(&i.head, tip)? == "ahead")
    }
}
