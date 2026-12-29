use serde_json::Value;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::{Command, Output};
use std::thread::{self, JoinHandle};
use std::time::Duration;

#[derive(Debug)]
struct RecordedRequest {
    method: String,
    path: String,
    headers: HashMap<String, String>,
    raw_body: String,
    body: Value,
}

struct ResponseSpec {
    status: u16,
    body: String,
    headers: Vec<(String, String)>,
}

impl ResponseSpec {
    fn json(status: u16, body: &str) -> Self {
        Self {
            status,
            body: body.to_string(),
            headers: vec![("Content-Type".to_string(), "application/json".to_string())],
        }
    }

    fn redirect(status: u16, location: String) -> Self {
        Self {
            status,
            body: String::new(),
            headers: vec![("Location".to_string(), location)],
        }
    }
}

fn spawn_server(specs: Vec<ResponseSpec>) -> (String, JoinHandle<Vec<RecordedRequest>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let handle = thread::spawn(move || {
        let mut requests = Vec::new();
        for spec in specs {
            let (mut stream, _) = listener.accept().unwrap();
            requests.push(read_request(&mut stream));
            let reason = match spec.status {
                200 => "OK",
                302 => "Found",
                404 => "Not Found",
                500 => "Internal Server Error",
                _ => "Status",
            };
            let mut response = format!(
                "HTTP/1.1 {} {}\r\nContent-Length: {}\r\nConnection: close\r\n",
                spec.status,
                reason,
                spec.body.len()
            );
            for (name, value) in spec.headers {
                response.push_str(&format!("{name}: {value}\r\n"));
            }
            response.push_str("\r\n");
            response.push_str(&spec.body);
            stream.write_all(response.as_bytes()).unwrap();
        }
        requests
    });
    (format!("http://{address}"), handle)
}

fn read_request(stream: &mut TcpStream) -> RecordedRequest {
    stream
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    let mut bytes = Vec::new();
    let mut buffer = [0_u8; 4096];
    let header_end = loop {
        let count = stream.read(&mut buffer).unwrap();
        assert!(count > 0, "client closed connection before headers");
        bytes.extend_from_slice(&buffer[..count]);
        if let Some(index) = bytes.windows(4).position(|window| window == b"\r\n\r\n") {
            break index + 4;
        }
    };
    let header_text = String::from_utf8_lossy(&bytes[..header_end]).to_string();
    let mut lines = header_text.lines();
    let request_line = lines.next().unwrap();
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap().to_string();
    let path = parts.next().unwrap().to_string();
    let headers: HashMap<String, String> = lines
        .filter_map(|line| {
            let (name, value) = line.split_once(':')?;
            Some((name.to_ascii_lowercase(), value.trim().to_string()))
        })
        .collect();
    let content_length = headers
        .get("content-length")
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(0);
    while bytes.len() < header_end + content_length {
        let count = stream.read(&mut buffer).unwrap();
        assert!(count > 0, "client closed connection before body");
        bytes.extend_from_slice(&buffer[..count]);
    }
    let raw_body =
        String::from_utf8_lossy(&bytes[header_end..header_end + content_length]).to_string();
    let body = serde_json::from_str(&raw_body).unwrap_or(Value::Null);
    RecordedRequest {
        method,
        path,
        headers,
        raw_body,
        body,
    }
}

fn brados() -> Command {
    Command::new(env!("CARGO_BIN_EXE_brados"))
}

fn run_meals_get(base_url: &str, telemetry_env: &[(&str, &str)]) -> Output {
    let mut command = brados();
    command
        .args(["meals", "get", "synthetic-sensitive-id"])
        .env("BRADOS_APPCHECK_TOKEN", "synthetic-appcheck-token")
        .env("BRADOS_API_URL", base_url)
        .env_remove("BRADOS_TELEMETRY_ENABLED")
        .env_remove("BRADOS_TELEMETRY_PROVIDER")
        .env_remove("BRADOS_OTEL_BASE_URL")
        .env_remove("BRAD_OS_QA_ID");
    for (key, value) in telemetry_env {
        command.env(key, value);
    }
    command.output().unwrap()
}

fn meal_response() -> String {
    r#"{"success":true,"data":{"id":"synthetic-sensitive-id","name":"Secret Meal Name","meal_type":"dinner","audience":"family","effort":2,"has_red_meat":false,"prep_ahead":false,"url":"https://private.example/secret-recipe","created_at":"2026-12-28T00:00:00Z","updated_at":"2026-12-28T00:00:00Z"}}"#.to_string()
}

fn assert_success(output: &Output) {
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(output.stderr.is_empty());
    let parsed: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(parsed["id"], "synthetic-sensitive-id");
}

