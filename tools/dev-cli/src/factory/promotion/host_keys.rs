//! Resolve one role at a time, outside the checkout and only for the subprocess
//! that needs it. Secret Manager stores sealed bytes. The host helper opens them.
use super::testflight::TestFlightConfig;
use base64::{
    engine::general_purpose::{URL_SAFE, URL_SAFE_NO_PAD},
    Engine as _,
};
use serde::Deserialize;
use std::{
    fs,
    io::Write,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Reference {
    id: String,
    secret: String,
    version: std::num::NonZeroU64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Settings {
    project: String,
    gcloud: PathBuf,
    keychain_service: String,
    keychain_account: String,
    context: String,
    signing: Reference,
    testflight: Reference,
}

pub(super) struct Lease {
    pub path: PathBuf,
    pub id: String,
    _cleanup: Option<tempfile::TempDir>,
}

fn private(path: &Path, folder: bool) -> Result<(), String> {
    let m = path
        .symlink_metadata()
        .map_err(|_| "missing private release input")?;
    if !path.is_absolute()
        || m.uid() != rustix::process::geteuid().as_raw()
        || m.mode() & 0o077 != 0
        || if folder {
            !m.is_dir()
        } else {
            !m.is_file() || m.len() == 0 || m.nlink() != 1
        }
    {
        return Err("release input must be private and owner controlled".into());
    }
    Ok(())
}

fn helper(dir: &Path) -> Result<PathBuf, String> {
    Ok(dir
        .parent()
        .ok_or("missing installation root")?
        .join("bin/release-seal"))
}

fn load(c: &TestFlightConfig) -> Result<(&Path, Settings), String> {
    let path = c
        .host_keys
        .as_ref()
        .ok_or("missing host signing configuration")?;
    let dir = path.parent().ok_or("missing private directory")?;
    private(dir, true)?;
    private(path, false)?;
    let v: Settings =
        serde_json::from_slice(&fs::read(path).map_err(|_| "unreadable release settings")?)
            .map_err(|_| "invalid host signing settings")?;
    let name = |s: &str| {
        !s.is_empty()
            && !s.starts_with('-')
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
    };
    let valid = |r: &Reference| {
        name(&r.secret)
            && r.id.len() == 10
            && r.id
                .bytes()
                .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit())
    };
    let executable = |p: &Path| {
        p.is_absolute()
            && p.metadata()
                .is_ok_and(|m| m.is_file() && m.mode() & 0o111 != 0 && m.mode() & 0o022 == 0)
    };
    if !c.private_key_path.as_os_str().is_empty()
        || !valid(&v.signing)
        || !valid(&v.testflight)
        || v.signing.id == v.testflight.id
        || v.signing.secret == v.testflight.secret
        || v.testflight.id != c.key_id
        || !name(&v.project)
        || [&v.keychain_account, &v.keychain_service, &v.context]
            .iter()
            .any(|s| s.trim().is_empty() || s.chars().any(char::is_control))
        || !executable(&v.gcloud)
        || !executable(&helper(dir)?)
    {
        return Err("invalid or ambiguous host release references".into());
    }
    Ok((dir, v))
}

pub(super) fn validate(c: &TestFlightConfig) -> Result<(), String> {
    if c.host_keys.is_some() {
        load(c)?;
    } else if !c.private_key_path.is_file()
        || c.private_key_path.file_name().and_then(|s| s.to_str())
            != Some(format!("AuthKey_{}.p8", c.key_id).as_str())
        || c.private_key_path.to_str().is_none()
    {
        return Err("invalid local App Store Connect key".into());
    }
    Ok(())
}

#[cfg(any(test, target_os = "macos"))]
pub(super) fn signing(c: &TestFlightConfig) -> Result<Option<Lease>, String> {
    c.host_keys.as_ref().map(|_| acquire(c, true)).transpose()
}

pub(super) fn upload(c: &TestFlightConfig) -> Result<Lease, String> {
    if c.host_keys.is_some() {
        return acquire(c, false);
    }
    validate(c)?;
    Ok(Lease {
        path: c.private_key_path.clone(),
        id: c.key_id.clone(),
        _cleanup: None,
    })
}

fn acquire(c: &TestFlightConfig, signing: bool) -> Result<Lease, String> {
    let (dir, v) = load(c)?;
    let (role, key) = if signing {
        ("signing", v.signing)
    } else {
        ("testflight", v.testflight)
    };
    let search = std::env::join_paths([
        v.gcloud.parent().ok_or("missing client directory")?,
        Path::new("/usr/bin"),
        Path::new("/bin"),
    ])
    .map_err(|_| "invalid client directory")?;
    let response = Command::new(v.gcloud)
        .current_dir(dir)
        .env_clear()
        .env("HOME", std::env::var_os("HOME").ok_or("missing host home")?)
        .env("PATH", search)
        .env("CLOUDSDK_CORE_DISABLE_FILE_LOGGING", "true")
        .env("CLOUDSDK_CORE_DISABLE_PROMPTS", "true")
        .args([
            "--quiet",
            &format!("--project={}", v.project),
            "secrets",
            "versions",
            "access",
            &key.version.to_string(),
            &format!("--secret={}", key.secret),
            "--format=get(payload.data)",
        ])
        .stdin(Stdio::null())
        .output()
        .map_err(|_| "cannot start Secret Manager client")?;
    if !response.status.success() {
        return Err("host secret access denied".into());
    }
    let payload = response.stdout.trim_ascii();
    let sealed = URL_SAFE
        .decode(payload)
        .or_else(|_| URL_SAFE_NO_PAD.decode(payload))
        .map_err(|_| "invalid sealed release payload")?;
    if sealed.is_empty() || sealed.len() > 2048 {
        return Err("invalid sealed release payload size".into());
    }
    let tmp = tempfile::Builder::new()
        .prefix("apple-")
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir_in(dir)
        .map_err(|_| "cannot create private key directory")?;
    let mut child = Command::new(helper(dir)?)
        .current_dir(dir)
        .env_clear()
        .env("RELEASE_KEYCHAIN_SERVICE", v.keychain_service)
        .env("RELEASE_KEYCHAIN_ACCOUNT", v.keychain_account)
        .env("RELEASE_KEY_CONTEXT", v.context)
        .args(["open", role, &key.id])
        .arg(tmp.path())
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "cannot start host key helper")?;
    let sent = child
        .stdin
        .take()
        .is_some_and(|mut stdin| stdin.write_all(&sealed).is_ok());
    if !child.wait().is_ok_and(|s| s.success()) || !sent {
        return Err("host Keychain or sealed payload unavailable".into());
    }
    let path = tmp.path().join(format!("AuthKey_{}.p8", key.id));
    private(&path, false)?;
    Ok(Lease {
        path,
        id: key.id,
        _cleanup: Some(tmp),
    })
}

#[cfg(test)]
#[path = "host_keys_tests.rs"]
pub(super) mod tests;
