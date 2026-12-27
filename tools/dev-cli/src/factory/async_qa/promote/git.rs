use super::{Commit, MainDrift, Target};
use crate::factory::{
    async_qa::backlog::{Candidate, Carrier},
    github::valid_sha,
};
use std::{
    collections::BTreeSet,
    path::Path,
    process::{Command, Output, Stdio},
};

pub(super) fn command(repo: &Path) -> Command {
    let mut command = Command::new("/usr/bin/git");
    command
        .env_clear()
        .current_dir(repo)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_NO_REPLACE_OBJECTS", "1")
        .env("LC_ALL", "C")
        .args(["-c", "core.hooksPath=/dev/null"])
        .stdin(Stdio::null())
        .stderr(Stdio::null());
    command
}

fn checked(output: Output) -> Result<String, String> {
    if !output.status.success() {
        return Err("Git could not inspect or create the pinned candidate".into());
    }
    let text = String::from_utf8(output.stdout).map_err(|_| "invalid Git response")?;
    Ok(text.trim().to_owned())
}

pub(super) fn contains(repo: &Path, parent: &str, head: &str) -> Result<bool, String> {
    if !valid_sha(parent) || !valid_sha(head) {
        return Err("invalid Git ancestry input".into());
    }
    match command(repo)
        .args(["merge-base", "--is-ancestor", parent, head])
        .status()
        .map_err(|_| "Git could not check candidate ancestry")?
        .code()
    {
        Some(0) => Ok(true),
        Some(1) => Ok(false),
        _ => Err("Git could not check candidate ancestry".into()),
    }
}

pub(in crate::factory::async_qa) fn object(repo: &Path, head: &str) -> Result<Commit, String> {
    if !valid_sha(head) {
        return Err("invalid Git candidate identity".into());
    }
    let line = checked(
        command(repo)
            .args(["show", "-s", "--format=%H %T %P", head, "--"])
            .output()
            .map_err(|_| "Git could not inspect candidate commit")?,
    )?;
    let mut parts = line.split_whitespace();
    let sha = parts.next();
    let tree = parts
        .next()
        .filter(|tree| valid_sha(tree))
        .ok_or("invalid Git tree")?;
    let parents: Vec<_> = parts.map(str::to_owned).collect();
    if sha != Some(head) || !parents.iter().all(|parent| valid_sha(parent)) {
        return Err("invalid Git commit".into());
    }
    Ok(Commit {
        tree: tree.to_owned(),
        parents,
    })
}

/// Create a deterministic local commit for strict protected-main PRs. GitHub
/// merge commits introduce ancestry that may not exist on integration. The
/// prior integration anchor must be an ancestor of both sides. If it differs
/// from current main, a clean merge must reproduce the selected tree exactly.
pub fn carrier(repo: &Path, target: &Target, certified_source: &str) -> Result<Carrier, String> {
    target.branch()?;
    if object(repo, &target.head)?.tree != target.tree
        || !contains(repo, certified_source, &target.predecessor)?
        || !contains(repo, certified_source, &target.head)?
        || (object(repo, certified_source)?.tree != object(repo, &target.predecessor)?.tree
            && clean_merge_tree(repo, target)? != target.tree)
    {
        return Err("candidate would omit previously promoted source".into());
    }
    build_commit(repo, target, &target.tree)
}

/// Apply the prior certified main's repairs to the next bounded prefix. Both
/// sides retain the preceding integration anchor. Fail on a real Git conflict
/// and require fresh QA on the resulting commit, even after a clean merge.
pub fn carry_forward(
    repo: &Path,
    candidate: &Candidate,
) -> Result<(Carrier, BTreeSet<String>), String> {
    let target = Target {
        candidate_id: candidate.id(),
        predecessor: candidate.main.clone(),
        head: candidate.head.clone(),
        tree: candidate.tree.clone(),
    };
    target.branch()?;
    if object(repo, &target.head)?.tree != target.tree
        || !contains(repo, &candidate.base, &target.predecessor)?
        || !contains(repo, &candidate.base, &target.head)?
    {
        return Err("repair carry does not match the certified history".into());
    }
    let carried = verified_carries(repo, candidate, &target.predecessor)?;
    if carried.is_empty() {
        return Err("no previously certified repairs need carrying".into());
    }
    let tree = clean_merge_tree(repo, &target)?;
    Ok((build_commit(repo, &target, &tree)?, carried))
}

