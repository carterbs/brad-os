//! Explicit projections keep provider identities, raw receipts and diagnostics local.
use dev_cli::factory::{
    codex::Binding,
    meter,
    store::{Activity, ActivityProgress, Store},
    Action, NextAction, Phase, RunPhase, Snapshot, Status,
};
use serde::{de::DeserializeOwned, Deserialize};
use serde_json::{json, Value};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Empty {}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct IssueArgs {
    issue: u64,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ArtifactArgs {
    issue: u64,
    run: u64,
    #[serde(default)]
    offset: u64,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Page {
    after: u64,
    limit: u32,
}

fn parse<T: DeserializeOwned>(args: Value) -> Result<T, String> {
    if !args.is_object() {
        return Err("expected object arguments".into());
    }
    serde_json::from_value(args).map_err(|_| "invalid arguments".into())
}

// Only identifiers and scheduler decisions belong here. In particular a
// waiting consumer must never reveal a producer's proof or artifact format.
fn issue_actions(steps: Vec<NextAction>, issue: u64, foreman: bool) -> Vec<Value> {
    let public = |edge: &dev_cli::factory::ExternalInput| json!({"issue":edge.issue,"revision":edge.revision,"task":edge.task});
    steps
        .into_iter()
        .filter(|step| step.issue == issue)
        .map(|step| {
            let action = match &step.action {
                Action::WaitForInput(edge) if !foreman => json!({"WaitForInput":public(edge)}),
                Action::Replan(edge) if !foreman => json!({"Replan":public(edge)}),
                action => json!(action),
            };
            json!({"issue":issue,"revision":step.revision,"task":step.task,
            "generation":step.generation,"action":action})
        })
        .collect()
}

fn summary(state: &Snapshot, id: u64) -> Value {
    let i = &state.issues[&id];
    let phase = match &i.phase {
        Phase::Blocked(_) => json!("Blocked"),
        other => json!(other),
    };
    json!({"issue":id,"outcome":i.intent.outcome,"phase":phase,"priority":i.priority,
        "revision":i.revision,"head":i.head,"pr":i.pr,"paused":state.paused.contains(&id)})
}

#[cfg(test)]
#[test]
fn privileged_questions_keep_decisions_separate_from_provider_errors() {
    for (q, expected) in [
        ("PREREQUISITE: importer", "Prerequisite"),
        (
            "Assessment requires review: INTENT_CONFLICT: choose",
            "IntentConflict",
        ),
        ("Provider safety flag: stopped", "ProviderSafety"),
        ("Some other failure", "Provider"),
    ] {
        let mut row = json!({"category":"Provider"});
        attach_question(&mut row, q);
        assert_eq!(row["question"], q);
        assert_eq!(row["category"], expected);
        assert_eq!(
            row["decision"]["owner"] == "foreman",
            matches!(expected, "Prerequisite" | "IntentConflict")
        );
    }
}

/// Only registered foreman readers can see the worker's full question.
pub(super) fn attach_question(row: &mut Value, question: &str) {
    row["question"] = json!(question);
    if let Some(kind) = dev_cli::factory::service::decision_kind(question) {
        let (category, action) = if kind == "missing_prerequisite" {
            ("Prerequisite","Decide whether to plan the prerequisite. Obtain owner approval before expanding scope.")
        } else {
            (
                "IntentConflict",
                "Choose which conflicting behavior to retain.",
            )
        };
        row["category"] = json!(category);
        row["decision"] = json!({"owner":"foreman","action":action,"status":"pending"});
    } else if question.starts_with("Provider safety flag:") {
        row["category"] = json!("ProviderSafety");
    }
}

fn blockers(state: &Snapshot, incident: bool, db: &Store, foreman: bool) -> Value {
    let recovery = foreman.then_some(db);
    let mut rows = Vec::new();
    if incident {
        rows.push(json!({"kind":"Quarantined"}));
    }
    for (&id, i) in &state.issues {
        if matches!(
            i.phase,
            Phase::Cancelled | Phase::Merged(_) | Phase::Verified
        ) {
            continue;
        }
        if state.paused.contains(&id) {
            rows.push(json!({"issue":id,"kind":"Paused"}));
        }
        if let Phase::Blocked(reason) = &i.phase {
            let category = if reason == "PR closed without merge" {
                "PullRequest"
            } else if reason.starts_with(dev_cli::factory::service::CONFLICT_SCOPE) {
                "ConflictScope"
            } else {
                "Plan"
            };
            rows.push(json!({"issue":id,"kind":"Blocked","category":category}));
        }
        for (key, task) in &i.tasks {
            if let Status::Blocked(reason) = &task.status {
                let category = match reason.as_str() {
                    "retry budget exhausted" | "retry deadline overflow" => "Retry",
                    "unverified runtime identity" | "role policy mismatch" => "Runtime",
                    "invalid plan" => "Plan",
                    "worker cancelled" => "Cancellation",
                    "Provider safety flag" => "ProviderSafety",
                    "Missing prerequisite" => "Prerequisite",
                    "Conflicting intent" => "IntentConflict",
                    _ if task.repairs > 0 => "Repair",
                    _ => "Provider",
                };
                let mut row = json!({"issue":id,"task":key,"kind":"Blocked","run":task.last,"category":category});
                if let (Some(db), Some(run)) = (recovery, task.last) {
                    let mode = state.stopped_recovery(id, key, run).filter(|mode| {
                        !incident
                            && (*mode != "retry_once"
                                || db.check_retry_launch(state, run, &i.head).is_ok())
                    });
                    row["recovery"] = json!(mode.unwrap_or("inspect"));
                }
                if task
                    .last
                    .is_some_and(|n| dev_cli::factory::service::stopped_after_redo(state, n))
                {
                    row["stopped_after_redo"] = json!(true);
                    row["attention"] = json!("Foreman review required before repeating work.");
                }
                rows.push(row);
            }
        }
    }
    for (run, r) in &state.runs {
        if state.attention.contains(run) {
            rows.push(json!({"issue":r.issue,"task":r.key,"run":run,"kind":"AwaitingInput"}));
        }
        if state.recovering.contains(run) {
            rows.push(json!({"issue":r.issue,"task":r.key,"run":run,"kind":"Recovering"}));
        }
        if matches!(
            r.phase,
            RunPhase::Unknown | RunPhase::Escalated | RunPhase::Draining
        ) {
            let mut row = json!({"issue":r.issue,"task":r.key,"run":run,"kind":r.phase});
            if r.session.is_none() {
                if let Ok(Some(key)) = db.launch_key(*run) {
                    if matches!(db.binding(&key), Ok(None)) {
                        row["ownership"] = json!("Unbound");
                        row["launch_stage"] =
                            json!(db.launch_stage(state, *run).unwrap_or("Unavailable"));
                        row["revision"] = json!(r.revision);
                        row["slot"] = json!(r.slot);
                        row["operation"] = json!(key);
                        row["source_head"] = json!(db.assigned_head(*run).ok());
                        let host_pr = state.assigned_sources.contains_key(run)
                            && state.issues[&r.issue].tasks.get(&r.key).is_some_and(|t| {
                                t.spec.kind == dev_cli::factory::Kind::Integration
                            });
                        row["question"] = if host_pr {
                            json!("Slot reserved for host delivery. Check the exact issue PR, source head and base. Only a sealed unsent operation may retry. Never repeat a write on timeout.")
                        } else {
                            json!("Slot reserved. Sent launch has no authenticated turn binding. Require two matching provider reads of the original client ID and assignment, or sealed proof that turn/start was never sent. Unverified launches lack a matching send record. Never relaunch on timeout. Review publication after two terminal reads with no active tools.")
                        };
                    }
                }
            }
            if r.phase == RunPhase::Escalated && row["question"].is_null() {
                row["question"]=json!("Slot reserved. Verify the launch binding and provider turn before any replacement.");
            }
            rows.push(row);
        }
    }
    json!({"blockers":rows})
}

fn usage(state: &Snapshot, filter: Option<u64>) -> Result<Value, String> {
    let mut report = meter::report(state);
    if let Some(id) = filter {
        if !state.issues.contains_key(&id) {
            return Err("unknown issue".into());
        }
        let key = id.to_string();
        let issue = report["issues"][&key].take();
        report["totals"] = issue["totals"].clone();
        report["issues"] = json!({(key):issue});
    }
    // Only aggregate counters leave the host. Thread and turn IDs stay local.
    for issue in report["issues"].as_object_mut().unwrap().values_mut() {
        for task in issue["tasks"].as_object_mut().unwrap().values_mut() {
            for run in task["runs"].as_object_mut().unwrap().values_mut() {
                run.as_object_mut().unwrap().remove("turns");
            }
        }
    }
    Ok(report)
}

fn activity_status(
    state: &Snapshot,
    run: u64,
    activity: Option<&Activity>,
    now_ms: u64,
) -> &'static str {
    let attempt = &state.runs[&run];
    if attempt.stopped.is_some() || matches!(attempt.phase, RunPhase::Stopped(_)) {
        return "terminal";
    }
    if matches!(attempt.phase, RunPhase::Launching) && attempt.session.is_none() {
        return "queued";
    }
    let binding_is_current = attempt
        .session
        .as_deref()
        .and_then(|session| Binding::restore(session).ok())
        .is_some_and(|binding| binding.run() == run);
    if matches!(
        attempt.phase,
        RunPhase::Unknown | RunPhase::Escalated | RunPhase::Draining
    ) || state.recovering.contains(&run)
        || attempt.quarantine.is_some()
        || !binding_is_current
    {
        return "unverified_ownership";
    }
    if state.attention.contains(&run) {
        return "awaiting_input";
    }
    match activity.map_or(ActivityProgress::Unknown, |facts| facts.progress(now_ms)) {
        ActivityProgress::Productive => "productive",
        ActivityProgress::Quiet => "quiet",
        ActivityProgress::Stalled => "stalled",
        ActivityProgress::Unknown => "unknown",
    }
}

fn activity_view(db: &Store, now_ms: u64) -> Result<Value, String> {
    let (state, facts) = db
        .activity_view()
        .map_err(|_| "cannot read worker activity")?;
    let mut counts = serde_json::Map::new();
    for name in [
        "productive",
        "quiet",
        "stalled",
        "unknown",
        "queued",
        "awaiting_input",
        "terminal",
        "unverified_ownership",
    ] {
        counts.insert(name.into(), json!(0));
    }
    let mut runs = Vec::with_capacity(state.runs.len());
    for (&run, attempt) in &state.runs {
        let activity = facts.get(&run);
        let status = activity_status(&state, run, activity, now_ms);
        let count = counts.get_mut(status).expect("known activity status");
        *count = json!(count.as_u64().unwrap_or(0) + 1);
        runs.push(json!({
            "issue":attempt.issue,
            "task":attempt.key,
            "run":run,
            "status":status,
            "last_activity_at_ms":activity.and_then(|value| value.last_activity_at_ms),
            "tool_running":activity.and_then(|value| value.tool_running),
        }));
    }
    Ok(json!({"runs":runs,"counts":counts,"version":state.version}))
}

fn public_event(text: &str) -> &str {
    // Truncate at the earliest diagnostic boundary, regardless of any
    // additional delimiters supplied inside an untrusted reason.
    let safe = [" blocked: ", " invalid plan ", " held: ", " resolved: "]
        .into_iter()
        .filter_map(|delimiter| {
            text.find(delimiter)
                .map(|i| i + delimiter.trim_end_matches([':', ' ']).len())
        })
        .min()
        .map_or(text, |end| &text[..end]);
    let id = |s: &str| s.parse::<u64>().is_ok();
    let key = |s: &str| {
        !s.is_empty()
            && s.len() <= 128
            && s.bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'-' | b'_'))
    };
    // Do not forward new event formats until their public fields are reviewed.
    match safe.split(' ').take(8).collect::<Vec<_>>().as_slice() {
        ["issue", n, "agreed" | "merged" | "held" | "resolved"]
        | ["issue", n, "plan", "accepted"]
        | ["issue", n, "evidence", "verified"]
        | ["issue", n, "intent", "amended"]
        | ["issue", n, "cancellation", "requested"]
        | ["run", n, "blocked" | "integrated" | "quarantined"]
        | ["Dot:", "run", n, "ownership", "escalated"]
        | ["run", n, "ownership", "unknown"]
        | ["Dot:", "run", n, "awaiting", "input"]
        | ["Dot:", "run", n, "attention", "cleared"]
        | ["Dot:", "issue", n, "invalid", "plan"]
        | ["Dot:", "issue", n, "PR", "closed"]
            if id(n) =>
        {
            safe
        }
        ["Dot:", "issue", n, "task", k, "repair", "limit"] if id(n) && key(k) => safe,
        ["proposal", k, "submitted"] if key(k) => safe,
        ["Dot:", "reconcile", ..] => "Dot: reconciliation required",
        ["Dot:", "factory", "invariant", "violation,", "dispatch", "quarantined"] => safe,
        [kind @ ("release.failed" | "release.available" | "release.started"), ..] => kind,
        _ => "factory event",
    }
}

