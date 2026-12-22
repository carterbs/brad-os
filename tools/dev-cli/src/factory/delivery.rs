//! The provider attests first-parent edges separately from merge receipts.
//! Network arrival order is not necessarily Git order.
use super::{BTreeMap, BTreeSet, Deserialize, Policy, Serialize};

#[cfg(test)]
mod tests;

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub enum ReleaseInput {
    Baseline(String),
    Commit {
        parent: String,
        sha: String,
        change: MainChange,
    },
    Demand,
    Retry,
    Supersede,
    Receipt {
        operation: ReleaseEffect,
        status: ReleaseStatus,
    },
}

impl ReleaseInput {
    pub fn privileged(&self) -> bool {
        matches!(self, Self::Demand | Self::Retry | Self::Supersede)
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub enum MainChange {
    Issue(u64),
    Other(String),
    Revert(u64),
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ReleaseEffect {
    pub sha: String,
    pub attempt: u64,
    pub action: ReleaseAction,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub enum ReleaseAction {
    MacQa,
    Upload(String),
    Lookup(String),
    PollGroup(String),
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub enum ReleaseStatus {
    Verified {
        build: String,
        report: String,
    },
    /// Definitive failure, never a transport timeout.
    Failed(String),
    Unknown,
    /// App Store Connect confirms the ambiguous upload did not occur.
    Absent,
    Processing,
    /// Provider attests access by the configured tester group.
    TesterAccess(String),
}

#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
pub struct Ledger {
    tip: Option<String>,
    pub boundary: Option<String>,
    merged: BTreeMap<u64, String>,
    commits: BTreeMap<String, MainChange>,
    outstanding: Vec<u64>,
    // A freeze preceding a known revert would include code absent from its
    // membership. Include the revert and all intervening eligible commits.
    revert_floor: Option<(String, usize)>,
    idle_since: Option<u64>,
    demand_queued: bool,
    pub active: Option<Batch>,
    pub archive: Vec<Batch>,
    operation: Option<ReleaseEffect>,
    attempt: u64,
    builds: BTreeSet<String>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct Batch {
    pub sha: String,
    pub issues: Vec<u64>,
    pub triggers: Vec<String>,
    pub build: Option<String>,
    pub qa: Option<String>,
    pub failure: Option<String>,
    pub access: Option<String>,
}

impl Ledger {
    // Only a verified two-parent promotion can group several issue receipts
    // into one main commit. Ordinary Demand never creates an empty release.
    pub(super) fn promoted(
        parent: &str,
        sha: &str,
        issues: &[u64],
    ) -> Result<(Self, ReleaseEffect), String> {
        if parent == sha
            || sha.is_empty()
            || issues.is_empty()
            || issues.iter().collect::<BTreeSet<_>>().len() != issues.len()
        {
            return Err("invalid promotion membership".into());
        }
        let operation = ReleaseEffect {
            sha: sha.into(),
            attempt: 1,
            action: ReleaseAction::MacQa,
        };
        let ledger = Self {
            boundary: Some(parent.into()),
            tip: Some(sha.into()),
            outstanding: issues.to_vec(),
            active: Some(Batch {
                sha: sha.into(),
                issues: issues.to_vec(),
                triggers: vec!["promotion".into()],
                build: None,
                qa: None,
                failure: None,
                access: None,
            }),
            operation: Some(operation.clone()),
            attempt: 1,
            ..Self::default()
        };
        Ok((ledger, operation))
    }

    pub fn pending(&self) -> bool {
        self.operation.is_some()
    }

    pub fn merged(&mut self, issue: u64, sha: String) -> Result<(), String> {
        if self.merged.get(&issue) == Some(&sha) {
            return Ok(());
        }
        if sha.trim().is_empty()
            || self.merged.contains_key(&issue)
            || self.merged.values().any(|s| s == &sha)
            || self.commits.contains_key(&sha)
        {
            return Err("conflicting inclusion".into());
        }
        self.merged.insert(issue, sha);
        Ok(())
    }

    fn append(&mut self, parent: String, sha: String, change: MainChange) -> Result<(), String> {
        if self.tip.as_ref() != Some(&parent)
            || sha.trim().is_empty()
            || self.commits.contains_key(&sha)
        {
            return Err("unexplained main history".into());
        }
        let inclusion = self
            .merged
            .iter()
            .find_map(|(&id, s)| (s == &sha).then_some(id));
        match change {
            MainChange::Issue(id) if inclusion == Some(id) => self.outstanding.push(id),
            MainChange::Other(ref reason) if inclusion.is_none() && !reason.trim().is_empty() => {}
            MainChange::Revert(id)
                if inclusion.is_none()
                    && self
                        .merged
                        .get(&id)
                        .is_some_and(|s| self.commits.contains_key(s)) =>
            {
                // A revert changes the next candidate, never an existing freeze.
                self.outstanding.retain(|i| *i != id);
                self.revert_floor = Some((sha.clone(), self.outstanding.len()));
            }
            _ => return Err("unverified main inclusion".into()),
        }
        self.tip = Some(sha.clone());
        self.commits.insert(sha, change);
        Ok(())
    }

    fn receipt(
        &mut self,
        operation: ReleaseEffect,
        status: ReleaseStatus,
        events: &mut Vec<String>,
    ) -> Result<Option<ReleaseAction>, String> {
        use ReleaseAction::*;
        use ReleaseStatus::*;
        if self.operation.as_ref() != Some(&operation) {
            return Err("stale release operation".into());
        }
        let b = self.active.as_mut().ok_or("no frozen release")?;
        let next = match (operation.action, status) {
            (MacQa, Verified { build, report })
                if !build.trim().is_empty()
                    && !report.trim().is_empty()
                    && self.builds.insert(build.clone()) =>
            {
                b.qa = Some(report);
                b.build = Some(build.clone());
                Some(Upload(build))
            }
            (Upload(id) | Lookup(id), Unknown) => Some(Lookup(id)),
            (Lookup(id), Absent) => Some(Upload(id)),
            (Upload(id) | Lookup(id) | PollGroup(id), Processing) | (PollGroup(id), Unknown) => {
                Some(PollGroup(id))
            }
            (PollGroup(build), TesterAccess(receipt)) if !receipt.trim().is_empty() => {
                b.access = Some(receipt);
                self.boundary = Some(b.sha.clone());
                let old_len = self.outstanding.len();
                self.outstanding.retain(|id| !b.issues.contains(id));
                if let Some((_, n)) = &mut self.revert_floor {
                    *n = n.saturating_sub(old_len - self.outstanding.len());
                }
                events.push(format!("release.available {} {build}", b.sha));
                self.archive
                    .push(self.active.take().ok_or("missing release")?);
                None
            }
            (_, Failed(reason)) if !reason.trim().is_empty() => {
                events.push(format!("release.failed {} {reason}", b.sha));
                b.failure = Some(reason);
                None
            }
            _ => return Err("invalid release receipt".into()),
        };
        self.operation = None;
        Ok(next)
    }

    pub fn step(
        &mut self,
        now: u64,
        idle: bool,
        p: &Policy,
        input: Option<ReleaseInput>,
    ) -> Result<(Option<ReleaseEffect>, Vec<String>), String> {
        use ReleaseInput::*;
        let demand = matches!(input, Some(Demand));
        if demand
            && self
                .active
                .as_ref()
                .is_some_and(|b| self.outstanding.iter().any(|id| !b.issues.contains(id)))
        {
            self.demand_queued = true;
        }
        let mut events = vec![];
        let mut next = None;
        let mut triggers = vec![];
        let mut count = self.outstanding.len();
        match input {
            Some(Baseline(sha)) => {
                if self.tip.is_some()
                    || sha.trim().is_empty()
                    || self.merged.values().any(|s| s == &sha)
                {
                    return Err("invalid baseline".into());
                }
                self.boundary = Some(sha.clone());
                self.tip = Some(sha.clone());
                self.commits
                    .insert(sha, MainChange::Other("baseline".into()));
            }
            Some(Commit {
                parent,
                sha,
                change,
            }) => self.append(parent, sha, change)?,
            Some(Receipt { operation, status }) => {
                next = self.receipt(operation, status, &mut events)?
            }
            Some(Retry | Supersede) => {
                let batch = self
                    .active
                    .as_ref()
                    .filter(|b| b.failure.is_some())
                    .ok_or("no failed batch")?;
                if matches!(input, Some(Retry)) {
                    next = Some(ReleaseAction::MacQa);
                    self.active.as_mut().ok_or("no batch")?.failure = None;
                } else {
                    if self.tip.as_ref() == Some(&batch.sha) || count == 0 {
                        return Err("no replacement revision".into());
                    }
                    self.archive.push(self.active.take().ok_or("no batch")?);
                    triggers.push("supersede".into());
                }
            }
            _ => {}
        }
        if self.outstanding.is_empty() {
            self.demand_queued = false;
        }
        if !idle {
            self.idle_since = None
        }
        let quiet = idle && now.saturating_sub(*self.idle_since.get_or_insert(now)) >= p.idle;
        if self.active.is_none() && !self.outstanding.is_empty() {
            count = self.outstanding.len();
            let sha = if triggers.is_empty() {
                if count >= p.release_count as usize {
                    count = p.release_count as usize;
                    triggers.push("count".into());
                }
                if quiet {
                    triggers.push("idle".into())
                }
                if demand || self.demand_queued {
                    triggers.push("demand".into())
                }
                if let Some((floor, n)) = self.revert_floor.as_ref().filter(|(_, n)| count <= *n) {
                    count = *n;
                    floor.clone()
                } else {
                    let id = self.outstanding[..count].last().ok_or("empty release")?;
                    self.merged.get(id).ok_or("missing inclusion")?.clone()
                }
            } else {
                self.tip.clone().ok_or("missing tip")?
            };
            if !triggers.is_empty() {
                self.demand_queued = false;
                self.revert_floor = None;
                events.push(format!("release.started {sha}"));
                self.active = Some(Batch {
                    sha,
                    issues: self.outstanding[..count].to_vec(),
                    triggers,
                    build: None,
                    qa: None,
                    failure: None,
                    access: None,
                });
                next = Some(ReleaseAction::MacQa);
            }
        }
        let effect = if let Some(action) = next {
            self.attempt = self
                .attempt
                .checked_add(1)
                .ok_or("release attempt overflow")?;
            self.operation = Some(ReleaseEffect {
                sha: self.active.as_ref().ok_or("missing freeze")?.sha.clone(),
                attempt: self.attempt,
                action,
            });
            self.operation.clone()
        } else {
            None
        };
        Ok((effect, events))
    }
}
