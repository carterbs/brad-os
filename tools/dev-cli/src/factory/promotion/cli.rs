use super::{
    ensure_promotion_pr, inspect_gates, persist_preview, request_promotion_merge, run_candidate_qa,
    simulation, state::StateFile, PromotionState,
};
use crate::factory::Policy;
use serde::Deserialize;
use std::{
    env,
    fs::File,
    path::{Path, PathBuf},
};

const HELP: &str = "factory-promotion preview --config trusted-local.json
factory-promotion open-pr --config trusted-local.json
factory-promotion gates --config trusted-local.json
factory-promotion qa --config trusted-local.json
factory-promotion merge --config trusted-local.json --execute-protected-merge
factory-promotion deliver --config trusted-local.json --execute-internal-testflight
factory-promotion simulate

The live commands run only on the trusted Mac. Preview reads the exact main and integration refs.
Review and CI must pass before Mac simulator QA; merge and TestFlight writes require explicit flags.
The local config and state must remain outside the repository and contain no signing key material.
The App Store Connect private key stays in its existing local file.
Run deliver again to reconcile processing and tester access for the frozen build.";

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Config {
    repository: String,
    root: PathBuf,
    state: PathBuf,
    sync_pr: u64,
    policy: PathBuf,
    build: super::qa::MacBuildConfig,
}

impl Config {
    fn load(path: &Path) -> Result<Self, String> {
        let config: Self = serde_json::from_reader(
            File::open(path).map_err(|_| "could not open trusted local promotion config")?,
        )
        .map_err(|_| "trusted local promotion config is invalid")?;
        if config.repository != "carterbs/brad-os" || config.sync_pr == 0 {
            return Err("promotion config must identify BradOS and a completed sync PR".into());
        }
        let root = config
            .root
            .canonicalize()
            .map_err(|_| "trusted BradOS checkout is unavailable")?;
        let config_path = path
            .canonicalize()
            .map_err(|_| "trusted local promotion config is unavailable")?;
        if config_path.starts_with(&root) {
            return Err("promotion config must stay outside the checkout".into());
        }
        let state_parent = config
            .state
            .parent()
            .and_then(|path| path.canonicalize().ok())
            .ok_or("promotion state parent must already exist")?;
        if state_parent.starts_with(&root) {
            return Err("promotion state and artifacts must stay outside the checkout".into());
        }
        let policy = config
            .policy
            .canonicalize()
            .map_err(|_| "trusted factory policy is unavailable")?;
        if policy.starts_with(&root) {
            return Err("trusted factory policy must stay outside the checkout".into());
        }
        Ok(Self {
            root,
            policy,
            state: state_parent.join(config.state.file_name().ok_or("invalid state path")?),
            ..config
        })
    }
}

fn require_macos() -> Result<(), String> {
    if cfg!(target_os = "macos") {
        Ok(())
    } else {
        Err("live BradOS promotion and delivery must run on the trusted Mac".into())
    }
}

fn print_json<T: serde::Serialize>(value: &T) -> Result<(), String> {
    println!(
        "{}",
        serde_json::to_string_pretty(value).map_err(|_| "could not format promotion evidence")?
    );
    Ok(())
}

fn load_state(config: &Config, store: &Option<PromotionState>) -> Result<PromotionState, String> {
    let state = store
        .clone()
        .ok_or("run preview and inspect its exact SHA pair first")?;
    if state.repository != config.repository || state.sync_pr != config.sync_pr {
        return Err("promotion state does not match the configured repository and sync PR".into());
    }
    Ok(state)
}

fn config_arg(args: &[String]) -> Result<&Path, String> {
    let [flag, path] = args else {
        return Err(HELP.into());
    };
    if flag != "--config" {
        return Err(HELP.into());
    }
    Ok(Path::new(path))
}

fn open_store(config: &Config) -> Result<(StateFile, Option<PromotionState>), String> {
    StateFile::open(&config.state)
}

pub fn run() -> Result<(), String> {
    run_args(env::args().skip(1).collect())
}

