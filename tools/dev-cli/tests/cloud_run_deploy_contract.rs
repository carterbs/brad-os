use dev_cli::cloud_run_deploy::{
    discover_git_sha, execute, validate_service_description, DeploymentConfig,
    EnabledTelemetryDeployment, SecretVersions, TelemetryDeployment,
};
use dev_cli::runner::{CommandCall, CommandResult, CommandRunner};
use serde_json::json;
use std::cell::RefCell;
use std::collections::VecDeque;

#[test]
fn obsolete_provider_selection_cannot_prepare_a_release() {
    for value in ["gpt", "jev", "automatic", ""] {
        let mut command = std::process::Command::new(env!("CARGO_BIN_EXE_brad-deploy-cloud-run"));
        clear_optional_env(&mut command);
        let output = command
            .arg("--plan")
            .env("BRAD_CLOUD_RUN_GIT_SHA", "a".repeat(40))
            .env("BRAD_OPENAI_SECRET_VERSION", "1")
            .env("BRAD_STRAVA_CLIENT_ID_SECRET_VERSION", "2")
            .env("BRAD_STRAVA_CLIENT_SECRET_VERSION", "3")
            .env("BRAD_STRAVA_VERIFY_TOKEN_SECRET_VERSION", "4")
            .env("BRAD_TYPESAFE_SECRET_VERSION", "1")
            .env("BRAD_INTERVALS_SECRET_VERSION", "2")
            .env("MEALPLAN_CRITIQUE_PROVIDER", value)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "obsolete value {value:?}");
        assert!(String::from_utf8_lossy(&output.stderr)
            .contains("Unset MEALPLAN_CRITIQUE_PROVIDER; meal-plan critiques use JEV only"));
        assert!(output.stdout.is_empty());
    }
}

#[derive(Default)]
struct FakeRunner {
    results: RefCell<VecDeque<CommandResult>>,
    calls: RefCell<Vec<CommandCall>>,
}

impl FakeRunner {
    fn with_results(results: Vec<CommandResult>) -> Self {
        Self {
            results: RefCell::new(results.into()),
            calls: RefCell::new(Vec::new()),
        }
    }

    fn calls(&self) -> Vec<CommandCall> {
        self.calls.borrow().clone()
    }
}

impl CommandRunner for FakeRunner {
    fn run(&self, command: CommandCall) -> CommandResult {
        self.calls.borrow_mut().push(command);
        self.results
            .borrow_mut()
            .pop_front()
            .unwrap_or(CommandResult {
                status: 99,
                stdout: "unexpected command".to_string(),
            })
    }
}

fn ok(stdout: impl Into<String>) -> CommandResult {
    CommandResult {
        status: 0,
        stdout: stdout.into(),
    }
}

fn fail(stdout: impl Into<String>) -> CommandResult {
    CommandResult {
        status: 1,
        stdout: stdout.into(),
    }
}

fn clear_optional_env(command: &mut std::process::Command) {
    for name in [
        "BRAD_TELEMETRY_ENABLED",
        "BRAD_TELEMETRY_COLLECTOR_AUTH",
        "BRAD_TELEMETRY_COLLECTOR_URL",
        "BRAD_TELEMETRY_COLLECTOR_AUDIENCE",
        "BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT",
        "BRAD_TELEMETRY_SERVICE_VERSION",
        "BRAD_TELEMETRY_API_ENVIRONMENT",
        "BRAD_TELEMETRY_IOS_APP_ID",
        "BRAD_CLOUD_RUN_SERVICE_URL",
        "JEV_MODEL",
        "MEALPLAN_CRITIQUE_PROVIDER",
        "BRAD_TYPESAFE_SECRET_VERSION",
        "BRAD_INTERVALS_SECRET_VERSION",
        "BRAD_DATADOG_PROFILER_SECRET_VERSION",
        "DATADOG_API_KEY",
    ] {
        command.env_remove(name);
    }
}

fn config(service_url: Option<&str>, plan_only: bool) -> DeploymentConfig {
    DeploymentConfig {
        git_sha: "a".repeat(40),
        secret_versions: SecretVersions {
            openai: "1".to_string(),
            strava_client_id: "2".to_string(),
            strava_client_secret: "3".to_string(),
            strava_verify_token: "4".to_string(),
            typesafe: None,
            intervals: None,
        },
        jev_model: "jev-1.13.0".to_string(),
        service_url: service_url.map(str::to_string),
        telemetry: TelemetryDeployment::Disabled,
        profiler_secret_version: None,
        plan_only,
    }
}

fn service_description(service_url: &str) -> String {
    let digest_image = format!(
        "us-central1-docker.pkg.dev/brad-os/brad-os-api/brad-os-api@sha256:{}",
        "f".repeat(64)
    );
    let values = [
        ("GOOGLE_CLOUD_PROJECT", "brad-os"),
        ("STRAVA_TASK_QUEUE", "brad-os-strava"),
        ("STRAVA_TASK_QUEUE_LOCATION", "us-central1"),
        (
            "STRAVA_TASK_OIDC_SERVICE_ACCOUNT",
            "brad-os-strava-tasks@brad-os.iam.gserviceaccount.com",
        ),
        ("CLOUD_RUN_SERVICE_URL", service_url),
        ("STRAVA_TASK_OIDC_AUDIENCE", service_url),
        ("JEV_MODEL", "jev-1.13.0"),
    ]
    .into_iter()
    .map(|(name, value)| json!({"name": name, "value": value}))
    .collect::<Vec<_>>();
    let mut environment = values;
    for (name, secret, key) in [
        ("OPENAI_API_KEY", "OPENAI_API_KEY", "1"),
        ("STRAVA_CLIENT_ID", "STRAVA_CLIENT_ID", "2"),
        ("STRAVA_CLIENT_SECRET", "STRAVA_CLIENT_SECRET", "3"),
        (
            "STRAVA_WEBHOOK_VERIFY_TOKEN",
            "STRAVA_WEBHOOK_VERIFY_TOKEN",
            "4",
        ),
    ] {
        environment.push(json!({
            "name": name,
            "valueFrom": {"secretKeyRef": {"name": secret, "key": key}}
        }));
    }

    json!({
        "metadata": {
            "name": "brad-os-api",
            "annotations": {
                "run.googleapis.com/ingress": "all",
                "run.googleapis.com/maxScale": "1",
                "run.googleapis.com/minScale": "0"
            }
        },
        "spec": {
            "template": {
                "metadata": {
                    "annotations": {
                        "autoscaling.knative.dev/maxScale": "1",
                        "run.googleapis.com/cpu-throttling": "true",
                        "run.googleapis.com/startup-cpu-boost": "true"
                    }
                },
                "spec": {
                    "serviceAccountName": "brad-os-api@brad-os.iam.gserviceaccount.com",
                    "containerConcurrency": 20,
                    "timeoutSeconds": 180,
                    "containers": [{
                        "image": digest_image,
                        "resources": {"limits": {"cpu": "1", "memory": "512Mi"}},
                        "startupProbe": {
                            "failureThreshold": 60,
                            "httpGet": {"path": "/healthz", "port": 8080},
                            "initialDelaySeconds": 0,
                            "periodSeconds": 1,
                            "timeoutSeconds": 1
                        },
                        "env": environment
                    }]
                }
            }
        },
        "status": {
            "url": service_url,
            "traffic": [{
                "tag": "candidate-aaaaaaaaaaaa",
                "url": "https://candidate---brad-os-api.example.run.app"
            }]
        }
    })
    .to_string()
}

