use super::*;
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
        for (&run, attempt) in state.runs.iter().filter(|(_, r)| r.stopped.is_none()) {
            if attempt.phase == RunPhase::Launching {
                continue;
            }
            let Some(binding) = self.bound(run)? else {
                if attempt.phase == RunPhase::Draining && self.db.launch_key(run)?.is_none() {
                    self.report(run, Report::Cancelled)?;
                } else if state.recovering.contains(&run) {
                    self.report(run, Report::Unknown)?;
                }
                continue;
            };
            match &attempt.session {
                None => self.report(run, binding.started(attempt.model))?,
                Some(session) if Binding::restore(session)? != binding => {
                    return Err("session binding does not match launch".into())
                }
                Some(_) => {}
            }
            // The exclusive App Server owns turns on this connection. Verify
            // idle and tool quiescence before fetching the result separately.
            let Some(client) = self.socket.as_mut() else {
                break;
            };
            let read = client.read(binding.thread()).and_then(|t| {
                if stopped(&t, &binding) {
                    client.read(binding.thread()).map(|after| (after, true))
                } else {
                    Ok((t, false))
                }
            });
            self.events()?;
            let (snapshot, previously_idle) = match read {
                Ok(t) => t,
                Err(e) => {
                    eprintln!("Codex read failed for {run}: {e}");
                    // An early thread/read can race creation of the transcript.
                    // A correlated RPC rejection leaves the subscription intact.
                    // Reconnecting here would discard completion and usage events.
                    if e != codex::socket::RPC_REJECTED {
                        self.disconnect()?;
                    }
                    if attempt.phase == RunPhase::Running || state.recovering.contains(&run) {
                        self.report(run, Report::Unknown)?;
                    }
                    continue;
                }
            };
            if let Some(history) = activity::history_with_tools(&snapshot, &binding) {
                self.db.restore_activity(&binding, &history.reading)?;
                self.activity_items
                    .entry(run)
                    .or_default()
                    .merge(&history.tools);
            }
            let signal = codex::snapshot::terminal(&snapshot, binding.thread(), binding.turn());
            let turn = snapshot["turns"]
                .as_array()
                .and_then(|ts| ts.last())
                .unwrap_or(&Value::Null);
            let matches = turn["id"] == binding.turn();
            let draining = attempt.phase == RunPhase::Draining;
            let confirmed = previously_idle && stopped(&snapshot, &binding);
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
                let model = role.map_or("unavailable", |r| self.agents.roles[&r].model.as_str());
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
                Err(Signal::Running | Signal::Attention(_)) => {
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
                    let outcome = if kind == Kind::Planning {
                        planner::resolve(text, &self.agents, issue, &self.policy)
                    } else if matches!(kind, Kind::Check | Kind::Review) {
                        let assigned = self.db.assigned_head(run)?;
                        let result = if issue.intent.artifact.is_some() && assigned == issue.head {
                            self.artifact_report(run, text, &assigned)
                        } else {
                            planner::evidence(text, &assigned).report(Ownership::Stopped)
                        };
                        if result == Report::Submitted && assigned != issue.head {
                            Report::Transient
                        } else {
                            result
                        }
                    } else {
                        codex::snapshot::answer(text).report(Ownership::Stopped)
                    };
                    if matches!(outcome, Report::Blocked(_)) {
                        if let Some(question) = foreman_question(text) {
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
            if report == Report::Unknown
                && matches!(attempt.phase, RunPhase::Unknown | RunPhase::Draining)
                && !state.recovering.contains(&run)
            {
                continue;
            }
            self.report(run, report)?;
        }
        Ok(())
    }
}

// App Server is the execution authority for this local deployment. Reject
// outstanding tools and delegated agents even when a turn appears idle.
fn quiet(turn: &Value) -> bool {
    turn.get("itemsView").is_none_or(|v| v == "full")
        && turn["items"].as_array().is_some_and(|items| {
            items.iter().all(|i| match i["type"].as_str() {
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

fn stopped(snapshot: &Value, binding: &Binding) -> bool {
    let Some((turn, prior)) = snapshot["turns"]
        .as_array()
        .and_then(|turns| turns.split_last())
    else {
        return false;
    };
    snapshot["id"] == binding.thread()
        && snapshot["status"]["type"] == "idle"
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
    fn stopped_requires_idle_matching_latest_turn_and_quiescence() {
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
        let agents = Agents {
            roles: BTreeMap::from([(Role::Planner, planner)]),
            repo: "owner/demo".into(),
            base: "main".into(),
            endpoint: "ws://127.0.0.1:1".into(),
            digest: "fixture".into(),
        };
        let mut host = Service::open(&db, p, agents, root, None, false).unwrap();
        let input = Envelope {
            at: now().unwrap(),
            ..agree(1)
        };
        host.db.apply(&input).unwrap();
        host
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
    fn history_restores_activity_facts_but_not_reconnect_coverage() {
        let dir = tempdir().unwrap();
        let mut service = host(dir.path());
        let (socket, server) = codex::socket::tests::activity_assignment();
        service.socket = Some(socket);
        service.step().unwrap();
        server.join().unwrap();

        let (state, facts) = service.db.activity_view().unwrap();
        assert_eq!(state.runs[&1].phase, RunPhase::Running);
        let observed = &facts[&1];
        assert_eq!(observed.turn_started_at_ms, Some(1_000_000));
        assert_eq!(observed.last_activity_at_ms, Some(1_000_300));
        assert_eq!(observed.tool_running, Some(true));
        assert!(observed.covered);

        let binding = service.bound(1).unwrap().unwrap();
        service.disconnect().unwrap();
        let (_, facts) = service.db.activity_view().unwrap();
        assert_eq!(facts[&1].tool_running, None);
        assert!(!facts[&1].covered);

        let history = json!({"id":"task","status":{"type":"active","activeFlags":[]},
        "turns":[{"id":"activity-turn","status":"inProgress","startedAt":1000,
            "itemsView":"full","items":[
                {"id":"first-tool","type":"commandExecution","status":"completed",
                    "startedAtMs":1000100,"completedAtMs":1000300},
                {"id":"second-tool","type":"mcpToolCall","status":"inProgress",
                    "startedAtMs":1000200,"completedAtMs":null}
            ]}]});
        let (socket, server) = codex::socket::tests::activity_history_replay(history);
        service.socket = Some(socket);
        service.observe().unwrap();
        server.join().unwrap();
        assert_eq!(service.bound(1).unwrap().unwrap(), binding);
        let (_, facts) = service.db.activity_view().unwrap();
        assert_eq!(facts[&1].last_activity_at_ms, Some(1_000_300));
        assert_eq!(facts[&1].tool_running, None);
        assert!(!facts[&1].covered);

        service
            .observe_activity_event(&json!({"method":"item/started","params":{
                "threadId":"task","turnId":"activity-turn","startedAtMs":1000400,
                "item":{"id":"new-item","type":"commandExecution"}}}))
            .unwrap();
        let (_, facts) = service.db.activity_view().unwrap();
        assert_eq!(facts[&1].last_activity_at_ms, Some(1_000_400));
        assert_eq!(facts[&1].tool_running, Some(true));
        assert!(facts[&1].covered);

        service
            .observe_activity_event(&json!({"method":"turn/completed","params":{
                "threadId":"task","turn":{"id":"activity-turn","completedAt":1001}}}))
            .unwrap();
        let (_, facts) = service.db.activity_view().unwrap();
        assert_eq!(facts[&1].tool_running, Some(false));
        assert!(!service.activity_items.contains_key(&1));
    }

    #[test]
    fn overlapping_tool_completions_preserve_running_state_from_events() {
        let dir = tempdir().unwrap();
        let mut service = host(dir.path());
        let (socket, server, _) = codex::socket::tests::activity_assignment_fixture(true, false);
        service.socket = Some(socket);
        service.step().unwrap();
        server.join().unwrap();

        let (_, facts) = service.db.activity_view().unwrap();
        assert_eq!(facts[&1].last_activity_at_ms, Some(1_000_300));
        assert_eq!(facts[&1].tool_running, Some(true));
        assert!(facts[&1].covered);
        let safe = serde_json::to_string(&facts).unwrap();
        assert!(!safe.contains("first-tool"));
        assert!(!safe.contains("second-tool"));
    }

    #[test]
    fn activity_telemetry_does_not_change_claims_outbox_or_dispatch_count() {
        let temp = tempdir().unwrap();
        let exercise = |name: &str, with_activity: bool| {
            let root = temp.path().join(name);
            std::fs::create_dir(&root).unwrap();
            let mut service = host(&root);
            let (socket, server, dispatches) =
                codex::socket::tests::activity_assignment_fixture(with_activity, true);
            service.socket = Some(socket);
            service.step().unwrap();
            server.join().unwrap();
            let state = service.db.snapshot().unwrap();
            let (_, facts) = service.db.activity_view().unwrap();
            (
                state.claims(),
                state.pending,
                service.db.service_outstanding().unwrap(),
                facts[&1].clone(),
                dispatches.load(std::sync::atomic::Ordering::Relaxed),
            )
        };
        let with_activity = exercise("with-activity", true);
        let without_activity = exercise("without-activity", false);
        assert_eq!(with_activity.0, without_activity.0);
        assert_eq!(with_activity.1, without_activity.1);
        assert_eq!(with_activity.2, without_activity.2);
        assert_eq!(with_activity.4, 2);
        assert_eq!(without_activity.4, 2);
        assert_eq!(with_activity.3.last_activity_at_ms, Some(1_000_300));
        assert_eq!(with_activity.3.tool_running, Some(true));
        assert_eq!(without_activity.3.last_activity_at_ms, None);
        assert_eq!(without_activity.3.tool_running, Some(false));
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
