pub mod contract;

use contract::{
    is_allowed_deployment_environment, is_loopback_host, is_valid_qa_session_id,
    is_valid_service_version, normalize_http_url, sanitize_tracestate, CliCommand, ErrorCategory,
    HttpMethod, Operation, Outcome, Source, TelemetryAttributes, TraceContext, SERVICE_NAME,
};
use serde_json::{json, Value};
use std::collections::{BTreeMap, VecDeque};
use std::env;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use url::Url;

const MAX_RECORDS: usize = 64;
const MAX_BYTES: usize = 256 * 1024;
const RECORD_TTL: Duration = Duration::from_secs(60);
const EXPORT_BUDGET: Duration = Duration::from_millis(900);
const REQUEST_TIMEOUT: Duration = Duration::from_millis(350);
const HISTOGRAM_BOUNDS: &[f64] = &[
    5.0, 10.0, 25.0, 50.0, 100.0, 250.0, 500.0, 1000.0, 2500.0, 5000.0,
];

#[derive(Clone, Debug)]
enum Provider {
    Local {
        base_url: String,
    },
    Hosted {
        intake_base: String,
        appcheck_token: String,
    },
}

#[derive(Clone, Debug)]
pub struct TelemetryConfig {
    provider: Provider,
    deployment_environment: String,
    service_version: String,
    qa_session_id: Option<String>,
    trace_state: Option<String>,
}

impl TelemetryConfig {
    fn resource_attributes(&self) -> Value {
        let mut attributes = vec![
            string_attr("service.name", SERVICE_NAME),
            string_attr("service.version", &self.service_version),
            string_attr("deployment.environment.name", &self.deployment_environment),
        ];
        if matches!(self.provider, Provider::Local { .. }) {
            if let Some(qa_session_id) = &self.qa_session_id {
                attributes.push(string_attr("brad.qa.session_id", qa_session_id));
            }
        }
        Value::Array(attributes)
    }
}

pub fn config_from_lookup<F>(dev: bool, lookup: F) -> Option<TelemetryConfig>
where
    F: Fn(&str) -> Option<String>,
{
    if !is_enabled(lookup("BRADOS_TELEMETRY_ENABLED").as_deref()) {
        return None;
    }

    let provider_name = lookup("BRADOS_TELEMETRY_PROVIDER")
        .map(|value| value.trim().to_ascii_lowercase())
        .filter(|value| !value.is_empty());
    let local_url = lookup("BRADOS_OTEL_BASE_URL").filter(|value| !value.trim().is_empty());
    let use_local = match provider_name.as_deref() {
        Some("local") => true,
        Some("hosted") => false,
        Some(_) => return None,
        None => local_url.is_some(),
    };

    let service_version = lookup("BRADOS_TELEMETRY_SERVICE_VERSION")
        .filter(|value| is_valid_service_version(value))
        .unwrap_or_else(|| env!("CARGO_PKG_VERSION").to_string());
    let trace_state = sanitize_tracestate(lookup("BRADOS_TELEMETRY_TRACESTATE").as_deref());
    let requested_environment = lookup("BRADOS_TELEMETRY_DEPLOYMENT_ENVIRONMENT")
        .filter(|value| is_allowed_deployment_environment(value));

    if use_local {
        let base_url = validate_local_base_url(local_url.as_deref()?)?;
        let deployment_environment = requested_environment.unwrap_or_else(|| "qa".to_string());
        let qa_session_id = lookup("BRAD_OS_QA_ID")
            .or_else(|| lookup("BRADOS_QA_ID"))
            .filter(|value| is_valid_qa_session_id(value));
        return Some(TelemetryConfig {
            provider: Provider::Local { base_url },
            deployment_environment,
            service_version,
            qa_session_id,
            trace_state,
        });
    }

    let api_base = lookup("BRADOS_API_URL")
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| {
            let environment = if dev { "dev" } else { "prod" };
            format!("https://brad-os.web.app/api/{environment}")
        });
    let api_base = validate_hosted_api_base(&api_base)?;
    let appcheck_token =
        lookup("BRADOS_APPCHECK_TOKEN").filter(|value| !value.trim().is_empty())?;
    let default_environment = if dev { "development" } else { "production" };
    let deployment_environment =
        requested_environment.unwrap_or_else(|| default_environment.to_string());
    Some(TelemetryConfig {
        provider: Provider::Hosted {
            intake_base: format!("{}/telemetry/cli/v1", api_base.trim_end_matches('/')),
            appcheck_token,
        },
        deployment_environment,
        service_version,
        qa_session_id: None,
        trace_state,
    })
}

fn is_enabled(value: Option<&str>) -> bool {
    matches!(
        value
            .map(|inner| inner.trim().to_ascii_lowercase())
            .as_deref(),
        Some("1" | "true" | "yes" | "on")
    )
}

fn validate_local_base_url(raw: &str) -> Option<String> {
    let parsed = Url::parse(raw).ok()?;
    if parsed.username() != "" || parsed.password().is_some() {
        return None;
    }
    if parsed.query().is_some() || parsed.fragment().is_some() {
        return None;
    }
    if !matches!(parsed.scheme(), "http" | "https") {
        return None;
    }
    if !is_loopback_host(parsed.host_str()) {
        return None;
    }
    if parsed.path() != "/" && !parsed.path().is_empty() {
        return None;
    }
    Some(parsed.as_str().trim_end_matches('/').to_string())
}