fn telemetry_env_entries(telemetry: &TelemetryDeployment) -> Vec<serde_json::Value> {
    let TelemetryDeployment::Enabled(config) = telemetry else {
        return Vec::new();
    };
    let mut entries = vec![
        json!({"name": "BRAD_TELEMETRY_ENABLED", "value": "true"}),
        json!({"name": "BRAD_TELEMETRY_COLLECTOR_AUTH", "value": "google_id_token"}),
        json!({"name": "BRAD_TELEMETRY_COLLECTOR_URL", "value": config.collector_url.as_str()}),
        json!({"name": "BRAD_TELEMETRY_COLLECTOR_AUDIENCE", "value": config.collector_audience.as_str()}),
        json!({"name": "BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT", "value": config.deployment_environment.as_str()}),
    ];
    if let Some(value) = &config.service_version {
        entries.push(json!({"name": "BRAD_TELEMETRY_SERVICE_VERSION", "value": value.as_str()}));
    }
    if let Some(value) = &config.api_environment {
        entries.push(json!({"name": "BRAD_TELEMETRY_API_ENVIRONMENT", "value": value.as_str()}));
    }
    if let Some(value) = &config.ios_app_id {
        entries.push(json!({"name": "BRAD_TELEMETRY_IOS_APP_ID", "value": value.as_str()}));
    }
    entries
}

fn service_description_with_telemetry(
    service_url: &str,
    telemetry: &TelemetryDeployment,
) -> String {
    let mut value: serde_json::Value =
        serde_json::from_str(&service_description(service_url)).unwrap();
    if !telemetry_env_entries(telemetry).is_empty() {
        value["spec"]["template"]["spec"]["containers"][0]["env"]
            .as_array_mut()
            .unwrap()
            .extend(telemetry_env_entries(telemetry));
    }
    value.to_string()
}

fn enabled_telemetry() -> TelemetryDeployment {
    TelemetryDeployment::Enabled(EnabledTelemetryDeployment {
        collector_url: "https://brad-os-otel-collector.example.run.app".to_string(),
        collector_audience: "https://brad-os-otel-collector.example.run.app".to_string(),
        deployment_environment: "production".to_string(),
        service_version: None,
        api_environment: None,
        ios_app_id: None,
    })
}

const PROFILER_SIDECAR_IMAGE: &str = "gcr.io/datadoghq/serverless-init@sha256:6cf3c0a6118db8f1f1d930b951251ea1477af362c34d66c487ca6205cd19a2eb";

fn profiled_description(service_url: &str, config: &DeploymentConfig) -> serde_json::Value {
    let mut description: serde_json::Value = serde_json::from_str(
        &service_description_with_telemetry(service_url, &config.telemetry),
    )
    .unwrap();
    let containers = description["spec"]["template"]["spec"]["containers"]
        .as_array_mut()
        .unwrap();
    containers[0]["ports"] = json!([{"containerPort": 8080}]);
    containers[0]["env"].as_array_mut().unwrap().extend(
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
            ("DD_SERVICE", "brad-os-api"),
            ("DD_ENV", "production"),
            ("DD_VERSION", &config.git_sha),
        ]
        .into_iter()
        .map(|(name, value)| json!({"name": name, "value": value})),
    );
    containers.push(json!({
        "name": "datadog-profiler",
        "image": PROFILER_SIDECAR_IMAGE,
        "resources": {"limits": {"cpu": "1", "memory": "512Mi"}},
        "startupProbe": {"tcpSocket": {"port": 12345}},
        "env": [
            {"name": "DD_SITE", "value": "us5.datadoghq.com"},
            {"name": "DD_SERVICE", "value": "brad-os-api"},
            {"name": "DD_HEALTH_PORT", "value": "12345"},
            {"name": "DD_LOGS_ENABLED", "value": "false"},
            {"name": "DD_API_KEY", "valueFrom": {
                "secretKeyRef": {"name": "DATADOG_PROFILER_API_KEY", "key": "7"}
            }}
        ]
    }));
    description
}

#[test]
fn deploys_profiler_as_a_secret_isolated_sidecar_alongside_otel() {
    let service_url = "https://brad-os-api.example.run.app";
    let mut config = config(Some(service_url), false);
    config.profiler_secret_version = Some("7".into());
    config.telemetry = enabled_telemetry();
    for container_name in [None, Some("existing-api")] {
        let mut current: serde_json::Value =
            serde_json::from_str(&service_description(service_url)).unwrap();
        current["spec"]["template"]["spec"]["containers"][0]["ports"] =
            json!([{"containerPort": 8080}]);
        let mut candidate = profiled_description(service_url, &config);
        if let Some(name) = container_name {
            current["spec"]["template"]["spec"]["containers"][0]["name"] = json!(name);
            candidate["spec"]["template"]["spec"]["containers"][0]["name"] = json!(name);
        }
        let runner = FakeRunner::with_results(vec![
            ok("build complete"),
            ok(format!("sha256:{}", "f".repeat(64))),
            ok(current.to_string()),
            ok("deployed"),
            ok(candidate.to_string()),
            ok("dev healthy"),
            ok("prod healthy"),
        ]);
        execute(&runner, &mut Vec::new(), &config).unwrap();

        let calls = runner.calls();
        assert_eq!(calls[2].args[0..3], ["run", "services", "describe"]);
        let deploy = &calls[3].args;
        let target = format!("--container={}", container_name.unwrap_or_default());
        let app = deploy.iter().position(|arg| arg == &target).unwrap();
        let sidecar = deploy
            .iter()
            .position(|arg| arg == "--container=datadog-profiler")
            .unwrap();
        assert!(deploy[..app].iter().any(|arg| arg == "--no-traffic"));
        assert!(deploy[app..sidecar].iter().any(|arg| arg == "--port=8080"));
        assert!(deploy[app..sidecar].iter().any(|arg| {
            arg.contains("BRAD_TELEMETRY_ENABLED=true")
                && arg.contains("NODE_OPTIONS=--require=./packages/functions/profiling.cjs")
                && arg.contains("DD_PROFILING_ENABLED=true")
                && arg.contains("DD_APM_TRACING_ENABLED=false")
        }));
        assert!(!deploy[..sidecar]
            .iter()
            .any(|arg| arg.contains("DD_API_KEY")));
        assert!(deploy[sidecar..]
            .iter()
            .any(|arg| arg == &format!("--image={PROFILER_SIDECAR_IMAGE}")));
        assert!(deploy[sidecar..]
            .iter()
            .any(|arg| arg == "--set-secrets=DD_API_KEY=DATADOG_PROFILER_API_KEY:7"));
    }
}

