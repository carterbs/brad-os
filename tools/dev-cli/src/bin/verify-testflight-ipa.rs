//! Inspect the signed export that will actually reach TestFlight.
use serde_json::Value;
use std::{
    env, fs,
    path::{Path, PathBuf},
    process::{Command, ExitCode, Stdio},
};

const USAGE: &str = "Usage: verify-testflight-ipa IPA BUNDLE_ID VERSION BUILD";

fn main() -> ExitCode {
    let args: Vec<_> = env::args_os().skip(1).collect();
    if matches!(args.as_slice(), [flag] if flag == "-h" || flag == "--help") {
        println!("{USAGE}");
        return ExitCode::SUCCESS;
    }

    let [ipa, id, version, build] = args.as_slice() else {
        eprintln!("{USAGE}");
        return ExitCode::from(2);
    };
    let (Some(id), Some(version), Some(build)) = (id.to_str(), version.to_str(), build.to_str())
    else {
        eprintln!("Bundle ID, version, and build must be valid UTF-8");
        return ExitCode::from(2);
    };

    match verify(Path::new(ipa), id, version, build) {
        Ok(()) => {
            println!("Verified signed iPhone and Watch apps for {id} {version} ({build})");
            ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("IPA verification failed: {error}");
            ExitCode::FAILURE
        }
    }
}

fn only_app(dir: &Path) -> Result<PathBuf, String> {
    if !dir.symlink_metadata().is_ok_and(|m| m.is_dir()) {
        return Err("missing app directory".into());
    }
    let mut entries = fs::read_dir(dir)
        .map_err(|_| "missing app directory")?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| "invalid app directory")?;
    entries.retain(|e| e.path().extension().is_some_and(|e| e == "app"));
    let [entry] = entries.as_slice() else {
        return Err("expected exactly one app".into());
    };
    if !entry.file_type().is_ok_and(|m| m.is_dir()) {
        return Err("invalid app bundle".into());
    }
    Ok(entry.path())
}

fn verify_pair(
    phone: &Value,
    watch: &Value,
    id: &str,
    version: &str,
    build: &str,
) -> Result<(), String> {
    if phone["CFBundleIdentifier"] != id
        || watch["CFBundleIdentifier"] != format!("{id}.watchkitapp")
        || watch["WKApplication"] != true
        || watch["WKCompanionAppBundleIdentifier"] != id
        || phone["CFBundleSupportedPlatforms"] != serde_json::json!(["iPhoneOS"])
        || watch["CFBundleSupportedPlatforms"] != serde_json::json!(["WatchOS"])
        || [phone, watch]
            .iter()
            .any(|a| a["CFBundleShortVersionString"] != version || a["CFBundleVersion"] != build)
    {
        return Err("missing or mismatched Brad OS iPhone and Watch apps".into());
    }
    Ok(())
}

fn read_info_plist(path: &Path) -> Result<Value, String> {
    let output = Command::new("/usr/bin/plutil")
        .args(["-convert", "json", "-o", "-"])
        .arg(path)
        .stdin(Stdio::null())
        .output()
        .map_err(|_| "macOS plutil is required to read Info.plist")?;
    if !output.status.success() {
        return Err("cannot read app Info.plist".into());
    }
    serde_json::from_slice(&output.stdout).map_err(|_| "invalid app Info.plist".into())
}

fn signed_info(app: &Path) -> Result<Value, String> {
    let info = read_info_plist(&app.join("Info.plist"))?;
    if info["CFBundleIcons"]["CFBundlePrimaryIcon"]["CFBundleIconName"] != "AppIcon"
        || !app.join("Assets.car").is_file()
    {
        return Err("missing release app icon".into());
    }
    if !Command::new("/usr/bin/codesign")
        .args(["--verify", "--strict", "--deep"])
        .arg(app)
        .output()
        .is_ok_and(|o| o.status.success())
    {
        return Err("invalid release app signature".into());
    }
    Ok(info)
}

