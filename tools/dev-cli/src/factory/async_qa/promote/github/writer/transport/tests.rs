use super::*;
use serde_json::json;
use std::os::unix::fs::PermissionsExt;

fn private(root: &tempfile::TempDir, name: &str) -> std::path::PathBuf {
    let path = root.path().canonicalize().unwrap().join(name);
    fs::create_dir(&path).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
    path
}

fn argv(command: &Command) -> Vec<String> {
    command
        .get_args()
        .map(|arg| arg.to_string_lossy().into_owned())
        .collect()
}

#[test]
fn production_command_arguments_preserve_fixed_repo_and_exact_source() {
    let root = tempfile::tempdir().unwrap();
    let repo = private(&root, "repo.git");
    let credentials = private(&root, "profile");
    let mut git = git::command(&repo);
    git.args(["init", "--bare", "--quiet"]);
    run(git, &[], Instant::now() + REQUEST).unwrap();
    super::super::GithubWriter::open(
        &repo,
        &credentials,
        6544,
        "proof-app",
        Instant::now() + REQUEST,
    )
    .unwrap();
    validate(
        &repo,
        &credentials,
        6544,
        "proof-app",
        Instant::now() + REQUEST,
    )
    .unwrap();
    assert!(validate(
        &repo,
        &credentials,
        15368,
        "proof-app",
        Instant::now() + REQUEST
    )
    .is_err());
    assert!(validate(
        &repo,
        &credentials,
        6544,
        "bad/app",
        Instant::now() + REQUEST
    )
    .is_err());
    let head = "c".repeat(40);
    let branch = format!("factory/release-{}", "d".repeat(64));
    send(
        &repo,
        &credentials,
        Mutation::Publish {
            head: head.clone(),
            branch: branch.clone(),
        },
        |cmd, input, _| {
            let args = argv(&cmd);
            assert!(args.contains(&format!("--force-with-lease=refs/heads/{branch}:")));
            assert!(args.contains(&format!("{head}:refs/heads/{branch}")));
            assert!(args.contains(&format!("https://github.com/{BRADOS}.git")));
            assert_eq!(cmd.get_current_dir(), Some(repo.as_path()));
            assert!(input.is_empty());
            Ok(Vec::new())
        },
    )
    .unwrap();
    let req = json!({"sha":head,"merge_method":"merge"});
    send(
        &repo,
        &credentials,
        Mutation::Api {
            method: "PUT",
            path: format!("repos/{BRADOS}/pulls/1/merge"),
            body: req.clone(),
        },
        |cmd, input, _| {
            let args = argv(&cmd);
            assert_eq!(
                args,
                [
                    "api",
                    "--hostname",
                    "github.com",
                    "--method",
                    "PUT",
                    &format!("repos/{BRADOS}/pulls/1/merge"),
                    "--input",
                    "-"
                ]
            );
            assert_eq!(serde_json::from_slice::<Value>(input).unwrap(), req);
            Ok(Vec::new())
        },
    )
    .unwrap();
    let mut git = git::command(&repo);
    git.args([
        "config",
        "url.https://other.invalid/.insteadOf",
        "https://github.com/",
    ]);
    run(git, &[], Instant::now() + REQUEST).unwrap();
    assert!(send(
        &repo,
        &credentials,
        Mutation::Publish { head, branch },
        |_, _, _| panic!("redirect must stop before network")
    )
    .is_err());
}

#[test]
fn read_transport_rejects_absent_or_partial_approval_evidence() {
    let profile = Path::new("/synthetic/profile");
    let review = get(profile, "review:42", |cmd, input, _| {
        let args = argv(&cmd);
        assert!(args.iter().any(|a| a.contains("pullRequest(number:42)")));
        assert!(input.is_empty());
        Ok(br#"{"data":{"repository":{"pullRequest":{"reviewDecision":"APPROVED"}}}}"#.to_vec())
    })
    .unwrap();
    assert_eq!(review["reviewDecision"], "APPROVED");
    assert!(get(profile, "review:42", |_, _, _| Ok(
        br#"{"errors":[{}]}"#.to_vec()
    ))
    .is_none());
    assert!(get(profile, "review:42", |_, _, _| Ok(
        br#"{"data":{"repository":null}}"#.to_vec()
    ))
    .is_none());
    let read = get(profile, "repos/example/repo", |cmd, _, _| {
        assert_eq!(
            argv(&cmd),
            [
                "api",
                "--hostname",
                "github.com",
                "--method",
                "GET",
                "repos/example/repo"
            ]
        );
        Ok(br#"{"ok":true}"#.to_vec())
    })
    .unwrap();
    assert_eq!(read["ok"], true);
    assert!(get(profile, "repos/example/repo", |_, _, _| Ok(
        b"invalid".to_vec()
    ))
    .is_none());
    assert!(run(Command::new("/usr/bin/false"), &[], Instant::now()).is_err());
}

#[test]
fn command_failures_timeouts_and_nonbare_checkouts_stop_without_network() {
    let root = tempfile::tempdir().unwrap();
    let repo = private(&root, "working");
    let profile = private(&root, "profile");
    let mut git = git::command(&repo);
    git.args(["init", "--quiet"]);
    run(git, &[], Instant::now() + REQUEST).unwrap();
    assert!(
        validate(&repo, &profile, 123, "proof-app", Instant::now() + REQUEST)
            .unwrap_err()
            .contains("isolated bare repository")
    );
    assert!(run(
        Command::new("/usr/bin/false"),
        &[],
        Instant::now() + REQUEST
    )
    .unwrap_err()
    .contains("rejected"));
    let mut sleep = Command::new("/bin/sleep");
    sleep.arg("1");
    assert!(run(sleep, &[], Instant::now() + Duration::from_millis(50))
        .unwrap_err()
        .contains("uncertain"));
    let escaped = Mutation::Publish {
        head: "4".repeat(40),
        branch: "main".into(),
    };
    assert!(send(&repo, &profile, escaped, |_, _, _| panic!(
        "main is never a push destination"
    ))
    .is_err());
}
