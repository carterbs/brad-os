//! Fail closed for a factory commit if Git would address a different checkout
//! or branch. This local guard supplements the remote ancestry checks.
use std::{
    env, fs,
    path::Path,
    process::{Command, ExitCode},
};

fn task_branch(branch: &str) -> bool {
    let Some((issue, run)) = branch
        .strip_prefix("factory/task-")
        .and_then(|s| s.split_once('-'))
    else {
        return false;
    };
    [issue, run].iter().all(|s| {
        s.parse::<u64>()
            .is_ok_and(|id| id > 0 && id.to_string() == *s)
    })
}

fn git(cwd: &Path, args: &[&str]) -> Result<String, String> {
    let output = Command::new("git")
        .current_dir(cwd)
        .args(args)
        .output()
        .map_err(|e| e.to_string())?;
    if !output.status.success() {
        return Err("Git must be on an attached task branch in a linked worktree".into());
    }
    String::from_utf8(output.stdout).map_err(|_| "invalid Git metadata".into())
}

fn check(cwd: &Path, expected: &str) -> Result<(), String> {
    if !task_branch(expected) {
        return Err("BRAD_FACTORY_BRANCH must be factory/task-<issue>-<run>".into());
    }
    let metadata = git(
        cwd,
        &[
            "rev-parse",
            "--path-format=absolute",
            "--show-toplevel",
            "--absolute-git-dir",
            "--git-common-dir",
        ],
    )?;
    let paths: Vec<_> = metadata.lines().map(Path::new).collect();
    let [root, private, common] = paths.as_slice() else {
        return Err("invalid worktree metadata".into());
    };
    if private.parent() != Some(common.join("worktrees").as_path()) || !root.join(".git").is_file()
    {
        return Err("a dedicated linked Git worktree is required".into());
    }
    // Match Git's backlink as well. An inherited GIT_DIR must never make
    // another worktree's branch authorize a commit from this directory.
    let backlink = fs::read_to_string(private.join("gitdir")).map_err(|e| e.to_string())?;
    let registered = private
        .join(backlink.trim_end_matches(['\r', '\n']))
        .canonicalize()
        .map_err(|e| e.to_string())?;
    if registered != cwd.canonicalize().map_err(|e| e.to_string())?.join(".git") {
        return Err("run the factory commit from its registered worktree root".into());
    }
    if git(cwd, &["symbolic-ref", "--quiet", "HEAD"])?
        .lines()
        .collect::<Vec<_>>()
        != [format!("refs/heads/{expected}")]
    {
        return Err(format!("expected the assigned branch {expected}"));
    }
    Ok(())
}

fn main() -> ExitCode {
    let result = env::var("BRAD_FACTORY_BRANCH")
        .map_err(|_| "missing BRAD_FACTORY_BRANCH".to_string())
        .and_then(|branch| {
            let cwd = env::current_dir().map_err(|e| e.to_string())?;
            check(&cwd, &branch)
        });
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("Factory commit rejected: {message}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canonical_task_ids_only() {
        for branch in [
            "",
            "main",
            "factory/issue-2",
            "factory/task-0-1",
            "factory/task-1-0",
            "factory/task-1-2-3",
            "factory/task-01-1",
            "factory/task-1-+3",
            "factory/task-1-18446744073709551616",
            "factory/task-1-2\n",
        ] {
            assert!(
                check(Path::new("."), branch)
                    .unwrap_err()
                    .contains("BRAD_FACTORY_BRANCH"),
                "{branch:?}"
            );
        }
        assert!(task_branch("factory/task-53-128"));
    }

    #[test]
    fn only_matching_registered_linked_worktree_can_commit() {
        let dir = tempfile::tempdir().unwrap();
        let primary = dir.path();
        let branch = "factory/task-1-2";
        let linked = primary.join("linked checkout");
        assert!(check(primary, branch).is_err());
        git(primary, &["init", "-q", "-b", "factory/task-1-1"]).unwrap();
        git(
            primary,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "-c",
                "commit.gpgsign=false",
                "commit",
                "--allow-empty",
                "-m",
                "fixture",
            ],
        )
        .unwrap();
        assert!(check(primary, "factory/task-1-1")
            .unwrap_err()
            .contains("dedicated"));
        git(
            primary,
            &["worktree", "add", "-b", branch, "linked checkout"],
        )
        .unwrap();
        check(&linked, branch).unwrap();
        assert!(check(&linked, "factory/task-1-3")
            .unwrap_err()
            .contains("assigned"));
        let child = linked.join("child");
        fs::create_dir(&child).unwrap();
        assert!(check(&child, branch).unwrap_err().contains("root"));
        git(&linked, &["checkout", "--detach"]).unwrap();
        assert!(check(&linked, branch).unwrap_err().contains("attached"));
    }
}