fn run_args(args: Vec<String>) -> Result<(), String> {
    if args.as_slice() == ["--help"] || args.as_slice() == ["-h"] {
        println!("{HELP}");
        return Ok(());
    }
    if args.as_slice() == ["simulate"] {
        return print_json(&simulation::run()?);
    }
    require_macos()?;
    let (command, rest) = args.split_first().ok_or(HELP)?;
    match command.as_str() {
        "preview" => {
            let config = Config::load(config_arg(rest)?)?;
            let (mut store, mut state) = open_store(&config)?;
            let mut github = super::github::LiveGitHub::default();
            let mut persist = |value: &PromotionState| store.save(value);
            let preview = persist_preview(
                &config.root,
                config.sync_pr,
                &mut state,
                &mut github,
                &mut persist,
            )?;
            print_json(&preview)
        }
        "open-pr" => {
            let config = Config::load(config_arg(rest)?)?;
            let (mut store, saved) = open_store(&config)?;
            let mut state = load_state(&config, &saved)?;
            let mut github = super::github::LiveGitHub::default();
            let mut persist = |value: &PromotionState| store.save(value);
            let pr = ensure_promotion_pr(&config.root, &mut state, &mut github, &mut persist)?;
            print_json(
                &serde_json::json!({"number":pr.number,"head":pr.head_sha,"base":pr.base_sha,"state":pr.state}),
            )
        }
        "gates" => {
            let config = Config::load(config_arg(rest)?)?;
            let (mut store, saved) = open_store(&config)?;
            let mut state = load_state(&config, &saved)?;
            let mut github = super::github::LiveGitHub::default();
            let mut persist = |value: &PromotionState| store.save(value);
            let gates = inspect_gates(&config.root, &mut state, &mut github, &mut persist)?;
            print_json(&gates)
        }
        "qa" => {
            let config = Config::load(config_arg(rest)?)?;
            let (mut store, saved) = open_store(&config)?;
            let mut state = load_state(&config, &saved)?;
            let mut github = super::github::LiveGitHub::default();
            let artifact_dir = config.state.with_extension("artifacts");
            let mut qa = super::qa::LocalMacQa::new(artifact_dir)?;
            let mut persist = |value: &PromotionState| store.save(value);
            let evidence =
                run_candidate_qa(&config.root, &mut state, &mut github, &mut qa, &mut persist)?;
            print_json(&evidence)
        }
        "merge" => {
            let [flag, path, confirmation] = rest else {
                return Err(HELP.into());
            };
            if flag != "--config" || confirmation != "--execute-protected-merge" {
                return Err("protected merge requires --execute-protected-merge".into());
            }
            let config = Config::load(Path::new(path))?;
            let (mut store, saved) = open_store(&config)?;
            let mut state = load_state(&config, &saved)?;
            let mut github = super::github::LiveGitHub::default();
            let mut persist = |value: &PromotionState| store.save(value);
            match request_promotion_merge(&config.root, &mut state, &mut github, &mut persist)? {
                Some(sha) => print_json(&serde_json::json!({"merge_sha":sha,"main_verified":true})),
                None => {
                    print_json(&serde_json::json!({"merge_sha":null,"reconciliation":"pending"}))
                }
            }
        }
        "deliver" => {
            let [flag, path, confirmation] = rest else {
                return Err(HELP.into());
            };
            if flag != "--config" || confirmation != "--execute-internal-testflight" {
                return Err("TestFlight delivery requires --execute-internal-testflight".into());
            }
            let config = Config::load(Path::new(path))?;
            let mut build = config.build.clone();
            build.export_options = build
                .export_options
                .canonicalize()
                .map_err(|_| "local Xcode export options are unavailable")?;
            build.testflight.private_key_path = build
                .testflight
                .private_key_path
                .canonicalize()
                .map_err(|_| "local App Store Connect key is unavailable")?;
            if build.export_options.starts_with(&config.root)
                || build.testflight.private_key_path.starts_with(&config.root)
            {
                return Err(
                    "Xcode settings and signing key must remain outside the checkout".into(),
                );
            }
            build.validate()?;
            let policy: Policy = serde_json::from_reader(
                File::open(&config.policy).map_err(|_| "trusted factory policy is unavailable")?,
            )
            .map_err(|_| "trusted factory policy is invalid")?;
            let (mut store, saved) = open_store(&config)?;
            let mut state = load_state(&config, &saved)?;
            let mut mac = super::qa::LocalMacQa::new(config.state.with_extension("artifacts"))?;
            let mut testflight = super::testflight::LiveTestFlight::new(build.testflight.clone())?;
            let mut persist = |value: &PromotionState| store.save(value);
            let delivered = super::deliver_one(
                &config.root,
                &mut state,
                &policy,
                &mut mac,
                &mut testflight,
                &build,
                &build.testflight.internal_group,
                &mut persist,
            )?;
            print_json(&serde_json::json!({
                "delivered": delivered,
                "merge_sha": state.merge_sha,
                "release": state.release,
                "write_attempts": state.writes,
            }))
        }
        _ => Err(HELP.into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn help_and_disposable_simulation_are_local_entrypoints() {
        assert!(run_args(vec!["--help".into()]).is_ok());
        assert!(run_args(vec!["simulate".into()]).is_ok());
    }

    #[test]
    fn config_arguments_are_explicit_and_reject_extra_values() {
        let args = vec!["--config".into(), "local.json".into()];
        assert_eq!(config_arg(&args).unwrap(), Path::new("local.json"));
        assert!(config_arg(&[]).is_err());
        assert!(config_arg(&["--config".into()]).is_err());
        assert!(config_arg(&["--other".into(), "local.json".into()]).is_err());
    }

    #[test]
    fn local_config_requires_external_private_state_and_policy() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().join("repo");
        let private = directory.path().join("private");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::create_dir_all(&private).unwrap();
        let policy = private.join("policy.json");
        std::fs::write(&policy, b"{}").unwrap();
        let config_path = private.join("promotion.json");
        let config = serde_json::json!({
            "repository": "carterbs/brad-os",
            "root": root,
            "state": private.join("state.json"),
            "sync_pr": 17,
            "policy": policy,
            "build": {
                "export_options": private.join("ExportOptions.plist"),
                "testflight": {
                    "bundle_id": "com.bradcarter.brad-os",
                    "version": "1.0.0",
                    "initial_build_number": 1,
                    "internal_group": "BradOS Internal",
                    "key_id": "KEY123",
                    "issuer_id": "ISSUER123",
                    "private_key_path": private.join("AuthKey_KEY123.p8")
                }
            }
        });
        std::fs::write(&config_path, serde_json::to_vec(&config).unwrap()).unwrap();
        assert!(Config::load(&config_path).is_ok());

        let mut invalid = config;
        invalid["state"] = serde_json::json!(root.join("state.json"));
        std::fs::write(&config_path, serde_json::to_vec(&invalid).unwrap()).unwrap();
        assert!(Config::load(&config_path).is_err());

        let inside_checkout = root.join("promotion.json");
        std::fs::write(&inside_checkout, serde_json::to_vec(&invalid).unwrap()).unwrap();
        assert!(Config::load(&inside_checkout)
            .unwrap_err()
            .contains("config must stay outside"));
    }

    #[test]
    fn live_commands_require_explicit_configuration_and_never_touch_a_provider_on_bad_input() {
        if !cfg!(target_os = "macos") {
            return;
        }
        assert!(run_args(Vec::new()).is_err());
        assert!(run_args(vec!["unknown".into()]).is_err());
        assert!(run_args(vec!["simulate".into(), "extra".into()]).is_err());

        let directory = tempfile::tempdir().unwrap();
        let missing_config = directory.path().join("missing.json");
        for command in ["preview", "open-pr", "gates", "qa"] {
            assert!(run_args(vec![command.into()]).is_err());
            assert!(run_args(vec![command.into(), "--config".into()]).is_err());
            assert!(run_args(vec![
                command.into(),
                "--config".into(),
                missing_config.display().to_string(),
            ])
            .is_err());
        }
        assert!(run_args(vec![
            "merge".into(),
            "--config".into(),
            missing_config.display().to_string(),
        ])
        .is_err());
        assert!(run_args(vec![
            "merge".into(),
            "--other".into(),
            missing_config.display().to_string(),
            "--execute-protected-merge".into(),
        ])
        .unwrap_err()
        .contains("protected merge requires"));
        assert!(run_args(vec![
            "merge".into(),
            "--config".into(),
            missing_config.display().to_string(),
            "--execute-protected-merge".into(),
        ])
        .is_err());
        assert!(run_args(vec![
            "deliver".into(),
            "--config".into(),
            missing_config.display().to_string(),
        ])
        .is_err());
        assert!(run_args(vec![
            "deliver".into(),
            "--config".into(),
            missing_config.display().to_string(),
            "--execute-internal-testflight".into(),
        ])
        .is_err());
        assert!(run_args(vec![
            "deliver".into(),
            "--config".into(),
            missing_config.display().to_string(),
            "--execute-protected-merge".into(),
        ])
        .unwrap_err()
        .contains("TestFlight delivery requires"));
    }

    #[test]
    fn saved_promotion_state_must_match_the_local_config_identity() {
        let preview = super::super::Preview {
            repository: "carterbs/brad-os".into(),
            sync_pr: 17,
            sync_sha: "a".repeat(40),
            main_sha: "a".repeat(40),
            integration_sha: "b".repeat(40),
            commits: vec!["b".repeat(40)],
            changed_paths: vec!["ios/BradOS/project.yml".into()],
            affected_checks: vec![],
        };
        let state = PromotionState::new(preview);
        let config = Config {
            repository: "carterbs/brad-os".into(),
            root: PathBuf::from("/tmp/repo"),
            state: PathBuf::from("/tmp/promotion.json"),
            sync_pr: 17,
            policy: PathBuf::from("/tmp/policy.json"),
            build: serde_json::from_value(serde_json::json!({
                "export_options": "/tmp/export.plist",
                "testflight": {
                    "bundle_id": "com.bradcarter.brad-os",
                    "version": "1.0.0",
                    "initial_build_number": 1,
                    "internal_group": "BradOS Internal",
                    "key_id": "KEY123",
                    "issuer_id": "ISSUER123",
                    "private_key_path": "/tmp/AuthKey_KEY123.p8"
                }
            }))
            .unwrap(),
        };
        assert!(load_state(&config, &None).is_err());
        assert!(load_state(&config, &Some(state.clone())).is_ok());
        let mut foreign = state;
        foreign.sync_pr += 1;
        assert!(load_state(&config, &Some(foreign)).is_err());
    }

    #[test]
    fn live_command_setup_stops_before_any_provider_write_when_checkout_evidence_is_missing() {
        if !cfg!(target_os = "macos") {
            return;
        }
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().join("checkout");
        let private = directory.path().join("private");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::create_dir_all(&private).unwrap();
        let git = |args: &[&str]| {
            let status = std::process::Command::new("git")
                .current_dir(&root)
                .args(args)
                .status()
                .unwrap();
            assert!(status.success(), "git command failed: {args:?}");
        };
        git(&["init", "-q", "-b", "main"]);
        git(&["config", "user.name", "Local CLI fixture"]);
        git(&["config", "user.email", "local-cli@example.invalid"]);
        std::fs::write(root.join("README.md"), "local command fixture\n").unwrap();
        git(&["add", "README.md"]);
        git(&["commit", "-q", "-m", "fixture"]);

        let policy = crate::factory::Policy {
            project: "brados".into(),
            limit: 1,
            aging: 1,
            runners: std::collections::BTreeMap::new(),
            paths: std::collections::BTreeSet::new(),
            resources: std::collections::BTreeSet::new(),
            planner: crate::factory::Spec {
                key: "planner".into(),
                kind: crate::factory::Kind::Planning,
                objective: "plan".into(),
                evidence: "plan evidence".into(),
                deps: std::collections::BTreeSet::new(),
                resources: std::collections::BTreeSet::new(),
                model: crate::factory::Model::Luna,
                effort: "low".into(),
                rationale: "local CLI fixture".into(),
                runners: vec!["local".into()],
                paths: std::collections::BTreeSet::new(),
                criteria: std::collections::BTreeSet::from(["release".into()]),
                review: None,
            },
            release_count: u32::MAX,
            idle: u64::MAX,
            checks: std::collections::BTreeSet::from(["ci".into()]),
            repair_limit: 1,
        };
        let policy_path = private.join("policy.json");
        std::fs::write(&policy_path, serde_json::to_vec(&policy).unwrap()).unwrap();
        let export_options = private.join("ExportOptions.plist");
        let key_path = private.join("AuthKey_KEY123.p8");
        std::fs::write(&export_options, b"disposable export settings").unwrap();
        std::fs::write(&key_path, b"disposable local signing fixture").unwrap();
        let state_path = private.join("promotion.json");
        let preview = super::super::Preview {
            repository: "carterbs/brad-os".into(),
            sync_pr: 17,
            sync_sha: "a".repeat(40),
            main_sha: "a".repeat(40),
            integration_sha: "b".repeat(40),
            commits: vec!["b".repeat(40)],
            changed_paths: vec!["ios/BradOS/project.yml".into()],
            affected_checks: vec!["Mac simulator QA".into()],
        };
        let (mut store, _) = StateFile::open(&state_path).unwrap();
        store.save(&PromotionState::new(preview)).unwrap();
        drop(store);
        let config_path = private.join("promotion-config.json");
        let config = serde_json::json!({
            "repository": "carterbs/brad-os",
            "root": root,
            "state": state_path,
            "sync_pr": 17,
            "policy": policy_path,
            "build": {
                "export_options": export_options,
                "testflight": {
                    "bundle_id": "com.bradcarter.brad-os",
                    "version": "1.0.0",
                    "initial_build_number": 1,
                    "internal_group": "BradOS Internal",
                    "key_id": "KEY123",
                    "issuer_id": "ISSUER123",
                    "private_key_path": key_path
                }
            }
        });
        std::fs::write(&config_path, serde_json::to_vec(&config).unwrap()).unwrap();
        let config_arg = || vec!["--config".to_owned(), config_path.display().to_string()];
        let mut preview_args = vec!["preview".into()];
        preview_args.extend(config_arg());
        assert!(run_args(preview_args).is_err());
        for command in ["open-pr", "gates", "qa"] {
            let mut args = vec![command.to_owned()];
            args.extend(config_arg());
            assert!(run_args(args).is_err());
        }
        let mut merge_args = vec!["merge".to_owned()];
        merge_args.extend(config_arg());
        merge_args.push("--execute-protected-merge".into());
        assert!(run_args(merge_args).is_err());
        let mut delivery_args = vec!["deliver".to_owned()];
        delivery_args.extend(config_arg());
        delivery_args.push("--execute-internal-testflight".into());
        assert!(run_args(delivery_args).is_err());
    }
}
