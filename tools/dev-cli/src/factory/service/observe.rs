use super::*;
pub(super) const LOST_ANSWER: &str =
    "Turn stopped without a usable answer. Check published refs or PRs before retrying.";

// Resume after the run that broke the connection, even if it is still
// escalated. Wrap around once so a permanently unreadable run cannot
// starve its peers and still gets checked for eventual recovery.
fn observation_order<T>(
    runs: &BTreeMap<u64, T>,
    after: Option<u64>,
) -> impl Iterator<Item = (&u64, &T)> {
    use std::ops::Bound::{Excluded, Unbounded};
    let cursor = after.unwrap_or(0);
    runs.range((Excluded(cursor), Unbounded))
        .chain(runs.range(..=cursor))
}

// clientId correlates an input, never authorizes resending it. Accept only
// a unique, latest turn with the exact original user input.
fn matched_turn(thread: &Value, tag: &str, prompt: &str) -> Option<String> {
    let turns = thread["turns"].as_array()?;
    let last = turns.last()?;
    let id = last["id"].as_str()?;
    let mut hits = 0;
    for turn in turns {
        if turn.get("itemsView").is_some_and(|v| v != "full") {
            return None;
        }
        let mut users = 0;
        for item in turn["items"].as_array()? {
            if item["type"] != "userMessage" {
                continue;
            }
            users += 1;
            if item["clientId"] != tag {
                continue;
            }
            let [input] = item["content"].as_array()?.as_slice() else {
                return None;
            };
            if turn["id"] != id
                || input["type"] != "text"
                || hash(&input["text"].as_str()?) != prompt
            {
                return None;
            }
            hits += 1;
        }
        if turn["id"] == id && users != 1 {
            return None;
        }
    }
    (hits == 1 && !id.trim().is_empty() && turns.iter().filter(|t| t["id"] == id).count() == 1)
        .then(|| id.to_owned())
}

impl Service {
    fn reconcile_launch(&mut self, state: &Snapshot, run: u64) -> Result<bool, String> {
        let attempt = &state.runs[&run];
        let i = &state.issues[&attempt.issue];
        if i.revision == attempt.revision
            && i.tasks
                .get(&attempt.key)
                .is_some_and(|t| t.spec.contract.is_some() && t.spec.kind == Kind::Integration)
        {
            if let Some(e) = self.db.launch_evidence(state, run)? {
                if e.thread.is_none() && self.db.seal_unsent(&e)? {
                    self.report(run, Report::Transient)?;
                    return Ok(true);
                }
            }
            if self.host_delivery() {
                let deadline = Instant::now() + Duration::from_secs(20);
                if state.assigned_sources.get(&run) == Some(&i.head)
                    && github::pr_needed(attempt.issue, &i.head, i.pr.as_deref(), |path| {
                        github::get(path, deadline)
                    }) == Some(false)
                {
                    self.report(run, Report::Submitted)?;
                    return Ok(true);
                }
                return Ok(false);
            }
        }
        let Some(e) = self.db.launch_evidence(state, run)? else {
            return Ok(false);
        };
        let Some(thread) = &e.thread else {
            if !self.db.seal_unsent(&e)? {
                return Ok(false);
            }
            // The bootstrap planner is read-only and has no accepted task
            // contract yet. Return it to normal bounded retry after sealing.
            let planner = i.revision == attempt.revision
                && i.tasks
                    .get(&attempt.key)
                    .is_some_and(|t| t.spec.kind == Kind::Planning);
            self.report(
                run,
                if planner {
                    Report::Transient
                } else {
                    Report::Blocked(ownership::UNSENT.into())
                },
            )?;
            return Ok(true);
        };
        if thread == Store::HOST_PR {
            return Ok(false);
        }
        let Some(client) = self.socket.as_mut() else {
            return Ok(false);
        };
        let read = client.read(thread).and_then(|first| {
            let Some(id) = matched_turn(&first, &e.tag, &e.prompt) else {
                return Ok(None);
            };
            client
                .read(thread)
                .map(|second| matched_turn(&second, &e.tag, &e.prompt).filter(|other| *other == id))
        });
        self.events();
        let turn = match read {
            Ok(Some(id)) => id,
            Ok(None) => return Ok(false),
            Err(err) => {
                if err != codex::socket::RPC_REJECTED {
                    self.health.rotate(run);
                    self.socket = None;
                }
                return Ok(false);
            }
        };
        let binding = Binding::new(run, thread.clone(), turn)?;
        // Restore ownership only. A later ordinary observation independently
        // checks terminal state, quiet tools, publication and worker results.
        if self.db.bind(&e.key, &json!(binding).to_string()).is_err() {
            return Ok(false);
        }
        self.report(run, binding.started(state.runs[&run].model))?;
        Ok(true)
    }
}

impl Service {
    pub(super) fn bound(&self, run: u64) -> Result<Option<Binding>, String> {
        let Some(key) = self.db.launch_key(run)? else {
            return Ok(None);
        };
        let Some(session) = self.db.binding(&key)? else {
            return Ok(None);
        };
        let binding = Binding::restore(&session)?;
        require(
            binding.run() == run,
            "operation bound to another generation",
        )?;
        Ok(Some(binding))
    }

    fn artifact_report(&mut self, run: u64, text: &str, head: &str) -> Report {
        let bad = || Report::Blocked("missing or invalid private artifact".into());
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Answer {
            outcome: String,
            reason: String,
            head: String,
            evidence: String,
            sha256: String,
        }
        let Ok(a) = serde_json::from_str::<Answer>(text) else {
            return bad();
        };
        let result = planner::evidence(
            &json!({"outcome":a.outcome,"reason":a.reason,"head":a.head,"evidence":a.evidence})
                .to_string(),
            head,
        )
        .report(Ownership::Stopped);
        match result {
            Report::Submitted
                if self
                    .db
                    .capture_artifact(run, &a.evidence, &a.sha256)
                    .is_ok() =>
            {
                Report::Submitted
            }
            Report::Blocked(_) if a.sha256.is_empty() => result,
            _ => bad(),
        }
    }

