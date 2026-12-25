//! One host-owned QA turn at a time. Intent, thread and turn records are
//! committed separately. Any ambiguous launch stays claimed for reconciliation.
use super::*;
use crate::factory::{
    codex::{snapshot, socket::Socket, Binding, Signal},
    service::identity::ROOT,
    vm::supervisor::{
        self,
        candidate::{self, Enrollment},
    },
};
use std::{
    path::Path,
    time::{Duration, Instant},
};
#[derive(Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Dispatch {
    pub(super) owner: Option<Enrollment>,
    thread: Option<String>,
    exploration: Option<Binding>,
    reviewing: bool,
    review: Option<Binding>,
}

fn transition<T>(
    root: &Path,
    f: impl FnOnce(&mut Coordinator) -> Result<T, String>,
) -> Result<T, String> {
    journal::transact(root, |state: Option<Coordinator>| {
        let mut state = state.ok_or("missing candidate journal")?;
        let result = f(&mut state)?;
        Ok((state, result))
    })
}
impl Coordinator {
    fn current(&mut self, run: u64) -> Result<&mut Dispatch, String> {
        if self.active_run != Some(run) {
            return Err("stale QA launch".into());
        }
        Ok(&mut self.dispatch)
    }
    fn arm_turn(&mut self, run: u64, thread: &str, review: bool) -> Result<String, String> {
        let assignment = self.candidate()?.id();
        let dispatch = self.current(run)?;
        if thread.trim().is_empty() || dispatch.owner.is_none() {
            return Err("missing QA owner".into());
        }
        if review {
            if dispatch.reviewing
                || dispatch
                    .exploration
                    .as_ref()
                    .is_none_or(|b| b.thread() != thread)
            {
                return Err("unconfirmed exploration or duplicate review".into());
            }
            dispatch.reviewing = true;
        } else if dispatch.thread.is_some() {
            return Err("QA launch already armed".into());
        } else {
            dispatch.thread = Some(thread.into());
        }
        Ok(hash(&("qa-launch", assignment, run, thread, review)))
    }
    fn bind_turn(&mut self, run: u64, binding: &Binding, review: bool) -> Result<(), String> {
        let dispatch = self.current(run)?;
        if dispatch.thread.as_deref() != Some(binding.thread())
            || dispatch.owner.as_ref().map(Enrollment::id) != Some(binding.run())
            || dispatch.reviewing != review
        {
            return Err("QA binding changed".into());
        }
        if review && dispatch.exploration.as_ref() == Some(binding) {
            return Err("reused QA turn".into());
        }
        let field = if review {
            &mut dispatch.review
        } else {
            &mut dispatch.exploration
        };
        if field.is_some() {
            return Err("QA binding already recorded".into());
        }
        *field = Some(binding.clone());
        Ok(())
    }
}

/// Consume only actual App Server tool items from the verified terminal turn.
/// Model text is never a substitute for a successful start and visible frame.
fn explored(thread: &serde_json::Value) -> Result<(), String> {
    let items = thread["turns"]
        .as_array()
        .and_then(|turns| turns.last())
        .and_then(|turn| turn["items"].as_array())
        .ok_or("missing exploration transcript")?;
    let mut started = false;
    for item in items {
        if item["type"] != "mcpToolCall" || item["server"] != "simulator" {
            continue;
        }
        let successful = item["status"] == "completed"
            && item["error"].is_null()
            && item["result"]["isError"] != true;
        if item["tool"] == "simulator_start" {
            if !successful
                || item["arguments"] != serde_json::json!({})
                || item["result"]["content"][0]["text"] != "starting"
            {
                return Err("simulator_start_unavailable".into());
            }
            started = true;
        } else if started && successful && item["tool"] == "simulator_inspect" {
            let parts = &item["result"]["content"];
            if parts[0]["text"]
                .as_str()
                .is_some_and(|s| s.starts_with("Diagnostic frame "))
                && parts[1]["type"] == "image"
                && parts[1]["mimeType"] == "image/png"
                && parts[1]["data"]
                    .as_str()
                    .is_some_and(|data| !data.is_empty())
            {
                return Ok(());
            }
        }
    }
    Err(if started {
        "simulator_frame_unavailable"
    } else {
        "simulator_start_unavailable"
    }
    .into())
}