#[test]
fn local_collector_captures_allowlisted_correlated_batches_without_sensitive_data() {
    let (api_url, api_handle) = spawn_server(vec![ResponseSpec::json(200, &meal_response())]);
    let (collector_url, collector_handle) = spawn_server(vec![
        ResponseSpec::json(200, "{}"),
        ResponseSpec::json(200, "{}"),
        ResponseSpec::json(200, "{}"),
    ]);

    let output = run_meals_get(
        &format!("{api_url}/api/dev"),
        &[
            ("BRADOS_TELEMETRY_ENABLED", "1"),
            ("BRADOS_OTEL_BASE_URL", &collector_url),
            ("BRAD_OS_QA_ID", "synthetic-qa-01"),
        ],
    );
    assert_success(&output);

    let api_requests = api_handle.join().unwrap();
    let collector_requests = collector_handle.join().unwrap();
    assert_eq!(api_requests.len(), 1);
    let traceparent = api_requests[0]
        .headers
        .get("traceparent")
        .expect("traceparent header");
    let trace_parts: Vec<&str> = traceparent.split('-').collect();
    assert_eq!(trace_parts.len(), 4);
    assert_eq!(trace_parts[0], "00");
    assert_eq!(trace_parts[1].len(), 32);
    assert_eq!(trace_parts[2].len(), 16);
    assert_eq!(
        api_requests[0]
            .headers
            .get("x-firebase-appcheck")
            .map(String::as_str),
        Some("synthetic-appcheck-token")
    );

    assert_eq!(collector_requests.len(), 3);
    let paths: Vec<&str> = collector_requests
        .iter()
        .map(|request| request.path.as_str())
        .collect();
    assert_eq!(paths, vec!["/v1/traces", "/v1/logs", "/v1/metrics"]);
    for request in &collector_requests {
        assert_eq!(request.method, "POST");
        assert!(request.headers.contains_key("content-type"));
        assert!(!request.headers.contains_key("x-firebase-appcheck"));
    }

    let traces = &collector_requests[0].body;
    let logs = &collector_requests[1].body;
    let metrics = &collector_requests[2].body;
    let resource_attrs = &traces["resourceSpans"][0]["resource"]["attributes"];
    let resource_map: HashMap<&str, &str> = resource_attrs
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|entry| {
            Some((
                entry["key"].as_str()?,
                entry["value"]["stringValue"].as_str()?,
            ))
        })
        .collect();
    assert_eq!(resource_map.get("service.name"), Some(&"brad-os-cli"));
    assert_eq!(resource_map.get("deployment.environment.name"), Some(&"qa"));
    assert_eq!(
        resource_map.get("brad.qa.session_id"),
        Some(&"synthetic-qa-01")
    );

    let spans = traces["resourceSpans"][0]["scopeSpans"][0]["spans"]
        .as_array()
        .unwrap();
    assert_eq!(spans.len(), 2);
    let command_span = spans
        .iter()
        .find(|span| span["name"] == "cli.command")
        .unwrap();
    let http_span = spans
        .iter()
        .find(|span| span["name"] == "http.client.request")
        .unwrap();
    assert_eq!(command_span["traceId"], trace_parts[1]);
    assert_eq!(http_span["traceId"], trace_parts[1]);
    assert_eq!(http_span["spanId"], trace_parts[2]);
    assert_eq!(http_span["parentSpanId"], command_span["spanId"]);
    let http_attrs: HashMap<&str, &str> = http_span["attributes"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|entry| {
            Some((
                entry["key"].as_str()?,
                entry["value"]["stringValue"].as_str()?,
            ))
        })
        .collect();
    assert_eq!(http_attrs.get("http.route"), Some(&"/api/dev/meals/{id}"));
    assert_eq!(http_attrs.get("brados.outcome"), Some(&"success"));
    assert_eq!(http_span["status"]["code"], 1);

    let log_records = logs["resourceLogs"][0]["scopeLogs"][0]["logRecords"]
        .as_array()
        .unwrap();
    assert!(log_records.iter().any(|record| {
        record["body"]["stringValue"] == "cli.command.completed"
            && record["traceId"] == trace_parts[1]
            && record["spanId"] == command_span["spanId"]
    }));
    assert!(log_records.iter().any(|record| {
        record["body"]["stringValue"] == "cli.http_request.completed"
            && record["traceId"] == trace_parts[1]
            && record["spanId"] == trace_parts[2]
    }));

    let metric_names: Vec<&str> = metrics["resourceMetrics"][0]["scopeMetrics"][0]["metrics"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|metric| metric["name"].as_str())
        .collect();
    assert!(metric_names.contains(&"brad.cli.commands"));
    assert!(metric_names.contains(&"brad.cli.command.duration"));
    assert!(metric_names.contains(&"brad.cli.http.requests"));

    let combined = format!(
        "{}{}{}",
        collector_requests[0].raw_body,
        collector_requests[1].raw_body,
        collector_requests[2].raw_body
    );
    for sensitive in [
        "synthetic-sensitive-id",
        "Secret Meal Name",
        "private.example",
        "secret-recipe",
        "synthetic-appcheck-token",
    ] {
        assert!(
            !combined.contains(sensitive),
            "exported telemetry contained {sensitive}"
        );
    }
}