#[test]
fn profiler_requires_an_unambiguous_ingress_before_deploying() {
    let service_url = "https://brad-os-api.example.run.app";
    let mut config = config(Some(service_url), false);
    config.profiler_secret_version = Some("7".into());
    let mut current = profiled_description(service_url, &config);
    current["spec"]["template"]["spec"]["containers"][1]["ports"] =
        json!([{"containerPort": 12345}]);
    let runner = FakeRunner::with_results(vec![
        ok("build complete"),
        ok(format!("sha256:{}", "f".repeat(64))),
        ok(current.to_string()),
    ]);
    let error = execute(&runner, &mut Vec::new(), &config).unwrap_err();
    assert!(error.contains("one ingress container"), "{error}");
    assert_eq!(runner.calls().len(), 3);
}

#[test]
fn profiler_readback_does_not_depend_on_the_container_order() {
    let service_url = "https://brad-os-api.example.run.app";
    let mut config = config(Some(service_url), false);
    config.profiler_secret_version = Some("7".into());
    let mut description = profiled_description(service_url, &config);
    let containers = description["spec"]["template"]["spec"]["containers"]
        .as_array_mut()
        .unwrap();
    let image = containers[0]["image"].as_str().unwrap().to_string();
    containers.swap(0, 1);
    validate_service_description(&description.to_string(), &config, &image, service_url).unwrap();
}

#[test]
fn profiler_readback_rejects_bad_layout_key_leaks_and_trace_duplication() {
    let service_url = "https://brad-os-api.example.run.app";
    let mut config = config(Some(service_url), false);
    config.profiler_secret_version = Some("7".into());
    let expected = profiled_description(service_url, &config);
    let api = "/spec/template/spec/containers/0";
    let sidecar = "/spec/template/spec/containers/1";
    let image = expected
        .pointer(&format!("{api}/image"))
        .unwrap()
        .as_str()
        .unwrap();
    let trace_flag = expected
        .pointer(&format!("{api}/env"))
        .unwrap()
        .as_array()
        .unwrap()
        .iter()
        .position(|entry| entry["name"] == "DD_APM_TRACING_ENABLED")
        .unwrap();

    for (pointer, replacement, expected_error) in [
        (
            format!("{api}/env/{trace_flag}/value"),
            json!("true"),
            "DD_APM_TRACING_ENABLED",
        ),
        (
            format!("{sidecar}/name"),
            json!("other"),
            "datadog-profiler",
        ),
        (
            format!("{sidecar}/image"),
            json!("unexpected:latest"),
            "image",
        ),
        (
            format!("{sidecar}/env/1/value"),
            json!("other"),
            "DD_SERVICE",
        ),
        (
            format!("{sidecar}/env/4"),
            json!({"name": "DD_API_KEY", "value": "visible"}),
            "sidecar DD_API_KEY",
        ),
        (
            format!("{sidecar}/env/4/valueFrom/secretKeyRef/key"),
            json!("8"),
            "sidecar DD_API_KEY",
        ),
        (
            format!("{sidecar}/startupProbe/tcpSocket/port"),
            json!(12346),
            "startup probe",
        ),
    ] {
        let mut invalid = expected.clone();
        *invalid.pointer_mut(&pointer).unwrap() = replacement;
        let error = validate_service_description(&invalid.to_string(), &config, image, service_url)
            .unwrap_err();
        assert!(error.contains(expected_error), "{error}");
        assert!(!error.contains("visible"), "{error}");
    }
    for (index, extra_port, expected_error) in
        [(0, 8080, "port 8080"), (1, 12345, "one ingress container")]
    {
        let mut invalid = expected.clone();
        let containers = invalid["spec"]["template"]["spec"]["containers"]
            .as_array_mut()
            .unwrap();
        if index == 0 {
            containers[0]["ports"]
                .as_array_mut()
                .unwrap()
                .push(json!({"containerPort": extra_port}));
        } else {
            containers[1]["ports"] = json!([{"containerPort": extra_port}]);
        }
        let error = validate_service_description(&invalid.to_string(), &config, image, service_url)
            .unwrap_err();
        assert!(error.contains(expected_error), "{error}");
    }
    let mut leaking = expected.clone();
    leaking.pointer_mut(&format!("{api}/env")).unwrap().as_array_mut().unwrap()
        .push(json!({"name": "DD_API_KEY", "valueFrom": {"secretKeyRef": {"name": "DATADOG_PROFILER_API_KEY", "key": "7"}}}));
    let error = validate_service_description(&leaking.to_string(), &config, image, service_url)
        .unwrap_err();
    assert!(
        error.contains("API container cannot receive DD_API_KEY"),
        "{error}"
    );

    config.profiler_secret_version = None;
    let error = validate_service_description(&expected.to_string(), &config, image, service_url)
        .unwrap_err();
    assert!(error.contains("expected 1 container"), "{error}");
    assert!(error.contains("DD_PROFILING_ENABLED"), "{error}");
}

#[test]
fn explicit_service_url_deploys_one_no_traffic_candidate_and_smokes_it() {
    let service_url = "https://brad-os-api.example.run.app";
    let warning = "\npython: FutureWarning: support window changing\n";
    let runner = FakeRunner::with_results(vec![
        ok("build complete"),
        ok(format!("sha256:{}{warning}", "f".repeat(64))),
        ok("deployed"),
        ok(format!("{}{warning}", service_description(service_url))),
        ok("dev healthy"),
        ok("prod healthy"),
    ]);
    let mut output = Vec::new();

    execute(&runner, &mut output, &config(Some(service_url), false)).unwrap();

    let calls = runner.calls();
    assert_eq!(calls.len(), 6);
    assert_eq!(calls[0].args[0..2], ["builds", "submit"]);
    let deploy = &calls[2];
    assert_eq!(deploy.args[0..2], ["run", "deploy"]);
    assert!(deploy.args.contains(&"--no-traffic".to_string()));
    assert!(deploy.args.iter().any(|arg| arg == "--min=0"));
    assert!(deploy.args.iter().any(|arg| arg == "--max=1"));
    assert!(deploy.args.iter().any(|arg| arg == "--max-instances=1"));
    assert!(deploy
        .args
        .iter()
        .any(|arg| arg == "--remove-containers=datadog-profiler"));
    assert!(deploy.args.iter().any(|arg| {
        arg == "--startup-probe=httpGet.path=/healthz,httpGet.port=8080,\
initialDelaySeconds=0,timeoutSeconds=1,periodSeconds=1,failureThreshold=60"
    }));
    assert!(deploy.args.iter().any(|arg| {
        arg.contains("CLOUD_RUN_SERVICE_URL=https://brad-os-api.example.run.app")
            && arg.contains("STRAVA_TASK_OIDC_AUDIENCE=https://brad-os-api.example.run.app")
    }));
    for (call, environment) in calls[4..].iter().zip(["dev", "prod"]) {
        assert_eq!(call.program, "curl");
        assert!(call.args.contains(&format!(
            "https://candidate---brad-os-api.example.run.app/api/{environment}/health"
        )));
        assert!(call.args.contains(&"--retry-all-errors".to_string()));
        assert!(call.args.contains(&"--retry-max-time".to_string()));
    }
    let rendered = String::from_utf8(output).unwrap();
    assert!(rendered.contains("Candidate ready:"));
    assert!(!deploy
        .args
        .iter()
        .any(|arg| arg.contains("MEALPLAN_CRITIQUE_PROVIDER")));
    assert!(rendered.contains("no Cloud Functions deployment was attempted"));
    assert!(rendered.contains("BRAD_TYPESAFE_SECRET_VERSION"));
    assert!(deploy
        .args
        .iter()
        .any(|arg| arg.contains("JEV_MODEL=jev-1.13.0")));
    assert!(deploy
        .args
        .iter()
        .filter(|arg| arg.starts_with("--set-secrets="))
        .all(|arg| !arg.contains("TYPESAFE_API_KEY") && !arg.contains("INTERVALS_API_KEY")));
}

