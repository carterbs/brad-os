use std::collections::HashSet;
use std::sync::OnceLock;

pub const SERVICE_NAME: &str = "brad-os-cli";

pub const STATIC_ROUTE_SEGMENTS: &[&str] = &[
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

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CliCommand {
    Training,
    Lifting,
    Mealplan,
    Meals,
    HealthSync,
    Shoppinglist,
    Recipes,
    Ingredients,
}

impl CliCommand {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Training => "training",
            Self::Lifting => "lifting",
            Self::Mealplan => "mealplan",
            Self::Meals => "meals",
            Self::HealthSync => "health-sync",
            Self::Shoppinglist => "shoppinglist",
            Self::Recipes => "recipes",
            Self::Ingredients => "ingredients",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HttpMethod {
    Get,
    Post,
    Put,
    Delete,
}

impl HttpMethod {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Get => "GET",
            Self::Post => "POST",
            Self::Put => "PUT",
            Self::Delete => "DELETE",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Operation {
    Request,
}

impl Operation {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Request => "request",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outcome {
    Success,
    Error,
}

impl Outcome {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Success => "success",
            Self::Error => "error",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ErrorCategory {
    Auth,
    Configuration,
    Network,
    Timeout,
    Http4xx,
    Http5xx,
    Decoding,
    Validation,
    NotFound,
    Conflict,
    Unknown,
}

impl ErrorCategory {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Auth => "auth",
            Self::Configuration => "configuration",
            Self::Network => "network",
            Self::Timeout => "timeout",
            Self::Http4xx => "http_4xx",
            Self::Http5xx => "http_5xx",
            Self::Decoding => "decoding",
            Self::Validation => "validation",
            Self::NotFound => "not_found",
            Self::Conflict => "conflict",
            Self::Unknown => "unknown",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Source {
    Cli,
}

impl Source {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Cli => "cli",
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TelemetryAttributes {
    pub http_request_method: Option<HttpMethod>,
    pub http_route: Option<String>,
    pub http_response_status_code: Option<u16>,
    pub operation: Option<Operation>,
    pub outcome: Option<Outcome>,
    pub error_type: Option<ErrorCategory>,
    pub source: Option<Source>,
    pub command: Option<CliCommand>,
}

impl TelemetryAttributes {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_method(mut self, method: HttpMethod) -> Self {
        self.http_request_method = Some(method);
        self
    }

    pub fn with_route(mut self, route: Option<String>) -> Self {
        self.http_route = route.filter(|value| is_allowed_http_route(value));
        self
    }

    pub fn with_status(mut self, status: Option<u16>) -> Self {
        self.http_response_status_code = status.filter(|value| (100..=599).contains(value));
        self
    }

    pub fn with_operation(mut self, operation: Operation) -> Self {
        self.operation = Some(operation);
        self
    }

    pub fn with_outcome(mut self, outcome: Outcome) -> Self {
        self.outcome = Some(outcome);
        self
    }

    pub fn with_error_type(mut self, category: Option<ErrorCategory>) -> Self {
        self.error_type = category;
        self
    }

    pub fn with_source(mut self, source: Source) -> Self {
        self.source = Some(source);
        self
    }

    pub fn with_command(mut self, command: CliCommand) -> Self {
        self.command = Some(command);
        self
    }

    pub fn pairs(&self) -> Vec<(&'static str, String)> {
        let mut pairs = Vec::new();
        if let Some(method) = self.http_request_method {
            pairs.push(("http.request.method", method.as_str().to_string()));
        }
        if let Some(route) = &self.http_route {
            if is_allowed_http_route(route) {
                pairs.push(("http.route", route.clone()));
            }
        }
        if let Some(status) = self.http_response_status_code {
            if (100..=599).contains(&status) {
                pairs.push(("http.response.status_code", status.to_string()));
            }
        }
        if let Some(operation) = self.operation {
            pairs.push(("brados.operation", operation.as_str().to_string()));
        }
        if let Some(outcome) = self.outcome {
            pairs.push(("brados.outcome", outcome.as_str().to_string()));
        }
        if let Some(category) = self.error_type {
            pairs.push(("error.type", category.as_str().to_string()));
        }
        if let Some(source) = self.source {
            pairs.push(("brados.source", source.as_str().to_string()));
        }
        if let Some(command) = self.command {
            pairs.push(("brados.command", command.as_str().to_string()));
        }
        pairs
    }

    pub fn estimated_bytes(&self) -> usize {
        self.pairs()
            .iter()
            .map(|(key, value)| key.len() + value.len() + 32)
            .sum()
    }
}

pub fn static_route_segments() -> &'static HashSet<&'static str> {
    static SEGMENTS: OnceLock<HashSet<&'static str>> = OnceLock::new();
    SEGMENTS.get_or_init(|| STATIC_ROUTE_SEGMENTS.iter().copied().collect())
}

pub fn is_allowed_http_route(route: &str) -> bool {
    if route.is_empty() || route.len() > 160 {
        return false;
    }
    if !route.starts_with('/') || route.contains('?') || route.contains('#') {
        return false;
    }
    if route.contains("//") || route.contains('%') {
        return false;
    }
    let segments: Vec<&str> = route.trim_start_matches('/').split('/').collect();
    if segments.len() < 2 {
        return false;
    }
    let first = segments[0];
    if first != "api" && first != "internal" {
        return false;
    }
    let static_segments = static_route_segments();
    for segment in &segments {
        if segment.is_empty() || segment.len() > 64 {
            return false;
        }
        if is_route_parameter(segment) || static_segments.contains(segment) {
            continue;
        }
        return false;
    }
    if first == "internal" {
        return segments.get(1) == Some(&"tasks") && segments.len() >= 4;
    }
    segments[1] == "dev" || segments[1] == "prod" || is_route_parameter(segments[1])
}

fn is_route_parameter(segment: &str) -> bool {
    let Some(inner) = segment.strip_prefix('{').and_then(|s| s.strip_suffix('}')) else {
        return false;
    };
    let mut chars = inner.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    first.is_ascii_alphabetic() && chars.all(|character| character.is_ascii_alphanumeric())
}

pub fn normalize_http_path(raw_path: &str) -> Option<String> {
    let pathname = raw_path.split(['?', '#']).next().unwrap_or("");
    if !pathname.starts_with('/') {
        return None;
    }
    let segments: Vec<&str> = pathname
        .split('/')
        .filter(|segment| !segment.is_empty())
        .collect();
    if segments.is_empty() {
        return None;
    }
    let static_segments = static_route_segments();
    let normalized: Vec<String> = segments
        .iter()
        .enumerate()
        .map(|(index, segment)| {
            if static_segments.contains(segment) {
                (*segment).to_string()
            } else if index == 1
                && segments[0] == "api"
                && (*segment == "dev" || *segment == "prod")
            {
                (*segment).to_string()
            } else {
                "{id}".to_string()
            }
        })
        .collect();
    let route = format!("/{}", normalized.join("/"));
    is_allowed_http_route(&route).then_some(route)
}

pub fn normalize_http_url(raw_url: &str) -> Option<String> {
    let parsed = url::Url::parse(raw_url).ok()?;
    normalize_http_path(parsed.path())
}

pub fn is_valid_service_version(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 64
        && value
            .chars()
            .all(|character| character.is_ascii_alphanumeric() || "._@:+-".contains(character))
}

pub fn is_valid_qa_session_id(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 64
        && value.chars().all(|character| {
            character.is_ascii_lowercase() || character.is_ascii_digit() || character == '-'
        })
}

pub fn is_allowed_deployment_environment(value: &str) -> bool {
    matches!(value, "production" | "development" | "qa")
}

pub fn is_loopback_host(host: Option<&str>) -> bool {
    matches!(host, Some("127.0.0.1" | "localhost" | "::1" | "[::1]"))
}

pub fn sanitize_tracestate(header: Option<&str>) -> Option<String> {
    let header = header?;
    if header.is_empty() || header.len() > 512 {
        return None;
    }
    let mut entries: Vec<String> = Vec::new();
    for raw_entry in header.split(',') {
        let entry = raw_entry.trim();
        let Some(separator) = entry.find('=') else {
            continue;
        };
        if separator == 0 {
            continue;
        }
        let key = &entry[..separator];
        let value = &entry[separator + 1..];
        if key != "brados" {
            continue;
        }
        if !is_valid_tracestate_value(value) {
            continue;
        }
        if entries
            .iter()
            .any(|existing| existing.starts_with("brados="))
        {
            continue;
        }
        entries.push(format!("{key}={value}"));
        if entries.len() >= 8 {
            break;
        }
    }
    if entries.is_empty() {
        None
    } else {
        Some(entries.join(","))
    }
}

fn is_valid_tracestate_value(value: &str) -> bool {
    value.len() <= 255
        && value
            .chars()
            .all(|character| (' '..='~').contains(&character))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TraceContext {
    pub trace_id: String,
    pub span_id: String,
    pub trace_flags: String,
    pub trace_state: Option<String>,
}

impl TraceContext {
    pub fn new_root(trace_state: Option<String>) -> Self {
        let trace_id = random_hex(16);
        let span_id = random_hex(8);
        Self {
            trace_id,
            span_id,
            trace_flags: "01".to_string(),
            trace_state,
        }
    }

    pub fn child(&self) -> Self {
        Self {
            trace_id: self.trace_id.clone(),
            span_id: random_hex(8),
            trace_flags: self.trace_flags.clone(),
            trace_state: self.trace_state.clone(),
        }
    }

    pub fn traceparent(&self) -> String {
        format!("00-{}-{}-{}", self.trace_id, self.span_id, self.trace_flags)
    }
}

fn random_hex(bytes: usize) -> String {
    let mut buffer = vec![0_u8; bytes];
    if getrandom::getrandom(&mut buffer).is_err() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|duration| duration.as_nanos())
            .unwrap_or(1);
        for (index, byte) in buffer.iter_mut().enumerate() {
            *byte = (nanos >> (index % 16)) as u8;
        }
    }
    if buffer.iter().all(|byte| *byte == 0) {
        buffer[0] = 1;
    }
    buffer.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn routes_allowlist_and_redact_ids_and_queries() {
        assert_eq!(
            normalize_http_path("/api/dev/meals/chicken-123?secret=food"),
            Some("/api/dev/meals/{id}".to_string())
        );
        assert_eq!(
            normalize_http_path("/api/prod/health-sync/daily-movement"),
            Some("/api/prod/health-sync/daily-movement".to_string())
        );
        assert_eq!(
            normalize_http_path("/internal/tasks/sync/abc/log"),
            Some("/internal/tasks/sync/{id}/log".to_string())
        );
        assert_eq!(
            normalize_http_path("/api/dev/unknown-route/123"),
            Some("/api/dev/{id}/{id}".to_string())
        );
        assert_eq!(normalize_http_path("/private/path"), None);
        assert!(!is_allowed_http_route("/api/dev/meals/123"));
    }

    #[test]
    fn tracestate_only_preserves_vetted_brados_entries() {
        assert_eq!(
            sanitize_tracestate(Some(
                "vendor=ok, brados=qa-1, brados=second, brados=bad\nvalue"
            )),
            Some("brados=qa-1".to_string())
        );
        assert_eq!(sanitize_tracestate(Some("vendor=only")), None);
        assert_eq!(sanitize_tracestate(Some(&"x".repeat(513))), None);
    }

    #[test]
    fn trace_context_round_trips_w3c_header() {
        let root = TraceContext::new_root(Some("brados=qa".to_string()));
        assert_eq!(root.trace_id.len(), 32);
        assert_eq!(root.span_id.len(), 16);
        assert!(root
            .traceparent()
            .starts_with(&format!("00-{}-", root.trace_id)));
        assert!(root.traceparent().ends_with("-01"));
        let child = root.child();
        assert_eq!(child.trace_id, root.trace_id);
        assert_ne!(child.span_id, root.span_id);
    }

    #[test]
    fn typed_attributes_drop_disallowed_values() {
        let attrs = TelemetryAttributes::new()
            .with_route(Some("/api/dev/meals/123".to_string()))
            .with_status(Some(999))
            .with_method(HttpMethod::Get)
            .with_outcome(Outcome::Success)
            .with_source(Source::Cli);
        let pairs = attrs.pairs();
        assert!(!pairs.iter().any(|(key, _)| *key == "http.route"));
        assert!(!pairs
            .iter()
            .any(|(key, _)| *key == "http.response.status_code"));
        assert!(pairs.contains(&("http.request.method", "GET".to_string())));
    }
}
