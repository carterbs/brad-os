//! Interpret a fresh thread/read(includeTurns=true) snapshot. An idle thread
//! confirms turn completion. Worker ownership still needs independent proof.
use super::Signal;
use serde::Deserialize;
use serde_json::Value;

pub(in crate::factory) fn checkpoint_digest(
    issue: u64,
    task: &str,
    revision: u64,
    binding: &super::Binding,
    snapshot: &Value,
) -> String {
    super::super::hash(&(
        issue,
        task,
        revision,
        binding.run(),
        binding.thread(),
        binding.turn(),
        snapshot,
    ))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Answer {
    outcome: String,
    reason: String,
}

pub(super) fn classify(thread: &Value, thread_id: &str, turn_id: &str) -> Signal {
    match terminal(thread, thread_id, turn_id) {
        Ok(text) => answer(text),
        Err(signal) => signal,
    }
}

pub(in crate::factory) fn terminal<'a>(
    thread: &'a Value,
    thread_id: &str,
    turn_id: &str,
) -> Result<&'a str, Signal> {
    if thread_id.trim().is_empty() || turn_id.trim().is_empty() || thread["id"] != thread_id {
        return Err(Signal::Uncertain("unexpected thread or missing identity"));
    }
    let Some((turn, history)) = thread["turns"].as_array().and_then(|t| t.split_last()) else {
        return Err(Signal::Uncertain("missing turn history"));
    };
    if turn["id"] != turn_id || history.iter().any(|t| t["id"] == turn_id) {
        return Err(Signal::Uncertain(
            "latest turn identity not unique or mismatched",
        ));
    }
    if !turn["error"].is_null() {
        return Err(Signal::Uncertain("turn has an error"));
    }
    let status = &thread["status"];
    match (status["type"].as_str(), turn["status"].as_str()) {
        (Some("active"), Some("inProgress")) => Err(match status["activeFlags"].as_array() {
            Some(flags) if flags.is_empty() => Signal::Running,
            Some(flags)
                if flags
                    .iter()
                    .all(|f| f == "waitingOnApproval" || f == "waitingOnUserInput") =>
            {
                Signal::Attention("Codex is waiting for approval or user input")
            }
            _ => Signal::Uncertain("unrecognized active flags"),
        }),
        (Some("idle"), Some("completed")) if status.get("activeFlags").is_none() => text(turn),
        _ => Err(Signal::Uncertain(
            "thread and turn do not confirm execution state",
        )),
    }
}

// Unloading alone says nothing about ownership. Only the exclusive service
// may use this path after checking two full, quiet, bound terminal reads.
pub(in crate::factory) fn archived_text(turn: &Value) -> Result<&str, Signal> {
    text(turn)
}

fn text(turn: &Value) -> Result<&str, Signal> {
    // TurnItemsView defaults to full in the 0.172.0-alpha.2 schema.
    if turn.get("itemsView").is_some_and(|v| v != "full") {
        return Err(Signal::Uncertain("partial turn items"));
    }
    let Some((last, earlier)) = turn["items"].as_array().and_then(|a| a.split_last()) else {
        return Err(Signal::Uncertain("missing agent answer"));
    };
    // Some providers omit the phase or emit null. Only the final item of a
    // completed turn may use that compatibility path.
    if last["type"] != "agentMessage"
        || !(last["phase"].is_null() || last["phase"] == "final_answer")
        || !last["delivery"].is_null()
        || !last["questions"].is_null()
        || (!last["moderation"].is_null() && last["moderation"]["moderated"] != false)
        || earlier
            .iter()
            .any(|item| item["type"] == "agentMessage" && item["phase"] == "final_answer")
    {
        return Err(Signal::Uncertain("ambiguous terminal answer"));
    }
    last["text"]
        .as_str()
        .ok_or(Signal::Uncertain("missing answer text"))
}