#[test]
fn configured_typesafe_secret_is_pinned_and_preserves_other_feature_secrets() {
    let service_url = "https://brad-os-api.example.run.app";
    let mut deployment = config(Some(service_url), false);
    deployment.secret_versions.typesafe = Some("5".to_string());
    deployment.secret_versions.intervals = Some("6".to_string());
    deployment.jev_model = "jev-1.14.0".to_string();
    let mut description: serde_json::Value =
        serde_json::from_str(&service_description(service_url)).unwrap();
    let entries = description["spec"]["template"]["spec"]["containers"][0]["env"]
        .as_array_mut()
        .unwrap();
    entries
        .iter_mut()
        .find(|entry| entry["name"] == "JEV_MODEL")
        .unwrap()["value"] = json!("jev-1.14.0");
    entries.push(json!({
        "name": "TYPESAFE_API_KEY",
        "valueFrom": {"secretKeyRef": {"name": "TYPESAFE_API_KEY", "key": "5"}}
    }));
    entries.push(json!({
        "name": "INTERVALS_API_KEY",
        "valueFrom": {"secretKeyRef": {"name": "INTERVALS_API_KEY", "key": "6"}}
    }));
    let runner = FakeRunner::with_results(vec![
        ok("built"),
        ok(format!("sha256:{}", "f".repeat(64))),
        ok("deployed"),
        ok(description.to_string()),
        ok("dev healthy"),
        ok("prod healthy"),
    ]);
    let mut output = Vec::new();
    execute(&runner, &mut output, &deployment).unwrap();

    let calls = runner.calls();
    let secrets = calls[2]
        .args
        .iter()
        .find(|arg| arg.starts_with("--set-secrets="))
        .unwrap();
    for binding in [
        "OPENAI_API_KEY=OPENAI_API_KEY:1",
        "STRAVA_CLIENT_ID=STRAVA_CLIENT_ID:2",
        "STRAVA_CLIENT_SECRET=STRAVA_CLIENT_SECRET:3",
        "STRAVA_WEBHOOK_VERIFY_TOKEN=STRAVA_WEBHOOK_VERIFY_TOKEN:4",
        "TYPESAFE_API_KEY=TYPESAFE_API_KEY:5",
        "INTERVALS_API_KEY=INTERVALS_API_KEY:6",
    ] {
        assert!(secrets.contains(binding));
    }
    assert!(calls[2]
        .args
        .iter()
        .any(|arg| arg.contains("JEV_MODEL=jev-1.14.0")));
    assert!(!String::from_utf8(output).unwrap().contains("[warn]"));
}

#[test]
fn readback_rejects_typesafe_secret_and_model_drift() {
    let service_url = "https://brad-os-api.example.run.app";
    let image = format!(
        "us-central1-docker.pkg.dev/brad-os/brad-os-api/brad-os-api@sha256:{}",
        "f".repeat(64)
    );
    let mut deployment = config(Some(service_url), false);
    deployment.secret_versions.typesafe = Some("5".to_string());
    for reference in [
        None,
        Some(json!({"name": "TYPESAFE_API_KEY", "key": "latest"})),
        Some(json!({"name": "TYPESAFE_API_KEY", "key": "6"})),
        Some(json!({"name": "WRONG_SECRET", "key": "5"})),
    ] {
        let mut payload: serde_json::Value =
            serde_json::from_str(&service_description(service_url)).unwrap();
        if let Some(reference) = reference {
            payload["spec"]["template"]["spec"]["containers"][0]["env"]
                .as_array_mut()
                .unwrap()
                .push(
                    json!({"name": "TYPESAFE_API_KEY", "valueFrom": {"secretKeyRef": reference}}),
                );
        }
        let error =
            validate_service_description(&payload.to_string(), &deployment, &image, service_url)
                .unwrap_err();
        assert!(error.contains("secret TYPESAFE_API_KEY"));
    }

    let mut payload: serde_json::Value =
        serde_json::from_str(&service_description(service_url)).unwrap();
    payload["spec"]["template"]["spec"]["containers"][0]["env"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|entry| entry["name"] == "JEV_MODEL")
        .unwrap()["value"] = json!("jev-latest");
    let error = validate_service_description(
        &payload.to_string(),
        &config(Some(service_url), false),
        &image,
        service_url,
    )
    .unwrap_err();
    assert!(error.contains("environment JEV_MODEL"));
}

#[test]
fn readback_rejects_unpinned_or_wrong_intervals_secret_binding() {
    let service_url = "https://brad-os-api.example.run.app";
    let image = format!(
        "us-central1-docker.pkg.dev/brad-os/brad-os-api/brad-os-api@sha256:{}",
        "f".repeat(64)
    );
    let mut deployment = config(Some(service_url), false);
    deployment.secret_versions.intervals = Some("6".to_string());
    for reference in [
        None,
        Some(json!({"name": "INTERVALS_API_KEY", "key": "latest"})),
        Some(json!({"name": "INTERVALS_API_KEY", "key": "7"})),
        Some(json!({"name": "WRONG_SECRET", "key": "6"})),
    ] {
        let mut payload: serde_json::Value =
            serde_json::from_str(&service_description(service_url)).unwrap();
        if let Some(reference) = reference {
            payload["spec"]["template"]["spec"]["containers"][0]["env"]
                .as_array_mut()
                .unwrap()
                .push(
                    json!({"name": "INTERVALS_API_KEY", "valueFrom": {"secretKeyRef": reference}}),
                );
        }
        let error =
            validate_service_description(&payload.to_string(), &deployment, &image, service_url)
                .unwrap_err();
        assert!(error.contains("secret INTERVALS_API_KEY"));
    }
}

