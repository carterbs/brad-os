//! Explicitly enabled only for a freshly claimed merge operation. A process
//! exit, including status zero, never establishes remote inclusion. Subsequent
//! service passes must observe the PR and main without resending this request.
use crate::factory::{github, Effect, Policy, Snapshot};
use serde_json::Value;
use std::{
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

pub(super) fn request(
    repo: &str,
    base: &str,
    policy: &Policy,
    state: &Snapshot,
    effect: &Effect,
) -> Result<(), String> {
    let deadline = Instant::now() + Duration::from_secs(45);
    guarded(
        repo,
        base,
        policy,
        state,
        effect,
        |path| github::get(path, deadline),
        send,
    )
}

fn guarded(
    repo: &str,
    base: &str,
    policy: &Policy,
    state: &Snapshot,
    effect: &Effect,
    get: impl FnMut(&str) -> Option<Value>,
    write: impl FnOnce(&[&str]) -> Result<(), String>,
) -> Result<(), String> {
    let Effect::Merge { pr, head, .. } = effect else {
        return Err("not a merge operation".into());
    };
    github::revalidate(repo, base, policy, state, effect, get)?;
    write(&[
        "pr",
        "merge",
        pr,
        "--repo",
        repo,
        "--merge",
        "--match-head-commit",
        head,
    ])
}

pub(super) fn prepare(issue: u64, head: &str, known: Option<&str>) -> Result<(), String> {
    use super::identity;
    let deadline = Instant::now() + Duration::from_secs(30);
    if !github::pr_needed(issue, head, known, |p| github::get(p, deadline))
        .ok_or("reconcile issue ref and PR history")?
    {
        return Ok(());
    }
    let root = std::path::Path::new(identity::ROOT);
    identity::check_profiles(root)?;
    identity::provision("integration")?;
    let mut cmd = Command::new("gh");
    cmd.env_remove("GH_TOKEN")
        .env_remove("GITHUB_TOKEN")
        .env("GH_CONFIG_DIR", root.join("integration"));
    execute(
        cmd,
        &[
            "api",
            "--method",
            "POST",
            "repos/carterbs/brad-os/pulls",
            "-f",
            "base=integration",
            "-f",
            &format!("head=factory/issue-{issue}"),
            "-f",
            &format!("title=BradOS issue {issue}"),
            "-f",
            &format!("body=Worker-tested candidate {head}. Protected checks and review required."),
        ],
    )
    .map_err(|_| "PR outcome uncertain. Reconcile by issue ref before retry.".to_owned())
}
fn send(args: &[&str]) -> Result<(), String> {
    execute(Command::new("gh"), args)
}
fn execute(mut cmd: Command, args: &[&str]) -> Result<(), String> {
    let mut child = cmd
        .args(args)
        .env("GH_HOST", "github.com")
        .env("GH_PROMPT_DISABLED", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "could not start guarded merge")?;
    let deadline = Instant::now() + Duration::from_secs(45);
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => return Ok(()),
            Ok(Some(_)) => break,
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(25)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break;
            }
        }
    }
    Err("merge outcome uncertain; reconcile without resending".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::{
        fixtures::policy,
        github::tests::{api, merging, sha},
        Phase, Status,
    };
    use serde_json::json;

    #[test]
    fn exact_guarded_command_is_sent_once_even_if_transport_fails() {
        for success in [true, false] {
            let state = merging();
            let effect = state.pending.values().next().unwrap();
            let mut calls = 0;
            let result = guarded("org/name", "main", &policy(), &state, effect, api, |args| {
                calls += 1;
                assert_eq!(
                    args,
                    [
                        "pr",
                        "merge",
                        "7",
                        "--repo",
                        "org/name",
                        "--merge",
                        "--match-head-commit",
                        &sha('b')
                    ]
                );
                if success {
                    Ok(())
                } else {
                    Err("ambiguous".into())
                }
            });
            assert_eq!(calls, 1);
            assert_eq!(result.is_ok(), success);
            assert_eq!(state.issues[&1].phase, Phase::Merging);
        }
    }

    #[test]
    fn no_write_if_snapshot_or_operation_changed() {
        let original = merging();
        let effect = original.pending.values().next().unwrap();
        for condition in 0..7 {
            let mut s = original.clone();
            let i = s.issues.get_mut(&1).unwrap();
            match condition {
                0 => s.pending.clear(),
                1 => i.phase = Phase::Cancelling,
                2 => i.pr = Some("8".into()),
                3 => i.tasks.get_mut("a").unwrap().status = Status::Waiting,
                4 => i.head = sha('c'),
                5 => {
                    s.paused.insert(1);
                }
                _ => {
                    s.recovering.insert(77);
                }
            }
            assert!(
                guarded("org/name", "main", &policy(), &s, effect, api, |_| panic!(
                    "unexpected write"
                ))
                .is_err()
            );
        }
    }

    #[test]
    fn unavailable_or_changed_remote_evidence_prevents_send() {
        let s = merging();
        let effect = s.pending.values().next().unwrap();
        for (path, value) in [
            ("/enforce_admins/enabled", json!(false)),
            ("/required_status_checks/strict", json!(false)),
            ("/head/sha", json!(sha('a'))),
            ("/base/sha", json!(sha('c'))),
            ("/head/repo/full_name", json!("fork/name")),
            ("/check_runs/0/conclusion", json!("failure")),
            ("/check_runs/0/head_sha", json!(sha('a'))),
            ("/mergeable_state", json!("blocked")),
            ("/state", json!("closed")),
        ] {
            let changed = |endpoint: &str| {
                let mut data = api(endpoint)?;
                if let Some(field) = data.pointer_mut(path) {
                    *field = value.clone();
                }
                Some(data)
            };
            assert!(guarded(
                "org/name",
                "main",
                &policy(),
                &s,
                effect,
                changed,
                |_| panic!("{path} authorized write")
            )
            .is_err());
        }
        assert!(guarded(
            "org/name",
            "main",
            &policy(),
            &s,
            effect,
            |_| None,
            |_| panic!("unexpected write")
        )
        .is_err());
        let mut changed = s.clone();
        let operation = changed.pending.values_mut().next().unwrap();
        if let Effect::Merge { base, .. } = operation {
            *base = sha('c');
        }
        let effect = changed.pending.values().next().unwrap();
        assert!(guarded(
            "org/name",
            "main",
            &policy(),
            &changed,
            effect,
            api,
            |_| panic!("base drift authorized write")
        )
        .is_err());
    }
}