fn answer(
    socket: &mut Socket,
    binding: &Binding,
    until: Instant,
    exploration: bool,
) -> Result<Evidence, String> {
    loop {
        if Instant::now() >= until {
            return Err("QA turn deadline reached; reconcile before releasing ownership".into());
        }
        let thread = socket.read(binding.thread())?;
        if exploration {
            socket.candidate_events(binding)?;
        }
        match snapshot::terminal(&thread, binding.thread(), binding.turn()) {
            Ok(text) => {
                if exploration {
                    explored(&thread)?;
                }
                return serde_json::from_str(text).map_err(|_| "invalid QA result".into());
            }
            Err(Signal::Running) => std::thread::sleep(Duration::from_secs(2)),
            _ => return Err("QA turn state ambiguous; retain assignment".into()),
        }
    }
}

struct Revocation<'a> {
    pool: &'a Path,
    owner: &'a Enrollment,
    pending: bool,
}
impl Revocation<'_> {
    fn revoke(&mut self) -> Result<(), String> {
        candidate::revoke(self.pool, self.owner)
            .map_err(|_| "candidate lease revocation not confirmed")?;
        self.pending = false;
        Ok(())
    }
}
impl Drop for Revocation<'_> {
    fn drop(&mut self) {
        if self.pending {
            let _ = self.revoke();
        }
    }
}

/// Reconcile an abandoned launch only after the dispatcher has exited.
/// An armed turn whose ID was lost needs separate authoritative reconciliation.
pub fn recover(run: u64) -> Result<(), String> {
    let mut socket = Socket::connect_host()?;
    recover_at(
        &Path::new(ROOT).join("private/candidate-qa"),
        &supervisor::pool(),
        run,
        |id| socket.read(id),
    )
}

fn recover_at(
    dir: &Path,
    pool: &Path,
    run: u64,
    read: impl FnOnce(&str) -> Result<serde_json::Value, String>,
) -> Result<(), String> {
    let _exclusive = journal::dispatcher(dir)?;
    let mut state: Coordinator = journal::read(dir)?.ok_or("missing coordinator")?;
    let dispatch = state.current(run)?;
    let owner = dispatch
        .owner
        .as_ref()
        .ok_or("enrollment requires reconciliation")?;
    if owner.qa_run() != run {
        return Err("unexpected enrollment".into());
    }
    candidate::revoke(pool, owner).map_err(|_| "unconfirmed lease revocation")?;
    if let Some(thread) = &dispatch.thread {
        let binding = if dispatch.reviewing {
            &dispatch.review
        } else {
            &dispatch.exploration
        };
        let binding = binding
            .as_ref()
            .filter(|b| b.thread() == thread && b.run() == owner.id())
            .ok_or("unconfirmed turn identity")?;
        let view = read(thread)?;
        snapshot::terminal(&view, thread, binding.turn())
            .map_err(|_| "unconfirmed turn termination")?;
    }
    let expected = hash(dispatch);
    transition(dir, |current| {
        if hash(current.current(run)?) != expected {
            return Err("changed QA dispatch".into());
        }
        current.retire(run)
    })
}

/// Supplied by the operator's trusted recipe registry, never by a task or
/// by untrusted checkout files. Pin the journey to the reviewed candidate.
pub struct Recipe<'a> {
    pub candidate_id: &'a str,
    pub swift: &'a [u8],
    pub brados_core: bool,
    pub criteria: BTreeMap<u64, BTreeMap<String, Vec<String>>>,
}

impl Recipe<'_> {
    fn matches(&self, batch: &Candidate) -> bool {
        self.candidate_id == batch.id()
            && !self.swift.is_empty()
            && self.swift.len() <= 128 * 1024
            && self.criteria.len() == batch.obligations().count()
            && batch.obligations().all(|o| {
                self.criteria.get(&o.issue).is_some_and(|criteria| {
                    criteria.keys().eq(o.intent.criteria.iter())
                        && criteria.values().all(|names| {
                            !names.is_empty() && names.iter().all(|s| !s.trim().is_empty())
                        })
                })
            })
    }
}

