//! Explicitly enabled only for a freshly claimed merge operation. A process
//! exit, including status zero, never establishes remote inclusion. Subsequent
//! service passes must observe the PR and protected integration without resending this request.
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
    arm: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    let deadline = Instant::now() + Duration::from_secs(45);
    guarded(
        repo,
        base,
        policy,
        state,
        effect,
        |path| github::get(path, deadline),
        |args| {
            arm()?;
            send(args)
        },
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

/// A failed preflight has not written anything. After a send, only a read
/// of the specific PR can resolve ambiguity.
pub(super) enum Preparation {
    Ready,
    Refresh,
    Unobserved(&'static str),
    Uncertain,
    Refused(String),
}
impl Preparation {
    pub(super) fn report(self, legacy: bool) -> Option<Report> {
        Some(match self {
            Self::Refresh => return None,
            Self::Ready => Report::Submitted,
            Self::Unobserved(_) if !legacy => Report::Transient,
            Self::Uncertain if !legacy => Report::Unknown,
            Self::Uncertain => {
                Report::Blocked("PR outcome uncertain. Reconcile by issue ref before retry.".into())
            }
            Self::Unobserved(reason) => Report::Blocked(reason.into()),
            Self::Refused(reason) => Report::Blocked(reason),
        })
    }
}

pub(super) fn prepare(
    issue: u64,
    head: &str,
    known: Option<&str>,
    authorized: bool,
    mut fetch: impl FnMut(&str) -> Option<Value>,
    grant: impl FnOnce() -> Result<(), String>,
    send: impl FnOnce(Command, &[&str]) -> Result<(), String>,
) -> Preparation {
    if !authorized {
        return Preparation::Refused("integration authority or head changed".into());
    }
    match github::current_base(head, &mut fetch) {
        None => return Preparation::Unobserved("cannot establish integration ancestry"),
        Some(false) => return Preparation::Refresh,
        Some(true) => {}
    }
    match github::pr_needed(issue, head, known, fetch) {
        None => return Preparation::Unobserved("reconcile issue ref and PR history"),
        Some(false) => return Preparation::Ready,
        Some(true) => {}
    }
    if let Err(reason) = grant() {
        return Preparation::Refused(reason);
    }
    let root = std::path::Path::new(super::identity::ROOT);
    let mut cmd = Command::new("gh");
    cmd.env_remove("GH_TOKEN")
        .env_remove("GITHUB_TOKEN")
        .env("GH_CONFIG_DIR", root.join("integration"));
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
        Ok(()) => Preparation::Ready,
        Err(_) => Preparation::Uncertain,
    }
}
fn send(args: &[&str]) -> Result<(), String> {
    execute(Command::new("gh"), args)
}
pub(super) fn execute(mut cmd: Command, args: &[&str]) -> Result<(), String> {
    #[cfg(test)]
    if super::batch::enabled() {
        return super::batch::write(args);
    }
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

    fn fixture(root: &std::path::Path) -> super::super::Service {
        use super::super::{Agents, Service, Store};
        use crate::factory::{
            fixtures, Destination, Kind, OutputKind, Spec, TaskContract, TaskProof,
        };
        let path = root.join("delivery.db");
        drop(Store::open(&path, policy()).unwrap());
        let mut agents = Agents::load(
            &std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml"),
        )
        .unwrap();
        agents.endpoint = "ws://127.0.0.1:1".into();
        let mut service = Service::open(&path, policy(), agents, root, None, true).unwrap();
        if !service.db.snapshot().unwrap().issues.is_empty() {
            return service;
        }
        let mut e = fixtures::agree(1);
        e.at = super::super::now().unwrap();
        if let crate::factory::Command::Agree { head, .. } = &mut e.command {
            *head = sha('a');
        }
        service.db.apply(&e).unwrap();
        let mut plan = fixtures::plan();
        let contract = |output| {
            Some(TaskContract {
                inputs: Default::default(),
                output,
                delivery: Destination::Integration,
            })
        };
        plan.tasks[0].contract = contract(OutputKind::Change);
        plan.tasks.push(Spec {
            key: "deliver".into(),
            kind: Kind::Integration,
            deps: ["a".into()].into(),
            criteria: Default::default(),
            paths: Default::default(),
            contract: contract(OutputKind::Integration),
            ..fixtures::spec()
        });
        service.report(1, Report::Plan(plan)).unwrap();
        service
            .report(
                2,
                Report::Proven(TaskProof {
                    head: sha('a'),
                    tree: Some(sha('c')),
                    observations: [("inclusive".into(), "both endpoints".into())].into(),
                }),
            )
            .unwrap();
        accept(
            &mut service,
            crate::factory::Receipt::Verified {
                candidate: Some(sha('b')),
            },
        );
        accept(&mut service, crate::factory::Receipt::Published(sha('b')));
        service
    }

    fn accept(service: &mut super::super::Service, result: crate::factory::Receipt) {
        let pending = service.db.snapshot().unwrap().pending;
        assert_eq!(pending.len(), 1);
        let key = pending.into_keys().next().unwrap();
        service
            .submit(crate::factory::Command::Receipt { key, result })
            .unwrap();
    }

    #[test]
    fn host_pr_crash_can_retry_only_a_proven_unsent_operation() {
        use crate::factory::{codex::Binding, store::Store};
        for stage in ["preflight", "prepared", "sealed", "armed", "no-marker"] {
            let root = tempfile::tempdir().unwrap();
            let mut svc = fixture(root.path());
            let (key, effect) = if stage == "no-marker" {
                svc.db.service_claim()
            } else {
                svc.db.guarded_claim(|| true)
            }
            .unwrap()
            .unwrap();
            assert!(matches!(effect, Effect::Launch { run: 3, .. }));
            if matches!(stage, "prepared" | "armed") {
                let tag = svc
                    .db
                    .prepare_launch(&svc.db.snapshot().unwrap(), 3, &key, Store::HOST_PR)
                    .unwrap();
                if stage == "armed" {
                    svc.db.arm_launch(&key, &tag, Store::HOST_PR).unwrap();
                    let forged = Binding::new(3, Store::HOST_PR.into(), "bogus".into()).unwrap();
                    assert!(svc.db.bind(&key, &json!(forged).to_string()).is_err());
                }
            }
            assert_eq!(
                svc.db.launch_stage(&svc.db.snapshot().unwrap(), 3).unwrap(),
                match stage {
                    "armed" => "AwaitingMatchingPr",
                    "no-marker" => "Unverified",
                    _ => "BeforePrWrite",
                }
            );
            if stage == "sealed" {
                let e = svc
                    .db
                    .launch_evidence(&svc.db.snapshot().unwrap(), 3)
                    .unwrap()
                    .unwrap();
                assert!(svc.db.seal_unsent(&e).unwrap());
            }
            drop(svc);
            let mut svc = fixture(root.path());
            svc.observe().unwrap();
            let s = svc.db.snapshot().unwrap();
            let unsent = matches!(stage, "preflight" | "prepared" | "sealed");
            assert_eq!(
                matches!(s.issues[&1].tasks["deliver"].status, Status::Backoff(_)),
                unsent,
                "{stage}"
            );
            assert_eq!(s.claims().is_empty(), unsent);
            assert!(svc.db.binding(&key).unwrap().is_none());
            assert!(svc.db.prepare_launch(&s, 3, &key, "late").is_err());
            svc.db.verify_replay().unwrap();
        }
    }

    #[test]
    fn failed_preflight_reenters_the_gate_after_restart_without_resending_uncertain_writes() {
        use crate::factory::Receipt;
        for case in ["preflight", "armed", "sealed", "no-marker"] {
            let dir = tempfile::tempdir().unwrap();
            let mut svc = fixture(dir.path());
            svc.report(3, Report::Submitted).unwrap();
            accept(&mut svc, Receipt::Verified { candidate: None });
            accept(&mut svc, Receipt::PullRequest("7".into()));
            let gate = || Receipt::Evidence {
                base: sha('a'),
                checks: policy().checks,
                acceptance: crate::factory::fixtures::intent().criteria,
                protected: true,
                verified_tasks: [("a".into(), 2), ("deliver".into(), 3)].into(),
            };
            accept(&mut svc, gate());
            let (key, effect) = if case == "no-marker" {
                svc.db.service_claim()
            } else {
                svc.db.guarded_claim(|| true)
            }
            .unwrap()
            .unwrap();
            let mut sent = 0;
            let result = guarded(
                "org/name",
                "main",
                &policy(),
                &svc.db.snapshot().unwrap(),
                &effect,
                |path| (case == "armed").then(|| api(path)).flatten(),
                |_| {
                    svc.db.arm_merge(&key, &effect)?;
                    sent += 1;
                    Err("lost reply".into())
                },
            );
            assert!(result.is_err());
            assert_eq!(sent, usize::from(case == "armed"));
            if case == "sealed" {
                assert!(svc.db.seal_unsent_merge(&key, &effect).unwrap());
            }
            drop(svc);
            let mut svc = fixture(dir.path());
            let mut foreign = effect.clone();
            if let Effect::Merge { head, .. } = &mut foreign {
                *head = sha('d');
            }
            assert!(!svc.db.seal_unsent_merge(&key, &foreign).unwrap());
            let retry = matches!(case, "preflight" | "sealed");
            svc.poll_using(|_, _, _, _, _| {
                assert!(!retry);
                Ok(None)
            })
            .unwrap();
            let s = svc.db.snapshot().unwrap();
            assert_eq!(s.issues[&1].phase == Phase::Candidate, retry);
            if retry {
                assert!(matches!(
                    s.pending.values().next(),
                    Some(Effect::Gate { .. })
                ));
                accept(&mut svc, gate());
                let (next, write) = svc.db.guarded_claim(|| true).unwrap().unwrap();
                assert_ne!(next, key);
                svc.db.arm_merge(&next, &write).unwrap();
                assert!(svc.db.arm_merge(&next, &write).is_err());
                assert!(!svc.db.seal_unsent_merge(&next, &write).unwrap());
            } else {
                assert_eq!(s.pending.get(&key), Some(&effect));
            }
            assert!(svc.db.arm_merge(&key, &effect).is_err());
            svc.db.verify_replay().unwrap();
        }
    }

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
        let report = report.report(false);
        match case {
            "unavailable" | "unknown" => assert_eq!(report, Some(Report::Transient)),
            "uncertain" => assert_eq!(report, Some(Report::Unknown)),
            "new" | "reuse" => assert_eq!(report, Some(Report::Submitted)),
            "refresh" => assert_eq!(report, None),
            _ => assert!(matches!(report, Some(Report::Blocked(_)))),
        }
    }
}
