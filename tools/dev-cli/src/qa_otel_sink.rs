use crate::qa_http::{read_json_request, write_json_response, HttpReadError, LoopbackServer};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

const MAX_BODY_BYTES: usize = 256 * 1024;
const MAX_HEADERS_BYTES: usize = 16 * 1024;
const MAX_RECORDS: usize = 200;
const MAX_ATTRIBUTES: usize = 32;
const MAX_SCOPES: usize = 8;

const STATIC_ROUTE_SEGMENTS: &[&str] = &[
    "api",
    "internal",
    "tasks",
    "dev",
    "prod",
    "telemetry",
    "ios",
    "watch",
    "cli",
    "health",
    "exercises",
    "stretch-sessions",
    "meditation-sessions",
    "plans",
    "workouts",
    "workout-sets",
    "training",
    "calendar",
    "mesocycles",
    "barcodes",
    "meals",
    "mealplans",
    "ingredients",
    "recipes",
    "stretches",
    "guidedMeditations",
    "cycling",
    "strava",
    "today-coach",
    "health-sync",
    "active",
    "activities",
    "add",
    "backfill-streams",
    "baseline",
    "batches",
    "bulk",
    "by-meal",
    "calculate",
    "cancel",
    "categories",
    "category",
    "complete",
    "confirm",
    "consistency",
    "correction",
    "critique",
    "custom",
    "daily-movement",
    "data",
    "days",
    "default",
    "definition",
    "disconnect",
    "ef",
    "enroll",
    "exercise-order",
    "finalize",
    "ftp",
    "generate",
    "history",
    "hrv",
    "latest",
    "legacy-activities",
    "log",
    "measurements",
    "overnight-vitals",
    "planned-rides",
    "previous-session",
    "profile",
    "recommend",
    "recovery",
    "remove",
    "reschedule",
    "revise",
    "rhr",
    "schedule",
    "sets",
    "shopping-list",
    "skip",
    "sleep",
    "start",
    "stats",
    "status",
    "strava-activity",
    "streams",
    "sync",
    "today",
    "tokens",
    "training-load",
    "training-reconcile",
    "unlog",
    "v1",
    "vo2max",
    "webhook",
    "weight",
    "weight-goal",
];

const ENUM_ATTRIBUTES: &[(&str, &[&str])] = &[
    (
        "http.request.method",
        &["GET", "POST", "PUT", "DELETE", "PATCH"],
    ),
    ("brados.api.environment", &["dev", "prod"]),
    (
        "brados.operation",
        &[
            "request", "read", "write", "create", "update", "delete", "enqueue", "verify", "sync",
            "start", "end", "delivery", "launch", "generate", "critique", "revise", "finalize",
            "restore", "persist", "clear",
        ],
    ),
    (
        "brados.outcome",
        &[
            "success",
            "error",
            "cancelled",
            "unavailable",
            "queued",
            "dropped",
        ],
    ),
    (
        "error.type",
        &[
            "auth",
            "configuration",
            "network",
            "timeout",
            "http_4xx",
            "http_5xx",
            "decoding",
            "validation",
            "not_found",
            "conflict",
            "storage",
            "healthkit",
            "workout",
            "mealplan",
            "unknown",
        ],
    ),
    (
        "brados.dependency",
        &[
            "firestore",
            "cloud_tasks",
            "google_auth",
            "openai",
            "typesafe",
            "strava",
            "intervals",
            "app_check",
            "watch_connectivity",
            "collector",
            "intake",
        ],
    ),
    (
        "brados.target",
        &["api", "collector", "local_sink", "watch", "iphone"],
    ),
    (
        "brados.source",
        &[
            "api",
            "cli",
            "ios",
            "watch",
            "healthkit",
            "watch_connectivity",
            "mealplan",
        ],
    ),
    (
        "brados.command",
        &[
            "training",
            "lifting",
            "mealplan",
            "meals",
            "health-sync",
            "shoppinglist",
            "recipes",
            "ingredients",
        ],
    ),
    ("brados.signal", &["traces", "logs", "metrics"]),
    (
        "brados.reason",
        &[
            "queue_full",
            "expired",
            "configuration",
            "network",
            "timeout",
            "http_4xx",
            "http_5xx",
            "invalid_payload",
        ],
    ),
];

const SERVICES: &[&str] = &["brad-os-api", "brad-os-cli", "brad-os-ios", "brad-os-watch"];
const EVENT_NAMES: &[&str] = &[
    "api.request.completed",
    "api.dependency.completed",
    "api.internal_task.completed",
    "api.telemetry_intake.rejected",
    "telemetry.export.failed",
    "telemetry.queue.dropped",
    "cli.command.completed",
    "cli.http_request.completed",
    "ios.app.launch",
    "ios.api.request.completed",
    "ios.health_sync.completed",
    "ios.workout.failed",
    "ios.mealplan.failed",
    "watch.workout.started",
    "watch.workout.ended",
    "watch.workout.failed",
    "watch.connectivity.failed",
    "watch.rest_timer.sync.completed",
    "watch.rest_timer.sync.failed",
];
const METRIC_NAMES: &[&str] = &[
    "brad.api.requests",
    "brad.api.request.duration",
    "brad.api.errors",
    "brad.telemetry.export.failures",
    "brad.telemetry.queue.dropped",
    "brad.cli.commands",
    "brad.cli.command.duration",
    "brad.cli.http.requests",
    "brad.ios.api.requests",
    "brad.ios.api.errors",
    "brad.ios.health_sync",
    "brad.ios.workouts",
    "brad.ios.mealplans",
    "brad.ios.ux.launch.usable",
    "brad.ios.ux.today.first_data",
    "brad.ios.ux.today.last_data",
    "brad.ios.ux.today.settled",
    "brad.watch.workouts",
    "brad.watch.connectivity.failures",
    "brad.watch.rest_timer.sync",
];

pub struct SyntheticOtlpSink {
    pub base_url: String,
    pub output_dir: PathBuf,
    _server: LoopbackServer,
}

impl SyntheticOtlpSink {
    pub fn start(artifact_dir: &Path, session_id: &str) -> io::Result<Self> {
        if !valid_session_id(session_id) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid synthetic QA session id",
            ));
        }
        let output_dir = artifact_dir.join("otel");
        fs::create_dir_all(&output_dir)?;
        for name in ["traces.jsonl", "logs.jsonl", "metrics.jsonl"] {
            let path = output_dir.join(name);
            if !path.exists() {
                fs::write(path, "")?;
            }
        }
        let state_dir = output_dir.clone();
        let session = session_id.to_string();
        let server = LoopbackServer::start("brad-os-synthetic-otel", move |stream| {
            serve_connection(stream, &state_dir, &session);
        })?;
        Ok(Self {
            base_url: server.base_url.clone(),
            output_dir,
            _server: server,
        })
    }
}