/// Run in the dedicated consumer process. The protected writer and the
/// operator-reviewed journey registry are host capabilities.
pub fn cycle<'a>(
    consumer: &pipeline::Consumer<'_>,
    remote: &mut impl promote::RemoteWriter,
    model: &str,
    effort: &str,
    recipe: impl FnOnce(&str) -> Result<Recipe<'a>, String>,
) -> Result<pipeline::Next, String> {
    let deployment = Path::new(ROOT);
    let private = deployment.join("private");
    if consumer.directory != private.join("candidate-qa")
        || consumer.database != deployment.join("state/project.db")
        || !crate::factory::promotion::certified_main_enabled(
            &private.join("tag-release.json"),
            "carterbs/brad-os",
        )
    {
        return Err("candidate delivery is not enrolled".into());
    }
    let next = consumer.poll(remote, now()?)?;
    if let pipeline::Next::Verify(id) = next {
        let journey = recipe(&id)?;
        if journey.candidate_id != id {
            return Err("stale reviewed journey".into());
        }
        let jobs = job_root(Path::new("/private/tmp"))?;
        let mut socket = Socket::connect_host()?;
        verify_at(
            deployment,
            consumer.repository,
            jobs.path(),
            consumer.policy,
            journey,
            model,
            effort,
            &mut socket,
            |batch, owner| {
                evidence::host::collect(batch, owner, Instant::now() + Duration::from_secs(60))
            },
        )?;
        return consumer.poll(remote, now()?);
    }
    if !matches!(next, pipeline::Next::Assigned(_)) {
        transition(consumer.directory, |state| {
            state.record_poll(consumer.policy, now()?)
        })?;
    }
    Ok(next)
}

fn now() -> Result<u64, String> {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .map_err(|_| "invalid clock".into())
}

/// Only the dispatcher holding the private lock may renew a running claim.
/// Stop renewal on lost identity, timeout, or the first unhealthy host operation.
fn with_heartbeat<T>(
    dir: &Path,
    policy: &Policy,
    run: u64,
    until: Instant,
    work: impl FnOnce() -> Result<T, String>,
) -> Result<T, String> {
    let pulse = || {
        transition(dir, |qa| {
            qa.current(run)?;
            qa.record_poll(policy, now()?)
        })
    };
    pulse()?;
    let (done, stop) = std::sync::mpsc::channel::<()>();
    std::thread::scope(|scope| {
        scope.spawn(move || {
            while matches!(
                stop.recv_timeout(Duration::from_secs(30)),
                Err(std::sync::mpsc::RecvTimeoutError::Timeout)
            ) {
                if Instant::now() >= until || pulse().is_err() {
                    break;
                }
            }
        });
        let _stop_on_unwind = done;
        let result = work();
        drop(_stop_on_unwind);
        result
    })
}

fn job_root(parent: &Path) -> Result<tempfile::TempDir, String> {
    use std::os::unix::fs::PermissionsExt;
    tempfile::Builder::new()
        .prefix("brados-qa-jobs.")
        .permissions(std::fs::Permissions::from_mode(0o700))
        .tempdir_in(parent)
        .map_err(|_| "could not provision isolated candidate jobs".into())
}

