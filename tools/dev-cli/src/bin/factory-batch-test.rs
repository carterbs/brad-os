//! Run only on a disposable QA runner. No scheduler database or provider grants.
use dev_cli::{
    factory::{
        hash,
        release_qa::{Candidate, IntegrationResult},
    },
    qa_start, qa_stop,
};
use sha2::{Digest, Sha256};
use std::{env, fs, process::Command};

// Factory QA reserves the private database two ports above its API.
// Both the API and the tests that seed Firestore directly must use that lease.
fn targets(s: &qa_start::state::QaState, id: &str) -> Result<[(String, String); 5], &'static str> {
    if !id.starts_with("factory-batch-") || s.session_id.as_deref() != Some(id) {
        return Err("wrong QA session");
    }
    let port = s.api_port.filter(|v| *v > 0).ok_or("missing API port")?;
    let host = format!(
        "127.0.0.1:{}",
        port.checked_add(2).ok_or("invalid QA port")?
    );
    let project = s
        .project_id
        .clone()
        .filter(|p| !p.is_empty())
        .ok_or("missing project")?;
    Ok([
        (
            "BRAD_IT_API_URL".into(),
            format!("http://127.0.0.1:{port}/api/dev"),
        ),
        ("BRAD_IT_FIRESTORE_HOST".into(), host.clone()),
        ("FIRESTORE_EMULATOR_HOST".into(), host),
        ("BRAD_IT_EMULATOR_PROJECT".into(), project.clone()),
        ("GOOGLE_CLOUD_PROJECT".into(), project),
    ])
}

#[test]
fn exact_session_routes_direct_fixture_writes_to_its_own_database() {
    let id = "factory-batch-a";
    let mut s = qa_start::state::QaState {
        api_port: Some(18280),
        session_id: Some(id.into()),
        project_id: Some("test".into()),
        ..Default::default()
    };
    let values: std::collections::HashMap<_, _> = targets(&s, id).unwrap().into_iter().collect();
    assert_eq!(values["FIRESTORE_EMULATOR_HOST"], "127.0.0.1:18282");
    assert_eq!(
        values["BRAD_IT_FIRESTORE_HOST"],
        values["FIRESTORE_EMULATOR_HOST"]
    );
    assert_eq!(values["GOOGLE_CLOUD_PROJECT"], "test");
    assert!(targets(&s, "factory-batch-b").is_err());
    s.api_port = Some(65535);
    assert!(targets(&s, id).is_err());
    s.api_port = Some(18280);
    s.project_id = None;
    assert!(targets(&s, id).is_err());
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = env::args().skip(1).collect();
    let [manifest, log, receipt] = args.as_slice() else {
        return Err("factory-batch-test MANIFEST NEW_LOG NEW_RECEIPT".into());
    };
    let candidate: Candidate = serde_json::from_reader(fs::File::open(manifest)?)?;
    let clean = || -> Result<(), Box<dyn std::error::Error>> {
        for (args, expected) in [
            (vec!["rev-parse", "HEAD"], candidate.integration.as_str()),
            (vec!["status", "--porcelain"], ""),
        ] {
            let result = Command::new("git").args(args).output()?;
            if !result.status.success() || String::from_utf8(result.stdout)?.trim() != expected {
                return Err("expected clean frozen checkout".into());
            }
        }
        Ok(())
    };
    clean()?;
    let output = fs::File::create_new(log)?;
    let session = format!(
        "factory-batch-{}-{}",
        &hash(&candidate)[..12],
        std::process::id()
    );
    let root = env::current_dir()?;
    let state_root = "/tmp/brad-os-qa";
    let flags = ["--id".to_owned(), session.clone()];
    qa_start::run(
        &[flags[0].clone(), session.clone(), "--no-simulator".into()],
        &root,
        state_root.as_ref(),
    )?;
    let run = || -> Result<(), Box<dyn std::error::Error>> {
        let state = qa_start::state::QaState::from_file(
            &std::path::Path::new(state_root)
                .join("sessions")
                .join(&session)
                .join("state.env"),
        )?;
        let status = Command::new("scripts/factory-worker-test")
            .args(["npm", "run", "test:integration"])
            .envs(targets(&state, &session)?)
            .stdout(output.try_clone()?)
            .stderr(output)
            .status()?;
        if !status.success() {
            return Err("integration tests failed".into());
        }
        clean()
    };
    let result = run();
    let cleanup = qa_stop::run_with_runner(&flags, &root, state_root, &qa_stop::RealCommandRunner)?;
    for message in cleanup.messages {
        eprintln!("{message}");
    }
    result?;
    let proof = IntegrationResult {
        candidate: hash(&candidate),
        log_sha256: format!("{:x}", Sha256::digest(fs::read(log)?)),
        passed: true,
    };
    serde_json::to_writer(fs::File::create_new(receipt)?, &proof)?;
    Ok(())
}
