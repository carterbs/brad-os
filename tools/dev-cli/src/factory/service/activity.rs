//! Read-only worker progress facts from authenticated App Server lifecycle
//! notifications and complete, correlated thread history.
use crate::factory::{
    codex::Binding,
    store::{ActivityKind, ActivityReading},
};
use serde_json::Value;
use std::time::{SystemTime, UNIX_EPOCH};

pub(super) fn now_ms() -> Result<u64, String> {
    let millis = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|error| error.to_string())?
        .as_millis();
    u64::try_from(millis).map_err(|error| error.to_string())
}

#[derive(Debug, Clone, Copy, Eq, PartialEq)]
pub(super) enum Observation {
    TurnStarted { at_ms: u64 },
    Activity { at_ms: u64, kind: ActivityKind },
    Unverified,
}

fn epoch_milliseconds(value: &Value) -> Option<u64> {
    let seconds = value.as_u64()?;
    seconds.checked_mul(1000)
}

fn item_milliseconds(params: &Value, item: &Value, field: &str) -> Option<u64> {
    let outer = params.get(field).and_then(Value::as_u64);
    let inner = item.get(field).and_then(Value::as_u64);
    match (outer, inner) {
        (Some(a), Some(b)) if a != b => None,
        (Some(value), _) | (_, Some(value)) => Some(value),
        _ => None,
    }
}

fn valid_id(value: &Value) -> bool {
    value
        .as_str()
        .is_some_and(|s| !s.trim().is_empty() && s.len() <= 512 && !s.chars().any(char::is_control))
}

fn tool_type(kind: &str) -> bool {
    matches!(
        kind,
        "commandExecution" | "fileChange" | "mcpToolCall" | "dynamicToolCall"
    )
}

fn known_non_tool(kind: &str) -> bool {
    matches!(
        kind,
        "userMessage"
            | "agentMessage"
            | "reasoning"
            | "plan"
            | "contextCompaction"
            | "webSearch"
            | "imageView"
    )
}

/// Return only facts for an exact durable thread/turn binding. Item IDs are
/// validated while in memory and never leave this parser.
pub(super) fn event(event: &Value, binding: &Binding) -> Option<Observation> {
    let method = event["method"].as_str()?;
    let params = &event["params"];
    if params["threadId"] != binding.thread() {
        return None;
    }
    match method {
        "turn/started" => {
            let turn = &params["turn"];
            if !valid_id(&turn["id"]) {
                return Some(Observation::Unverified);
            }
            if turn["id"] != binding.turn() {
                return None;
            }
            Some(
                epoch_milliseconds(&turn["startedAt"])
                    .map(|at_ms| Observation::TurnStarted { at_ms })
                    .unwrap_or(Observation::Unverified),
            )
        }
        "turn/completed" => {
            let turn = &params["turn"];
            if !valid_id(&turn["id"]) {
                return Some(Observation::Unverified);
            }
            if turn["id"] != binding.turn() {
                return None;
            }
            Some(
                epoch_milliseconds(&turn["completedAt"])
                    .map(|at_ms| Observation::Activity {
                        at_ms,
                        kind: ActivityKind::TurnCompleted,
                    })
                    .unwrap_or(Observation::Unverified),
            )
        }
        "item/started" | "item/completed" => {
            if !valid_id(&params["turnId"]) {
                return Some(Observation::Unverified);
            }
            if params["turnId"] != binding.turn() {
                return None;
            }
            let item = &params["item"];
            let Some(kind) = item["type"].as_str() else {
                return Some(Observation::Unverified);
            };
            if known_non_tool(kind) {
                return None;
            }
            if !tool_type(kind) || !valid_id(&item["id"]) {
                return Some(Observation::Unverified);
            }
            let (field, kind) = if method == "item/started" {
                ("startedAtMs", ActivityKind::ToolStarted)
            } else {
                ("completedAtMs", ActivityKind::ToolCompleted)
            };
            Some(
                item_milliseconds(params, item, field)
                    .map(|at_ms| Observation::Activity { at_ms, kind })
                    .unwrap_or(Observation::Unverified),
            )
        }
        _ => None,
    }
}

