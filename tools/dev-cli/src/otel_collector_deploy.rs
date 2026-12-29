use crate::runner::{CommandCall, CommandRunner};
use serde_json::Value;
use std::env;
use std::io::Write;

pub const PROJECT: &str = "brad-os";
pub const REGION: &str = "us-central1";
pub const SERVICE: &str = "brad-os-otel-collector";
pub const ARTIFACT_REPOSITORY: &str = "brad-os-api";
pub const IMAGE_NAME: &str = "otel-collector";
pub const RUNTIME_SERVICE_ACCOUNT: &str = "brad-os-otel-collector@brad-os.iam.gserviceaccount.com";
pub const API_SERVICE_ACCOUNT: &str = "brad-os-api@brad-os.iam.gserviceaccount.com";
pub const UPSTREAM_IMAGE_REPOSITORY: &str =
    "ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib";
pub const DEFAULT_COLLECTOR_VERSION: &str = "0.167.0";
pub const DEFAULT_COLLECTOR_DIGEST: &str =
    "sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0";
pub const DEFAULT_DATADOG_SITE: &str = "us5.datadoghq.com";
pub const SUPPORTED_DATADOG_SITES: &[&str] = &[
    "datadoghq.com",
    "us3.datadoghq.com",
    "us5.datadoghq.com",
    "datadoghq.eu",
    "ddog-gov.com",
    "us2.ddog-gov.com",
    "ap1.datadoghq.com",
    "ap2.datadoghq.com",
    "uk1.datadoghq.com",
];
pub const DATADOG_API_KEY_SECRET: &str = "DATADOG_API_KEY";
pub const DEFAULT_DATADOG_API_KEY_SECRET_VERSION: &str = "1";

const COLLECTOR_VERSION_ENV: &str = "BRAD_OTEL_COLLECTOR_VERSION";
const COLLECTOR_DIGEST_ENV: &str = "BRAD_OTEL_COLLECTOR_DIGEST";
const DATADOG_SITE_ENV: &str = "BRAD_DATADOG_SITE";
const DATADOG_API_KEY_SECRET_VERSION_ENV: &str = "BRAD_DATADOG_API_KEY_SECRET_VERSION";
const CLOUDBUILD_CONFIG: &str = "deploy/otel-collector/cloudbuild.yaml";

const SERVICE_MAX_INSTANCES: &str = "1";
const REVISION_MAX_INSTANCES: &str = "1";
const CONCURRENCY: u64 = 40;
const TIMEOUT_SECONDS: u64 = 60;
const CPU: &str = "1";
const MEMORY: &str = "512Mi";
const PORT: u64 = 8080;
const STARTUP_PROBE_INITIAL_DELAY_SECONDS: u64 = 0;
const STARTUP_PROBE_TIMEOUT_SECONDS: u64 = 1;
const STARTUP_PROBE_PERIOD_SECONDS: u64 = 1;
const STARTUP_PROBE_FAILURE_THRESHOLD: u64 = 60;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CollectorDeploymentConfig {
    pub git_sha: String,
    pub collector_version: String,
    pub collector_digest: String,
    pub datadog_site: String,
    pub datadog_api_key_secret_version: String,
    pub plan_only: bool,
}

impl CollectorDeploymentConfig {
    pub fn from_env(git_sha: String, plan_only: bool) -> Result<Self, String> {
        validate_git_sha(&git_sha)?;

        let collector_version = nonempty_env(COLLECTOR_VERSION_ENV)
            .unwrap_or_else(|| DEFAULT_COLLECTOR_VERSION.to_string());
        validate_collector_version(&collector_version)?;

        let collector_digest = match nonempty_env(COLLECTOR_DIGEST_ENV) {
            Some(digest) => {
                validate_digest(&digest)?;
                digest
            }
            None => {
                if collector_version != DEFAULT_COLLECTOR_VERSION {
                    return Err(format!(
                        "{COLLECTOR_DIGEST_ENV} is required when {COLLECTOR_VERSION_ENV} differs from {DEFAULT_COLLECTOR_VERSION}; pin the sha256 manifest digest for {collector_version}."
                    ));
                }
                DEFAULT_COLLECTOR_DIGEST.to_string()
            }
        };

        let datadog_site =
            nonempty_env(DATADOG_SITE_ENV).unwrap_or_else(|| DEFAULT_DATADOG_SITE.to_string());
        validate_datadog_site(&datadog_site)?;

        let datadog_api_key_secret_version = nonempty_env(DATADOG_API_KEY_SECRET_VERSION_ENV)
            .unwrap_or_else(|| DEFAULT_DATADOG_API_KEY_SECRET_VERSION.to_string());
        validate_secret_version(
            DATADOG_API_KEY_SECRET_VERSION_ENV,
            &datadog_api_key_secret_version,
        )?;

        Ok(Self {
            git_sha,
            collector_version,
            collector_digest,
            datadog_site,
            datadog_api_key_secret_version,
            plan_only,
        })
    }

