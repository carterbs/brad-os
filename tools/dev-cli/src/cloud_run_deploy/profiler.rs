use super::{
    env_value, expect_json_string, parse_optional_secret_version, secret_ref, DeploymentConfig,
    TelemetryDeployment, DEFAULT_TELEMETRY_DEPLOYMENT_ENVIRONMENT, SERVICE, STARTUP_PROBE_PORT,
};
use serde_json::Value;
use std::{env, io::Write};

pub(super) const SIDECAR_CONTAINER: &str = "datadog-profiler";
const SECRET_VERSION_ENV: &str = "BRAD_DATADOG_PROFILER_SECRET_VERSION";
const PROFILER_SECRET: &str = "DATADOG_PROFILER_API_KEY";
const IMAGE: &str = "gcr.io/datadoghq/serverless-init@sha256:6cf3c0a6118db8f1f1d930b951251ea1477af362c34d66c487ca6205cd19a2eb"; // 1.14.0
const PROFILE_SITE: &str = "us5.datadoghq.com";
const HEALTH_PORT: u64 = 12345;
const SIDECAR_CPU: &str = "1";
const SIDECAR_MEMORY: &str = "512Mi";
const SIDECAR_KEY_ENV: &str = "DD_API_KEY";

pub(super) fn secret_version_from_env() -> Result<Option<String>, String> {
    let version = match env::var(SECRET_VERSION_ENV) {
        Ok(version) => Some(version),
        Err(env::VarError::NotPresent) => None,
        Err(env::VarError::NotUnicode(_)) => {
            return Err(format!(
                "{SECRET_VERSION_ENV} must be a numeric secret version"
            ));
        }
    };
    parse_optional_secret_version(SECRET_VERSION_ENV, version)
}

fn api_env_vars(config: &DeploymentConfig) -> [(&str, &str); 12] {
    let deployment_environment = match &config.telemetry {
        TelemetryDeployment::Enabled(telemetry) => telemetry.deployment_environment.as_str(),
        TelemetryDeployment::Disabled => DEFAULT_TELEMETRY_DEPLOYMENT_ENVIRONMENT,
    };
    [
        (
            "NODE_OPTIONS",
            "--require=./packages/functions/profiling.cjs",
        ),
        ("DD_PROFILING_ENABLED", "true"),
        ("DD_APM_TRACING_ENABLED", "false"),
        ("DD_REMOTE_CONFIGURATION_ENABLED", "false"),
        ("DD_INSTRUMENTATION_TELEMETRY_ENABLED", "false"),
        ("DD_LOGS_INJECTION", "false"),
        ("DD_RUNTIME_METRICS_ENABLED", "false"),
        ("DD_PROFILING_CODEHOTSPOTS_ENABLED", "false"),
        ("DD_PROFILING_ENDPOINT_COLLECTION_ENABLED", "false"),
        ("DD_SERVICE", SERVICE),
        ("DD_ENV", deployment_environment),
        ("DD_VERSION", config.git_sha.as_str()),
    ]
}

pub(super) fn append_api_env_vars(config: &DeploymentConfig, vars: &mut Vec<String>) {
    vars.extend(api_env_vars(config).map(|(key, value)| format!("{key}={value}")));
}

fn sidecar_env_vars() -> [(&'static str, &'static str); 4] {
    [
        ("DD_SITE", PROFILE_SITE),
        ("DD_SERVICE", SERVICE),
        ("DD_HEALTH_PORT", "12345"),
        ("DD_LOGS_ENABLED", "false"),
    ]
}

pub(super) fn append_sidecar_args(args: &mut Vec<String>, version: &str) {
    args.extend([
        format!("--container={SIDECAR_CONTAINER}"),
        format!("--image={IMAGE}"),
        format!("--cpu={SIDECAR_CPU}"),
        format!("--memory={SIDECAR_MEMORY}"),
        format!("--startup-probe=tcpSocket.port={HEALTH_PORT},timeoutSeconds=1,periodSeconds=1,failureThreshold=60"),
        format!("--set-secrets={SIDECAR_KEY_ENV}={PROFILER_SECRET}:{version}"),
        format!(
            "--set-env-vars={}",
            sidecar_env_vars().map(|(key, value)| format!("{key}={value}")).join(",")
        ),
    ]);
}

