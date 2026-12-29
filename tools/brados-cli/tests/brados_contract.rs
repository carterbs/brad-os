use std::process::Command;
use std::{
    collections::HashMap,
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    thread::{self, JoinHandle},
    time::Duration,
};

fn brados_bin() -> Command {
    Command::new(env!("CARGO_BIN_EXE_brados"))
}

#[derive(Debug)]
struct RecordedRequest {
    method: String,
    path: String,
    headers: HashMap<String, String>,
    body: serde_json::Value,
}

fn spawn_json_server(response_bodies: Vec<String>) -> (String, JoinHandle<Vec<RecordedRequest>>) {
    spawn_http_server(
        response_bodies
            .into_iter()
            .map(|body| (200, body))
            .collect(),
    )
}

fn spawn_http_server(responses: Vec<(u16, String)>) -> (String, JoinHandle<Vec<RecordedRequest>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let handle = thread::spawn(move || {
        let mut requests = Vec::new();
        for (status, response_body) in responses {
            let (mut stream, _) = listener.accept().unwrap();
            requests.push(read_request(&mut stream));
            let reason = match status {
                200 => "OK",
                400 => "Bad Request",
                500 => "Internal Server Error",
                503 => "Service Unavailable",
                _ => "Status",
            };
            let response = format!(
                "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                response_body.len(),
                response_body
            );
            stream.write_all(response.as_bytes()).unwrap();
        }
        requests
    });

    (format!("http://{addr}"), handle)
}

fn read_request(stream: &mut TcpStream) -> RecordedRequest {
    stream
        .set_read_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    let mut bytes = Vec::new();
    let mut buffer = [0_u8; 1024];
    let header_end = loop {
        let read_count = stream.read(&mut buffer).unwrap();
        assert!(read_count > 0, "client closed connection before headers");
        bytes.extend_from_slice(&buffer[..read_count]);
        if let Some(idx) = bytes.windows(4).position(|window| window == b"\r\n\r\n") {
            break idx + 4;
        }
    };

    let header_text = String::from_utf8_lossy(&bytes[..header_end]);
    let mut lines = header_text.lines();
    let request_line = lines.next().unwrap();
    let mut request_parts = request_line.split_whitespace();
    let method = request_parts.next().unwrap().to_string();
    let path = request_parts.next().unwrap().to_string();
    let headers: HashMap<String, String> = header_text
        .lines()
        .skip(1)
        .filter_map(|line| {
            let (name, value) = line.split_once(':')?;
            Some((name.to_ascii_lowercase(), value.trim().to_string()))
        })
        .collect();
    let content_length = header_text
        .lines()
        .find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case("content-length")
                .then(|| value.trim().parse::<usize>().unwrap())
        })
        .unwrap_or(0);

    while bytes.len() < header_end + content_length {
        let read_count = stream.read(&mut buffer).unwrap();
        assert!(read_count > 0, "client closed connection before body");
        bytes.extend_from_slice(&buffer[..read_count]);
    }

    let body_bytes = &bytes[header_end..header_end + content_length];
    let body = serde_json::from_slice(body_bytes).unwrap_or(serde_json::Value::Null);

    RecordedRequest {
        method,
        path,
        headers,
        body,
    }
}

fn meal_response(id: &str) -> String {
    format!(
        r#"{{
            "success": true,
            "data": {{
                "id": "{id}",
                "name": "Chicken Salad Sandwiches",
                "meal_type": "lunch",
                "effort": 2,
                "has_red_meat": false,
                "prep_ahead": true,
                "url": "https://example.com",
                "created_at": "2026-06-14T00:00:00Z",
                "updated_at": "2026-06-14T00:00:00Z"
            }}
        }}"#
    )
}

fn recipe_response(id: &str, meal_id: &str) -> String {
    format!(
        r#"{{
            "success": true,
            "data": {{
                "id": "{id}",
                "meal_id": "{meal_id}",
                "ingredients": [
                    {{"ingredient_id": "chicken", "quantity": 1, "unit": "lb"}}
                ],
                "steps": [
                    {{"step_number": 1, "instruction": "Mix filling"}}
                ],
                "created_at": "2026-06-14T00:00:00Z",
                "updated_at": "2026-06-14T00:00:00Z"
            }}
        }}"#
    )
}

#[test]
fn help_exits_zero() {
    let output = brados_bin().arg("--help").output().unwrap();
    assert!(
        output.status.success(),
        "expected exit 0 for --help, got {:?}",
        output.status
    );
}

#[test]
fn saved_plan_reads_compact_without_losing_state_or_changing_default_output() {
    let session = serde_json::json!({
        "id": "saved", "plan": [{"day_index":2,"meal_track":"family","meal_type":"lunch","meal_id":"lunch","meal_name":"Tortellini"}],
        "history": [{"role":"user","content":"Pick lunch"}], "meals_snapshot":[],
        "is_finalized":false, "created_at":"created", "updated_at":"updated"
    });
    for action in ["latest", "get"] {
        for compact in [false, true] {
            let (url, server) = spawn_json_server(vec![
                serde_json::json!({"success":true,"data":session}).to_string(),
            ]);
            let mut command = brados_bin();
            command.args(["mealplan", action]);
            if action == "get" {
                command.arg("saved");
            }
            if compact {
                command.arg("--compact");
            }
            let output = command
                .env("BRADOS_APPCHECK_TOKEN", "test-token")
                .env("BRADOS_API_URL", url)
                .output()
                .unwrap();
            let requests = server.join().unwrap();
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stderr)
            );
            let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
            assert_eq!(result["plan"], session["plan"]);
            assert_eq!(result["is_finalized"], false);
            assert_eq!(result["updated_at"], "updated");
            assert_eq!(result.get("history").is_none(), compact);
            assert_eq!(result.get("meals_snapshot").is_none(), compact);
            assert_eq!(
                requests[0].path,
                if action == "get" {
                    "/mealplans/saved"
                } else {
                    "/mealplans/latest"
                }
            );
        }
    }
    let (url, server) = spawn_json_server(vec![r#"{"success":true,"data":null}"#.to_string()]);
    let output = brados_bin()
        .args(["mealplan", "latest", "--compact"])
        .env("BRADOS_APPCHECK_TOKEN", "test-token")
        .env("BRADOS_API_URL", url)
        .output()
        .unwrap();
    server.join().unwrap();
    assert!(output.status.success());
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "null");
}