    pub fn upstream_image(&self) -> String {
        format!(
            "{UPSTREAM_IMAGE_REPOSITORY}:{}@{}",
            self.collector_version, self.collector_digest
        )
    }

    pub fn image_repository(&self) -> String {
        format!("{REGION}-docker.pkg.dev/{PROJECT}/{ARTIFACT_REPOSITORY}/{IMAGE_NAME}")
    }

    pub fn image_tag(&self) -> String {
        format!(
            "{}:{}-otel-{}",
            self.image_repository(),
            self.git_sha,
            self.collector_version
        )
    }

    pub fn immutable_image(&self, digest: &str) -> String {
        format!("{}@{digest}", self.image_repository())
    }
}

fn nonempty_env(name: &str) -> Option<String> {
    env::var(name).ok().filter(|value| !value.is_empty())
}

pub fn render_plan<W: Write>(
    writer: &mut W,
    config: &CollectorDeploymentConfig,
) -> Result<(), String> {
    writeln!(writer, "Cloud Run OpenTelemetry Collector deployment plan")
        .map_err(|error| error.to_string())?;
    writeln!(writer, "  project: {PROJECT}").map_err(|error| error.to_string())?;
    writeln!(writer, "  region: {REGION}").map_err(|error| error.to_string())?;
    writeln!(writer, "  service: {SERVICE}").map_err(|error| error.to_string())?;
    writeln!(writer, "  repository: {ARTIFACT_REPOSITORY}").map_err(|error| error.to_string())?;
    writeln!(writer, "  image: {}", config.image_tag()).map_err(|error| error.to_string())?;
    writeln!(writer, "  upstream: {}", config.upstream_image())
        .map_err(|error| error.to_string())?;
    writeln!(writer, "  datadog site: {}", config.datadog_site)
        .map_err(|error| error.to_string())?;
    writeln!(
        writer,
        "  datadog secret: {}:{} (value not read)",
        DATADOG_API_KEY_SECRET, config.datadog_api_key_secret_version
    )
    .map_err(|error| error.to_string())?;
    writeln!(
        writer,
        "  runtime: min=0 service-max=1 revision-max=1 concurrency={CONCURRENCY} cpu={CPU} memory={MEMORY} timeout={TIMEOUT_SECONDS}s port={PORT}"
    )
    .map_err(|error| error.to_string())?;
    writeln!(
        writer,
        "  cpu allocation: instance-based while running (--no-cpu-throttling); scale-to-zero when idle"
    )
    .map_err(|error| error.to_string())?;
    writeln!(
        writer,
        "  startup probe: TCP {PORT} every 1s, 1s timeout, 60-failure budget"
    )
    .map_err(|error| error.to_string())?;
    writeln!(
        writer,
        "  access: authenticated invocation only (--no-allow-unauthenticated)"
    )
    .map_err(|error| error.to_string())?;
    writeln!(
        writer,
        "  iam: grant roles/run.invoker to {API_SERVICE_ACCOUNT}; deployment does not modify IAM"
    )
    .map_err(|error| error.to_string())?;
    writeln!(
        writer,
        "  safety: does not read secret values, deploy the API, or change client binaries"
    )
    .map_err(|error| error.to_string())?;
    Ok(())
}

