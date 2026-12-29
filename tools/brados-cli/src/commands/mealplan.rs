use crate::client::{extract_data, ApiClient};
use crate::error::CliError;
use crate::output::print_success;
use crate::types::{
    CritiqueResult, DeleteMealPlanResult, FinalizeResult, GenerateResult, MealPlanSession,
    ReviseResult,
};

fn critique_path(session_id: &str) -> String {
    format!("/mealplans/{session_id}/critique")
}

fn revise_path(session_id: &str) -> String {
    format!("/mealplans/{session_id}/revise")
}

fn is_leap_year(year: i32) -> bool {
    year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
}

fn days_in_month(year: i32, month: u8) -> u8 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if is_leap_year(year) => 29,
        2 => 28,
        _ => 0,
    }
}

fn day_of_week(year: i32, month: u8, day: u8) -> u8 {
    const MONTH_OFFSETS: [i32; 12] = [0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4];
    let adjusted_year = if month < 3 { year - 1 } else { year };
    let offset = MONTH_OFFSETS[(month - 1) as usize];
    ((adjusted_year + adjusted_year / 4 - adjusted_year / 100
        + adjusted_year / 400
        + offset
        + i32::from(day))
        % 7) as u8
}

fn invalid_week_start() -> CliError {
    CliError::Api {
        code: "INVALID_WEEK_START".to_string(),
        message: "Use a Monday YYYY-MM-DD date for --week-start".to_string(),
    }
}

fn validate_monday(raw: &str) -> Result<(), CliError> {
    let bytes = raw.as_bytes();
    let format_valid = bytes.len() == 10
        && bytes[4] == b'-'
        && bytes[7] == b'-'
        && bytes
            .iter()
            .enumerate()
            .all(|(index, byte)| index == 4 || index == 7 || byte.is_ascii_digit());
    if !format_valid {
        return Err(invalid_week_start());
    }
    let year = raw[0..4].parse::<i32>().map_err(|_| invalid_week_start())?;
    let month = raw[5..7].parse::<u8>().map_err(|_| invalid_week_start())?;
    let day = raw[8..10].parse::<u8>().map_err(|_| invalid_week_start())?;
    if !(1000..=9999).contains(&year)
        || !(1..=12).contains(&month)
        || day == 0
        || day > days_in_month(year, month)
        || day_of_week(year, month, day) != 1
    {
        return Err(invalid_week_start());
    }
    Ok(())
}

fn latest_path(week_start: Option<&str>) -> Result<String, CliError> {
    match week_start {
        None => Ok("/mealplans/latest".to_string()),
        Some(week) => {
            validate_monday(week)?;
            Ok(format!("/mealplans/latest?week_start={week}"))
        }
    }
}

fn build_generate_payload(
    week_start: Option<&str>,
    policy_revision: Option<u64>,
) -> Result<Option<serde_json::Value>, CliError> {
    if week_start.is_none() && policy_revision.is_none() {
        return Ok(None);
    }
    let mut payload = serde_json::Map::new();
    if let Some(week) = week_start {
        validate_monday(week)?;
        payload.insert("week_start".to_string(), serde_json::json!(week));
    }
    if let Some(revision) = policy_revision {
        payload.insert("policy_revision".to_string(), serde_json::json!(revision));
    }
    Ok(Some(serde_json::Value::Object(payload)))
}

fn build_finalize_payload(policy_revision: Option<u64>) -> Option<serde_json::Value> {
    policy_revision.map(|revision| serde_json::json!({ "policy_revision": revision }))
}

fn add_finalized_critique_guidance(error: CliError) -> CliError {
    match error {
        CliError::Api { code, message }
            if code == "SESSION_FINALIZED" && !message.contains("mealplan revise") =>
        {
            CliError::Api {
                code,
                message: format!("{message}. Use brados mealplan revise for finalized meal plans."),
            }
        }
        other => other,
    }
}

/// Generate a new meal plan.
pub fn generate(
    client: &ApiClient,
    week_start: Option<&str>,
    policy_revision: Option<u64>,
) -> Result<(), CliError> {
    let body = match build_generate_payload(week_start, policy_revision)? {
        Some(payload) => client.post_json("/mealplans/generate", &payload)?,
        None => client.post_empty("/mealplans/generate")?,
    };
    let data: GenerateResult = extract_data(body)?;
    print_success(&data);
    Ok(())
}

/// Get the latest meal plan session.
pub fn latest(client: &ApiClient, compact: bool, week_start: Option<&str>) -> Result<(), CliError> {
    let body = client.get(&latest_path(week_start)?)?;
    let data: Option<MealPlanSession> = extract_data(body)?;
    print_success(&session_output(data.as_ref(), compact));
    Ok(())
}

/// Get a specific meal plan session by ID.
pub fn get(client: &ApiClient, session_id: &str, compact: bool) -> Result<(), CliError> {
    let body = client.get(&format!("/mealplans/{session_id}"))?;
    let data: MealPlanSession = extract_data(body)?;
    print_success(&session_output(Some(&data), compact));
    Ok(())
}