    pub(super) fn observe(&mut self) -> Result<(), String> {
        let state = self.db.snapshot()?;
        let deadline = Instant::now() + Duration::from_secs(30);
        for (&run, attempt) in observation_order(&state.runs, self.health.cursor())
            .filter(|(_, r)| r.stopped.is_none())
        {
            if attempt.phase == RunPhase::Launching {
                continue;
            }
            if Instant::now() >= deadline {
                self.health.rotate(run.saturating_sub(1));
                self.wake = true;
                break;
            }
            let scope = format!("run/{run}");
            let Some(binding) = self.bound(run)? else {
                if attempt.phase == RunPhase::Draining && self.db.launch_key(run)?.is_none() {
                    self.report(run, Report::Cancelled)?;
                } else if self.health.due(&scope, now()?) || state.recovering.contains(&run) {
                    if self.reconcile_launch(&state, run)? {
                        self.health.clear(&scope, now()?)?;
                        continue;
                    }
                    self.health.fail(&scope, Fault::Unbound, now()?)?;
                    if state.recovering.contains(&run) || attempt.phase == RunPhase::Running {
                        self.report(run, Report::Unknown)?;
                    }
                }
                continue;
            };
            match &attempt.session {
                None => {
                    self.health.clear(&scope, now()?)?;
                    self.report(run, binding.started(attempt.model))?;
                }
                Some(session) if Binding::restore(session)? != binding => {
                    return Err("session binding does not match launch".into())
                }
                Some(_) => {}
            }
            if !self.health.due(&scope, now()?) && !state.recovering.contains(&run) {
                continue;
            }
            // The exclusive App Server owns turns on this connection. Verify
            // termination and tool quiescence before fetching the result separately.
            let Some(client) = self.socket.as_mut() else {
                break;
            };
            // A just-launched turn can predate its readable transcript. Retry
            // only this correlated read, on the same socket and binding, before
            // declaring ownership unknown (which irreversibly revokes the VM).
            let mut read = client.read(binding.thread());
            if matches!(&read, Err(e) if e == codex::socket::RPC_REJECTED)
                && attempt
                    .started
                    .is_some_and(|at| now().is_ok_and(|t| t.saturating_sub(at) < 5))
                && self
                    .vm_leases
                    .get(&run)
                    .is_some_and(|lease| lease.current(attempt))
            {
                std::thread::sleep(Duration::from_millis(750));
                read = client.read(binding.thread());
            }
            let read = read.and_then(|t| {
                if state.recovering.contains(&run)
                    && attempt.phase != RunPhase::Draining
                    && attempt.quarantine.is_none()
                    && client.rejoin_live(&t, &binding).is_err()
                {
                    // Never infer termination or resend a turn on listener failure.
                    // Missing usage remains unknown and blocks further paid repairs.
                    eprintln!("could not restore token notifications for run {run}");
                }
                if failed_review(&t, &binding) {
                    client.read(binding.thread()).map(|after| {
                        let failed =
                            failed_review(&after, &binding) && consistent_failure(&t, &after);
                        (after, false, failed)
                    })
                } else if stopped(&t, &binding) {
                    client
                        .read(binding.thread())
                        .map(|after| (after, true, false))
                } else {
                    Ok((t, false, false))
                }
            });
            self.events();
            let (snapshot, previously_stopped, failed) = match read {
                Ok(t) => t,
                Err(e) => {
                    eprintln!("Codex read failed for {run}: {e}");
                    // An early thread/read can race creation of the transcript.
                    // A correlated RPC rejection leaves the subscription intact.
                    // Reconnecting here would discard completion and usage events.
                    if e != codex::socket::RPC_REJECTED {
                        self.health.rotate(run);
                        self.socket = None;
                    }
                    self.health.fail(&scope, Fault::classify(&e), now()?)?;
                    if attempt.phase == RunPhase::Running || state.recovering.contains(&run) {
                        self.report(run, Report::Unknown)?;
                    }
                    continue;
                }
            };
            let turn = snapshot["turns"]
                .as_array()
                .and_then(|ts| ts.last())
                .unwrap_or(&Value::Null);
            let matches = turn["id"] == binding.turn();
            let draining = attempt.phase == RunPhase::Draining;
            let confirmed = previously_stopped && stopped(&snapshot, &binding);
            let signal = if confirmed && snapshot["status"]["type"] == "notLoaded" {
                archived_result(turn)
            } else {
                codex::snapshot::terminal(&snapshot, binding.thread(), binding.turn())
            };
            if matches
                && matches!(
                    turn["status"].as_str(),
                    Some("completed" | "interrupted" | "failed")
                )
                && !state
                    .usage
                    .samples()
                    .any(|s| s.run == run && s.source == "codex")
            {
                let role = state.issues[&attempt.issue]
                    .tasks
                    .get(&attempt.key)
                    .map(|t| Role::for_kind(t.spec.kind));
                let model = role
                    .and_then(|r| self.agents.model_id(r, attempt.model))
                    .unwrap_or("unavailable");
                let sample = self.meter.sample(
                    run,
                    binding.thread(),
                    binding.turn(),
                    model,
                    turn["durationMs"].as_u64(),
                );
                self.submit(Command::Usage(sample))?;
            }
            let report = match signal {
                _ if failed
                    && !draining
                    && attempt.quarantine.is_none()
                    && matches!(
                        state.issues[&attempt.issue].tasks[&attempt.key].spec.kind,
                        Kind::Review | Kind::Check
                    ) =>
                {
                    let message="Provider safety flag: the model provider flagged possible cybersecurity risk during verification. No review result was accepted. Review the stopped turn with the owner before further action. Do not automatically retry.";
                    if self.db.question(run)?.is_none() {
                        self.db.record_question(run, message)?;
                    }
                    Report::Blocked("Provider safety flag".into())
                }
                Err(Signal::Running | Signal::Attention(_)) => {
                    self.health.clear(&scope, now()?)?;
                    if !draining {
                        if attempt.phase != RunPhase::Running {
                            self.report(run, binding.started(attempt.model))?;
                        }
                        let waiting = matches!(signal, Err(Signal::Attention(_)));
                        if state.attention.contains(&run) != waiting {
                            self.submit(Command::Attention { run, waiting })?;
                        }
                    }
                    continue;
                }
                _ if draining && confirmed => Report::Cancelled,
                Ok(text) if !draining && confirmed => {
                    let issue = &state.issues[&attempt.issue];
                    let kind = issue.tasks[&attempt.key].spec.kind;
                    let review = issue.tasks[&attempt.key].spec.contract.is_none()
                        && state.project == "brados-live"
                        && continuation::reviewing(&state, attempt);
                    let refresh = issue.tasks[&attempt.key].spec.contract.is_none()
                        && !review
                        && state.project == "brados-live"
                        && (kind == Kind::Integration
                            || (kind == Kind::Code && refill::refresh(&state, attempt.parent)));
                    let proof = refresh.then(|| handoff::parse(text)).flatten();
                    let outcome = if proof.is_some() {
                        Report::Blocked("Validated refresh awaiting host reconciliation".into())
                    } else if refresh && foreman_question(text).is_some() {
                        Report::Blocked("Refresh requires reconciliation".into())
                    } else if review {
                        let deadline = Instant::now() + Duration::from_secs(20);
                        continuation::finish(&mut self.db, run, text, kind, || {
                            continuation::original(&state, attempt).is_some_and(|n| {
                                github::recovery_refs(attempt.issue, issue, n, true, |path| {
                                    github::get(path, deadline)
                                })
                            })
                        })?
                    } else if kind == Kind::Planning {
                        planner::resolve(text, &self.agents, issue, &self.policy)
                    } else if issue.tasks[&attempt.key].spec.contract.is_some()
                        && issue.intent.artifact.is_none()
                        && matches!(kind, Kind::Code | Kind::Check | Kind::Review)
                    {
                        let assigned = self.db.assigned_head(run)?;
                        let answer =
                            result::parse(text, &assigned, &issue.tasks[&attempt.key].spec);
                        match answer {
                            Report::Finding { ref task, .. }
                            | Report::ReviewedFinding(ReviewedFinding { ref task, .. })
                                if !state.repair_targets(run).contains(task) =>
                            {
                                Report::Blocked("Invalid repair target".into())
                            }
                            other => other,
                        }
                    } else if matches!(kind, Kind::Check | Kind::Review) {
                        let assigned = self.db.assigned_head(run)?;
                        let result = if issue.intent.artifact.is_some() && assigned == issue.head {
                            let result = self.artifact_report(run, text, &assigned);
                            let spec = &issue.tasks[&attempt.key].spec;
                            if result == Report::Submitted && spec.contract.is_some() {
                                let answer: Value =
                                    serde_json::from_str(text).map_err(|_| "invalid artifact")?;
                                Report::Proven(TaskProof::for_artifact(
                                    &assigned,
                                    spec,
                                    answer["sha256"].as_str().ok_or("missing digest")?,
                                ))
                            } else {
                                result
                            }
                        } else {
                            planner::evidence(text, &assigned).report(Ownership::Stopped)
                        };
                        if result == Report::Submitted
                            && assigned == issue.head
                            && issue.intent.artifact.is_none()
                            && state.project == "brados-live"
                        {
                            reports::capture(&self.db, run, text, &assigned)?;
                        }
                        if result == Report::Submitted && assigned != issue.head {
                            Report::Transient
                        } else {
                            result
                        }
                    } else {
                        codex::snapshot::answer(text).report(Ownership::Stopped)
                    };
                    let mut outcome = if issue.tasks[&attempt.key].spec.contract.is_some()
                        || continuation::reviewing(&state, attempt)
                        || conflict::target(&state, attempt).is_none()
                        || matches!(outcome, Report::Blocked(_))
                    {
                        outcome
                    } else {
                        Report::Blocked("Conflict proposals require host verification".into())
                    };
                    if review && matches!(outcome, Report::Blocked(_)) {
                        if let Some(special) = self
                            .db
                            .question(run)?
                            .as_deref()
                            .and_then(decisions::report)
                        {
                            outcome = special;
                        }
                    }
                    let mut handoff = None;
                    if let Some((report, note)) = resolution::verification::review(
                        &state, run, &outcome,
                        |commit, tree| {
                            resolution::verification::receipt(
                                &vm::supervisor::pool(), &state, run, commit, tree,
                            )
                        },
                    ) {
                        outcome = report;
                        handoff = note;
                    }
                    if !review && matches!(outcome, Report::Blocked(_)) {
                        if let Some(question) = handoff.or(proof).or_else(|| foreman_question(text)) {
                            if let Some(special) = decisions::report(&question) {
                                outcome = special;
                            } else if issue.tasks[&attempt.key].spec.contract.is_none()
                                && kind == Kind::Code
                                && !refresh
                                && !tooling_checks(issue, attempt)
                                && conflict::target(&state, attempt).is_some_and(|x| {
                                    conflict::lost_report(
                                        &question,
                                        &x.base,
                                        self.vm_leases.contains_key(&run),
                                    )
                                })
                            {
                                outcome = Report::Blocked(conflict::LOST.into());
                            }
                            // Usage ingestion may have drained a concurrent hold.
                            // A superseded turn no longer owns a foreman question.
                            if let Err(e) = self.db.record_question(run, &question) {
                                if !matches!(
                                    self.db.snapshot()?.runs[&run].phase,
                                    RunPhase::Draining | RunPhase::Stopped(_)
                                ) {
                                    return Err(e);
                                }
                            }
                        }
                    }
                    outcome
                }
                _ => Report::Unknown,
            };
            // A revision may have removed this task. The retired generation
            // can establish quiescence but cannot submit or retry its work.
            let report = if draining {
                report
            } else {
                settle_result(
                    report,
                    confirmed,
                    state.issues[&attempt.issue].tasks[&attempt.key].spec.kind,
                )
            };
            if report == Report::Unknown {
                self.health.fail(&scope, Fault::Unconfirmed, now()?)?;
            } else {
                self.health.clear(&scope, now()?)?;
            }
            if report == Report::Unknown
                && matches!(
                    attempt.phase,
                    RunPhase::Unknown | RunPhase::Escalated | RunPhase::Draining
                )
                && !state.recovering.contains(&run)
            {
                continue;
            }
            self.report(run, report)?;
            if confirmed {
                self.cache.stopped(run);
            }
        }
        Ok(())
    }
}