fn serve_connection(mut stream: std::net::TcpStream, output_dir: &Path, session_id: &str) {
    let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(3)));
    let request = match read_json_request(&mut stream, MAX_HEADERS_BYTES, MAX_BODY_BYTES) {
        Ok(request) => request,
        Err(HttpReadError::TooLarge) => {
            write_json_response(&mut stream, 413, r#"{"error":"payload_too_large"}"#);
            return;
        }
        Err(_) => {
            write_json_response(&mut stream, 400, r#"{"error":"invalid_request"}"#);
            return;
        }
    };
    if request.path == "/v1/all" && request.method == "DELETE" {
        for name in ["traces.jsonl", "logs.jsonl", "metrics.jsonl"] {
            let _ = fs::write(output_dir.join(name), "");
        }
        write_json_response(&mut stream, 200, r#"{"cleared":true}"#);
        return;
    }
    let signal = match (request.method.as_str(), request.path.as_str()) {
        ("POST", "/v1/traces") => "traces",
        ("POST", "/v1/logs") => "logs",
        ("POST", "/v1/metrics") => "metrics",
        _ => {
            write_json_response(&mut stream, 404, r#"{"error":"not_found"}"#);
            return;
        }
    };
    let content_type = request
        .headers
        .get("content-type")
        .map(|value| value.to_ascii_lowercase())
        .unwrap_or_default();
    if !content_type.starts_with("application/json") {
        write_json_response(&mut stream, 415, r#"{"error":"content_type_invalid"}"#);
        return;
    }
    let payload: Value = match serde_json::from_slice(&request.body) {
        Ok(value) => value,
        Err(_) => {
            write_json_response(&mut stream, 400, r#"{"error":"invalid_json"}"#);
            return;
        }
    };
    match sanitize_payload(signal, &payload, session_id) {
        Ok((lines, count)) => {
            if append_lines(output_dir, signal, &lines).is_err() {
                write_json_response(&mut stream, 500, r#"{"error":"write_failed"}"#);
                return;
            }
            let body = format!(r#"{{"accepted":{count}}}"#);
            write_json_response(&mut stream, 200, &body);
        }
        Err(_) => write_json_response(&mut stream, 400, r#"{"error":"payload_not_allowed"}"#),
    }
}

fn append_lines(output_dir: &Path, signal: &str, lines: &[String]) -> io::Result<()> {
    if lines.is_empty() {
        return Ok(());
    }
    let file_name = match signal {
        "traces" => "traces.jsonl",
        "logs" => "logs.jsonl",
        _ => "metrics.jsonl",
    };
    let mut file = OpenOptions::new()
        .create(true)
        .append(true)
        .open(output_dir.join(file_name))?;
    for line in lines {
        writeln!(file, "{line}")?;
    }
    Ok(())
}

fn valid_session_id(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 64
        && value.chars().all(|character| {
            character.is_ascii_lowercase() || character.is_ascii_digit() || character == '-'
        })
}

fn valid_identifier(value: &str, max: usize) -> bool {
    !value.is_empty()
        && value.len() <= max
        && value.chars().all(|character| {
            character.is_ascii_alphanumeric()
                || matches!(character, '.' | '_' | '@' | ':' | '+' | '-')
        })
}

fn unix_nanos(value: &Value) -> Option<u128> {
    value
        .as_str()
        .and_then(|text| text.parse::<u128>().ok())
        .or_else(|| value.as_u64().map(u128::from))
        .filter(|number| *number <= 99_999_999_999_999_999_999_999_999)
}

fn unix_nanos_to_iso(value: &Value) -> String {
    let nanos = unix_nanos(value).unwrap_or(0);
    let total_seconds = nanos / 1_000_000_000;
    let millis = (nanos % 1_000_000_000) / 1_000_000;
    let days = (total_seconds / 86_400) as i64;
    let seconds = total_seconds % 86_400;
    let (year, month, day) = civil_from_days(days);
    let hour = seconds / 3_600;
    let minute = (seconds % 3_600) / 60;
    let second = seconds % 60;
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}Z")
}

fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    (if month <= 2 { y + 1 } else { y }, month as u32, day as u32)
}

fn scalar_from_value(value: &Value) -> Result<Value, &'static str> {
    let object = value.as_object().ok_or("attribute_type_invalid")?;
    if object.values().filter(|entry| !entry.is_null()).count() != 1 {
        return Err("attribute_type_invalid");
    }
    if let Some(text) = object.get("stringValue").and_then(Value::as_str) {
        return (text.len() <= 256)
            .then(|| Value::String(text.to_string()))
            .ok_or("attribute_value_invalid");
    }
    if let Some(flag) = object.get("boolValue").and_then(Value::as_bool) {
        return Ok(Value::Bool(flag));
    }
    if let Some(int_value) = object.get("intValue") {
        let parsed = match int_value {
            Value::String(text) => text.parse::<i64>().map_err(|_| "attribute_value_invalid")?,
            Value::Number(number) => number.as_i64().ok_or("attribute_value_invalid")?,
            _ => return Err("attribute_value_invalid"),
        };
        return Ok(Value::Number(parsed.into()));
    }
    if let Some(Value::Number(number)) = object.get("doubleValue") {
        if number.as_f64().is_some() {
            return Ok(Value::Number(number.clone()));
        }
    }
    Err("attribute_type_invalid")
}

fn allowed_route(route: &str) -> bool {
    if route.is_empty()
        || route.len() > 160
        || !route.starts_with('/')
        || route.contains('?')
        || route.contains('#')
        || route.contains("//")
        || route.contains('%')
    {
        return false;
    }
    let segments: Vec<&str> = route[1..].split('/').collect();
    if segments.len() < 2 || !matches!(segments[0], "api" | "internal") {
        return false;
    }
    for segment in &segments {
        if segment.is_empty() || segment.len() > 64 {
            return false;
        }
        let parameter = segment
            .strip_prefix('{')
            .and_then(|inner| inner.strip_suffix('}'))
            .is_some_and(|inner| {
                let mut chars = inner.chars();
                chars
                    .next()
                    .is_some_and(|character| character.is_ascii_alphabetic())
                    && chars.all(|character| character.is_ascii_alphanumeric() || character == '_')
            });
        if !parameter && !STATIC_ROUTE_SEGMENTS.contains(segment) {
            return false;
        }
    }
    if segments[0] == "internal" {
        return segments[1] == "tasks" && segments.len() >= 4;
    }
    segments[1] == "dev"
        || segments[1] == "prod"
        || (segments[1].starts_with('{') && segments[1].ends_with('}'))
}

fn validate_attribute(key: &str, value: &Value) -> Result<Value, &'static str> {
    let valid = match key {
        "http.route" => value.as_str().is_some_and(allowed_route),
        "http.response.status_code" => value
            .as_i64()
            .is_some_and(|code| (100..=599).contains(&code)),
        _ => ENUM_ATTRIBUTES
            .iter()
            .find(|(name, _)| *name == key)
            .is_some_and(|(_, allowed)| value.as_str().is_some_and(|text| allowed.contains(&text))),
    };
    if !valid {
        return Err(
            if ENUM_ATTRIBUTES.iter().any(|(name, _)| *name == key)
                || matches!(key, "http.route" | "http.response.status_code")
            {
                "attribute_value_invalid"
            } else {
                "attribute_not_allowed"
            },
        );
    }
    Ok(value.clone())
}

fn attributes(value: Option<&Value>) -> Result<BTreeMap<String, Value>, &'static str> {
    let mut result = BTreeMap::new();
    let Some(entries) = value else {
        return Ok(result);
    };
    let entries = entries.as_array().ok_or("attribute_type_invalid")?;
    if entries.len() > MAX_ATTRIBUTES {
        return Err("too_many_attributes");
    }
    for entry in entries {
        let key = entry
            .get("key")
            .and_then(Value::as_str)
            .ok_or("attribute_type_invalid")?;
        if result.contains_key(key) {
            return Err("duplicate_attribute");
        }
        let raw_value = entry.get("value").ok_or("attribute_type_invalid")?;
        let scalar = scalar_from_value(raw_value)?;
        result.insert(key.to_string(), validate_attribute(key, &scalar)?);
    }
    Ok(result)
}

fn optional_attributes(value: Option<&Value>) -> Result<Map<String, Value>, &'static str> {
    Ok(attributes(value)?.into_iter().collect())
}

fn sanitized_resource(
    value: Option<&Value>,
    session_id: &str,
) -> Result<(Map<String, Value>, &'static str), &'static str> {
    let mut service = None;
    let mut version = None;
    let mut deployment = None;
    let mut passthrough = Map::new();
    if let Some(entries) = value.and_then(|resource| resource.get("attributes")) {
        let entries = entries.as_array().ok_or("resource_attribute_invalid")?;
        if entries.len() > 16 {
            return Err("too_many_attributes");
        }
        for entry in entries {
            let key = entry
                .get("key")
                .and_then(Value::as_str)
                .ok_or("resource_attribute_invalid")?;
            let scalar =
                scalar_from_value(entry.get("value").ok_or("resource_attribute_invalid")?)?;
            let text = scalar.as_str().ok_or("resource_attribute_invalid")?;
            match key {
                "service.name" => {
                    service = Some(
                        *SERVICES
                            .iter()
                            .find(|item| **item == text)
                            .ok_or("service_invalid")?,
                    )
                }
                "service.version" => {
                    if !valid_identifier(text, 64) {
                        return Err("resource_attribute_invalid");
                    }
                    version = Some(text.to_string());
                }
                "deployment.environment.name" => {
                    if !matches!(text, "production" | "development" | "qa") {
                        return Err("resource_attribute_invalid");
                    }
                    deployment = Some(text.to_string());
                }
                "brados.api.environment" => {
                    if !matches!(text, "dev" | "prod") {
                        return Err("resource_attribute_invalid");
                    }
                    passthrough.insert(key.to_string(), Value::String(text.to_string()));
                }
                "telemetry.sdk.name" | "telemetry.sdk.language" | "telemetry.sdk.version" => {
                    if !valid_identifier(text, 64) {
                        return Err("resource_attribute_invalid");
                    }
                    passthrough.insert(key.to_string(), Value::String(text.to_string()));
                }
                "simulator.udid" => {
                    if !valid_identifier(text, 64) {
                        return Err("resource_attribute_invalid");
                    }
                    passthrough.insert(key.to_string(), Value::String(text.to_string()));
                }
                "simulator.name" => {
                    if text.is_empty()
                        || text.len() > 64
                        || !text.chars().all(|character| {
                            character.is_ascii_alphanumeric()
                                || matches!(character, ' ' | '(' | ')' | '.' | '_' | '-')
                        })
                    {
                        return Err("resource_attribute_invalid");
                    }
                    passthrough.insert(key.to_string(), Value::String(text.to_string()));
                }
                "brad.qa.session_id" => {
                    if !valid_session_id(text) {
                        return Err("resource_attribute_invalid");
                    }
                }
                _ => return Err("resource_attribute_not_allowed"),
            }
        }
    }
    let service = service.ok_or("service_missing")?;
    let mut resource = Map::new();
    resource.insert("service.name".into(), Value::String(service.to_string()));
    resource.insert(
        "service.version".into(),
        Value::String(version.unwrap_or_else(|| "unknown".to_string())),
    );
    resource.insert(
        "deployment.environment.name".into(),
        Value::String(deployment.unwrap_or_else(|| "qa".to_string())),
    );
    resource.extend(passthrough);
    resource.insert(
        "brad.qa.session_id".into(),
        Value::String(session_id.to_string()),
    );
    Ok((resource, service))
}

fn allowed_span_name(service: &str, name: &str) -> bool {
    match service {
        "brad-os-api" => matches!(
            name,
            "http.server.request"
                | "http.client.request"
                | "firestore.operation"
                | "external.dependency"
                | "internal.task"
        ),
        "brad-os-cli" => matches!(name, "cli.command" | "http.client.request"),
        "brad-os-ios" => matches!(
            name,
            "ios.app.launch"
                | "http.client.request"
                | "ios.health_sync"
                | "ios.workout"
                | "ios.mealplan"
        ),
        "brad-os-watch" => matches!(
            name,
            "watch.workout" | "watch.connectivity" | "watch.rest_timer"
        ),
        _ => false,
    }
}

fn allowed_event_name(service: &str, name: &str) -> bool {
    if matches!(name, "telemetry.export.failed" | "telemetry.queue.dropped") {
        return true;
    }
    if !EVENT_NAMES.contains(&name) {
        return false;
    }
    let prefix = match service {
        "brad-os-api" => "api.",
        "brad-os-cli" => "cli.",
        "brad-os-ios" => "ios.",
        "brad-os-watch" => "watch.",
        _ => return false,
    };
    name.starts_with(prefix)
}

fn allowed_metric_name(service: &str, name: &str) -> bool {
    if !METRIC_NAMES.contains(&name) {
        return false;
    }
    if name.starts_with("brad.telemetry.") {
        return true;
    }
    let prefix = match service {
        "brad-os-api" => "brad.api.",
        "brad-os-cli" => "brad.cli.",
        "brad-os-ios" => "brad.ios.",
        "brad-os-watch" => "brad.watch.",
        _ => return false,
    };
    name.starts_with(prefix)
}

fn status_label(code: Option<i64>) -> &'static str {
    match code {
        Some(1) => "ok",
        Some(2) => "error",
        _ => "unset",
    }
}

fn kind_label(kind: Option<i64>) -> &'static str {
    match kind {
        Some(1) => "internal",
        Some(2) => "server",
        Some(3) => "client",
        Some(4) => "producer",
        Some(5) => "consumer",
        _ => "unspecified",
    }
}

fn span_events(service: &str, events: Option<&Value>) -> Vec<Value> {
    events
        .and_then(Value::as_array)
        .map(|events| {
            events
                .iter()
                .filter_map(|event| {
                    let name = event.get("name")?.as_str()?;
                    if !allowed_event_name(service, name) {
                        return None;
                    }
                    let attrs = optional_attributes(event.get("attributes")).ok()?;
                    Some(json!({
                        "name": name,
                        "timestamp": unix_nanos_to_iso(event.get("timeUnixNano").unwrap_or(&Value::Null)),
                        "attributes": attrs,
                    }))
                })
                .collect()
        })
        .unwrap_or_default()
}

fn span_links(links: Option<&Value>) -> Vec<Value> {
    links
        .and_then(Value::as_array)
        .map(|links| {
            links
                .iter()
                .filter_map(|link| {
                    Some(json!({
                        "traceId": link.get("traceId")?.as_str()?,
                        "spanId": link.get("spanId")?.as_str()?,
                    }))
                })
                .collect()
        })
        .unwrap_or_default()
}

fn sanitize_traces(
    payload: &Value,
    session_id: &str,
) -> Result<(Vec<String>, usize), &'static str> {
    let resource_spans = payload
        .get("resourceSpans")
        .and_then(Value::as_array)
        .ok_or("schema_invalid")?;
    if resource_spans.len() > MAX_RECORDS {
        return Err("schema_invalid");
    }
    let mut lines = Vec::new();
    for resource_span in resource_spans {
        let (resource, service) = sanitized_resource(resource_span.get("resource"), session_id)?;
        let scopes = resource_span
            .get("scopeSpans")
            .and_then(Value::as_array)
            .ok_or("schema_invalid")?;
        if scopes.len() > MAX_SCOPES {
            return Err("schema_invalid");
        }
        for scope in scopes {
            let spans = scope
                .get("spans")
                .and_then(Value::as_array)
                .ok_or("schema_invalid")?;
            if spans.len() > MAX_RECORDS {
                return Err("schema_invalid");
            }
            for span in spans {
                let name = span
                    .get("name")
                    .and_then(Value::as_str)
                    .ok_or("schema_invalid")?;
                if !allowed_span_name(service, name) {
                    return Err("span_name_not_allowed");
                }
                let trace_id = span
                    .get("traceId")
                    .and_then(Value::as_str)
                    .ok_or("schema_invalid")?;
                let span_id = span
                    .get("spanId")
                    .and_then(Value::as_str)
                    .ok_or("schema_invalid")?;
                if !valid_hex(trace_id, 32) || !valid_hex(span_id, 16) {
                    return Err("schema_invalid");
                }
                let start = unix_nanos(span.get("startTimeUnixNano").ok_or("schema_invalid")?)
                    .ok_or("timestamp_invalid")?;
                let end = unix_nanos(span.get("endTimeUnixNano").ok_or("schema_invalid")?)
                    .ok_or("timestamp_invalid")?;
                let attrs = optional_attributes(span.get("attributes"))?;
                let mut line = json!({
                    "name": name,
                    "traceId": trace_id,
                    "spanId": span_id,
                    "startTime": unix_nanos_to_iso(span.get("startTimeUnixNano").unwrap_or(&Value::Null)),
                    "endTime": unix_nanos_to_iso(span.get("endTimeUnixNano").unwrap_or(&Value::Null)),
                    "durationMs": u64::try_from(end.saturating_sub(start) / 1_000_000).unwrap_or(u64::MAX),
                    "status": status_label(span.get("status").and_then(|status| status.get("code")).and_then(Value::as_i64)),
                    "kind": kind_label(span.get("kind").and_then(Value::as_i64)),
                    "attributes": attrs,
                    "links": span_links(span.get("links")),
                    "events": span_events(service, span.get("events")),
                    "resource": Value::Object(resource.clone()),
                    "qaSessionId": session_id,
                });
                if let Some(parent) = span.get("parentSpanId").and_then(Value::as_str) {
                    line["parentSpanId"] = Value::String(parent.to_string());
                }
                lines.push(line.to_string());
            }
        }
    }
    let count = lines.len();
    Ok((lines, count))
}

