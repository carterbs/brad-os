//! One durable poll of the independent QA consumer. The caller supplies the
//! authorized protected-branch transport. No task or worker may choose it.
use super::*;
use crate::factory::store::Store;
use promote::{Progress, PullState, RemoteWriter};
use std::{
    collections::BTreeSet,
    path::Path,
    time::{Duration, Instant},
};

pub enum Next {
    Collecting,
    Assigned(u64),
    Repair(Vec<defects::PendingProposal>),
    Verify(String),
    Promotion(Progress),
}

pub struct Consumer<'a> {
    pub directory: &'a Path,
    pub repository: &'a Path,
    pub database: &'a Path,
    pub policy: &'a Policy,
    pub maintenance: &'a BTreeSet<String>,
    pub receipts: &'a Path,
}

impl Coordinator {
    // Resolve from the entire durable queue, including merges observed on a
    // previous poll. Never fold unrelated arrivals into a frozen batch.
    pub(super) fn reconcile_repairs(
        &mut self,
        repo: &Path,
        snapshot: &Snapshot,
    ) -> Result<(), String> {
        use crate::factory::Phase;
        let mut fixes = Vec::new();
        for commit in self.queue.queued() {
            let [item] = commit.obligations.as_slice() else {
                continue;
            };
            let Some(digest) = self.defects.linked_repair(snapshot, item.issue) else {
                continue;
            };
            let issue = snapshot
                .issues
                .get(&item.issue)
                .ok_or("missing linked repair")?;
            if issue.phase != Phase::Merged(commit.oid.clone()) {
                continue;
            }
            if issue.head != item.implementation_head
                || issue.digest != item.intent_digest
                || issue.intent != item.intent
            {
                return Err("linked repair receipt changed".into());
            }
            fixes.push((commit.clone(), item.issue, digest));
        }
        for (commit, linked, digest) in fixes {
            let base = self.candidate()?.head.clone();
            let merged = promote::object(repo, &commit.oid)?;
            if merged.tree != commit.tree || merged.parents.first() != Some(&commit.first_parent) {
                return Err("repair merge no longer matches integration".into());
            }
            let (head, tree) = if commit.first_parent == base {
                (commit.oid.clone(), commit.tree)
            } else {
                // An intervening feature must stay queued. Only the independently
                // merged fix itself may extend the exact candidate here.
                let branch = &snapshot.issues[&linked].head;
                let fix = promote::object(repo, branch)?;
                if merged.parents.get(1) != Some(branch) || fix.parents != [base.clone()] {
                    return Err(
                        "linked fix must extend the frozen candidate without unrelated changes"
                            .into(),
                    );
                }
                (branch.clone(), fix.tree)
            };
            let repair = Repair {
                issue: self.defects.origin(&digest).ok_or("missing defect")?,
                head,
                tree,
                first_parent: base,
                defect_digest: digest,
                forward_integration: commit.oid,
            };
            self.repair(repair, linked, snapshot, |a, b| {
                promote::includes(repo, a, b)
            })?;
        }
        Ok(())
    }
}

impl Consumer<'_> {
    pub fn poll(&self, remote: &mut impl RemoteWriter, now: u64) -> Result<Next, String> {
        remote.protection()?;
        let tip = remote
            .tip("integration")?
            .ok_or("missing protected integration")?;
        let snapshot = Store::release_snapshot(self.database, self.policy)?;
        self.step(remote, &tip, &snapshot, now, |qa| {
            let owner = qa
                .dispatch
                .owner
                .as_ref()
                .ok_or("no broker owner for verified QA")?;
            if owner.qa_run() != qa.sequence {
                return Err("unexpected QA receipt owner".into());
            }
            evidence::host::collect(
                qa.candidate()?,
                owner,
                Instant::now() + Duration::from_secs(60),
            )
        })
    }

    pub(super) fn step(
        &self,
        remote: &mut impl RemoteWriter,
        tip: &str,
        snapshot: &Snapshot,
        now: u64,
        collect: impl FnOnce(&Coordinator) -> Result<TrustedProof, String>,
    ) -> Result<Next, String> {
        let state: Coordinator =
            journal::read(self.directory)?.ok_or("missing candidate coordinator")?;
        if !state.allows_deferred(self.policy, u64::MAX) {
            return Err("inactive QA enrollment".into());
        }
        // Retry any lost release receipt before advancing past its baseline.
        if state.delivered_to_main.contains_key(state.queue.main()) {
            state.export(self.receipts, self.repository)?;
        }
        let previous = state.queue.integration_tip();
        let delta = ingest::observe_with_snapshot(
            self.repository,
            snapshot,
            previous,
            tip,
            self.maintenance,
            now,
        )?;
        let wait = journal::transact(self.directory, |old: Option<Coordinator>| {
            let mut current = old.ok_or("lost candidate coordinator")?;
            if !current.allows_deferred(self.policy, u64::MAX)
                || current.queue.integration_tip() != previous
                || current.queue.main() != state.queue.main()
            {
                return Err("concurrent QA poll".into());
            }
            current.enqueue(&delta, now)?;
            if current.active_run.is_none()
                && current.drift_fence.is_none()
                && current.defects.awaiting_repair()
            {
                current.reconcile_repairs(self.repository, snapshot)?;
            }
            let wait = if let Some(run) = current.active_run {
                Some(Next::Assigned(run))
            } else if current.queue.active().is_none() {
                Some(Next::Collecting)
            } else if current.defects.awaiting_repair() {
                Some(Next::Repair(current.proposals(snapshot)?))
            } else {
                None
            };
            Ok((current, wait))
        })?;
        // A running or uncertain worker keeps its ownership. An empty queue
        // has no stale proof or publication to invalidate.
        let wait = match wait {
            Some(next @ (Next::Assigned(_) | Next::Collecting)) => return Ok(next),
            other => other,
        };
        let queued: Coordinator = journal::read(self.directory)?.ok_or("missing candidate")?;
        let target = queued.target()?;
        let main = remote.tip("main")?.ok_or("missing protected main")?;
        if main != target.predecessor {
            // Reconcile a confirmed matching merge through the normal exact
            // proof path, including when its write response was lost.
            let landed = remote.pull(&target.branch()?)?.is_some_and(|pull| {
                pull.head == target.head && pull.state == PullState::Merged(main)
            });
            if !landed {
                Coordinator::requalify(self.directory, self.repository, remote)?;
            }
        }
        if let Some(wait) = wait {
            return Ok(wait);
        }
        journal::transact(self.directory, |current: Option<Coordinator>| {
            let mut current = current.ok_or("lost candidate coordinator")?;
            if !current.cleared() {
                current.pin(self.repository)?;
            }
            Ok((current, ()))
        })?;
        let current: Coordinator = journal::read(self.directory)?.ok_or("missing candidate")?;
        let proof = current.cleared().then(|| collect(&current)).transpose()?;
        let progress = Coordinator::advance(self.directory, remote, proof.as_ref())?;
        if matches!(progress, Progress::Promoted(_)) {
            journal::read::<Coordinator>(self.directory)?
                .ok_or("missing promotion")?
                .export(self.receipts, self.repository)?;
        }
        if matches!(progress, Progress::AwaitQa) {
            if current.cleared() {
                return Err("lost QA proof".into());
            }
            if !remote.checks_passed(&current.candidate()?.head)? {
                return Ok(Next::Promotion(Progress::AwaitChecks));
            }
            return Ok(Next::Verify(current.candidate()?.id()));
        }
        Ok(Next::Promotion(progress))
    }
}
