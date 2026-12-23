//! Same-turn optimization for worker observations only. The worker controls
//! both the files and its lease, so no host decision may trust these receipts.
use super::*;

pub(super) fn passed(core: &str, journey: &str) -> bool {
    // A failed journey is useful only if the guest got past the core command.
    let first = journey.lines().next().unwrap_or("");
    let reached_ui = first == "journey result Ok(())"
        || (first.starts_with("journey result Err(")
            && (first.contains("UI tests:")
                || first.contains("BradOSTests")
                || first.contains("export UI attachments:")));
    reached_ui && regex::Regex::new(r"^✔ Test run with [1-9][0-9]* tests? in [1-9][0-9]* suites? passed after [0-9.]+ seconds?\.$")
        .unwrap()
        .is_match(core.lines().last().unwrap_or(""))
}

// The lease never goes to disk. Bind the result to the original source.txt
// (tree, journey and full core archive), exact logs, lease and runner recipe.
fn receipt(lease: &str, source: &str, core: &str, journey: &str) -> String {
    let mut digest = Sha256::new();
    digest.update(b"factory-vm/core/v1");
    digest.update(include_bytes!("guest.rs"));
    for item in [lease, source, core, journey] {
        digest.update(Sha256::digest(item.as_bytes()));
    }
    format!("{:x}", digest.finalize())
}

pub(super) fn record(dir: &Path, lease: &str, source: &str, evidence: &Evidence) -> io::Result<()> {
    if let Some(core) = evidence
        .core
        .as_deref()
        .filter(|core| passed(core, &evidence.log))
    {
        fs::write(
            dir.join("core.receipt"),
            receipt(lease, source, core, &evidence.log),
        )?;
        println!("BradOSCore passed. For a journey-only repair in this turn append --reuse-core {} after --brados-core. Use a fresh core run for workout completion counts.",dir.display());
    }
    Ok(())
}

pub(super) struct Retained {
    pub(super) core: String,
    pub(super) source: String,
}

pub(super) fn load(dir: &Path, lease: &str, tree: &str, archive: &str) -> io::Result<Retained> {
    let source = fs::read_to_string(dir.join("source.txt"))?;
    let core = fs::read_to_string(dir.join("core.log"))?;
    let journey = fs::read_to_string(dir.join("journey.log"))?;
    let lines: Vec<_> = source.lines().collect();
    require(
        lines.len() == 3 && lines[0] == tree && lines[2] == archive,
        "staged tree or core inputs changed",
    )?;
    require(
        passed(&core, &journey)
            && fs::read_to_string(dir.join("core.receipt"))?
                == receipt(lease, &source, &core, &journey),
        "core evidence, runner or lease changed",
    )?;
    Ok(Retained { core, source })
}

#[cfg(test)]
mod tests {
    use super::*;

    pub(super) const LOG: &str =
        "✔ Test run with 476 tests in 64 suites passed after 0.429 seconds.\n";
    pub(super) const UI_ERROR: &str =
        "journey result Err(Custom { kind: Other, error: \"UI tests: exit status: 65\" })\n";

    #[test]
    fn only_verified_core_runs_survive_ui_failures() {
        assert!(passed(LOG, UI_ERROR));
        assert!(passed(LOG, "journey result Ok(())\n"));
        assert!(passed(
            LOG,
            &UI_ERROR.replace("UI tests:", "BradOSTests command failed")
        ));
        for invalid in [
            "",
            "done",
            "Test run with 0 tests passed",
            &LOG.replace("476", "0"),
            &LOG.replace("passed", "failed"),
            &format!("{LOG}abort"),
        ] {
            assert!(!passed(invalid, UI_ERROR));
        }
        assert!(!passed(
            LOG,
            "journey result Err(BradOSCore tests failed)\nUI tests:"
        ));
        assert!(!passed(LOG, ""));
    }
}

#[test]
fn receipt_covers_the_full_inputs_lease_and_original_logs() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let source = "tree\njourney\narchive\n";
    let evidence = Evidence {
        bundles: vec![],
        captures: [0, 0],
        products: None,
        passed: false,
        log: tests::UI_ERROR.into(),
        images: vec![],
        core: Some(tests::LOG.into()),
    };
    let load_valid = || load(dir, "secret", "tree", "archive");
    assert!(load_valid().is_err());
    fs::write(dir.join("source.txt"), source).unwrap();
    fs::write(dir.join("core.log"), tests::LOG).unwrap();
    fs::write(dir.join("journey.log"), tests::UI_ERROR).unwrap();
    assert!(load_valid().is_err());
    record(dir, "secret", source, &evidence).unwrap();
    let retained = load_valid().unwrap();
    assert_eq!(retained.source, source);
    assert_eq!(retained.core, tests::LOG);
    assert!(!fs::read_to_string(dir.join("core.receipt"))
        .unwrap()
        .contains("secret"));
    assert!(load(dir, "other", "tree", "archive").is_err());
    assert!(load(dir, "secret", "unrelated", "archive").is_err());
    assert!(load(dir, "secret", "tree", "other").is_err());
    for file in ["source.txt", "core.log", "journey.log", "core.receipt"] {
        let path = dir.join(file);
        let original = fs::read_to_string(&path).unwrap();
        fs::write(&path, original.replace("journey", "modified") + " ").unwrap();
        assert!(load_valid().is_err());
        fs::write(path, original).unwrap();
    }
}
