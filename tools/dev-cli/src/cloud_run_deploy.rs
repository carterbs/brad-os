use crate::runner::{CommandCall, CommandRunner};
use serde_json::Value;
use std::env;
use std::io::Write;
use url::Url;

mod profiler;

pub const PROJECT: &str = "brad-os";
pub const REGION: &str = "us-central1";
pub const SERVICE: &str = "brad-os-api";
pub const ARTIFACT_REPOSITORY: &str = "brad-os-api";
pub const RUNTIME_SERVICE_ACCOUNT: &str = "brad-os-api@brad-os.iam.gserviceaccount.com";
pub const TASK_SERVICE_ACCOUNT: &str = "brad-os-strava-tasks@brad-os.iam.gserviceaccount.com";
pub const TASK_QUEUE: &str = "brad-os-strava";

const SERVICE_MAX_INSTANCES: &str = "1";
const REVISION_MAX_INSTANCES: &str = "1";
const STARTUP_PROBE_PATH: &str = "/healthz";
const STARTUP_PROBE_PORT: u64 = 8080;
const STARTUP_PROBE_INITIAL_DELAY_SECONDS: u64 = 0;
const STARTUP_PROBE_TIMEOUT_SECONDS: u64 = 1;
const STARTUP_PROBE_PERIOD_SECONDS: u64 = 1;
const STARTUP_PROBE_FAILURE_THRESHOLD: u64 = 60;