#[test]
fn dated_mealplan_reads_and_generation_preserve_week_policy_and_away_metadata() {
    let session = serde_json::json!({
        "id": "dated", "plan": [], "history": [], "meals_snapshot": [],
        "is_finalized": true, "created_at": "created", "updated_at": "updated",
        "week_start": "2027-01-18", "policy_revision": 5,
        "feature_flags": {"adult_breakfast_enabled": true},
        "away_day_indices": [1, 2]
    });
    let (url, server) = spawn_json_server(vec![
        serde_json::json!({"success": true, "data": session}).to_string(),
    ]);
    let output = brados_bin()
        .args([
            "mealplan",
            "latest",
            "--week-start",
            "2027-01-18",
            "--compact",
        ])
        .env("BRADOS_APPCHECK_TOKEN", "test-token")
        .env("BRADOS_API_URL", url)
        .output()
        .unwrap();
    let requests = server.join().unwrap();
    assert!(output.status.success(), "{:?}", output.stderr);
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["week_start"], "2027-01-18");
    assert_eq!(result["policy_revision"], 5);
    assert_eq!(result["away_day_indices"], serde_json::json!([1, 2]));
    assert_eq!(requests[0].path, "/mealplans/latest?week_start=2027-01-18");

    let generated = serde_json::json!({
        "session_id": "dated", "plan": [],
        "week_start": "2027-01-18", "policy_revision": 5,
        "away_day_indices": [0, 1], "feature_flags": {"adult_breakfast_enabled": true}
    });
    let (url, server) = spawn_json_server(vec![
        serde_json::json!({"success": true, "data": generated}).to_string(),
    ]);
    let output = brados_bin()
        .args([
            "mealplan",
            "generate",
            "--week-start",
            "2027-01-18",
            "--policy-revision",
            "5",
        ])
        .env("BRADOS_APPCHECK_TOKEN", "test-token")
        .env("BRADOS_API_URL", url)
        .output()
        .unwrap();
    let requests = server.join().unwrap();
    assert!(output.status.success(), "{:?}", output.stderr);
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["session_id"], "dated");
    assert_eq!(result["policy_revision"], 5);
    assert_eq!(result["away_day_indices"], serde_json::json!([0, 1]));
    assert_eq!(requests[0].path, "/mealplans/generate");
    assert_eq!(
        requests[0].body,
        serde_json::json!({"week_start": "2027-01-18", "policy_revision": 5})
    );
}

#[test]
fn mealplan_mutations_send_policy_revision_only_when_requested() {
    for action in ["critique", "revise"] {
        let response = serde_json::json!({"success": true, "data": {
            "plan": [], "explanation": "Paused", "operations": [], "errors": [],
            "outcome": "paused", "policy_revision": 9, "away_day_indices": [1],
            "recency_reconciled": false
        }})
        .to_string();
        let (url, server) = spawn_json_server(vec![response]);
        let output = brados_bin()
            .args([
                "mealplan",
                action,
                "sess_dated",
                "Adjust Tuesday",
                "--policy-revision",
                "9",
            ])
            .env("BRADOS_APPCHECK_TOKEN", "test-token")
            .env("BRADOS_API_URL", url)
            .output()
            .unwrap();
        let requests = server.join().unwrap();
        assert!(output.status.success(), "{:?}", output.stderr);
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(result["outcome"], "paused");
        assert_eq!(result["policy_revision"], 9);
        assert_eq!(result["away_day_indices"], serde_json::json!([1]));
        assert_eq!(
            requests[0].body,
            serde_json::json!({"critique": "Adjust Tuesday", "policy_revision": 9})
        );
    }

    let (url, server) = spawn_json_server(vec![serde_json::json!({
        "success": true,
        "data": {"finalized": true, "week_start": "2027-01-18", "policy_revision": 9, "away_day_indices": [1]}
    })
    .to_string()]);
    let output = brados_bin()
        .args([
            "mealplan",
            "finalize",
            "sess_dated",
            "--policy-revision",
            "9",
        ])
        .env("BRADOS_APPCHECK_TOKEN", "test-token")
        .env("BRADOS_API_URL", url)
        .output()
        .unwrap();
    let requests = server.join().unwrap();
    assert!(output.status.success(), "{:?}", output.stderr);
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["finalized"], true);
    assert_eq!(result["policy_revision"], 9);
    assert_eq!(requests[0].body, serde_json::json!({"policy_revision": 9}));
}

#[test]
fn mealplan_cli_rejects_non_monday_week_before_http() {
    for args in [
        vec!["mealplan", "latest", "--week-start", "2027-01-19"],
        vec!["mealplan", "generate", "--week-start", "2027-01-19"],
    ] {
        let output = brados_bin()
            .args(args)
            .env("BRADOS_APPCHECK_TOKEN", "test-token")
            .env("BRADOS_API_URL", "http://127.0.0.1:1")
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(1));
        let stderr: serde_json::Value = serde_json::from_slice(&output.stderr).unwrap();
        assert!(stderr["error"]["message"]
            .as_str()
            .unwrap()
            .contains("Monday"));
    }
}

#[test]
fn missing_appcheck_token_exits_one_with_json_error() {
    let output = brados_bin()
        .args(["meals", "list"])
        .env_remove("BRADOS_APPCHECK_TOKEN")
        .output()
        .unwrap();

    assert_eq!(
        output.status.code(),
        Some(1),
        "expected exit 1, got {:?}",
        output.status
    );

    let stderr = String::from_utf8_lossy(&output.stderr);
    let parsed: serde_json::Value = serde_json::from_str(stderr.trim())
        .unwrap_or_else(|e| panic!("stderr is not valid JSON: {e}\nstderr was: {stderr}"));

    assert_eq!(parsed["error"]["code"], "MISSING_CONFIG");
}

