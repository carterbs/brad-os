//! A read-only join of pinned Git history and the committed factory journal.
use super::backlog::{Commit, Obligation};
use crate::factory::{
    github::valid_sha, hash, store::Store, Effect, Issue, Phase, Policy, Snapshot,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
    process::{Command, Stdio},
};

#[cfg(test)]
mod tests;

/// The caller pins the protected integration tip and independently attests
/// the exact maintenance commits. Unclassified history can include a factory
/// PR whose GitHub merge appeared before its journal receipt.
pub fn observe(
    repo: &Path,
    journal: &Path,
    policy: &Policy,
    previous: &str,
    integration: &str,
    maintenance: &BTreeSet<String>,
    observed_at: u64,
) -> Result<Vec<Commit>, String> {
    let snapshot = Store::release_snapshot(journal, policy)?;
    observe_with_snapshot(
        repo,
        &snapshot,
        previous,
        integration,
        maintenance,
        observed_at,
    )
}

/// Read history using a snapshot already verified by the trusted caller.
pub fn observe_with_snapshot(
    repo: &Path,
    snapshot: &Snapshot,
    previous: &str,
    integration: &str,
    maintenance: &BTreeSet<String>,
    observed_at: u64,
) -> Result<Vec<Commit>, String> {
    commit_tree(repo, previous)?;
    commit_tree(repo, integration)?;
    if maintenance.iter().any(|sha| !valid_sha(sha)) {
        return Err("invalid maintenance commit identity".into());
    }
    let history = git_text(
        repo,
        &[
            "log",
            "--first-parent",
            "--reverse",
            "--no-notes",
            "--no-show-signature",
            "--format=%H%x00%P%x00%T%x00%ct",
            &format!("{previous}..{integration}"),
            "--",
        ],
    )?;
    let mut receipts = BTreeMap::<&str, Vec<_>>::new();
    let mut assigned_heads = BTreeSet::new();
    for (&id, issue) in &snapshot.issues {
        if let Phase::Merged(oid) = &issue.phase {
            receipts.entry(oid).or_default().push((id, issue));
        }
        assigned_heads.insert(issue.head.as_str());
    }
    for effect in snapshot.pending.values() {
        if let Effect::Merge { head, .. } = effect {
            assigned_heads.insert(head);
        }
    }

    let mut commits: Vec<Commit> = Vec::new();
    for line in history.lines() {
        let prior = commits.last().map_or(previous, |entry| entry.oid.as_str());
        let commit = Revision::parse(line, prior, observed_at)?;
        let obligations = match (receipts.get(commit.oid), maintenance.contains(commit.oid)) {
            (None, true)
                if !commit
                    .other_parents
                    .iter()
                    .any(|sha| assigned_heads.contains(sha)) =>
            {
                vec![]
            }
            (Some(matches), false) if matches.len() == 1 => {
                let (id, issue) = matches[0];
                vec![commit.obligation(repo, id, issue)?]
            }
            _ => {
                return Err(format!(
                    "unknown or ambiguous integration commit {}",
                    commit.oid
                ))
            }
        };
        commits.push(Commit {
            oid: commit.oid.into(),
            first_parent: prior.into(),
            tree: commit.tree.into(),
            obligations,
        });
    }
    if commits.last().map_or(previous, |entry| entry.oid.as_str()) != integration {
        return Err("integration history did not reach the pinned tip".into());
    }
    Ok(commits)
}

/// Resolve a full commit ID to its exact tree. Git can peel tags and accept
/// object abbreviations, so compare its resulting ID with the input.
pub fn commit_tree(repo: &Path, oid: &str) -> Result<String, String> {
    if !valid_sha(oid) {
        return Err("expected a full commit SHA".into());
    }
    let info = git_text(
        repo,
        &[
            "show",
            "--no-notes",
            "--no-show-signature",
            "-s",
            "--format=%H %T",
            &format!("{oid}^{{commit}}"),
            "--",
        ],
    )?;
    let Some((actual, tree)) = info.trim_end().split_once(' ') else {
        return Err("unexpected Git commit query result".into());
    };
    if actual != oid || !valid_sha(tree) {
        return Err("invalid Git commit identity".into());
    }
    Ok(tree.into())
}

struct Revision<'a> {
    oid: &'a str,
    first_parent: &'a str,
    other_parents: Vec<&'a str>,
    tree: &'a str,
    timestamp: u64,
}

impl<'a> Revision<'a> {
    fn parse(line: &'a str, prior: &str, observed_at: u64) -> Result<Self, String> {
        let fields: Vec<_> = line.split('\0').collect();
        let [oid, parents, tree, stamp] = fields.as_slice() else {
            return Err("invalid Git history record".into());
        };
        let mut parents = parents.split(' ');
        let first_parent = parents.next().unwrap_or_default();
        let other_parents: Vec<_> = parents.collect();
        let timestamp = stamp
            .parse::<u64>()
            .map_err(|_| "invalid Git commit time")?;
        if first_parent != prior
            || !valid_sha(oid)
            || !valid_sha(tree)
            || other_parents.iter().any(|sha| !valid_sha(sha))
            || timestamp > observed_at
        {
            return Err("discontinuous or invalid first-parent history".into());
        }
        Ok(Self {
            oid,
            first_parent,
            other_parents,
            tree,
            timestamp,
        })
    }

    fn obligation(&self, repo: &Path, id: u64, issue: &Issue) -> Result<Obligation, String> {
        if id == 0
            || !valid_sha(&issue.head)
            || issue.intent.artifact.is_some()
            || issue.intent.criteria.is_empty()
            || issue.intent.criteria.iter().any(|criterion| criterion.trim().is_empty())
            || hash(&issue.intent) != issue.digest
            // The existing merge reader also supports a single-parent receipt.
            || !(self.other_parents.is_empty() || self.other_parents == [issue.head.as_str()])
        {
            return Err(format!("invalid evidence for merged issue {id}"));
        }
        let paths = git_text(
            repo,
            &[
                "diff-tree",
                "--no-commit-id",
                "--no-renames",
                "--no-ext-diff",
                "--no-textconv",
                "--ignore-submodules=none",
                "--name-only",
                "-r",
                "-z",
                self.first_parent,
                self.oid,
                "--",
            ],
        )?
        .split_terminator('\0')
        .map(str::to_owned)
        .collect();
        Ok(Obligation {
            issue: id,
            intent_digest: issue.digest.clone(),
            intent: issue.intent.clone(),
            paths,
            implementation_head: issue.head.clone(),
            merged_at: self.timestamp,
        })
    }
}

// A pinned host repository and full SHA arguments keep revision lookup
// independent of the worker checkout. Disable replacement objects and
// inherited Git configuration, and never forward Git stderr to workers.
fn run_git(repo: &Path, args: &[&str]) -> Result<Vec<u8>, String> {
    let output = Command::new("git")
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_GRAFT_FILE", "/dev/null")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .current_dir(repo)
        .arg("--no-replace-objects")
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .map_err(|_| "Git unavailable for QA history")?;
    if !output.status.success() {
        return Err("Git could not read QA commit data".into());
    }
    Ok(output.stdout)
}

fn git_text(repo: &Path, args: &[&str]) -> Result<String, String> {
    String::from_utf8(run_git(repo, args)?).map_err(|_| "Git data must be UTF-8".into())
}
