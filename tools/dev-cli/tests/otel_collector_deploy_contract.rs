use dev_cli::otel_collector_deploy::{
    execute, service_url_from_description, validate_service_description, CollectorDeploymentConfig,
    API_SERVICE_ACCOUNT, DATADOG_API_KEY_SECRET, DEFAULT_COLLECTOR_DIGEST,
    DEFAULT_COLLECTOR_VERSION, DEFAULT_DATADOG_API_KEY_SECRET_VERSION, DEFAULT_DATADOG_SITE,
    RUNTIME_SERVICE_ACCOUNT, SERVICE,
};
use dev_cli::runner::{CommandCall, CommandResult, CommandRunner};
use serde_json::json;
use std::cell::RefCell;
use std::collections::VecDeque;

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

fn config(plan_only: bool) -> CollectorDeploymentConfig {
    CollectorDeploymentConfig {
        git_sha: "a".repeat(40),
        collector_version: DEFAULT_COLLECTOR_VERSION.to_string(),
        collector_digest: DEFAULT_COLLECTOR_DIGEST.to_string(),
        datadog_site: DEFAULT_DATADOG_SITE.to_string(),
        datadog_api_key_secret_version: DEFAULT_DATADOG_API_KEY_SECRET_VERSION.to_string(),
        plan_only,
    }
}

fn built_digest() -> String {
    format!("sha256:{}", "f".repeat(64))
}

fn built_image(config: &CollectorDeploymentConfig) -> String {
    config.immutable_image(&built_digest())
}

fn collector_url() -> &'static str {
    "https://brad-os-otel-collector-abc123-uc.a.run.app"
}

fn service_description(config: &CollectorDeploymentConfig, image: &str, url: &str) -> String {
    json!({
        "metadata": {
            "name": SERVICE,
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
                        "run.googleapis.com/cpu-throttling": "false"
                    }
                },
                "spec": {
                    "serviceAccountName": RUNTIME_SERVICE_ACCOUNT,
                    "containerConcurrency": 40,
                    "timeoutSeconds": 60,
                    "containers": [{
                        "image": image,
                        "resources": {"limits": {"cpu": "1", "memory": "512Mi"}},
                        "startupProbe": {
                            "failureThreshold": 60,
                            "tcpSocket": {"port": 8080},
                            "initialDelaySeconds": 0,
                            "periodSeconds": 1,
                            "timeoutSeconds": 1
                        },
                        "env": [
                            {"name": "DD_SITE", "value": config.datadog_site.as_str()},
                            {
                                "name": DATADOG_API_KEY_SECRET,
                                "valueFrom": {"secretKeyRef": {
                                    "name": DATADOG_API_KEY_SECRET,
                                    "key": config.datadog_api_key_secret_version.as_str()
                                }}
                            }
                        ]
                    }]
                }
            }
        },
        "status": {"url": url}
    })
    .to_string()
}

