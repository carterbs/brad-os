//! Recover only a stopped generation that cannot have a live writer.
//! The two reasons below originate in the trusted observer. Worker-provided
//! text never selects a branch or authorizes a retry.
use super::*;

pub(super) const UNSENT: &str = "Launch stopped before turn/start";

pub(in crate::factory) fn eligible(s: &Snapshot, id: u64, key: &str, n: u64) -> bool {
    let Some(issue) = s.issues.get(&id) else {
        return false;
    };
    let Some(task) = issue.tasks.get(key) else {
        return false;
    };
    let Some(run) = s.runs.get(&n) else {
        return false;
    };
    let Status::Blocked(reason) = &task.status else {
        return false;
    };
    if issue.phase != Phase::Active
        || s.paused.contains(&id)
        || decisions::pending(issue)
        || !s.recovering.is_empty()
        || task.spec.contract.is_none()
        || task.retries >= 2
        || task.last != Some(n)
        || !matches!(task.spec.kind, Kind::Check | Kind::Review | Kind::Code)
        || run.revision != issue.revision
        || run.issue != id
        || run.key != key
        || run.stopped.is_none()
        || !matches!(&run.phase,RunPhase::Stopped(value) if value=="blocked")
        || !github::valid_sha(&issue.head)
        || s.assigned_sources.get(&n) != Some(&issue.head)
        || s.proofs.contains_key(&n)
        || s.runs.iter().any(|(attempt, other)| {
            other.issue == id
                && (other.stopped.is_none()
                    || other.quarantine.is_some()
                    || s.attention.contains(attempt))
        })
        || s.reconciliations
            .values()
            .any(|claim| claim.request.issue == id && claim.observed_base.is_none())
        || s.pending.values().any(|effect| match effect {
            Effect::Check { run, .. }
            | Effect::Publish { run, .. }
            | Effect::Observe { run }
            | Effect::Cancel { run } => s.runs.get(run).is_none_or(|r| r.issue == id),
            Effect::Launch { issue, .. }
            | Effect::Merge { issue, .. }
            | Effect::Pr { issue, .. }
            | Effect::Gate { issue, .. } => *issue == id,
            Effect::Release(_) => false,
        })
    {
        return false;
    }
    match reason.as_str() {
        UNSENT => run.session.is_none() && run.started.is_none(),
        observe::LOST_ANSWER => s.confirm_blocked(id, key, n).is_ok(),
        _ => false,
    }
}

