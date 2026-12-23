//! Explicitly enabled only for a freshly claimed merge operation. A process
//! exit, including status zero, never establishes remote inclusion. Subsequent
//! service passes must observe the PR and main without resending this request.
use crate::factory::{github, Effect, Policy, Report, Snapshot};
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

/// None requests the exceptional read-only base refresh. The caller has
/// already claimed the launch and verified the paired protection policy.
pub(super) fn prepare(
    issue: u64,
    head: &str,
    known: Option<&str>,
    authorized: bool,
    mut fetch: impl FnMut(&str) -> Option<Value>,
    grant: impl FnOnce() -> Result<(), String>,
    send: impl FnOnce(Command, &[&str]) -> Result<(), String>,
) -> Option<Report> {
    if !authorized {
        return Some(Report::Blocked(
            "integration authority or head changed".into(),
        ));
    }
    match github::current_base(head, &mut fetch) {
        None => {
            return Some(Report::Blocked(
                "cannot establish integration ancestry".into(),
            ))
        }
        Some(false) => return None,
        Some(true) => {}
    }
    match github::pr_needed(issue, head, known, fetch) {
        None => return Some(Report::Blocked("reconcile issue ref and PR history".into())),
        Some(false) => return Some(Report::Submitted),
        Some(true) => {}
    }
    if let Err(reason) = grant() {
        return Some(Report::Blocked(reason));
    }
    let root = std::path::Path::new(super::identity::ROOT);
    let mut cmd = Command::new("gh");
    cmd.env_remove("GH_TOKEN")
        .env_remove("GITHUB_TOKEN")
        .env("GH_CONFIG_DIR", root.join("integration"));
    Some(
        match send(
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
                &format!("body=Issue candidate {head}. Protected checks and review required."),
            ],
        ) {
            Ok(()) => Report::Submitted,
            Err(_) => {
                Report::Blocked("PR outcome uncertain. Reconcile by issue ref before retry.".into())
            }
        },
    )
}
fn send(args: &[&str]) -> Result<(), String> {
    execute(Command::new("gh"), args)
}
pub(super) fn execute(mut cmd: Command, args: &[&str]) -> Result<(), String> {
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

#[test]
fn claimed_delivery_writes_only_after_authoritative_absence() {
    use serde_json::json;
    let tip = "a".repeat(40);
    let head = "b".repeat(40);
    for case in [
        "unauthorized",
        "unavailable",
        "refresh",
        "unknown",
        "reuse",
        "denied",
        "uncertain",
        "new",
    ] {
        let mut writes = 0;
        let mut grants = 0;
        let report = prepare(
            42,
            &head,
            None,
            case != "unauthorized",
            |p| {
                assert_ne!(case, "unauthorized");
                if case == "unavailable" {
                    return None;
                }
                Some(match p.strip_prefix("repos/carterbs/brad-os/").unwrap() {
                    "branches/integration/protection" => {
                        json!({"required_status_checks":{"strict":true}})
                    }
                    "git/ref/heads/integration" => {
                        json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":tip}})
                    }
                    "git/ref/heads/factory/issue-42" => {
                        json!({"ref":"refs/heads/factory/issue-42","object":{"type":"commit","sha":head}})
                    }
                    path if path.starts_with("compare/") => {
                        json!({"status":if case=="refresh" {"diverged"}else{"ahead"},"merge_base_commit":{"sha":tip}})
                    }
                    path if path.starts_with("pulls?") => match case {
                        "unknown" => return None,
                        "reuse" => json!([{"number":7}]),
                        _ => json!([]),
                    },
                    "pulls/7" => {
                        json!({"number":7,"state":"open","merged":false,"head":{"sha":head,"ref":"factory/issue-42","repo":{"full_name":github::BRADOS}},"base":{"ref":"integration","repo":{"full_name":github::BRADOS}}})
                    }
                    _ => panic!("unexpected request"),
                })
            },
            || {
                grants += 1;
                if case == "denied" {
                    Err("denied".into())
                } else {
                    Ok(())
                }
            },
            |cmd, args| {
                writes += 1;
                assert_eq!(cmd.get_program(), "gh");
                assert!(cmd.get_envs().any(|(k, v)| k == "GH_TOKEN" && v.is_none()));
                assert_eq!(
                    args[..8],
                    [
                        "api",
                        "--method",
                        "POST",
                        "repos/carterbs/brad-os/pulls",
                        "-f",
                        "base=integration",
                        "-f",
                        "head=factory/issue-42"
                    ]
                );
                if case == "uncertain" {
                    Err("timeout".into())
                } else {
                    Ok(())
                }
            },
        );
        assert_eq!(
            grants,
            usize::from(matches!(case, "new" | "uncertain" | "denied"))
        );
        assert_eq!(writes, usize::from(matches!(case, "new" | "uncertain")));
        match case {
            "new" | "reuse" => assert_eq!(report, Some(Report::Submitted)),
            "refresh" => assert_eq!(report, None),
            _ => assert!(matches!(report, Some(Report::Blocked(_)))),
        }
    }
}