#[test]
fn recipes_help_exits_zero() {
    let output = brados_bin().args(["recipes", "--help"]).output().unwrap();
    assert!(
        output.status.success(),
        "expected exit 0 for recipes --help, got {:?}",
        output.status
    );
}

#[test]
fn ingredients_help_exits_zero() {
    let output = brados_bin()
        .args(["ingredients", "--help"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "expected exit 0 for ingredients --help, got {:?}",
        output.status
    );
}

#[test]
fn meals_create_without_recipe_args_posts_only_meal() {
    let (base_url, server) = spawn_json_server(vec![meal_response("meal_basic")]);
    let output = brados_bin()
        .args([
            "meals",
            "create",
            "--name",
            "Chicken Salad Sandwiches",
            "--meal-type",
            "lunch",
            "--effort",
            "2",
            "--prep-ahead",
            "--url",
            "https://example.com",
        ])
        .env("BRADOS_APPCHECK_TOKEN", "test-token")
        .env("BRADOS_API_URL", base_url)
        .output()
        .unwrap();

    assert!(
        output.status.success(),
        "expected success, stderr was {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(stdout["id"], "meal_basic");

    let requests = server.join().unwrap();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].method, "POST");
    assert_eq!(requests[0].path, "/meals");
    assert_eq!(requests[0].body["name"], "Chicken Salad Sandwiches");
    assert_eq!(requests[0].body["audience"], "family");
    assert_eq!(requests[0].body["prep_ahead"], true);
}

#[test]
fn meals_create_with_recipe_args_posts_meal_then_recipe_with_returned_meal_id() {
    let (base_url, server) = spawn_json_server(vec![
        meal_response("meal_with_recipe"),
        recipe_response("recipe_1", "meal_with_recipe"),
    ]);
    let output = brados_bin()
        .args([
            "meals",
            "create",
            "--name",
            "Chicken Salad Sandwiches",
            "--meal-type",
            "lunch",
            "--audience",
            "adult",
            "--effort",
            "2",
            "--prep-ahead",
            "--url",
            "https://example.com",
            "--ingredients-json",
            r#"[{"ingredient_id":"chicken","quantity":1,"unit":"lb"}]"#,
            "--steps-json",
            r#"[{"step_number":1,"instruction":"Mix filling"}]"#,
        ])
        .env("BRADOS_APPCHECK_TOKEN", "test-token")
        .env("BRADOS_API_URL", base_url)
        .output()
        .unwrap();

    assert!(
        output.status.success(),
        "expected success, stderr was {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(stdout["meal"]["id"], "meal_with_recipe");
    assert_eq!(stdout["recipe_created"], true);
    assert_eq!(stdout["recipe"]["id"], "recipe_1");

    let requests = server.join().unwrap();
    assert_eq!(requests.len(), 2);
    assert_eq!(requests[0].path, "/meals");
    assert_eq!(requests[0].body["audience"], "adult");
    assert_eq!(requests[1].method, "POST");
    assert_eq!(requests[1].path, "/recipes");
    assert_eq!(requests[1].body["meal_id"], "meal_with_recipe");
    assert_eq!(
        requests[1].body["ingredients"][0]["ingredient_id"],
        "chicken"
    );
    assert_eq!(requests[1].body["steps"][0]["instruction"], "Mix filling");
}

#[test]
fn meals_create_rejects_steps_json_without_ingredients_json() {
    let output = brados_bin()
        .args([
            "meals",
            "create",
            "--name",
            "Chicken Salad Sandwiches",
            "--meal-type",
            "lunch",
            "--effort",
            "2",
            "--url",
            "https://example.com",
            "--steps-json",
            r#"[{"step_number":1,"instruction":"Mix filling"}]"#,
        ])
        .env("BRADOS_APPCHECK_TOKEN", "test-token")
        .output()
        .unwrap();

    assert_eq!(output.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("--ingredients-json"),
        "stderr was: {stderr}"
    );
}

#[test]
fn meals_create_rejects_malformed_ingredients_json_with_clear_error() {
    let output = brados_bin()
        .args([
            "meals",
            "create",
            "--name",
            "Chicken Salad Sandwiches",
            "--meal-type",
            "lunch",
            "--effort",
            "2",
            "--url",
            "https://example.com",
            "--ingredients-json",
            "not json",
        ])
        .env("BRADOS_APPCHECK_TOKEN", "test-token")
        .env("BRADOS_API_URL", "http://127.0.0.1:9")
        .output()
        .unwrap();

    assert_eq!(output.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&output.stderr);
    let parsed: serde_json::Value = serde_json::from_str(stderr.trim())
        .unwrap_or_else(|e| panic!("stderr is not valid JSON: {e}\nstderr was: {stderr}"));
    assert_eq!(parsed["error"]["code"], "DESERIALIZE_ERROR");
    assert!(parsed["error"]["message"]
        .as_str()
        .unwrap()
        .contains("invalid ingredients JSON"));
}

#[test]
fn meals_create_recipe_failure_reports_created_meal_id_and_recovery_path() {
    let recipe_error = r#"{
        "success": false,
        "error": {
            "code": "VALIDATION_ERROR",
            "message": "recipe ingredients are invalid"
        }
    }"#
    .to_string();
    let (base_url, server) = spawn_json_server(vec![meal_response("meal_partial"), recipe_error]);
    let output = brados_bin()
        .args([
            "meals",
            "create",
            "--name",
            "Chicken Salad Sandwiches",
            "--meal-type",
            "lunch",
            "--effort",
            "2",
            "--url",
            "https://example.com",
            "--ingredients-json",
            r#"[{"ingredient_id":"chicken","quantity":1,"unit":"lb"}]"#,
        ])
        .env("BRADOS_APPCHECK_TOKEN", "test-token")
        .env("BRADOS_API_URL", base_url)
        .output()
        .unwrap();

    assert_eq!(output.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&output.stderr);
    let parsed: serde_json::Value = serde_json::from_str(stderr.trim())
        .unwrap_or_else(|e| panic!("stderr is not valid JSON: {e}\nstderr was: {stderr}"));
    assert_eq!(
        parsed["error"]["code"],
        "RECIPE_CREATE_FAILED_AFTER_MEAL_CREATE"
    );
    let message = parsed["error"]["message"].as_str().unwrap();
    assert!(message.contains("meal_partial"), "message was: {message}");
    assert!(
        message.contains("brados recipes create --meal-id 'meal_partial'"),
        "message was: {message}"
    );

    let requests = server.join().unwrap();
    assert_eq!(requests.len(), 2);
    assert_eq!(requests[0].path, "/meals");
    assert_eq!(requests[1].path, "/recipes");
}