/// Run after protected CI, in a separately provisioned host process.
#[allow(clippy::too_many_arguments)]
pub(super) fn verify_at(
    deployment: &Path,
    repo: &Path,
    jobs: &Path,
    policy: &Policy,
    recipe: Recipe<'_>,
    model: &str,
    effort: &str,
    socket: &mut Socket,
    collect: impl FnOnce(&Candidate, &Enrollment) -> Result<TrustedProof, String>,
) -> Result<(), String> {
    if jobs.starts_with(deployment) || deployment.starts_with(jobs) {
        return Err("candidate jobs must be outside the deployment".into());
    }
    let dir = deployment.join("private/candidate-qa");
    let _exclusive = journal::dispatcher(&dir)?;
    let pool = deployment.join("private/vm");
    let (batch, run) = transition(&dir, |state| {
        if !state.allows_deferred(policy, u64::MAX)
            || !recipe.matches(state.candidate()?)
            || state.defects.awaiting_repair()
        {
            return Err("candidate or cutover changed".into());
        }
        state.claim()
    })?;
    let until = Instant::now() + Duration::from_secs(7200);
    let result = with_heartbeat(&dir, policy, run, until, || {
        let prepared = (|| {
            let job = worker::prepare(&batch, run, repo, jobs)?;
            let owner = candidate::enroll(&pool, run, &batch.head, &batch.tree)
                .map_err(|_| "could not enroll candidate".to_owned())?;
            Ok::<_, String>((job, owner))
        })();
        let (job, owner) = match prepared {
            Ok(pair) => pair,
            Err(reason) => {
                transition(&dir, |qa| qa.retire(run))?;
                return Err(reason);
            }
        };
        // Drop revokes on all error paths. Never release an ambiguous turn claim.
        let mut lease = Revocation {
            pool: &pool,
            owner: &owner,
            pending: true,
        };
        transition(&dir, |qa| {
            qa.current(run)?.owner = Some(owner.clone());
            Ok(())
        })?;
        let running = job.launch_enrolled(
            worker::EnrolledLaunch {
                deployment,
                enrollment: &owner,
                model,
                effort,
            },
            socket,
            |thread| transition(&dir, |qa| qa.arm_turn(run, thread, false)),
            |binding| transition(&dir, |qa| qa.bind_turn(run, binding, false)),
        )?;
        let exploration = answer(socket, running.turn(), until, true)?;
        running.verify()?;
        let scripted = running.run_scripted(
            worker::ScriptedJourney {
                deployment,
                evidence_root: &deployment.join("private/candidate-evidence"),
                swift: recipe.swift,
                brados_core: recipe.brados_core,
            },
            &owner,
            socket,
        )?;
        lease.revoke()?;
        let proof = collect(&batch, &owner)?;
        let scoped = worker::read_receipts(&scripted, &recipe.criteria, &proof)?;
        let review = running.receipt_review(&exploration, &proof, scoped)?;
        let (thread, turn) = socket.continue_candidate(
            review.socket_continuation(running.turn(), model, effort),
            |id| transition(&dir, |qa| qa.arm_turn(run, id, true)),
        )?;
        let binding = Binding::new(owner.id(), thread, turn)?;
        transition(&dir, |qa| qa.bind_turn(run, &binding, true))?;
        let report = answer(socket, &binding, until, false)?;
        running.verify()?;
        review.verify_scope(&report)?;
        transition(&dir, |qa| {
            if qa.current(run)?.review.as_ref() != Some(&binding) {
                return Err("QA review identity changed".into());
            }
            qa.finish(&report, &proof, |a, b| promote::includes(repo, a, b))
        })
    });
    if result.is_err() {
        transition(&dir, |qa| {
            if qa.sequence == run {
                qa.last_poll = None;
            }
            Ok(())
        })?;
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::async_qa::tests::{feature, new, private};
    use std::{fs, os::unix::fs::PermissionsExt};
    #[test]
    fn requires_real_mcp_history_before_scripted_qa() {
        use serde_json::json;
        let start = json!({"type":"mcpToolCall","server":"simulator","tool":"simulator_start","arguments":{},
        "status":"completed","result":{"content":[{"type":"text","text":"starting"}]}});
        let frame = json!({"type":"mcpToolCall","server":"simulator","tool":"simulator_inspect",
        "status":"completed","result":{"content":[{"type":"text","text":"Diagnostic frame 0\n{}"},{"type":"image","mimeType":"image/png","data":"marker"}]}});
        let history = |items| json!({"turns":[{"items":items}]});
        assert!(explored(&json!({})).is_err());
        assert!(explored(&history(json!([start, frame]))).is_ok());
        assert!(explored(&history(json!([frame, start]))).is_err());
        for (key, value) in [
            ("status", json!("failed")),
            ("server", json!("other")),
            ("arguments", json!({"other":1})),
            ("type", json!("agentMessage")),
            ("error", json!("rejected")),
        ] {
            let mut invalid = start.clone();
            invalid[key] = value;
            assert_eq!(
                explored(&history(json!([invalid, frame]))).unwrap_err(),
                "simulator_start_unavailable"
            );
        }
        let mut missing = frame.clone();
        missing["result"]["content"][1]["data"] = json!("");
        assert_eq!(
            explored(&history(json!([start, missing]))).unwrap_err(),
            "simulator_frame_unavailable"
        );
    }

    #[test]
    fn duplicate_launch_replaced_turn_and_stale_review_stay_fenced() {
        let dir = private();
        let root = dir.path();
        for name in ["candidate-owners", "candidate-receipts"] {
            let p = root.join(name);
            fs::create_dir(&p).unwrap();
            fs::set_permissions(p, PermissionsExt::from_mode(0o700)).unwrap();
        }
        assert!(transition(root, |_| Ok(())).is_err());
        let mut qa = new();
        qa.enqueue(&[feature(2)], 700).unwrap();
        let (c, run) = qa.claim().unwrap();
        let id = c.id();
        let mut recipe = Recipe {
            candidate_id: &id,
            swift: b"reviewed",
            brados_core: true,
            criteria: BTreeMap::new(),
        };
        assert!(!recipe.matches(&c));
        let o = c.obligations().next().unwrap();
        recipe.criteria.insert(
            o.issue,
            o.intent
                .criteria
                .iter()
                .map(|criterion| (criterion.clone(), vec!["proof".into()]))
                .collect(),
        );
        assert!(recipe.matches(&c));
        recipe
            .criteria
            .get_mut(&o.issue)
            .unwrap()
            .values_mut()
            .next()
            .unwrap()
            .clear();
        assert!(!recipe.matches(&c));
        assert!(qa.arm_turn(run, "thread", false).is_err());
        let owner = candidate::enroll(root, run, &c.head, &c.tree).unwrap();
        qa.current(run).unwrap().owner = Some(owner.clone());
        assert!(qa.current(run + 1).is_err());
        assert!(qa.arm_turn(run, " ", false).is_err());
        assert!(qa.arm_turn(run, "thread", true).is_err());
        journal::transact(root, |_: Option<Coordinator>| Ok((qa, ()))).unwrap();
        let arm = |thread, review| transition(root, |qa| qa.arm_turn(run, thread, review));
        let bind = |thread: &str, turn: &str, review| {
            transition(root, |qa| {
                qa.bind_turn(
                    run,
                    &Binding::new(owner.id(), thread.into(), turn.into())?,
                    review,
                )
            })
        };
        let tag = arm("thread", false).unwrap();
        assert!(arm("thread", false).is_err());
        assert!(bind("wrong", "t", false).is_err());
        bind("thread", "t", false).unwrap();
        assert!(bind("thread", "t", false).is_err());
        assert!(arm("wrong", true).is_err());
        assert_ne!(arm("thread", true).unwrap(), tag);
        assert!(arm("thread", true).is_err());
        assert!(bind("thread", "t", true).is_err());
        bind("thread", "next", true).unwrap();
        assert!(bind("thread", "extra", true).is_err());
        let state: Coordinator = journal::read(root).unwrap().unwrap();
        assert_eq!(state.dispatch.review.unwrap().turn(), "next");
        let read = |_: &str| {
            Ok(serde_json::json!({"id":"thread","status":{"type":"idle"},
          "turns":[{"id":"next","status":"completed","items":[{"type":"agentMessage","text":"invalid result"}]}]}))
        };
        let guard = journal::dispatcher(root).unwrap();
        assert!(recover_at(root, root, run, read).is_err());
        drop(guard);
        assert!(recover_at(root, root, run + 1, read).is_err());
        assert!(recover_at(root, root, run, |_| Ok(serde_json::json!({}))).is_err());
        assert!(transition(root, |qa| qa.claim()).is_err());
        recover_at(root, root, run, read).unwrap();
        assert!(recover_at(root, root, run, read).is_err());
        assert_eq!(transition(root, |qa| qa.claim()).unwrap().1, run + 1);
    }
}