fn valid_hex(value: &str, length: usize) -> bool {
    value.len() == length
        && value
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

fn sanitize_logs(payload: &Value, session_id: &str) -> Result<(Vec<String>, usize), &'static str> {
    let resource_logs = payload
        .get("resourceLogs")
        .and_then(Value::as_array)
        .ok_or("schema_invalid")?;
    if resource_logs.len() > MAX_RECORDS {
        return Err("schema_invalid");
    }
    let mut lines = Vec::new();
    for resource_log in resource_logs {
        let (resource, service) = sanitized_resource(resource_log.get("resource"), session_id)?;
        let scopes = resource_log
            .get("scopeLogs")
            .and_then(Value::as_array)
            .ok_or("schema_invalid")?;
        if scopes.len() > MAX_SCOPES {
            return Err("schema_invalid");
        }
        for scope in scopes {
            let records = scope
                .get("logRecords")
                .and_then(Value::as_array)
                .ok_or("schema_invalid")?;
            if records.len() > MAX_RECORDS {
                return Err("schema_invalid");
            }
            for record in records {
                let body = record
                    .get("body")
                    .and_then(|body| body.get("stringValue"))
                    .and_then(Value::as_str)
                    .ok_or("event_name_not_allowed")?;
                if !allowed_event_name(service, body) {
                    return Err("event_name_not_allowed");
                }
                let attrs = optional_attributes(record.get("attributes"))?;
                lines.push(
                    json!({
                        "timestamp": unix_nanos_to_iso(record.get("timeUnixNano").unwrap_or(&Value::Null)),
                        "severity": record.get("severityText").and_then(Value::as_str).unwrap_or("INFO"),
                        "body": body,
                        "attributes": attrs,
                        "traceId": record.get("traceId").and_then(Value::as_str).unwrap_or(""),
                        "spanId": record.get("spanId").and_then(Value::as_str).unwrap_or(""),
                        "resource": Value::Object(resource.clone()),
                        "qaSessionId": session_id,
                    })
                    .to_string(),
                );
            }
        }
    }
    let count = lines.len();
    Ok((lines, count))
}

