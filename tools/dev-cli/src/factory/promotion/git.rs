use super::Preview;
use std::{
    path::Path,
    process::{Command, Output},
};

const REMOTE: &str = "https://github.com/carterbs/brad-os.git";

pub(super) fn run_git(root: &Path, args: &[&str]) -> Result<Output, String> {
    let output = Command::new("git")
        .current_dir(root)
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .output()
        .map_err(|_| "Git is required for factory promotion".to_owned())?;
    Ok(output)
}

pub(super) fn git_text(root: &Path, args: &[&str]) -> Result<String, String> {
    let output = run_git(root, args)?;
    if !output.status.success() {
        return Err("Git could not read the requested promotion revision".into());
    }
    String::from_utf8(output.stdout).map_err(|_| "Git returned invalid revision data".into())
}

pub(super) fn valid_sha(value: &str) -> bool {
    value.len() == 40
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn verify_remote(root: &Path) -> Result<(), String> {
    let remote = git_text(root, &["config", "--get", "remote.origin.url"])?;
    let remote = remote.trim().trim_end_matches(".git");
    let accepted = [
        REMOTE.trim_end_matches(".git"),
        "git@github.com:carterbs/brad-os",
        "ssh://git@github.com/carterbs/brad-os",
    ];
    if !accepted.contains(&remote) {
        return Err("promotion is restricted to the BradOS GitHub origin".into());
    }
    Ok(())
}

pub(super) fn current_ref(root: &Path, branch: &str) -> Result<String, String> {
    let revision = format!("refs/remotes/origin/{branch}^{{commit}}");
    let sha = git_text(root, &["rev-parse", "--verify", &revision])?;
    let sha = sha.trim().to_owned();
    if !valid_sha(&sha) {
        return Err("origin returned an invalid promotion ref".into());
    }
    Ok(sha)
}

pub(super) fn is_ancestor(root: &Path, ancestor: &str, descendant: &str) -> Result<bool, String> {
    let output = run_git(root, &["merge-base", "--is-ancestor", ancestor, descendant])?;
    match output.status.code() {
        Some(0) => Ok(true),
        Some(1) => Ok(false),
        _ => Err("Git could not verify promotion ancestry".into()),
    }
}

pub(super) fn paths(root: &Path, main: &str, integration: &str) -> Result<Vec<String>, String> {
    let output = run_git(root, &["diff", "--name-only", "-z", main, integration])?;
    if !output.status.success() {
        return Err("Git could not calculate promotion paths".into());
    }
    output
        .stdout
        .split(|byte| *byte == 0)
        .filter(|value| !value.is_empty())
        .map(|value| {
            let path = std::str::from_utf8(value)
                .map_err(|_| "promotion contains a non-UTF-8 path".to_owned())?;
            if path.starts_with('/') || path.split('/').any(|part| part == "..") {
                return Err("promotion contains an invalid repository path".into());
            }
            Ok(path.to_owned())
        })
        .collect()
}

fn commits(
    root: &Path,
    main: &str,
    sync_sha: &str,
    integration: &str,
) -> Result<Vec<String>, String> {
    let output = git_text(
        root,
        &[
            "rev-list",
            "--reverse",
            "--first-parent",
            &format!("{main}..{integration}"),
        ],
    )?;
    let commits = output
        .lines()
        .map(str::trim)
        .filter(|sha| !sha.is_empty())
        .filter(|sha| *sha != sync_sha)
        .map(str::to_owned)
        .collect::<Vec<_>>();
    if commits.iter().any(|sha| !valid_sha(sha)) {
        return Err("Git returned an invalid integration-only commit".into());
    }
    Ok(commits)
}

/// Git also exits 1 for bad refs, without a tree. A worker may repair, never
/// publish the protected ref or carry QA across a candidate change.
pub(super) fn merge_tree(root: &Path, main: &str, frozen: &str) -> Result<String, String> {
    let output = run_git(root, &["merge-tree", "--write-tree", frozen, main])?;
    let tree = std::str::from_utf8(
        output
            .stdout
            .split(|b| *b == b'\n')
            .next()
            .unwrap_or_default(),
    )
    .unwrap_or_default();
    match output.status.code() {
        Some(0) if valid_sha(tree) => Ok(tree.into()),
        Some(1) if valid_sha(tree) => {
            let route = crate::factory::service::recovery_route("promotion_conflict");
            Err(format!("Promotion conflict. Assign {route} to resolve frozen {frozen} with main {main} in a private checkout. Escalate incompatible intent or missing prerequisites to the foreman. Hold TestFlight until the repaired candidate passes fresh QA and protected checks."))
        }
        _ => Err(
            "Git could not compare the promotion revisions. Reconcile refs before retrying.".into(),
        ),
    }
}

pub fn fetch(root: &Path) -> Result<(), String> {
    verify_remote(root)?;
    let output = run_git(
        root,
        &[
            "fetch",
            "--no-tags",
            "origin",
            "refs/heads/main:refs/remotes/origin/main",
            "refs/heads/integration:refs/remotes/origin/integration",
        ],
    )?;
    if !output.status.success() {
        return Err("could not fetch current main and integration refs".into());
    }
    Ok(())
}

pub fn inspect(root: &Path, sync_sha: &str, sync_pr: u64) -> Result<Preview, String> {
    if sync_pr == 0 || !valid_sha(sync_sha) {
        return Err("a verified sync PR and full merge SHA are required".into());
    }
    let main_sha = current_ref(root, "main")?;
    let integration_sha = current_ref(root, "integration")?;
    if main_sha == integration_sha {
        return Err("there are no integration-only changes to promote".into());
    }
    merge_tree(root, &main_sha, &integration_sha)?;
    if !is_ancestor(root, &main_sha, &integration_sha)? {
        return Err(
            "main is not contained in integration; complete a new main-to-integration sync".into(),
        );
    }
    if !is_ancestor(root, sync_sha, &integration_sha)? || !is_ancestor(root, &main_sha, sync_sha)? {
        return Err(
            "the recorded main-to-integration sync is not in the current integration history"
                .into(),
        );
    }
    let integration_first_parents =
        git_text(root, &["rev-list", "--first-parent", &integration_sha])?;
    if !integration_first_parents
        .lines()
        .any(|line| line == sync_sha)
    {
        return Err("the verified sync merge is not on integration's first-parent history".into());
    }
    let commits = commits(root, &main_sha, sync_sha, &integration_sha)?;
    if commits.is_empty() {
        return Err("there are no integration-only commits after the verified sync".into());
    }
    let changed_paths = paths(root, &main_sha, &integration_sha)?;
    if changed_paths.is_empty() {
        return Err("the integration candidate has no net file changes".into());
    }
    let affected_checks = affected_checks(&changed_paths);
    Ok(Preview {
        repository: "carterbs/brad-os".into(),
        sync_pr,
        sync_sha: sync_sha.into(),
        main_sha,
        integration_sha,
        commits,
        changed_paths,
        affected_checks,
    })
}

pub fn affected_checks(paths: &[String]) -> Vec<String> {
    let mut checks = std::collections::BTreeSet::new();
    checks.insert("Validate (typecheck + lint + test + architecture)".to_owned());
    if paths
        .iter()
        .any(|path| path.starts_with("ios/") || path.ends_with(".xcodeproj/project.pbxproj"))
    {
        checks.insert("Mac simulator QA".to_owned());
    }
    if paths.iter().any(|path| {
        path.starts_with("tools/dev-cli/")
            || path.starts_with("tools/arch-lint/")
            || path.starts_with("factory/")
            || path.starts_with("formal/factory/")
            || path.starts_with(".github/workflows/")
            || path == ".github/main-ruleset.json"
    }) {
        checks.insert("Factory safety (TLC and Rust)".to_owned());
        checks.insert("Cloud Run tooling contracts".to_owned());
    }
    if paths.iter().any(|path| {
        path.starts_with("packages/functions/")
            || path.starts_with("firebase/")
            || path == "Dockerfile"
            || path == "package.json"
            || path == "package-lock.json"
    }) {
        checks.insert("Credential-free Firestore integration".to_owned());
        checks.insert("Production Cloud Run container".to_owned());
    }
    checks.into_iter().collect()
}

pub fn contains_commit(root: &Path, branch: &str, sha: &str) -> Result<bool, String> {
    if !valid_sha(sha) {
        return Err("invalid merge SHA".into());
    }
    let tip = current_ref(root, branch)?;
    is_ancestor(root, sha, &tip)
}

pub fn commit_parents(root: &Path, sha: &str) -> Result<Vec<String>, String> {
    if !valid_sha(sha) {
        return Err("invalid merge SHA".into());
    }
    let output = git_text(root, &["show", "-s", "--format=%P", sha])?;
    let parents = output
        .split_whitespace()
        .map(str::to_owned)
        .collect::<Vec<_>>();
    if parents.iter().any(|parent| !valid_sha(parent)) {
        return Err("Git returned invalid merge parents".into());
    }
    Ok(parents)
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
        Err("could not create the isolated promotion QA worktree".into())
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
        sync: String,
        main: String,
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

    fn fixture(with_feature: bool) -> Fixture {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("repo");
        fs::create_dir_all(&root).unwrap();
        git(&root, &["init", "-q", "-b", "main"]);
        git(&root, &["config", "user.name", "Factory Fixture"]);
        git(&root, &["config", "user.email", "fixture@example.invalid"]);
        let bare = dir.path().join("remote.git");
        let output = Command::new("git")
            .args(["init", "--bare", "-q", bare.to_str().unwrap()])
            .output()
            .unwrap();
        assert!(output.status.success());
        git(&root, &["remote", "add", "origin", REMOTE]);
        git(
            &root,
            &[
                "config",
                &format!("url.file://{}.insteadOf", bare.display()),
                REMOTE,
            ],
        );
        git(
            &root,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "--allow-empty",
                "-m",
                "baseline",
            ],
        );
        git(&root, &["checkout", "-q", "-b", "integration"]);
        if with_feature {
            commit(
                &root,
                "feature-pre.txt",
                "pre-sync",
                "integration work before sync",
            );
        }
        git(&root, &["checkout", "-q", "main"]);
        let main = commit(&root, "main-note", "main", "main source revision");
        git(&root, &["checkout", "-q", "integration"]);
        git(
            &root,
            &[
                "merge",
                "--no-ff",
                "-q",
                "main",
                "-m",
                "sync main into integration",
            ],
        );
        let sync = git(&root, &["rev-parse", "HEAD"]);
        if with_feature {
            commit(&root, "feature.txt", "feature", "integration feature");
        }
        let integration = git(&root, &["rev-parse", "HEAD"]);
        git(&root, &["push", "-q", "origin", "main", "integration"]);
        Fixture {
            _dir: dir,
            root,
            sync,
            main,
            integration,
        }
    }

    #[test]
    fn preview_reports_exact_sync_relative_commits_paths_and_checks() {
        let fixture = fixture(true);
        fetch(&fixture.root).unwrap();
        let preview = inspect(&fixture.root, &fixture.sync, 19).unwrap();
        assert_eq!(preview.main_sha, fixture.main);
        assert_eq!(preview.integration_sha, fixture.integration);
        assert_eq!(preview.commits.len(), 2);
        assert_eq!(preview.changed_paths, ["feature-pre.txt", "feature.txt"]);
        assert_eq!(
            preview.affected_checks,
            ["Validate (typecheck + lint + test + architecture)"]
        );
        assert_eq!(preview.sync_pr, 19);
        assert_eq!(preview.sync_sha, fixture.sync);
    }

    #[test]
    fn preview_rejects_empty_candidate_and_bad_sync() {
        let fixture = fixture(false);
        fetch(&fixture.root).unwrap();
        assert!(inspect(&fixture.root, &fixture.sync, 19)
            .unwrap_err()
            .contains("no integration-only commits"));
        assert!(inspect(&fixture.root, "bad", 19).is_err());
        assert!(inspect(&fixture.root, &fixture.sync, 0).is_err());
    }

    #[test]
    fn preview_rejects_remote_drift_and_conflicting_or_diverged_sources() {
        let fixture = fixture(true);
        fetch(&fixture.root).unwrap();
        assert!(!contains_commit(&fixture.root, "main", &fixture.integration).unwrap());
        git(&fixture.root, &["checkout", "-q", "main"]);
        commit(&fixture.root, "feature.txt", "conflicting", "main conflict");
        let changed_main = git(&fixture.root, &["rev-parse", "HEAD"]);
        git(&fixture.root, &["push", "-q", "origin", "main"]);
        let _ = changed_main;
        fetch(&fixture.root).unwrap();
        let error = inspect(&fixture.root, &fixture.sync, 19).unwrap_err();
        assert!(error.contains("conflict"));
    }

    #[test]
    fn path_classification_covers_native_factory_and_backend_work() {
        let checks = affected_checks(&[
            "ios/BradOS/project.yml".into(),
            "tools/dev-cli/src/factory/mod.rs".into(),
            "packages/functions/src/index.ts".into(),
        ]);
        assert!(checks.contains(&"Mac simulator QA".to_owned()));
        assert!(checks.contains(&"Factory safety (TLC and Rust)".to_owned()));
        assert!(checks.contains(&"Cloud Run tooling contracts".to_owned()));
        assert!(checks.contains(&"Credential-free Firestore integration".to_owned()));
        assert!(checks.contains(&"Production Cloud Run container".to_owned()));
        assert!(checks.contains(&"Validate (typecheck + lint + test + architecture)".to_owned()));
    }

    #[test]
    fn commit_parent_reader_rejects_invalid_shas_and_returns_full_parent_list() {
        let fixture = fixture(true);
        fetch(&fixture.root).unwrap();
        let parents = commit_parents(&fixture.root, &fixture.sync).unwrap();
        assert_eq!(parents.len(), 2);
        assert!(commit_parents(&fixture.root, "bad").is_err());
    }

    #[test]
    fn candidate_qa_checkout_is_linked_to_the_verified_repository() {
        let fixture = fixture(true);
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
        let fixture = fixture(true);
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
