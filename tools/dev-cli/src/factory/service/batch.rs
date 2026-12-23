//! Exercise the actual executor and durable outbox. The external boundaries are
//! a scripted WebSocket provider, disposable Git refs, simulated GitHub and
//! the synthetic guest. Nothing in this module is present in a deployed build.
use super::*;
use crate::factory::fixtures;
use remote::Remote;
use std::{
    cell::RefCell,
    net::TcpListener,
    sync::{Arc, Mutex},
};
mod native;
mod provider;
mod remote;

struct World {
    remote: Remote,
    turns: BTreeSet<u64>,
    open: BTreeSet<u64>,
    merged: BTreeSet<u64>,
    drift: bool,
    conflict: bool,
    failed: bool,
    lost: bool,
    checkpoint: bool,
    broken: bool,
    native: bool,
    requests: u32,
    missing: BTreeSet<String>,
}

struct Lab {
    state: Arc<Mutex<World>>,
    hide_merge: bool,
    elapsed: Duration,
    start: Instant,
}

thread_local! { static LAB:RefCell<Option<Lab>>=const{RefCell::new(None)}; }
pub(in crate::factory) fn enabled() -> bool {
    LAB.with(|l| l.borrow().is_some())
}
pub(super) fn time() -> Option<(Instant, u64)> {
    LAB.with(|l| {
        l.borrow().as_ref().map(|lab| {
            (
                lab.start + lab.elapsed,
                1_800_000_000 + lab.elapsed.as_secs(),
            )
        })
    })
}
pub(in crate::factory) fn fetch(path: &str) -> Result<Value, &'static str> {
    LAB.with(|l| {
        let lab = l.borrow();
        let mut w = lab.as_ref().unwrap().state.lock().unwrap();
        w.requests += 1;
        if lab.as_ref().unwrap().hide_merge && w.merged.contains(&4) && path.ends_with("/pulls/4") {
            return Err(github::GH_DOWN);
        }
        if let Some(v) = w.remote.fetch(path) {
            return Ok(v);
        }
        w.missing.insert(path.to_string());
        Err(github::GH_HIDDEN)
    })
}

pub(super) fn write(args: &[&str]) -> Result<(), String> {
    LAB.with(|l| {
        let lab = l.borrow();
        let mut w = lab.as_ref().unwrap().state.lock().unwrap();
        match args {
            ["pr", "merge", pr, "--repo", github::BRADOS, "--merge", "--match-head-commit", head] =>
            {
                let issue = pr.parse::<u64>().unwrap();
                if issue == 8 && !w.drift {
                    w.drift = true;
                    w.remote.advance(None);
                    return Err("base moved at write".into());
                }
                assert!(w.merged.insert(issue), "duplicate remote merge");
                w.remote.merge(issue, head);
                if issue == 4 {
                    return Err("reply lost after commit".into());
                }
            }
            ["api", "--method", "POST", "repos/carterbs/brad-os/pulls", ..] => {
                let issue = args
                    .iter()
                    .find_map(|a| a.strip_prefix("head=factory/issue-"))
                    .unwrap()
                    .parse::<u64>()
                    .unwrap();
                let head = w.remote.issue_tip(issue);
                assert!(w.open.insert(issue), "duplicate PR");
                w.remote.open(issue, &head);
                if issue == 6 {
                    w.failed = true;
                    w.remote.fail_ci(issue)
                }
                if issue == 7 {
                    w.conflict = true;
                    w.remote.advance(Some(issue))
                }
                if issue == 3 {
                    return Err("reply lost after opening PR".into());
                }
            }
            _ => panic!("unexpected external write {args:?}"),
        }
        Ok(())
    })
}

struct Reset;
impl Drop for Reset {
    fn drop(&mut self) {
        LAB.with(|l| *l.borrow_mut() = None)
    }
}