#[test]
fn unknown_subcommand_exits_two() {
    let output = brados_bin().arg("nonexistent").output().unwrap();
    // clap exits with code 2 for usage errors
    assert_eq!(
        output.status.code(),
        Some(2),
        "expected exit 2 for unknown subcommand, got {:?}",
        output.status
    );
}

#[test]
fn critique_and_revise_send_structured_context_and_preserve_outcomes() {
    let context = r#"{"original_request":"No dinner Tuesday","interpretation":"Keep Tuesday empty","calendar_context":"Dinner out","planning_week_start":"2026-09-21"}"#;
    for action in ["critique", "revise"] {
        let response = serde_json::json!({"success": true, "data": {
            "plan": [], "explanation": "Which Tuesday?", "operations": [], "errors": [],
            "outcome": "clarification_required", "recency_reconciled": false
        }})
        .to_string();
        let (base_url, server) = spawn_json_server(vec![response]);
        let output = brados_bin()
            .args([
                "mealplan",
                action,
                "sess_context",
                "Adjust Tuesday",
                "--context-json",
                context,
            ])
            .env("BRADOS_APPCHECK_TOKEN", "test-token")
            .env("BRADOS_API_URL", base_url)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let stdout: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(stdout["outcome"], "clarification_required");
        let requests = server.join().unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].method, "POST");
        assert_eq!(
            requests[0].path,
            format!("/mealplans/sess_context/{action}")
        );
        assert_eq!(
            requests[0].body,
            serde_json::json!({
                "critique": "Adjust Tuesday", "context": serde_json::from_str::<serde_json::Value>(context).unwrap()
            })
        );
    }
}

#[test]
fn critique_and_revise_keep_legacy_request_and_response_compatible() {
    for action in ["critique", "revise"] {
        let response = serde_json::json!({"success": true, "data": {
            "plan": [], "explanation": "No change", "operations": [], "errors": [],
            "recency_reconciled": false
        }})
        .to_string();
        let (base_url, server) = spawn_json_server(vec![response]);
        let output = brados_bin()
            .args(["mealplan", action, "sess_legacy", "Looks good"])
            .env("BRADOS_APPCHECK_TOKEN", "test-token")
            .env("BRADOS_API_URL", base_url)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let stdout: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(stdout["explanation"], "No change");
        assert!(stdout.get("outcome").is_none());
        let requests = server.join().unwrap();
        assert_eq!(
            requests[0].body,
            serde_json::json!({"critique": "Looks good"})
        );
    }
}

#[test]
fn critique_and_revise_reject_non_object_context_before_request() {
    for action in ["critique", "revise"] {
        for context in ["[]", "null", r#""unstructured context""#, "{broken"] {
            let output = brados_bin()
                .args([
                    "mealplan",
                    action,
                    "sess_invalid",
                    "Change dinner",
                    "--context-json",
                    context,
                ])
                .env("BRADOS_APPCHECK_TOKEN", "test-token")
                .env("BRADOS_API_URL", "http://127.0.0.1:1")
                .output()
                .unwrap();
            assert_eq!(output.status.code(), Some(1));
            let stderr: serde_json::Value = serde_json::from_slice(&output.stderr).unwrap();
            assert_eq!(stderr["error"]["code"], "DESERIALIZE_ERROR");
            assert!(stderr["error"]["message"]
                .as_str()
                .unwrap()
                .contains("context"));
        }
    }
}