pub(in crate::factory) fn answer(text: &str) -> Signal {
    // Serde can decode structs from arrays. Require an object on the wire.
    let Some(answer) = Some(text)
        .filter(|s| s.trim_start().starts_with('{'))
        .and_then(|s| serde_json::from_str::<Answer>(s).ok())
    else {
        return Signal::Uncertain("invalid result object");
    };
    let reason = answer.reason;
    match answer.outcome.as_str() {
        "submitted" if reason.is_empty() => Signal::Submitted,
        "blocked"
            if !reason.trim().is_empty()
                && reason.strip_prefix("DOT: ").unwrap_or(&reason).len()
                    <= super::BLOCKER_BYTES
                && !reason.chars().any(char::is_control) =>
        {
            Signal::Blocked(reason)
        }
        _ => Signal::Uncertain("invalid result reason"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn snapshot() -> Value {
        json!({
            "id":"thread",
            "status":{"type":"idle"},
            "turns":[{
                "id":"turn","status":"completed","error":null,
                "items":[{"type":"agentMessage","id":"msg","phase":"final_answer",
                    "text":r#"{"outcome":"submitted","reason":""}"#}]
            }]
        })
    }

    fn read(thread: &Value) -> Signal {
        classify(thread, "thread", "turn")
    }

    #[test]
    fn accepts_only_exact_outcomes() {
        let mut s = snapshot();
        assert!(matches!(read(&s), Signal::Submitted));
        s["turns"][0]["items"][0]["phase"] = Value::Null;
        assert!(matches!(read(&s), Signal::Submitted));
        let mut set = |text: String| {
            s["turns"][0]["items"][0]["text"] = json!(text);
            read(&s)
        };
        let blocked = |reason: &str| json!({"outcome":"blocked","reason":reason}).to_string();
        assert!(
            matches!(set(blocked("needs access")), Signal::Blocked(why) if why=="needs access")
        );
        assert!(matches!(set(blocked(&"x".repeat(512))), Signal::Blocked(_)));
        for count in [622, 131072] {
            assert!(matches!(
                set(blocked(&format!("DOT: {}", "x".repeat(count)))),
                Signal::Blocked(_)
            ));
        }
        for bad in [
            blocked(&format!("DOT: {}", "é".repeat(65537))),
            blocked(" "),
            blocked(&"x".repeat(131073)),
            blocked("one\ntwo"),
            r#"{"outcome":"submitted","reason":"no"}"#.into(),
            r#"{"outcome":"submitted","reason":"","extra":true}"#.into(),
            r#"{"outcome":"submitted","reason":"","reason":""}"#.into(),
            r#"{"outcome":"submitted"}"#.into(),
            r#"{"outcome":{"submitted":null},"reason":""}"#.into(),
            r#"{"outcome":"finished","reason":""}"#.into(),
            r#"["submitted",""]"#.into(),
            "done".into(),
        ] {
            assert!(matches!(set(bad), Signal::Uncertain(_)));
        }
    }

    #[test]
    fn rejects_missing_duplicate_or_stale_identity() {
        let mut s = snapshot();
        assert!(matches!(
            classify(&s, "wrong", "turn"),
            Signal::Uncertain(_)
        ));
        assert!(matches!(
            classify(&s, "thread", "wrong"),
            Signal::Uncertain(_)
        ));
        let turn = s["turns"][0].clone();
        for turns in [
            json!([]),
            Value::Null,
            json!([turn, turn]),
            json!([turn,{"id":"later"}]),
        ] {
            s["turns"] = turns;
            assert!(matches!(read(&s), Signal::Uncertain(_)));
        }
    }

    #[test]
    fn partial_or_inconsistent_history_never_proves_termination() {
        for (path, value) in [
            ("/status/type", json!("notLoaded")),
            ("/status/type", json!("systemError")),
            ("/turns/0/status", json!("failed")),
            ("/turns/0/status", json!("interrupted")),
            ("/turns/0/error", json!({"message":"failure"})),
            ("/turns/0/items", json!([])),
            ("/turns/0/items/0/type", json!("userMessage")),
            ("/turns/0/items/0/phase", json!("partial_answer")),
            ("/turns/0/items/0/phase", json!("commentary")),
            ("/turns/0/items/0/text", Value::Null),
        ] {
            let mut s = snapshot();
            *s.pointer_mut(path).unwrap() = value;
            assert!(matches!(read(&s), Signal::Uncertain(_)));
        }
        let mut s = snapshot();
        for (field, value) in [
            ("delivery", json!("async")),
            ("questions", json!([{}])),
            ("moderation", json!({"moderated":true})),
        ] {
            let mut t = snapshot();
            t["turns"][0]["items"][0][field] = value;
            assert!(matches!(read(&t), Signal::Uncertain(_)));
        }
        s["turns"][0]["itemsView"] = json!("summary");
        assert!(matches!(read(&s), Signal::Uncertain(_)));
        s["turns"][0]["itemsView"] = json!("full");
        let message = s["turns"][0]["items"][0].clone();
        s["turns"][0]["items"] = json!([message, message]);
        assert!(matches!(read(&s), Signal::Uncertain(_)));
    }

    #[test]
    fn active_flags_distinguish_waits_without_releasing_claims() {
        let mut s = snapshot();
        s["status"] = json!({"type":"active","activeFlags":[]});
        assert!(matches!(read(&s), Signal::Uncertain(_)));
        s["turns"][0]["status"] = json!("inProgress");
        s["turns"][0]["items"] = json!([]);
        assert!(matches!(read(&s), Signal::Running));
        for flag in ["waitingOnApproval", "waitingOnUserInput"] {
            s["status"]["activeFlags"] = json!([flag]);
            assert!(matches!(read(&s), Signal::Attention(_)));
        }
        for flags in [json!(["unknown"]), Value::Null] {
            s["status"]["activeFlags"] = flags;
            assert!(matches!(read(&s), Signal::Uncertain(_)));
        }
    }
}