fn validate_hosted_api_base(raw: &str) -> Option<String> {
    let parsed = Url::parse(raw).ok()?;
    if parsed.username() != "" || parsed.password().is_some() {
        return None;
    }
    if parsed.query().is_some() || parsed.fragment().is_some() {
        return None;
    }
    if parsed.scheme() != "https" && !is_loopback_host(parsed.host_str()) {
        return None;
    }
    if !matches!(parsed.scheme(), "http" | "https") {
        return None;
    }
    Some(parsed.as_str().trim_end_matches('/').to_string())
}

#[derive(Clone, Debug)]
enum RecordKind {
    Span {
        trace_id: String,
        span_id: String,
        parent_span_id: Option<String>,
        trace_state: Option<String>,
        name: &'static str,
        kind: u8,
        start_ns: u128,
        end_ns: u128,
        status: u8,
    },
    Event {
        trace_id: Option<String>,
        span_id: Option<String>,
        name: &'static str,
        time_ns: u128,
        severity_number: u8,
        severity_text: &'static str,
    },
    Counter {
        name: &'static str,
        value: u64,
        time_ns: u128,
    },
    Duration {
        name: &'static str,
        duration_ms: f64,
        time_ns: u128,
    },
}

#[derive(Clone, Debug)]
struct Record {
    kind: RecordKind,
    attributes: TelemetryAttributes,
    enqueued_at: Instant,
    estimated_bytes: usize,
}

impl Record {
    fn new(kind: RecordKind, attributes: TelemetryAttributes) -> Self {
        let estimated_bytes = 160 + attributes.estimated_bytes();
        Self {
            kind,
            attributes,
            enqueued_at: Instant::now(),
            estimated_bytes,
        }
    }
}

#[derive(Debug)]
struct TelemetryState {
    config: TelemetryConfig,
    records: VecDeque<Record>,
    queued_bytes: usize,
    command_context: Option<TraceContext>,
}

impl TelemetryState {
    fn enqueue(&mut self, record: Record) {
        if record.estimated_bytes > MAX_BYTES {
            return;
        }
        let now = Instant::now();
        while let Some(front) = self.records.front() {
            if now.duration_since(front.enqueued_at) < RECORD_TTL {
                break;
            }
            if let Some(dropped) = self.records.pop_front() {
                self.queued_bytes = self.queued_bytes.saturating_sub(dropped.estimated_bytes);
            }
        }
        while self.records.len() >= MAX_RECORDS
            || self.queued_bytes.saturating_add(record.estimated_bytes) > MAX_BYTES
        {
            let Some(dropped) = self.records.pop_front() else {
                break;
            };
            self.queued_bytes = self.queued_bytes.saturating_sub(dropped.estimated_bytes);
        }
        self.queued_bytes = self.queued_bytes.saturating_add(record.estimated_bytes);
        self.records.push_back(record);
    }
}

#[derive(Clone, Debug, Default)]
pub struct Telemetry {
    inner: Option<Arc<Mutex<TelemetryState>>>,
}

impl Telemetry {
    pub fn disabled() -> Self {
        Self { inner: None }
    }

    pub fn from_env(dev: bool) -> Self {
        match config_from_lookup(dev, |key| env::var(key).ok()) {
            Some(config) => Self::configured(config),
            None => Self::disabled(),
        }
    }

    pub(crate) fn configured(config: TelemetryConfig) -> Self {
        Self {
            inner: Some(Arc::new(Mutex::new(TelemetryState {
                config,
                records: VecDeque::new(),
                queued_bytes: 0,
                command_context: None,
            }))),
        }
    }

    pub fn start_command(&self, command: CliCommand) -> CommandSpan {
        let Some(inner) = &self.inner else {
            return CommandSpan {
                telemetry: self.clone(),
                command,
                context: None,
                start: Instant::now(),
                start_ns: unix_nanos(),
            };
        };
        let context = {
            let mut state = match inner.lock() {
                Ok(state) => state,
                Err(_) => {
                    return CommandSpan {
                        telemetry: self.clone(),
                        command,
                        context: None,
                        start: Instant::now(),
                        start_ns: unix_nanos(),
                    }
                }
            };
            let context = TraceContext::new_root(state.config.trace_state.clone());
            state.command_context = Some(context.clone());
            context
        };
        CommandSpan {
            telemetry: self.clone(),
            command,
            context: Some(context),
            start: Instant::now(),
            start_ns: unix_nanos(),
        }
    }

