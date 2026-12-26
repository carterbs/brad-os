//! Verify the approved Xcode kit before generating or building the project.
//! SwiftPM checkout names preserve repository casing in workspace-state.json.
use super::*;
use serde_json::Value;
use std::{collections::BTreeMap, path::Component};

pub(super) fn verify(root: &Path, pins: &[u8]) -> io::Result<String> {
    let lock: Value = serde_json::from_slice(pins)?;
    let state: Value =
        serde_json::from_reader(File::open(root.join("workspace-state.json")).map_err(|e| {
            Error::new(
                e.kind(),
                "missing or unreadable SourcePackages/workspace-state.json",
            )
        })?)?;
    let pins = entries(&lock["pins"])?;
    let dependencies = entries(&state["object"]["dependencies"])?;
    let artifacts = entries(&state["object"]["artifacts"])?;
    let mut checkouts = BTreeMap::new();
    for dependency in dependencies {
        let identity = field(&dependency["packageRef"]["identity"])?;
        require(
            checkouts.insert(identity, dependency).is_none(),
            "duplicate SwiftPM checkout in offline kit",
        )?;
    }
    let root = root.canonicalize()?;
    for pin in pins {
        let identity = field(&pin["identity"])?;
        let revision = field(&pin["state"]["revision"])?;
        let dependency = checkouts.remove(identity).ok_or_else(|| {
            Error::other(format!(
                "missing pinned SwiftPM checkout {identity} ({revision})"
            ))
        })?;
        if field(&dependency["state"]["checkoutState"]["revision"])? != revision {
            return Err(Error::other(format!(
                "SwiftPM workspace revision mismatch for {identity} (expected {revision})"
            )));
        }
        let name = field(&dependency["subpath"])?;
        let mut path = Path::new(name).components();
        require(
            matches!(path.next(), Some(Component::Normal(_))) && path.next().is_none(),
            "invalid SwiftPM checkout path",
        )?;
        let dir = root.join("checkouts").join(name);
        if !verify_checkout(&root, &dir, revision)? {
            return Err(Error::other(format!(
                "missing or wrong pinned SwiftPM checkout {identity} ({revision})"
            )));
        }
    }
    require(
        checkouts.is_empty(),
        "offline kit has unpinned SwiftPM checkouts",
    )?;
    for artifact in artifacts {
        let target = field(&artifact["targetName"])?;
        let path = Path::new(field(&artifact["path"])?);
        let file = match path.extension().and_then(|ext| ext.to_str()) {
            Some("xcframework") => "Info.plist",
            Some("artifactbundle") => "info.json",
            _ => {
                return Err(Error::other(format!(
                    "unrecognized SwiftPM binary artifact {target}"
                )))
            }
        };
        if !path
            .canonicalize()
            .is_ok_and(|p| p.starts_with(root.join("artifacts")))
            || !path.join(file).is_file()
        {
            return Err(Error::other(format!(
                "missing or misplaced SwiftPM binary artifact {target}"
            )));
        }
    }
    Ok(format!(
        "Offline SwiftPM kit verified: {} pinned checkouts, {} binary artifacts",
        pins.len(),
        artifacts.len()
    ))
}

fn entries(value: &Value) -> io::Result<&[Value]> {
    value
        .as_array()
        .map(Vec::as_slice)
        .ok_or(Error::other("invalid SwiftPM kit inventory"))
}

fn field(value: &Value) -> io::Result<&str> {
    value
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or(Error::other("invalid SwiftPM kit inventory field"))
}

fn verify_checkout(root: &Path, dir: &Path, revision: &str) -> io::Result<bool> {
    if dir.canonicalize().as_deref().ok() != Some(dir)
        || !dir
            .join(".git")
            .symlink_metadata()
            .is_ok_and(|m| m.is_dir())
        || !dir.join("Package.swift").is_file()
    {
        return Ok(false);
    }
    // The sealed kit uses local Git alternates under its own repository cache.
    match fs::read_to_string(dir.join(".git/objects/info/alternates")) {
        Ok(paths) => {
            for path in paths.lines() {
                if !Path::new(path)
                    .canonicalize()
                    .is_ok_and(|p| p.starts_with(root.join("repositories")))
                {
                    return Ok(false);
                }
            }
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => (),
        Err(e) => return Err(e),
    }
    Ok(output(
        checkout::pinned_git(dir)
            .env("GIT_NO_LAZY_FETCH", "1")
            .args(["rev-parse", "--verify", "HEAD^{commit}"]),
    )
    .is_ok_and(|head| head == format!("{revision}\n").as_bytes()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inventory_requires_the_exact_checkout_and_contained_binary_artifact() {
        let (_tmp, job) = synthetic_warm::fixture();
        let root = job.join("fixture/SourcePackages");
        let pins = fs::read(job.join("share/kit/Package.resolved")).unwrap();
        let state = root.join("workspace-state.json");
        let raw = fs::read(&state).unwrap();
        let inventory = || verify(&root, &pins);
        let err = || inventory().unwrap_err().to_string();
        fs::remove_file(&state).unwrap();
        assert!(err().contains("workspace-state.json"));
        fs::write(&state, &raw).unwrap();
        assert!(inventory().is_ok());

        let mut data: Value = serde_json::from_slice(&raw).unwrap();
        let set = |v: &Value| fs::write(&state, serde_json::to_vec(v).unwrap()).unwrap();
        let dependency = data["object"]["dependencies"][0].clone();
        data["object"]["dependencies"][0]["state"]["checkoutState"]["revision"] = "wrong".into();
        set(&data);
        assert!(err().contains("workspace revision mismatch"));
        data["object"]["dependencies"][0]["subpath"] = "../../outside".into();
        data["object"]["dependencies"][0]["state"] = dependency["state"].clone();
        set(&data);
        assert!(err().contains("invalid SwiftPM checkout path"));
        data["object"]["dependencies"] = serde_json::json!([dependency, dependency]);
        set(&data);
        assert!(err().contains("duplicate SwiftPM checkout"));
        data["object"]["dependencies"] = serde_json::json!([]);
        set(&data);
        assert!(err().contains("missing pinned SwiftPM checkout"));

        data["object"]["dependencies"] = serde_json::json!([dependency]);
        let artifact = root.join("artifacts/fixture/Fixture.xcframework");
        data["object"]["artifacts"] =
            serde_json::json!([{"targetName":"Fixture", "path":artifact}]);
        set(&data);
        assert!(err().contains("missing or misplaced SwiftPM binary artifact Fixture"));
        fs::create_dir_all(&artifact).unwrap();
        fs::write(artifact.join("Info.plist"), "fixture").unwrap();
        assert!(inventory().unwrap().contains("1 binary artifacts"));

        let alternate = root.join("checkouts/firebase-ios-sdk/.git/objects/info/alternates");
        fs::write(&alternate, format!("{}\n", job.display())).unwrap();
        assert!(err().contains("missing or wrong pinned SwiftPM checkout"));
        fs::remove_file(alternate).unwrap();
        let checkout = root.join("checkouts/firebase-ios-sdk");
        output(checkout::pinned_git(&checkout).args([
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "-c",
            "commit.gpgSign=false",
            "commit",
            "--allow-empty",
            "-qm",
            "Different HEAD",
        ]))
        .unwrap();
        assert!(err().contains("missing or wrong pinned SwiftPM checkout"));
    }
}
