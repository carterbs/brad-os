//! Trusted adapter boundary. A single executor owns each project. On startup
//! and wake call recover before driving effects. Pace observations externally,
//! since an unavailable provider may return Unknown indefinitely.
use super::{store::Store, *};

pub struct Capabilities {
    pub runner: String,
    pub version: String,
    pub models: BTreeSet<Model>,
    pub efforts: BTreeSet<String>,
    pub isolated: bool,
    pub pin_revision: bool,
    pub resume: bool,
    pub cancel: bool,
    pub lookup: bool,
    pub replay: bool,
    pub usage: bool,
}

/// Minimum context made available to a trusted local adapter. Before forwarding
/// to cloud it must enforce its data allowlist, including on repair text.
pub struct Assignment<'a> {
    pub operation: &'a str,
    pub issue: u64,
    pub run: u64,
    pub spec: &'a Spec,
    pub runner: &'a str,
    pub head: &'a str,
    pub intent: &'a Intent,
    pub prerequisites: &'a BTreeMap<String, u64>,
    pub resume: Option<&'a str>,
    pub feedback: Option<&'a str>,
}

pub struct Target<'a> {
    pub runner: &'a str,
    pub operation: &'a str,
    pub session: Option<&'a str>,
}

/// Adapters check the actual isolated checkout, model and effort before
/// accepting output. Terminal reports require definitive termination. Timeouts,
/// partial listings and uncertain responses are always Report::Unknown.
/// Submit measurements separately as Command::Usage using stable sample IDs.
pub trait AgentRuntime {
    fn capabilities(&self, runner: &str) -> Option<Capabilities>;
    /// Start or resume with a fresh operation key, never a previous run's key.
    fn launch(&mut self, assignment: Assignment<'_>) -> Report;
    fn observe(&mut self, target: Target<'_>) -> Report;
    /// Only requests cancellation. Confirmation comes from observe.
    fn cancel(&mut self, request: &str, target: Target<'_>);
}

fn input(id: String, at: u64, command: Command) -> Envelope {
    Envelope {
        source: "runtime".into(),
        actor: Actor::Provider,
        schema: 1,
        id,
        at,
        expected: None,
        command,
    }
}

/// Install the attested deployment and reconcile outbox ownership atomically.
pub(super) fn recover_current(
    store: &mut Store,
    at: u64,
    agents: &agents::Agents,
) -> Result<Transition, String> {
    let version = store.snapshot()?.version;
    let execution = Execution::from_agents(agents);
    let id = format!("priority-recover/{version}/{at}/{}", hash(&execution));
    store.ingest_with_execution(&input(id, at, Command::Recover), Some(execution))
}

/// Schedule reconciliation of every outstanding claim in a single transaction.
pub fn recover(store: &mut Store, at: u64) -> Result<Transition, String> {
    let version = store.snapshot()?.version;
    store.apply(&input(
        format!("priority-recover/{version}/{at}"),
        at,
        Command::Recover,
    ))
}

/// Claim and execute at most one worker effect. No transaction is held during
/// discovery, launch or lookup. A crash between claim and receipt can only be
/// resolved through reconciliation by the original operation key.
pub fn drive_one(
    store: &mut Store,
    runtime: &mut impl AgentRuntime,
    at: u64,
) -> Result<Option<Transition>, String> {
    let Some((key, effect)) = store.claim_runtime()? else {
        return Ok(None);
    };
    let state = store.snapshot()?;
    let (run, report) = match effect {
        Effect::Launch {
            run,
            issue,
            spec,
            runner,
            head,
            resume,
        } => {
            let attempt = &state.runs[&run];
            let report =
                if !state.pending.contains_key(&key) || attempt.phase != RunPhase::Launching {
                    return Ok(None);
                } else if runtime.capabilities(&runner).is_some_and(|c| {
                    c.runner == runner
                        && !c.version.trim().is_empty()
                        && c.isolated
                        && c.pin_revision
                        && c.models.contains(&spec.model)
                        && c.efforts.contains(&spec.effort)
                        && (resume.is_none() || c.resume)
                }) {
                    runtime.launch(Assignment {
                        operation: &key,
                        issue,
                        run,
                        spec: &spec,
                        runner: &runner,
                        head: &head,
                        intent: &state.issues[&issue].intent,
                        prerequisites: &attempt.deps,
                        resume: resume.as_deref(),
                        feedback: attempt
                            .parent
                            .and_then(|r| state.feedback.get(&r))
                            .map(String::as_str),
                    })
                } else {
                    Report::Blocked("runtime capabilities unavailable or incompatible".into())
                };
            (run, report)
        }
        Effect::Observe { run } | Effect::Cancel { run } => {
            let attempt = &state.runs[&run];
            let report = if let Some(operation) = store.launch_key(run)? {
                let target = Target {
                    runner: &attempt.runner,
                    operation: &operation,
                    session: attempt.session.as_deref(),
                };
                match runtime
                    .capabilities(&attempt.runner)
                    .filter(|c| c.runner == attempt.runner)
                {
                    Some(c) if matches!(effect, Effect::Cancel { .. }) && c.cancel => {
                        runtime.cancel(&key, target);
                        Report::Unknown
                    }
                    Some(c) if c.lookup || target.session.is_some() => runtime.observe(target),
                    _ => Report::Unknown,
                }
            } else if attempt.phase == RunPhase::Draining {
                Report::Cancelled
            } else {
                return Err("cannot reconcile an unsent active launch".into());
            };
            (run, report)
        }
        _ => return Err("unexpected runtime effect".into()),
    };
    store
        .apply(&input(key, at, Command::Observe { run, report }))
        .map(Some)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::*;

    #[derive(Default)]
    struct Fake {
        launched: Vec<String>,
        cancelled: Vec<String>,
        isolated: bool,
        crash: bool,
        unavailable: bool,
    }

    impl AgentRuntime for Fake {
        fn capabilities(&self, runner: &str) -> Option<Capabilities> {
            Some(Capabilities {
                runner: runner.into(),
                version: "test".into(),
                models: policy().runners[runner].models.clone(),
                efforts: policy().runners[runner].efforts.clone(),
                isolated: self.isolated,
                pin_revision: true,
                resume: true,
                cancel: true,
                lookup: !self.unavailable,
                replay: false,
                usage: false,
            })
        }
        fn launch(&mut self, assignment: Assignment<'_>) -> Report {
            self.launched.push(assignment.operation.into());
            assert_eq!(assignment.head, "main");
            assert!(!self.crash, "lost launch response");
            Report::Started {
                session: "session".into(),
                model: assignment.spec.model,
            }
        }
        fn observe(&mut self, target: Target<'_>) -> Report {
            assert_eq!(self.launched[0], target.operation);
            if self.cancelled.is_empty() {
                Report::Plan(plan())
            } else {
                Report::Cancelled
            }
        }
        fn cancel(&mut self, _: &str, target: Target<'_>) {
            self.cancelled.push(target.operation.into());
        }
    }

    #[test]
    fn crash_after_remote_start_recovers_by_key() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("project.db");
        let mut runtime = Fake {
            isolated: true,
            crash: true,
            ..Fake::default()
        };
        let mut db = Store::open(&path, policy()).unwrap();
        db.apply(&agree(1)).unwrap();
        let failure = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            drive_one(&mut db, &mut runtime, 1)
        }));
        assert!(failure.is_err());
        drop(db);
        let mut db = Store::open(&path, policy()).unwrap();
        assert!(drive_one(&mut db, &mut runtime, 2).unwrap().is_none());
        assert_eq!(recover(&mut db, 3).unwrap().state.claims().len(), 1);
        let state = drive_one(&mut db, &mut runtime, 4).unwrap().unwrap().state;
        assert_eq!(runtime.launched.len(), 1);
        assert_eq!(state.issues[&1].phase, Phase::Active);
        assert_eq!(state.runs[&2].key, "a");
        db.verify_replay().unwrap();
    }

    #[test]
    fn cancel_waits_for_confirmation_and_unsent_cancel_stays_local() {
        for sent in [false, true] {
            let mut db = Store::open(std::path::Path::new(":memory:"), policy()).unwrap();
            let mut runtime = Fake {
                isolated: true,
                ..Fake::default()
            };
            db.apply(&agree(1)).unwrap();
            if sent {
                drive_one(&mut db, &mut runtime, 1).unwrap();
            }
            let version = db.snapshot().unwrap().version;
            db.apply(&Envelope {
                actor: Actor::Dot,
                expected: Some(version),
                ..input("stop".into(), 2, Command::Cancel(1))
            })
            .unwrap();
            let result = drive_one(&mut db, &mut runtime, 3).unwrap().unwrap();
            if sent {
                assert_eq!(result.state.claims().len(), 1);
                assert_eq!(runtime.cancelled, runtime.launched);
                drive_one(&mut db, &mut runtime, 4).unwrap();
            } else {
                assert!(runtime.launched.is_empty() && runtime.cancelled.is_empty());
            }
            assert!(db.snapshot().unwrap().claims().is_empty());
        }
    }

    #[test]
    fn unknown_launch_without_lookup_stays_occupied() {
        let mut db = Store::open(std::path::Path::new(":memory:"), policy()).unwrap();
        let mut runtime = Fake {
            isolated: true,
            unavailable: true,
            ..Fake::default()
        };
        db.apply(&agree(1)).unwrap();
        // Simulate process loss immediately after committing the send marker.
        db.claim_runtime().unwrap().unwrap();
        recover(&mut db, 1).unwrap();
        for at in 2..5 {
            let state = drive_one(&mut db, &mut runtime, at).unwrap().unwrap().state;
            assert_eq!(state.claims().len(), 1);
            assert_eq!(state.runs[&1].phase, RunPhase::Unknown);
            assert!(state.recovering.is_empty());
        }
        assert!(runtime.launched.is_empty());
    }

    #[test]
    fn missing_isolation_blocks_before_launch() {
        let mut db = Store::open(std::path::Path::new(":memory:"), policy()).unwrap();
        let mut runtime = Fake::default();
        db.apply(&agree(1)).unwrap();
        let result = drive_one(&mut db, &mut runtime, 1).unwrap().unwrap();
        assert!(runtime.launched.is_empty());
        assert!(matches!(
            result.state.issues[&1].tasks["plan"].status,
            Status::Blocked(_)
        ));
    }
}