pub(super) fn render_plan<W: Write>(
    writer: &mut W,
    config: &DeploymentConfig,
) -> Result<(), String> {
    match config.profiler_secret_version.as_deref() {
        Some(version) => writeln!(
            writer,
            "  Datadog profiler: enabled on candidate; sidecar {IMAGE} cpu={SIDECAR_CPU} memory={SIDECAR_MEMORY} site={PROFILE_SITE} secret={PROFILER_SECRET}:{version}"
        ),
        None => writeln!(writer, "  Datadog profiler: disabled"),
    }
    .map_err(|error| error.to_string())
}

pub(super) fn validate_api_environment(
    entries: &[Value],
    config: &DeploymentConfig,
    violations: &mut Vec<String>,
) {
    if entries.iter().any(|entry| entry["name"] == SIDECAR_KEY_ENV) {
        violations.push(format!("API container cannot receive {SIDECAR_KEY_ENV}"));
    }
    let enabled = config.profiler_secret_version.is_some();
    // The existing deployment replaces its entire app environment. For disabled
    // revisions validate that none of the profiler's preload or settings linger.
    for (key, value) in api_env_vars(config) {
        let actual = env_value(entries, key);
        let expected = enabled.then_some(value);
        if actual != expected || secret_ref(entries, key).is_some() {
            violations.push(format!(
                "API profiler environment {key} did not match its deployment setting"
            ));
        }
    }
}

pub(super) fn service_containers(service: &Value) -> &[Value] {
    service
        .pointer("/spec/template/spec/containers")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or_default()
}

pub(super) fn ingress_container(containers: &[Value]) -> Option<(usize, &Value)> {
    if let [api] = containers {
        return Some((0, api));
    }
    let mut ingress = containers.iter().enumerate().filter(|(_, container)| {
        container["ports"]
            .as_array()
            .is_some_and(|ports| !ports.is_empty())
    });
    let api = ingress.next()?;
    ingress.next().is_none().then_some(api)
}

pub(super) fn ingress_container_name(service: &Value) -> Result<&str, String> {
    let (_, ingress) = ingress_container(service_containers(service))
        .ok_or_else(|| "Cloud Run service template must have one ingress container".to_string())?;
    Ok(ingress["name"].as_str().unwrap_or_default())
}

pub(super) fn validate_containers(
    containers: &[Value],
    ingress: Option<(usize, &Value)>,
    config: &DeploymentConfig,
    violations: &mut Vec<String>,
) {
    let expected_count = 1 + usize::from(config.profiler_secret_version.is_some());
    if containers.len() != expected_count {
        violations.push(format!(
            "expected {expected_count} container(s), found {}",
            containers.len()
        ));
    }
    let (Some(version), Some((api_index, api)), [first, second]) = (
        config.profiler_secret_version.as_deref(),
        ingress,
        containers,
    ) else {
        return;
    };
    if !matches!(api["ports"].as_array().map(Vec::as_slice),
        Some([port]) if port["containerPort"].as_u64() == Some(STARTUP_PROBE_PORT))
    {
        violations.push(format!(
            "API ingress must expose only port {STARTUP_PROBE_PORT}"
        ));
    }
    let sidecar = [second, first][api_index];
    expect_json_string(sidecar, "/name", SIDECAR_CONTAINER, violations);
    expect_json_string(sidecar, "/image", IMAGE, violations);
    expect_json_string(sidecar, "/resources/limits/cpu", SIDECAR_CPU, violations);
    expect_json_string(
        sidecar,
        "/resources/limits/memory",
        SIDECAR_MEMORY,
        violations,
    );
    if sidecar
        .pointer("/startupProbe/tcpSocket/port")
        .and_then(Value::as_u64)
        != Some(HEALTH_PORT)
    {
        violations.push(format!(
            "profiler startup probe must be TCP port {HEALTH_PORT}"
        ));
    }
    let entries = sidecar["env"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default();
    for (key, value) in sidecar_env_vars() {
        if env_value(entries, key) != Some(value) {
            violations.push(format!(
                "profiler sidecar environment {key} did not match its deployment setting"
            ));
        }
    }
    if secret_ref(entries, SIDECAR_KEY_ENV) != Some((PROFILER_SECRET, version))
        || env_value(entries, SIDECAR_KEY_ENV).is_some()
    {
        violations.push(format!(
            "profiler sidecar {SIDECAR_KEY_ENV} must use {PROFILER_SECRET}:{version}"
        ));
    }
}