#[test]
fn execute_builds_pinned_collector_deploys_authenticated_and_reads_back() {
    let config = config(false);
    let image = built_image(&config);
    let runner = FakeRunner::with_results(vec![
        ok("build complete"),
        ok(format!("{}\n", built_digest())),
        ok("deployed"),
        ok(service_description(&config, &image, collector_url())),
    ]);
    let mut output = Vec::new();

    execute(&runner, &mut output, &config).unwrap();

    let calls = runner.calls();
    assert_eq!(calls.len(), 4);
    assert_eq!(calls[0].args[0..3], ["builds", "submit", "."]);
    assert!(calls[0]
        .args
        .contains(&"--config=deploy/otel-collector/cloudbuild.yaml".to_string()));
    assert!(calls[0].args.iter().any(|arg| {
        arg == &format!(
            "--substitutions=_OTEL_COLLECTOR_IMAGE={},_COLLECTOR_IMAGE={}",
            config.upstream_image(),
            config.image_tag()
        )
    }));
    assert!(calls[1].args.iter().any(|arg| arg == &config.image_tag()));
    assert!(calls[2]
        .args
        .contains(&"--no-allow-unauthenticated".to_string()));
    assert!(!calls[2]
        .args
        .contains(&"--allow-unauthenticated".to_string()));
    assert!(!calls[2].args.contains(&"--no-traffic".to_string()));
    for flag in [
        "--cpu=1",
        "--memory=512Mi",
        "--concurrency=40",
        "--timeout=60",
        "--port=8080",
        "--min=0",
        "--max=1",
        "--max-instances=1",
        "--no-cpu-throttling",
        "--ingress=all",
        "--startup-probe=tcpSocket.port=8080,initialDelaySeconds=0,timeoutSeconds=1,periodSeconds=1,failureThreshold=60",
        "--set-secrets=DATADOG_API_KEY=DATADOG_API_KEY:1",
        "--set-env-vars=DD_SITE=us5.datadoghq.com",
    ] {
        assert!(calls[2].args.contains(&flag.to_string()), "missing {flag}");
    }
    assert!(calls[2].args.contains(&format!("--image={image}")));
    assert!(calls[2]
        .args
        .contains(&format!("--service-account={RUNTIME_SERVICE_ACCOUNT}")));
    assert_eq!(calls[3].args[0..3], ["run", "services", "describe"]);

    let rendered = String::from_utf8(output).unwrap();
    assert!(rendered.contains(&format!("Collector ready: {}", collector_url())));
    assert!(rendered.contains(&format!("Immutable image: {image}")));
    assert!(rendered.contains("Datadog site: us5.datadoghq.com"));
    assert!(rendered.contains("Secret binding: DATADOG_API_KEY:1 (value not read)"));
    assert!(rendered.contains(&format!(
        "roles/run.invoker on {SERVICE} for {API_SERVICE_ACCOUNT}"
    )));
    assert!(rendered.contains(&format!(
        "BRAD_TELEMETRY_COLLECTOR_URL={} BRAD_TELEMETRY_COLLECTOR_AUDIENCE={}",
        collector_url(),
        collector_url()
    )));
}

#[test]
fn plan_mode_is_read_only_and_shows_pins_and_auth_split() {
    let runner = FakeRunner::default();
    let mut output = Vec::new();
    execute(&runner, &mut output, &config(true)).unwrap();
    assert!(runner.calls().is_empty());
    let rendered = String::from_utf8(output).unwrap();
    assert!(rendered.contains("project: brad-os"));
    assert!(rendered.contains("service: brad-os-otel-collector"));
    assert!(rendered.contains(&format!("upstream: {}", config(true).upstream_image())));
    assert!(rendered.contains("datadog site: us5.datadoghq.com"));
    assert!(rendered.contains("min=0 service-max=1 revision-max=1"));
    assert!(rendered.contains("--no-cpu-throttling"));
    assert!(rendered.contains("--no-allow-unauthenticated"));
    assert!(rendered.contains("deployment does not modify IAM"));
    assert!(rendered.contains("does not read secret values"));
}

#[test]
fn versioned_site_and_secret_overrides_are_deployed_and_read_back() {
    let mut config = config(false);
    config.collector_version = "0.168.0".to_string();
    config.collector_digest = format!("sha256:{}", "b".repeat(64));
    config.datadog_site = "datadoghq.eu".to_string();
    config.datadog_api_key_secret_version = "7".to_string();
    let image = built_image(&config);
    let runner = FakeRunner::with_results(vec![
        ok("built"),
        ok(built_digest()),
        ok("deployed"),
        ok(service_description(&config, &image, collector_url())),
    ]);
    let mut output = Vec::new();

    execute(&runner, &mut output, &config).unwrap();

    let calls = runner.calls();
    assert!(calls[0]
        .args
        .iter()
        .any(|arg| arg.contains(":0.168.0@sha256:bbbb")));
    assert!(calls[0]
        .args
        .iter()
        .any(|arg| arg.contains("-otel-0.168.0")));
    assert!(calls[2]
        .args
        .contains(&"--set-env-vars=DD_SITE=datadoghq.eu".to_string()));
    assert!(calls[2]
        .args
        .contains(&"--set-secrets=DATADOG_API_KEY=DATADOG_API_KEY:7".to_string()));
    let rendered = String::from_utf8(output).unwrap();
    assert!(rendered.contains("Datadog site: datadoghq.eu"));
    assert!(rendered.contains("Secret binding: DATADOG_API_KEY:7"));
}

