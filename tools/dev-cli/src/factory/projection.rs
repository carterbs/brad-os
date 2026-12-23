//! An issue can contain a copy of a protected tree without a merge parent.
//! Only a host decision can select that comparison point. The worker still
//! proposes an ordinary two-parent resolution and the host verifies it again.
use super::*;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProjectConflict {
    pub issue: u64,
    pub key: String,
    pub run: u64,
    pub revision: u64,
    pub pr: String,
    pub head: String,
    pub base: String,
    pub snapshot: String,
}

impl ProjectConflict {
    pub(super) fn assign(&self, s: &mut Snapshot, p: &Policy) -> Result<(), String> {
        let i = s.issues.get(&self.issue).ok_or("missing issue")?;
        let t = i.tasks.get(&self.key).ok_or("missing task")?;
        let r = s.runs.get(&self.run).ok_or("missing run")?;
        let scope = format!(
            "{}issue {} against integration ",
            service::CONFLICT_SCOPE,
            self.issue
        );
        let published = !t.spec.deps.is_empty();
        let reason = if published {
            "the repair requires a single implementation owner with independent scope"
        } else {
            "issue changes extend beyond the implementation task's approved paths"
        };
        require(
            s.strict_priority
                && s.recovering.is_empty()
                && !s.paused.contains(&self.issue)
                && matches!(&i.phase,Phase::Blocked(why) if why.starts_with(&scope) && why.ends_with(&format!(". {reason}")))
                && i.pr.as_ref() == Some(&self.pr)
                && i.revision == self.revision
                && i.head == self.head
                && i.intent.artifact.is_none()
                && self.head != self.base
                && self.snapshot != self.base
                && self.snapshot != self.head
                && [&self.head, &self.base, &self.snapshot]
                    .iter()
                    .all(|x| github::valid_sha(x))
                && t.spec.kind == Kind::Code
                && (!published
                    || (service::tooling_requirements(i, r)
                        && t.spec.deps == BTreeSet::from([reconcile::baseline::KEY.into()])
                        && i.tasks.len() == 4
                        && r.deps.len() == 1))
                && !t.spec.paths.is_empty()
                && t.repairs < p.repair_limit
                && t.last == Some(self.run)
                && t.status == Status::Satisfied(self.run)
                && r.issue == self.issue
                && r.key == self.key
                && r.revision == self.revision
                && r.phase == RunPhase::Stopped("Submitted".into())
                && i.tasks.iter().all(|(k, x)| {
                    x.spec.contract.is_none()
                        && matches!(x.status, Status::Satisfied(_))
                        && (k == &self.key
                            || (published && k == reconcile::baseline::KEY)
                            || (x.spec.kind != Kind::Code && x.spec.deps.contains(&self.key)))
                })
                && !s.runs.iter().any(|(n, x)| {
                    x.issue == self.issue
                        && (x.stopped.is_none()
                            || x.quarantine.is_some()
                            || s.attention.contains(n))
                })
                && !s
                    .reconciliations
                    .values()
                    .any(|c| c.request.issue == self.issue && c.observed_base.is_none()),
            "requires settled scope-blocked PR and exact approved legacy writer",
        )?;
        let mut target=reconcile::Resolution{tip:self.head.clone(),base:self.base.clone(),prior:None,intermediate:None,
            verification_method:Some(format!("Verify the copied protected snapshot {} on the first-parent history of the assigned integration. Verify git diff --no-renames from that snapshot to the issue tip changes only allowed paths. The raw common ancestor predates the copy. Use git merge-tree --write-tree --name-only --merge-base={} with issue tip first and assigned integration second to identify the real conflicts. Confirm all are approved and all other paths outside scope match integration exactly. In the private worktree record the ordinary two merge parents with git merge --no-commit --no-ff, then load that verified projected tree with git read-tree --reset -u before editing. Never manually resolve or alter any outside path. Preserve both behaviors, inspect the full diff against integration and verify fresh QA on the exact tree. Follow the conflict proposal protocol, publishing only your task ref.",self.snapshot,self.snapshot))};
        if published {
            target.verification_method = Some(format!("Verify the unique merge base {} and both exact refs for this existing PR. Resolve only approved conflicts. Preserve the historical hosted baseline, comparison rules and all protected checks. Preserve the full current verification suite and optimization. Rebind the formal contract after merging. Run all assigned tests on the combined tree. Independent review and matched hosted measurements are still required. Publish only the new task proposal.", self.snapshot));
        }
        s.get(self.issue)?.phase = Phase::Candidate;
        s.repair(
            p,
            self.issue,
            self.key.clone(),
            service::conflict::feedback(&target),
        )?;
        s.events.push(format!(
            "issue {} PR {} conflict review on protected snapshot {} after run {}",
            self.issue, self.pr, self.snapshot, self.run
        ));
        Ok(())
    }
}