const OPENAI_VERSION_ENV: &str = "BRAD_OPENAI_SECRET_VERSION";
const TYPESAFE_VERSION_ENV: &str = "BRAD_TYPESAFE_SECRET_VERSION";
const INTERVALS_VERSION_ENV: &str = "BRAD_INTERVALS_SECRET_VERSION";
const DEFAULT_JEV_MODEL: &str = "jev-1.13.0";
const CRITIQUE_PROVIDER_ENV: &str = "MEALPLAN_CRITIQUE_PROVIDER";
const STRAVA_CLIENT_ID_VERSION_ENV: &str = "BRAD_STRAVA_CLIENT_ID_SECRET_VERSION";
const STRAVA_CLIENT_SECRET_VERSION_ENV: &str = "BRAD_STRAVA_CLIENT_SECRET_VERSION";
const STRAVA_VERIFY_VERSION_ENV: &str = "BRAD_STRAVA_VERIFY_TOKEN_SECRET_VERSION";
const SERVICE_URL_ENV: &str = "BRAD_CLOUD_RUN_SERVICE_URL";
const TELEMETRY_ENABLED_ENV: &str = "BRAD_TELEMETRY_ENABLED";
const TELEMETRY_COLLECTOR_AUTH_ENV: &str = "BRAD_TELEMETRY_COLLECTOR_AUTH";
const TELEMETRY_COLLECTOR_URL_ENV: &str = "BRAD_TELEMETRY_COLLECTOR_URL";
const TELEMETRY_COLLECTOR_AUDIENCE_ENV: &str = "BRAD_TELEMETRY_COLLECTOR_AUDIENCE";
const TELEMETRY_DEPLOYMENT_ENVIRONMENT_ENV: &str = "BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT";
const TELEMETRY_SERVICE_VERSION_ENV: &str = "BRAD_TELEMETRY_SERVICE_VERSION";
const TELEMETRY_API_ENVIRONMENT_ENV: &str = "BRAD_TELEMETRY_API_ENVIRONMENT";
const TELEMETRY_IOS_APP_ID_ENV: &str = "BRAD_TELEMETRY_IOS_APP_ID";
const HOSTED_TELEMETRY_AUTH: &str = "google_id_token";
const DEFAULT_TELEMETRY_DEPLOYMENT_ENVIRONMENT: &str = "production";
const DATADOG_API_KEY_ENV: &str = "DATADOG_API_KEY";
const TELEMETRY_ENV_NAMES: [&str; 8] = [
    TELEMETRY_ENABLED_ENV,
    TELEMETRY_COLLECTOR_AUTH_ENV,
    TELEMETRY_COLLECTOR_URL_ENV,
    TELEMETRY_COLLECTOR_AUDIENCE_ENV,
    TELEMETRY_DEPLOYMENT_ENVIRONMENT_ENV,
    TELEMETRY_SERVICE_VERSION_ENV,
    TELEMETRY_API_ENVIRONMENT_ENV,
    TELEMETRY_IOS_APP_ID_ENV,
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SecretVersions {
    pub openai: String,
    pub typesafe: Option<String>,
    pub intervals: Option<String>,
    pub strava_client_id: String,
    pub strava_client_secret: String,
    pub strava_verify_token: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EnabledTelemetryDeployment {
    pub collector_url: String,
    pub collector_audience: String,
    pub deployment_environment: String,
    pub service_version: Option<String>,
    pub api_environment: Option<String>,
    pub ios_app_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TelemetryDeployment {
    Disabled,
    Enabled(EnabledTelemetryDeployment),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeploymentConfig {
    pub git_sha: String,
    pub secret_versions: SecretVersions,
    pub jev_model: String,
    pub service_url: Option<String>,
    pub telemetry: TelemetryDeployment,
    pub profiler_secret_version: Option<String>,
    pub plan_only: bool,
}

impl DeploymentConfig {
    pub fn from_env(git_sha: String, plan_only: bool) -> Result<Self, String> {
        validate_git_sha(&git_sha)?;
        if env::var_os(CRITIQUE_PROVIDER_ENV).is_some() {
            return Err(format!(
                "Unset {CRITIQUE_PROVIDER_ENV}; meal-plan critiques use JEV only. Roll back using a retained immutable revision."
            ));
        }
        let service_url = env::var(SERVICE_URL_ENV)
            .ok()
            .filter(|value| !value.trim().is_empty());
        if let Some(url) = &service_url {
            validate_service_url(url)?;
        }
        let telemetry = TelemetryDeployment::from_env()?;

        Ok(Self {
            git_sha,
            secret_versions: SecretVersions {
                openai: required_secret_version(OPENAI_VERSION_ENV)?,
                typesafe: parse_optional_secret_version(
                    TYPESAFE_VERSION_ENV,
                    env::var(TYPESAFE_VERSION_ENV).ok(),
                )?,
                intervals: parse_optional_secret_version(
                    INTERVALS_VERSION_ENV,
                    env::var(INTERVALS_VERSION_ENV).ok(),
                )?,
                strava_client_id: required_secret_version(STRAVA_CLIENT_ID_VERSION_ENV)?,
                strava_client_secret: required_secret_version(STRAVA_CLIENT_SECRET_VERSION_ENV)?,
                strava_verify_token: required_secret_version(STRAVA_VERIFY_VERSION_ENV)?,
            },
            service_url,
            jev_model: parse_jev_model(env::var("JEV_MODEL").ok())?,
            telemetry,
            profiler_secret_version: profiler::secret_version_from_env()?,
            plan_only,
        })
    }

    pub fn image_tag(&self) -> String {
        format!(
            "{REGION}-docker.pkg.dev/{PROJECT}/{ARTIFACT_REPOSITORY}/{SERVICE}:{}",
            self.git_sha
        )
    }

    pub fn candidate_tag(&self) -> String {
        format!("candidate-{}", &self.git_sha[..12])
    }

    fn bootstrap_tag(&self) -> String {
        format!("bootstrap-{}", &self.git_sha[..12])
    }
}

impl TelemetryDeployment {
    pub fn from_env() -> Result<Self, String> {
        let enabled = match env::var(TELEMETRY_ENABLED_ENV) {
            Err(env::VarError::NotPresent) => false,
            Ok(value) if value.is_empty() || value == "false" => false,
            Ok(value) if value == "true" => true,
            Ok(_) | Err(env::VarError::NotUnicode(_)) => {
                return Err(format!("{TELEMETRY_ENABLED_ENV} must be true or false"));
            }
        };
        if !enabled {
            return Ok(Self::Disabled);
        }

        let auth = match env::var(TELEMETRY_COLLECTOR_AUTH_ENV) {
            Ok(value) => value,
            Err(env::VarError::NotPresent) => HOSTED_TELEMETRY_AUTH.to_string(),
            Err(_) => {
                return Err(format!(
                    "{TELEMETRY_COLLECTOR_AUTH_ENV} must be {HOSTED_TELEMETRY_AUTH} for hosted API deployment"
                ))
            }
        };
        if auth != HOSTED_TELEMETRY_AUTH {
            return Err(format!(
                "{TELEMETRY_COLLECTOR_AUTH_ENV} must be {HOSTED_TELEMETRY_AUTH} for hosted API deployment"
            ));
        }

        let collector_url_raw = match env::var(TELEMETRY_COLLECTOR_URL_ENV) {
            Ok(value) if !value.is_empty() => value,
            Ok(_) | Err(env::VarError::NotPresent) => {
                return Err(format!(
                    "{TELEMETRY_COLLECTOR_URL_ENV} is required when telemetry is enabled"
                ))
            }
            Err(_) => {
                return Err(format!(
                    "{TELEMETRY_COLLECTOR_URL_ENV} is required when telemetry is enabled"
                ))
            }
        };
        let collector_url = parse_https_origin(&collector_url_raw, TELEMETRY_COLLECTOR_URL_ENV)?;

        let collector_audience = match env::var(TELEMETRY_COLLECTOR_AUDIENCE_ENV) {
            Ok(value) if !value.is_empty() => {
                parse_https_origin(&value, TELEMETRY_COLLECTOR_AUDIENCE_ENV)?
            }
            Ok(_) | Err(env::VarError::NotPresent) => collector_url.clone(),
            Err(_) => {
                return Err(format!(
                    "{TELEMETRY_COLLECTOR_AUDIENCE_ENV} must be a valid HTTPS origin"
                ))
            }
        };

        let deployment_environment = match env::var(TELEMETRY_DEPLOYMENT_ENVIRONMENT_ENV) {
            Ok(value) if !value.is_empty() => {
                if !["production", "development", "qa"].contains(&value.as_str()) {
                    return Err(format!(
                        "{TELEMETRY_DEPLOYMENT_ENVIRONMENT_ENV} must be production, development, or qa"
                    ));
                }
                value
            }
            Ok(_) | Err(env::VarError::NotPresent) => {
                DEFAULT_TELEMETRY_DEPLOYMENT_ENVIRONMENT.to_string()
            }
            Err(_) => {
                return Err(format!(
                    "{TELEMETRY_DEPLOYMENT_ENVIRONMENT_ENV} must be production, development, or qa"
                ))
            }
        };

        let service_version =
            optional_validated_env(TELEMETRY_SERVICE_VERSION_ENV, validate_service_version)?;
        let api_environment =
            optional_validated_env(TELEMETRY_API_ENVIRONMENT_ENV, validate_api_environment)?;
        let ios_app_id = optional_validated_env(TELEMETRY_IOS_APP_ID_ENV, validate_ios_app_id)?;

        Ok(Self::Enabled(EnabledTelemetryDeployment {
            collector_url,
            collector_audience,
            deployment_environment,
            service_version,
            api_environment,
            ios_app_id,
        }))
    }

    fn append_env_vars(&self, env_vars: &mut Vec<String>) {
        let Self::Enabled(config) = self else {
            return;
        };
        env_vars.push(format!("{TELEMETRY_ENABLED_ENV}=true"));
        env_vars.push(format!(
            "{TELEMETRY_COLLECTOR_AUTH_ENV}={HOSTED_TELEMETRY_AUTH}"
        ));
        env_vars.push(format!(
            "{TELEMETRY_COLLECTOR_URL_ENV}={}",
            config.collector_url
        ));
        env_vars.push(format!(
            "{TELEMETRY_COLLECTOR_AUDIENCE_ENV}={}",
            config.collector_audience
        ));
        env_vars.push(format!(
            "{TELEMETRY_DEPLOYMENT_ENVIRONMENT_ENV}={}",
            config.deployment_environment
        ));
        if let Some(value) = &config.service_version {
            env_vars.push(format!("{TELEMETRY_SERVICE_VERSION_ENV}={value}"));
        }
        if let Some(value) = &config.api_environment {
            env_vars.push(format!("{TELEMETRY_API_ENVIRONMENT_ENV}={value}"));
        }
        if let Some(value) = &config.ios_app_id {
            env_vars.push(format!("{TELEMETRY_IOS_APP_ID_ENV}={value}"));
        }
    }

    fn render_plan<W: Write>(&self, writer: &mut W) -> Result<(), String> {
        match self {
            Self::Disabled => {
                writeln!(writer, "  telemetry: disabled").map_err(|error| error.to_string())
            }
            Self::Enabled(config) => {
                writeln!(
                    writer,
                    "  telemetry: enabled collector={} audience={} deployment-environment={} auth={HOSTED_TELEMETRY_AUTH}",
                    config.collector_url, config.collector_audience, config.deployment_environment
                )
                .map_err(|error| error.to_string())?;
                if let Some(value) = &config.service_version {
                    writeln!(writer, "  telemetry service version: {value}")
                        .map_err(|error| error.to_string())?;
                }
                if let Some(value) = &config.api_environment {
                    writeln!(writer, "  telemetry API environment: {value}")
                        .map_err(|error| error.to_string())?;
                }
                if let Some(value) = &config.ios_app_id {
                    writeln!(writer, "  telemetry iOS app id: {value}")
                        .map_err(|error| error.to_string())?;
                }
                Ok(())
            }
        }
    }

    fn validate_environment(&self, entries: &[Value], violations: &mut Vec<String>) {
        match self {
            Self::Disabled => {
                for name in TELEMETRY_ENV_NAMES {
                    if env_value(entries, name).is_some() {
                        violations.push(format!(
                            "telemetry environment {name} must not be set when telemetry is disabled"
                        ));
                    }
                }
            }
            Self::Enabled(config) => {
                for (name, expected) in [
                    (TELEMETRY_ENABLED_ENV, "true"),
                    (TELEMETRY_COLLECTOR_AUTH_ENV, HOSTED_TELEMETRY_AUTH),
                    (TELEMETRY_COLLECTOR_URL_ENV, config.collector_url.as_str()),
                    (
                        TELEMETRY_COLLECTOR_AUDIENCE_ENV,
                        config.collector_audience.as_str(),
                    ),
                    (
                        TELEMETRY_DEPLOYMENT_ENVIRONMENT_ENV,
                        config.deployment_environment.as_str(),
                    ),
                ] {
                    let actual = env_value(entries, name);
                    if actual != Some(expected) {
                        violations.push(format!(
                            "environment {name} expected '{expected}', found {:?}",
                            actual
                        ));
                    }
                }
                for (name, expected) in [
                    (
                        TELEMETRY_SERVICE_VERSION_ENV,
                        config.service_version.as_deref(),
                    ),
                    (
                        TELEMETRY_API_ENVIRONMENT_ENV,
                        config.api_environment.as_deref(),
                    ),
                    (TELEMETRY_IOS_APP_ID_ENV, config.ios_app_id.as_deref()),
                ] {
                    let actual = env_value(entries, name);
                    if actual != expected {
                        violations.push(match expected {
                            Some(value) => format!(
                                "environment {name} expected '{value}', found {:?}",
                                actual
                            ),
                            None => format!(
                                "environment {name} must not be set when not configured, found {:?}",
                                actual
                            ),
                        });
                    }
                }
            }
        }
    }
}

fn optional_validated_env(
    name: &str,
    validate: fn(&str) -> Result<(), String>,
) -> Result<Option<String>, String> {
    match env::var(name) {
        Ok(value) if value.is_empty() => Ok(None),
        Ok(value) => {
            validate(&value)?;
            Ok(Some(value))
        }
        Err(env::VarError::NotPresent) => Ok(None),
        Err(_) => Err(format!("{name} is invalid")),
    }
}

fn parse_https_origin(value: &str, name: &str) -> Result<String, String> {
    let parsed = Url::parse(value).map_err(|_| format!("{name} must be a valid URL"))?;
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(format!("{name} must not contain credentials"));
    }
    if parsed.query().is_some() || parsed.fragment().is_some() {
        return Err(format!("{name} must not contain a query or fragment"));
    }
    if parsed.path() != "/" && !parsed.path().is_empty() {
        return Err(format!("{name} must not contain a path"));
    }
    if parsed.scheme() != "https" {
        return Err(format!("{name} must use HTTPS"));
    }
    if parsed.host_str().map(str::is_empty).unwrap_or(true) {
        return Err(format!("{name} must be a valid URL"));
    }
    Ok(parsed.origin().ascii_serialization())
}

fn validate_service_version(value: &str) -> Result<(), String> {
    if value.len() > 64
        || value.is_empty()
        || !value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"._@:+-".contains(&byte))
    {
        return Err(format!("{TELEMETRY_SERVICE_VERSION_ENV} is invalid"));
    }
    Ok(())
}

fn validate_api_environment(value: &str) -> Result<(), String> {
    if value != "dev" && value != "prod" {
        return Err(format!(
            "{TELEMETRY_API_ENVIRONMENT_ENV} must be dev or prod"
        ));
    }
    Ok(())
}

fn validate_ios_app_id(value: &str) -> Result<(), String> {
    if value.is_empty()
        || value.len() > 128
        || !value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b":._-".contains(&byte))
    {
        return Err(format!("{TELEMETRY_IOS_APP_ID_ENV} is invalid"));
    }
    Ok(())
}

pub fn parse_plan_only(args: &[String]) -> Result<bool, String> {
    let mut plan_only = false;
    for arg in args {
        match arg.as_str() {
            "--plan" => plan_only = true,
            "--execute" => plan_only = false,
            value => {
                return Err(format!(
                    "Unknown argument '{value}'. Use --plan or --execute."
                ))
            }
        }
    }
    Ok(plan_only)
}

pub fn discover_git_sha<R: CommandRunner>(runner: &R) -> Result<String, String> {
    let status = runner.run(CommandCall {
        program: "git".to_string(),
        args: vec!["status".to_string(), "--porcelain".to_string()],
        current_dir: None,
    });
    if !status.success() {
        return Err("Unable to inspect the Git worktree.".to_string());
    }
    if !status.stdout.trim().is_empty() {
        return Err(
            "Cloud Run deploys require a clean, committed worktree. Commit the candidate first."
                .to_string(),
        );
    }

    let head = runner.run(CommandCall {
        program: "git".to_string(),
        args: vec!["rev-parse".to_string(), "HEAD".to_string()],
        current_dir: None,
    });
    if !head.success() {
        return Err("Unable to resolve the current Git commit.".to_string());
    }
    let sha = head.stdout.trim().to_string();
    validate_git_sha(&sha)?;
    Ok(sha)
}

pub fn render_plan<W: Write>(writer: &mut W, config: &DeploymentConfig) -> Result<(), String> {
    writeln!(writer, "Cloud Run candidate deployment plan").map_err(|error| error.to_string())?;
    writeln!(writer, "  project: {PROJECT}").map_err(|error| error.to_string())?;
    writeln!(writer, "  region: {REGION}").map_err(|error| error.to_string())?;
    writeln!(writer, "  service: {SERVICE}").map_err(|error| error.to_string())?;
    writeln!(writer, "  repository: {ARTIFACT_REPOSITORY}").map_err(|error| error.to_string())?;
    writeln!(writer, "  image: {}", config.image_tag()).map_err(|error| error.to_string())?;
    writeln!(writer, "  meal-plan engine: JEV").map_err(|error| error.to_string())?;
    writeln!(writer, "  Jev model pin: {}", config.jev_model).map_err(|error| error.to_string())?;
    if let Some(version) = &config.secret_versions.typesafe {
        writeln!(writer, "  meal-plan secret: TYPESAFE_API_KEY:{version}")
            .map_err(|error| error.to_string())?;
    } else {
        warn_missing_typesafe_secret(writer)?;
    }
    if let Some(version) = &config.secret_versions.intervals {
        writeln!(
            writer,
            "  planned cycling secret: INTERVALS_API_KEY:{version}"
        )
        .map_err(|error| error.to_string())?;
    } else {
        warn_missing_intervals_secret(writer)?;
    }
    writeln!(
        writer,
        "  runtime: min=0 service-max=1 revision-max=1 concurrency=20 cpu=1 memory=512Mi timeout=180s"
    )
    .map_err(|error| error.to_string())?;
    writeln!(
        writer,
        "  startup probe: /healthz every 1s, 1s timeout, 60-failure budget"
    )
    .map_err(|error| error.to_string())?;
    config.telemetry.render_plan(writer)?;
    profiler::render_plan(writer, config)?;
    writeln!(
        writer,
        "  traffic: none (candidate tag {})",
        config.candidate_tag()
    )
    .map_err(|error| error.to_string())?;
    if config.service_url.is_none() {
        writeln!(
            writer,
            "  bootstrap: create the service outside Hosting, read status.url, then create the no-traffic candidate"
        )
        .map_err(|error| error.to_string())?;
    }
    writeln!(
        writer,
        "  safety: does not modify Firebase Hosting or deploy Cloud Functions"
    )
    .map_err(|error| error.to_string())?;
    Ok(())
}

pub fn execute<R: CommandRunner, W: Write>(
    runner: &R,
    writer: &mut W,
    config: &DeploymentConfig,
) -> Result<(), String> {
    if config.plan_only {
        return render_plan(writer, config);
    }
    if config.secret_versions.typesafe.is_none() {
        warn_missing_typesafe_secret(writer)?;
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
                "--tag".to_string(),
                config.image_tag(),
                "--quiet".to_string(),
            ],
            current_dir: None,
        },
        "Cloud Build failed",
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
        "Unable to resolve the built image digest",
    )?;
    let digest = extract_digest(&digest_result.stdout)?;
    let image =
        format!("{REGION}-docker.pkg.dev/{PROJECT}/{ARTIFACT_REPOSITORY}/{SERVICE}@{digest}");

    let service_url = match &config.service_url {
        Some(url) => url.clone(),
        None => {
            run_deploy(runner, config, &image, &config.bootstrap_tag(), None, false)?;
            read_service_url(runner)?
        }
    };
    validate_service_url(&service_url)?;

    run_deploy(
        runner,
        config,
        &image,
        &config.candidate_tag(),
        Some(&service_url),
        true,
    )?;

    let description = run_checked(
        runner,
        describe_command(),
        "Unable to read back the deployed Cloud Run service",
    )?;
    validate_service_description(&description.stdout, config, &image, &service_url)?;
    let candidate_url =
        candidate_url_from_description(&description.stdout, &config.candidate_tag())?;

    for environment in ["dev", "prod"] {
        run_checked(
            runner,
            CommandCall {
                program: "curl".to_string(),
                args: vec![
                    "--fail".to_string(),
                    "--silent".to_string(),
                    "--show-error".to_string(),
                    "--retry".to_string(),
                    "12".to_string(),
                    "--retry-delay".to_string(),
                    "5".to_string(),
                    "--retry-all-errors".to_string(),
                    "--retry-max-time".to_string(),
                    "120".to_string(),
                    "--max-time".to_string(),
                    "30".to_string(),
                    format!("{candidate_url}/api/{environment}/health"),
                ],
                current_dir: None,
            },
            &format!("Candidate /api/{environment}/health smoke test failed"),
        )?;
    }

    writeln!(writer, "Candidate ready: {candidate_url}").map_err(|error| error.to_string())?;
    writeln!(writer, "Immutable image: {image}").map_err(|error| error.to_string())?;
    writeln!(
        writer,
        "Firebase Hosting was left unchanged; no Cloud Functions deployment was attempted."
    )
    .map_err(|error| error.to_string())?;
    Ok(())
}

