//! Rebuild a pinned candidate after an independently protected main advance.
//! A remote observation fences the old revision before any new Git work.
use super::*;
use promote::{Action, Remote};
use std::path::Path;

impl Coordinator {
    pub fn requalify(
        dir: &Path,
        repo: &Path,
        remote: &mut impl Remote,
    ) -> Result<Option<String>, String> {
        let _dispatcher = journal::dispatcher(dir)?;
        let state: Self = journal::read(dir)?.ok_or("missing candidate coordinator")?;
        if state.activation.is_none() {
            return Err("QA requalification requires enrollment".into());
        }
        if state.queue.active().is_none() {
            return Ok(None);
        }
        let target = state.target()?;
        let main = remote.tip("main")?.ok_or("protected main is unavailable")?;
        if main == target.predecessor {
            return if state.drift_fence.is_none() {
                Ok(None)
            } else {
                Err("fenced protected main reverted to the old predecessor".into())
            };
        }
        journal::transact(dir, |current: Option<Self>| {
            let mut current = current.ok_or("lost candidate coordinator")?;
            if current.target()? != target {
                return Err("QA candidate changed before drift could be fenced".into());
            }
            current.drift_fence = Some(target.candidate_id.clone());
            current.last_poll = None;
            Ok((current, ()))
        })?;
        let state: Self = journal::read(dir)?.ok_or("lost candidate coordinator")?;
        if state.target()? != target
            || state.drift_fence.as_ref() != Some(&target.candidate_id)
            || state.active_run.is_some()
        {
            return Err("retain existing QA ownership until confirmed stopped".into());
        }
        let reference_armed = state
            .sent
            .values()
            .any(|action| matches!(action, Action::PublishRef(old) if *old == target));
        let pull_armed = state
            .sent
            .values()
            .any(|action| matches!(action, Action::OpenPull(old) if *old == target));
        let authority_armed = state.sent.values().any(|action| match action {
            Action::AuthorizeMerge { target: old, .. } | Action::MergePull { target: old, .. } => {
                *old == target
            }
            Action::PublishRef(_) | Action::OpenPull(_) => false,
        });
        let observe = |remote: &mut _| {
            observe_candidate(
                &target,
                remote,
                reference_armed,
                pull_armed,
                authority_armed,
            )
        };
        let drift = observe(remote)?;
        let (replacement, carried) = promote::recompose(repo, state.candidate()?, &drift)?;
        let confirmed = observe(remote)?;
        if drift != confirmed {
            return Err("protected main changed during requalification".into());
        }
        journal::transact(dir, |current: Option<Self>| {
            let mut current = current.ok_or("lost candidate coordinator")?;
            if current.target()? != target
                || current.drift_fence.as_ref() != Some(&target.candidate_id)
                || current.active_run.is_some()
                || current.sent != state.sent
                || current.activation != state.activation
            {
                return Err(
                    "QA state or prior promotion writes changed during requalification".into(),
                );
            }
            let candidate = current.queue.requalify_main(
                &target.candidate_id,
                &drift.previous_main,
                &drift.head,
                replacement,
                carried,
            )?;
            let id = candidate.id();
            current.clearance = None;
            current.drift_fence = None;
            current.dispatch = Default::default();
            Ok((current, Some(id)))
        })
    }
}

fn observe_candidate(
    target: &promote::Target,
    remote: &mut impl Remote,
    reference_armed: bool,
    pull_armed: bool,
    authority_armed: bool,
) -> Result<promote::MainDrift, String> {
    let published = match remote.tip(&target.branch()?)? {
        Some(head) if head == target.head => true,
        None => false,
        Some(_) => {
            return Err("obsolete candidate branch no longer matches its published head".into())
        }
    };
    let publication_unknown = pull_armed || reference_armed && !published;
    promote::observe_drift(target, remote, publication_unknown, authority_armed)?
        .ok_or_else(|| "main drift disappeared before requalification".to_owned())
}

#[cfg(test)]
mod tests;