/// Use the new main as the first parent and preserve the entire original
/// candidate on the second. A conflict leaves the old candidate fenced.
pub(in crate::factory::async_qa) fn recompose(
    repo: &Path,
    candidate: &Candidate,
    drift: &MainDrift,
) -> Result<(Carrier, BTreeSet<String>), String> {
    let target = Target {
        candidate_id: candidate.id(),
        predecessor: drift.head.clone(),
        head: candidate.head.clone(),
        tree: candidate.tree.clone(),
    };
    target.branch()?;
    if drift.candidate_id != target.candidate_id
        || drift.previous_main != candidate.main
        || object(repo, &target.predecessor)?.tree != drift.tree
        || object(repo, &target.head)?.tree != target.tree
        || !contains(repo, &candidate.main, &target.predecessor)?
        || !contains(repo, &candidate.base, &target.predecessor)?
        || !contains(repo, candidate.source(), &target.head)?
    {
        return Err("main requalification does not match the exact Git objects".into());
    }
    let carried = verified_carries(repo, candidate, &target.predecessor)?;
    let tree = clean_merge_tree(repo, &target)?;
    if tree == drift.tree {
        return Err(
            "new main already contains the candidate tree; reconcile prior delivery".into(),
        );
    }
    Ok((build_commit(repo, &target, &tree)?, carried))
}

pub(in crate::factory::async_qa) fn preserve_main(
    repo: &Path,
    candidate: &Candidate,
) -> Result<(Carrier, BTreeSet<String>), String> {
    let target = Target {
        candidate_id: candidate.id(),
        predecessor: candidate.main.clone(),
        head: candidate.head.clone(),
        tree: candidate.tree.clone(),
    };
    target.branch()?;
    if object(repo, &target.head)?.tree != target.tree
        || !contains(repo, &candidate.base, &target.predecessor)?
        || !contains(repo, candidate.source(), &target.head)?
    {
        return Err("could not preserve the certified main tree".into());
    }
    let carried = verified_carries(repo, candidate, &target.predecessor)?;
    let tree = clean_merge_tree(repo, &target)?;
    Ok((build_commit(repo, &target, &tree)?, carried))
}

fn verified_carries(
    repo: &Path,
    candidate: &Candidate,
    main: &str,
) -> Result<BTreeSet<String>, String> {
    let mut carried = BTreeSet::new();
    for repair in candidate.missing_carries() {
        let commit = object(repo, &repair.head)?;
        if commit.tree != repair.tree
            || commit.parents.first() != Some(&repair.first_parent)
            || !contains(repo, &repair.head, main)?
            || !carried.insert(repair.defect_digest.clone())
        {
            return Err("protected main does not contain the recorded repair".into());
        }
    }
    Ok(carried)
}

fn clean_merge_tree(repo: &Path, target: &Target) -> Result<String, String> {
    let output = command(repo)
        .args([
            "merge-tree",
            "--write-tree",
            "--no-messages",
            &target.predecessor,
            &target.head,
        ])
        .output()
        .map_err(|_| "Git could not merge the previous release into the next prefix")?;
    if output.status.code() == Some(1) {
        return Err("protected main conflicts with the pinned candidate".into());
    }
    let tree = checked(output)?;
    if !valid_sha(&tree) {
        return Err("Git returned invalid carried source".into());
    }
    Ok(tree)
}

pub(super) fn build_commit(
    repo: &Path,
    target: &Target,
    expected_tree: &str,
) -> Result<Carrier, String> {
    let seconds = checked(
        command(repo)
            .args(["show", "-s", "--format=%ct", &target.head, "--"])
            .output()
            .map_err(|_| "Git could not read candidate timestamp")?,
    )?;
    let seconds = seconds
        .parse::<u64>()
        .map_err(|_| "invalid candidate timestamp")?;
    let date = format!("@{seconds} +0000");
    let message = format!(
        "BradOS release candidate\n\nSelected source {}\nCandidate {}",
        target.head, target.candidate_id
    );
    let head = checked(
        command(repo)
            .env("GIT_AUTHOR_NAME", "BradOS Factory")
            .env("GIT_COMMITTER_NAME", "BradOS Factory")
            .env("GIT_AUTHOR_EMAIL", "factory@brados.invalid")
            .env("GIT_COMMITTER_EMAIL", "factory@brados.invalid")
            .env("GIT_AUTHOR_DATE", &date)
            .env("GIT_COMMITTER_DATE", &date)
            .args([
                "-c",
                "commit.gpgsign=false",
                "commit-tree",
                expected_tree,
                "-p",
                &target.predecessor,
                "-p",
                &target.head,
                "-m",
                &message,
            ])
            .output()
            .map_err(|_| "Git could not create candidate commit")?,
    )?;
    let Commit { tree, parents } = object(repo, &head)?;
    if tree != expected_tree || parents != [target.predecessor.clone(), target.head.clone()] {
        return Err("Git returned the wrong candidate tree or ancestry".into());
    }
    Ok(Carrier {
        head,
        tree,
        parents,
    })
}