fn session_output(session: Option<&MealPlanSession>, compact: bool) -> serde_json::Value {
    match session {
        Some(session) if compact => {
            let mut output = serde_json::json!({
                "id": session.id,
                "plan": session.plan,
                "is_finalized": session.is_finalized,
                "created_at": session.created_at,
                "updated_at": session.updated_at,
            });
            if let Some(week_start) = &session.week_start {
                output["week_start"] = serde_json::json!(week_start);
            }
            if let Some(policy_revision) = session.policy_revision {
                output["policy_revision"] = serde_json::json!(policy_revision);
            }
            if let Some(away_day_indices) = &session.away_day_indices {
                output["away_day_indices"] = serde_json::json!(away_day_indices);
            }
            output
        }
        _ => serde_json::json!(session),
    }
}

fn build_critique_payload(
    message: &str,
    context_json: Option<&str>,
    policy_revision: Option<u64>,
) -> Result<serde_json::Value, CliError> {
    let mut payload = serde_json::json!({ "critique": message });
    if let Some(raw) = context_json {
        let context: serde_json::Map<String, serde_json::Value> = serde_json::from_str(raw)
            .map_err(|error| {
                CliError::Deserialize(format!("invalid context JSON object: {error}"))
            })?;
        payload["context"] = serde_json::Value::Object(context);
    }
    if let Some(revision) = policy_revision {
        payload["policy_revision"] = serde_json::json!(revision);
    }
    Ok(payload)
}

/// Critique a meal plan with a message.
pub fn critique(
    client: &ApiClient,
    session_id: &str,
    message: &str,
    context_json: Option<&str>,
    policy_revision: Option<u64>,
) -> Result<(), CliError> {
    let payload = build_critique_payload(message, context_json, policy_revision)?;
    let body = client
        .post_json(&critique_path(session_id), &payload)
        .map_err(add_finalized_critique_guidance)?;
    let data: CritiqueResult = extract_data(body)?;
    print_success(&data);
    Ok(())
}

/// Revise a finalized meal plan with a message.
pub fn revise(
    client: &ApiClient,
    session_id: &str,
    message: &str,
    context_json: Option<&str>,
    policy_revision: Option<u64>,
) -> Result<(), CliError> {
    let payload = build_critique_payload(message, context_json, policy_revision)?;
    let body = client.post_json(&revise_path(session_id), &payload)?;
    let data: ReviseResult = extract_data(body)?;
    print_success(&data);
    Ok(())
}

/// Finalize a meal plan session.
pub fn finalize(
    client: &ApiClient,
    session_id: &str,
    policy_revision: Option<u64>,
) -> Result<(), CliError> {
    let path = format!("/mealplans/{session_id}/finalize");
    let body = match build_finalize_payload(policy_revision) {
        Some(payload) => client.post_json(&path, &payload)?,
        None => client.post_empty(&path)?,
    };
    let data: FinalizeResult = extract_data(body)?;
    print_success(&data);
    Ok(())
}

