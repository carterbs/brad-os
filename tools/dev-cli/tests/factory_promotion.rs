use serde_json::Value;
use std::process::Command;

fn simulate() -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_factory-promotion"))
        .arg("simulate")
        .output()
        .expect("factory-promotion binary starts");
    assert!(
        output.status.success(),
        "simulation failed with exit {}",
        output.status
    );
    serde_json::from_slice(&output.stdout).expect("simulation emits evidence JSON")
}

#[test]
fn disposable_entrypoint_proves_gates_drift_and_uncertain_write_reconciliation() {
    let evidence = simulate();
    assert_eq!(evidence["verified_sync_pr"], 17);
    assert_eq!(evidence["failed_check_blocked_merge"], true);
    assert_eq!(evidence["failed_check_blocked_upload"], true);
    assert_eq!(evidence["stale_review_blocked_merge"], true);
    assert_eq!(evidence["source_drift_forced_new_review"], true);
    assert_eq!(evidence["candidate_qa_passed"], true);
    assert_eq!(evidence["uncertain_upload_absence_blocked"], true);
    assert_eq!(evidence["uncertain_group_assignment_blocked"], true);
    assert_ne!(evidence["reviewed_main_sha"], "");
    assert_ne!(
        evidence["reviewed_main_sha"],
        evidence["reviewed_integration_sha"]
    );
    assert_eq!(
        evidence["integration_only_commits"]
            .as_array()
            .unwrap()
            .len(),
        3
    );
    assert!(evidence["changed_paths"]
        .as_array()
        .unwrap()
        .iter()
        .any(|path| path == "drift.txt"));
    assert!(evidence["observed_merge_sha"].as_str().unwrap().len() == 40);
    assert!(evidence["build_identity"].as_str().unwrap().contains("42"));
    assert!(evidence["tester_access_receipt"]
        .as_str()
        .unwrap()
        .contains("internal group"));
    assert_eq!(
        evidence["external_write_attempts"]["promotion_pr_create"],
        1
    );
    assert_eq!(evidence["external_write_attempts"]["promotion_merge"], 1);
    assert_eq!(evidence["external_write_attempts"]["testflight_upload"], 1);
    assert_eq!(
        evidence["external_write_attempts"]["testflight_group_assignment"],
        1
    );
}

#[test]
fn simulation_is_offline_and_does_not_need_live_provider_configuration() {
    let binary = env!("CARGO_BIN_EXE_factory-promotion");
    let help = Command::new(binary)
        .arg("--help")
        .output()
        .expect("help command starts");
    assert!(help.status.success());
    let help_text = String::from_utf8(help.stdout).unwrap();
    assert!(help_text.contains("--execute-protected-merge"));
    assert!(help_text.contains("--execute-internal-testflight"));
    let evidence = simulate();
    assert!(evidence["external_write_attempts"].is_object());
}

#[test]
fn invalid_live_command_fails_closed_at_the_trusted_entrypoint() {
    let output = Command::new(env!("CARGO_BIN_EXE_factory-promotion"))
        .arg("invalid-command")
        .output()
        .expect("factory-promotion binary starts");
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("BradOS factory promotion held:"));
}