// An unusable answer does not invalidate two matching terminal, quiet reads.
// Read-only roles can repeat work after a confirmed stop. Writers need
// independent ref checks before the host can resume their assignment.
fn settle_result(report: Report, confirmed: bool, kind: Kind) -> Report {
    if !confirmed || report != Report::Unknown {
        return report;
    }
    match kind {
        Kind::Code | Kind::Integration => Report::Blocked(LOST_ANSWER.into()),
        _ => Report::Transient,
    }
}
#[test]
fn stopped_without_answer_is_distinct_from_unknown_ownership() {
    for kind in [
        Kind::Planning,
        Kind::Review,
        Kind::Check,
        Kind::Code,
        Kind::Integration,
    ] {
        assert_eq!(settle_result(Report::Unknown, false, kind), Report::Unknown);
        assert_eq!(
            settle_result(Report::Submitted, true, kind),
            Report::Submitted
        );
        let result = settle_result(Report::Unknown, true, kind);
        if matches!(kind, Kind::Code | Kind::Integration) {
            assert!(matches!(result, Report::Blocked(_)))
        } else {
            assert_eq!(result, Report::Transient)
        }
    }
}

// App Server is the execution authority for this local deployment. Reject
// outstanding tools and delegated agents even when a turn appears idle.
fn quiet(turn: &Value) -> bool {
    turn.get("itemsView").is_none_or(|v| v == "full")
        && turn["items"].as_array().is_some_and(|items| {
            items.iter().all(|i| match i["type"].as_str() {
                // Sleep is a display item in the pinned protocol. Some
                // servers enrich it with millisecond timestamps. Reject a
                // partial interval or active status, even on an idle turn.
                Some("sleep") => {
                    i["durationMs"].as_u64().is_some()
                        && i["id"].as_str().is_some_and(|s| !s.trim().is_empty())
                        && i.get("status").is_none()
                        && match (i.get("startedAtMs"), i.get("completedAtMs")) {
                            (None, None) => true,
                            (Some(start), Some(end)) => {
                                matches!((start.as_u64(),end.as_u64()),(Some(a),Some(b)) if a<=b)
                            }
                            _ => false,
                        }
                }
                Some(
                    "userMessage" | "agentMessage" | "reasoning" | "plan" | "contextCompaction"
                    | "webSearch" | "imageView",
                ) => true,
                Some("commandExecution" | "fileChange" | "mcpToolCall" | "dynamicToolCall") => {
                    matches!(
                        i["status"].as_str(),
                        Some("completed" | "failed" | "declined")
                    )
                }
                _ => false,
            })
        })
}

