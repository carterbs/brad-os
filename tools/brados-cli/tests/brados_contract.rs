use std::process::Command;
use std::{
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
    body: serde_json::Value,
}

fn spawn_json_server(response_bodies: Vec<String>) -> (String, JoinHandle<Vec<RecordedRequest>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let handle = thread::spawn(move || {
        let mut requests = Vec::new();
        for response_body in response_bodies {
            let (mut stream, _) = listener.accept().unwrap();
            requests.push(read_request(&mut stream));
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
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

    let headers = String::from_utf8_lossy(&bytes[..header_end]);
    let mut lines = headers.lines();
    let request_line = lines.next().unwrap();
    let mut request_parts = request_line.split_whitespace();
    let method = request_parts.next().unwrap().to_string();
    let path = request_parts.next().unwrap().to_string();
    let content_length = headers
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

    RecordedRequest { method, path, body }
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