#[test]
fn typesafe_plan_names_configured_secret_without_accessing_it() {
    let runner = FakeRunner::default();
    let mut deployment = config(None, true);
    deployment.secret_versions.typesafe = Some("5".to_string());
    deployment.secret_versions.intervals = Some("6".to_string());
    let mut output = Vec::new();
    execute(&runner, &mut output, &deployment).unwrap();
    assert!(runner.calls().is_empty());
    let rendered = String::from_utf8(output).unwrap();
    assert!(rendered.contains("TYPESAFE_API_KEY:5"));
    assert!(rendered.contains("INTERVALS_API_KEY:6"));
    assert!(rendered.contains("jev-1.13.0"));
    assert!(!rendered.contains("[warn]"));
}

#[test]
fn first_creation_bootstraps_then_reads_stable_url_and_redeploys() {
    let service_url = "https://brad-os-api.example.run.app";
    let runner = FakeRunner::with_results(vec![
        ok("build complete"),
        ok(format!("sha256:{}", "f".repeat(64))),
        ok("bootstrap deployed"),
        ok(json!({"status": {"url": service_url}}).to_string()),
        ok("candidate deployed"),
        ok(service_description(service_url)),
        ok("dev healthy"),
        ok("prod healthy"),
    ]);
    let mut output = Vec::new();

    execute(&runner, &mut output, &config(None, false)).unwrap();

    let deploys = runner
        .calls()
        .into_iter()
        .filter(|call| {
            call.args.get(0).map(String::as_str) == Some("run")
                && call.args.get(1).map(String::as_str) == Some("deploy")
        })
        .collect::<Vec<_>>();
    assert_eq!(deploys.len(), 2);
    assert!(!deploys[0].args.contains(&"--no-traffic".to_string()));
    assert!(deploys[1].args.contains(&"--no-traffic".to_string()));
    let bootstrap_env = deploys[0]
        .args
        .iter()
        .find(|arg| arg.starts_with("--set-env-vars="))
        .unwrap();
    assert!(!bootstrap_env.contains("CLOUD_RUN_SERVICE_URL"));
    let candidate_env = deploys[1]
        .args
        .iter()
        .find(|arg| arg.starts_with("--set-env-vars="))
        .unwrap();
    assert!(candidate_env.contains(service_url));
}

#[test]
fn plan_mode_is_read_only() {
    let runner = FakeRunner::default();
    let mut output = Vec::new();
    execute(&runner, &mut output, &config(None, true)).unwrap();
    assert!(runner.calls().is_empty());
    let rendered = String::from_utf8(output).unwrap();
    assert!(rendered.contains("min=0 service-max=1 revision-max=1"));
    assert!(rendered.contains("startup probe: /healthz every 1s"));
    assert!(rendered.contains("does not modify Firebase Hosting"));
    assert!(rendered.contains("does not modify Firebase Hosting or deploy Cloud Functions"));
}

#[test]
fn build_failure_stops_before_registry_or_deploy() {
    let runner = FakeRunner::with_results(vec![fail("build exploded")]);
    let error = execute(
        &runner,
        &mut Vec::new(),
        &config(Some("https://brad-os-api.example.run.app"), false),
    )
    .unwrap_err();
    assert!(error.contains("Cloud Build failed"));
    assert_eq!(runner.calls().len(), 1);
}

#[test]
fn invalid_digest_stops_before_deploy() {
    let runner = FakeRunner::with_results(vec![ok("build complete"), ok("sha256:not-a-digest")]);
    let error = execute(
        &runner,
        &mut Vec::new(),
        &config(Some("https://brad-os-api.example.run.app"), false),
    )
    .unwrap_err();
    assert!(error.contains("no valid image digest"));
    assert_eq!(runner.calls().len(), 2);
}

#[test]
fn readback_drift_blocks_success() {
    let service_url = "https://brad-os-api.example.run.app";
    let drifted = service_description(service_url).replace(
        "\"run.googleapis.com/maxScale\":\"1\"",
        "\"run.googleapis.com/maxScale\":\"5\"",
    );
    let runner = FakeRunner::with_results(vec![
        ok("build complete"),
        ok(format!("sha256:{}", "f".repeat(64))),
        ok("deployed"),
        ok(drifted),
    ]);
    let error = execute(&runner, &mut Vec::new(), &config(Some(service_url), false)).unwrap_err();
    assert!(error.contains("configuration read-back failed"));
    assert!(error.contains("maxScale"));
    assert_eq!(runner.calls().len(), 4);
}

#[test]
fn readback_rejects_revision_cap_and_every_startup_probe_drift() {
    let service_url = "https://brad-os-api.example.run.app";
    let image = format!(
        "us-central1-docker.pkg.dev/brad-os/brad-os-api/brad-os-api@sha256:{}",
        "f".repeat(64)
    );
    let cases = [
        (
            "/spec/template/metadata/annotations/autoscaling.knative.dev~1maxScale",
            json!("5"),
            "autoscaling.knative.dev",
        ),
        (
            "/spec/template/spec/containers/0/startupProbe/httpGet/path",
            json!("/slow-startup"),
            "httpGet/path",
        ),
        (
            "/spec/template/spec/containers/0/startupProbe/httpGet/port",
            json!(9090),
            "httpGet/port",
        ),
        (
            "/spec/template/spec/containers/0/startupProbe/initialDelaySeconds",
            json!(1),
            "initialDelaySeconds",
        ),
        (
            "/spec/template/spec/containers/0/startupProbe/timeoutSeconds",
            json!(2),
            "timeoutSeconds",
        ),
        (
            "/spec/template/spec/containers/0/startupProbe/periodSeconds",
            json!(2),
            "periodSeconds",
        ),
        (
            "/spec/template/spec/containers/0/startupProbe/failureThreshold",
            json!(59),
            "failureThreshold",
        ),
    ];

    for (pointer, drift, expected_error) in cases {
        let mut payload: serde_json::Value =
            serde_json::from_str(&service_description(service_url)).expect("service JSON");
        *payload
            .pointer_mut(pointer)
            .unwrap_or_else(|| panic!("fixture must contain {pointer}")) = drift;

        let error = validate_service_description(
            &payload.to_string(),
            &config(Some(service_url), false),
            &image,
            service_url,
        )
        .expect_err("read-back drift must fail");

        assert!(
            error.contains(expected_error),
            "expected '{expected_error}' in '{error}'"
        );
    }
}

#[test]
fn readback_accepts_cloud_run_omitting_default_probe_values() {
    let service_url = "https://brad-os-api.example.run.app";
    let image = format!(
        "us-central1-docker.pkg.dev/brad-os/brad-os-api/brad-os-api@sha256:{}",
        "f".repeat(64)
    );
    let mut payload: serde_json::Value =
        serde_json::from_str(&service_description(service_url)).expect("service JSON");
    let startup_probe = payload["spec"]["template"]["spec"]["containers"][0]["startupProbe"]
        .as_object_mut()
        .expect("startup probe object");
    startup_probe.remove("initialDelaySeconds");
    startup_probe.remove("timeoutSeconds");

    validate_service_description(
        &payload.to_string(),
        &config(Some(service_url), false),
        &image,
        service_url,
    )
    .expect("Cloud Run omits effective default values from read-back");
}