    pub fn begin_http(&self, method: HttpMethod, url: &str) -> HttpSpan {
        let start = Instant::now();
        let start_ns = unix_nanos();
        let route = normalize_http_url(url);
        let Some(inner) = &self.inner else {
            return HttpSpan {
                telemetry: self.clone(),
                method,
                route,
                context: None,
                parent_span_id: None,
                start,
                start_ns,
            };
        };
        let Ok(state) = inner.lock() else {
            return HttpSpan {
                telemetry: self.clone(),
                method,
                route,
                context: None,
                parent_span_id: None,
                start,
                start_ns,
            };
        };
        let (context, parent_span_id) = match &state.command_context {
            Some(parent) => {
                let parent_span_id = parent.span_id.clone();
                let child = parent.child();
                (child, Some(parent_span_id))
            }
            None => {
                let root = TraceContext::new_root(state.config.trace_state.clone());
                (root.child(), None)
            }
        };
        drop(state);
        HttpSpan {
            telemetry: self.clone(),
            method,
            route,
            context: Some(context),
            parent_span_id,
            start,
            start_ns,
        }
    }

    pub fn finish(&self) {
        let Some(inner) = &self.inner else {
            return;
        };
        let (config, records) = {
            let Ok(mut state) = inner.lock() else {
                return;
            };
            let now = Instant::now();
            while let Some(front) = state.records.front() {
                if now.duration_since(front.enqueued_at) < RECORD_TTL {
                    break;
                }
                if let Some(dropped) = state.records.pop_front() {
                    state.queued_bytes = state.queued_bytes.saturating_sub(dropped.estimated_bytes);
                }
            }
            let records: Vec<Record> = state.records.drain(..).collect();
            state.queued_bytes = 0;
            state.command_context = None;
            (state.config.clone(), records)
        };
        export_records(&config, &records);
    }

    fn enqueue(&self, record: Record) {
        if let Some(inner) = &self.inner {
            if let Ok(mut state) = inner.lock() {
                state.enqueue(record);
            }
        }
    }
}

#[derive(Debug)]
pub struct CommandSpan {
    telemetry: Telemetry,
    command: CliCommand,
    context: Option<TraceContext>,
    start: Instant,
    start_ns: u128,
}

impl CommandSpan {
    pub fn finish(self, result: &Result<(), crate::error::CliError>) {
        if self.context.is_none() {
            return;
        }
        let end_ns = unix_nanos();
        let duration_ms = self.start.elapsed().as_secs_f64() * 1000.0;
        let (outcome, error_category) = match result {
            Ok(()) => (Outcome::Success, None),
            Err(error) => (Outcome::Error, Some(error.telemetry_category())),
        };
        let attributes = TelemetryAttributes::new()
            .with_command(self.command)
            .with_operation(Operation::Request)
            .with_outcome(outcome)
            .with_error_type(error_category)
            .with_source(Source::Cli);
        let (trace_id, span_id, trace_state) = match &self.context {
            Some(context) => (
                context.trace_id.clone(),
                context.span_id.clone(),
                context.trace_state.clone(),
            ),
            None => return,
        };
        self.telemetry.enqueue(Record::new(
            RecordKind::Span {
                trace_id: trace_id.clone(),
                span_id: span_id.clone(),
                parent_span_id: None,
                trace_state,
                name: "cli.command",
                kind: 1,
                start_ns: self.start_ns,
                end_ns,
                status: if outcome == Outcome::Success { 1 } else { 2 },
            },
            attributes.clone(),
        ));
        let severity = if outcome == Outcome::Success { 9 } else { 17 };
        let severity_text = if outcome == Outcome::Success {
            "INFO"
        } else {
            "ERROR"
        };
        self.telemetry.enqueue(Record::new(
            RecordKind::Event {
                trace_id: Some(trace_id),
                span_id: Some(span_id),
                name: "cli.command.completed",
                time_ns: end_ns,
                severity_number: severity,
                severity_text,
            },
            attributes.clone(),
        ));
        self.telemetry.enqueue(Record::new(
            RecordKind::Counter {
                name: "brad.cli.commands",
                value: 1,
                time_ns: end_ns,
            },
            attributes.clone(),
        ));
        self.telemetry.enqueue(Record::new(
            RecordKind::Duration {
                name: "brad.cli.command.duration",
                duration_ms,
                time_ns: end_ns,
            },
            attributes,
        ));
    }
}

#[derive(Debug)]
pub struct HttpSpan {
    telemetry: Telemetry,
    method: HttpMethod,
    route: Option<String>,
    context: Option<TraceContext>,
    parent_span_id: Option<String>,
    start: Instant,
    start_ns: u128,
}

impl HttpSpan {
    pub fn traceparent(&self) -> Option<String> {
        self.context.as_ref().map(TraceContext::traceparent)
    }

    pub fn tracestate(&self) -> Option<String> {
        self.context
            .as_ref()
            .and_then(|context| context.trace_state.clone())
    }

