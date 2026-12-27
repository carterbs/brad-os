use super::{valid_sha, Mutation, BRADOS};
use crate::{factory::async_qa::promote::git, runner};
use serde_json::Value;
use std::{
    fs,
    io::{Read, Write},
    os::unix::fs::MetadataExt,
    path::Path,
    process::{Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

const PATH: &str = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin";
const MAX: u64 = 4 * 1024 * 1024;
const REQUEST: Duration = Duration::from_secs(20);
const PUSH: Duration = Duration::from_secs(45);

fn operator_directory(path: &Path) -> bool {
    path.canonicalize().is_ok_and(|actual| actual == path)
        && fs::symlink_metadata(path).is_ok_and(|m| {
            m.is_dir() && m.mode() & 0o077 == 0 && m.uid() == rustix::process::geteuid().as_raw()
        })
}

pub(super) fn validate(
    repo: &Path,
    credentials: &Path,
    app_id: u64,
    slug: &str,
    deadline: Instant,
) -> Result<(), String> {
    if Instant::now() >= deadline
        || app_id == 0
        || app_id == 15368
        || slug.is_empty()
        || slug.len() > 64
        || !slug
            .bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
        || !operator_directory(repo)
        || !operator_directory(credentials)
    {
        return Err("invalid or expired private candidate GitHub configuration".into());
    }
    let mut command = git::command(repo);
    command.args([
        "rev-parse",
        "--is-bare-repository",
        "--path-format=absolute",
        "--git-common-dir",
    ]);
    let observed = String::from_utf8(run(command, &[], deadline)?)
        .map_err(|_| "invalid candidate Git health response")?;
    let mut lines = observed.lines();
    if lines.next() != Some("true")
        || lines.next().is_none_or(|line| Path::new(line) != repo)
        || lines.next().is_some()
    {
        return Err("candidate GitHub writer requires an isolated bare repository".into());
    }
    secure_config(repo, deadline)
}

fn secure_config(repo: &Path, deadline: Instant) -> Result<(), String> {
    let mut command = git::command(repo);
    command.args([
        "config",
        "--local",
        "--no-includes",
        "--name-only",
        "--list",
    ]);
    let names = String::from_utf8(run(command, &[], deadline)?)
        .map_err(|_| "invalid private repository configuration")?;
    if names.lines().any(|name| {
        let name = name.to_ascii_lowercase();
        [
            "url.",
            "include.",
            "includeif.",
            "http.",
            "https.",
            "credential.",
            "protocol.",
        ]
        .iter()
        .any(|prefix| name.starts_with(prefix))
            || name == "core.hookspath"
    }) {
        return Err(
            "private candidate repository cannot redirect GitHub transport or credentials".into(),
        );
    }
    Ok(())
}

fn github_command(credentials: &Path) -> Command {
    let mut command = Command::new("gh");
    command
        .env_clear()
        .env("PATH", PATH)
        .env("GH_CONFIG_DIR", credentials)
        .env("GH_PROMPT_DISABLED", "1");
    command
}

pub(super) fn get(
    credentials: &Path,
    path: &str,
    invoke: impl FnOnce(Command, &[u8], Instant) -> Result<Vec<u8>, String>,
) -> Option<Value> {
    let mut command = github_command(credentials);
    command.args(["api", "--hostname", "github.com"]);
    let review = path
        .strip_prefix("review:")
        .and_then(|value| value.parse::<u64>().ok());
    if let Some(number) = review {
        let query = format!("query {{ repository(owner:\"carterbs\",name:\"brad-os\") {{ pullRequest(number:{number}) {{ number reviewDecision headRefOid baseRefOid isDraft latestOpinionatedReviews(first:100,writersOnly:true) {{ totalCount nodes {{ state commit {{ oid }} authorCanPushToRepository }} }} }} }} }}");
        command.args(["graphql", "-f", &format!("query={query}")]);
    } else {
        command.args(["--method", "GET", path]);
    }
    let response = invoke(command, &[], Instant::now() + REQUEST).ok()?;
    let value: Value = serde_json::from_slice(&response).ok()?;
    if review.is_some() {
        if value.get("errors").is_some() {
            return None;
        }
        value.pointer("/data/repository/pullRequest").cloned()
    } else {
        Some(value)
    }
}

pub(super) fn send(
    repo: &Path,
    credentials: &Path,
    request: Mutation,
    invoke: impl FnOnce(Command, &[u8], Instant) -> Result<Vec<u8>, String>,
) -> Result<(), String> {
    match request {
        Mutation::Publish { head, branch } => {
            super::super::branch_path(&branch)?;
            if !branch.starts_with("factory/release-") || !valid_sha(&head) {
                return Err("invalid protected candidate publication".into());
            }
            secure_config(repo, Instant::now() + REQUEST)?;
            let reference = format!("refs/heads/{branch}");
            let mut command = git::command(repo);
            command
                .env("PATH", PATH)
                .env("GH_CONFIG_DIR", credentials)
                .env("GH_PROMPT_DISABLED", "1")
                .env("GIT_TERMINAL_PROMPT", "0")
                .args([
                    "-c",
                    "credential.helper=",
                    "-c",
                    "credential.helper=!gh auth git-credential",
                    "push",
                    "--porcelain",
                    "--no-follow-tags",
                    &format!("--force-with-lease={reference}:"),
                    &format!("https://github.com/{BRADOS}.git"),
                    &format!("{head}:{reference}"),
                ]);
            invoke(command, &[], Instant::now() + PUSH).map(|_| ())
        }
        Mutation::Api { method, path, body } => {
            let mut command = github_command(credentials);
            command.args([
                "api",
                "--hostname",
                "github.com",
                "--method",
                method,
                &path,
                "--input",
                "-",
            ]);
            let bytes =
                serde_json::to_vec(&body).map_err(|_| "cannot serialize candidate request")?;
            invoke(command, &bytes, Instant::now() + REQUEST).map(|_| ())
        }
    }
}

pub(super) fn run(
    mut command: Command,
    input: &[u8],
    deadline: Instant,
) -> Result<Vec<u8>, String> {
    if Instant::now() >= deadline {
        return Err("candidate Git transport deadline expired".into());
    }
    command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let (mut child, group) = runner::spawn_in_process_group(&mut command)
        .map_err(|_| "candidate Git transport unavailable")?;
    let result = child
        .stdin
        .take()
        .ok_or_else(|| std::io::Error::other("missing transport input"))
        .and_then(|mut stdin| stdin.write_all(input));
    let (Some(stdout), Ok(())) = (child.stdout.take(), result) else {
        runner::terminate_process_group(&mut child, group, Duration::from_millis(50));
        return Err("candidate Git transport input unavailable".into());
    };
    let (sender, receiver) = mpsc::sync_channel(1);
    thread::spawn(move || {
        let mut data = Vec::new();
        let read = stdout.take(MAX + 1).read_to_end(&mut data);
        let _ = sender.send(read.map(|_| data));
    });
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => break,
            Ok(Some(_)) => return Err("protected candidate GitHub request rejected".into()),
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(25)),
            _ => {
                runner::terminate_process_group(&mut child, group, Duration::from_millis(50));
                return Err("candidate GitHub request outcome uncertain".into());
            }
        }
    }
    let output = receiver
        .recv_timeout(deadline.saturating_duration_since(Instant::now()))
        .map_err(|_| "candidate Git transport output timed out")?
        .map_err(|_| "candidate Git transport output unavailable")?;
    if output.len() as u64 > MAX {
        return Err("candidate Git transport output exceeded its bound".into());
    }
    Ok(output)
}

#[cfg(test)]
mod tests;