/// Delete a meal plan session by ID.
pub fn delete(client: &ApiClient, session_id: &str) -> Result<(), CliError> {
    let body = client.delete(&format!("/mealplans/{session_id}"))?;
    let data: DeleteMealPlanResult = extract_data(body)?;
    print_success(&data);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::thread;

    #[test]
    fn compact_read_preserves_saved_plan_and_omits_large_history_and_catalog() {
        let session: MealPlanSession = serde_json::from_value(serde_json::json!({
            "id": "session", "plan": [{"day_index": 2, "meal_track": "family", "meal_type": "lunch", "meal_id": "lunch", "meal_name": "Tortellini"}],
            "is_finalized": false, "created_at": "created", "updated_at": "updated",
            "meals_snapshot": [], "history": [{"role": "user", "content": "Pick lunch"}]
        }))
        .unwrap();
        let compact = session_output(Some(&session), true);
        assert_eq!(compact["id"], "session");
        assert_eq!(compact["plan"], serde_json::json!(session.plan));
        assert_eq!(compact["is_finalized"], false);
        assert_eq!(compact["created_at"], "created");
        assert_eq!(compact["updated_at"], "updated");
        assert!(compact.get("history").is_none());
        assert!(compact.get("meals_snapshot").is_none());
        assert!(compact.get("week_start").is_none());
        assert_eq!(
            session_output(Some(&session), false),
            serde_json::json!(session)
        );
        assert_eq!(session_output(None, true), serde_json::Value::Null);
        assert_eq!(session_output(None, false), serde_json::Value::Null);
    }

    #[test]
    fn compact_read_preserves_dated_week_and_vacation_mask_metadata() {
        let session: MealPlanSession = serde_json::from_value(serde_json::json!({
            "id": "session", "plan": [], "is_finalized": true,
            "week_start": "2027-01-18", "policy_revision": 5,
            "away_day_indices": [1, 2],
            "created_at": "created", "updated_at": "updated",
            "meals_snapshot": [], "history": []
        }))
        .unwrap();
        let compact = session_output(Some(&session), true);
        assert_eq!(compact["week_start"], "2027-01-18");
        assert_eq!(compact["policy_revision"], 5);
        assert_eq!(compact["away_day_indices"], serde_json::json!([1, 2]));
    }

    fn spawn_json_server(body: &'static str) -> (String, thread::JoinHandle<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let base_url = format!("http://{}", listener.local_addr().unwrap());
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buffer = [0_u8; 4096];
            let bytes_read = stream.read(&mut buffer).unwrap();
            let request = String::from_utf8_lossy(&buffer[..bytes_read]).to_string();
            let response = format!(
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            stream.write_all(response.as_bytes()).unwrap();
            request
        });
        (base_url, handle)
    }

    #[test]
    fn critique_payload_preserves_legacy_shape_without_context() {
        assert_eq!(
            build_critique_payload("Keep breakfasts", None, None).unwrap(),
            serde_json::json!({"critique": "Keep breakfasts"})
        );
    }

    #[test]
    fn critique_payload_keeps_original_request_and_interpretation_separate() {
        let context = r#"{"original_request":"No dinner Tuesday","interpretation":"Keep Tuesday empty","calendar_context":"Dinner out","planning_week_start":"2026-09-21"}"#;
        let payload = build_critique_payload("Revise the plan", Some(context), None).unwrap();
        assert_eq!(payload["critique"], "Revise the plan");
        assert_eq!(
            payload["context"],
            serde_json::from_str::<serde_json::Value>(context).unwrap()
        );
    }

    #[test]
    fn critique_payload_rejects_invalid_json_and_non_objects() {
        for raw in ["{bad", "[]", "null", "42", "true", r#""context""#] {
            let error = build_critique_payload("Change dinner", Some(raw), None).unwrap_err();
            assert!(error.to_string().contains("context"));
        }
    }

    #[test]
    fn critique_payload_adds_policy_revision_only_when_supplied() {
        let payload = build_critique_payload("Change dinner", None, Some(9)).unwrap();
        assert_eq!(
            payload,
            serde_json::json!({"critique": "Change dinner", "policy_revision": 9})
        );
    }

    #[test]
    fn week_start_validation_accepts_only_real_mondays() {
        assert!(validate_monday("2027-01-18").is_ok());
        assert!(validate_monday("2028-02-28").is_ok());
        assert!(validate_monday("2028-02-29").is_err());
        for invalid in [
            "2027-01-19",
            "2027-01-17",
            "2026-02-30",
            "2026-9-21",
            "2026-09-21T00:00:00Z",
        ] {
            assert!(validate_monday(invalid).is_err(), "{invalid}");
        }
    }

    #[test]
    fn latest_path_preserves_legacy_route_and_adds_validated_week_query() {
        assert_eq!(latest_path(None).unwrap(), "/mealplans/latest");
        assert_eq!(
            latest_path(Some("2027-01-18")).unwrap(),
            "/mealplans/latest?week_start=2027-01-18"
        );
        assert!(latest_path(Some("2027-01-19")).is_err());
    }

    #[test]
    fn generate_payload_is_omitted_for_legacy_calls_and_dated_when_requested() {
        assert!(build_generate_payload(None, None).unwrap().is_none());
        assert_eq!(
            build_generate_payload(Some("2027-01-18"), Some(4)).unwrap(),
            Some(serde_json::json!({"week_start": "2027-01-18", "policy_revision": 4}))
        );
        assert_eq!(
            build_generate_payload(None, Some(4)).unwrap(),
            Some(serde_json::json!({"policy_revision": 4}))
        );
        assert!(build_generate_payload(Some("2027-01-19"), None).is_err());
    }

    #[test]
    fn finalize_payload_is_omitted_legacy_or_contains_policy_revision() {
        assert!(build_finalize_payload(None).is_none());
        assert_eq!(
            build_finalize_payload(Some(7)),
            Some(serde_json::json!({"policy_revision": 7}))
        );
    }

    #[test]
    fn revise_uses_finalized_revision_endpoint() {
        assert_eq!(revise_path("sess_1"), "/mealplans/sess_1/revise");
    }

    #[test]
    fn critique_uses_draft_critique_endpoint() {
        assert_eq!(critique_path("sess_1"), "/mealplans/sess_1/critique");
    }

    #[test]
    fn finalized_critique_error_suggests_revise() {
        let error = add_finalized_critique_guidance(CliError::Api {
            code: "SESSION_FINALIZED".to_string(),
            message: "Session is already finalized".to_string(),
        });

        match error {
            CliError::Api { code, message } => {
                assert_eq!(code, "SESSION_FINALIZED");
                assert!(message.contains("brados mealplan revise"));
            }
            other => panic!("expected API error, got: {other}"),
        }
    }

    #[test]
    fn delete_issues_delete_request_for_session() {
        let (base_url, handle) = spawn_json_server(
            r#"{"success":true,"data":{"deleted":true,"was_finalized":true,"recency_reconciled":true}}"#,
        );
        let client = ApiClient::new_for_tests(&base_url, "test-token");

        delete(&client, "sess_1").unwrap();

        let request = handle.join().unwrap();
        assert!(request.starts_with("DELETE /mealplans/sess_1 HTTP/1.1"));
        assert!(request.contains("x-firebase-appcheck: test-token"));
    }
}