    pub fn finish(self, status: Option<u16>, error: Option<ErrorCategory>) {
        if self.context.is_none() {
            return;
        }
        let end_ns = unix_nanos();
        let duration_ms = self.start.elapsed().as_secs_f64() * 1000.0;
        let category = error.or_else(|| match status {
            Some(400..=499) => Some(ErrorCategory::Http4xx),
            Some(500..=599) => Some(ErrorCategory::Http5xx),
            Some(300..=399) => Some(ErrorCategory::Unknown),
            _ => None,
        });
        let outcome = if category.is_some() {
            Outcome::Error
        } else {
            Outcome::Success
        };
        let attributes = TelemetryAttributes::new()
            .with_method(self.method)
            .with_route(self.route.clone())
            .with_status(status)
            .with_operation(Operation::Request)
            .with_outcome(outcome)
            .with_error_type(category)
            .with_source(Source::Cli);
        let Some(context) = &self.context else {
            return;
        };
        self.telemetry.enqueue(Record::new(
            RecordKind::Span {
                trace_id: context.trace_id.clone(),
                span_id: context.span_id.clone(),
                parent_span_id: self.parent_span_id.clone(),
                trace_state: context.trace_state.clone(),
                name: "http.client.request",
                kind: 3,
                start_ns: self.start_ns,
                end_ns,
                status: if outcome == Outcome::Success { 1 } else { 2 },
            },
            attributes.clone(),
        ));
        let severity_number = if outcome == Outcome::Success { 9 } else { 17 };
        let severity_text = if outcome == Outcome::Success {
            "INFO"
        } else {
            "ERROR"
        };
        self.telemetry.enqueue(Record::new(
            RecordKind::Event {
                trace_id: Some(context.trace_id.clone()),
                span_id: Some(context.span_id.clone()),
                name: "cli.http_request.completed",
                time_ns: end_ns,
                severity_number,
                severity_text,
            },
            attributes.clone(),
        ));
        self.telemetry.enqueue(Record::new(
            RecordKind::Counter {
                name: "brad.cli.http.requests",
                value: 1,
                time_ns: end_ns,
            },
            attributes,
        ));
        let _ = duration_ms;
    }
}

fn unix_nanos() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_nanos())
        .unwrap_or(0)
}

fn string_attr(key: &str, value: &str) -> Value {
    json!({"key": key, "value": {"stringValue": value}})
}

fn int_attr(key: &str, value: i64) -> Value {
    json!({"key": key, "value": {"intValue": value.to_string()}})
}

fn attributes_value(attributes: &TelemetryAttributes) -> Value {
    let values: Vec<Value> = attributes
        .pairs()
        .into_iter()
        .map(|(key, value)| {
            if key == "http.response.status_code" {
                value
                    .parse::<i64>()
                    .map(|parsed| int_attr(key, parsed))
                    .unwrap_or_else(|_| string_attr(key, &value))
            } else {
                string_attr(key, &value)
            }
        })
        .collect();
    Value::Array(values)
}

fn scope_value(version: &str) -> Value {
    json!({"name": SERVICE_NAME, "version": version})
}

fn build_traces(config: &TelemetryConfig, records: &[Record]) -> Option<Value> {
    let spans: Vec<Value> = records
        .iter()
        .filter_map(|record| match &record.kind {
            RecordKind::Span {
                trace_id,
                span_id,
                parent_span_id,
                trace_state,
                name,
                kind,
                start_ns,
                end_ns,
                status,
            } => {
                let mut span = json!({
                    "traceId": trace_id,
                    "spanId": span_id,
                    "name": name,
                    "kind": kind,
                    "startTimeUnixNano": start_ns.to_string(),
                    "endTimeUnixNano": end_ns.to_string(),
                    "attributes": attributes_value(&record.attributes),
                    "status": {"code": status}
                });
                if let Some(parent) = parent_span_id {
                    span["parentSpanId"] = Value::String(parent.clone());
                }
                if let Some(state) = trace_state {
                    span["traceState"] = Value::String(state.clone());
                }
                Some(span)
            }
            _ => None,
        })
        .collect();
    if spans.is_empty() {
        return None;
    }
    Some(json!({
        "resourceSpans": [{
            "resource": {"attributes": config.resource_attributes()},
            "scopeSpans": [{"scope": scope_value(&config.service_version), "spans": spans}]
        }]
    }))
}

fn build_logs(config: &TelemetryConfig, records: &[Record]) -> Option<Value> {
    let log_records: Vec<Value> = records
        .iter()
        .filter_map(|record| match &record.kind {
            RecordKind::Event {
                trace_id,
                span_id,
                name,
                time_ns,
                severity_number,
                severity_text,
            } => {
                let mut entry = json!({
                    "timeUnixNano": time_ns.to_string(),
                    "severityNumber": severity_number,
                    "severityText": severity_text,
                    "body": {"stringValue": name},
                    "eventName": name,
                    "attributes": attributes_value(&record.attributes)
                });
                if let Some(trace_id) = trace_id {
                    entry["traceId"] = Value::String(trace_id.clone());
                }
                if let Some(span_id) = span_id {
                    entry["spanId"] = Value::String(span_id.clone());
                }
                Some(entry)
            }
            _ => None,
        })
        .collect();
    if log_records.is_empty() {
        return None;
    }
    Some(json!({
        "resourceLogs": [{
            "resource": {"attributes": config.resource_attributes()},
            "scopeLogs": [{"scope": scope_value(&config.service_version), "logRecords": log_records}]
        }]
    }))
}