// A loaded thread can stay in systemError after a provider safety stop.
// Require a stable, full terminal turn across both reads before releasing
// a verifier. Never use this state for a successful result or a writer.
fn consistent_failure(first: &Value, second: &Value) -> bool {
    if first["status"]["type"] == "systemError" || second["status"]["type"] == "systemError" {
        fn latest(s: &Value) -> Option<&Value> {
            s["turns"].as_array()?.last()
        }
        first["status"] == second["status"] && latest(first) == latest(second)
    } else {
        true
    }
}

// Provider-declared failure of the exact latest turn, never inferred from
// silence or from notLoaded alone. No retry and no successful receipt.
fn failed_review(snapshot: &Value, binding: &Binding) -> bool {
    let Some((t, older)) = snapshot["turns"].as_array().and_then(|v| v.split_last()) else {
        return false;
    };
    snapshot["id"] == binding.thread()
        && match snapshot["status"]["type"].as_str() {
            Some("notLoaded" | "idle") => true,
            Some("systemError") => {
                matches!((t["startedAt"].as_u64(), t["completedAt"].as_u64()),
                    (Some(start), Some(end)) if start > 0 && start <= end)
                    && t["items"].as_array().is_some_and(|items| !items.is_empty())
            }
            _ => false,
        }
        && snapshot["status"].get("activeFlags").is_none()
        && t["id"] == binding.turn()
        && !older.iter().any(|v| v["id"] == binding.turn())
        && t["status"] == "failed"
        && t["itemsView"] == "full"
        && quiet(t)
        && t["error"]["message"].as_str().is_some_and(|m| {
            m.starts_with("This content was flagged for possible cybersecurity risk.")
        })
}
#[test]
fn failed_read_only_requires_full_bound_terminal_failure() {
    let b = Binding::new(1, "thread".into(), "turn".into()).unwrap();
    let s = json!({"id":"thread","status":{"type":"notLoaded"},"turns":[{"id":"turn","status":"failed","itemsView":"full","error":{"message":"This content was flagged for possible cybersecurity risk."},"items":[{"type":"commandExecution","status":"completed"}]}]});
    assert!(failed_review(&s, &b));
    let mut loaded = s.clone();
    loaded["status"]["type"] = json!("idle");
    assert!(consistent_failure(&s, &loaded));
    assert!(!consistent_failure(
        &s,
        &json!({"status":{"type":"systemError"}})
    ));
    for (path, v) in [
        ("/status/type", json!("active")),
        ("/turns/0/id", json!("other")),
        ("/turns/0/itemsView", json!("summary")),
        ("/turns/0/items/0/status", json!("inProgress")),
        ("/turns/0/error", Value::Null),
        ("/turns/0/status", json!("completed")),
    ] {
        let mut copy = s.clone();
        *copy.pointer_mut(path).unwrap() = v;
        assert!(!failed_review(&copy, &b));
    }
}
// The exclusive provider projects an interrupted turn on restart without
// completedAt. A lost turn may end with plausible but uncommitted output.
// It can release ownership after two reads, never submit an answer.
fn archived_result(turn: &Value) -> Result<&str, Signal> {
    if turn["status"] == "completed" {
        codex::snapshot::archived_text(turn)
    } else {
        Err(Signal::Uncertain("provider interrupted the bound turn"))
    }
}

pub(super) fn stopped(snapshot: &Value, binding: &Binding) -> bool {
    let Some((turn, prior)) = snapshot["turns"]
        .as_array()
        .and_then(|turns| turns.split_last())
    else {
        return false;
    };
    snapshot["id"] == binding.thread()
        && (snapshot["status"]["type"] == "idle"
            || (snapshot["status"]["type"] == "notLoaded"
                && turn["itemsView"] == "full"
                && turn.get("error") == Some(&Value::Null)
                && match turn["status"].as_str() {
                    Some("completed") => turn["completedAt"].as_u64().is_some_and(|at| at > 0),
                    Some("interrupted") => {
                        turn["startedAt"].as_u64().is_some_and(|at| at > 0)
                            && turn.get("completedAt") == Some(&Value::Null)
                            && turn["items"]
                                .as_array()
                                .is_some_and(|items| !items.is_empty())
                    }
                    _ => false,
                }))
        && snapshot["status"].get("activeFlags").is_none()
        && turn["id"] == binding.turn()
        && turn["error"].is_null()
        && prior.iter().all(|old| old["id"] != binding.turn())
        && matches!(turn["status"].as_str(), Some("completed" | "interrupted"))
        && quiet(turn)
}