#[test]
fn readback_rejects_resource_access_and_secret_drift() {
    let config = config(false);
    let image = built_image(&config);
    let valid = service_description(&config, &image, collector_url());
    validate_service_description(&valid, &config, &image).unwrap();
    assert_eq!(
        service_url_from_description(&valid).unwrap(),
        collector_url()
    );

    let cases = [
        ("/metadata/name", json!("wrong-service"), "metadata/name"),
        (
            "/metadata/annotations/run.googleapis.com~1ingress",
            json!("internal"),
            "ingress",
        ),
        (
            "/spec/template/spec/serviceAccountName",
            json!("wrong@example.iam.gserviceaccount.com"),
            "serviceAccountName",
        ),
        (
            "/spec/template/spec/containerConcurrency",
            json!(20),
            "containerConcurrency",
        ),
        (
            "/spec/template/spec/timeoutSeconds",
            json!(180),
            "timeoutSeconds",
        ),
        (
            "/metadata/annotations/run.googleapis.com~1maxScale",
            json!("5"),
            "maxScale",
        ),
        (
            "/spec/template/metadata/annotations/autoscaling.knative.dev~1maxScale",
            json!("5"),
            "autoscaling.knative.dev",
        ),
        (
            "/metadata/annotations/run.googleapis.com~1minScale",
            json!("1"),
            "minimum instances",
        ),
        (
            "/spec/template/metadata/annotations/run.googleapis.com~1cpu-throttling",
            json!("true"),
            "cpu-throttling",
        ),
        (
            "/spec/template/spec/containers/0/image",
            json!("example.invalid/image:latest"),
            "image",
        ),
        (
            "/spec/template/spec/containers/0/resources/limits/cpu",
            json!("2"),
            "cpu",
        ),
        (
            "/spec/template/spec/containers/0/resources/limits/memory",
            json!("1Gi"),
            "memory",
        ),
        (
            "/spec/template/spec/containers/0/startupProbe/tcpSocket/port",
            json!(9090),
            "tcpSocket/port",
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
        (
            "/spec/template/spec/containers/0/env/0/value",
            json!("datadoghq.com"),
            "DD_SITE",
        ),
        (
            "/spec/template/spec/containers/0/env/1/valueFrom/secretKeyRef/key",
            json!("2"),
            "DATADOG_API_KEY",
        ),
        (
            "/spec/template/spec/containers/0/env/1/valueFrom/secretKeyRef/name",
            json!("WRONG_SECRET"),
            "DATADOG_API_KEY",
        ),
        ("/status/url", json!("http://insecure.example"), "HTTPS"),
        (
            "/status/url",
            json!("https://collector.example.run.app/"),
            "trailing slash",
        ),
    ];

    for (pointer, drift, expected) in cases {
        let mut payload: serde_json::Value = serde_json::from_str(&valid).unwrap();
        *payload
            .pointer_mut(pointer)
            .unwrap_or_else(|| panic!("fixture must contain {pointer}")) = drift;
        let error = validate_service_description(&payload.to_string(), &config, &image)
            .expect_err("read-back drift must fail");
        assert!(
            error.contains(expected),
            "expected '{expected}' in '{error}'"
        );
    }

    let mut plain_secret: serde_json::Value = serde_json::from_str(&valid).unwrap();
    plain_secret["spec"]["template"]["spec"]["containers"][0]["env"][1] =
        json!({"name": "DATADOG_API_KEY", "value": "synthetic"});
    let error = validate_service_description(&plain_secret.to_string(), &config, &image)
        .expect_err("plain secret value must fail");
    assert!(error.contains("Secret Manager"), "{error}");

    let mut missing_env: serde_json::Value = serde_json::from_str(&valid).unwrap();
    missing_env["spec"]["template"]["spec"]["containers"][0]
        .as_object_mut()
        .unwrap()
        .remove("env");
    let error = validate_service_description(&missing_env.to_string(), &config, &image)
        .expect_err("missing environment must fail");
    assert!(
        error.contains("container environment is missing"),
        "{error}"
    );

    let mut missing_url: serde_json::Value = serde_json::from_str(&valid).unwrap();
    missing_url["status"].as_object_mut().unwrap().remove("url");
    assert!(service_url_from_description(&missing_url.to_string()).is_err());

    let mut defaults_omitted: serde_json::Value = serde_json::from_str(&valid).unwrap();
    defaults_omitted["metadata"]["annotations"]
        .as_object_mut()
        .unwrap()
        .remove("run.googleapis.com/minScale");
    let probe = defaults_omitted["spec"]["template"]["spec"]["containers"][0]["startupProbe"]
        .as_object_mut()
        .unwrap();
    probe.remove("initialDelaySeconds");
    probe.remove("timeoutSeconds");
    validate_service_description(&defaults_omitted.to_string(), &config, &image)
        .expect("Cloud Run omits default values from read-back");
}

#[test]
fn failures_stop_before_next_remote_step() {
    let config = config(false);
    let image = built_image(&config);
    let valid = service_description(&config, &image, collector_url());

    let build_failure = FakeRunner::with_results(vec![fail("build exploded")]);
    let error = execute(&build_failure, &mut Vec::new(), &config).unwrap_err();
    assert!(error.contains("Collector Cloud Build failed"));
    assert_eq!(build_failure.calls().len(), 1);

    let bad_digest = FakeRunner::with_results(vec![ok("built"), ok("sha256:not-a-digest")]);
    let error = execute(&bad_digest, &mut Vec::new(), &config).unwrap_err();
    assert!(error.contains("no valid Collector image digest"));
    assert_eq!(bad_digest.calls().len(), 2);

    let deploy_failure = FakeRunner::with_results(vec![
        ok("built"),
        ok(built_digest()),
        fail("deploy exploded"),
    ]);
    let error = execute(&deploy_failure, &mut Vec::new(), &config).unwrap_err();
    assert!(error.contains("Cloud Run Collector deployment failed"));
    assert_eq!(deploy_failure.calls().len(), 3);

    let drifted = valid.replace(
        "\"run.googleapis.com/cpu-throttling\":\"false\"",
        "\"run.googleapis.com/cpu-throttling\":\"true\"",
    );
    let readback_failure = FakeRunner::with_results(vec![
        ok("built"),
        ok(built_digest()),
        ok("deployed"),
        ok(drifted),
    ]);
    let error = execute(&readback_failure, &mut Vec::new(), &config).unwrap_err();
    assert!(error.contains("configuration read-back failed"));
    assert_eq!(readback_failure.calls().len(), 4);
}

#[test]
fn collector_plan_binary_validates_pinned_overrides() {
    let run_plan = |extra: &[(&str, &str)]| {
        let mut command =
            std::process::Command::new(env!("CARGO_BIN_EXE_brad-deploy-otel-collector"));
        for name in [
            "BRAD_OTEL_COLLECTOR_VERSION",
            "BRAD_OTEL_COLLECTOR_DIGEST",
            "BRAD_DATADOG_SITE",
            "BRAD_DATADOG_API_KEY_SECRET_VERSION",
        ] {
            command.env_remove(name);
        }
        command
            .arg("--plan")
            .env("BRAD_CLOUD_RUN_GIT_SHA", "a".repeat(40));
        for (name, value) in extra {
            command.env(name, value);
        }
        command.output().unwrap()
    };

    let defaults = run_plan(&[]);
    assert!(
        defaults.status.success(),
        "{}",
        String::from_utf8_lossy(&defaults.stderr)
    );
    let plan = String::from_utf8(defaults.stdout).unwrap();
    assert!(plan.contains("datadog site: us5.datadoghq.com"));
    assert!(plan.contains("datadog secret: DATADOG_API_KEY:1"));
    assert!(plan.contains(":0.167.0@sha256:f563e1c9"));

    let override_digest = format!("sha256:{}", "b".repeat(64));
    let overrides = run_plan(&[
        ("BRAD_OTEL_COLLECTOR_VERSION", "0.168.0"),
        ("BRAD_OTEL_COLLECTOR_DIGEST", override_digest.as_str()),
        ("BRAD_DATADOG_SITE", "datadoghq.eu"),
        ("BRAD_DATADOG_API_KEY_SECRET_VERSION", "3"),
    ]);
    assert!(
        overrides.status.success(),
        "{}",
        String::from_utf8_lossy(&overrides.stderr)
    );
    let plan = String::from_utf8(overrides.stdout).unwrap();
    assert!(plan.contains(":0.168.0@sha256:bbbb"));
    assert!(plan.contains("datadog site: datadoghq.eu"));
    assert!(plan.contains("datadog secret: DATADOG_API_KEY:3"));

    let missing_digest = run_plan(&[("BRAD_OTEL_COLLECTOR_VERSION", "0.168.0")]);
    assert_eq!(missing_digest.status.code(), Some(2));
    assert!(missing_digest.stdout.is_empty());
    assert!(String::from_utf8_lossy(&missing_digest.stderr).contains("BRAD_OTEL_COLLECTOR_DIGEST"));

    let bad_digest = format!("sha256:{}", "short");
    for (env, expected) in [
        (
            vec![("BRAD_OTEL_COLLECTOR_VERSION", "latest")],
            "BRAD_OTEL_COLLECTOR_VERSION",
        ),
        (
            vec![
                ("BRAD_OTEL_COLLECTOR_VERSION", "0.168.0"),
                ("BRAD_OTEL_COLLECTOR_DIGEST", bad_digest.as_str()),
            ],
            "sha256",
        ),
        (
            vec![("BRAD_DATADOG_SITE", "evil.example")],
            "BRAD_DATADOG_SITE",
        ),
        (
            vec![("BRAD_DATADOG_API_KEY_SECRET_VERSION", "latest")],
            "BRAD_DATADOG_API_KEY_SECRET_VERSION",
        ),
    ] {
        let output = run_plan(&env);
        assert_eq!(output.status.code(), Some(2), "{env:?}");
        assert!(output.stdout.is_empty());
        assert!(String::from_utf8_lossy(&output.stderr).contains(expected));
    }
}

#[test]
fn collector_bin_handles_bad_args_git_discovery_and_missing_gcloud_safely() {
    let base_command = || {
        let mut command =
            std::process::Command::new(env!("CARGO_BIN_EXE_brad-deploy-otel-collector"));
        for name in [
            "BRAD_OTEL_COLLECTOR_VERSION",
            "BRAD_OTEL_COLLECTOR_DIGEST",
            "BRAD_DATADOG_SITE",
            "BRAD_DATADOG_API_KEY_SECRET_VERSION",
        ] {
            command.env_remove(name);
        }
        command
    };

    let unknown = base_command()
        .arg("--delete")
        .env("BRAD_CLOUD_RUN_GIT_SHA", "a".repeat(40))
        .output()
        .unwrap();
    assert_eq!(unknown.status.code(), Some(2));
    assert!(unknown.stdout.is_empty());
    assert!(String::from_utf8_lossy(&unknown.stderr).contains("Unknown argument"));

    let repo = tempfile::tempdir().unwrap();
    for args in [
        vec!["init", "-q"],
        vec!["config", "user.name", "BradOS Test"],
        vec!["config", "user.email", "test@example.com"],
        vec!["commit", "--allow-empty", "-q", "-m", "fixture"],
    ] {
        let status = std::process::Command::new("git")
            .args(args)
            .current_dir(repo.path())
            .status()
            .unwrap();
        assert!(status.success());
    }
    let clean = base_command()
        .arg("--plan")
        .env_remove("BRAD_CLOUD_RUN_GIT_SHA")
        .current_dir(repo.path())
        .output()
        .unwrap();
    assert!(
        clean.status.success(),
        "{}",
        String::from_utf8_lossy(&clean.stderr)
    );
    assert!(String::from_utf8(clean.stdout)
        .unwrap()
        .contains("service: brad-os-otel-collector"));

    std::fs::write(repo.path().join("untracked.txt"), "dirty").unwrap();
    let dirty = base_command()
        .arg("--plan")
        .env_remove("BRAD_CLOUD_RUN_GIT_SHA")
        .current_dir(repo.path())
        .output()
        .unwrap();
    assert_eq!(dirty.status.code(), Some(1));
    assert!(dirty.stdout.is_empty());
    assert!(String::from_utf8_lossy(&dirty.stderr).contains("clean, committed worktree"));

    let empty_bin = tempfile::tempdir().unwrap();
    let missing_gcloud = base_command()
        .env("BRAD_CLOUD_RUN_GIT_SHA", "a".repeat(40))
        .env("PATH", empty_bin.path())
        .output()
        .unwrap();
    assert_eq!(missing_gcloud.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&missing_gcloud.stdout)
        .contains("Building us-central1-docker.pkg.dev/brad-os/brad-os-api/otel-collector:"));
    assert!(
        String::from_utf8_lossy(&missing_gcloud.stderr).contains("Collector Cloud Build failed")
    );
}

