// The pinned deployment shares one atomic Code profile. Track only its deadline.
// Restart loses the deadline, so the first verified active owner renews it.
use super::*;

#[derive(Default)]
pub(super) struct Renewal {
    expires: u64,
    retry: u64,
}

#[derive(Debug, PartialEq)]
pub(super) enum Failure {
    Refresh,
    Expired,
}

fn owner(s: &Snapshot, bound: impl Fn(u64) -> Option<Binding>) -> bool {
    s.runs.iter().any(|(&id, r)| {
        r.phase == RunPhase::Running
            && r.runner == "local"
            && r.stopped.is_none()
            && r.quarantine.is_none()
            && !s.paused.contains(&r.issue)
            && !s.recovering.contains(&id)
            && s.issues.get(&r.issue).is_some_and(|i| {
                i.intent.artifact.is_none()
                    && i.tasks.get(&r.key).is_some_and(|t| {
                        t.spec.kind == Kind::Code && t.status == Status::Assigned(id)
                    })
            })
            && !refill::refresh(s, r.parent)
            && !continuation::reviewing(s, r)
            && r.session
                .as_deref()
                .and_then(|v| Binding::restore(v).ok())
                .is_some_and(|b| b.run() == id && bound(id).as_ref() == Some(&b))
    })
}

impl Renewal {
    pub(super) fn record(&mut self, expires: u64) {
        self.expires = expires;
        self.retry = 0;
    }

    fn tick(
        &mut self,
        at: u64,
        active: impl FnOnce() -> bool,
        grant: impl FnOnce() -> Result<u64, String>,
    ) -> Result<(), Failure> {
        if at < self.retry || at < self.expires.saturating_sub(900) || !active() {
            return Ok(());
        }
        match grant() {
            Ok(expires) => {
                self.record(expires);
                Ok(())
            }
            Err(_) => {
                self.retry = at.saturating_add(60);
                Err(if at >= self.expires {
                    Failure::Expired
                } else {
                    Failure::Refresh
                })
            }
        }
    }
}

impl Service {
    pub(super) fn renew_code(
        &mut self,
        state: &Snapshot,
        at: u64,
        provision: impl FnOnce(&str) -> Result<u64, String>,
    ) {
        let mut renewal = std::mem::take(&mut self.renewal);
        let result = renewal.tick(
            at,
            || owner(state, |id| self.bound(id).ok().flatten()),
            || provision("code"),
        );
        self.renewal = renewal;
        if let Err(fault) = result {
            eprintln!("Code grant {fault:?}: check pinned provider and installation access. Retrying grant in 60s. Verify remote refs before any publication retry.");
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::*;

    #[test]
    fn only_bound_running_code_renews_shared_profile() {
        let mut s = decide(&Snapshot::default(), &agree(1), &policy())
            .unwrap()
            .state;
        let worker = Binding::new(2, "worker".into(), "turn".into()).unwrap();
        for (run, report) in [(1, Report::Plan(plan())), (2, worker.started(Model::Luna))] {
            s = decide(
                &s,
                &Envelope {
                    actor: Actor::Provider,
                    id: format!("step-{}", s.version),
                    command: Command::Observe { run, report },
                    ..agree(1)
                },
                &policy(),
            )
            .unwrap()
            .state;
        }

        let bound = |_| Some(worker.clone());
        assert!(owner(&s, bound));
        assert!(!owner(&s, |_| None));
        assert!(!owner(&s, |_| Binding::new(
            2,
            "worker".into(),
            "other".into()
        )
        .ok()));
        s.paused.insert(1);
        assert!(!owner(&s, bound));
        s.paused.clear();
        s.recovering.insert(2);
        assert!(!owner(&s, bound));
        s.recovering.clear();
        s.runs.get_mut(&2).unwrap().parent = Some(1);
        for feedback in [
            "Automatic QA base refresh\n",
            "Read-only recovery assessment v1",
        ] {
            s.feedback.insert(1, feedback.into());
            assert!(!owner(&s, bound));
        }
        s.feedback.insert(1, "resume retained candidate".into());
        assert!(owner(&s, bound));
        s.issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("a")
            .unwrap()
            .spec
            .kind = Kind::Check;
        assert!(!owner(&s, bound));
        s.issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("a")
            .unwrap()
            .spec
            .kind = Kind::Code;
        s.runs.get_mut(&2).unwrap().phase = RunPhase::Stopped("blocked".into());
        assert!(!owner(&s, bound));
    }

    #[test]
    fn retained_commit_needs_new_claim_and_grant_without_repeating_publication() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("factory.db");
        drop(Store::open(&path, policy()).unwrap());
        let manifest = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml");
        let mut host = Service::open(
            &path,
            policy(),
            fixture_agents(&manifest),
            tmp.path(),
            None,
            false,
        )
        .unwrap();
        host.db
            .apply(&Envelope {
                at: now().unwrap(),
                ..agree(1)
            })
            .unwrap();
        host.db.service_claim().unwrap().unwrap();
        host.report(1, Report::Plan(plan())).unwrap();
        for id in [2, 3] {
            let (key, _) = host.db.service_claim().unwrap().unwrap();
            let b = Binding::new(id, "thread".into(), format!("turn-{id}")).unwrap();
            host.db.bind(&key, &json!(b).to_string()).unwrap();
            host.report(id, b.started(Model::Luna)).unwrap();
            let active = host.db.snapshot().unwrap();
            assert_eq!(active.claims().len(), 1);
            let at = id * 5400;
            let mut calls = 0;
            host.renew_code(&active, at, |role| {
                assert_eq!(role, "code");
                calls += 1;
                if id == 2 {
                    Err("unavailable".into())
                } else {
                    Ok(at + 3600)
                }
            });
            assert_eq!(calls, 1);
            host.renew_code(&active, at + 1, |_| panic!());
            assert_eq!(host.db.snapshot().unwrap(), active);
            if id == 2 {
                host.report(
                    id,
                    Report::Blocked(format!("retained commit {}", "a".repeat(40))),
                )
                .unwrap();
                let stopped = host.db.snapshot().unwrap();
                host.renew_code(&stopped, at + 120, |_| panic!());
                host.db
                    .apply(&Envelope {
                        id: "resolve".into(),
                        expected: Some(stopped.version),
                        at: now().unwrap(),
                        command: Command::Resolve {
                            issue: 1,
                            key: Some("a".into()),
                            reason: "use retained candidate".into(),
                        },
                        ..agree(1)
                    })
                    .unwrap();
            }
        }
        host.db.verify_replay().unwrap();
    }

    #[test]
    fn renew_before_expiry_and_back_off_without_replaying_work() {
        let mut clock = Renewal::default();
        clock.tick(100, || false, || panic!()).unwrap();
        clock.tick(100, || true, || Ok(3700)).unwrap();
        clock.tick(2799, || panic!(), || panic!()).unwrap();
        assert_eq!(
            clock.tick(2800, || true, || Err("provider unavailable".into())),
            Err(Failure::Refresh)
        );
        clock.tick(2859, || panic!(), || panic!()).unwrap();
        clock.tick(2860, || true, || Ok(6460)).unwrap();
        clock.tick(5400, || panic!(), || panic!()).unwrap();
        assert_eq!(
            clock.tick(6460, || true, || Err("expired".into())),
            Err(Failure::Expired)
        );
        clock.tick(6520, || false, || panic!()).unwrap();
    }
}