fn build_metrics(config: &TelemetryConfig, records: &[Record]) -> Option<Value> {
    let mut counters: BTreeMap<(&'static str, String), (u64, u128, TelemetryAttributes)> =
        BTreeMap::new();
    let mut durations: BTreeMap<&'static str, Vec<(f64, u128, TelemetryAttributes)>> =
        BTreeMap::new();
    for record in records {
        match &record.kind {
            RecordKind::Counter {
                name,
                value,
                time_ns,
            } => {
                let name = *name;
                let key = (name, attributes_key(&record.attributes));
                let entry = counters
                    .entry(key)
                    .or_insert((0, *time_ns, record.attributes.clone()));
                entry.0 = entry.0.saturating_add(*value);
                entry.1 = entry.1.max(*time_ns);
            }
            RecordKind::Duration {
                name,
                duration_ms,
                time_ns,
            } => {
                durations.entry(name).or_default().push((
                    *duration_ms,
                    *time_ns,
                    record.attributes.clone(),
                ));
            }
            _ => {}
        }
    }
    let mut metrics: Vec<Value> = Vec::new();
    if !counters.is_empty() {
        let mut by_name: BTreeMap<&'static str, Vec<Value>> = BTreeMap::new();
        for ((name, _), (value, time_ns, attributes)) in counters {
            let point = json!({
                "attributes": attributes_value(&attributes),
                "startTimeUnixNano": time_ns.saturating_sub(1_000_000).to_string(),
                "timeUnixNano": time_ns.to_string(),
                "asInt": value.to_string()
            });
            by_name.entry(name).or_default().push(point);
        }
        for (name, points) in by_name {
            metrics.push(json!({
                "name": name,
                "sum": {
                    "aggregationTemporality": 1,
                    "isMonotonic": true,
                    "dataPoints": points
                }
            }));
        }
    }
    for (name, samples) in durations {
        let points: Vec<Value> = samples
            .into_iter()
            .map(|(duration_ms, time_ns, attributes)| {
                let mut bucket_counts = vec![0_u64; HISTOGRAM_BOUNDS.len() + 1];
                let mut bucket_index = HISTOGRAM_BOUNDS.len();
                for (index, bound) in HISTOGRAM_BOUNDS.iter().enumerate() {
                    if duration_ms <= *bound {
                        bucket_index = index;
                        break;
                    }
                }
                bucket_counts[bucket_index] = 1;
                let counts: Vec<String> = bucket_counts
                    .into_iter()
                    .map(|count| count.to_string())
                    .collect();
                json!({
                    "attributes": attributes_value(&attributes),
                    "startTimeUnixNano": time_ns.saturating_sub(1_000_000).to_string(),
                    "timeUnixNano": time_ns.to_string(),
                    "count": "1",
                    "sum": duration_ms,
                    "min": duration_ms,
                    "max": duration_ms,
                    "bucketCounts": counts,
                    "explicitBounds": HISTOGRAM_BOUNDS
                })
            })
            .collect();
        metrics.push(json!({
            "name": name,
            "unit": "ms",
            "histogram": {
                "aggregationTemporality": 1,
                "dataPoints": points
            }
        }));
    }
    if metrics.is_empty() {
        return None;
    }
    Some(json!({
        "resourceMetrics": [{
            "resource": {"attributes": config.resource_attributes()},
            "scopeMetrics": [{"scope": scope_value(&config.service_version), "metrics": metrics}]
        }]
    }))
}

fn attributes_key(attributes: &TelemetryAttributes) -> String {
    attributes
        .pairs()
        .into_iter()
        .map(|(key, value)| format!("{key}={value}"))
        .collect::<Vec<_>>()
        .join("&")
}

fn export_records(config: &TelemetryConfig, records: &[Record]) {
    if records.is_empty() {
        return;
    }
    let deadline = Instant::now() + EXPORT_BUDGET;
    if let Some(payload) = build_traces(config, records) {
        export_signals(config, "traces", &payload, deadline);
    }
    if let Some(payload) = build_logs(config, records) {
        export_signals(config, "logs", &payload, deadline);
    }
    if let Some(payload) = build_metrics(config, records) {
        export_signals(config, "metrics", &payload, deadline);
    }
}

fn export_signals(config: &TelemetryConfig, signal: &str, payload: &Value, deadline: Instant) {
    let remaining = deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        return;
    }
    let Ok(body) = serde_json::to_vec(payload) else {
        return;
    };
    if body.is_empty() || body.len() > MAX_BYTES {
        return;
    }
    let timeout = remaining.min(REQUEST_TIMEOUT);
    let (url, token) = match &config.provider {
        Provider::Local { base_url } => (format!("{base_url}/v1/{signal}"), None),
        Provider::Hosted {
            intake_base,
            appcheck_token,
        } => (
            format!("{intake_base}/{signal}"),
            Some(appcheck_token.clone()),
        ),
    };
    let mut builder = match ureq::post(&url)
        .config()
        .http_status_as_error(false)
        .max_redirects(0)
        .max_redirects_will_error(false)
        .timeout_global(Some(timeout))
        .build()
    {
        request => request,
    };
    if let Some(token) = token {
        builder = builder.header("x-firebase-appcheck", &token);
    }
    let _ = builder.content_type("application/json").send(body);
}