fn run_deploy<R: CommandRunner>(
    runner: &R,
    config: &DeploymentConfig,
    image: &str,
    tag: &str,
    service_url: Option<&str>,
    no_traffic: bool,
) -> Result<(), String> {
    let mut secrets = format!(
        "OPENAI_API_KEY=OPENAI_API_KEY:{},STRAVA_CLIENT_ID=STRAVA_CLIENT_ID:{},\
STRAVA_CLIENT_SECRET=STRAVA_CLIENT_SECRET:{},\
STRAVA_WEBHOOK_VERIFY_TOKEN=STRAVA_WEBHOOK_VERIFY_TOKEN:{}",
        config.secret_versions.openai,
        config.secret_versions.strava_client_id,
        config.secret_versions.strava_client_secret,
        config.secret_versions.strava_verify_token
    );
    if let Some(version) = &config.secret_versions.typesafe {
        secrets.push_str(&format!(",TYPESAFE_API_KEY=TYPESAFE_API_KEY:{version}"));
    }
    if let Some(version) = &config.secret_versions.intervals {
        secrets.push_str(&format!(",INTERVALS_API_KEY=INTERVALS_API_KEY:{version}"));
    }
    let mut env_vars = vec![
        format!("GOOGLE_CLOUD_PROJECT={PROJECT}"),
        format!("STRAVA_TASK_QUEUE={TASK_QUEUE}"),
        format!("STRAVA_TASK_QUEUE_LOCATION={REGION}"),
        format!("STRAVA_TASK_OIDC_SERVICE_ACCOUNT={TASK_SERVICE_ACCOUNT}"),
        format!("JEV_MODEL={}", config.jev_model),
    ];
    if let Some(url) = service_url {
        env_vars.push(format!("CLOUD_RUN_SERVICE_URL={url}"));
        env_vars.push(format!("STRAVA_TASK_OIDC_AUDIENCE={url}"));
    }
    config.telemetry.append_env_vars(&mut env_vars);
    let profiler_version = service_url.and(config.profiler_secret_version.as_deref());
    if profiler_version.is_some() {
        profiler::append_api_env_vars(config, &mut env_vars);
    }

    let mut args = vec![
        "run".to_string(),
        "deploy".to_string(),
        SERVICE.to_string(),
        "--project".to_string(),
        PROJECT.to_string(),
        "--region".to_string(),
        REGION.to_string(),
        "--platform=managed".to_string(),
        format!("--service-account={RUNTIME_SERVICE_ACCOUNT}"),
        "--execution-environment=gen2".to_string(),
        "--concurrency=20".to_string(),
        "--timeout=180".to_string(),
        "--min=0".to_string(),
        format!("--max={SERVICE_MAX_INSTANCES}"),
        format!("--max-instances={REVISION_MAX_INSTANCES}"),
        "--cpu-boost".to_string(),
        "--cpu-throttling".to_string(),
        "--deploy-health-check".to_string(),
        "--ingress=all".to_string(),
        "--allow-unauthenticated".to_string(),
        format!("--tag={tag}"),
        "--quiet".to_string(),
    ];
    if no_traffic {
        args.push("--no-traffic".to_string());
    }
    if profiler_version.is_some() {
        let description = run_checked(
            runner,
            describe_command(),
            "Unable to discover the Cloud Run ingress container",
        )?;
        let current_service = parse_json_value(&description.stdout)?;
        let api_name = profiler::ingress_container_name(&current_service)?;
        // The service template can leave the ingress unnamed even though the
        // concrete revision assigns it a generated name. gcloud uses an empty
        // container selector for that existing unnamed template entry.
        args.push(format!("--container={api_name}"));
        args.push(format!("--port={STARTUP_PROBE_PORT}"));
    } else {
        args.push(format!(
            "--remove-containers={}",
            profiler::SIDECAR_CONTAINER
        ));
    }
    args.extend([
        format!("--image={image}"),
        "--cpu=1".to_string(),
        "--memory=512Mi".to_string(),
        format!(
            "--startup-probe=httpGet.path={STARTUP_PROBE_PATH},httpGet.port={STARTUP_PROBE_PORT},\
initialDelaySeconds={STARTUP_PROBE_INITIAL_DELAY_SECONDS},\
timeoutSeconds={STARTUP_PROBE_TIMEOUT_SECONDS},periodSeconds={STARTUP_PROBE_PERIOD_SECONDS},\
failureThreshold={STARTUP_PROBE_FAILURE_THRESHOLD}"
        ),
        format!("--set-secrets={secrets}"),
        format!("--set-env-vars={}", env_vars.join(",")),
    ]);
    if let Some(version) = profiler_version {
        profiler::append_sidecar_args(&mut args, version);
    }
    run_checked(
        runner,
        CommandCall {
            program: "gcloud".to_string(),
            args,
            current_dir: None,
        },
        "Cloud Run candidate deployment failed",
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

fn read_service_url<R: CommandRunner>(runner: &R) -> Result<String, String> {
    let result = run_checked(
        runner,
        describe_command(),
        "Unable to discover the new Cloud Run service URL",
    )?;
    let payload = parse_json_value(&result.stdout)?;
    json_string(&payload, "/status/url")
        .map(str::to_string)
        .ok_or_else(|| "Cloud Run service description has no status.url.".to_string())
}

pub fn validate_service_description(
    raw: &str,
    config: &DeploymentConfig,
    image: &str,
    service_url: &str,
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
        20,
        &mut violations,
    );
    expect_json_number(
        &payload,
        "/spec/template/spec/timeoutSeconds",
        180,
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
        "true",
        &mut violations,
    );
    expect_json_string(
        &payload,
        "/spec/template/metadata/annotations/run.googleapis.com~1startup-cpu-boost",
        "true",
        &mut violations,
    );
    expect_json_string(&payload, "/status/url", service_url, &mut violations);

    let containers = profiler::service_containers(&payload);
    let ingress = profiler::ingress_container(containers);
    if let Some((_, api)) = ingress {
        expect_json_string(api, "/image", image, &mut violations);
        expect_json_string(api, "/resources/limits/cpu", "1", &mut violations);
        expect_json_string(api, "/resources/limits/memory", "512Mi", &mut violations);
        expect_json_string(
            api,
            "/startupProbe/httpGet/path",
            STARTUP_PROBE_PATH,
            &mut violations,
        );
        expect_json_number(
            api,
            "/startupProbe/httpGet/port",
            STARTUP_PROBE_PORT,
            &mut violations,
        );
        expect_json_number_with_default(
            api,
            "/startupProbe/initialDelaySeconds",
            STARTUP_PROBE_INITIAL_DELAY_SECONDS,
            0,
            &mut violations,
        );
        expect_json_number_with_default(
            api,
            "/startupProbe/timeoutSeconds",
            STARTUP_PROBE_TIMEOUT_SECONDS,
            1,
            &mut violations,
        );
        expect_json_number(
            api,
            "/startupProbe/periodSeconds",
            STARTUP_PROBE_PERIOD_SECONDS,
            &mut violations,
        );
        expect_json_number(
            api,
            "/startupProbe/failureThreshold",
            STARTUP_PROBE_FAILURE_THRESHOLD,
            &mut violations,
        );
        validate_environment(api["env"].as_array(), config, service_url, &mut violations);
    } else {
        violations.push("Cloud Run revision must have one ingress container".to_string());
    }
    profiler::validate_containers(containers, ingress, config, &mut violations);

    if violations.is_empty() {
        Ok(())
    } else {
        Err(format!(
            "Cloud Run configuration read-back failed:\n- {}",
            violations.join("\n- ")
        ))
    }
}

fn validate_environment(
    env: Option<&Vec<Value>>,
    config: &DeploymentConfig,
    service_url: &str,
    violations: &mut Vec<String>,
) {
    let Some(entries) = env else {
        violations.push("container environment is missing".to_string());
        return;
    };
    for (name, expected) in [
        ("GOOGLE_CLOUD_PROJECT", PROJECT),
        ("STRAVA_TASK_QUEUE", TASK_QUEUE),
        ("STRAVA_TASK_QUEUE_LOCATION", REGION),
        ("STRAVA_TASK_OIDC_SERVICE_ACCOUNT", TASK_SERVICE_ACCOUNT),
        ("CLOUD_RUN_SERVICE_URL", service_url),
        ("STRAVA_TASK_OIDC_AUDIENCE", service_url),
        ("JEV_MODEL", config.jev_model.as_str()),
    ] {
        let actual = env_value(entries, name);
        if actual != Some(expected) {
            violations.push(format!(
                "environment {name} expected '{expected}', found {:?}",
                actual
            ));
        }
    }

    for name in ["APP_CHECK_BYPASS", "FUNCTIONS_EMULATOR"] {
        if env_value(entries, name) == Some("true") {
            violations.push(format!(
                "dangerous App Check bypass {name}=true must not be deployed"
            ));
        }
    }

    for (name, secret, version) in [
        (
            "OPENAI_API_KEY",
            "OPENAI_API_KEY",
            &config.secret_versions.openai,
        ),
        (
            "STRAVA_CLIENT_ID",
            "STRAVA_CLIENT_ID",
            &config.secret_versions.strava_client_id,
        ),
        (
            "STRAVA_CLIENT_SECRET",
            "STRAVA_CLIENT_SECRET",
            &config.secret_versions.strava_client_secret,
        ),
        (
            "STRAVA_WEBHOOK_VERIFY_TOKEN",
            "STRAVA_WEBHOOK_VERIFY_TOKEN",
            &config.secret_versions.strava_verify_token,
        ),
    ] {
        let actual = secret_ref(entries, name);
        let expected = Some((secret, version.as_str()));
        if actual != expected {
            violations.push(format!(
                "secret {name} expected {secret}:{version}, found {:?}",
                actual
            ));
        }
    }
    if let Some(version) = &config.secret_versions.typesafe {
        let actual = secret_ref(entries, "TYPESAFE_API_KEY");
        if actual != Some(("TYPESAFE_API_KEY", version.as_str())) {
            violations.push(format!(
                "secret TYPESAFE_API_KEY expected TYPESAFE_API_KEY:{version}, found {:?}",
                actual
            ));
        }
    }
    if let Some(version) = &config.secret_versions.intervals {
        let actual = secret_ref(entries, "INTERVALS_API_KEY");
        if actual != Some(("INTERVALS_API_KEY", version.as_str())) {
            violations.push(format!(
                "secret INTERVALS_API_KEY expected INTERVALS_API_KEY:{version}, found {:?}",
                actual
            ));
        }
    }
    config.telemetry.validate_environment(entries, violations);
    profiler::validate_api_environment(entries, config, violations);
    if env_value(entries, DATADOG_API_KEY_ENV).is_some()
        || secret_ref(entries, DATADOG_API_KEY_ENV).is_some()
    {
        violations.push(format!(
            "API must not receive {DATADOG_API_KEY_ENV}; only the Collector reads it"
        ));
    }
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

fn candidate_url_from_description(raw: &str, tag: &str) -> Result<String, String> {
    let payload = parse_json_value(raw)?;
    payload
        .pointer("/status/traffic")
        .and_then(Value::as_array)
        .and_then(|traffic| {
            traffic.iter().find_map(|entry| {
                (entry.get("tag")?.as_str()? == tag)
                    .then(|| entry.get("url")?.as_str())
                    .flatten()
            })
        })
        .map(str::to_string)
        .ok_or_else(|| format!("Cloud Run candidate tag '{tag}' has no URL."))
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
        .ok_or_else(|| "Cloud Run service description was empty.".to_string())?
        .map_err(|error| format!("Invalid Cloud Run service description: {error}"))
}

fn extract_digest(raw: &str) -> Result<&str, String> {
    raw.lines()
        .map(str::trim)
        .find(|candidate| validate_digest(candidate).is_ok())
        .ok_or_else(|| format!("Artifact Registry returned no valid image digest: '{raw}'."))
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

fn required_secret_version(name: &str) -> Result<String, String> {
    let raw = env::var(name).map_err(|_| {
        format!("{name} is required and must be the positive numeric Secret Manager version.")
    })?;
    validate_secret_version(name, &raw)?;
    Ok(raw)
}

fn parse_optional_secret_version(
    name: &str,
    raw: Option<String>,
) -> Result<Option<String>, String> {
    if let Some(version) = &raw {
        validate_secret_version(name, version)?;
    }
    Ok(raw)
}

fn parse_jev_model(raw: Option<String>) -> Result<String, String> {
    let model = raw.unwrap_or_else(|| DEFAULT_JEV_MODEL.to_string());
    let version = model.strip_prefix("jev-").unwrap_or("");
    let parts = version.split('.').collect::<Vec<_>>();
    if parts.len() != 3
        || parts
            .iter()
            .any(|part| part.is_empty() || !part.bytes().all(|byte| byte.is_ascii_digit()))
    {
        return Err("JEV_MODEL must be a pinned Jev version such as jev-1.13.0.".to_string());
    }
    Ok(model)
}

fn warn_missing_typesafe_secret<W: Write>(writer: &mut W) -> Result<(), String> {
    writeln!(writer,
        "  [warn] Meal-plan critique/revise need TYPESAFE_API_KEY; set BRAD_TYPESAFE_SECRET_VERSION to bind its numeric Secret Manager version."
    ).map_err(|error| error.to_string())
}

fn warn_missing_intervals_secret<W: Write>(writer: &mut W) -> Result<(), String> {
    writeln!(writer,
        "  [warn] Intervals.icu planned rides are unavailable; set BRAD_INTERVALS_SECRET_VERSION to bind its numeric Secret Manager version."
    ).map_err(|error| error.to_string())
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
            "Artifact Registry returned an invalid image digest: '{value}'."
        ));
    }
    Ok(())
}