#[test]
fn export_outage_preserves_stdout_stderr_and_exit_codes() {
    let closed_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let closed_url = format!("http://{}", closed_listener.local_addr().unwrap());
    drop(closed_listener);

    let (api_url, api_handle) = spawn_server(vec![
        ResponseSpec::json(200, &meal_response()),
        ResponseSpec::json(200, &meal_response()),
    ]);
    let api_base = format!("{api_url}/api/dev");
    let baseline = run_meals_get(&api_base, &[]);
    let during_outage = run_meals_get(
        &api_base,
        &[
            ("BRADOS_TELEMETRY_ENABLED", "1"),
            ("BRADOS_OTEL_BASE_URL", &closed_url),
        ],
    );
    api_handle.join().unwrap();
    assert_success(&baseline);
    assert_success(&during_outage);
    assert_eq!(baseline.stdout, during_outage.stdout);
    assert_eq!(baseline.stderr, during_outage.stderr);
    assert_eq!(baseline.status.code(), during_outage.status.code());

    let error_body = r#"{"success":false,"error":{"code":"NOT_FOUND","message":"Meal not found"}}"#;
    let (api_url, api_handle) = spawn_server(vec![
        ResponseSpec::json(404, error_body),
        ResponseSpec::json(404, error_body),
    ]);
    let api_base = format!("{api_url}/api/dev");
    let baseline_error = run_meals_get(&api_base, &[]);
    let outage_error = run_meals_get(
        &api_base,
        &[
            ("BRADOS_TELEMETRY_ENABLED", "1"),
            ("BRADOS_OTEL_BASE_URL", &closed_url),
        ],
    );
    api_handle.join().unwrap();
    assert_eq!(baseline_error.status.code(), Some(1));
    assert_eq!(outage_error.status.code(), Some(1));
    assert_eq!(baseline_error.stdout, outage_error.stdout);
    assert_eq!(baseline_error.stderr, outage_error.stderr);
}

#[test]
fn hosted_intake_uses_appcheck_and_scopes_propagation_to_first_party_origin() {
    let (target_url, target_handle) = spawn_server(vec![ResponseSpec::json(200, &meal_response())]);
    let (api_url, api_handle) = spawn_server(vec![
        ResponseSpec::redirect(302, format!("{target_url}/redirected")),
        ResponseSpec::json(200, "{}"),
        ResponseSpec::json(200, "{}"),
        ResponseSpec::json(200, "{}"),
    ]);
    let output = run_meals_get(
        &format!("{api_url}/api/dev"),
        &[
            ("BRADOS_TELEMETRY_ENABLED", "1"),
            ("BRADOS_TELEMETRY_PROVIDER", "hosted"),
        ],
    );
    assert_success(&output);

    let target_requests = target_handle.join().unwrap();
    let api_requests = api_handle.join().unwrap();
    assert_eq!(target_requests.len(), 1);
    assert_eq!(target_requests[0].path, "/redirected");
    assert!(!target_requests[0]
        .headers
        .contains_key("x-firebase-appcheck"));
    assert!(!target_requests[0].headers.contains_key("traceparent"));

    assert_eq!(api_requests.len(), 4);
    assert_eq!(
        api_requests[0].path,
        "/api/dev/meals/synthetic-sensitive-id"
    );
    assert_eq!(
        api_requests[0]
            .headers
            .get("x-firebase-appcheck")
            .map(String::as_str),
        Some("synthetic-appcheck-token")
    );
    assert!(api_requests[0].headers.contains_key("traceparent"));
    for request in &api_requests[1..] {
        assert!(request.path.starts_with("/api/dev/telemetry/cli/v1/"));
        assert_eq!(
            request
                .headers
                .get("x-firebase-appcheck")
                .map(String::as_str),
            Some("synthetic-appcheck-token")
        );
        assert!(!request.headers.contains_key("traceparent"));
        assert!(!request.raw_body.contains("brad.qa.session_id"));
    }
}