pub fn origin_of(raw_url: &str) -> Option<String> {
    Url::parse(raw_url)
        .ok()
        .map(|url| url.origin().ascii_serialization())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn lookup(values: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let map: HashMap<String, String> = values
            .iter()
            .map(|(key, value)| ((*key).to_string(), (*value).to_string()))
            .collect();
        move |key| map.get(key).cloned()
    }

    #[test]
    fn default_configuration_is_disabled() {
        assert!(config_from_lookup(false, |_| None).is_none());
        assert!(
            config_from_lookup(false, lookup(&[("BRADOS_TELEMETRY_ENABLED", "false")])).is_none()
        );
        assert!(
            config_from_lookup(false, lookup(&[("BRADOS_TELEMETRY_ENABLED", "maybe")])).is_none()
        );
    }

    #[test]
    fn local_provider_requires_loopback_and_keeps_qa_session_local() {
        let config = config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "true"),
                ("BRADOS_OTEL_BASE_URL", "http://127.0.0.1:4318/"),
                ("BRAD_OS_QA_ID", "qa-session-42"),
                ("BRADOS_TELEMETRY_DEPLOYMENT_ENVIRONMENT", "qa"),
            ]),
        )
        .expect("local telemetry config should be valid");
        assert!(matches!(config.provider, Provider::Local { .. }));
        assert_eq!(config.qa_session_id.as_deref(), Some("qa-session-42"));
        assert_eq!(config.deployment_environment, "qa");

        let remote = config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "true"),
                ("BRADOS_OTEL_BASE_URL", "https://collector.example.com"),
            ]),
        );
        assert!(remote.is_none());
        let path = config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "true"),
                ("BRADOS_OTEL_BASE_URL", "http://127.0.0.1:4318/private"),
            ]),
        );
        assert!(path.is_none());
    }

    #[test]
    fn hosted_provider_uses_existing_api_and_appcheck_settings() {
        let config = config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "1"),
                ("BRADOS_TELEMETRY_PROVIDER", "hosted"),
                ("BRADOS_API_URL", "https://brad-os.web.app/api/prod"),
                ("BRADOS_APPCHECK_TOKEN", "synthetic-token"),
            ]),
        )
        .expect("hosted telemetry config should be valid");
        match config.provider {
            Provider::Hosted {
                intake_base,
                appcheck_token,
            } => {
                assert_eq!(
                    intake_base,
                    "https://brad-os.web.app/api/prod/telemetry/cli/v1"
                );
                assert_eq!(appcheck_token, "synthetic-token");
            }
            _ => panic!("expected hosted provider"),
        }
        assert_eq!(config.deployment_environment, "production");
        assert!(config.qa_session_id.is_none());
    }

    #[test]
    fn missing_appcheck_or_invalid_provider_disables_hosted_export() {
        assert!(config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "1"),
                ("BRADOS_TELEMETRY_PROVIDER", "hosted"),
                ("BRADOS_API_URL", "https://brad-os.web.app/api/prod"),
            ]),
        )
        .is_none());
        assert!(config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "1"),
                ("BRADOS_TELEMETRY_PROVIDER", "other"),
            ]),
        )
        .is_none());
    }

    #[test]
    fn records_redact_concrete_routes_and_never_carry_raw_error_text() {
        let config = config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "1"),
                ("BRADOS_OTEL_BASE_URL", "http://127.0.0.1:4318"),
                ("BRAD_OS_QA_ID", "qa-123"),
            ]),
        )
        .unwrap();
        let telemetry = Telemetry::configured(config.clone());
        let command = telemetry.start_command(CliCommand::Meals);
        let http = telemetry.begin_http(
            HttpMethod::Get,
            "https://brad-os.web.app/api/prod/meals/chicken-123?secret=food",
        );
        assert!(http.traceparent().is_some());
        http.finish(Some(404), None);
        let error = crate::error::CliError::Api {
            code: "NOT_FOUND".to_string(),
            message: "Chicken Salad secret details".to_string(),
        };
        let result: Result<(), crate::error::CliError> = Err(error);
        command.finish(&result);
        let records = {
            let mut state = telemetry.inner.as_ref().unwrap().lock().unwrap();
            state.records.drain(..).collect::<Vec<_>>()
        };
        let traces = build_traces(&config, &records).unwrap();
        let logs = build_logs(&config, &records).unwrap();
        let metrics = build_metrics(&config, &records).unwrap();
        let combined =
            serde_json::json!({"traces": traces, "logs": logs, "metrics": metrics}).to_string();
        assert!(combined.contains("/api/prod/meals/{id}"));
        assert!(!combined.contains("chicken-123"));
        assert!(!combined.contains("secret"));
        assert!(!combined.contains("Chicken Salad"));
        assert!(combined.contains("cli.command"));
        assert!(combined.contains("http.client.request"));
        assert!(combined.contains("brad.cli.command.duration"));
    }

    #[test]
    fn queue_is_bounded_and_expires_records() {
        let config = config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "1"),
                ("BRADOS_OTEL_BASE_URL", "http://127.0.0.1:4318"),
            ]),
        )
        .unwrap();
        let telemetry = Telemetry::configured(config);
        let command = telemetry.start_command(CliCommand::Training);
        {
            let mut state = telemetry.inner.as_ref().unwrap().lock().unwrap();
            for index in 0..(MAX_RECORDS + 10) {
                state.enqueue(Record::new(
                    RecordKind::Counter {
                        name: "brad.cli.commands",
                        value: 1,
                        time_ns: index as u128,
                    },
                    TelemetryAttributes::new(),
                ));
            }
            assert_eq!(state.records.len(), MAX_RECORDS);
            assert!(state.queued_bytes <= MAX_BYTES);
        }
        command.finish(&Ok(()));
    }

    #[test]
    fn exits_cleanly_with_unreachable_collector() {
        let config = config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "1"),
                ("BRADOS_OTEL_BASE_URL", "http://127.0.0.1:9"),
            ]),
        )
        .unwrap();
        let telemetry = Telemetry::configured(config);
        let command = telemetry.start_command(CliCommand::Meals);
        command.finish(&Ok(()));
        let start = Instant::now();
        telemetry.finish();
        assert!(start.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn origin_is_scoped_for_propagation() {
        assert_eq!(
            origin_of("https://brad-os.web.app/api/prod/meals"),
            Some("https://brad-os.web.app".to_string())
        );
        assert_eq!(
            origin_of("http://127.0.0.1:8080/api/dev"),
            Some("http://127.0.0.1:8080".to_string())
        );
        assert_ne!(
            origin_of("https://brad-os.web.app/api/prod"),
            origin_of("https://attacker.example/api/prod")
        );
        assert_eq!(origin_of("not a url"), None);
    }

    #[test]
    fn configuration_rejects_unsafe_values_and_applies_defaults() {
        let local = |url: &str| {
            config_from_lookup(
                false,
                lookup(&[
                    ("BRADOS_TELEMETRY_ENABLED", "true"),
                    ("BRADOS_TELEMETRY_PROVIDER", "local"),
                    ("BRADOS_OTEL_BASE_URL", url),
                ]),
            )
        };
        assert!(local("https://collector.example").is_none());
        assert!(local("http://user:pass@127.0.0.1:4318").is_none());
        assert!(local("http://127.0.0.1:4318?source=qa").is_none());
        assert!(local("http://127.0.0.1:4318#fragment").is_none());
        assert!(local("http://127.0.0.1:4318/private").is_none());
        assert!(local("ftp://127.0.0.1:4318").is_none());
        assert!(local("http://localhost:4318/").is_some());
        assert!(local("http://[::1]:4318").is_some());
        assert!(config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "true"),
                ("BRADOS_TELEMETRY_PROVIDER", "local"),
            ]),
        )
        .is_none());

        let hosted = |api_url: Option<&str>, dev: bool| {
            let mut values = vec![
                ("BRADOS_TELEMETRY_ENABLED", "true"),
                ("BRADOS_TELEMETRY_PROVIDER", "hosted"),
                ("BRADOS_APPCHECK_TOKEN", "synthetic-token"),
            ];
            if let Some(api_url) = api_url {
                values.push(("BRADOS_API_URL", api_url));
            }
            config_from_lookup(dev, lookup(&values))
        };
        assert!(hosted(Some("http://collector.example/api"), false).is_none());
        assert!(hosted(Some("https://user:pass@brad-os.web.app/api/prod"), false).is_none());
        assert!(hosted(Some("https://brad-os.web.app/api/prod?x=1"), false).is_none());
        assert!(hosted(Some("ftp://brad-os.web.app/api/prod"), false).is_none());
        let dev = hosted(None, true).unwrap();
        assert_eq!(dev.deployment_environment, "development");
        assert!(
            matches!(dev.provider, Provider::Hosted { ref intake_base, .. } if intake_base == "https://brad-os.web.app/api/dev/telemetry/cli/v1")
        );
        let prod = hosted(None, false).unwrap();
        assert_eq!(prod.deployment_environment, "production");

        let config = config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "true"),
                ("BRADOS_TELEMETRY_PROVIDER", "local"),
                ("BRADOS_OTEL_BASE_URL", "http://127.0.0.1:4318"),
                ("BRADOS_QA_ID", "fallback-qa"),
                ("BRADOS_TELEMETRY_SERVICE_VERSION", "bad version"),
                ("BRADOS_TELEMETRY_DEPLOYMENT_ENVIRONMENT", "staging"),
                ("BRADOS_TELEMETRY_TRACESTATE", "brados=qa,vendor=no"),
            ]),
        )
        .unwrap();
        assert_eq!(config.qa_session_id.as_deref(), Some("fallback-qa"));
        assert_eq!(config.service_version, env!("CARGO_PKG_VERSION"));
        assert_eq!(config.deployment_environment, "qa");
        assert_eq!(config.trace_state.as_deref(), Some("brados=qa"));
    }

    #[test]
    fn disabled_and_empty_telemetry_are_export_safe() {
        let telemetry = Telemetry::disabled();
        let command = telemetry.start_command(CliCommand::Training);
        let http = telemetry.begin_http(
            HttpMethod::Get,
            "https://brad-os.web.app/api/prod/training/consistency",
        );
        assert!(http.traceparent().is_none());
        http.finish(Some(500), None);
        command.finish(&Err(crate::error::CliError::MissingConfig("X".to_string())));
        telemetry.finish();

        let config = config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "true"),
                ("BRADOS_OTEL_BASE_URL", "http://127.0.0.1:9"),
            ]),
        )
        .unwrap();
        assert!(build_traces(&config, &[]).is_none());
        assert!(build_logs(&config, &[]).is_none());
        assert!(build_metrics(&config, &[]).is_none());
        let payload = json!({"resourceSpans":[]});
        export_signals(&config, "traces", &payload, Instant::now());
    }

    #[test]
    fn command_http_error_and_metric_branches_are_serialized() {
        let config = config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "true"),
                ("BRADOS_OTEL_BASE_URL", "http://127.0.0.1:9"),
            ]),
        )
        .unwrap();
        let telemetry = Telemetry::configured(config.clone());
        let command = telemetry.start_command(CliCommand::Meals);
        let http = telemetry.begin_http(
            HttpMethod::Post,
            "https://brad-os.web.app/api/prod/meals/123",
        );
        http.finish(Some(503), None);
        let http = telemetry.begin_http(
            HttpMethod::Put,
            "https://brad-os.web.app/api/prod/meals/123",
        );
        http.finish(Some(302), None);
        let http = telemetry.begin_http(
            HttpMethod::Delete,
            "https://brad-os.web.app/private/path?secret=1",
        );
        http.finish(None, Some(ErrorCategory::Timeout));
        command.finish(&Err(crate::error::CliError::Api {
            code: "INVALID_REQUEST".to_string(),
            message: "private".to_string(),
        }));
        let records = {
            let mut state = telemetry.inner.as_ref().unwrap().lock().unwrap();
            let mut records: Vec<Record> = state.records.drain(..).collect();
            records.extend([
                Record::new(
                    RecordKind::Duration {
                        name: "brad.cli.command.duration",
                        duration_ms: 1.0,
                        time_ns: 1,
                    },
                    TelemetryAttributes::new(),
                ),
                Record::new(
                    RecordKind::Duration {
                        name: "brad.cli.command.duration",
                        duration_ms: 10.0,
                        time_ns: 2,
                    },
                    TelemetryAttributes::new(),
                ),
                Record::new(
                    RecordKind::Duration {
                        name: "brad.cli.command.duration",
                        duration_ms: 5000.0,
                        time_ns: 3,
                    },
                    TelemetryAttributes::new(),
                ),
                Record::new(
                    RecordKind::Duration {
                        name: "brad.cli.command.duration",
                        duration_ms: 9999.0,
                        time_ns: 4,
                    },
                    TelemetryAttributes::new(),
                ),
                Record::new(
                    RecordKind::Counter {
                        name: "brad.cli.commands",
                        value: 2,
                        time_ns: 5,
                    },
                    TelemetryAttributes::new(),
                ),
                Record::new(
                    RecordKind::Counter {
                        name: "brad.cli.commands",
                        value: 3,
                        time_ns: 6,
                    },
                    TelemetryAttributes::new(),
                ),
            ]);
            records
        };
        let traces = build_traces(&config, &records).unwrap().to_string();
        let logs = build_logs(&config, &records).unwrap().to_string();
        let metrics = build_metrics(&config, &records).unwrap().to_string();
        assert!(traces.contains("http.client.request"));
        assert!(traces.contains("http_5xx"));
        assert!(logs.contains("cli.http_request.completed"));
        assert!(metrics.contains("brad.cli.command.duration"));
        assert!(metrics.contains("\"asInt\":\"5\""));
        assert!(!traces.contains("private"));
        assert!(!logs.contains("private"));
    }

    #[test]
    fn expired_and_oversized_records_are_dropped() {
        let config = config_from_lookup(
            false,
            lookup(&[
                ("BRADOS_TELEMETRY_ENABLED", "true"),
                ("BRADOS_OTEL_BASE_URL", "http://127.0.0.1:9"),
            ]),
        )
        .unwrap();
        let telemetry = Telemetry::configured(config);
        {
            let mut state = telemetry.inner.as_ref().unwrap().lock().unwrap();
            let mut record = Record::new(
                RecordKind::Counter {
                    name: "brad.cli.commands",
                    value: 1,
                    time_ns: 1,
                },
                TelemetryAttributes::new(),
            );
            record.enqueued_at = Instant::now() - Duration::from_secs(61);
            state.enqueue(record);
            state.enqueue(Record::new(
                RecordKind::Counter {
                    name: "brad.cli.commands",
                    value: 1,
                    time_ns: 2,
                },
                TelemetryAttributes::new(),
            ));
            let mut oversized = Record::new(
                RecordKind::Counter {
                    name: "brad.cli.commands",
                    value: 1,
                    time_ns: 3,
                },
                TelemetryAttributes::new(),
            );
            oversized.estimated_bytes = MAX_BYTES + 1;
            state.enqueue(oversized);
            assert_eq!(state.records.len(), 1);
        }
        telemetry.finish();
    }
}