#[test]
fn readback_rejects_minimum_scale_and_environment_drift() {
    let service_url = "https://brad-os-api.example.run.app";
    let image = format!(
        "us-central1-docker.pkg.dev/brad-os/brad-os-api/brad-os-api@sha256:{}",
        "f".repeat(64)
    );
    let assert_rejected = |payload: serde_json::Value, expected_error: &str| {
        let error = validate_service_description(
            &payload.to_string(),
            &config(Some(service_url), false),
            &image,
            service_url,
        )
        .expect_err("read-back drift must fail");
        assert!(
            error.contains(expected_error),
            "expected '{expected_error}' in '{error}'"
        );
    };

    let mut minimum_drift: serde_json::Value =
        serde_json::from_str(&service_description(service_url)).expect("service JSON");
    minimum_drift["metadata"]["annotations"]["run.googleapis.com/minScale"] = json!("1");
    assert_rejected(minimum_drift, "service minimum instances expected 0");

    let mut missing_environment: serde_json::Value =
        serde_json::from_str(&service_description(service_url)).expect("service JSON");
    missing_environment["spec"]["template"]["spec"]["containers"][0]
        .as_object_mut()
        .expect("container object")
        .remove("env");
    assert_rejected(missing_environment, "container environment is missing");

    let mut environment_drift: serde_json::Value =
        serde_json::from_str(&service_description(service_url)).expect("service JSON");
    environment_drift["spec"]["template"]["spec"]["containers"][0]["env"]
        .as_array_mut()
        .expect("environment array")
        .iter_mut()
        .find(|entry| entry["name"] == "GOOGLE_CLOUD_PROJECT")
        .expect("project environment")["value"] = json!("wrong-project");
    assert_rejected(environment_drift, "environment GOOGLE_CLOUD_PROJECT");

    let mut secret_drift: serde_json::Value =
        serde_json::from_str(&service_description(service_url)).expect("service JSON");
    secret_drift["spec"]["template"]["spec"]["containers"][0]["env"]
        .as_array_mut()
        .expect("environment array")
        .iter_mut()
        .find(|entry| entry["name"] == "OPENAI_API_KEY")
        .expect("OpenAI secret environment")["valueFrom"]["secretKeyRef"]["key"] = json!("99");
    assert_rejected(secret_drift, "secret OPENAI_API_KEY");
}

#[test]
fn readback_rejects_any_production_app_check_bypass() {
    let service_url = "https://brad-os-api.example.run.app";
    let image = format!(
        "us-central1-docker.pkg.dev/brad-os/brad-os-api/brad-os-api@sha256:{}",
        "f".repeat(64)
    );

    for bypass_name in ["APP_CHECK_BYPASS", "FUNCTIONS_EMULATOR"] {
        let mut payload: serde_json::Value =
            serde_json::from_str(&service_description(service_url)).expect("service JSON");
        payload["spec"]["template"]["spec"]["containers"][0]["env"]
            .as_array_mut()
            .expect("environment array")
            .push(serde_json::json!({
                "name": bypass_name,
                "value": "true"
            }));

        let error = validate_service_description(
            &payload.to_string(),
            &config(Some(service_url), false),
            &image,
            service_url,
        )
        .expect_err("production bypass must fail read-back");

        assert!(error.contains(bypass_name));
    }
}

#[test]
fn git_discovery_requires_clean_full_commit() {
    let clean = FakeRunner::with_results(vec![ok(""), ok("b".repeat(40))]);
    assert_eq!(discover_git_sha(&clean).unwrap(), "b".repeat(40));

    let status_failure = FakeRunner::with_results(vec![fail("git unavailable")]);
    assert!(discover_git_sha(&status_failure)
        .unwrap_err()
        .contains("Unable to inspect"));

    let dirty = FakeRunner::with_results(vec![ok(" M firebase.json\n")]);
    assert!(discover_git_sha(&dirty)
        .unwrap_err()
        .contains("clean, committed worktree"));

    let head_failure = FakeRunner::with_results(vec![ok(""), fail("git unavailable")]);
    assert!(discover_git_sha(&head_failure)
        .unwrap_err()
        .contains("Unable to resolve"));

    let invalid = FakeRunner::with_results(vec![ok(""), ok("short")]);
    assert!(discover_git_sha(&invalid).is_err());
}

#[test]
fn deployment_plan_is_jev_only_without_remote_commands() {
    for typesafe in [None, Some("5")] {
        let mut command = std::process::Command::new(env!("CARGO_BIN_EXE_brad-deploy-cloud-run"));
        clear_optional_env(&mut command);
        command
            .arg("--plan")
            .env("BRAD_CLOUD_RUN_GIT_SHA", "a".repeat(40))
            .env("BRAD_OPENAI_SECRET_VERSION", "1")
            .env("BRAD_STRAVA_CLIENT_ID_SECRET_VERSION", "2")
            .env("BRAD_STRAVA_CLIENT_SECRET_VERSION", "3")
            .env("BRAD_STRAVA_VERIFY_TOKEN_SECRET_VERSION", "4");
        if let Some(version) = typesafe {
            command.env("BRAD_TYPESAFE_SECRET_VERSION", version);
        }
        let output = command.output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let plan = String::from_utf8(output.stdout).unwrap();
        assert!(plan.contains("meal-plan engine: JEV"));
        assert!(plan.contains("Jev model pin: jev-1.13.0"));
        assert!(!plan.contains("MEALPLAN_CRITIQUE_PROVIDER"));
        assert!(!plan.contains("meal-plan secret: OPENAI_API_KEY"));
        assert!(plan.contains("BRAD_INTERVALS_SECRET_VERSION"));
        assert!(plan.contains("[warn]"));
        if typesafe.is_some() {
            assert!(plan.contains("meal-plan secret: TYPESAFE_API_KEY:5"));
        }
    }
}

#[test]
fn enabled_telemetry_is_validated_and_added_to_candidate_deploy() {
    let service_url = "https://brad-os-api.example.run.app";
    let mut deployment = config(Some(service_url), false);
    deployment.telemetry = TelemetryDeployment::Enabled(EnabledTelemetryDeployment {
        collector_url: "https://brad-os-otel-collector.example.run.app".to_string(),
        collector_audience: "https://collector-audience.example.run.app".to_string(),
        deployment_environment: "production".to_string(),
        service_version: Some("build-123".to_string()),
        api_environment: Some("prod".to_string()),
        ios_app_id: Some("1:123:ios:abc".to_string()),
    });
    let runner = FakeRunner::with_results(vec![
        ok("built"),
        ok(format!("sha256:{}", "f".repeat(64))),
        ok("deployed"),
        ok(service_description_with_telemetry(
            service_url,
            &deployment.telemetry,
        )),
        ok("dev healthy"),
        ok("prod healthy"),
    ]);
    let mut output = Vec::new();

    execute(&runner, &mut output, &deployment).unwrap();

    let calls = runner.calls();
    let deploy = &calls[2];
    let env = deploy
        .args
        .iter()
        .find(|arg| arg.starts_with("--set-env-vars="))
        .unwrap();
    for binding in [
        "BRAD_TELEMETRY_ENABLED=true",
        "BRAD_TELEMETRY_COLLECTOR_AUTH=google_id_token",
        "BRAD_TELEMETRY_COLLECTOR_URL=https://brad-os-otel-collector.example.run.app",
        "BRAD_TELEMETRY_COLLECTOR_AUDIENCE=https://collector-audience.example.run.app",
        "BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT=production",
        "BRAD_TELEMETRY_SERVICE_VERSION=build-123",
        "BRAD_TELEMETRY_API_ENVIRONMENT=prod",
        "BRAD_TELEMETRY_IOS_APP_ID=1:123:ios:abc",
    ] {
        assert!(env.contains(binding), "missing {binding} in {env}");
    }
    let secrets = deploy
        .args
        .iter()
        .find(|arg| arg.starts_with("--set-secrets="))
        .unwrap();
    assert!(!secrets.contains("DATADOG_API_KEY"));
    assert!(!env.contains("DATADOG_API_KEY"));
    assert!(deploy.args.contains(&"--no-traffic".to_string()));
}