#[test]
fn lifting_commands_use_the_app_routes() {
    let cases = [
        ("exercises list", "GET", "/exercises"),
        ("exercises get e", "GET", "/exercises/e"),
        ("exercises history e", "GET", "/exercises/e/history"),
        ("exercises create --name Squat", "POST", "/exercises"),
        (
            "exercises edit e --weight-increment 2.5",
            "PUT",
            "/exercises/e",
        ),
        ("exercises delete e", "DELETE", "/exercises/e"),
        ("plans list", "GET", "/plans"),
        ("plans get p", "GET", "/plans/p"),
        ("plans create --name Strength", "POST", "/plans"),
        ("plans edit p --duration-weeks 6", "PUT", "/plans/p"),
        ("plans delete p", "DELETE", "/plans/p"),
        ("plan-day list p", "GET", "/plans/p/days"),
        ("plan-day get p d", "GET", "/plans/p/days/d/definition"),
        (
            "plan-day delete p d",
            "DELETE",
            "/plans/p/days/d/definition",
        ),
        ("mesocycles list", "GET", "/mesocycles"),
        ("mesocycles get m", "GET", "/mesocycles/m"),
        ("mesocycles active", "GET", "/mesocycles/active"),
        (
            "mesocycles create --plan-id p --start-date 2030-01-01",
            "POST",
            "/mesocycles",
        ),
        ("mesocycles start m", "PUT", "/mesocycles/m/start"),
        ("mesocycles complete m", "PUT", "/mesocycles/m/complete"),
        ("mesocycles cancel m", "PUT", "/mesocycles/m/cancel"),
        ("workouts get w", "GET", "/workouts/w"),
        ("workouts today", "GET", "/workouts/today"),
        ("workouts start w", "PUT", "/workouts/w/start"),
        ("workouts complete w", "PUT", "/workouts/w/complete"),
        (
            "workouts reschedule w --date 2032-02-29",
            "PUT",
            "/workouts/w/reschedule",
        ),
        ("workouts skip w", "PUT", "/workouts/w/skip"),
        (
            "workouts add-set w e",
            "POST",
            "/workouts/w/exercises/e/sets/add",
        ),
        (
            "workouts remove-set w e",
            "DELETE",
            "/workouts/w/exercises/e/sets/remove",
        ),
        (
            "workout-sets log s --actual-reps 6 --actual-weight 135",
            "PUT",
            "/workout-sets/s/log",
        ),
        ("workout-sets skip s", "PUT", "/workout-sets/s/skip"),
        ("workout-sets unlog s", "PUT", "/workout-sets/s/unlog"),
    ];
    for (args, method, path) in cases {
        let (url, server) = spawn_json_server(vec![r#"{"success":true,"data":null}"#.into()]);
        let output = brados_bin()
            .args(args.split_whitespace())
            .env("BRADOS_API_URL", url)
            .env("BRADOS_APPCHECK_TOKEN", "test")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{args}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let request = server.join().unwrap().pop().unwrap();
        assert_eq!(
            (request.method.as_str(), request.path.as_str()),
            (method, path)
        );
        if args.starts_with("exercises create") {
            assert_eq!(request.body, serde_json::json!({"name":"Squat"}));
        }
        if args.starts_with("workouts reschedule") {
            assert_eq!(
                request.body,
                serde_json::json!({"scheduled_date":"2032-02-29"})
            );
        }
        if args.starts_with("workout-sets log") {
            assert_eq!(
                request.body,
                serde_json::json!({"actual_reps":6,"actual_weight":135.0})
            );
        }
    }
}

#[test]
fn lifting_history_calendar_and_block_length() {
    let results = [
        serde_json::json!([{"id":"old","status":"completed","completed_at":"2026-02-01"},{"id":"new","status":"completed","completed_at":"2026-03-01"},{"status":"pending"}]),
        serde_json::json!({"days":{"2026-03-01":{"activities":[{"type":"workout","id":"workout-new","date":"2026-03-01","summary":{"dayName":"A"}},{"type":"cycling"}]}}}),
        serde_json::json!({"weeks":[{"workouts":[{"id":"open","status":"pending","scheduled_date":"2026-03-03","plan_day_name":"B"},{"id":"new","status":"completed","scheduled_date":"2026-03-01"},{"id":"outside","scheduled_date":"2026-04-01"}]}]}),
        serde_json::json!({"duration_weeks":12}),
    ];
    let (url, server) = spawn_json_server(
        results
            .into_iter()
            .map(|data| serde_json::json!({"success":true,"data":data}).to_string())
            .collect(),
    );
    let invoke = |args: &str| {
        let output = brados_bin()
            .args(args.split_whitespace())
            .env("BRADOS_API_URL", &url)
            .env("BRADOS_APPCHECK_TOKEN", "test")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()
    };
    let history = invoke("workouts list");
    assert_eq!(history.as_array().unwrap().len(), 2);
    assert_eq!(history[0]["id"], "new");
    let calendar = invoke("calendar 2026-03");
    assert_eq!(calendar.as_array().unwrap().len(), 2);
    assert_eq!(calendar[0]["id"], "new");
    assert_eq!(calendar[1]["id"], "open");
    assert_eq!(
        invoke("mesocycles create --plan-id p --start-date 2026-03-01 --weeks 12")
            ["duration_weeks"],
        12
    );
    let requests = server.join().unwrap();
    assert!(requests[1].path.starts_with("/calendar/2026/03?tz="));
    assert_eq!(requests[3].body["duration_weeks"], 12);
}

#[test]
fn plan_day_file_round_trip_and_validation() {
    let path = std::env::temp_dir().join(format!("brados-plan-day-{}.json", std::process::id()));
    let day = serde_json::json!({"name":"Lower A","day_of_week":1,"sort_order":0,"exercises":[{"exercise_id":"squat","sets":3}]});
    std::fs::write(&path, day.to_string()).unwrap();
    let (url, server) = spawn_json_server(vec![r#"{"success":true,"data":{"id":"d"}}"#.into(); 2]);
    for args in [
        vec!["plan-day", "create", "p"],
        vec!["plan-day", "edit", "p", "d"],
    ] {
        let output = brados_bin()
            .args(args)
            .arg("--file")
            .arg(&path)
            .env("BRADOS_API_URL", &url)
            .env("BRADOS_APPCHECK_TOKEN", "test")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    std::fs::remove_file(path).unwrap();
    let requests = server.join().unwrap();
    assert_eq!(requests[0].path, "/plans/p/days/definition");
    assert_eq!(requests[1].path, "/plans/p/days/d/definition");
    assert!(requests.iter().all(|r| r.body == day));
    for args in [
        "exercises edit e",
        "calendar 2026-99",
        "mesocycles create --weeks 0 --plan-id p --start-date 2030-01-01",
        "exercises get ../plans",
    ] {
        assert!(!brados_bin()
            .args(args.split_whitespace())
            .env("BRADOS_APPCHECK_TOKEN", "test")
            .env("BRADOS_API_URL", &url)
            .output()
            .unwrap()
            .status
            .success());
    }
}

#[test]
fn training_reads_return_server_values() {
    for (args, path) in [
        (vec!["training", "consistency"], "/training/consistency"),
        (
            vec![
                "training",
                "calendar",
                "--from",
                "2026-06-18",
                "--to",
                "2026-06-18",
            ],
            "/training/calendar?from=2026-06-18&to=2026-06-18",
        ),
    ] {
        let (url, server) = spawn_json_server(vec![
            r#"{"success":true,"data":{"current":9,"revision":"late"}}"#.to_string(),
        ]);
        let output = brados_bin()
            .args(args)
            .env("BRADOS_API_URL", url)
            .env("BRADOS_APPCHECK_TOKEN", "test")
            .output()
            .unwrap();
        assert!(output.status.success(), "{:?}", output.stderr);
        assert!(String::from_utf8(output.stdout).unwrap().contains("late"));
        let requests = server.join().unwrap();
        assert_eq!(requests[0].path, path);
    }
}

#[test]
fn training_reads_preserve_paused_vacation_projection_fields() {
    let response = serde_json::json!({
        "success": true,
        "data": {
            "current": 4,
            "revision": "late",
            "policy_revision": 12,
            "calendar": [{
                "date": "2027-01-18",
                "status": "paused",
                "reason": "vacation",
                "credit": 0,
                "adherence": "excluded"
            }]
        }
    })
    .to_string();
    let (url, server) = spawn_json_server(vec![response.clone(), response]);
    for args in [
        vec!["training", "consistency"],
        vec![
            "training",
            "calendar",
            "--from",
            "2027-01-18",
            "--to",
            "2027-01-24",
        ],
    ] {
        let output = brados_bin()
            .args(args)
            .env("BRADOS_API_URL", &url)
            .env("BRADOS_APPCHECK_TOKEN", "test")
            .output()
            .unwrap();
        assert!(output.status.success(), "{:?}", output.stderr);
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(result["policy_revision"], 12);
        assert_eq!(result["calendar"][0]["status"], "paused");
        assert_eq!(result["calendar"][0]["adherence"], "excluded");
    }
    assert_eq!(server.join().unwrap().len(), 2);
}

#[test]
fn health_sync_history_help_exposes_all_read_commands_and_common_options() {
    let top = brados_bin()
        .args(["health-sync", "--help"])
        .output()
        .unwrap();
    assert!(top.status.success());
    let top_help = String::from_utf8_lossy(&top.stdout);
    for command in [
        "status",
        "daily-movement",
        "workouts",
        "measurements",
        "overnight-vitals",
        "recovery",
        "baseline",
    ] {
        assert!(
            top_help.contains(command),
            "missing {command} in help:\n{top_help}"
        );
    }

    let measurements = brados_bin()
        .args(["health-sync", "measurements", "--help"])
        .output()
        .unwrap();
    assert!(measurements.status.success());
    let measurements_help = String::from_utf8_lossy(&measurements.stdout);
    for text in [
        "--record-type",
        "body-fat-percentage",
        "lean-body-mass-kg",
        "vo2-max",
        "heart-rate-recovery-one-minute",
        "--limit",
        "--cursor",
        "--all",
        "--start",
        "--end",
    ] {
        assert!(
            measurements_help.contains(text),
            "missing {text} in measurements help:\n{measurements_help}"
        );
    }
}

#[test]
fn health_sync_history_status_preserves_metadata_and_uses_app_check() {
    let status_data = serde_json::json!({
        "schemaVersion": 1,
        "configured": true,
        "enrolled": true,
        "enabled": true,
        "generation": 7,
        "reportingTimeZone": "America/New_York",
        "lastSuccessfulCommitAt": "2026-03-08T12:34:56.789Z",
        "deletionPending": false,
        "disconnectedAt": null,
        "groups": {
            "dailyMovement": {
                "group": "dailyMovement",
                "availability": "full",
                "coverageStart": "2026-03-01",
                "coverageEnd": "2026-03-08",
                "lastSuccessfulCommitAt": "2026-03-08T12:34:56.789Z",
                "reducerVersion": "v3",
                "progress": null
            }
        },
        "syntheticExtra": {"nullable": null}
    });
    let (url, server) = spawn_json_server(vec![
        serde_json::json!({"success": true, "data": status_data}).to_string(),
    ]);
    let output = brados_bin()
        .args(["health-sync", "status"])
        .env("BRADOS_API_URL", url)
        .env("BRADOS_APPCHECK_TOKEN", "test-token")
        .output()
        .unwrap();

    assert!(
        output.status.success(),
        "stderr was {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(stdout, status_data);
    let requests = server.join().unwrap();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].method, "GET");
    assert_eq!(requests[0].path, "/health-sync/history/v1/status");
    assert_eq!(
        requests[0]
            .headers
            .get("x-firebase-appcheck")
            .map(String::as_str),
        Some("test-token")
    );
}

#[test]
fn health_sync_history_read_routes_preserve_pages_and_encode_filters() {
    let cases = [
        (
            vec![
                "health-sync",
                "daily-movement",
                "--start",
                "2026-03-01",
                "--end",
                "2026-03-08",
                "--limit",
                "50",
            ],
            "/api/dev/health-sync/history/v1/daily-movement?start=2026-03-01&end=2026-03-08&limit=50",
            serde_json::json!({
                "items": [{
                    "date": "2026-03-08",
                    "steps": 8123,
                    "walkingMinutes": null,
                    "coverage": "partial",
                    "sourceExtra": null,
                    "extra": {"nested": [1, null, "kept"]}
                }],
                "nextCursor": "daily-next"
            }),
        ),
        (
            vec![
                "health-sync",
                "workouts",
                "--start",
                "2026-03-01T00:00:00+05:30",
                "--end",
                "2026-03-08T23:59:59-04:00",
                "--limit",
                "25",
            ],
            "/api/dev/health-sync/history/v1/workouts?start=2026-03-01T00%3A00%3A00%2B05%3A30&end=2026-03-08T23%3A59%3A59-04%3A00&limit=25",
            serde_json::json!({
                "items": [{
                    "sampleId": "workout-sample",
                    "activityType": "hiking",
                    "startAt": "2026-03-08T10:15:30.123Z",
                    "endAt": "2026-03-08T11:45:30.123Z",
                    "durationSeconds": 5400,
                    "distanceMeters": null,
                    "sourceName": null,
                    "sourceBundle": "com.example.synthetic",
                    "canonicalMatch": null,
                    "extra": "preserved"
                }],
                "nextCursor": null
            }),
        ),
        (
            vec![
                "health-sync",
                "overnight-vitals",
                "--start",
                "2026-03-01",
                "--end",
                "2026-03-08",
                "--limit",
                "15",
                "--cursor",
                "page/one?branch=+2",
            ],
            "/api/dev/health-sync/history/v1/overnight-vitals?start=2026-03-01&end=2026-03-08&limit=15&cursor=page%2Fone%3Fbranch%3D%2B2",
            serde_json::json!({
                "items": [{
                    "wakeDate": "2026-03-08",
                    "sleepStartAt": null,
                    "sleepEndAt": "2026-03-08T11:45:00Z",
                    "respiratoryRateMedianBreathsPerMin": 14.5,
                    "wristTemperatureCelsius": null,
                    "wristTemperatureDeviceRevision": null
                }],
                "nextCursor": null
            }),
        ),
    ];

    for (args, expected_path, page_data) in cases {
        let (url, server) = spawn_json_server(vec![
            serde_json::json!({"success": true, "data": page_data}).to_string(),
        ]);
        let output = brados_bin()
            .args(args)
            .env("BRADOS_API_URL", format!("{url}/api/dev"))
            .env("BRADOS_APPCHECK_TOKEN", "test")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "stderr was {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let stdout: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(stdout, page_data);
        let requests = server.join().unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].path, expected_path);
        assert_eq!(
            requests[0]
                .headers
                .get("x-firebase-appcheck")
                .map(String::as_str),
            Some("test")
        );
    }
}

#[test]
fn health_sync_history_measurements_map_cli_record_types_to_api_values() {
    for (cli_type, api_type) in [
        ("body-fat-percentage", "bodyFatPercentage"),
        ("lean-body-mass-kg", "leanBodyMassKg"),
        ("vo2-max", "vo2Max"),
        (
            "heart-rate-recovery-one-minute",
            "heartRateRecoveryOneMinute",
        ),
    ] {
        let page = serde_json::json!({"items": [], "nextCursor": null});
        let (url, server) = spawn_json_server(vec![
            serde_json::json!({"success": true, "data": page}).to_string(),
        ]);
        let output = brados_bin()
            .args([
                "health-sync",
                "measurements",
                "--record-type",
                cli_type,
                "--start",
                "2026-03-01T00:00:00+02:00",
                "--end",
                "2026-03-08T23:59:59Z",
                "--limit",
                "10",
            ])
            .env("BRADOS_API_URL", url)
            .env("BRADOS_APPCHECK_TOKEN", "test")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{cli_type}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let stdout: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(stdout, page);
        let requests = server.join().unwrap();
        assert_eq!(
            requests[0].path,
            format!(
                "/health-sync/history/v1/measurements?start=2026-03-01T00%3A00%3A00%2B02%3A00&end=2026-03-08T23%3A59%3A59Z&recordType={api_type}&limit=10"
            )
        );
    }
}

#[test]
fn health_sync_history_without_all_returns_one_page_and_preserves_empty_data() {
    let page = serde_json::json!({
        "items": [{"id": "only-page", "nullable": null}],
        "nextCursor": "opaque/cursor?x=+1"
    });
    let (url, server) = spawn_json_server(vec![
        serde_json::json!({"success": true, "data": page}).to_string()
    ]);
    let output = brados_bin()
        .args(["health-sync", "daily-movement", "--limit", "1"])
        .env("BRADOS_API_URL", url)
        .env("BRADOS_APPCHECK_TOKEN", "test")
        .output()
        .unwrap();
    assert!(output.status.success());
    let stdout: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(stdout, page);
    let requests = server.join().unwrap();
    assert_eq!(requests.len(), 1);
    assert_eq!(
        requests[0].path,
        "/health-sync/history/v1/daily-movement?limit=1"
    );

    let empty = serde_json::json!({"items": [], "nextCursor": null});
    let (url, server) = spawn_json_server(vec![
        serde_json::json!({"success": true, "data": empty}).to_string(),
    ]);
    let output = brados_bin()
        .args(["health-sync", "overnight-vitals"])
        .env("BRADOS_API_URL", url)
        .env("BRADOS_APPCHECK_TOKEN", "test")
        .output()
        .unwrap();
    assert!(output.status.success());
    assert_eq!(
        String::from_utf8_lossy(&output.stdout).trim(),
        r#"{"items":[],"nextCursor":null}"#
    );
    server.join().unwrap();
}

#[test]
fn health_sync_history_all_follows_encoded_cursors_and_aggregates_in_order() {
    let first = serde_json::json!({
        "items": [{"order": 1}, {"order": 2, "nullable": null}],
        "nextCursor": "next/one?x=1&plus=+100%",
        "pageExtra": "kept"
    });
    let second = serde_json::json!({
        "items": [{"order": 3}],
        "nextCursor": null
    });
    let (url, server) = spawn_json_server(vec![
        serde_json::json!({"success": true, "data": first}).to_string(),
        serde_json::json!({"success": true, "data": second}).to_string(),
    ]);
    let output = brados_bin()
        .args([
            "health-sync",
            "daily-movement",
            "--start",
            "2026-03-01",
            "--end",
            "2026-03-08",
            "--limit",
            "2",
            "--cursor",
            "seed/cursor?x=+1",
            "--all",
        ])
        .env("BRADOS_API_URL", url)
        .env("BRADOS_APPCHECK_TOKEN", "test")
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "stderr was {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        stdout,
        serde_json::json!({
            "items": [{"order": 1}, {"order": 2, "nullable": null}, {"order": 3}],
            "nextCursor": null,
            "pageExtra": "kept"
        })
    );
    let requests = server.join().unwrap();
    assert_eq!(requests.len(), 2);
    assert_eq!(
        requests[0].path,
        "/health-sync/history/v1/daily-movement?start=2026-03-01&end=2026-03-08&limit=2&cursor=seed%2Fcursor%3Fx%3D%2B1"
    );
    assert_eq!(
        requests[1].path,
        "/health-sync/history/v1/daily-movement?start=2026-03-01&end=2026-03-08&limit=2&cursor=next%2Fone%3Fx%3D1%26plus%3D%2B100%25"
    );
}

#[test]
fn health_sync_history_all_rejects_repeated_cursors_without_partial_output() {
    let repeated = serde_json::json!({
        "items": [{"order": 1}],
        "nextCursor": "same-cursor"
    });
    let (url, server) = spawn_json_server(vec![
        serde_json::json!({"success": true, "data": repeated}).to_string(),
        serde_json::json!({"success": true, "data": {
            "items": [{"order": 2}],
            "nextCursor": "same-cursor"
        }})
        .to_string(),
    ]);
    let output = brados_bin()
        .args(["health-sync", "daily-movement", "--all"])
        .env("BRADOS_API_URL", url)
        .env("BRADOS_APPCHECK_TOKEN", "test")
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(1));
    assert!(output.stdout.is_empty());
    let stderr = String::from_utf8_lossy(&output.stderr);
    let parsed: serde_json::Value = serde_json::from_str(stderr.trim()).unwrap();
    assert!(parsed["error"]["message"]
        .as_str()
        .unwrap()
        .contains("repeated cursor"));
    assert_eq!(server.join().unwrap().len(), 2);
}