fn verify(ipa: &Path, id: &str, version: &str, build: &str) -> Result<(), String> {
    if !ipa.symlink_metadata().is_ok_and(|m| m.is_file()) {
        return Err("missing signed release package".into());
    }
    let tmp = tempfile::tempdir().map_err(|_| "missing private extraction directory")?;
    if !Command::new("/usr/bin/ditto")
        .args(["-x", "-k"])
        .arg(ipa)
        .arg(tmp.path())
        .output()
        .is_ok_and(|o| o.status.success())
    {
        return Err("cannot inspect exported IPA".into());
    }
    let phone = only_app(&tmp.path().join("Payload"))?;
    let watch = only_app(&phone.join("Watch"))?;
    verify_pair(
        &signed_info(&phone)?,
        &signed_info(&watch)?,
        id,
        version,
        build,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn reject_missing_or_stale_companion() {
        let p = json!({"CFBundleIdentifier":"org.example.app","CFBundleVersion":"3","CFBundleShortVersionString":"1.0.0","CFBundleSupportedPlatforms":["iPhoneOS"]});
        let w = json!({"CFBundleIdentifier":"org.example.app.watchkitapp","WKApplication":true,"WKCompanionAppBundleIdentifier":"org.example.app","CFBundleVersion":"3","CFBundleShortVersionString":"1.0.0","CFBundleSupportedPlatforms":["WatchOS"]});
        let check = |p: &Value, w: &Value| verify_pair(p, w, "org.example.app", "1.0.0", "3");
        check(&p, &w).unwrap();
        assert!(check(&p, &Value::Null).is_err());
        for field in [
            "CFBundleIdentifier",
            "WKApplication",
            "WKCompanionAppBundleIdentifier",
            "CFBundleShortVersionString",
            "CFBundleVersion",
            "CFBundleSupportedPlatforms",
        ] {
            let mut bad = w.clone();
            bad[field] = json!("other");
            assert!(check(&p, &bad).is_err(), "{field}");
            let mut phone = p.clone();
            phone[field] = json!("bad");
            if p.get(field).is_some() {
                assert!(check(&phone, &w).is_err())
            }
        }
    }
    #[test]
    fn require_exactly_one_embedded_app() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        assert!(only_app(root).is_err());
        fs::create_dir(root.join("Brad OS.app")).unwrap();
        assert_eq!(only_app(root).unwrap(), root.join("Brad OS.app"));
        fs::create_dir(root.join("wrong.app")).unwrap();
        assert!(only_app(root).is_err());
    }
}

#[test]
fn missing_and_invalid_archives_fail_before_upload() {
    let tmp = tempfile::tempdir().unwrap();
    let file = tmp.path().join("wrong.ipa");
    assert!(verify(&file, "org.example.app", "1", "2")
        .unwrap_err()
        .contains("missing"));
    fs::write(&file, b"invalid").unwrap();
    assert!(verify(&file, "org.example.app", "1", "2")
        .unwrap_err()
        .contains("inspect"));
}

#[cfg(all(test, target_os = "macos"))]
#[test]
fn unsigned_fixture_is_rejected_even_with_both_bundles() {
    let tmp = tempfile::tempdir().unwrap();
    let payload = tmp.path().join("Payload");
    let phone = payload.join("Phone.app");
    let watch = phone.join("Watch/Companion.app");
    fs::create_dir_all(&watch).unwrap();
    for app in [&phone, &watch] {
        fs::write(app.join("Info.plist"),br#"<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIcons</key><dict><key>CFBundlePrimaryIcon</key><dict><key>CFBundleIconName</key><string>AppIcon</string></dict></dict></dict></plist>"#).unwrap();
        assert!(signed_info(app).unwrap_err().contains("icon"));
        fs::write(app.join("Assets.car"), b"fixture").unwrap();
    }
    let ipa = tmp.path().join("fixture.ipa");
    assert!(Command::new("/usr/bin/ditto")
        .args(["-c", "-k", "--keepParent"])
        .arg(&payload)
        .arg(&ipa)
        .status()
        .unwrap()
        .success());
    assert!(verify(&ipa, "org.example.app", "1.0", "1")
        .unwrap_err()
        .contains("signature"));
}