#[test]
fn disabled_telemetry_leaves_candidate_environment_unchanged_and_rejects_telemetry_drift() {
    let service_url = "https://brad-os-api.example.run.app";
    let deployment = config(Some(service_url), false);
    let image = format!(
        "us-central1-docker.pkg.dev/brad-os/brad-os-api/brad-os-api@sha256:{}",
        "f".repeat(64)
    );
    let runner = FakeRunner::with_results(vec![
        ok("built"),
        ok(format!("sha256:{}", "f".repeat(64))),
        ok("deployed"),
        ok(service_description(service_url)),
        ok("dev healthy"),
        ok("prod healthy"),
    ]);
    let mut output = Vec::new();

    execute(&runner, &mut output, &deployment).unwrap();

    let calls = runner.calls();
    let deploy = &calls[2];
    let env = deploy
        .args
        .iter()
        .find(|arg| arg.starts_with("--set-env-vars="))
        .unwrap();
    assert!(!env.contains("BRAD_TELEMETRY_"));
    let secrets = deploy
        .args
        .iter()
        .find(|arg| arg.starts_with("--set-secrets="))
        .unwrap();
    assert!(!secrets.contains("DATADOG_API_KEY"));

    for entry in [
        json!({"name": "BRAD_TELEMETRY_ENABLED", "value": "true"}),
        json!({"name": "BRAD_TELEMETRY_COLLECTOR_URL", "value": "https://collector.example.run.app"}),
    ] {
        let mut payload: serde_json::Value =
            serde_json::from_str(&service_description(service_url)).unwrap();
        payload["spec"]["template"]["spec"]["containers"][0]["env"]
            .as_array_mut()
            .unwrap()
            .push(entry);
        let error =
            validate_service_description(&payload.to_string(), &deployment, &image, service_url)
                .unwrap_err();
        assert!(error.contains("BRAD_TELEMETRY_"), "{error}");
    }
}

#[test]
fn readback_rejects_telemetry_and_datadog_key_drift() {
    let service_url = "https://brad-os-api.example.run.app";
    let image = format!(
        "us-central1-docker.pkg.dev/brad-os/brad-os-api/brad-os-api@sha256:{}",
        "f".repeat(64)
    );
    let deployment = DeploymentConfig {
        telemetry: enabled_telemetry(),
        ..config(Some(service_url), false)
    };
    let description = service_description_with_telemetry(service_url, &deployment.telemetry);
    validate_service_description(&description, &deployment, &image, service_url).unwrap();

    for (name, wrong_value) in [
        ("BRAD_TELEMETRY_ENABLED", "false"),
        ("BRAD_TELEMETRY_COLLECTOR_AUTH", "none"),
        (
            "BRAD_TELEMETRY_COLLECTOR_URL",
            "https://other-collector.example.run.app",
        ),
        (
            "BRAD_TELEMETRY_COLLECTOR_AUDIENCE",
            "https://other-audience.example.run.app",
        ),
        ("BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT", "development"),
    ] {
        let mut payload: serde_json::Value = serde_json::from_str(&description).unwrap();
        payload["spec"]["template"]["spec"]["containers"][0]["env"]
            .as_array_mut()
            .unwrap()
            .iter_mut()
            .find(|entry| entry["name"] == name)
            .unwrap()["value"] = json!(wrong_value);
        let error =
            validate_service_description(&payload.to_string(), &deployment, &image, service_url)
                .unwrap_err();
        assert!(error.contains(name), "{error}");
    }

    let mut unexpected_optional: serde_json::Value = serde_json::from_str(&description).unwrap();
    unexpected_optional["spec"]["template"]["spec"]["containers"][0]["env"]
        .as_array_mut()
        .unwrap()
        .push(json!({"name": "BRAD_TELEMETRY_SERVICE_VERSION", "value": "build-1"}));
    let error = validate_service_description(
        &unexpected_optional.to_string(),
        &deployment,
        &image,
        service_url,
    )
    .unwrap_err();
    assert!(error.contains("BRAD_TELEMETRY_SERVICE_VERSION"));

    let configured_optional = DeploymentConfig {
        telemetry: TelemetryDeployment::Enabled(EnabledTelemetryDeployment {
            collector_url: "https://brad-os-otel-collector.example.run.app".to_string(),
            collector_audience: "https://brad-os-otel-collector.example.run.app".to_string(),
            deployment_environment: "production".to_string(),
            service_version: Some("build-1".to_string()),
            api_environment: Some("prod".to_string()),
            ios_app_id: Some("1:123:ios:abc".to_string()),
        }),
        ..config(Some(service_url), false)
    };
    let error =
        validate_service_description(&description, &configured_optional, &image, service_url)
            .unwrap_err();
    for name in [
        "BRAD_TELEMETRY_SERVICE_VERSION",
        "BRAD_TELEMETRY_API_ENVIRONMENT",
        "BRAD_TELEMETRY_IOS_APP_ID",
    ] {
        assert!(error.contains(name), "{error}");
    }

    for entry in [
        json!({"name": "DATADOG_API_KEY", "value": "synthetic"}),
        json!({
            "name": "DATADOG_API_KEY",
            "valueFrom": {"secretKeyRef": {"name": "DATADOG_API_KEY", "key": "1"}}
        }),
    ] {
        let mut payload: serde_json::Value = serde_json::from_str(&description).unwrap();
        payload["spec"]["template"]["spec"]["containers"][0]["env"]
            .as_array_mut()
            .unwrap()
            .push(entry);
        let error =
            validate_service_description(&payload.to_string(), &deployment, &image, service_url)
                .unwrap_err();
        assert!(error.contains("DATADOG_API_KEY"), "{error}");
    }
}