#[test]
fn health_sync_history_rejects_malformed_pages() {
    let malformed_pages = [
        serde_json::json!({"success": true, "data": {"nextCursor": null}}),
        serde_json::json!({"success": true, "data": {"items": [], "nextCursor": false}}),
        serde_json::json!({"success": true, "data": {"items": [null], "nextCursor": null}}),
        serde_json::json!({"success": true, "data": null}),
    ];
    for body in malformed_pages {
        let (url, server) = spawn_json_server(vec![body.to_string()]);
        let output = brados_bin()
            .args(["health-sync", "workouts"])
            .env("BRADOS_API_URL", url)
            .env("BRADOS_APPCHECK_TOKEN", "test")
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(1), "body: {body}");
        assert!(output.stdout.is_empty());
        let stderr = String::from_utf8_lossy(&output.stderr);
        let parsed: serde_json::Value = serde_json::from_str(stderr.trim()).unwrap();
        assert_eq!(parsed["error"]["code"], "DESERIALIZE_ERROR");
        assert!(parsed["error"]["message"]
            .as_str()
            .unwrap()
            .contains("history page"));
        server.join().unwrap();
    }
}

#[test]
fn health_sync_history_all_surfaces_later_request_failure_without_partial_output() {
    let first = serde_json::json!({"items": [{"order": 1}], "nextCursor": "page-2"});
    let (url, server) = spawn_http_server(vec![
        (
            200,
            serde_json::json!({"success": true, "data": first}).to_string(),
        ),
        (
            503,
            r#"{"success":false,"error":{"code":"UNAVAILABLE","message":"retry later"}}"#
                .to_string(),
        ),
    ]);
    let output = brados_bin()
        .args(["health-sync", "workouts", "--all"])
        .env("BRADOS_API_URL", url)
        .env("BRADOS_APPCHECK_TOKEN", "test")
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(1));
    assert!(output.stdout.is_empty());
    let stderr = String::from_utf8_lossy(&output.stderr);
    let parsed: serde_json::Value = serde_json::from_str(stderr.trim()).unwrap();
    assert_eq!(parsed["error"]["code"], "UNAVAILABLE");
    assert_eq!(server.join().unwrap().len(), 2);
}

