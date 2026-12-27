//! Operator-controlled pool admission. Workers cannot write the host receipt.
use super::*;
use std::os::unix::fs::MetadataExt;
const FIXTURE: &[u8] = include_bytes!("../../../tests/fixtures/KeychainJourney.swift");
pub(super) const INPUTS: [&str; 8] = [
    "kit/factory-vm",
    "kit/kit.tar",
    "kit/Package.resolved",
    "kit/package-lock.json",
    "vms/vms/factory-base/config.json",
    "vms/vms/factory-base/disk.img",
    "vms/vms/factory-base/nvram.bin",
    "tart.app/Contents/MacOS/tart",
];

pub(super) fn version(root: &Path) -> io::Result<String> {
    // The immutable image is 140 GB. Identify replacements and in-place writes
    // by filesystem identity and modification time, without hashing it per claim.
    let mut digest = Sha256::new();
    digest.update(FIXTURE);
    digest.update(include_bytes!("mod.rs"));
    digest.update(include_bytes!("host.rs"));
    digest.update(include_bytes!("host/handoff.rs"));
    digest.update(include_bytes!("broker.rs"));
    digest.update(include_bytes!("batch.rs"));
    digest.update(include_bytes!("batch/client.rs"));
    digest.update(include_bytes!("relay.rs"));
    digest.update(include_bytes!("checkout.rs"));
    digest.update(include_bytes!("registration.rs"));
    digest.update(include_bytes!("usage.rs"));
    digest.update(include_bytes!("explore.rs"));
    digest.update(explore::SOURCE);
    digest.update(include_bytes!("explore/telemetry.rs"));
    digest.update(include_bytes!("explore/mcp.rs"));
    digest.update(include_bytes!("fixture.rs"));
    digest.update(include_bytes!("guest.rs"));
    digest.update(include_bytes!("guest/offline.rs"));
    digest.update(include_bytes!("native.rs"));
    digest.update(include_bytes!("guest/batched.rs"));
    digest.update(include_bytes!("guest/fast.rs"));
    digest.update(include_bytes!("guest/meals.rs"));
    digest.update(include_bytes!("guest/watch.rs"));
    digest.update(include_bytes!("supervisor.rs"));
    digest.update(include_bytes!("supervisor/candidate.rs"));
    digest.update(include_bytes!("proof.rs"));
    digest.update(include_bytes!("proof/batch.rs"));
    digest.update(include_bytes!("guest/warm.rs"));
    for input in INPUTS {
        let m = root.join(input).symlink_metadata()?;
        require(m.is_file(), "invalid QA input")?;
        for field in [
            m.dev(),
            m.ino(),
            m.len(),
            m.mtime() as u64,
            m.mtime_nsec() as u64,
        ] {
            digest.update(field.to_be_bytes());
        }
    }
    Ok(format!("{:x}", digest.finalize()))
}
pub(crate) fn qualified(root: &Path) -> bool {
    version(root).is_ok_and(|v| fs::read_to_string(root.join("qualified")).is_ok_and(|r| r == v))
}
#[cfg(test)]
pub(super) fn record(root: &Path, work: &Path, before: &str) -> io::Result<()> {
    let proof = work.join("proof");
    let log = fs::read_to_string(proof.join("journey.log"))?;
    let source = fs::read_to_string(proof.join("source.txt"))?;
    require(
        before == version(root)?
            && source.lines().nth(1) == Some(hex(FIXTURE).as_str())
            && log.contains("KeychainJourney testSyntheticConnectionSurvivesRelaunch]' passed")
            && log.contains("connection-after-relaunch")
            && proof.join("screen-1.png").is_file(),
        "unqualified guest",
    )?;
    let mut temp = tempfile::NamedTempFile::new_in(root)?;
    temp.write_all(before.as_bytes())?;
    temp.persist(root.join("qualified"))?;
    Ok(())
}
#[test]
fn changed_pool_or_unrelated_journey_cannot_qualify() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    assert!(!qualified(root));
    for p in INPUTS {
        let file = root.join(p);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, "x").unwrap();
    }
    let prior = version(root).unwrap();
    let proof = root.join("proof");
    fs::create_dir(&proof).unwrap();
    fs::write(proof.join("screen-1.png"), "png").unwrap();
    fs::write(proof.join("journey.log"),"KeychainJourney testSyntheticConnectionSurvivesRelaunch]' passed connection-after-relaunch").unwrap();
    fs::write(proof.join("source.txt"), "tree\nwrong").unwrap();
    assert!(record(root, root, &prior).is_err());
    fs::write(proof.join("source.txt"), format!("tree\n{}", hex(FIXTURE))).unwrap();
    record(root, root, &prior).unwrap();
    assert!(qualified(root));
    for p in INPUTS {
        let old = version(root).unwrap();
        fs::write(root.join(p), "changed").unwrap();
        assert_ne!(old, version(root).unwrap());
        assert!(!qualified(root));
        assert!(record(root, root, &old).is_err());
    }
}