pub fn execute<R: CommandRunner, W: Write>(
    runner: &R,
    writer: &mut W,
    config: &CollectorDeploymentConfig,
) -> Result<(), String> {
    if config.plan_only {
        return render_plan(writer, config);
    }

    writeln!(writer, "Building {}", config.image_tag()).map_err(|error| error.to_string())?;
    run_checked(
        runner,
        CommandCall {
            program: "gcloud".to_string(),
            args: vec![
                "builds".to_string(),
                "submit".to_string(),
                ".".to_string(),
                "--project".to_string(),
                PROJECT.to_string(),
                "--region".to_string(),
                REGION.to_string(),
                format!("--config={CLOUDBUILD_CONFIG}"),
                format!(
                    "--substitutions=_OTEL_COLLECTOR_IMAGE={},_COLLECTOR_IMAGE={}",
                    config.upstream_image(),
                    config.image_tag()
                ),
                "--quiet".to_string(),
            ],
            current_dir: None,
        },
        "Collector Cloud Build failed",
    )?;

    let digest_result = run_checked(
        runner,
        CommandCall {
            program: "gcloud".to_string(),
            args: vec![
                "artifacts".to_string(),
                "docker".to_string(),
                "images".to_string(),
                "describe".to_string(),
                config.image_tag(),
                "--project".to_string(),
                PROJECT.to_string(),
                "--format=value(image_summary.digest)".to_string(),
            ],
            current_dir: None,
        },
        "Unable to resolve the built Collector image digest",
    )?;
    let digest = extract_digest(&digest_result.stdout)?;
    let image = config.immutable_image(digest);

    run_deploy(runner, config, &image)?;

    let description = run_checked(
        runner,
        describe_command(),
        "Unable to read back the deployed Collector service",
    )?;
    validate_service_description(&description.stdout, config, &image)?;
    let service_url = service_url_from_description(&description.stdout)?;

    writeln!(writer, "Collector ready: {service_url}").map_err(|error| error.to_string())?;
    writeln!(writer, "Immutable image: {image}").map_err(|error| error.to_string())?;
    writeln!(writer, "Datadog site: {}", config.datadog_site).map_err(|error| error.to_string())?;
    writeln!(
        writer,
        "Secret binding: {}:{} (value not read)",
        DATADOG_API_KEY_SECRET, config.datadog_api_key_secret_version
    )
    .map_err(|error| error.to_string())?;
    writeln!(
        writer,
        "Required IAM grant: roles/run.invoker on {SERVICE} for {API_SERVICE_ACCOUNT}; deployment did not change IAM."
    )
    .map_err(|error| error.to_string())?;
    writeln!(
        writer,
        "API candidate telemetry: BRAD_TELEMETRY_COLLECTOR_URL={service_url} BRAD_TELEMETRY_COLLECTOR_AUDIENCE={service_url}"
    )
    .map_err(|error| error.to_string())?;
    Ok(())
}

fn run_deploy<R: CommandRunner>(
    runner: &R,
    config: &CollectorDeploymentConfig,
    image: &str,
) -> Result<(), String> {
    let args = vec![
        "run".to_string(),
        "deploy".to_string(),
        SERVICE.to_string(),
        "--project".to_string(),
        PROJECT.to_string(),
        "--region".to_string(),
        REGION.to_string(),
        "--platform=managed".to_string(),
        format!("--image={image}"),
        format!("--service-account={RUNTIME_SERVICE_ACCOUNT}"),
        "--execution-environment=gen2".to_string(),
        format!("--cpu={CPU}"),
        format!("--memory={MEMORY}"),
        format!("--concurrency={CONCURRENCY}"),
        format!("--timeout={TIMEOUT_SECONDS}"),
        format!("--port={PORT}"),
        "--min=0".to_string(),
        format!("--max={SERVICE_MAX_INSTANCES}"),
        format!("--max-instances={REVISION_MAX_INSTANCES}"),
        "--no-cpu-throttling".to_string(),
        "--ingress=all".to_string(),
        "--no-allow-unauthenticated".to_string(),
        format!(
            "--startup-probe=tcpSocket.port={PORT},initialDelaySeconds={STARTUP_PROBE_INITIAL_DELAY_SECONDS},timeoutSeconds={STARTUP_PROBE_TIMEOUT_SECONDS},periodSeconds={STARTUP_PROBE_PERIOD_SECONDS},failureThreshold={STARTUP_PROBE_FAILURE_THRESHOLD}"
        ),
        format!(
            "--set-secrets={DATADOG_API_KEY_SECRET}={DATADOG_API_KEY_SECRET}:{}",
            config.datadog_api_key_secret_version
        ),
        format!("--set-env-vars=DD_SITE={}", config.datadog_site),
        "--quiet".to_string(),
    ];
    run_checked(
        runner,
        CommandCall {
            program: "gcloud".to_string(),
            args,
            current_dir: None,
        },
        "Cloud Run Collector deployment failed",
    )?;
    Ok(())
}