fn numeric_text(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_str().and_then(|text| text.parse::<u64>().ok()))
}

fn metric_value(value: Option<&Value>) -> Option<Value> {
    let value = value?;
    if let Some(number) = value.as_i64() {
        return Some(Value::Number(number.into()));
    }
    if let Some(number) = value.as_f64() {
        return serde_json::Number::from_f64(number).map(Value::Number);
    }
    let text = value.as_str()?;
    if let Ok(number) = text.parse::<i64>() {
        return Some(Value::Number(number.into()));
    }
    text.parse::<f64>()
        .ok()
        .and_then(serde_json::Number::from_f64)
        .map(Value::Number)
}

fn sanitize_metrics(
    payload: &Value,
    session_id: &str,
) -> Result<(Vec<String>, usize), &'static str> {
    let resource_metrics = payload
        .get("resourceMetrics")
        .and_then(Value::as_array)
        .ok_or("schema_invalid")?;
    if resource_metrics.len() > MAX_RECORDS {
        return Err("schema_invalid");
    }
    let mut lines = Vec::new();
    for resource_metric in resource_metrics {
        let (resource, service) = sanitized_resource(resource_metric.get("resource"), session_id)?;
        let scopes = resource_metric
            .get("scopeMetrics")
            .and_then(Value::as_array)
            .ok_or("schema_invalid")?;
        if scopes.len() > MAX_SCOPES {
            return Err("schema_invalid");
        }
        for scope in scopes {
            let metrics = scope
                .get("metrics")
                .and_then(Value::as_array)
                .ok_or("schema_invalid")?;
            if metrics.len() > MAX_RECORDS {
                return Err("schema_invalid");
            }
            for metric in metrics {
                let name = metric
                    .get("name")
                    .and_then(Value::as_str)
                    .ok_or("schema_invalid")?;
                if !allowed_metric_name(service, name) {
                    return Err("metric_name_not_allowed");
                }
                let duration = matches!(
                    name,
                    "brad.api.request.duration"
                    | "brad.cli.command.duration"
                    | "brad.ios.ux.launch.usable"
                    | "brad.ios.ux.today.first_data"
                    | "brad.ios.ux.today.last_data"
                    | "brad.ios.ux.today.settled"
                );
                if duration && metric.get("histogram").is_none() {
                    return Err("metric_kind_invalid");
                }
                if !duration && metric.get("sum").is_none() {
                    return Err("metric_kind_invalid");
                }
                if let Some(sum) = metric.get("sum").and_then(Value::as_object) {
                    for point in sum
                        .get("dataPoints")
                        .and_then(Value::as_array)
                        .ok_or("schema_invalid")?
                    {
                        let attrs = optional_attributes(point.get("attributes"))?;
                        lines.push(
                            json!({
                                "timestamp": unix_nanos_to_iso(point.get("timeUnixNano").unwrap_or(&Value::Null)),
                                "name": name,
                                "type": "sum",
                                "value": metric_value(point.get("asDouble").or_else(|| point.get("asInt"))),
                                "isMonotonic": sum.get("isMonotonic").and_then(Value::as_bool).unwrap_or(true),
                                "aggregationTemporality": sum.get("aggregationTemporality").and_then(Value::as_i64).unwrap_or(1),
                                "attributes": attrs,
                                "resource": Value::Object(resource.clone()),
                                "qaSessionId": session_id,
                            })
                            .to_string(),
                        );
                    }
                }
                if let Some(histogram) = metric.get("histogram").and_then(Value::as_object) {
                    for point in histogram
                        .get("dataPoints")
                        .and_then(Value::as_array)
                        .ok_or("schema_invalid")?
                    {
                        let attrs = optional_attributes(point.get("attributes"))?;
                        let mut line = json!({
                            "timestamp": unix_nanos_to_iso(point.get("timeUnixNano").unwrap_or(&Value::Null)),
                            "name": name,
                            "type": "histogram",
                            "count": numeric_text(point.get("count").unwrap_or(&Value::Null)).unwrap_or(0),
                            "aggregationTemporality": histogram.get("aggregationTemporality").and_then(Value::as_i64).unwrap_or(1),
                            "attributes": attrs,
                            "resource": Value::Object(resource.clone()),
                            "qaSessionId": session_id,
                        });
                        for key in ["sum", "min", "max", "bucketCounts", "explicitBounds"] {
                            if let Some(value) = point.get(key) {
                                line[key] = value.clone();
                            }
                        }
                        lines.push(line.to_string());
                    }
                }
            }
        }
    }
    let count = lines.len();
    Ok((lines, count))
}