// Only an explicitly addressed, validated terminal question may cross the
// foreman boundary. Provider errors and approval dialogs are never forwarded.
fn foreman_question(text: &str) -> Option<String> {
    let result: Value = serde_json::from_str(text).ok()?;
    if result["outcome"] != "blocked" {
        return None;
    }
    let question = result["reason"].as_str()?.strip_prefix("DOT: ")?;
    (!question.trim().is_empty()
        && question.len() <= codex::BLOCKER_BYTES
        && !question.chars().any(char::is_control))
    .then(|| question.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::{
        agents::Agent,
        fixtures::{agree, policy},
    };
    use tempfile::tempdir;

    fn binding(run: u64) -> Binding {
        Binding::new(run, "thread".into(), "turn".into()).unwrap()
    }

    #[test]
    fn quiet_requires_complete_history_and_known_tool_outcomes() {
        assert!(quiet(&json!({"items":[]})));
        assert!(!quiet(&json!({})));
        for view in ["summary", "notLoaded", "unexpected"] {
            assert!(!quiet(&json!({"items":[],"itemsView":view})));
        }
        for kind in [
            "commandExecution",
            "fileChange",
            "mcpToolCall",
            "dynamicToolCall",
        ] {
            for status in ["completed", "declined", "failed", "inProgress", "unknown"] {
                let turn = json!({"itemsView":"full","items":[
                    {"type":"userMessage"},{"type":kind,"status":status},{"type":"agentMessage"}
                ]});
                assert_eq!(
                    quiet(&turn),
                    matches!(status, "completed" | "declined" | "failed"),
                    "{kind} {status}"
                );
            }
            assert!(!quiet(&json!({"items":[{"type":kind}]})));
        }
        for kind in ["collabAgentToolCall", "unknown"] {
            assert!(!quiet(
                &json!({"items":[{"type":kind,"status":"completed"}]})
            ));
        }
    }

    #[test]
    fn broken_connections_rotate_past_the_failing_run() {
        let runs = BTreeMap::from([(91, ()), (93, ()), (94, ())]);
        for (after, expected) in [(91, [93, 94, 91]), (93, [94, 91, 93]), (94, [91, 93, 94])] {
            assert_eq!(
                observation_order(&runs, Some(after))
                    .map(|(n, _)| *n)
                    .collect::<Vec<_>>(),
                expected
            );
        }
    }

    #[test]
    fn restart_releases_only_a_quiet_interrupted_binding_and_never_its_answer() {
        let b = binding(1);
        let snapshot = json!({"id":"thread","status":{"type":"notLoaded"},
            "turns":[{"id":"turn","status":"interrupted","startedAt":100,"completedAt":null,
              "itemsView":"full","error":null,"items":[{"type":"commandExecution","status":"completed"},
                {"type":"agentMessage","phase":"final_answer","text":"ok"}]}]});
        assert!(stopped(&snapshot, &b));
        assert!(archived_result(&snapshot["turns"][0]).is_err());
        for (path, value) in [
            ("/turns/0/status", json!("inProgress")),
            ("/turns/0/status", json!("failed")),
            ("/turns/0/id", json!("newer")),
            ("/turns/0/itemsView", json!("summary")),
            ("/turns/0/startedAt", json!(0)),
            ("/turns/0/completedAt", json!(200)),
            ("/turns/0/error", json!({"message":"provider denied"})),
            ("/turns/0/items", json!([])),
            ("/turns/0/items/0/status", json!("inProgress")),
            (
                "/status",
                json!({"type":"notLoaded","activeFlags":["waitingOnApproval"]}),
            ),
        ] {
            let mut copy = snapshot.clone();
            *copy.pointer_mut(path).unwrap() = value;
            assert!(!stopped(&copy, &b), "{path}");
        }
        let mut completed = snapshot["turns"][0].clone();
        completed["status"] = json!("completed");
        assert_eq!(archived_result(&completed).unwrap(), "ok");
    }

    #[test]
    fn unloaded_turn_requires_full_dated_quiet_completion() {
        let b = binding(1);
        let snapshot = json!({"id":"thread","status":{"type":"notLoaded"},
            "turns":[{"id":"turn","status":"completed","completedAt":100,"itemsView":"full","error":null,
                "items":[{"type":"commandExecution","status":"completed"},{"type":"agentMessage","text":"ok"}]}]});
        assert!(stopped(&snapshot, &b));
        for (path, value) in [
            ("/turns/0/status", json!("inProgress")),
            ("/turns/0/status", json!("interrupted")),
            ("/turns/0/completedAt", Value::Null),
            ("/turns/0/itemsView", json!("summary")),
            ("/turns/0/id", json!("later")),
            ("/turns/0/items/0/status", json!("inProgress")),
            ("/status/activeFlags", json!(["waitingOnApproval"])),
        ] {
            let mut stale = snapshot.clone();
            if path == "/status/activeFlags" {
                stale["status"]["activeFlags"] = value;
            } else {
                *stale.pointer_mut(path).unwrap() = value;
            }
            assert!(!stopped(&stale, &b), "{path}");
        }
    }

    #[test]
    fn stopped_requires_matching_latest_turn_and_quiescence() {
        let b = binding(1);
        let mut snapshot = json!({"id":"thread","status":{"type":"idle"},
            "turns":[{"id":"prior"},{"id":"turn","status":"completed","error":null,
                "items":[{"type":"reasoning"},{"type":"commandExecution","status":"completed"}]}]});
        assert!(stopped(&snapshot, &b));
        snapshot["turns"][1]["status"] = json!("interrupted");
        assert!(stopped(&snapshot, &b));
        for (path, value) in [
            ("/id", json!("other")),
            ("/status/type", json!("notLoaded")),
            ("/status/type", json!("active")),
            (
                "/status",
                json!({"type":"idle","activeFlags":["waitingOnApproval"]}),
            ),
            ("/turns", Value::Null),
            ("/turns", json!([])),
            ("/turns/0/id", json!("turn")),
            ("/turns/1/id", json!("later")),
            ("/turns/1/status", json!("inProgress")),
            ("/turns/1/status", json!("failed")),
            ("/turns/1/error", json!({"message":"interrupted"})),
            ("/turns/1/items/1/status", json!("inProgress")),
        ] {
            let mut stale = snapshot.clone();
            *stale.pointer_mut(path).unwrap() = value;
            assert!(!stopped(&stale, &b), "{path}");
        }
    }

    fn host(root: &Path) -> Service {
        let db = root.join("factory.db");
        let p = policy();
        drop(Store::open(&db, p.clone()).unwrap());
        let planner = Agent {
            tier: p.planner.model,
            model: "model".into(),
            effort: p.planner.effort.clone(),
            prompt: "plan".into(),
        };
        let manifest = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml");
        let mut roles = super::super::fixture_agents(&manifest).roles;
        roles.insert(Role::Planner, planner);
        let agents = Agents {
            roles,
            repo: "owner/demo".into(),
            base: "main".into(),
            endpoint: "ws://127.0.0.1:1".into(),
            digest: "fixture".into(),
        };
        let mut host = Service::open(&db, p, agents, root, None, false).unwrap();
        let mut input = Envelope {
            at: now().unwrap(),
            ..agree(1)
        };
        if let Command::Agree { head, .. } = &mut input.command {
            *head = "a".repeat(40);
        }
        host.db.apply(&input).unwrap();
        host
    }

    #[test]
    fn timer_does_not_hide_unsettled_work() {
        let timer = json!({"type":"sleep","durationMs":10,"id":"timer"});
        assert!(quiet(&json!({"items":[timer]})));
        for fields in [
            json!({"id":""}),
            json!({"durationMs":-1}),
            json!({"startedAtMs":1}),
            json!({"completedAtMs":1}),
            json!({"startedAtMs":2,"completedAtMs":1}),
            json!({"startedAtMs":1,"completedAtMs":null}),
            json!({"status":"inProgress"}),
        ] {
            let mut broken = timer.clone();
            broken
                .as_object_mut()
                .unwrap()
                .extend(fields.as_object().unwrap().clone());
            assert!(!quiet(&json!({"items":[broken]})));
        }
        for neighbor in [
            "collabAgentToolCall",
            "subAgentActivity",
            "futureTool",
            "commandExecution",
        ] {
            assert!(!quiet(
                &json!({"items":[timer,{"type":neighbor,"status":"inProgress"}]})
            ));
        }
    }
    fn flagged_turn() -> Value {
        json!({
            "id":"thread","status":{"type":"systemError"},
            "turns":[{"id":"turn","status":"failed","itemsView":"full",
                "startedAt":20,"completedAt":38,
                "error":{"message":"This content was flagged for possible cybersecurity risk."},
                "items":[{"type":"commandExecution","status":"completed"},
                         {"type":"commandExecution","status":"failed"}]}]
        })
    }

    #[test]
    fn failed_system_error_requires_exact_quiet_dated_safety_stop() {
        let b = binding(2);
        let s = flagged_turn();
        assert!(failed_review(&s, &b));
        for (path, value) in [
            ("/id", json!("different")),
            ("/status/type", json!("active")),
            ("/turns/0/id", json!("prior")),
            ("/turns/0/status", json!("completed")),
            ("/turns/0/error/message", json!("unrelated failure")),
            ("/turns/0/itemsView", json!("summary")),
            ("/turns/0/items", json!([])),
            ("/turns/0/items/1/status", json!("inProgress")),
            ("/turns/0/startedAt", json!(0)),
            ("/turns/0/completedAt", json!(19)),
            ("/turns/0/completedAt", Value::Null),
        ] {
            let mut other = s.clone();
            *other.pointer_mut(path).unwrap() = value;
            assert!(!failed_review(&other, &b), "{path}");
        }
        let mut active = s.clone();
        active["status"]["activeFlags"] = json!(["waitingOnApproval"]);
        assert!(!failed_review(&active, &b));
        let mut ambiguous = s.clone();
        ambiguous["turns"] = json!([s["turns"][0], s["turns"][0]]);
        assert!(!failed_review(&ambiguous, &b));
        assert!(!stopped(&s, &b));
    }

    #[test]
    fn system_error_only_blocks_a_verifier_after_two_matching_reads() {
        use crate::factory::{fixtures, Status};
        for (kind, change, blocked) in [
            (Kind::Check, "", true),
            (Kind::Code, "", false),
            (Kind::Check, "busy", false),
            (Kind::Check, "different", false),
            (Kind::Check, "other-status", false),
        ] {
            let dir = tempdir().unwrap();
            let mut svc = host(dir.path());
            let (key, _) = svc.db.service_claim().unwrap().unwrap();
            let planner = Binding::new(1, "planner".into(), "plan".into()).unwrap();
            svc.db.bind(&key, &json!(planner).to_string()).unwrap();
            svc.report(1, planner.started(Model::Sol)).unwrap();
            let mut graph = fixtures::plan();
            graph.tasks[0].kind = kind;
            if kind == Kind::Check {
                graph.tasks[0].paths.clear();
            }
            svc.report(1, Report::Plan(graph)).unwrap();
            let (key, _) = svc.db.service_claim().unwrap().unwrap();
            let b = binding(2);
            svc.db.bind(&key, &json!(b).to_string()).unwrap();
            for report in [b.started(Model::Luna), Report::Unknown, Report::Escalate] {
                svc.report(2, report).unwrap();
            }
            let first = flagged_turn();
            let mut second = first.clone();
            match change {
                "busy" => second["turns"][0]["items"][0]["status"] = json!("inProgress"),
                "different" => second["turns"][0]["completedAt"] = json!(39),
                "other-status" => second["status"]["type"] = json!("idle"),
                _ => {}
            }
            let (socket, server) = codex::socket::tests::terminal_reads(vec![first, second]);
            svc.socket = Some(socket);
            svc.observe().unwrap();
            let s = svc.db.snapshot().unwrap();
            assert_eq!(s.runs[&2].stopped.is_some(), blocked, "{change}");
            assert_eq!(s.claims().len(), usize::from(!blocked));
            assert_eq!(s.runs.len(), 2);
            assert_eq!(s.issues[&1].tasks["a"].retries, 0);
            assert_eq!(s.issues[&1].tasks["a"].repairs, 0);
            assert!(!s.proofs.contains_key(&2));
            let question = svc.db.question(2).unwrap();
            if blocked {
                assert_eq!(
                    s.issues[&1].tasks["a"].status,
                    Status::Blocked("Provider safety flag".into())
                );
                assert!(question.unwrap().contains("Do not automatically retry"));
            } else {
                assert!(question.is_none());
                assert_eq!(s.runs[&2].phase, RunPhase::Escalated);
            }
            svc.db.verify_replay().unwrap();
            server.join().unwrap();
        }
    }

    #[test]
    fn completed_timer_releases_escalated_writer_only_after_two_quiet_reads() {
        for busy in [false, true] {
            let dir = tempdir().unwrap();
            let mut service = host(dir.path());
            let (key, _) = service.db.service_claim().unwrap().unwrap();
            let p = Binding::new(1, "planner".into(), "plan".into()).unwrap();
            service.db.bind(&key, &json!(p).to_string()).unwrap();
            service.report(1, p.started(Model::Sol)).unwrap();
            service
                .report(1, Report::Plan(crate::factory::fixtures::plan()))
                .unwrap();
            let (key, _) = service.db.service_claim().unwrap().unwrap();
            let b = binding(2);
            service.db.bind(&key, &json!(b).to_string()).unwrap();
            for report in [b.started(Model::Luna), Report::Unknown, Report::Escalate] {
                service.report(2, report).unwrap();
            }
            let before = service.db.snapshot().unwrap();
            assert_eq!(before.runs[&2].phase, RunPhase::Escalated);
            let first = json!({"id":"thread","status":{"type":"notLoaded"},"turns":[{"id":"turn","status":"completed","itemsView":"full","completedAt":40,"error":null,"items":[
                {"type":"sleep","id":"timer","durationMs":30000,"startedAtMs":1000,"completedAtMs":31000},
                {"type":"commandExecution","status":"completed"},
                {"type":"agentMessage","phase":"final_answer","text":json!({"outcome":"blocked","reason":"DOT: Published but checks are pending","head":"a".repeat(40),"tree":"","target":"","observations":[]}).to_string()}
            ]}]});
            let mut second = first.clone();
            if busy {
                second["turns"][0]["items"][1]["status"] = json!("inProgress");
            }
            let (socket, server) = codex::socket::tests::terminal_reads(vec![first, second]);
            service.socket = Some(socket);
            service.observe().unwrap();
            let after = service.db.snapshot().unwrap();
            assert_eq!(after.runs[&2].stopped.is_some(), !busy);
            assert_eq!(after.claims().len(), usize::from(busy));
            assert_eq!(service.db.question(2).unwrap().is_some(), !busy);
            assert_eq!(after.runs.len(), 2);
            service.db.verify_replay().unwrap();
            server.join().unwrap();
        }
    }

    #[test]
    fn a_revised_graph_drains_old_ownership_without_looking_up_the_retired_task() {
        let root = tempdir().unwrap();
        let mut svc = host(root.path());
        let (key, _) = svc.db.service_claim().unwrap().unwrap();
        let planner = Binding::new(1, "planner".into(), "plan".into()).unwrap();
        svc.db.bind(&key, &json!(planner).to_string()).unwrap();
        svc.report(1, planner.started(Model::Sol)).unwrap();
        svc.report(1, Report::Plan(fixtures::plan())).unwrap();
        let (key, _) = svc.db.service_claim().unwrap().unwrap();
        let b = binding(2);
        svc.db.bind(&key, &json!(b).to_string()).unwrap();
        svc.report(2, b.started(Model::Luna)).unwrap();
        let mut plan = fixtures::plan();
        plan.tasks[0].key = "replacement".into();
        let before = svc.db.snapshot().unwrap();
        svc.db
            .apply(&Envelope {
                at: before.now,
                expected: Some(before.version),
                command: Command::Revise { issue: 1, plan },
                ..agree(3)
            })
            .unwrap();
        assert_eq!(
            svc.db.snapshot().unwrap().runs[&2].phase,
            RunPhase::Draining
        );
        let terminal = json!({"id":"thread","status":{"type":"idle"},"turns":[{"id":"turn","status":"completed","itemsView":"full","completedAt":40,"error":null,"items":[{"type":"agentMessage","phase":"final_answer","text":"obsolete"}]}]});
        let (socket, server) =
            codex::socket::tests::terminal_reads(vec![terminal.clone(), terminal]);
        svc.socket = Some(socket);
        svc.observe().unwrap();
        server.join().unwrap();
        let after = svc.db.snapshot().unwrap();
        assert!(after.runs[&2].stopped.is_some());
        assert_eq!(
            after.issues[&1].tasks["replacement"].status,
            Status::Assigned(3)
        );
        assert_eq!(after.claims().len(), 1);
        svc.db.verify_replay().unwrap();
    }

    #[test]
    fn early_rejection_retries_only_the_read_before_revoking_a_new_vm_channel() {
        for recover in [true, false] {
            let dir = tempdir().unwrap();
            let mut service = host(dir.path());
            let (key, _) = service.db.service_claim().unwrap().unwrap();
            let b = Binding::new(1, "new".into(), "turn1".into()).unwrap();
            let session = json!(b).to_string();
            service.db.bind(&key, &session).unwrap();
            service
                .report(1, b.started(service.db.snapshot().unwrap().runs[&1].model))
                .unwrap();
            let (mut lease, listener) = vm::Lease::reserve().unwrap();
            lease.bind(listener, session, dir.path().to_owned(), 1);
            service.vm_leases.insert(1, lease);
            let (socket, server) = codex::socket::tests::early_read(recover);
            service.socket = Some(socket);
            service.observe().unwrap();
            let state = service.db.snapshot().unwrap();
            assert_eq!(state.claims().len(), 1);
            let run = &state.runs[&1];
            assert_eq!(
                run.phase,
                if recover {
                    RunPhase::Running
                } else {
                    RunPhase::Unknown
                }
            );
            assert_eq!(service.vm_leases[&1].current(run), recover);
            server.join().unwrap();
        }
    }

    #[test]
    fn oversized_read_retains_claim_and_reconnect_serves_the_next_worker() {
        let dir = tempdir().unwrap();
        let mut service = host(dir.path());
        service
            .db
            .apply(&Envelope {
                at: now().unwrap(),
                ..agree(2)
            })
            .unwrap();
        for (n, thread) in [(1, "bad"), (2, "good")] {
            let (key, e) = service.db.service_claim().unwrap().unwrap();
            assert!(matches!(e,Effect::Launch{run,..} if run==n));
            let b = Binding::new(n, thread.into(), format!("turn{n}")).unwrap();
            service.db.bind(&key, &json!(b).to_string()).unwrap();
        }
        runtime::recover(&mut service.db, now().unwrap()).unwrap();
        for oversized in [true, false] {
            let (socket, server) = codex::socket::tests::peer_read(oversized);
            service.socket = Some(socket);
            service.observe().unwrap();
            server.join().unwrap();
            assert_eq!(service.socket.is_none(), oversized);
        }
        let state = service.db.snapshot().unwrap();
        assert_eq!(state.runs[&1].phase, RunPhase::Unknown);
        assert_eq!(state.runs[&2].phase, RunPhase::Running);
        assert_eq!(state.claims().len(), 2);
        assert!(!service.health.due("run/1", now().unwrap()));
        let page = service.db.failure_page(Some(0), 20).unwrap();
        assert!(page["records"]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| r["run"] == 1 && r["kind"] == "Unknown"));
        service.db.verify_replay().unwrap();
    }
    #[test]
    fn guarded_worker_claim_survives_crash_before_prompt_setup() {
        for finish_setup in [false, true] {
            let dir = tempdir().unwrap();
            let mut service = host(dir.path());
            let (key, _) = service.db.service_claim().unwrap().unwrap();
            let p = binding(1);
            service.db.bind(&key, &json!(p).to_string()).unwrap();
            service.report(1, p.started(Model::Sol)).unwrap();
            service
                .report(1, Report::Plan(crate::factory::fixtures::plan()))
                .unwrap();
            let (key, _) = service.db.guarded_claim(|| true).unwrap().unwrap();
            let state = service.db.snapshot().unwrap();
            assert_eq!(
                service.db.launch_stage(&state, 2).unwrap(),
                "BeforeTurnStart"
            );
            let marker = service.db.launch_evidence(&state, 2).unwrap().unwrap();
            assert!(service.db.arm_launch(&key, &marker.tag, "worker").is_err());
            assert!(service
                .db
                .bind(&key, &json!(binding(2)).to_string())
                .is_err());
            if finish_setup {
                let tag = service
                    .db
                    .prepare_launch(&state, 2, &key, "prompt")
                    .unwrap();
                assert_ne!(tag, marker.tag);
                assert!(!service.db.seal_unsent(&marker).unwrap());
                assert!(service
                    .db
                    .prepare_launch(&state, 2, &key, "different")
                    .is_err());
                service.db.arm_launch(&key, &tag, "worker").unwrap();
            }
            let agents = service.agents.clone();
            drop(service);
            let mut service = Service::open(
                &dir.path().join("factory.db"),
                policy(),
                agents,
                dir.path(),
                None,
                false,
            )
            .unwrap();
            service.observe().unwrap();
            let after = service.db.snapshot().unwrap();
            assert_eq!(after.claims().len(), usize::from(finish_setup));
            assert_eq!(after.runs.len(), 2);
            assert!(service.db.prepare_launch(&state, 2, &key, "late").is_err());
            assert!(service.db.binding(&key).unwrap().is_none());
            service.db.verify_replay().unwrap();
        }
    }
    #[test]
    fn send_boundary_survives_restart_and_never_infers_stop_from_missing_reads() {
        for armed in [false, true] {
            let dir = tempdir().unwrap();
            let mut service = host(dir.path());
            let (key, _) = service.db.service_claim().unwrap().unwrap();
            let state = service.db.snapshot().unwrap();
            let tag = service
                .db
                .prepare_launch(&state, 1, &key, "assignment")
                .unwrap();
            assert!(service
                .db
                .prepare_launch(&state, 1, &key, "assignment")
                .is_err());
            if armed {
                service.db.arm_launch(&key, &tag, "thread").unwrap();
                assert!(service.db.arm_launch(&key, &tag, "other").is_err());
            }
            assert_eq!(
                service.db.launch_stage(&state, 1).unwrap(),
                if armed {
                    "AwaitingMatchingTurn"
                } else {
                    "BeforeTurnStart"
                }
            );
            runtime::recover(&mut service.db, now().unwrap()).unwrap();
            service.observe().unwrap();
            let after = service.db.snapshot().unwrap();
            assert_eq!(after.claims().len(), usize::from(armed));
            if !armed {
                let Status::Backoff(until) = after.issues[&1].tasks["plan"].status else {
                    panic!("unsent planner stranded")
                };
                assert!(after.needs_tick(&policy(), until));
                assert!(service.db.arm_launch(&key, &tag, "thread").is_err());
                assert!(service
                    .db
                    .bind(&key, &json!(binding(1)).to_string())
                    .is_err());
            } else {
                let mut stale = after.clone();
                stale.runs.get_mut(&1).unwrap().revision += 1;
                assert!(service.db.launch_evidence(&stale, 1).unwrap().is_none());
                let msg = json!({"type":"userMessage","clientId":tag,"content":[{"type":"text","text":"assignment"}]});
                let t = json!({"id":"thread","turns":[{"id":"turn","items":[msg]}]});
                assert!(matched_turn(&t, "other", &hash(&"assignment")).is_none());
                assert!(matched_turn(&t, &tag, &hash(&"different")).is_none());
                let mut partial = t.clone();
                partial["turns"][0]["itemsView"] = json!("summary");
                for wrong in [
                    partial,
                    json!({"turns":[t["turns"][0],{"id":"new","items":[]}]}),
                    json!({"turns":[{"id":"another","items":[msg]},t["turns"][0]]}),
                    json!({"turns":[{"id":"turn","items":[msg,msg]}]}),
                    json!({}),
                    json!({"id":"thread","turns":[]}),
                    json!({"id":"thread","turns":[t["turns"][0],t["turns"][0]]}),
                ] {
                    assert!(matched_turn(&wrong, &tag, &hash(&"assignment")).is_none());
                }
                service.health.clear("run/1", now().unwrap()).unwrap();
                let mut changed = t.clone();
                changed["turns"][0]["id"] = json!("contradiction");
                let (socket, server) =
                    codex::socket::tests::terminal_reads(vec![t.clone(), changed]);
                service.socket = Some(socket);
                service.observe().unwrap();
                server.join().unwrap();
                assert!(service.bound(1).unwrap().is_none());
                assert_eq!(service.db.snapshot().unwrap().claims().len(), 1);
                service.health.clear("run/1", now().unwrap()).unwrap();
                let (socket, server) = codex::socket::tests::terminal_reads(vec![t.clone(), t]);
                service.socket = Some(socket);
                service.observe().unwrap();
                server.join().unwrap();
                assert_eq!(service.bound(1).unwrap(), Some(binding(1)));
                assert_eq!(service.db.snapshot().unwrap().claims().len(), 1);
            }
            service.db.verify_replay().unwrap();
        }
    }
    #[test]
    fn ambiguous_launch_retains_claim_until_binding_is_recovered() {
        let dir = tempdir().unwrap();
        let mut service = host(dir.path());
        assert_eq!(service.bound(1).unwrap(), None);
        service.observe().unwrap();
        let (key, _) = service.db.service_claim().unwrap().unwrap();
        assert_eq!(service.bound(1).unwrap(), None);
        runtime::recover(&mut service.db, now().unwrap()).unwrap();
        service.observe().unwrap();
        let state = service.db.snapshot().unwrap();
        assert_eq!(state.runs[&1].phase, RunPhase::Unknown);
        assert_eq!(state.claims().len(), 1);
        let expected = binding(1);
        service.db.bind(&key, &json!(expected).to_string()).unwrap();
        assert_eq!(service.bound(1).unwrap(), Some(expected.clone()));
        service.observe().unwrap();
        let state = service.db.snapshot().unwrap();
        let run = &state.runs[&1];
        assert_eq!(run.phase, RunPhase::Running);
        assert_eq!(
            Binding::restore(run.session.as_deref().unwrap()).unwrap(),
            expected
        );
        assert_eq!(state.claims().len(), 1);
    }

    #[test]
    fn session_bound_to_a_different_generation_fails_closed() {
        let dir = tempdir().unwrap();
        let mut service = host(dir.path());
        let (key, _) = service.db.service_claim().unwrap().unwrap();
        service
            .db
            .bind(&key, &json!(binding(2)).to_string())
            .unwrap();
        assert_eq!(
            service.bound(1).unwrap_err(),
            "operation bound to another generation"
        );
        assert_eq!(service.db.snapshot().unwrap().claims().len(), 1);
    }

    #[test]
    fn operation_binding_and_running_session_must_agree() {
        let dir = tempdir().unwrap();
        let mut service = host(dir.path());
        let (key, _) = service.db.service_claim().unwrap().unwrap();
        service
            .db
            .bind(&key, &json!(binding(1)).to_string())
            .unwrap();
        let other = Binding::new(1, "thread".into(), "other".into()).unwrap();
        service.report(1, other.started(Model::Sol)).unwrap();
        assert_eq!(
            service.observe().unwrap_err(),
            "session binding does not match launch"
        );
        assert_eq!(service.db.snapshot().unwrap().claims().len(), 1);
    }

    #[test]
    fn draining_a_never_sent_launch_can_retire_the_claim() {
        let dir = tempdir().unwrap();
        let mut service = host(dir.path());
        let state = service.db.snapshot().unwrap();
        let input = Envelope {
            at: state.now,
            expected: Some(state.version),
            command: Command::Cancel(1),
            ..agree(2)
        };
        service.db.apply(&input).unwrap();
        service.observe().unwrap();
        let state = service.db.snapshot().unwrap();
        assert_eq!(state.issues[&1].phase, Phase::Cancelled);
        assert!(state.claims().is_empty());
    }

    #[test]
    fn active_approval_and_input_flags_notify_once_until_clear() {
        let root = tempdir().unwrap();
        let mut service = host(root.path());
        let (key, _) = service.db.service_claim().unwrap().unwrap();
        service
            .db
            .bind(&key, &json!(binding(1)).to_string())
            .unwrap();
        runtime::recover(&mut service.db, now().unwrap()).unwrap();
        let (socket, server) = codex::socket::tests::input_waits();
        service.socket = Some(socket);
        for waiting in [true, true, false] {
            service.observe().unwrap();
            let s = service.db.snapshot().unwrap();
            assert_eq!(s.attention.contains(&1), waiting);
            assert_eq!(s.claims().len(), 1);
        }
        server.join().unwrap();
        assert_eq!(
            service
                .db
                .events(0, 100)
                .unwrap()
                .iter()
                .filter(|e| e.summary.contains("awaiting input"))
                .count(),
            1
        );
        service.db.verify_replay().unwrap();
    }

    #[test]
    fn questions_require_opt_in_and_a_bounded_single_line() {
        let text = |reason: &str| json!({"outcome":"blocked","reason":reason}).to_string();
        assert_eq!(
            foreman_question(&text("DOT: Need guidance?")).as_deref(),
            Some("Need guidance?")
        );
        let full = "é".repeat(65536);
        assert_eq!(foreman_question(&text(&format!("DOT: {full}"))), Some(full));
        for reason in [
            "ordinary diagnostic",
            "DOT: ",
            "DOT: a\nb",
            &format!("DOT: {}", "a".repeat(codex::BLOCKER_BYTES + 1)),
        ] {
            assert!(foreman_question(&text(reason)).is_none());
        }
        assert!(foreman_question(r#"{"outcome":"submitted","reason":"DOT: test"}"#).is_none());
    }
}