#[test]
fn health_sync_history_rejects_out_of_range_limits_before_requesting() {
    for limit in ["0", "201"] {
        let output = brados_bin()
            .args(["health-sync", "measurements", "--limit", limit])
            .env("BRADOS_APPCHECK_TOKEN", "test")
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2));
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(stderr.contains("1"), "stderr was {stderr}");
        assert!(stderr.contains("200"), "stderr was {stderr}");
    }
}

#[test]
fn existing_health_sync_commands_keep_their_paths_and_output_shapes() {
    let cases = [
        (
            vec!["health-sync", "recovery", "--date", "2026-03-22"],
            "/health-sync/recovery?date=2026-03-22",
            serde_json::json!({"date": "2026-03-22", "score": 81}),
        ),
        (
            vec!["health-sync", "recovery-history", "--days", "7"],
            "/health-sync/recovery/history?days=7",
            serde_json::json!([{"date": "2026-03-22"}]),
        ),
        (
            vec!["health-sync", "baseline"],
            "/health-sync/baseline",
            serde_json::json!({"hrvMedian": 42, "rhrMedian": 55}),
        ),
        (
            vec!["health-sync", "weight", "--days", "30"],
            "/health-sync/weight?days=30",
            serde_json::json!([{"weight": 180.5}]),
        ),
        (
            vec!["health-sync", "hrv", "--days", "30"],
            "/health-sync/hrv?days=30",
            serde_json::json!([{"hrv": 44}]),
        ),
        (
            vec!["health-sync", "rhr", "--days", "30"],
            "/health-sync/rhr?days=30",
            serde_json::json!([{"rhr": 54}]),
        ),
        (
            vec!["health-sync", "sleep", "--days", "30"],
            "/health-sync/sleep?days=30",
            serde_json::json!([{"hours": 7.5}]),
        ),
    ];
    let responses = cases
        .iter()
        .map(|(_, _, data)| serde_json::json!({"success": true, "data": data}).to_string())
        .collect();
    let (url, server) = spawn_json_server(responses);
    for (args, _, data) in &cases {
        let output = brados_bin()
            .args(args)
            .env("BRADOS_API_URL", &url)
            .env("BRADOS_APPCHECK_TOKEN", "test")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "stderr was {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let stdout: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(&stdout, data);
    }
    let requests = server.join().unwrap();
    assert_eq!(requests.len(), cases.len());
    for (request, (_, expected_path, _)) in requests.iter().zip(cases.iter()) {
        assert_eq!(&request.path, expected_path);
    }
}