/// Extract facts only when the latest bound turn is uniquely present and its
/// full history provides timestamps for every known tool lifecycle item.
pub(super) fn history(thread: &Value, binding: &Binding) -> Option<ActivityReading> {
    if thread["id"] != binding.thread() {
        return None;
    }
    let turns = thread["turns"].as_array()?;
    let (turn, prior) = turns.split_last()?;
    if turn["id"] != binding.turn() || prior.iter().any(|other| other["id"] == binding.turn()) {
        return None;
    }
    if turn.get("itemsView").is_some_and(|view| view != "full") {
        return None;
    }
    let items = turn["items"].as_array()?;
    let mut last_activity_at_ms = None;
    let mut tool_state_at_ms = None;
    let mut running = false;
    for item in items {
        let kind = item["type"].as_str()?;
        if known_non_tool(kind) {
            continue;
        }
        if !tool_type(kind) || !valid_id(&item["id"]) {
            return None;
        }
        let started = item["startedAtMs"].as_u64()?;
        last_activity_at_ms =
            Some(last_activity_at_ms.map_or(started, |seen: u64| seen.max(started)));
        let status = item["status"].as_str()?;
        match status {
            "inProgress" => {
                if item["completedAtMs"].as_u64().is_some() {
                    return None;
                }
                running = true;
                tool_state_at_ms =
                    Some(tool_state_at_ms.map_or(started, |seen: u64| seen.max(started)));
            }
            "completed" | "failed" | "declined" => {
                let completed = item["completedAtMs"].as_u64()?;
                last_activity_at_ms =
                    Some(last_activity_at_ms.map_or(completed, |seen| seen.max(completed)));
                tool_state_at_ms =
                    Some(tool_state_at_ms.map_or(completed, |seen: u64| seen.max(completed)));
            }
            _ => return None,
        }
    }
    let completed_at = epoch_milliseconds(&turn["completedAt"]);
    if matches!(
        turn["status"].as_str(),
        Some("completed" | "interrupted" | "failed")
    ) {
        let completed_at = completed_at?;
        last_activity_at_ms =
            Some(last_activity_at_ms.map_or(completed_at, |seen| seen.max(completed_at)));
        tool_state_at_ms =
            Some(tool_state_at_ms.map_or(completed_at, |seen| seen.max(completed_at)));
        running = false;
    }
    Some(ActivityReading {
        turn_started_at_ms: epoch_milliseconds(&turn["startedAt"]),
        last_activity_at_ms,
        tool_state_at_ms,
        tool_running: Some(running),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::store::{Activity, ActivityProgress, QUIET_AFTER_MS, STALLED_AFTER_MS};
    use serde_json::json;

    fn binding() -> Binding {
        Binding::new(1, "private-thread".into(), "private-turn".into()).unwrap()
    }

    #[test]
    fn quiet_and_stalled_boundaries_are_exact_and_tool_state_is_independent() {
        let start = 1_000_000;
        let active = Activity {
            turn_started_at_ms: Some(start),
            last_activity_at_ms: None,
            tool_running: Some(true),
            covered: true,
        };
        assert_eq!(
            active.progress(start + QUIET_AFTER_MS - 1),
            ActivityProgress::Productive
        );
        assert_eq!(
            active.progress(start + QUIET_AFTER_MS),
            ActivityProgress::Quiet
        );
        assert_eq!(
            active.progress(start + STALLED_AFTER_MS - 1),
            ActivityProgress::Quiet
        );
        assert_eq!(
            active.progress(start + STALLED_AFTER_MS),
            ActivityProgress::Stalled
        );
        assert_eq!(active.tool_running, Some(true));

        let resumed = Activity {
            turn_started_at_ms: Some(start),
            last_activity_at_ms: Some(start + STALLED_AFTER_MS),
            tool_running: Some(false),
            covered: true,
        };
        assert_eq!(
            resumed.progress(start + STALLED_AFTER_MS),
            ActivityProgress::Productive
        );
    }

    #[test]
    fn timestamps_are_correlated_and_only_tool_lifecycle_counts_as_activity() {
        let b = binding();
        let started = json!({"method":"item/started","params":{"threadId":"private-thread",
            "turnId":"private-turn","item":{"id":"private-item","type":"commandExecution"},
            "startedAtMs":1000}});
        assert_eq!(
            event(&started, &b),
            Some(Observation::Activity {
                at_ms: 1000,
                kind: ActivityKind::ToolStarted
            })
        );
        let completed = json!({"method":"item/completed","params":{"threadId":"private-thread",
            "turnId":"private-turn","item":{"id":"private-item","type":"commandExecution",
                "completedAtMs":2000}}});
        assert_eq!(
            event(&completed, &b),
            Some(Observation::Activity {
                at_ms: 2000,
                kind: ActivityKind::ToolCompleted
            })
        );
        let message = json!({"method":"item/started","params":{"threadId":"private-thread",
            "turnId":"private-turn","item":{"id":"message","type":"agentMessage"}}});
        assert_eq!(event(&message, &b), None);
        let wrong_thread = json!({"method":"item/started","params":{"threadId":"other",
            "turnId":"private-turn","item":{"id":"private-item","type":"commandExecution"},
            "startedAtMs":1000}});
        assert_eq!(event(&wrong_thread, &b), None);
        let wrong_turn = json!({"method":"item/started","params":{"threadId":"private-thread",
            "turnId":"other","item":{"id":"private-item","type":"commandExecution"},
            "startedAtMs":1000}});
        assert_eq!(event(&wrong_turn, &b), None);
    }

    #[test]
    fn missing_or_conflicting_telemetry_is_unverified() {
        let b = binding();
        for frame in [
            json!({"method":"item/started","params":{"threadId":"private-thread",
                "turnId":"private-turn","item":{"id":"x","type":"commandExecution"}}}),
            json!({"method":"item/started","params":{"threadId":"private-thread",
                "turnId":"private-turn","item":{"id":"x","type":"unknown"},"startedAtMs":1}}),
            json!({"method":"item/completed","params":{"threadId":"private-thread",
                "turnId":"private-turn","startedAtMs":1,"completedAtMs":3,
                "item":{"id":"x","type":"fileChange","completedAtMs":2}}}),
        ] {
            assert_eq!(event(&frame, &b), Some(Observation::Unverified));
        }
        assert_eq!(
            Activity {
                turn_started_at_ms: Some(2),
                last_activity_at_ms: None,
                tool_running: None,
                covered: false,
            }
            .progress(1),
            ActivityProgress::Unknown
        );
    }

    #[test]
    fn full_correlated_history_restores_facts_but_partial_history_does_not() {
        let b = binding();
        let full = json!({"id":"private-thread","turns":[{"id":"private-turn",
        "status":"inProgress","startedAt":1000,"itemsView":"full","items":[
            {"id":"private-item","type":"commandExecution","status":"inProgress",
             "startedAtMs":1000000,"completedAtMs":null}
        ]}]});
        let restored = history(&full, &b).unwrap();
        assert_eq!(restored.turn_started_at_ms, Some(1_000_000));
        assert_eq!(restored.last_activity_at_ms, Some(1_000_000));
        assert_eq!(restored.tool_running, Some(true));
        assert!(history(&json!({"id":"private-thread","turns":[]}), &b).is_none());

        let missing_time = json!({"id":"private-thread","turns":[{"id":"private-turn",
        "status":"inProgress","startedAt":1000,"itemsView":"full","items":[
            {"id":"private-item","type":"commandExecution","status":"inProgress"}
        ]}]});
        assert!(history(&missing_time, &b).is_none());
        let unsupported = json!({"id":"private-thread","turns":[{"id":"private-turn",
        "status":"inProgress","startedAt":1000,"itemsView":"full","items":[
            {"id":"private-item","type":"collabAgentToolCall","status":"completed"}
        ]}]});
        assert!(history(&unsupported, &b).is_none());
    }

    #[test]
    fn completed_history_uses_tool_and_turn_completion_timestamps() {
        let b = binding();
        let completed = json!({"id":"private-thread","turns":[{"id":"private-turn",
        "status":"completed","startedAt":1000,"completedAt":1004,"itemsView":"full","items":[
            {"id":"private-item","type":"fileChange","status":"completed",
             "startedAtMs":1000000,"completedAtMs":1003000}
        ]}]});
        let restored = history(&completed, &b).unwrap();
        assert_eq!(restored.turn_started_at_ms, Some(1_000_000));
        assert_eq!(restored.last_activity_at_ms, Some(1_004_000));
        assert_eq!(restored.tool_state_at_ms, Some(1_004_000));
        assert_eq!(restored.tool_running, Some(false));
    }

    #[test]
    fn completed_turn_uses_provider_timestamp_and_clears_running_state() {
        let b = binding();
        let completed = json!({"method":"turn/completed","params":{"threadId":"private-thread",
            "turn":{"id":"private-turn","completedAt":1234}}});
        assert_eq!(
            event(&completed, &b),
            Some(Observation::Activity {
                at_ms: 1_234_000,
                kind: ActivityKind::TurnCompleted
            })
        );
    }
}