fn run_batch(stall: bool, with_native: bool) -> Result<usize, String> {
    let root = tempfile::tempdir().unwrap();
    let db = root.path().join("factory.db");
    let mut p = fixtures::policy();
    p.checks = github::CHECKS.map(str::to_string).into_iter().collect();
    p.release_count = 32;
    let mut store = Store::open(&db, p.clone())?;
    let mut agents =
        Agents::load(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml"))?;
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    agents.endpoint = format!("ws://{}", listener.local_addr().unwrap());
    agents.digest = hash(&(&agents.repo, &agents.base, &agents.endpoint, &agents.roles));
    let remote = Remote::new();
    let initial = remote.tip();
    let world = Arc::new(Mutex::new(World {
        remote,
        turns: BTreeSet::new(),
        open: BTreeSet::new(),
        merged: BTreeSet::new(),
        drift: false,
        conflict: false,
        failed: false,
        lost: false,
        checkpoint: false,
        broken: false,
        native: false,
        requests: 0,
        missing: BTreeSet::new(),
    }));
    let _reset = Reset;
    LAB.with(|l| {
        *l.borrow_mut() = Some(Lab {
            hide_merge: stall,
            state: world.clone(),
            elapsed: Duration::ZERO,
            start: Instant::now(),
        })
    });
    for id in 1..=11 {
        let mut e = fixtures::agree(id);
        e.at = now()?;
        if let Command::Agree { head, .. } = &mut e.command {
            *head = initial.clone();
        }
        store.enqueue(&e)?;
    }
    drop(store);
    let server = provider::serve(listener, world.clone(), with_native);
    let open = || Service::open(&db, p.clone(), agents.clone(), root.path(), None, true);
    let mut service = open()?;
    let mut restarted = false;
    let mut last = 0;
    let mut stagnant = 0;
    for tick in 0..240 {
        LAB.with(|l| l.borrow_mut().as_mut().unwrap().elapsed += Duration::from_secs(35));
        service.step()?;
        let s = service.db.snapshot()?;
        assert!(s.claims().len() <= 5);
        let steps = s.next_actions(&p);
        for (&id, i) in &s.issues {
            let count = steps.iter().filter(|step| step.issue == id).count();
            let expected = match i.phase {
                Phase::Merged(_) | Phase::Verified | Phase::Cancelled => 0,
                Phase::Planning | Phase::Active => i
                    .tasks
                    .values()
                    .filter(|t| !matches!(t.status, Status::Satisfied(_)))
                    .count(),
                _ => 1,
            };
            assert_eq!(
                count, expected,
                "missing or duplicate action for issue {id}"
            );
        }
        let delivered = s
            .issues
            .values()
            .filter(|i| matches!(i.phase, Phase::Merged(_) | Phase::Verified))
            .count();
        if delivered == 10 {
            let w = world.lock().unwrap();
            assert!(
                w.lost
                    && w.checkpoint
                    && w.failed
                    && w.drift
                    && w.conflict
                    && w.broken
                    && restarted
            );
            assert_eq!(w.native, with_native);
            assert_eq!(steps.len(), 1);
            assert_eq!(steps[0].issue, 11);
            assert_eq!(steps[0].action, Action::Observe);
            let health = health::inspect(&db, None, 1)?;
            assert!(health["active"]["delivery/1"].is_null());
            assert_eq!(health["confirmed_verified"], 1);
            assert_eq!(health["confirmed_merges"], 9);
            assert_eq!(w.merged.len(), 9);
            assert_eq!(w.open, w.merged);
            assert_eq!(s.issues[&1].phase, Phase::Verified);
            assert_eq!(s.issues[&1].pr, None);
            assert_eq!(s.claims().len(), 1);
            assert!(s.claims()[0].0.starts_with("11/"));
            for id in 1..=10 {
                assert_eq!(
                    s.accepted_criteria(id),
                    Some(s.issues[&id].intent.criteria.clone())
                );
            }
            assert!(s.issues[&6].tasks["work"].repairs > 0);
            assert!(s.issues[&7].tasks["work"].repairs > 0);
            assert!(s
                .consumed_inputs
                .values()
                .any(|v| v.iter().any(|e| e.input.issue == 2 && e.merge.is_some())));
            assert_eq!(
                service.db.delivery_metrics(s.version, None)?["issues_with_operator_events"],
                0
            );
            service.db.verify_replay()?;
            eprintln!("10 deliveries in {tick} passes, {} turns, {} GitHub reads, 9 protected merges, 1 verified output, 1 isolated peer",w.turns.len(),w.requests);
            drop(w);
            drop(service);
            drop(server);
            return Ok(tick);
        }
        if !restarted && world.lock().unwrap().lost {
            drop(service);
            service = open()?;
            restarted = true;
        }
        if delivered == last {
            stagnant += 1;
        } else {
            stagnant = 0;
        }
        last = delivered;
        if stagnant > 60 || tick == 239 {
            if stall
                && delivered == 9
                && s.issues[&4].phase == Phase::Merging
                && world.lock().unwrap().merged.len() == 9
            {
                let health = health::inspect(&db, None, 1)?;
                assert_eq!(health["active"]["merge/4"]["fault"], "NoCompletion");
                assert!(steps
                    .iter()
                    .any(|x| x.issue == 4 && x.action == Action::ConfirmMerge));
                return Err("missing protected merge receipt for issue 4".into());
            }
            let detail = s
                .issues
                .iter()
                .map(|(id, i)| {
                    (
                        *id,
                        &i.phase,
                        i.tasks
                            .iter()
                            .map(|(k, t)| (k, &t.status))
                            .collect::<Vec<_>>(),
                    )
                })
                .collect::<Vec<_>>();
            return Err(format!(
                "stalled after {tick} at {detail:?}, pending {:?}, missing routes {:?}",
                s.pending,
                world.lock().unwrap().missing
            ));
        }
    }
    unreachable!()
}

#[test]
fn unattended_batch() {
    run_batch(false, false).unwrap();
}
#[test]
fn missing_merge_receipt_is_detected_despite_continuing_passes() {
    assert_eq!(
        run_batch(true, false).unwrap_err(),
        "missing protected merge receipt for issue 4"
    );
}
#[test]
#[ignore = "runs a synthetic Tart guest and loopback broker"]
fn unattended_native_batch() {
    run_batch(false, true).unwrap();
}