pub fn sanitize_payload(
    signal: &str,
    payload: &Value,
    session_id: &str,
) -> Result<(Vec<String>, usize), &'static str> {
    match signal {
        "traces" => sanitize_traces(payload, session_id),
        "logs" => sanitize_logs(payload, session_id),
        "metrics" => sanitize_metrics(payload, session_id),
        _ => Err("signal_invalid"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpStream;
    use tempfile::TempDir;

    fn port_for(base_url: &str) -> u16 {
        base_url
            .strip_prefix("http://127.0.0.1:")
            .unwrap()
            .parse()
            .unwrap()
    }

    fn send(port: u16, method: &str, path: &str, body: &str) -> String {
        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let request = format!(
            "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(request.as_bytes()).unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        response
    }

    fn resource(service: &str) -> Value {
        json!([{"key":"service.name","value":{"stringValue":service}}])
    }

    fn trace_payload(invalid_attribute: bool) -> String {
        let attrs = if invalid_attribute {
            json!([{"key":"email","value":{"stringValue":"private@example.test"}}])
        } else {
            json!([
                {"key":"http.route","value":{"stringValue":"/api/dev/meals"}},
                {"key":"http.response.status_code","value":{"intValue":"200"}},
                {"key":"brados.outcome","value":{"stringValue":"success"}}
            ])
        };
        json!({
            "resourceSpans":[{
                "resource":{"attributes":[
                    {"key":"service.name","value":{"stringValue":"brad-os-ios"}},
                    {"key":"service.version","value":{"stringValue":"1.0.0"}},
                    {"key":"deployment.environment.name","value":{"stringValue":"qa"}},
                    {"key":"simulator.udid","value":{"stringValue":"SIM-1"}}
                ]},
                "scopeSpans":[{"spans":[{
                    "traceId":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                    "spanId":"bbbbbbbbbbbbbbbb",
                    "name":"http.client.request",
                    "kind":3,
                    "startTimeUnixNano":"1798498636563000000",
                    "endTimeUnixNano":"1798498636564000000",
                    "attributes":attrs,
                    "status":{"code":1},
                    "links":[{"traceId":"cccccccccccccccccccccccccccccccc","spanId":"dddddddddddddddd"}],
                    "events":[{"name":"ios.api.request.completed","timeUnixNano":"1798498636563500000","attributes":[{"key":"brados.outcome","value":{"stringValue":"success"}}]}]
                }]}]
            }]
        })
        .to_string()
    }

    fn log_payload(body: &str) -> String {
        json!({
            "resourceLogs":[{
                "resource":{"attributes":resource("brad-os-ios")},
                "scopeLogs":[{"logRecords":[{
                    "timeUnixNano":"1798498636563000000",
                    "severityText":"INFO",
                    "body":{"stringValue":body},
                    "traceId":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                    "spanId":"bbbbbbbbbbbbbbbb",
                    "attributes":[{"key":"brados.outcome","value":{"stringValue":"success"}}]
                }]}]
            }]
        })
        .to_string()
    }

    fn metric_payload(service: &str, name: &str, histogram: bool) -> String {
        let metric = if histogram {
            json!({"name":name,"unit":"ms","histogram":{"aggregationTemporality":1,"dataPoints":[{
                "timeUnixNano":"1798498636563000000","count":"1","sum":12.0,"min":12.0,"max":12.0,
                "bucketCounts":["0","1"],"explicitBounds":[10.0]
            }]}})
        } else {
            json!({"name":name,"sum":{"aggregationTemporality":2,"isMonotonic":true,"dataPoints":[{"timeUnixNano":"1798498636563000000","asDouble":1}]}})
        };
        json!({
            "resourceMetrics":[{
                "resource":{"attributes":resource(service)},
                "scopeMetrics":[{"metrics":[metric]}]
            }]
        })
        .to_string()
    }

    #[test]
    fn writes_allowlisted_otlp_jsonl_and_rejects_untrusted_data() {
        let artifacts = TempDir::new().unwrap();
        let sink = SyntheticOtlpSink::start(artifacts.path(), "synthetic-session-1").unwrap();
        let port = port_for(&sink.base_url);
        assert!(send(port, "POST", "/v1/traces", &trace_payload(false)).contains("200 OK"));
        assert!(send(port, "POST", "/v1/traces", &trace_payload(true)).contains("400 Bad Request"));

        let traces = fs::read_to_string(sink.output_dir.join("traces.jsonl")).unwrap();
        assert_eq!(traces.lines().count(), 1);
        let parsed: Value = serde_json::from_str(traces.trim()).unwrap();
        assert_eq!(parsed["traceId"], "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        assert_eq!(parsed["resource"]["service.name"], "brad-os-ios");
        assert_eq!(
            parsed["resource"]["brad.qa.session_id"],
            "synthetic-session-1"
        );
        assert_eq!(parsed["attributes"]["http.route"], "/api/dev/meals");
        assert_eq!(
            parsed["links"][0]["traceId"],
            "cccccccccccccccccccccccccccccccc"
        );
        assert_eq!(parsed["events"][0]["name"], "ios.api.request.completed");
        assert!(!traces.contains("private@example.test"));

        assert!(send(
            port,
            "POST",
            "/v1/logs",
            &log_payload("Error: private text")
        )
        .contains("400 Bad Request"));
        assert_eq!(
            fs::read_to_string(sink.output_dir.join("logs.jsonl")).unwrap(),
            ""
        );
    }

    #[test]
    fn all_three_signals_match_collector_evidence_shape() {
        let artifacts = TempDir::new().unwrap();
        let sink = SyntheticOtlpSink::start(artifacts.path(), "synthetic-session-2").unwrap();
        let port = port_for(&sink.base_url);
        assert!(send(port, "POST", "/v1/traces", &trace_payload(false)).contains("200 OK"));
        assert!(send(
            port,
            "POST",
            "/v1/logs",
            &log_payload("ios.api.request.completed")
        )
        .contains("200 OK"));
        assert!(send(
            port,
            "POST",
            "/v1/metrics",
            &metric_payload("brad-os-ios", "brad.ios.api.requests", false)
        )
        .contains("200 OK"));
        assert!(send(
            port,
            "POST",
            "/v1/metrics",
            &metric_payload("brad-os-ios", "brad.ios.api.requests", true)
        )
        .contains("400 Bad Request"));
        assert!(send(
            port,
            "POST",
            "/v1/metrics",
            &metric_payload("brad-os-cli", "brad.cli.command.duration", true)
        )
        .contains("200 OK"));
        assert_eq!(
            fs::read_to_string(sink.output_dir.join("traces.jsonl"))
                .unwrap()
                .lines()
                .count(),
            1
        );
        assert_eq!(
            fs::read_to_string(sink.output_dir.join("logs.jsonl"))
                .unwrap()
                .lines()
                .count(),
            1
        );
        let metrics = fs::read_to_string(sink.output_dir.join("metrics.jsonl")).unwrap();
        assert_eq!(metrics.lines().count(), 2);
        let parsed: Vec<Value> = metrics
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(parsed[0]["type"], "sum");
        assert_eq!(parsed[0]["value"], 1.0);
        assert_eq!(parsed[1]["type"], "histogram");
        assert_eq!(parsed[1]["count"], 1);
        assert_eq!(parsed[1]["explicitBounds"][0], 10.0);
    }

    #[test]
    fn rejects_oversized_payloads_before_parsing() {
        let artifacts = TempDir::new().unwrap();
        let sink = SyntheticOtlpSink::start(artifacts.path(), "synthetic-session-3").unwrap();
        let port = port_for(&sink.base_url);
        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let request = format!(
            "POST /v1/traces HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            MAX_BODY_BYTES + 1
        );
        stream.write_all(request.as_bytes()).unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        assert!(response.contains("413 Payload Too Large"));
    }

    #[test]
    fn server_handles_routes_errors_and_clear() {
        let artifacts = TempDir::new().unwrap();
        let sink = SyntheticOtlpSink::start(artifacts.path(), "synthetic-session-4").unwrap();
        let port = port_for(&sink.base_url);
        assert!(send(port, "GET", "/v1/traces", "").contains("404 Not Found"));
        assert!(send(port, "POST", "/v1/unknown", "{}").contains("404 Not Found"));
        assert!(send(port, "POST", "/v1/traces", "not json").contains("400 Bad Request"));
        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        stream.write_all(b"BAD REQUEST").unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        assert!(response.contains("400 Bad Request"));
        assert!(send(port, "POST", "/v1/traces", &trace_payload(false)).contains("200 OK"));
        assert!(send(port, "DELETE", "/v1/all", "").contains("200 OK"));
        assert_eq!(
            fs::read_to_string(sink.output_dir.join("traces.jsonl")).unwrap(),
            ""
        );
    }

    #[test]
    fn rejects_wrong_content_type_and_invalid_session_id() {
        let artifacts = TempDir::new().unwrap();
        assert!(SyntheticOtlpSink::start(artifacts.path(), "INVALID SESSION").is_err());
        let sink = SyntheticOtlpSink::start(artifacts.path(), "synthetic-session-5").unwrap();
        let port = port_for(&sink.base_url);
        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let body = trace_payload(false);
        let request = format!(
            "POST /v1/traces HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(request.as_bytes()).unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        assert!(response.contains("415 Unsupported Media Type"));
    }

    #[test]
    fn sanitizer_validates_network_and_metric_constraints() {
        assert!(matches!(
            sanitize_payload("unknown", &json!({}), "qa"),
            Err("signal_invalid")
        ));
        assert!(matches!(
            sanitize_payload("traces", &json!({"resourceSpans": []}), "qa"),
            Ok((lines, 0)) if lines.is_empty()
        ));
        let base = json!({"resourceSpans":[{
            "resource":{"attributes":[{"key":"service.name","value":{"stringValue":"brad-os-api"}}]},
            "scopeSpans":[{"spans":[{"traceId":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","spanId":"bbbbbbbbbbbbbbbb","name":"http.server.request","startTimeUnixNano":"1","endTimeUnixNano":"2"}]}]
        }]});
        assert!(sanitize_payload("traces", &base, "qa").is_ok());
        let mut bad = base.clone();
        bad["resourceSpans"][0]["resource"]["attributes"][0]["value"]["stringValue"] =
            json!("evil");
        assert!(sanitize_payload("traces", &bad, "qa").is_err());
        assert!(sanitize_payload("metrics", &json!({"resourceMetrics":[{"resource":{"attributes":resource("brad-os-cli")},"scopeMetrics":[{"metrics":[{"name":"brad.cli.commands","histogram":{"dataPoints":[]}}]}]}]}), "qa").is_err());
        assert!(sanitize_payload("metrics", &json!({"resourceMetrics":[{"resource":{"attributes":resource("brad-os-cli")},"scopeMetrics":[{"metrics":[{"name":"brad.cli.commands","sum":{"dataPoints":[]}}]}]}]}), "qa").is_ok());
    }

    #[test]
    fn accepts_ios_ux_histograms_and_rejects_counters_or_other_services() {
        for name in [
            "brad.ios.ux.launch.usable",
            "brad.ios.ux.today.first_data",
            "brad.ios.ux.today.last_data",
            "brad.ios.ux.today.settled",
        ] {
            let payload = |service, histogram| {
                serde_json::from_str(&metric_payload(service, name, histogram)).unwrap()
            };
            assert!(matches!(
                sanitize_payload("metrics", &payload("brad-os-ios", true), "qa"),
                Ok((_, 1))
            ));
            assert_eq!(
                sanitize_payload("metrics", &payload("brad-os-ios", false), "qa"),
                Err("metric_kind_invalid")
            );
            assert_eq!(
                sanitize_payload("metrics", &payload("brad-os-watch", true), "qa"),
                Err("metric_name_not_allowed")
            );
        }
    }

    #[test]
    fn helper_functions_are_bounded_and_formatted() {
        assert_eq!(unix_nanos_to_iso(&json!("0")), "1970-01-01T00:00:00.000Z");
        assert_eq!(
            unix_nanos_to_iso(&json!("1798498636563000000")),
            "2026-12-28T22:57:16.563Z"
        );
        assert_eq!(status_label(Some(1)), "ok");
        assert_eq!(status_label(Some(2)), "error");
        assert_eq!(status_label(None), "unset");
        assert_eq!(kind_label(Some(3)), "client");
        assert_eq!(kind_label(Some(5)), "consumer");
        assert_eq!(kind_label(None), "unspecified");
        assert!(valid_hex("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", 32));
        assert!(!valid_hex("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", 32));
        assert!(valid_identifier("1.0.0", 64));
        assert!(!valid_identifier("with space", 64));
        assert!(allowed_route("/api/dev/meals/{id}"));
        assert!(allowed_route("/internal/tasks/sync/{id}/log"));
        assert!(!allowed_route("/api/dev/123"));
        assert!(!allowed_route("api/dev"));
    }

    #[test]
    fn sanitizer_rejects_untrusted_resource_and_attribute_shapes() {
        let payload = |resource_attrs: Value, attrs: Value| {
            json!({"resourceSpans":[{
                "resource":{"attributes":resource_attrs},
                "scopeSpans":[{"spans":[{
                    "traceId":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","spanId":"bbbbbbbbbbbbbbbb","name":"http.client.request",
                    "startTimeUnixNano":"1","endTimeUnixNano":"2","attributes":attrs
                }]}]
            }]})
        };
        let valid_resource = resource("brad-os-ios");
        let default_attrs = json!([]);
        assert!(sanitize_payload(
            "traces",
            &payload(valid_resource.clone(), default_attrs.clone()),
            "qa"
        )
        .is_ok());
        assert!(sanitize_payload("traces", &payload(json!([{"key":"service.name","value":{"stringValue":"brad-os-ios"}},{"key":"unknown","value":{"stringValue":"x"}}]), default_attrs.clone()), "qa").is_err());
        assert!(sanitize_payload("traces", &payload(json!([{"key":"service.name","value":{"stringValue":"brad-os-ios"}},{"key":"simulator.udid","value":{"stringValue":"bad value"}}]), default_attrs.clone()), "qa").is_err());
        assert!(sanitize_payload(
            "traces",
            &payload(
                valid_resource.clone(),
                json!([{"key":"http.response.status_code","value":{"intValue":999}}])
            ),
            "qa"
        )
        .is_err());
        assert!(sanitize_payload(
            "traces",
            &payload(
                valid_resource.clone(),
                json!([{"key":"http.request.method","value":{"stringValue":"TRACE"}}])
            ),
            "qa"
        )
        .is_err());
        assert!(sanitize_payload(
            "traces",
            &payload(
                valid_resource.clone(),
                json!([{"key":"brados.outcome","value":{"boolValue":true}}])
            ),
            "qa"
        )
        .is_err());
        assert!(sanitize_payload("traces", &payload(valid_resource.clone(), json!([{"key":"brados.outcome","value":{"stringValue":"success"}},{"key":"brados.outcome","value":{"stringValue":"success"}}])), "qa").is_err());
        assert!(sanitize_payload(
            "traces",
            &payload(
                valid_resource,
                json!([{"key":"brados.outcome","value":{"stringValue":"success","intValue":"1"}}])
            ),
            "qa"
        )
        .is_err());
    }

    #[test]
    fn validators_cover_allowlists_and_error_branches() {
        assert_eq!(
            scalar_from_value(&json!({"stringValue":"x"})).unwrap(),
            json!("x")
        );
        assert!(scalar_from_value(&json!({"stringValue":"x".repeat(257)})).is_err());
        assert_eq!(
            scalar_from_value(&json!({"boolValue":true})).unwrap(),
            json!(true)
        );
        assert_eq!(
            scalar_from_value(&json!({"intValue":"7"})).unwrap(),
            json!(7)
        );
        assert_eq!(scalar_from_value(&json!({"intValue":7})).unwrap(), json!(7));
        assert!(scalar_from_value(&json!({"intValue":true})).is_err());
        assert_eq!(
            scalar_from_value(&json!({"doubleValue":1.5})).unwrap(),
            json!(1.5)
        );
        assert!(scalar_from_value(&json!({"doubleValue":"x"})).is_err());
        assert!(scalar_from_value(&json!("x")).is_err());
        assert!(scalar_from_value(&json!({"stringValue":"x","boolValue":true})).is_err());

        for (key, allowed) in ENUM_ATTRIBUTES {
            assert!(validate_attribute(key, &json!(allowed[0])).is_ok(), "{key}");
            assert!(
                validate_attribute(key, &json!("not-allowed")).is_err(),
                "{key}"
            );
            assert!(validate_attribute(key, &json!(1)).is_err(), "{key}");
        }
        assert!(validate_attribute("http.route", &json!("/api/dev/meals")).is_ok());
        assert!(validate_attribute("http.route", &json!("not-a-route")).is_err());
        assert!(validate_attribute("http.response.status_code", &json!(200)).is_ok());
        assert!(validate_attribute("http.response.status_code", &json!(99)).is_err());
        assert!(validate_attribute("http.response.status_code", &json!("200")).is_err());
        assert!(validate_attribute("unknown", &json!("x")).is_err());

        assert!(allowed_route("/api/dev/meals/{id}"));
        assert!(allowed_route("/internal/tasks/sync/{id}/log"));
        for invalid in [
            "",
            "/",
            "api/dev/meals",
            "/api/dev/meals?secret=1",
            "/api/dev/meals#frag",
            "/api/dev//meals",
            "/api/dev/%20",
            "/api/dev/123",
            "/api/unknown/meals",
            "/api/dev/meals//x",
            "/internal/unknown/a/b",
            "/internal/tasks/a",
        ] {
            assert!(!allowed_route(invalid), "{invalid}");
        }
        assert!(!allowed_route(&format!("/api/dev/{}", "a".repeat(65))));
        assert!(!allowed_route("/api/dev/{1bad}"));

        for service in SERVICES {
            assert!(allowed_span_name(
                service,
                match *service {
                    "brad-os-api" => "http.server.request",
                    "brad-os-cli" => "cli.command",
                    "brad-os-ios" => "ios.workout",
                    "brad-os-watch" => "watch.workout",
                    _ => unreachable!(),
                }
            ));
            assert!(!allowed_span_name(service, "unknown"));
        }
        assert!(allowed_event_name(
            "brad-os-ios",
            "ios.api.request.completed"
        ));
        assert!(allowed_event_name("brad-os-cli", "cli.command.completed"));
        assert!(allowed_event_name("brad-os-api", "telemetry.export.failed"));
        assert!(!allowed_event_name("brad-os-ios", "cli.command.completed"));
        assert!(!allowed_event_name("unknown", "api.request.completed"));
        assert!(allowed_metric_name("brad-os-ios", "brad.ios.api.requests"));
        assert!(allowed_metric_name(
            "brad-os-api",
            "brad.telemetry.export.failures"
        ));
        assert!(!allowed_metric_name("brad-os-ios", "brad.cli.commands"));
        assert!(!allowed_metric_name("unknown", "brad.api.requests"));

        assert!(valid_hex("0123456789abcdef", 16));
        assert!(!valid_hex("0123456789abcde", 16));
        assert!(!valid_hex("0123456789abcdeg", 16));
        assert!(valid_session_id("qa-01"));
        assert!(!valid_session_id("QA_01"));
        assert!(valid_identifier("1.0.0+abc", 64));
        assert!(!valid_identifier("bad value", 64));
        assert_eq!(unix_nanos(&json!("123")), Some(123));
        assert_eq!(unix_nanos(&json!(123)), Some(123));
        assert_eq!(unix_nanos(&json!("not-number")), None);
        assert_eq!(unix_nanos(&json!(-1)), None);
        assert_eq!(status_label(Some(1)), "ok");
        assert_eq!(status_label(Some(2)), "error");
        assert_eq!(status_label(Some(3)), "unset");
        assert_eq!(kind_label(Some(1)), "internal");
        assert_eq!(kind_label(Some(2)), "server");
        assert_eq!(kind_label(Some(3)), "client");
        assert_eq!(kind_label(Some(4)), "producer");
        assert_eq!(kind_label(Some(5)), "consumer");
        assert_eq!(kind_label(None), "unspecified");
        assert_eq!(metric_value(None), None);
        assert_eq!(metric_value(Some(&json!(3))), Some(json!(3)));
        assert_eq!(metric_value(Some(&json!(3.5))), Some(json!(3.5)));
        assert_eq!(metric_value(Some(&json!("4"))), Some(json!(4)));
        assert_eq!(metric_value(Some(&json!("bad"))), None);
        assert_eq!(numeric_text(&json!(5)), Some(5));
        assert_eq!(numeric_text(&json!("5")), Some(5));
        assert_eq!(numeric_text(&json!("x")), None);
    }

    #[test]
    fn sanitizer_covers_schema_resource_attribute_and_metric_rejections() {
        let base_resource = resource("brad-os-ios");
        let span_payload = |resource_attrs: Value, span: Value| {
            json!({"resourceSpans":[{
                "resource":{"attributes":resource_attrs},
                "scopeSpans":[{"spans":[span]}]
            }]})
        };
        let span = |extra: Value| {
            let mut value = json!({
                "traceId":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "spanId":"bbbbbbbbbbbbbbbb",
                "name":"http.client.request",
                "startTimeUnixNano":"1",
                "endTimeUnixNano":"2"
            });
            if let (Some(target), Some(extra)) = (value.as_object_mut(), extra.as_object()) {
                for (key, item) in extra {
                    target.insert(key.clone(), item.clone());
                }
            }
            value
        };
        assert!(sanitize_payload("traces", &json!({"resourceSpans":"bad"}), "qa").is_err());
        assert!(sanitize_payload(
            "traces",
            &json!({"resourceSpans": vec![json!({}); MAX_RECORDS + 1]}),
            "qa"
        )
        .is_err());
        assert!(sanitize_payload(
            "traces",
            &span_payload(base_resource.clone(), span(json!({"name":"unknown"}))),
            "qa"
        )
        .is_err());
        assert!(sanitize_payload(
            "traces",
            &span_payload(base_resource.clone(), span(json!({"traceId":"short"}))),
            "qa"
        )
        .is_err());
        assert!(sanitize_payload(
            "traces",
            &span_payload(
                base_resource.clone(),
                span(json!({"startTimeUnixNano":"bad"}))
            ),
            "qa"
        )
        .is_err());
        assert!(
            sanitize_payload("traces", &span_payload(json!([]), span(json!({}))), "qa").is_err()
        );
        let mut too_many = vec![];
        for index in 0..17 {
            too_many.push(
                json!({"key":"telemetry.sdk.name","value":{"stringValue":format!("s{index}")}}),
            );
        }
        assert!(sanitize_payload(
            "traces",
            &span_payload(json!(too_many), span(json!({}))),
            "qa"
        )
        .is_err());
        for bad_resource in [
            json!([{"key":"service.name","value":{"stringValue":"brad-os-ios"}},{"key":"service.version","value":{"stringValue":"bad value"}}]),
            json!([{"key":"service.name","value":{"stringValue":"brad-os-ios"}},{"key":"deployment.environment.name","value":{"stringValue":"staging"}}]),
            json!([{"key":"service.name","value":{"stringValue":"brad-os-ios"}},{"key":"brados.api.environment","value":{"stringValue":"staging"}}]),
            json!([{"key":"service.name","value":{"stringValue":"brad-os-ios"}},{"key":"telemetry.sdk.language","value":{"stringValue":"bad value"}}]),
            json!([{"key":"service.name","value":{"stringValue":"brad-os-ios"}},{"key":"simulator.udid","value":{"stringValue":"bad value"}}]),
            json!([{"key":"service.name","value":{"stringValue":"brad-os-ios"}},{"key":"simulator.name","value":{"stringValue":"bad/value"}}]),
            json!([{"key":"service.name","value":{"stringValue":"brad-os-ios"}},{"key":"brad.qa.session_id","value":{"stringValue":"BAD"}}]),
            json!([{"key":"service.name","value":{"intValue":1}}]),
            json!("not-array"),
        ] {
            assert!(
                sanitize_payload("traces", &span_payload(bad_resource, span(json!({}))), "qa")
                    .is_err()
            );
        }
        let mut too_many_attrs = vec![];
        for _ in 0..(MAX_ATTRIBUTES + 1) {
            too_many_attrs.push(json!({"key":"brados.outcome","value":{"stringValue":"success"}}));
        }
        assert!(sanitize_payload(
            "traces",
            &span_payload(
                base_resource.clone(),
                span(json!({"attributes":too_many_attrs}))
            ),
            "qa"
        )
        .is_err());
        for bad_attrs in [
            json!("not-array"),
            json!([{"value":{"stringValue":"x"}}]),
            json!([{"key":"brados.outcome"}]),
        ] {
            assert!(sanitize_payload(
                "traces",
                &span_payload(base_resource.clone(), span(json!({"attributes":bad_attrs}))),
                "qa"
            )
            .is_err());
        }
        let filtered = span_payload(
            base_resource.clone(),
            span(json!({
                "links":[{"spanId":"dddddddddddddddd"},{"traceId":"cccccccccccccccccccccccccccccccc","spanId":"dddddddddddddddd"}],
                "events":[{"name":"bad.event"},{"name":"ios.api.request.completed","attributes":[{"key":"bad","value":{"stringValue":"x"}}]}]
            })),
        );
        let (lines, count) = sanitize_payload("traces", &filtered, "qa").unwrap();
        assert_eq!(count, 1);
        assert_eq!(
            serde_json::from_str::<Value>(&lines[0]).unwrap()["events"],
            json!([])
        );

        assert!(sanitize_payload("logs", &json!({"resourceLogs":"bad"}), "qa").is_err());
        assert!(sanitize_payload(
            "logs",
            &json!({"resourceLogs": vec![json!({}); MAX_RECORDS + 1]}),
            "qa"
        )
        .is_err());
        let bad_log_scope = json!({"resourceLogs":[{"resource":{"attributes":base_resource.clone()},"scopeLogs":vec![json!({}); MAX_SCOPES + 1]}]});
        assert!(sanitize_payload("logs", &bad_log_scope, "qa").is_err());
        let bad_log_records = json!({"resourceLogs":[{"resource":{"attributes":base_resource.clone()},"scopeLogs":[{"logRecords":vec![json!({}); MAX_RECORDS + 1]}]}]});
        assert!(sanitize_payload("logs", &bad_log_records, "qa").is_err());
        let missing_body = json!({"resourceLogs":[{"resource":{"attributes":base_resource.clone()},"scopeLogs":[{"logRecords":[{}]}]}]});
        assert!(sanitize_payload("logs", &missing_body, "qa").is_err());
        let no_scope_logs =
            json!({"resourceLogs":[{"resource":{"attributes":base_resource.clone()}}]});
        assert!(sanitize_payload("logs", &no_scope_logs, "qa").is_err());

        assert!(sanitize_payload("metrics", &json!({"resourceMetrics":"bad"}), "qa").is_err());
        assert!(sanitize_payload(
            "metrics",
            &json!({"resourceMetrics": vec![json!({}); MAX_RECORDS + 1]}),
            "qa"
        )
        .is_err());
        assert!(sanitize_payload("metrics", &json!({"resourceMetrics":[{"resource":{"attributes":base_resource.clone()},"scopeMetrics":vec![json!({}); MAX_SCOPES + 1]}]}), "qa").is_err());
        assert!(sanitize_payload("metrics", &json!({"resourceMetrics":[{"resource":{"attributes":base_resource.clone()},"scopeMetrics":[{"metrics":vec![json!({}); MAX_RECORDS + 1]}]}]}), "qa").is_err());
        assert!(sanitize_payload("metrics", &json!({"resourceMetrics":[{"resource":{"attributes":base_resource.clone()},"scopeMetrics":[{"metrics":[{"name":"bad.name","sum":{"dataPoints":[]}}]}]}]}), "qa").is_err());
        assert!(sanitize_payload("metrics", &json!({"resourceMetrics":[{"resource":{"attributes":resource("brad-os-api")},"scopeMetrics":[{"metrics":[{"name":"brad.api.request.duration","sum":{"dataPoints":[]}}]}]}]}), "qa").is_err());
        assert!(sanitize_payload("metrics", &json!({"resourceMetrics":[{"resource":{"attributes":resource("brad-os-ios")},"scopeMetrics":[{"metrics":[{"name":"brad.ios.api.requests","sum":{}}]}]}]}), "qa").is_err());
        let (metrics, count) = sanitize_payload("metrics", &json!({"resourceMetrics":[{"resource":{"attributes":resource("brad-os-ios")},"scopeMetrics":[{"metrics":[{"name":"brad.ios.api.requests","sum":{"dataPoints":[{"timeUnixNano":"1","asInt":"2"},{"timeUnixNano":"1","asInt":3},{"timeUnixNano":"1","asDouble":4.5},{"timeUnixNano":"1"}]}}]}]}]}), "qa").unwrap();
        assert_eq!(count, 4);
        assert_eq!(
            serde_json::from_str::<Value>(&metrics[0]).unwrap()["value"],
            2
        );
        assert_eq!(
            serde_json::from_str::<Value>(&metrics[1]).unwrap()["value"],
            3
        );
        assert_eq!(
            serde_json::from_str::<Value>(&metrics[2]).unwrap()["value"],
            4.5
        );
        assert!(serde_json::from_str::<Value>(&metrics[3]).unwrap()["value"].is_null());
    }

    #[test]
    fn sink_handles_empty_batches_restarts_and_write_failures() {
        let artifacts = TempDir::new().unwrap();
        let sink = SyntheticOtlpSink::start(artifacts.path(), "session-restart").unwrap();
        let output_dir = sink.output_dir.clone();
        assert!(append_lines(&output_dir, "traces", &[]).is_ok());
        assert!(append_lines(
            Path::new("/nonexistent/brad-os"),
            "traces",
            &["{}".to_string()]
        )
        .is_err());
        drop(sink);
        let sink = SyntheticOtlpSink::start(artifacts.path(), "session-restart").unwrap();
        let port = port_for(&sink.base_url);
        assert!(send(port, "POST", "/v1/traces", &trace_payload(false)).contains("200 OK"));
        fs::remove_dir_all(&sink.output_dir).unwrap();
        fs::write(&sink.output_dir, b"not a directory").unwrap();
        assert!(send(port, "POST", "/v1/traces", &trace_payload(false)).contains("500 Error"));
    }
}
