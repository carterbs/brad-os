//! Only the disposable Tart executable is simulated here. The worker uses a
//! separate process, the production loopback client and an actual broker lease.
use super::remote::Remote;
use crate::factory::{codex::Binding, vm, Report};
use sha2::{Digest, Sha256};
use std::{fs, path::Path, process::Command};

const JOURNEY: &[u8] = include_bytes!("../../../../tests/fixtures/KeychainJourney.swift");

fn digest(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

// A child process keeps credentials and the staged checkout isolated even
// when several batch tests use different factory instances concurrently.
#[test]
fn worker_client() {
    if std::env::var_os("FACTORY_TEST_JOURNEY").is_some() {
        vm::client(vec!["Journey.swift".into(), "proof".into()]).unwrap();
    }
}

fn client(worker: &Path, credential: &str) -> std::process::Output {
    fs::write(worker.join("Journey.swift"), JOURNEY).unwrap();
    Command::new(std::env::current_exe().unwrap())
        .current_dir(worker)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", worker)
        .env("TMPDIR", worker)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("BRAD_VM_LEASE", credential)
        .env("FACTORY_TEST_JOURNEY", "1")
        .args([
            "--exact",
            "factory::service::batch::native::worker_client",
            "--nocapture",
        ])
        .output()
        .unwrap()
}

fn observe(worker: &Path, result: &std::process::Output) -> Option<(String, String)> {
    if !result.status.success() {
        return None;
    }
    let source = fs::read_to_string(worker.join("proof/source.txt")).ok()?;
    let mut lines = source.lines();
    let tree = lines.next()?;
    let journey = lines.next()?;
    let archive = lines.next()?;
    let staged = Command::new("/usr/bin/git")
        .current_dir(worker)
        .env_clear()
        .env("HOME", worker)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .arg("write-tree")
        .output()
        .ok()?;
    if !staged.status.success()
        || String::from_utf8(staged.stdout).ok()?.trim() != tree
        || journey != digest(JOURNEY)
        || archive.len() != 64
        || lines.next().is_some()
    {
        return None;
    }
    let log = fs::read(worker.join("proof/journey.log")).ok()?;
    let image = fs::read(worker.join("proof/screen-0.png")).ok()?;
    if log != b"guest" || image.len() <= 8 || !image.starts_with(b"\x89PNG\r\n\x1a\n") {
        return None;
    }
    Some((tree.into(),format!(
        "Synthetic guest returned KeychainJourney testSyntheticConnectionSurvivesRelaunch. Journey SHA-256 {journey}, archive {archive}, log {}, screenshot {}",
        digest(&log),digest(&image)
    )))
}

fn provision(root: &Path, id: u64) -> vm::Lease {
    let binding = Binding::new(id, format!("native-{id}"), format!("turn-{id}")).unwrap();
    let Report::Started { session, .. } = binding.started(crate::factory::Model::Luna) else {
        unreachable!()
    };
    vm::integration::synthetic_lease(root, session)
}

pub(super) fn journey(worker: &Path, id: u64) -> (String, String) {
    let lab = tempfile::tempdir().unwrap();
    let root = lab.path().canonicalize().unwrap();
    let lease = provision(&root, id);
    let output = client(worker, lease.credential());
    let proof = observe(worker, &output)
        .expect("successful client, current tree, journey, log and screenshot");
    let operations = fs::read_to_string(root.join("operations")).unwrap();
    assert!(operations.contains("--net-fd=0") && operations.matches(":ro").count() == 2);
    assert!(operations.ends_with("delete factory-qa-1\n"));
    proof
}

#[test]
#[ignore = "runs a synthetic Tart guest and loopback broker"]
fn rejects_failed_revoked_and_stale_journeys() {
    let remote = Remote::new();
    let worker = || remote.checkout(&remote.tip());
    let tmp = tempfile::tempdir().unwrap();
    let lab = tmp.path().canonicalize().unwrap();
    // An earlier turn cannot borrow the replacement turn's authority.
    // Broker budget tests separately inject clock expiry during a guest job.
    let revoked = provision(&lab, 1).credential().to_owned();
    let run = worker();
    let result = client(run.path(), &revoked);
    assert!(!result.status.success() && !run.path().join("proof").exists());
    assert!(String::from_utf8_lossy(&result.stdout).contains("staged tree"));
    assert!(!lab.join("operations").exists());

    let lease = provision(&lab, 2);
    fs::write(lab.join("failed-journey"), "1").unwrap();
    let failed = worker();
    let result = client(failed.path(), lease.credential());
    assert!(observe(failed.path(), &result).is_none());
    assert!(fs::read_to_string(failed.path().join("proof/journey.log"))
        .unwrap()
        .contains("65"));
    fs::remove_file(lab.join("failed-journey")).unwrap();
    let good = worker();
    let result = client(good.path(), lease.credential());
    let (_, receipt) = observe(good.path(), &result).unwrap();
    let saved = fs::read(good.path().join("proof/screen-0.png")).unwrap();
    assert!(receipt.contains(&digest(&saved)));
    let change = good.path().join("ios/BradOS/Fixture.swift");
    fs::write(change, "struct Changed {}").unwrap();
    assert!(Command::new("/usr/bin/git")
        .current_dir(good.path())
        .env_clear()
        .env("HOME", good.path())
        .args(["add", "ios/BradOS/Fixture.swift"])
        .status()
        .unwrap()
        .success());
    assert!(observe(good.path(), &result).is_none());
}