fn describe_command() -> CommandCall {
    CommandCall {
        program: "gcloud".to_string(),
        args: vec![
            "run".to_string(),
            "services".to_string(),
            "describe".to_string(),
            SERVICE.to_string(),
            "--project".to_string(),
            PROJECT.to_string(),
            "--region".to_string(),
            REGION.to_string(),
            "--platform=managed".to_string(),
            "--format=json".to_string(),
        ],
        current_dir: None,
    }
}

pub fn validate_service_description(
    raw: &str,
    config: &CollectorDeploymentConfig,
    image: &str,
) -> Result<(), String> {
    let payload = parse_json_value(raw)?;
    let mut violations = Vec::new();

    expect_json_string(&payload, "/metadata/name", SERVICE, &mut violations);
    expect_json_string(
        &payload,
        "/metadata/annotations/run.googleapis.com~1ingress",
        "all",
        &mut violations,
    );
    expect_json_string(
        &payload,
        "/spec/template/spec/serviceAccountName",
        RUNTIME_SERVICE_ACCOUNT,
        &mut violations,
    );
    expect_json_number(
        &payload,
        "/spec/template/spec/containerConcurrency",
        CONCURRENCY,
        &mut violations,
    );
    expect_json_number(
        &payload,
        "/spec/template/spec/timeoutSeconds",
        TIMEOUT_SECONDS,
        &mut violations,
    );
    expect_json_string(
        &payload,
        "/metadata/annotations/run.googleapis.com~1maxScale",
        SERVICE_MAX_INSTANCES,
        &mut violations,
    );
    expect_json_string(
        &payload,
        "/spec/template/metadata/annotations/autoscaling.knative.dev~1maxScale",
        REVISION_MAX_INSTANCES,
        &mut violations,
    );
    if let Some(minimum) = json_string(
        &payload,
        "/metadata/annotations/run.googleapis.com~1minScale",
    ) {
        if minimum != "0" {
            violations.push(format!(
                "service minimum instances expected 0, found {minimum}"
            ));
        }
    }
    expect_json_string(
        &payload,
        "/spec/template/metadata/annotations/run.googleapis.com~1cpu-throttling",
        "false",
        &mut violations,
    );
    expect_json_string(
        &payload,
        "/spec/template/spec/containers/0/image",
        image,
        &mut violations,
    );
    expect_json_string(
        &payload,
        "/spec/template/spec/containers/0/resources/limits/cpu",
        CPU,
        &mut violations,
    );
    expect_json_string(
        &payload,
        "/spec/template/spec/containers/0/resources/limits/memory",
        MEMORY,
        &mut violations,
    );
    expect_json_number(
        &payload,
        "/spec/template/spec/containers/0/startupProbe/tcpSocket/port",
        PORT,
        &mut violations,
    );
    expect_json_number_with_default(
        &payload,
        "/spec/template/spec/containers/0/startupProbe/initialDelaySeconds",
        STARTUP_PROBE_INITIAL_DELAY_SECONDS,
        0,
        &mut violations,
    );
    expect_json_number_with_default(
        &payload,
        "/spec/template/spec/containers/0/startupProbe/timeoutSeconds",
        STARTUP_PROBE_TIMEOUT_SECONDS,
        1,
        &mut violations,
    );
    expect_json_number(
        &payload,
        "/spec/template/spec/containers/0/startupProbe/periodSeconds",
        STARTUP_PROBE_PERIOD_SECONDS,
        &mut violations,
    );
    expect_json_number(
        &payload,
        "/spec/template/spec/containers/0/startupProbe/failureThreshold",
        STARTUP_PROBE_FAILURE_THRESHOLD,
        &mut violations,
    );

    let env = payload
        .pointer("/spec/template/spec/containers/0/env")
        .and_then(Value::as_array);
    validate_environment(env, config, &mut violations);

    if let Err(error) = service_url_from_description(raw) {
        violations.push(error);
    }

    if violations.is_empty() {
        Ok(())
    } else {
        Err(format!(
            "Collector Cloud Run configuration read-back failed:\n- {}",
            violations.join("\n- ")
        ))
    }
}