// A missing item or a failed GitHub call is not proof of absence. Use the
// exact issue namespace to distinguish an unpublished first attempt from
// an established issue branch. Never fall back from one mode to the other.
fn unpublished(
    id: u64,
    i: &Issue,
    n: u64,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<()> {
    let repo = github::BRADOS;
    let refs = fetch(&format!(
        "repos/{repo}/git/matching-refs/heads/factory/issue-{id}"
    ))?;
    match refs.as_array()?.as_slice() {
        [] if i.pr.is_none() => {
            let pulls = fetch(&format!(
                "repos/{repo}/pulls?state=all&head=carterbs%3Afactory%2Fissue-{id}&per_page=2"
            ))?;
            if !pulls.as_array()?.is_empty() {
                return None;
            }
            // Includes the issue ref, every task ref, and integration ancestry.
            github::private_base(id, &i.head, fetch).map(|_| ())
        }
        [row]
            if row["ref"] == format!("refs/heads/factory/issue-{id}")
                && row["object"]["type"] == "commit"
                && row["object"]["sha"] == i.head =>
        // Require explicit absence of the stopped run's task ref, unchanged
        // issue tip and, on a repair, the original open PR on that tip.
        {
            github::recovery_refs(id, i, n, false, fetch).then_some(())
        }
        _ => None,
    }
}

/// Trust the provider for fresh external observations. Recheck the local
/// generation under the same CAS that creates the next ordinary assignment.
pub(in crate::factory) fn resume(
    s: &mut Snapshot,
    issue: u64,
    key: String,
    run: u64,
) -> Result<(), String> {
    require(
        eligible(s, issue, &key, run),
        "stale or unsafe stopped assignment",
    )?;
    let task = s.get(issue)?.tasks.get_mut(&key).ok_or("missing task")?;
    task.retries += 1;
    task.status = Status::Waiting;
    s.feedback.insert(run, "The previous generation stopped without a usable result. Resume the approved task from its checkpoint. Recheck ownership and current refs before writing. Return fresh evidence for the assigned source.".into());
    s.events.push(format!(
        "issue {issue} resumed stopped task {key} after run {run}"
    ));
    Ok(())
}

pub(super) fn recover(
    s: &Snapshot,
    p: &Policy,
    at: u64,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<Envelope> {
    let mut choices = Vec::new();
    for (&id, i) in &s.issues {
        for (key, task) in &i.tasks {
            if let Some(n) = task.last {
                if eligible(s, id, key, n) && s.fits_recovery(p, id, &task.spec) {
                    choices.push((i.priority, n, id, key));
                }
            }
        }
    }
    choices.sort_unstable();
    for (_, run, issue, key) in choices {
        let i = &s.issues[&issue];
        if i.tasks[key].spec.kind == Kind::Code && unpublished(issue, i, run, &mut fetch).is_none()
        {
            continue;
        }
        return Some(Envelope {
            source: "worker-recovery".into(),
            id: format!("stopped-{run}-{}", s.version),
            expected: Some(s.version),
            at,
            schema: 1,
            actor: Actor::Provider,
            command: Command::ResumeStopped {
                issue,
                key: key.clone(),
                run,
            },
        });
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::*;

    fn step(s: &Snapshot, cmd: Command) -> Snapshot {
        decide(
            s,
            &Envelope {
                actor: Actor::Provider,
                command: cmd,
                source: "provider".into(),
                expected: Some(s.version),
                ..agree(1)
            },
            &policy(),
        )
        .unwrap()
        .state
    }

    fn stopped(kind: Kind, bound: bool) -> Snapshot {
        let mut request = agree(1);
        if let Command::Agree { head, .. } = &mut request.command {
            *head = "a".repeat(40);
        }
        let mut s = decide(&Snapshot::default(), &request, &policy())
            .unwrap()
            .state;
        let mut graph = plan();
        let code = kind == Kind::Code;
        let spec = &mut graph.tasks[0];
        spec.kind = kind;
        spec.contract = Some(TaskContract {
            inputs: BTreeSet::new(),
            output: if code {
                OutputKind::Change
            } else {
                OutputKind::Evidence
            },
            delivery: if code {
                Destination::Integration
            } else {
                Destination::Verified
            },
        });
        if code {
            graph.tasks.push(Spec {
                key: "deliver".into(),
                kind: Kind::Integration,
                paths: BTreeSet::new(),
                criteria: BTreeSet::new(),
                contract: Some(TaskContract {
                    inputs: BTreeSet::new(),
                    output: OutputKind::Integration,
                    delivery: Destination::Integration,
                }),
                deps: BTreeSet::from(["a".into()]),
                ..crate::factory::fixtures::spec()
            });
        } else {
            spec.paths.clear();
        }
        s = step(
            &s,
            Command::Observe {
                run: 1,
                report: Report::Plan(graph),
            },
        );
        let signal = if bound {
            let binding = Binding::new(2, "thread".into(), "turn".into()).unwrap();
            s = step(
                &s,
                Command::Observe {
                    run: 2,
                    report: binding.started(Model::Luna),
                },
            );
            observe::LOST_ANSWER
        } else {
            UNSENT
        };
        step(
            &s,
            Command::Observe {
                run: 2,
                report: Report::Blocked(signal.into()),
            },
        )
    }

    fn reply(path: &str, repair: bool, fault: &str) -> Option<Value> {
        let path = path.strip_prefix("repos/carterbs/brad-os/")?;
        let head = "a".repeat(40);
        let issue =
            json!({"ref":"refs/heads/factory/issue-1","object":{"type":"commit","sha":head}});
        let pr = json!({"number":8,"merged":false,"state":"open","head":{"ref":"factory/issue-1","repo":{"full_name":github::BRADOS},"sha":head},"base":{"ref":"integration","repo":{"full_name":github::BRADOS}}});
        Some(match path {
            "git/matching-refs/heads/factory/task-1-"
            | "git/matching-refs/heads/factory/task-1-2" => match fault {
                "published" => {
                    json!([{"ref":"refs/heads/factory/task-1-2","object":{"sha":"b".repeat(40),"type":"commit"}}])
                }
                "unknown" => return None,
                "invalid" => json!({}),
                _ => json!([]),
            },
            "git/matching-refs/heads/factory/issue-1" if repair => json!([issue]),
            "git/matching-refs/heads/factory/issue-1" if fault == "unknown-issue" => return None,
            "git/matching-refs/heads/factory/issue-1" => json!([]),
            "git/ref/heads/factory/issue-1" if repair && fault != "moved" => issue,
            "git/ref/heads/integration" if fault != "lost-base" => {
                json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":head}})
            }
            "pulls/8" if repair && fault != "changed-pr" => pr,
            q if q.starts_with("pulls?state=all&head=carterbs%3Afactory%2Fissue-1&") => {
                if repair || fault == "pr" {
                    json!([pr])
                } else {
                    json!([])
                }
            }
            _ => return None,
        })
    }

    #[test]
    fn only_absent_unpublished_or_unchanged_repair_can_continue() {
        for repair in [true, false] {
            let mut s = stopped(Kind::Code, true);
            if repair {
                s.get(1).unwrap().pr = Some("8".into());
            }
            let result = |fault| recover(&s, &policy(), 9, |path| reply(path, repair, fault));
            for bad in ["published", "unknown", "invalid"] {
                assert!(result(bad).is_none(), "{bad}");
            }
            let faults: &[&str] = if repair {
                &["moved", "changed-pr"]
            } else {
                &["lost-base", "unknown-issue", "pr"]
            };
            for bad in faults {
                assert!(result(bad).is_none(), "{bad}");
            }
            let e = result("").unwrap();
            assert_eq!(e.actor, Actor::Provider);
            assert_eq!(e.expected, Some(s.version));
            let next = decide(&s, &e, &policy()).unwrap().state;
            let run = &next.runs[&3];
            assert_eq!(run.parent, Some(2));
            assert_eq!(next.issues[&1].tasks["a"].retries, 1);
            assert_eq!(next.issues[&1].pr, s.issues[&1].pr);
            assert!(next.feedback.contains_key(&2));
            assert!(decide(&next, &e, &policy()).is_err());
            assert!(resume(&mut next.clone(), 1, "a".into(), 2).is_err());
        }
    }

    #[test]
    fn stopped_writer_resumes_with_its_prior_job_without_inheriting_its_authority() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let s = stopped(Kind::Code, true);
        let mut original = json!({});
        checkpoint::attach(root, root, &s, 2, &mut original, |n| {
            s.assigned_sources.get(&n).cloned()
        })
        .unwrap();
        let e = recover(&s, &policy(), 10, |p| reply(p, false, "")).unwrap();
        let next = decide(&s, &e, &policy()).unwrap().state;
        let mut current = json!({});
        checkpoint::attach(root, root, &next, 3, &mut current, |n| {
            next.assigned_sources.get(&n).cloned()
        })
        .unwrap();
        let prior = &current["checkpoint"]["prior"][0];
        assert_eq!(prior["run"], 2);
        assert_eq!(prior["assigned_head"], s.assigned_sources[&2]);
        assert_eq!(prior["job"], original["checkpoint"]["job"]);
        assert_ne!(prior["job"], current["checkpoint"]["job"]);
        assert!(!next.proofs.contains_key(&3));
    }

    #[test]
    fn sealed_launch_resumes_without_guessing_a_stop_for_an_armed_attempt() {
        let s = stopped(Kind::Check, false);
        let e = recover(&s, &policy(), 10, |_| panic!("no writer to reconcile")).unwrap();
        assert!(decide(&s, &e, &policy()).is_ok());
        let mut armed = s;
        armed.runs.get_mut(&2).unwrap().started = Some(2);
        assert!(recover(&armed, &policy(), 10, |_| None).is_none());
        let s = stopped(Kind::Code, false);
        assert!(recover(&s, &policy(), 10, |p| reply(p, false, "")).is_some());
    }

    #[test]
    fn pause_stale_identity_other_blockers_and_exhaustion_stay_fenced() {
        let base = stopped(Kind::Code, true);
        for damage in [
            |s: &mut Snapshot| {
                s.paused.insert(1);
            },
            |s: &mut Snapshot| {
                s.attention.insert(2);
            },
            |s: &mut Snapshot| {
                s.recovering.insert(2);
            },
            |s: &mut Snapshot| {
                s.get(1).unwrap().revision += 1;
            },
            |s: &mut Snapshot| {
                s.get(1).unwrap().tasks.get_mut("a").unwrap().retries = 2;
            },
            |s: &mut Snapshot| {
                s.get(1).unwrap().tasks.get_mut("a").unwrap().spec.contract = None;
            },
            |s: &mut Snapshot| {
                s.get(1).unwrap().tasks.get_mut("a").unwrap().status =
                    Status::Blocked("Provider safety flag".into());
            },
            |s: &mut Snapshot| {
                s.get(1).unwrap().tasks.get_mut("deliver").unwrap().status =
                    Status::Blocked(decisions::CHOICE.into());
            },
            |s: &mut Snapshot| {
                s.runs.get_mut(&2).unwrap().session = None;
            },
            |s: &mut Snapshot| {
                s.runs.get_mut(&2).unwrap().stopped = None;
            },
            |s: &mut Snapshot| {
                s.runs.get_mut(&2).unwrap().quarantine = Some("safety".into());
            },
            |s: &mut Snapshot| {
                s.assigned_sources.remove(&2);
            },
            |s: &mut Snapshot| {
                s.pending.insert(
                    "check".into(),
                    Effect::Check {
                        run: 2,
                        parent: "a".repeat(40),
                    },
                );
            },
        ] {
            let mut s = base.clone();
            damage(&mut s);
            assert!(recover(&s, &policy(), 10, |_| panic!("not eligible")).is_none());
            assert!(resume(&mut s, 1, "a".into(), 2).is_err());
        }
        for (id, key, run) in [(0, "a", 2), (1, "missing", 2), (1, "a", 42)] {
            assert!(resume(&mut base.clone(), id, key.into(), run).is_err());
        }
        let mut full = base;
        full.capacity = Some((0, BTreeMap::new()));
        assert!(recover(&full, &policy(), 10, |_| panic!("no capacity")).is_none());
    }
}
