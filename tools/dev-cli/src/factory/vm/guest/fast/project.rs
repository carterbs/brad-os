//! Select the native graph only for recognized inputs. Unknown projects
//! keep their normal SwiftPM build. A failed verification or build is fatal.
use super::*;
use serde_json::Value;
const SPEC: &str = "ios/BradOS/project.yml";
const PROJECT_SHA: &str = "0e12e3357197e46637167bc6f0c4ed926a6c0a31d895e07e67ca173ca252503a";
const CORE_SHA: &str = "f44d61949a4fd57f24bf71491fc03a7eb15a74857626ac1ab365391eb441fb85";
const PINS_SHA: &str = "37a2eda3f9b34227092ec0273761e0f0de558f1e23a721225477bb66bbed9710";
const RULES_SHA: &str = "bfe15b4b62d1e27199014ac3a25ab78786c8b05e4620c12f7b031094d37a2702";
const INPUTS: [(&str, &str); 6] = [
    (
        "firebase-ios-sdk",
        "bc285a386dba97e4ce6f90f23a5af8de03928e2ca74807dc7d19a4fdc6c71237",
    ),
    (
        "app-check",
        "c15dbbe22119497616f849ff3b56815d4141868b3ca9049fcda2771ff6ba79ec",
    ),
    (
        "opentelemetry-swift-core",
        "ce5a1ed01efa3e6d1a31e6eaa93bbeb856a6678e75205b7ef20ca6b9885940f6",
    ),
    (
        "GoogleUtilities",
        "ebfc88266018a5fdccfceff934d7ef96e5ee227198b65d25f0e5aa91797e2b13",
    ),
    (
        "promises",
        "c8a4df6214a14c7e161a1ad9343c65405b1b789e4a531622e215debf981fb144",
    ),
    (
        "SwiftLintPlugins",
        "a07a8ddb06782846d5183e027986a15db4c2d9923d7210566ce22c4be2245b4e",
    ),
];

fn supported(root: &Path) -> io::Result<bool> {
    for (path, sha) in [
        (SPEC, PROJECT_SHA),
        (LOCK, PINS_SHA),
        ("ios/BradOS/BradOSCore/Package.swift", CORE_SHA),
        ("ios/BradOS/.swiftlint.yml", RULES_SHA),
    ] {
        let file = root.join(path);
        if !file.try_exists()?
            || !file.symlink_metadata()?.is_file()
            || hex(&fs::read(file)?) != sha
        {
            return Ok(false);
        }
    }
    // Never patch or replace source files in a worker's archive. Older
    // revisions may have the same manifests but require the SDK at runtime.
    for name in [
        "DebugTracing",
        "DebugTelemetry",
        "DebugLogExporter",
        "DebugSpanExporter",
    ] {
        let file = root.join(format!("ios/BradOS/BradOS/Debug/{name}.swift"));
        if !file.try_exists()? || !fs::read_to_string(file)?.contains("BRAD_OS_FACTORY_OTLP") {
            return Ok(false);
        }
    }
    Ok(true)
}

fn checkout(root: &Path, pins: &[Value], name: &str, digest: &str) -> io::Result<()> {
    let dir = root.join("SourcePackages/checkouts").join(name);
    let file = dir.join("Package.swift");
    require(
        dir.symlink_metadata()?.is_dir()
            && file.symlink_metadata()?.is_file()
            && hex(&fs::read(file)?) == digest,
        "unrecognized dependency manifest",
    )?;
    let rev = pins
        .iter()
        .find(|v| v["identity"] == name.to_ascii_lowercase())
        .and_then(|v| v["state"]["revision"].as_str())
        .ok_or(Error::other("missing dependency pin"))?;
    let git = |args: &[&str]| output(cmd("git", args).current_dir(&dir));
    require(
        git(&["rev-parse", "HEAD"])? == format!("{rev}\n").as_bytes()
            && git(&["status", "--porcelain"])?.is_empty(),
        "invalid offline package checkout",
    )
}

fn checkouts(root: &Path) -> io::Result<()> {
    let lock: Value = serde_json::from_slice(&fs::read(root.join(LOCK))?)?;
    let pins = lock["pins"]
        .as_array()
        .ok_or(Error::other("invalid pins"))?;
    std::thread::scope(|scope| {
        let mut jobs = Vec::new();
        for (name, digest) in INPUTS {
            jobs.push(
                std::thread::Builder::new()
                    .spawn_scoped(scope, move || checkout(root, pins, name, digest))?,
            );
        }
        for job in jobs {
            job.join()
                .map_err(|_| Error::other("checkout validation interrupted"))??;
        }
        Ok(())
    })
}

pub(super) fn install() -> io::Result<bool> {
    let root = std::env::current_dir()?;
    if !supported(&root)? {
        return Ok(false);
    }
    checkouts(&root)?;
    let graph = graph::Graph::pinned()?;
    let tool = root.join("bin/xcodegen");
    let xcodegen = |args: &[&str]| {
        let mut tool = Command::new(&tool);
        tool.args(args).current_dir("ios/BradOS");
        tool
    };
    let mut spec: Value = serde_json::from_slice(&output(&mut xcodegen(&[
        "dump", "--type", "json", "--no-env",
    ]))?)?;
    let symbols = lint::install(&mut spec)?;
    graph.apply(&mut spec, symbols)?;
    let mut generated = File::create_new("ios/BradOS/factory.yml")?;
    serde_json::to_writer(&mut generated, &spec)?;
    drop(generated);
    // Prevent package resolution from moving the offline checkouts or
    // pruning the lint tool. Only the disposable guest copy is affected.
    fs::create_dir("FactoryPackages")?;
    fs::rename(LOCK, "FactoryPackages/verified-pins.json")?;
    logged(xcodegen(&["generate", "--spec", "factory.yml"]), false)?;
    widget::install(&graph)?;
    Ok(true)
}

pub(super) fn verify() -> io::Result<()> {
    let phone = Path::new("dd/Build/Products/Debug-iphonesimulator/Brad OS.app");
    let watch = phone.join("Watch/Brad OS Watch.app");
    for bundle in [phone, watch.as_path()] {
        output(cmd("/usr/bin/codesign", &["--verify", "--deep"]).arg(bundle))?;
    }
    require(phone.join("Assets.car").is_file(), "missing phone catalog")?;
    widget::verify()?;
    graph::Graph::pinned()?.privacy(phone)?;
    lint::verify()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn other_inputs_keep_the_regular_project() {
        let dir = tempfile::tempdir().unwrap();
        assert!(!supported(dir.path()).unwrap());
        let spec = dir.path().join(SPEC);
        fs::create_dir_all(spec.parent().unwrap()).unwrap();
        fs::write(spec, b"different").unwrap();
        assert!(!supported(dir.path()).unwrap());
    }
    #[test]
    fn manifest_and_pin_must_match() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("SourcePackages/checkouts/abc");
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("Package.swift"), "swift").unwrap();
        assert!(checkout(tmp.path(), &[], "abc", "wrong").is_err());
        assert!(checkout(tmp.path(), &[], "abc", &hex(b"swift")).is_err());
    }
}