fn validate_environment(
    env: Option<&Vec<Value>>,
    config: &CollectorDeploymentConfig,
    violations: &mut Vec<String>,
) {
    let Some(entries) = env else {
        violations.push("container environment is missing".to_string());
        return;
    };

    let actual_site = env_value(entries, "DD_SITE");
    if actual_site != Some(config.datadog_site.as_str()) {
        violations.push(format!(
            "environment DD_SITE expected '{}', found {:?}",
            config.datadog_site, actual_site
        ));
    }

    let actual_secret = secret_ref(entries, DATADOG_API_KEY_SECRET);
    let expected_secret = Some((
        DATADOG_API_KEY_SECRET,
        config.datadog_api_key_secret_version.as_str(),
    ));
    if actual_secret != expected_secret {
        violations.push(format!(
            "secret {DATADOG_API_KEY_SECRET} expected {DATADOG_API_KEY_SECRET}:{}, found {:?}",
            config.datadog_api_key_secret_version, actual_secret
        ));
    }
    if env_value(entries, DATADOG_API_KEY_SECRET).is_some() {
        violations.push(format!(
            "{DATADOG_API_KEY_SECRET} must come from Secret Manager, not a plain environment value"
        ));
    }
}

pub fn service_url_from_description(raw: &str) -> Result<String, String> {
    let payload = parse_json_value(raw)?;
    let url = json_string(&payload, "/status/url")
        .ok_or_else(|| "Collector Cloud Run service description has no status.url.".to_string())?;
    validate_service_url(url)?;
    Ok(url.to_string())
}

fn env_value<'a>(entries: &'a [Value], name: &str) -> Option<&'a str> {
    entries.iter().find_map(|entry| {
        (entry.get("name")?.as_str()? == name)
            .then(|| entry.get("value")?.as_str())
            .flatten()
    })
}

fn secret_ref<'a>(entries: &'a [Value], name: &str) -> Option<(&'a str, &'a str)> {
    entries.iter().find_map(|entry| {
        if entry.get("name")?.as_str()? != name {
            return None;
        }
        let reference = entry.pointer("/valueFrom/secretKeyRef")?;
        Some((
            reference.get("name")?.as_str()?,
            reference.get("key")?.as_str()?,
        ))
    })
}

fn expect_json_string(
    payload: &Value,
    pointer: &str,
    expected: &str,
    violations: &mut Vec<String>,
) {
    let actual = json_string(payload, pointer);
    if actual != Some(expected) {
        violations.push(format!(
            "{pointer} expected '{expected}', found {:?}",
            actual
        ));
    }
}

fn expect_json_number(payload: &Value, pointer: &str, expected: u64, violations: &mut Vec<String>) {
    let actual = payload.pointer(pointer).and_then(Value::as_u64);
    if actual != Some(expected) {
        violations.push(format!("{pointer} expected {expected}, found {:?}", actual));
    }
}

fn expect_json_number_with_default(
    payload: &Value,
    pointer: &str,
    expected: u64,
    default: u64,
    violations: &mut Vec<String>,
) {
    let actual = match payload.pointer(pointer) {
        Some(value) => value.as_u64(),
        None => Some(default),
    };
    if actual != Some(expected) {
        violations.push(format!("{pointer} expected {expected}, found {:?}", actual));
    }
}

fn json_string<'a>(payload: &'a Value, pointer: &str) -> Option<&'a str> {
    payload.pointer(pointer).and_then(Value::as_str)
}

fn parse_json_value(raw: &str) -> Result<Value, String> {
    serde_json::Deserializer::from_str(raw)
        .into_iter::<Value>()
        .next()
        .ok_or_else(|| "Collector Cloud Run service description was empty.".to_string())?
        .map_err(|error| format!("Invalid Collector Cloud Run service description: {error}"))
}

fn extract_digest(raw: &str) -> Result<&str, String> {
    raw.lines()
        .map(str::trim)
        .find(|candidate| validate_digest(candidate).is_ok())
        .ok_or_else(|| {
            format!("Artifact Registry returned no valid Collector image digest: '{raw}'.")
        })
}