#[test]
fn deployable_config_matches_contract() {
    let config = include_str!("../../../deploy/otel-collector/config.yaml");
    for expected in [
        "endpoint: 0.0.0.0:${env:PORT}",
        "max_request_body_size: 4194304",
        "memory_limiter:",
        "limit_mib: 400",
        "spike_limit_mib: 80",
        "cumulative_to_delta: {}",
        "forward/traces_sample: {}",
        "span_metrics:",
        "aggregation_temporality: AGGREGATION_TEMPORALITY_DELTA",
        "add_resource_attributes: true",
        "exponential: {}",
        "unit: s",
        "brados.api.environment",
        "otlp_http:",
        "endpoint: https://otlp.${env:DD_SITE}",
        "dd-api-key: ${env:DATADOG_API_KEY}",
        "\"resource_attributes_as_tags\": true",
        "\"instrumentation_scope_metadata_as_tags\": true",
        "compression: zstd",
        "level: 3",
        "sizer: requests",
        "queue_size: 50",
        "sizer: bytes",
        "min_size: 2097152",
        "max_size: 4194304",
        "max_elapsed_time: 60s",
        "exporters: [forward/traces_sample, span_metrics]",
        "receivers: [forward/traces_sample]",
        "receivers: [span_metrics]",
        "interval: 60000",
        "endpoint: https://otlp.${env:DD_SITE}/v1/metrics",
        "value: ${env:DATADOG_API_KEY}",
        "compression: gzip",
        "timeout: 10000",
        "temporality_preference: delta",
    ] {
        assert!(config.contains(expected), "missing {expected}");
    }
    assert!(!config.contains("http://127.0.0.1:${env:PORT}"));
    assert!(!config.contains("host_metrics:"));
    assert!(!config.contains("  datadog:"));
    assert!(!config.contains("instrumentation_metrics_calc"));
    assert!(!config.contains("db.statement"));
    assert!(!config.contains("db.query.text"));
    assert!(!config.contains("\n  batch:"));

    let dockerfile = include_str!("../../../deploy/otel-collector/Dockerfile");
    let cloudbuild = include_str!("../../../deploy/otel-collector/cloudbuild.yaml");
    let pinned = format!(
        "ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:{}@{}",
        DEFAULT_COLLECTOR_VERSION, DEFAULT_COLLECTOR_DIGEST
    );
    assert!(dockerfile.contains(&pinned));
    assert!(cloudbuild.contains(&pinned));

    for fixture in [
        include_str!("../../../deploy/otel-collector/smoke/traces.json"),
        include_str!("../../../deploy/otel-collector/smoke/logs.json"),
        include_str!("../../../deploy/otel-collector/smoke/metrics.json"),
    ] {
        let value: serde_json::Value = serde_json::from_str(fixture).unwrap();
        assert_eq!(
            value["resourceSpans"][0]["resource"]["attributes"][0]["value"]["stringValue"]
                .as_str()
                .or_else(|| {
                    value["resourceLogs"][0]["resource"]["attributes"][0]["value"]["stringValue"]
                        .as_str()
                })
                .or_else(|| {
                    value["resourceMetrics"][0]["resource"]["attributes"][0]["value"]["stringValue"]
                        .as_str()
                }),
            Some("brad-os-smoke")
        );
    }
}