#[test]
fn candidate_deploy_plan_validates_telemetry_env_names() {
    let run_plan = |extra: &[(&str, &str)]| {
        let mut command = std::process::Command::new(env!("CARGO_BIN_EXE_brad-deploy-cloud-run"));
        clear_optional_env(&mut command);
        command
            .arg("--plan")
            .env("BRAD_CLOUD_RUN_GIT_SHA", "a".repeat(40))
            .env("BRAD_OPENAI_SECRET_VERSION", "1")
            .env("BRAD_STRAVA_CLIENT_ID_SECRET_VERSION", "2")
            .env("BRAD_STRAVA_CLIENT_SECRET_VERSION", "3")
            .env("BRAD_STRAVA_VERIFY_TOKEN_SECRET_VERSION", "4");
        for (name, value) in extra {
            command.env(name, value);
        }
        command.output().unwrap()
    };

    let valid = run_plan(&[
        ("BRAD_TELEMETRY_ENABLED", "true"),
        (
            "BRAD_TELEMETRY_COLLECTOR_URL",
            "https://collector.example.run.app/",
        ),
    ]);
    assert!(
        valid.status.success(),
        "{}",
        String::from_utf8_lossy(&valid.stderr)
    );
    let plan = String::from_utf8(valid.stdout).unwrap();
    assert!(plan.contains(
        "telemetry: enabled collector=https://collector.example.run.app audience=https://collector.example.run.app deployment-environment=production auth=google_id_token"
    ));

    let full = run_plan(&[
        ("BRAD_TELEMETRY_ENABLED", "true"),
        (
            "BRAD_TELEMETRY_COLLECTOR_URL",
            "https://collector.example.run.app",
        ),
        (
            "BRAD_TELEMETRY_COLLECTOR_AUDIENCE",
            "https://audience.example.run.app/",
        ),
        ("BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT", "qa"),
        ("BRAD_TELEMETRY_SERVICE_VERSION", "build-123"),
        ("BRAD_TELEMETRY_API_ENVIRONMENT", "prod"),
        ("BRAD_TELEMETRY_IOS_APP_ID", "1:123:ios:abc"),
    ]);
    assert!(
        full.status.success(),
        "{}",
        String::from_utf8_lossy(&full.stderr)
    );
    let plan = String::from_utf8(full.stdout).unwrap();
    assert!(plan.contains("deployment-environment=qa"));
    assert!(plan.contains("telemetry service version: build-123"));
    assert!(plan.contains("telemetry API environment: prod"));
    assert!(plan.contains("telemetry iOS app id: 1:123:ios:abc"));

    let disabled = run_plan(&[
        ("BRAD_TELEMETRY_ENABLED", "false"),
        (
            "BRAD_TELEMETRY_COLLECTOR_URL",
            "not-a-url-with-synthetic-value",
        ),
    ]);
    assert!(disabled.status.success());
    assert!(String::from_utf8(disabled.stdout)
        .unwrap()
        .contains("telemetry: disabled"));

    let invalid_cases: Vec<(&[(&str, &str)], &str)> = vec![
        (
            &[("BRAD_TELEMETRY_ENABLED", "maybe")],
            "BRAD_TELEMETRY_ENABLED",
        ),
        (
            &[("BRAD_TELEMETRY_ENABLED", "true")],
            "BRAD_TELEMETRY_COLLECTOR_URL",
        ),
        (
            &[
                ("BRAD_TELEMETRY_ENABLED", "true"),
                (
                    "BRAD_TELEMETRY_COLLECTOR_URL",
                    "http://collector.example.run.app",
                ),
            ],
            "HTTPS",
        ),
        (
            &[
                ("BRAD_TELEMETRY_ENABLED", "true"),
                (
                    "BRAD_TELEMETRY_COLLECTOR_URL",
                    "https://collector.example.run.app/path",
                ),
            ],
            "path",
        ),
        (
            &[
                ("BRAD_TELEMETRY_ENABLED", "true"),
                (
                    "BRAD_TELEMETRY_COLLECTOR_URL",
                    "https://user:pass@collector.example.run.app",
                ),
            ],
            "credentials",
        ),
        (
            &[
                ("BRAD_TELEMETRY_ENABLED", "true"),
                (
                    "BRAD_TELEMETRY_COLLECTOR_URL",
                    "https://collector.example.run.app?x=1",
                ),
            ],
            "query or fragment",
        ),
        (
            &[
                ("BRAD_TELEMETRY_ENABLED", "true"),
                (
                    "BRAD_TELEMETRY_COLLECTOR_URL",
                    "not-a-url-with-synthetic-value",
                ),
            ],
            "valid URL",
        ),
        (
            &[
                ("BRAD_TELEMETRY_ENABLED", "true"),
                (
                    "BRAD_TELEMETRY_COLLECTOR_URL",
                    "https://collector.example.run.app",
                ),
                ("BRAD_TELEMETRY_COLLECTOR_AUTH", "none"),
            ],
            "BRAD_TELEMETRY_COLLECTOR_AUTH",
        ),
        (
            &[
                ("BRAD_TELEMETRY_ENABLED", "true"),
                (
                    "BRAD_TELEMETRY_COLLECTOR_URL",
                    "https://collector.example.run.app",
                ),
                (
                    "BRAD_TELEMETRY_COLLECTOR_AUDIENCE",
                    "http://audience.example.run.app",
                ),
            ],
            "HTTPS",
        ),
        (
            &[
                ("BRAD_TELEMETRY_ENABLED", "true"),
                (
                    "BRAD_TELEMETRY_COLLECTOR_URL",
                    "https://collector.example.run.app",
                ),
                ("BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT", "staging"),
            ],
            "BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT",
        ),
        (
            &[
                ("BRAD_TELEMETRY_ENABLED", "true"),
                (
                    "BRAD_TELEMETRY_COLLECTOR_URL",
                    "https://collector.example.run.app",
                ),
                ("BRAD_TELEMETRY_SERVICE_VERSION", "bad version"),
            ],
            "BRAD_TELEMETRY_SERVICE_VERSION",
        ),
        (
            &[
                ("BRAD_TELEMETRY_ENABLED", "true"),
                (
                    "BRAD_TELEMETRY_COLLECTOR_URL",
                    "https://collector.example.run.app",
                ),
                ("BRAD_TELEMETRY_API_ENVIRONMENT", "qa"),
            ],
            "BRAD_TELEMETRY_API_ENVIRONMENT",
        ),
        (
            &[
                ("BRAD_TELEMETRY_ENABLED", "true"),
                (
                    "BRAD_TELEMETRY_COLLECTOR_URL",
                    "https://collector.example.run.app",
                ),
                ("BRAD_TELEMETRY_IOS_APP_ID", "bad app id"),
            ],
            "BRAD_TELEMETRY_IOS_APP_ID",
        ),
    ];
    for (env, expected) in invalid_cases {
        let output = run_plan(env);
        assert_eq!(output.status.code(), Some(2), "{env:?}");
        assert!(output.stdout.is_empty(), "{env:?}");
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            stderr.contains(expected),
            "expected '{expected}' in '{stderr}'"
        );
        assert!(
            !stderr.contains("not-a-url-with-synthetic-value"),
            "{stderr}"
        );
    }
}
