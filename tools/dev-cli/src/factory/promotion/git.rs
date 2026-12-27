use std::{
    path::Path,
    process::{Command, Output},
};

pub(super) fn run_git(root: &Path, args: &[&str]) -> Result<Output, String> {
    let output = Command::new("git")
        .current_dir(root)
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .output()
        .map_err(|_| "Git is required for factory release".to_owned())?;
    Ok(output)
}

pub(super) fn git_text(root: &Path, args: &[&str]) -> Result<String, String> {
    let output = run_git(root, args)?;
    if !output.status.success() {
        return Err("Git could not read the requested release revision".into());
    }
    String::from_utf8(output.stdout).map_err(|_| "Git returned invalid revision data".into())
}

pub(super) fn valid_sha(value: &str) -> bool {
    value.len() == 40
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

pub fn worktree_add(root: &Path, path: &Path, sha: &str) -> Result<(), String> {
    if !valid_sha(sha) {
        return Err("invalid QA source SHA".into());
    }
    let output = run_git(
        root,
        &["worktree", "add", "--detach", &path.to_string_lossy(), sha],
    )?;
    if output.status.success() {
        Ok(())
    } else {
        Err("could not create the isolated release QA worktree".into())
    }
}

pub fn worktree_root_sha(root: &Path, path: &Path) -> Result<String, String> {
    let sha = git_text(path, &["rev-parse", "HEAD"])?;
    let sha = sha.trim().to_owned();
    if !valid_sha(&sha) {
        return Err("QA worktree is not on a verified commit".into());
    }
    let common = common_dir(root)?;
    let linked = common_dir(path)?;
    if common != linked {
        return Err("QA checkout is not linked to the trusted repository".into());
    }
    Ok(sha)
}

pub fn verify_clean_worktree(root: &Path, path: &Path, expected_sha: &str) -> Result<(), String> {
    if worktree_root_sha(root, path)? != expected_sha {
        return Err("QA worktree is not on the requested source SHA".into());
    }
    let status = git_text(path, &["status", "--porcelain=v1", "--untracked-files=all"])?;
    if !status.is_empty() {
        return Err("QA worktree contains uncommitted source changes".into());
    }
    Ok(())
}

fn common_dir(root: &Path) -> Result<std::path::PathBuf, String> {
    let common = git_text(root, &["rev-parse", "--git-common-dir"])?;
    let common = Path::new(common.trim());
    let common = if common.is_absolute() {
        common.to_owned()
    } else {
        root.join(common)
    };
    common
        .canonicalize()
        .map_err(|_| "Git common directory is unavailable".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, path::PathBuf};

    struct Fixture {
        _dir: tempfile::TempDir,
        root: PathBuf,
        integration: String,
    }

    fn git(root: &Path, args: &[&str]) -> String {
        let output = Command::new("git")
            .current_dir(root)
            .args(args)
            .output()
            .unwrap();
        assert!(output.status.success(), "git {args:?}: {:?}", output.stderr);
        String::from_utf8(output.stdout).unwrap().trim().to_owned()
    }

    fn commit(root: &Path, name: &str, contents: &str, message: &str) -> String {
        fs::write(root.join(name), contents).unwrap();
        git(root, &["add", name]);
        git(
            root,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "-m",
                message,
            ],
        );
        git(root, &["rev-parse", "HEAD"])
    }

    fn fixture() -> Fixture {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("repo");
        fs::create_dir_all(&root).unwrap();
        git(&root, &["init", "-q", "-b", "main"]);
        git(&root, &["config", "user.name", "Factory Fixture"]);
        let integration = commit(&root, "feature.txt", "original", "fixture");
        Fixture {
            _dir: dir,
            root,
            integration,
        }
    }
    #[test]
    fn candidate_qa_checkout_is_linked_to_the_verified_repository() {
        let fixture = fixture();
        let worktree = fixture._dir.path().join("qa-worktree");
        worktree_add(&fixture.root, &worktree, &fixture.integration).unwrap();
        assert_eq!(
            worktree_root_sha(&fixture.root, &worktree).unwrap(),
            fixture.integration
        );
        verify_clean_worktree(&fixture.root, &worktree, &fixture.integration).unwrap();
    }

    #[test]
    fn candidate_qa_checkout_rejects_tracked_and_untracked_changes() {
        let fixture = fixture();
        let worktree = fixture._dir.path().join("qa-worktree");
        worktree_add(&fixture.root, &worktree, &fixture.integration).unwrap();
        fs::write(worktree.join("feature.txt"), "modified QA source").unwrap();
        assert!(
            verify_clean_worktree(&fixture.root, &worktree, &fixture.integration)
                .unwrap_err()
                .contains("uncommitted")
        );
        git(&worktree, &["checkout", "--", "feature.txt"]);
        fs::write(worktree.join("untracked.txt"), "untracked QA source").unwrap();
        assert!(
            verify_clean_worktree(&fixture.root, &worktree, &fixture.integration)
                .unwrap_err()
                .contains("uncommitted")
        );
    }
}