fn validate_service_url(value: &str) -> Result<(), String> {
    if !value.starts_with("https://") || value.ends_with('/') {
        return Err(format!(
            "Cloud Run service URL must be HTTPS without a trailing slash: '{value}'."
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_identifiers_and_versions() {
        assert!(validate_git_sha(&"a".repeat(40)).is_ok());
        assert!(validate_git_sha("short").is_err());
        assert!(validate_digest(&format!("sha256:{}", "f".repeat(64))).is_ok());
        assert!(validate_digest("latest").is_err());
        assert!(validate_secret_version("TEST", "4").is_ok());
        assert!(validate_secret_version("TEST", "latest").is_err());
        assert!(validate_secret_version("TEST", "0").is_err());
        assert!(validate_service_url("https://brad-os-api.example.run.app").is_ok());
        assert!(validate_service_url("http://insecure.example").is_err());
        assert!(validate_service_url("https://example/").is_err());
    }

    #[test]
    fn argument_parser_is_strict() {
        assert_eq!(parse_plan_only(&[]).unwrap(), false);
        assert_eq!(parse_plan_only(&["--plan".to_string()]).unwrap(), true);
        assert_eq!(
            parse_plan_only(&["--plan".to_string(), "--execute".to_string()]).unwrap(),
            false
        );
        assert!(parse_plan_only(&["--delete".to_string()]).is_err());
    }

    #[test]
    fn optional_typesafe_version_is_absent_or_positive_numeric() {
        assert_eq!(parse_optional_secret_version("TEST", None).unwrap(), None);
        assert_eq!(
            parse_optional_secret_version("TEST", Some("5".to_string())).unwrap(),
            Some("5".to_string())
        );
        for value in ["", "latest", "0", "-1", " 5", "18446744073709551616"] {
            assert!(parse_optional_secret_version("TEST", Some(value.to_string())).is_err());
        }
    }

    #[test]
    fn jev_model_defaults_to_a_pin_and_rejects_aliases_or_invalid_names() {
        assert_eq!(parse_jev_model(None).unwrap(), "jev-1.13.0");
        assert_eq!(
            parse_jev_model(Some("jev-1.14.0".to_string())).unwrap(),
            "jev-1.14.0"
        );
        for model in [
            "",
            "jev",
            "jev-latest",
            "gpt-5.2",
            "jev-1",
            "jev-1.13",
            "jev-.13.0",
            "jev-1.13.",
            "jev-1.13.0,OTHER=value",
        ] {
            assert!(parse_jev_model(Some(model.to_string())).is_err());
        }
    }

    #[test]
    fn parses_https_origins_and_rejects_unsafe_urls() {
        assert_eq!(
            parse_https_origin("https://collector.example.run.app", "URL").unwrap(),
            "https://collector.example.run.app"
        );
        assert_eq!(
            parse_https_origin("https://Collector.Example.Run.App:443/", "URL").unwrap(),
            "https://collector.example.run.app"
        );
        assert_eq!(
            parse_https_origin("https://collector.example.run.app:8443/", "URL").unwrap(),
            "https://collector.example.run.app:8443"
        );
        for (value, expected) in [
            ("not-a-url", "valid URL"),
            ("http://collector.example.run.app", "HTTPS"),
            ("https://user:pass@collector.example.run.app", "credentials"),
            ("https://collector.example.run.app/path", "path"),
            ("https://collector.example.run.app?x=1", "query or fragment"),
            (
                "https://collector.example.run.app#frag",
                "query or fragment",
            ),
        ] {
            let error = parse_https_origin(value, "URL").unwrap_err();
            assert!(error.contains(expected), "{value}: {error}");
            assert!(!error.contains(value), "{value}: {error}");
        }
    }

    #[test]
    fn validates_telemetry_metadata_fields() {
        for value in ["build-123", "v1.2.3@abc:def+ghi"] {
            assert!(validate_service_version(value).is_ok(), "{value}");
        }
        assert!(validate_service_version(&"b".repeat(40)).is_ok());
        for value in ["", "bad version", "a/b", "?"] {
            assert!(validate_service_version(value).is_err(), "{value}");
        }
        assert!(validate_service_version(&"a".repeat(65)).is_err());
        assert!(validate_api_environment("dev").is_ok());
        assert!(validate_api_environment("prod").is_ok());
        for value in ["", "qa", "production"] {
            assert!(validate_api_environment(value).is_err(), "{value}");
        }
        assert!(validate_ios_app_id("1:123:ios:abc").is_ok());
        assert!(validate_ios_app_id(&"a".repeat(128)).is_ok());
        for value in ["", "bad app id", "a/b"] {
            assert!(validate_ios_app_id(value).is_err(), "{value}");
        }
        assert!(validate_ios_app_id(&"a".repeat(129)).is_err());
    }

    #[test]
    fn telemetry_plan_and_env_are_added_only_when_enabled() {
        let disabled = TelemetryDeployment::Disabled;
        let mut env_vars = vec!["EXISTING=1".to_string()];
        disabled.append_env_vars(&mut env_vars);
        assert_eq!(env_vars, vec!["EXISTING=1"]);
        let mut disabled_plan = Vec::new();
        disabled.render_plan(&mut disabled_plan).unwrap();
        assert_eq!(
            String::from_utf8(disabled_plan).unwrap(),
            "  telemetry: disabled\n"
        );

        let enabled = TelemetryDeployment::Enabled(EnabledTelemetryDeployment {
            collector_url: "https://collector.example.run.app".to_string(),
            collector_audience: "https://audience.example.run.app".to_string(),
            deployment_environment: "production".to_string(),
            service_version: Some("build-123".to_string()),
            api_environment: Some("prod".to_string()),
            ios_app_id: Some("1:123:ios:abc".to_string()),
        });
        let mut env_vars = vec![];
        enabled.append_env_vars(&mut env_vars);
        assert_eq!(
            env_vars,
            vec![
                "BRAD_TELEMETRY_ENABLED=true",
                "BRAD_TELEMETRY_COLLECTOR_AUTH=google_id_token",
                "BRAD_TELEMETRY_COLLECTOR_URL=https://collector.example.run.app",
                "BRAD_TELEMETRY_COLLECTOR_AUDIENCE=https://audience.example.run.app",
                "BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT=production",
                "BRAD_TELEMETRY_SERVICE_VERSION=build-123",
                "BRAD_TELEMETRY_API_ENVIRONMENT=prod",
                "BRAD_TELEMETRY_IOS_APP_ID=1:123:ios:abc",
            ]
        );
        let mut enabled_plan = Vec::new();
        enabled.render_plan(&mut enabled_plan).unwrap();
        let text = String::from_utf8(enabled_plan).unwrap();
        assert!(text.contains("telemetry: enabled collector=https://collector.example.run.app"));
        assert!(text.contains("telemetry service version: build-123"));
        assert!(text.contains("telemetry API environment: prod"));
        assert!(text.contains("telemetry iOS app id: 1:123:ios:abc"));
    }
}
