//! Protected release candidate promotion. Decisions use fresh observations.
//! A send has no authority until the protected refs and merge object are read back.
use super::{backlog::Promotion, evidence::VerifiedEvidence};
use crate::factory::github::valid_sha;
use serde::{Deserialize, Serialize};

mod git;
pub(super) fn includes(repo: &std::path::Path, a: &str, b: &str) -> Result<bool, String> {
    git::contains(repo, a, b)
}
mod github;
mod local;
pub use git::{carrier, carry_forward};
pub(super) use git::{object, preserve_main, recompose};
pub use github::{Github, GithubWriter};
pub use local::Local;

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Target {
    pub candidate_id: String,
    pub predecessor: String,
    pub head: String,
    pub tree: String,
}

impl Target {
    pub fn branch(&self) -> Result<String, String> {
        if self.candidate_id.len() != 64
            || !self
                .candidate_id
                .bytes()
                .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
            || ![&self.predecessor, &self.head, &self.tree]
                .iter()
                .all(|sha| valid_sha(sha))
            || self.predecessor == self.head
        {
            return Err("invalid promotion target".into());
        }
        Ok(format!("factory/release-{}", self.candidate_id))
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Commit {
    pub tree: String,
    pub parents: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pull {
    pub number: u64,
    pub base: String,
    pub head: String,
    pub state: PullState,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PullState {
    Open { clean: bool },
    Closed,
    Merged(String),
}

/// Observations come from the trusted remote, with absence distinct from a
/// failed lookup. `pull` must reject foreign repositories and unrelated refs.
pub trait Remote {
    fn protection(&mut self) -> Result<String, String>;
    fn tip(&mut self, branch: &str) -> Result<Option<String>, String>;
    fn commit(&mut self, head: &str) -> Result<Commit, String>;
    fn contains(&mut self, ancestor: &str, head: &str) -> Result<bool, String>;
    fn pull(&mut self, branch: &str) -> Result<Option<Pull>, String>;
    fn checks_passed(&mut self, head: &str) -> Result<bool, String>;

    /// GitHub requires a check on the current test merge. Other providers
    /// can verify both old ref values in their write.
    fn merge_pair(&mut self, _: &Target, _: &Pull, _: &str) -> Result<PairGate, String> {
        Ok(PairGate::Passed)
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum PairGate {
    Await,
    Publish(String),
    Passed,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Action {
    PublishRef(Target),
    OpenPull(Target),
    AuthorizeMerge {
        target: Target,
        number: u64,
        protection: String,
        test_merge: String,
        evidence_digest: String,
    },
    MergePull {
        target: Target,
        number: u64,
        protection: String,
    },
}

#[derive(Debug)]
pub enum Progress {
    Action(Action),
    AwaitQa,
    AwaitChecks,
    Promoted(Promotion),
}

fn verified(
    target: &Target,
    proof: Option<&VerifiedEvidence<'_>>,
) -> Result<Option<String>, String> {
    match proof {
        None => Ok(None),
        Some(proof) if proof.commit() == target.head && proof.tree() == target.tree => {
            Ok(proof.passed().then(|| proof.digest()))
        }
        Some(_) => Err("QA proof belongs to another candidate".into()),
    }
}

pub fn plan(
    target: &Target,
    proof: Option<&VerifiedEvidence<'_>>,
    remote: &mut impl Remote,
) -> Result<Progress, String> {
    let branch = target.branch()?;
    let evidence_digest = verified(target, proof)?;
    let protection = remote.protection()?;
    let main = remote.tip("main")?.ok_or("protected main is unavailable")?;
    let candidate_ref = remote.tip(&branch)?;
    if candidate_ref
        .as_ref()
        .is_some_and(|tip| tip != &target.head)
        || remote.commit(&target.head)?.tree != target.tree
        || !remote.contains(&target.predecessor, &target.head)?
    {
        return Err("candidate ref, tree or ancestry changed".into());
    }
    let pull = remote.pull(&branch)?;
    if let Some(pull) = &pull {
        if pull.number == 0 || pull.head != target.head {
            return Err("promotion pull request does not match the pinned candidate".into());
        }
        if let PullState::Merged(merge) = &pull.state {
            let evidence_digest = evidence_digest.ok_or("promotion lacks matching QA evidence")?;
            if !valid_sha(merge) || merge != &main {
                return Err("promotion merge is not the current protected main".into());
            }
            let commit = remote.commit(merge)?;
            if commit.tree != target.tree
                || commit.parents != [target.predecessor.clone(), target.head.clone()]
            {
                return Err(
                    "protected main tree or merge parents differ from the certified candidate"
                        .into(),
                );
            }
            if !remote.checks_passed(merge)? {
                return Ok(Progress::AwaitChecks);
            }
            if remote.tip("main")?.as_deref() != Some(merge) || remote.protection()? != protection {
                return Err("protected main or its policy changed after required checks".into());
            }
            return Ok(Progress::Promoted(Promotion {
                candidate_id: target.candidate_id.clone(),
                previous_main: target.predecessor.clone(),
                head: merge.clone(),
                tree: commit.tree,
                parents: commit.parents,
                evidence_digest,
            }));
        }
    }
    if main != target.predecessor {
        return Err("protected main advanced before promotion".into());
    }
    if candidate_ref.is_none() {
        if pull.is_some() {
            return Err("open promotion pull request lost its candidate ref".into());
        }
        return Ok(Progress::Action(Action::PublishRef(target.clone())));
    }
    let Some(pull) = pull else {
        return Ok(Progress::Action(Action::OpenPull(target.clone())));
    };
    if pull.base != main || pull.state == PullState::Closed {
        return Err("promotion pull request is closed or reports a changed base".into());
    }
    let Some(evidence_digest) = evidence_digest else {
        return Ok(Progress::AwaitQa);
    };
    if !remote.checks_passed(&target.head)? {
        return Ok(Progress::AwaitChecks);
    }
    let gate = remote.merge_pair(target, &pull, &evidence_digest)?;
    if gate == PairGate::Await
        || (gate == PairGate::Passed && pull.state != (PullState::Open { clean: true }))
    {
        return Ok(Progress::AwaitChecks);
    }
    if remote.tip("main")?.as_deref() != Some(&main)
        || !remote.tip(&branch)?.is_some_and(|tip| tip == target.head)
        || remote.pull(&branch)?.as_ref() != Some(&pull)
        || remote.protection()? != protection
    {
        return Err("promotion inputs changed after required checks".into());
    }
    if let PairGate::Publish(test_merge) = gate {
        if !valid_sha(&test_merge) || test_merge == target.head || test_merge == target.predecessor
        {
            return Err("invalid protected test merge identity".into());
        }
        return Ok(Progress::Action(Action::AuthorizeMerge {
            target: target.clone(),
            number: pull.number,
            protection,
            test_merge,
            evidence_digest,
        }));
    }
    Ok(Progress::Action(Action::MergePull {
        target: target.clone(),
        number: pull.number,
        protection,
    }))
}

/// Conditional write boundary. Creation must refuse an existing ref or PR.
/// Merge must enforce both the expected main and candidate head at the write.
pub trait RemoteWriter: Remote {
    fn send(&mut self, action: &Action) -> Result<(), String>;
}

pub fn execute(
    target: &Target,
    proof: Option<&VerifiedEvidence<'_>>,
    action: &Action,
    remote: &mut impl RemoteWriter,
    arm: impl FnOnce(&Action) -> Result<(), String>,
) -> Result<(), String> {
    if !matches!(plan(target, proof, remote)?, Progress::Action(current) if &current == action) {
        return Err("promotion action no longer matches current observations".into());
    }
    arm(action)?;
    // The caller's durable claim must reject a second send after any result.
    // A later pass may recover by observing the exact branch or PR.
    remote
        .send(action)
        .map_err(|_| "promotion outcome uncertain; reconcile from protected refs".into())
}

/// Certify that the same candidate repair reached protected integration,
/// preserving the repair as an ancestor across all subsequent candidates.
pub fn verify_fix_integration(
    original: &str,
    repaired: &str,
    remote: &mut impl Remote,
) -> Result<String, String> {
    if original == repaired || !valid_sha(original) || !valid_sha(repaired) {
        return Err("invalid candidate repair ancestry".into());
    }
    remote.protection()?;
    let integration = remote
        .tip("integration")?
        .ok_or("protected integration is unavailable")?;
    if !remote.contains(original, repaired)?
        || !remote.contains(repaired, &integration)?
        || remote.tip("integration")?.as_deref() != Some(&integration)
    {
        return Err("candidate repair is not confirmed on protected integration".into());
    }
    Ok(integration)
}

/// Authenticated, stable advance of the protected main branch.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MainDrift {
    pub(in crate::factory::async_qa) candidate_id: String,
    pub(in crate::factory::async_qa) previous_main: String,
    pub(in crate::factory::async_qa) head: String,
    pub(in crate::factory::async_qa) tree: String,
    protection: String,
}

pub fn observe_drift(
    target: &Target,
    remote: &mut impl Remote,
    publication_armed: bool,
    merge_armed: bool,
) -> Result<Option<MainDrift>, String> {
    let branch = target.branch()?;
    let protection = remote.protection()?;
    let head = remote.tip("main")?.ok_or("protected main is unavailable")?;
    if head == target.predecessor {
        return Ok(None);
    }
    let prior = remote.pull(&branch)?;
    match prior.as_ref() {
        Some(pull) if pull.head == target.head && pull.number > 0 => match &pull.state {
            PullState::Closed => {}
            PullState::Open { .. } if !merge_armed => {}
            PullState::Merged(merge)
                if valid_sha(merge)
                    && remote.contains(merge, &head)?
                    && remote.commit(merge)?
                        == (Commit {
                            tree: target.tree.clone(),
                            parents: vec![target.predecessor.clone(), target.head.clone()],
                        }) =>
            {
                return Err(
                    "historical promotion receipt needs reconciliation before repinning".into(),
                )
            }
            _ => return Err("old promotion pull request can still affect main".into()),
        },
        None if !publication_armed && !merge_armed => {}
        _ => return Err("old promotion outcome is uncertain".into()),
    }
    let tree = remote.commit(&head)?.tree;
    if !valid_sha(&head)
        || !valid_sha(&tree)
        || !remote.contains(&target.predecessor, &head)?
        || !remote.checks_passed(&head)?
        || remote.tip("main")?.as_deref() != Some(head.as_str())
        || remote.pull(&branch)? != prior
        || remote.protection()? != protection
    {
        return Err("changed main ancestry, CI or protection remains unverified".into());
    }
    Ok(Some(MainDrift {
        candidate_id: target.candidate_id.clone(),
        previous_main: target.predecessor.clone(),
        head,
        tree,
        protection,
    }))
}

#[cfg(test)]
pub(crate) mod fixture;
#[cfg(test)]
mod tests;