fn run_checked<R: CommandRunner>(
    runner: &R,
    command: CommandCall,
    message: &str,
) -> Result<crate::runner::CommandResult, String> {
    let result = runner.run(command);
    if result.success() {
        Ok(result)
    } else {
        Err(format!("{message}: {}", result.stdout.trim()))
    }
}

fn validate_secret_version(name: &str, value: &str) -> Result<(), String> {
    if value.is_empty()
        || !value.bytes().all(|byte| byte.is_ascii_digit())
        || value
            .parse::<u64>()
            .ok()
            .filter(|number| *number > 0)
            .is_none()
    {
        return Err(format!(
            "{name} must be a positive numeric Secret Manager version, not '{value}'."
        ));
    }
    Ok(())
}

fn validate_git_sha(value: &str) -> Result<(), String> {
    if value.len() != 40 || !value.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err("Git SHA must be the full 40-character commit hash.".to_string());
    }
    Ok(())
}

fn validate_digest(value: &str) -> Result<(), String> {
    let hex = value.strip_prefix("sha256:").unwrap_or("");
    if hex.len() != 64 || !hex.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(format!(
            "Collector image digest must be a sha256 digest: '{value}'."
        ));
    }
    Ok(())
}

fn validate_collector_version(value: &str) -> Result<(), String> {
    let parts = value.split('.').collect::<Vec<_>>();
    if parts.len() != 3
        || parts
            .iter()
            .any(|part| part.is_empty() || !part.bytes().all(|byte| byte.is_ascii_digit()))
    {
        return Err(format!(
            "{COLLECTOR_VERSION_ENV} must be a pinned Collector version such as {DEFAULT_COLLECTOR_VERSION}."
        ));
    }
    Ok(())
}

fn validate_datadog_site(value: &str) -> Result<(), String> {
    if !SUPPORTED_DATADOG_SITES.contains(&value) {
        return Err(format!(
            "{DATADOG_SITE_ENV} must be a supported Datadog site: {}.",
            SUPPORTED_DATADOG_SITES.join(", ")
        ));
    }
    Ok(())
}

fn validate_service_url(value: &str) -> Result<(), String> {
    if !value.starts_with("https://")
        || value.ends_with('/')
        || value.contains(char::is_whitespace)
        || value.len() <= "https://".len()
    {
        return Err(format!(
            "Collector Cloud Run service URL must be HTTPS without a trailing slash: '{value}'."
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_pinned_image_version_and_digest() {
        assert!(validate_collector_version(DEFAULT_COLLECTOR_VERSION).is_ok());
        for version in [
            "",
            "latest",
            "v0.167.0",
            "0.167",
            "0.167.0-rc1",
            "0.167.0,OTHER=1",
        ] {
            assert!(validate_collector_version(version).is_err(), "{version}");
        }
        assert!(validate_digest(DEFAULT_COLLECTOR_DIGEST).is_ok());
        for digest in [
            "",
            "latest",
            "sha256:short",
            &format!("md5:{}", "a".repeat(64)),
        ] {
            assert!(validate_digest(digest).is_err(), "{digest}");
        }
    }

    #[test]
    fn validates_supported_datadog_sites() {
        for site in SUPPORTED_DATADOG_SITES {
            assert!(validate_datadog_site(site).is_ok());
        }
        for site in [
            "",
            "https://us5.datadoghq.com",
            "evil.example",
            "US5.datadoghq.com",
        ] {
            assert!(validate_datadog_site(site).is_err(), "{site}");
        }
    }

    #[test]
    fn validates_secret_version_and_service_url() {
        assert!(validate_secret_version("TEST", "1").is_ok());
        assert!(validate_secret_version("TEST", "18446744073709551615").is_ok());
        for value in ["", "0", "latest", "-1", " 1", "18446744073709551616"] {
            assert!(validate_secret_version("TEST", value).is_err(), "{value}");
        }
        assert!(validate_service_url("https://collector.example.run.app").is_ok());
        for url in [
            "http://collector.example.run.app",
            "https://collector.example.run.app/",
            "https://",
            "https://a b",
        ] {
            assert!(validate_service_url(url).is_err(), "{url}");
        }
    }
}
