//! Explicit projections keep provider identities, raw receipts and diagnostics local.
use dev_cli::factory::{
    meter, store::Store, Action, NextAction, Phase, RunPhase, Snapshot, Status,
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

// Polling stays local. Only an explicit foreman detail read may consult
// GitHub, using the identity from the ledger instead of request parameters.
fn tracked_review(state: &Snapshot, id: u64, foreman: bool, incident: bool) -> bool {
    let i = &state.issues[&id];
    foreman
        && !incident
        && state.project == "brados-live"
        && i.pr.is_some()
        && (matches!(i.phase, Phase::Blocked(_))
            || (i.phase == Phase::Active
                && i.tasks
                    .values()
                    .any(|t| matches!(t.status, Status::Blocked(_)))))
}

fn review_projection(observed: Option<dev_cli::factory::github::tracked::TrackedMerge>) -> Value {
    match observed {
        Some(evidence) => json!({
            "status":"ReviewRequired", "evidence":evidence,
            "action":"Check the merged diff against intent and any later commits before retrying. Seek owner review for retirement. Inclusion grants no acceptance or QA credit."
        }),
        None => {
            json!({"status":"Unverified","action":"Check the tracked PR before retrying. Missing evidence does not prove absence."})
        }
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
        let start = rows.len();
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
        if tracked_review(state, id, foreman, incident) {
            for row in &mut rows[start..] {
                if row["kind"] == "Blocked" {
                    row["tracked_merge"] =
                        json!("Check get_issue for PR inclusion before retrying.");
                }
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
                if tracked_review(&state, issue, foreman, false)
                    && db
                        .incident()
                        .map_err(|_| "cannot read incident status")?
                        .is_none()
                {
                    let observed = i.pr.as_deref().and_then(|pr| {
                        dev_cli::factory::github::tracked::inspect(issue, &i.head, pr)
                    });
                    detail["tracked_merge"] = review_projection(observed);
                }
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
        "list_issues" => {
            let _: Empty = parse(args)?;
            let proposals = state
                .proposals
                .iter()
                .filter(|(key, text)| !state.rejects_proposal(key, text))
                .map(|(key, text)| (key.clone(), text.clone()))
                .collect::<std::collections::BTreeMap<_, _>>();
            json!({"issues":state.issues.keys().map(|id|summary(&state,*id)).collect::<Vec<_>>(),
                "proposals":proposals,"links":state.links})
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

pub fn rejection_history(db: &Store, args: Value) -> Result<Value, String> {
    let _: Empty = parse(args)?;
    let state = db
        .snapshot()
        .map_err(|_| "cannot read factory rejection history")?;
    let decisions = state
        .rejections
        .iter()
        .map(|(decision, rejection)| {
            let mut row = json!({
                "decision":decision,
                "idea":rejection.idea,
                "rationale":rejection.rationale,
                "decision_date":rejection.decided_on
            });
            if let Some(proposal) = &rejection.proposal {
                row["proposal"] = json!(proposal);
            }
            row
        })
        .collect::<Vec<_>>();
    Ok(json!({"decisions":decisions,"version":state.version}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use dev_cli::factory::{hash, Actor, Command, Envelope, Intent, Report};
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
        let mut state = db.snapshot().unwrap();
        let issue = state.issues.get_mut(&1).unwrap();
        issue.phase = Phase::Blocked("hold".into());
        issue.pr = Some("7".into());
        assert!(!tracked_review(&state, 1, true, false));
        state.project = "brados-live".into();
        for (foreman, incident, show) in [
            (true, false, true),
            (false, false, false),
            (true, true, false),
        ] {
            let rows = blockers(&state, incident, &db, foreman);
            assert_eq!(rows.to_string().contains("tracked_merge"), show);
            assert_eq!(tracked_review(&state, 1, foreman, incident), show);
        }
        state.issues.get_mut(&1).unwrap().phase = Phase::Active;
        state
            .issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("plan")
            .unwrap()
            .status = Status::Blocked("reason".into());
        assert!(tracked_review(&state, 1, true, false));
        state.issues.get_mut(&1).unwrap().pr = None;
        assert!(!tracked_review(&state, 1, true, false));
        assert_eq!(review_projection(None)["status"], "Unverified");
        let evidence = dev_cli::factory::github::tracked::TrackedMerge {
            pr: 7,
            recorded_head: "a".repeat(40),
            pr_head: "b".repeat(40),
            exact_head: false,
            base: "c".repeat(40),
            merge: "d".repeat(40),
            integration: "e".repeat(40),
        };
        let result = review_projection(Some(evidence));
        assert_eq!(result["status"], "ReviewRequired");
        assert_eq!(result["evidence"]["exact_head"], false);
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