pub fn read(db: &Store, name: &str, args: Value) -> Result<Value, String> {
    scoped(db, name, args, false)
}

pub fn scoped(db: &Store, name: &str, args: Value, foreman: bool) -> Result<Value, String> {
    if name == "needs_attention" {
        let _: Empty = parse(args)?;
        return db
            .needs_attention()
            .map(Value::Bool)
            .map_err(|_| "cannot check factory attention".into());
    }
    let state = db.snapshot().map_err(|_| "cannot read factory snapshot")?;
    let mut result = match name {
        "get_issue" => {
            let IssueArgs { issue } = parse(args)?;
            let i = state.issues.get(&issue).ok_or("unknown issue")?;
            let mut detail = summary(&state, issue);
            detail["intent"] = json!(i.intent);
            if !foreman {
                detail["intent"].as_object_mut().unwrap().remove("artifact");
            }
            detail["digest"] = json!(i.digest);
            let mut tasks = json!({});
            for (key, t) in &i.tasks {
                let status = match &t.status {
                    Status::Blocked(_) => json!("Blocked"),
                    other => json!(other),
                };
                tasks[key] = json!({"kind":t.spec.kind,"objective":t.spec.objective,"deps":t.spec.deps,
                    "model":t.spec.model,"effort":t.spec.effort,"run":t.last,"status":status,"retries":t.retries,"repairs":t.repairs});
            }
            detail["tasks"] = tasks;
            detail["routing"] = json!(i.routing);
            // Filter before serialization. The protocol also enforces its
            // normal frame limit on the complete issue response.
            detail["next_actions"] =
                Value::Array(issue_actions(db.next_actions(&state), issue, foreman));
            if foreman {
                detail["artifacts"] = if i.intent.artifact.is_some() && i.phase == Phase::Verified {
                    let artifacts = db
                        .artifacts(issue)
                        .map_err(|_| "cannot read artifact metadata")?;
                    // The store reads artifact metadata in a second transaction.
                    if artifacts
                        .iter()
                        .any(|m| m["revision"] != i.revision || m["head"] != i.head)
                    {
                        return Err("artifact changed, refresh issue".into());
                    }
                    json!(artifacts)
                } else {
                    json!([])
                };
            }
            detail
        }
        "get_artifact" if foreman => {
            let ArtifactArgs { issue, run, offset } = parse(args)?;
            db.artifact(issue, run, offset)
                .map_err(|_| "artifact unavailable")?
        }
        "get_activity" if foreman => {
            let _: Empty = parse(args)?;
            let now_ms = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_err(|_| "cannot classify worker activity")?
                .as_millis();
            let now_ms = u64::try_from(now_ms).map_err(|_| "cannot classify worker activity")?;
            return activity_view(db, now_ms);
        }
        "list_issues" => {
            let _: Empty = parse(args)?;
            json!({"issues":state.issues.keys().map(|id|summary(&state,*id)).collect::<Vec<_>>(),
                "proposals":state.proposals,"links":state.links})
        }
        "get_blockers" => {
            let _: Empty = parse(args)?;
            blockers(
                &state,
                db.incident()
                    .map_err(|_| "cannot read incident status")?
                    .is_some(),
                db,
                foreman,
            )
        }
        "get_usage" => {
            let filter = if args.get("issue").is_some() {
                Some(parse::<IssueArgs>(args)?.issue)
            } else {
                let _: Empty = parse(args)?;
                None
            };
            let mut report = usage(&state, filter)?;
            report["delivery"] = db
                .delivery_metrics(state.version, filter)
                .map_err(|_| "cannot read delivery metrics")?;
            report
        }
        "list_events" => {
            let Page { after, limit } = parse(args)?;
            if !(1..=100).contains(&limit) {
                return Err("invalid page".into());
            }
            let mut events = db
                .events(after.min(i64::MAX as u64), limit)
                .map_err(|_| "cannot read factory events")?;
            // A writer may have advanced after the snapshot read. Leave those
            // events for the next call without moving the cursor past them.
            events.retain(|e| e.revision <= state.version);
            for e in &mut events {
                e.summary = public_event(&e.summary).into();
            }
            let next = events.last().map_or(after, |e| e.sequence);
            json!({"events":events,"next_after":next})
        }
        _ => return Err("unknown read tool".into()),
    };
    result["version"] = json!(state.version);
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use dev_cli::factory::{
        hash,
        store::{ActivityKind, ActivityReading, QUIET_AFTER_MS},
        Actor, Command, Envelope, Intent, Model, Report,
    };
    fn db() -> Store {
        Store::open(
            std::path::Path::new(":memory:"),
            serde_json::from_str(include_str!(
                "../../../tools/dev-cli/factory-policy.example.json"
            ))
            .unwrap(),
        )
        .unwrap()
    }
    fn send(db: &mut Store, actor: Actor, command: Command) {
        let v = db.snapshot().unwrap().version;
        db.apply(&Envelope {
            source: "test".into(),
            id: v.to_string(),
            expected: Some(v),
            actor,
            schema: 1,
            at: v,
            command,
        })
        .unwrap();
    }

    fn accept(db: &mut Store, issue: u64) {
        let intent = Intent {
            artifact: None,
            outcome: "Read activity".into(),
            constraints: "No provider data".into(),
            criteria: ["Keep worker ownership".into()].into(),
        };
        send(
            db,
            Actor::Dot,
            Command::Agree {
                routing: Default::default(),
                issue,
                digest: hash(&intent),
                intent,
                decision: format!("activity-{issue}"),
                priority: 1,
                head: "main".into(),
                proposal: None,
            },
        );
    }

    fn launch(db: &mut Store) -> Binding {
        db.service_init("read-activity-test").unwrap();
        accept(db, 1);
        let (key, effect) = db.service_claim().unwrap().unwrap();
        assert!(matches!(
            effect,
            dev_cli::factory::Effect::Launch { run: 1, .. }
        ));
        let binding = Binding::new(1, "private-thread".into(), "private-turn".into()).unwrap();
        let session = serde_json::to_string(&binding).unwrap();
        db.bind(&key, &session).unwrap();
        send(
            db,
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Started {
                    session,
                    model: Model::Sol,
                },
            },
        );
        binding
    }

    #[test]
    fn foreman_activity_read_shows_productive_stalled_recovery_and_unknown_privately() {
        let mut db = db();
        let binding = launch(&mut db);
        let start = 1_000_000;
        db.start_activity(&binding, start, true).unwrap();
        let initial = activity_view(&db, start + 1).unwrap();
        assert_eq!(initial["runs"][0]["status"], "productive");
        assert_eq!(initial["runs"][0]["last_activity_at_ms"], Value::Null);
        assert_eq!(initial["runs"][0]["tool_running"], false);
        assert_eq!(initial["counts"]["productive"], 1);

        db.observe_activity(&binding, start + 1_000, ActivityKind::ToolStarted)
            .unwrap();
        let quiet = activity_view(&db, start + 1_000 + QUIET_AFTER_MS).unwrap();
        assert_eq!(quiet["runs"][0]["status"], "quiet");
        assert_eq!(quiet["runs"][0]["tool_running"], true);
        let stalled = activity_view(&db, start + 1_000 + 10 * 60 * 1000).unwrap();
        assert_eq!(stalled["runs"][0]["status"], "stalled");
        assert_eq!(stalled["runs"][0]["tool_running"], true);
        assert_eq!(stalled["counts"]["stalled"], 1);

        let resumed_at = start + 1_000 + 10 * 60 * 1000;
        db.observe_activity(&binding, resumed_at, ActivityKind::ToolCompleted)
            .unwrap();
        let resumed = activity_view(&db, resumed_at).unwrap();
        assert_eq!(resumed["runs"][0]["status"], "productive");
        assert_eq!(resumed["runs"][0]["tool_running"], Value::Null);
        db.restore_activity(
            &binding,
            &ActivityReading {
                turn_started_at_ms: Some(start),
                last_activity_at_ms: Some(resumed_at),
                tool_state_at_ms: Some(resumed_at),
                tool_running: Some(false),
            },
        )
        .unwrap();
        assert_eq!(
            activity_view(&db, resumed_at).unwrap()["runs"][0]["tool_running"],
            false
        );

        db.lose_activity_coverage(&binding).unwrap();
        let unknown = activity_view(&db, resumed_at + 20 * 60 * 1000).unwrap();
        assert_eq!(unknown["runs"][0]["status"], "unknown");
        assert_eq!(unknown["runs"][0]["tool_running"], Value::Null);
        assert_eq!(unknown["counts"]["unknown"], 1);
        let text = unknown.to_string();
        assert!(!text.contains("private-thread"));
        assert!(!text.contains("private-turn"));
        assert!(!text.contains("private-item"));
        assert!(scoped(&db, "get_activity", json!({}), false).is_err());
        assert!(scoped(&db, "get_activity", json!({"run":1}), true).is_err());
    }

    #[test]
    fn activity_view_preserves_queued_waiting_terminal_and_unverified_states() {
        let mut db = db();
        db.service_init("read-activity-test").unwrap();
        accept(&mut db, 1);
        db.service_claim().unwrap().unwrap();
        assert_eq!(
            activity_view(&db, 1).unwrap()["runs"][0]["status"],
            "queued"
        );

        let binding = Binding::new(1, "private-thread".into(), "private-turn".into()).unwrap();
        let session = serde_json::to_string(&binding).unwrap();
        let key = db
            .service_outstanding()
            .unwrap()
            .into_iter()
            .find(|(_, effect)| matches!(effect, dev_cli::factory::Effect::Launch { run: 1, .. }))
            .unwrap()
            .0;
        db.bind(&key, &session).unwrap();
        send(
            &mut db,
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Started {
                    session,
                    model: Model::Sol,
                },
            },
        );
        send(
            &mut db,
            Actor::Provider,
            Command::Attention {
                run: 1,
                waiting: true,
            },
        );
        assert_eq!(
            activity_view(&db, 1).unwrap()["runs"][0]["status"],
            "awaiting_input"
        );
        send(
            &mut db,
            Actor::Provider,
            Command::Attention {
                run: 1,
                waiting: false,
            },
        );
        send(
            &mut db,
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Unknown,
            },
        );
        assert_eq!(
            activity_view(&db, 1).unwrap()["runs"][0]["status"],
            "unverified_ownership"
        );
        let mut snapshot = db.snapshot().unwrap();
        snapshot.attention.insert(1);
        assert_eq!(
            activity_status(&snapshot, 1, None, 1),
            "unverified_ownership"
        );
        snapshot.attention.clear();
        snapshot.runs.get_mut(&1).unwrap().phase = RunPhase::Escalated;
        let recent = Activity {
            turn_started_at_ms: Some(1),
            last_activity_at_ms: None,
            tool_running: Some(false),
            covered: true,
        };
        assert_eq!(
            activity_status(&snapshot, 1, Some(&recent), 1),
            "unverified_ownership"
        );
        send(&mut db, Actor::Dot, Command::Cancel(1));
        send(
            &mut db,
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Cancelled,
            },
        );
        assert_eq!(
            activity_view(&db, 1).unwrap()["runs"][0]["status"],
            "terminal"
        );
    }
    #[test]
    fn diagnostics_cannot_smuggle_event_suffixes() {
        for (input, expected) in [
            ("issue 1 held: SECRET blocked: later", "issue 1 held"),
            ("run 2 blocked: SECRET resolved: later", "run 2 blocked"),
            (
                "Dot: issue 3 invalid plan SECRET held: later",
                "Dot: issue 3 invalid plan",
            ),
            ("release.available SECRET build", "release.available"),
            ("issue 1 merged SECRET", "factory event"),
            ("future event SECRET", "factory event"),
            ("proposal date submitted", "proposal date submitted"),
        ] {
            assert_eq!(public_event(input), expected);
        }
    }
    #[test]
    fn requires_exact_object_arguments() {
        let db = db();
        for (name, args) in [
            ("needs_attention", json!({"extra":true})),
            ("get_blockers", json!({"extra":true})),
            ("list_issues", json!([])),
            ("get_usage", json!({"issue":null})),
            ("get_issue", json!({"issue":1})),
            ("get_artifact", json!({"issue":1})),
            ("get_artifact", json!({"issue":1,"run":1,"offset":null})),
            ("get_artifact", json!({"issue":1,"run":1,"offset":-1})),
            (
                "get_artifact",
                json!({"issue":1,"run":1,"path":"../../private"}),
            ),
            ("list_events", json!({"after":0,"limit":0})),
            ("list_events", json!({"after":0,"limit":101})),
            ("other", json!({})),
        ] {
            assert!(scoped(&db, name, args, true).is_err());
        }
    }
    #[test]
    fn pages_resume_without_gaps_and_keep_empty_cursor() {
        let mut db = db();
        for k in ["a", "b"] {
            send(
                &mut db,
                Actor::Worker,
                Command::Propose {
                    key: k.into(),
                    text: "idea".into(),
                },
            );
        }
        assert_eq!(
            read(&db, "list_issues", json!({})).unwrap()["proposals"]["a"],
            "idea"
        );
        for (after, next, count) in [(0, 1, 1), (1, 2, 1), (2, 2, 0)] {
            let page = read(&db, "list_events", json!({"after":after,"limit":1})).unwrap();
            assert_eq!(page["version"], 2);
            assert_eq!(page["next_after"], next);
            assert_eq!(page["events"].as_array().unwrap().len(), count);
        }
    }
    #[test]
    fn waiting_input_exposes_only_the_requested_issue_and_public_identity() {
        use dev_cli::factory::{ExternalInput, OutputKind};
        let edge = ExternalInput {
            issue: 3,
            revision: 2,
            task: "result".into(),
            output: OutputKind::Artifact,
        };
        let row = NextAction {
            issue: 1,
            revision: 4,
            task: Some("work".into()),
            generation: None,
            action: Action::WaitForInput(edge.clone()),
        };
        let other = NextAction {
            issue: 2,
            task: Some("private".into()),
            ..row.clone()
        };
        let public = issue_actions(vec![row.clone(), other], 1, false);
        assert_eq!(
            public,
            vec![
                json!({"issue":1,"revision":4,"task":"work","generation":null,
            "action":{"WaitForInput":{"issue":3,"revision":2,"task":"result"}}})
            ]
        );
        assert_eq!(issue_actions(vec![row.clone()], 1, true), vec![json!(row)]);
        let stale = NextAction {
            action: Action::Replan(edge),
            ..row
        };
        assert!(!json!(issue_actions(vec![stale], 1, false))
            .to_string()
            .contains("Artifact"));
    }

    #[test]
    fn issue_views_hide_session_and_blocker_diagnostics() {
        let mut db = db();
        let intent = Intent {
            artifact: None,
            outcome: "scope".into(),
            constraints: "local".into(),
            criteria: ["test".into()].into(),
        };
        send(
            &mut db,
            Actor::Dot,
            Command::Agree {
                routing: Default::default(),
                issue: 1,
                digest: hash(&intent),
                intent,
                decision: "d".into(),
                priority: 1,
                head: "main".into(),
                proposal: None,
            },
        );
        send(
            &mut db,
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Started {
                    session: "private-session".into(),
                    model: dev_cli::factory::Model::Sol,
                },
            },
        );
        send(
            &mut db,
            Actor::Provider,
            Command::Attention {
                run: 1,
                waiting: true,
            },
        );
        assert_eq!(
            read(&db, "get_blockers", json!({})).unwrap()["blockers"][0]["kind"],
            "AwaitingInput"
        );
        send(
            &mut db,
            Actor::Provider,
            Command::Attention {
                run: 1,
                waiting: false,
            },
        );
        assert_eq!(read(&db, "needs_attention", json!({})).unwrap(), false);
        let sample =
            meter::Meter::default().sample(1, "private-session", "private-turn", "model", Some(20));
        send(&mut db, Actor::Provider, Command::Usage(sample));
        send(
            &mut db,
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Unknown,
            },
        );
        assert_eq!(
            read(&db, "get_blockers", json!({})).unwrap()["blockers"][0]["kind"],
            "Unknown"
        );
        let current = read(&db, "get_issue", json!({"issue":1})).unwrap();
        assert_eq!(
            current["next_actions"],
            json!([{
                "issue":1,"revision":0,"task":"plan","generation":1,"action":"Reconcile"
            }])
        );
        assert!(!current.to_string().contains("private-session"));
        send(
            &mut db,
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Blocked("private".into()),
            },
        );
        for (name, args) in [
            ("get_issue", json!({"issue":1})),
            ("get_usage", json!({"issue":1})),
            ("get_blockers", json!({})),
            ("list_events", json!({"after":0,"limit":50})),
        ] {
            let v = read(&db, name, args).unwrap();
            assert_eq!(v["version"], 7);
            assert!(!v.to_string().contains("private"));
            assert!(!v.to_string().contains("turns"));
        }
    }
}
