use dev_cli::cloud_run_deploy::{
    discover_git_sha, execute, validate_service_description, DeploymentConfig,
    HealthSyncConfig, SecretVersions,
};
use dev_cli::runner::{CommandCall, CommandResult, CommandRunner};
use serde_json::json;
use std::cell::RefCell;
use std::collections::VecDeque;

#[test]
fn obsolete_provider_selection_cannot_prepare_a_release() {
    for value in ["gpt", "jev", "automatic", ""] {
        let output = std::process::Command::new(env!("CARGO_BIN_EXE_brad-deploy-cloud-run"))
            .arg("--plan")
            .env("BRAD_CLOUD_RUN_GIT_SHA", "a".repeat(40))
            .env("BRAD_OPENAI_SECRET_VERSION", "1")
            .env("BRAD_STRAVA_CLIENT_ID_SECRET_VERSION", "2")
            .env("BRAD_STRAVA_CLIENT_SECRET_VERSION", "3")
            .env("BRAD_STRAVA_VERIFY_TOKEN_SECRET_VERSION", "4")
            .env("BRAD_TYPESAFE_SECRET_VERSION", "1")
            .env("BRAD_INTERVALS_SECRET_VERSION", "2")
            .env("MEALPLAN_CRITIQUE_PROVIDER", value)
            .env_remove("BRAD_CLOUD_RUN_SERVICE_URL")
            .env_remove("JEV_MODEL")
            .env_remove("BRAD_HEALTH_SYNC_ALLOWED_UID")
            .env_remove("BRAD_HEALTH_SYNC_LEGACY_OWNER_UID")
            .env_remove("BRAD_HEALTH_SYNC_LEGACY_OWNER_ID")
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
        health_sync: None,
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

fn description_with_health(
    service_url: &str,
    health: &HealthSyncConfig,
) -> String {
    let mut payload: serde_json::Value =
        serde_json::from_str(&service_description(service_url)).unwrap();
    let entries = payload["spec"]["template"]["spec"]["containers"][0]["env"]
        .as_array_mut()
        .unwrap();
    entries.push(json!({"name": "HEALTH_SYNC_ALLOWED_UID", "value": health.allowed_uid}));
    if let (Some(uid), Some(id)) = (&health.legacy_owner_uid, &health.legacy_owner_id) {
        entries.push(json!({"name": "HEALTH_SYNC_LEGACY_OWNER_UID", "value": uid}));
        entries.push(json!({"name": "HEALTH_SYNC_LEGACY_OWNER_ID", "value": id}));
    }
    payload.to_string()
}

fn sample_health() -> HealthSyncConfig {
    HealthSyncConfig {
        allowed_uid: "owner-uid-placeholder".to_string(),
        legacy_owner_uid: Some("owner-uid-placeholder".to_string()),
        legacy_owner_id: Some("default-user-placeholder".to_string()),
    }
}

#[test]
fn explicit_service_url_deploys_one_no_traffic_candidate_and_smokes_it() {
    let service_url = "https://brad-os-api.example.run.app";
    let warning = "\npython: FutureWarning: support window changing\n";
    let runner = FakeRunner::with_results(vec![
        ok("build complete"),
        ok(format!("sha256:{}{warning}", "f".repeat(64))),
        ok(service_description(service_url)),
        ok("deployed"),
        ok(format!("{}{warning}", service_description(service_url))),
        ok("dev healthy"),
        ok("prod healthy"),
    ]);
    let mut output = Vec::new();

    execute(&runner, &mut output, &config(Some(service_url), false)).unwrap();

    let calls = runner.calls();
    assert_eq!(calls.len(), 7);
    assert_eq!(calls[0].args[0..2], ["builds", "submit"]);
    let deploy = &calls[3];
    assert_eq!(deploy.args[0..2], ["run", "deploy"]);
    assert!(deploy.args.contains(&"--no-traffic".to_string()));
    assert!(deploy.args.iter().any(|arg| arg == "--min=0"));
    assert!(deploy.args.iter().any(|arg| arg == "--max=1"));
    assert!(deploy.args.iter().any(|arg| arg == "--max-instances=1"));
    assert!(deploy.args.iter().any(|arg| {
        arg == "--startup-probe=httpGet.path=/healthz,httpGet.port=8080,\
initialDelaySeconds=0,timeoutSeconds=1,periodSeconds=1,failureThreshold=60"
    }));
    assert!(deploy.args.iter().any(|arg| {
        arg.contains("CLOUD_RUN_SERVICE_URL=https://brad-os-api.example.run.app")
            && arg.contains("STRAVA_TASK_OIDC_AUDIENCE=https://brad-os-api.example.run.app")
    }));
    for (call, environment) in calls[5..].iter().zip(["dev", "prod"]) {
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
        ok(service_description(service_url)),
        ok("deployed"),
        ok(description.to_string()),
        ok("dev healthy"),
        ok("prod healthy"),
    ]);
    let mut output = Vec::new();
    execute(&runner, &mut output, &deployment).unwrap();

    let calls = runner.calls();
    let secrets = calls[3]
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
    assert!(calls[3]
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
                .push(json!({"name": "INTERVALS_API_KEY", "valueFrom": {"secretKeyRef": reference}}));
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
        fail("service not found"),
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
        ok(service_description(service_url)),
        ok("deployed"),
        ok(drifted),
    ]);
    let error = execute(&runner, &mut Vec::new(), &config(Some(service_url), false)).unwrap_err();
    assert!(error.contains("configuration read-back failed"));
    assert!(error.contains("maxScale"));
    assert_eq!(runner.calls().len(), 5);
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
        command
            .arg("--plan")
            .env("BRAD_CLOUD_RUN_GIT_SHA", "a".repeat(40))
            .env("BRAD_OPENAI_SECRET_VERSION", "1")
            .env("BRAD_STRAVA_CLIENT_ID_SECRET_VERSION", "2")
            .env("BRAD_STRAVA_CLIENT_SECRET_VERSION", "3")
            .env("BRAD_STRAVA_VERIFY_TOKEN_SECRET_VERSION", "4")
            .env_remove("BRAD_TYPESAFE_SECRET_VERSION")
            .env_remove("BRAD_INTERVALS_SECRET_VERSION")
            .env_remove("BRAD_CLOUD_RUN_SERVICE_URL")
            .env_remove("JEV_MODEL")
            .env_remove("MEALPLAN_CRITIQUE_PROVIDER")
            .env_remove("BRAD_HEALTH_SYNC_ALLOWED_UID")
            .env_remove("BRAD_HEALTH_SYNC_LEGACY_OWNER_UID")
            .env_remove("BRAD_HEALTH_SYNC_LEGACY_OWNER_ID");
        if let Some(version) = typesafe {
            command.env("BRAD_TYPESAFE_SECRET_VERSION", version);
        }
        let output = command.output().unwrap();
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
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

fn base_deploy_results_without_preflight(description: String) -> Vec<CommandResult> {
    vec![
        ok("built"),
        ok(format!("sha256:{}", "f".repeat(64))),
        ok("deployed"),
        ok(description),
        ok("dev healthy"),
        ok("prod healthy"),
    ]
}

fn deploy_child_command() -> std::process::Command {
    let mut command = std::process::Command::new(env!("CARGO_BIN_EXE_brad-deploy-cloud-run"));
    command
        .arg("--plan")
        .env("BRAD_CLOUD_RUN_GIT_SHA", "a".repeat(40))
        .env("BRAD_OPENAI_SECRET_VERSION", "1")
        .env("BRAD_STRAVA_CLIENT_ID_SECRET_VERSION", "2")
        .env("BRAD_STRAVA_CLIENT_SECRET_VERSION", "3")
        .env("BRAD_STRAVA_VERIFY_TOKEN_SECRET_VERSION", "4")
        .env_remove("BRAD_TYPESAFE_SECRET_VERSION")
        .env_remove("BRAD_INTERVALS_SECRET_VERSION")
        .env_remove("BRAD_CLOUD_RUN_SERVICE_URL")
        .env_remove("JEV_MODEL")
        .env_remove("MEALPLAN_CRITIQUE_PROVIDER")
        .env_remove("BRAD_HEALTH_SYNC_ALLOWED_UID")
        .env_remove("BRAD_HEALTH_SYNC_LEGACY_OWNER_UID")
        .env_remove("BRAD_HEALTH_SYNC_LEGACY_OWNER_ID");
    command
}

#[test]
fn health_sync_bundle_is_validated_and_redacted_in_plan() {
    let allowed_uid = "synthetic-owner-uid-not-real";
    let legacy_uid = "synthetic-legacy-uid-not-real";
    let legacy_id = "synthetic-legacy-owner-id";

    let mut allowed_only = deploy_child_command();
    allowed_only.env("BRAD_HEALTH_SYNC_ALLOWED_UID", allowed_uid);
    let output = allowed_only.output().unwrap();
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    let plan = String::from_utf8(output.stdout).unwrap();
    assert!(plan.contains("Health Sync owner provisioning: configured"));
    assert!(plan.contains("Health Sync legacy owner mapping: not configured"));
    assert!(!plan.contains(allowed_uid));
    assert!(!plan.contains(legacy_uid));
    assert!(!plan.contains(legacy_id));

    let mut full = deploy_child_command();
    full.env("BRAD_HEALTH_SYNC_ALLOWED_UID", allowed_uid)
        .env("BRAD_HEALTH_SYNC_LEGACY_OWNER_UID", legacy_uid)
        .env("BRAD_HEALTH_SYNC_LEGACY_OWNER_ID", legacy_id);
    let output = full.output().unwrap();
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    let plan = String::from_utf8(output.stdout).unwrap();
    assert!(plan.contains("Health Sync legacy owner mapping: configured"));
    assert!(!plan.contains(allowed_uid));
    assert!(!plan.contains(legacy_uid));
    assert!(!plan.contains(legacy_id));

    let oversized_uid = "a".repeat(129);
    let invalid_cases = [
        (vec![("BRAD_HEALTH_SYNC_LEGACY_OWNER_UID", legacy_uid)], "BRAD_HEALTH_SYNC_ALLOWED_UID"),
        (vec![("BRAD_HEALTH_SYNC_ALLOWED_UID", allowed_uid), ("BRAD_HEALTH_SYNC_LEGACY_OWNER_UID", legacy_uid)], "must be provided together"),
        (vec![("BRAD_HEALTH_SYNC_ALLOWED_UID", "bad,value")], "safe 1-128 character identifier"),
        (vec![("BRAD_HEALTH_SYNC_ALLOWED_UID", "bad value")], "safe 1-128 character identifier"),
        (vec![("BRAD_HEALTH_SYNC_ALLOWED_UID", "")], "safe 1-128 character identifier"),
        (vec![("BRAD_HEALTH_SYNC_ALLOWED_UID", oversized_uid.as_str())], "safe 1-128 character identifier"),
    ];
    for (bindings, expected_error) in invalid_cases {
        let mut command = deploy_child_command();
        for (name, value) in bindings {
            command.env(name, value);
        }
        let output = command.output().unwrap();
        assert_eq!(output.status.code(), Some(2));
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(stderr.contains(expected_error), "stderr was {stderr:?}");
        assert!(output.stdout.is_empty());
    }
}

#[test]
fn explicit_health_sync_bundle_is_deployed_and_read_back_exactly() {
    let service_url = "https://brad-os-api.example.run.app";
    let health = sample_health();
    let mut deployment = config(Some(service_url), false);
    deployment.health_sync = Some(health.clone());
    let debug = format!("{health:?}");
    assert!(debug.contains("redacted"));
    assert!(!debug.contains("owner-uid-placeholder"));
    assert!(!debug.contains("default-user-placeholder"));
    let description = description_with_health(service_url, &health);
    let runner = FakeRunner::with_results(base_deploy_results_without_preflight(description));
    let mut output = Vec::new();
    execute(&runner, &mut output, &deployment).unwrap();

    let calls = runner.calls();
    assert_eq!(calls.len(), 6);
    let deploy_env = calls[2]
        .args
        .iter()
        .find(|arg| arg.starts_with("--set-env-vars="))
        .expect("deploy env vars");
    assert!(deploy_env.contains(
        "HEALTH_SYNC_ALLOWED_UID=owner-uid-placeholder"
    ));
    assert!(deploy_env.contains(
        "HEALTH_SYNC_LEGACY_OWNER_UID=owner-uid-placeholder"
    ));
    assert!(deploy_env.contains(
        "HEALTH_SYNC_LEGACY_OWNER_ID=default-user-placeholder"
    ));
    let rendered = String::from_utf8(output).unwrap();
    assert!(!rendered.contains("owner-uid-placeholder"));
    assert!(!rendered.contains("default-user-placeholder"));
}

#[test]
fn readback_rejects_health_sync_binding_omission_or_mismatch_without_leaking_ids() {
    let service_url = "https://brad-os-api.example.run.app";
    let image = format!(
        "us-central1-docker.pkg.dev/brad-os/brad-os-api/brad-os-api@sha256:{}",
        "f".repeat(64)
    );
    let health = sample_health();
    let mut deployment = config(Some(service_url), false);
    deployment.health_sync = Some(health.clone());

    let missing = service_description(service_url);
    let error =
        validate_service_description(&missing, &deployment, &image, service_url)
            .expect_err("missing health bindings must fail");
    assert!(error.contains("HEALTH_SYNC_ALLOWED_UID"));
    assert!(!error.contains("owner-uid-placeholder"));
    assert!(!error.contains("default-user-placeholder"));

    for (name, wrong_value, expected_name) in [
        ("HEALTH_SYNC_ALLOWED_UID", json!("other-uid-secret"), "HEALTH_SYNC_ALLOWED_UID"),
        ("HEALTH_SYNC_LEGACY_OWNER_UID", json!("other-legacy-secret"), "HEALTH_SYNC_LEGACY_OWNER_UID"),
        ("HEALTH_SYNC_LEGACY_OWNER_ID", json!("other-owner-id-secret"), "HEALTH_SYNC_LEGACY_OWNER_ID"),
    ] {
        let mut payload: serde_json::Value =
            serde_json::from_str(&description_with_health(service_url, &health)).unwrap();
        payload["spec"]["template"]["spec"]["containers"][0]["env"]
            .as_array_mut()
            .unwrap()
            .iter_mut()
            .find(|entry| entry["name"] == name)
            .unwrap()["value"] = wrong_value;
        let error = validate_service_description(
            &payload.to_string(),
            &deployment,
            &image,
            service_url,
        )
        .expect_err("health binding drift must fail");
        assert!(error.contains(expected_name));
        assert!(!error.contains("owner-uid-placeholder"));
        assert!(!error.contains("other-uid-secret"));
        assert!(!error.contains("other-legacy-secret"));
        assert!(!error.contains("other-owner-id-secret"));
    }

    let unexpected = description_with_health(
        service_url,
        &HealthSyncConfig {
            allowed_uid: "owner-uid-placeholder".to_string(),
            legacy_owner_uid: None,
            legacy_owner_id: None,
        },
    );
    let error = validate_service_description(
        &unexpected,
        &config(Some(service_url), false),
        &image,
        service_url,
    )
    .expect_err("unexpected health binding must fail");
    assert!(error.contains("unexpected Health Sync environment bindings"));
    assert!(!error.contains("owner-uid-placeholder"));
}

#[test]
fn omitted_health_bundle_preserves_existing_service_bindings() {
    let service_url = "https://brad-os-api.example.run.app";
    let health = sample_health();
    let existing = description_with_health(service_url, &health);
    let runner = FakeRunner::with_results(vec![
        ok("built"),
        ok(format!("sha256:{}", "f".repeat(64))),
        ok(existing.clone()),
        ok("deployed"),
        ok(existing),
        ok("dev healthy"),
        ok("prod healthy"),
    ]);
    let mut output = Vec::new();
    execute(&runner, &mut output, &config(Some(service_url), false)).unwrap();
    let calls = runner.calls();
    assert_eq!(calls[2].args[0..4], ["run", "services", "describe", "brad-os-api"]);
    let deploy_env = calls[3]
        .args
        .iter()
        .find(|arg| arg.starts_with("--set-env-vars="))
        .expect("deploy env vars");
    assert!(deploy_env.contains("HEALTH_SYNC_ALLOWED_UID=owner-uid-placeholder"));
    assert!(deploy_env.contains("HEALTH_SYNC_LEGACY_OWNER_UID=owner-uid-placeholder"));
    assert!(deploy_env.contains("HEALTH_SYNC_LEGACY_OWNER_ID=default-user-placeholder"));
    let rendered = String::from_utf8(output).unwrap();
    assert!(!rendered.contains("owner-uid-placeholder"));
    assert!(!rendered.contains("default-user-placeholder"));
}

#[test]
fn omitted_health_bundle_fails_safely_for_partial_binding_or_unavailable_describe() {
    let service_url = "https://brad-os-api.example.run.app";
    let mut partial: serde_json::Value =
        serde_json::from_str(&service_description(service_url)).unwrap();
    partial["spec"]["template"]["spec"]["containers"][0]["env"]
        .as_array_mut()
        .unwrap()
        .push(json!({"name": "HEALTH_SYNC_LEGACY_OWNER_ID", "value": "partial-owner-secret"}));
    let runner = FakeRunner::with_results(vec![
        ok("built"),
        ok(format!("sha256:{}", "f".repeat(64))),
        ok(partial.to_string()),
    ]);
    let error = execute(
        &runner,
        &mut Vec::new(),
        &config(Some(service_url), false),
    )
    .unwrap_err();
    assert!(error.contains("invalid or incomplete Health Sync binding"));
    assert!(!error.contains("partial-owner-secret"));
    assert_eq!(runner.calls().len(), 3);

    let runner = FakeRunner::with_results(vec![
        ok("built"),
        ok(format!("sha256:{}", "f".repeat(64))),
        fail("describe denied"),
    ]);
    let error = execute(
        &runner,
        &mut Vec::new(),
        &config(Some(service_url), false),
    )
    .unwrap_err();
    assert!(error.contains("Unable to read the existing Cloud Run service before deploy"));
    assert_eq!(runner.calls().len(), 3);
}
