use super::*;
use serde_json::{json, Value};
use std::os::unix::fs::{symlink, PermissionsExt};

fn write(path: &Path, contents: &str, mode: u32) {
    fs::write(path, contents).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
}

pub(crate) fn fixture(dir: &Path, c: &mut TestFlightConfig) -> Value {
    let private = dir.join("private");
    let bin = dir.join("bin");
    for path in [&private, &bin] {
        fs::create_dir_all(path).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let cloud = bin.join("cloud");
    write(
        &cloud,
        r#"#!/bin/sh
case "$*" in
  "--quiet --project=example-project secrets versions access 37 --secret=archive-example --format=get(payload.data)") printf 'c2lnbg==' ;;
  "--quiet --project=example-project secrets versions access 94 --secret=upload-example --format=get(payload.data)") printf 'c2VuZA' ;;
  *) exit 1 ;;
esac
"#,
        0o700,
    );
    write(
        &bin.join("release-seal"),
        r#"#!/bin/sh
[ "$RELEASE_KEYCHAIN_SERVICE/$RELEASE_KEYCHAIN_ACCOUNT/$RELEASE_KEY_CONTEXT" = "test.service/example/fixture/v1" ] || exit 7
case "$1 $2 $3 $(cat)" in
  "open signing SIGN000001 sign"|"open testflight SEND000001 send") ;;
  *) exit 2 ;;
esac
umask 077
printf 'fixture' > "$4/AuthKey_$3.p8"
"#,
        0o700,
    );
    let value = json!({
        "gcloud": cloud, "project":"example-project",
        "keychain_service":"test.service", "keychain_account":"example", "context":"fixture/v1",
        "signing":{"id":"SIGN000001","secret":"archive-example","version":37},
        "testflight":{"id":"SEND000001","secret":"upload-example","version":94}
    });
    let path = private.join("keys.json");
    write(&path, &value.to_string(), 0o600);
    c.private_key_path.clear();
    c.host_keys = Some(path);
    c.key_id = "SEND000001".into();
    value
}

fn config(dir: &Path) -> (TestFlightConfig, Value) {
    let mut c: TestFlightConfig = serde_json::from_value(json!({
        "version":"1.0","bundle_id":"org.example.app","internal_group":"Internal",
        "app_id":"app","group_id":"group","tester_id":"tester","key_id":"KEY",
        "issuer_id":"issuer","initial_build_number":1
    }))
    .unwrap();
    let value = fixture(dir, &mut c);
    (c, value)
}

#[test]
fn roles_and_versions_are_distinct_and_short_lived() {
    let dir = tempfile::tempdir().unwrap();
    let (c, _) = config(dir.path());
    c.validate().unwrap();
    let sign = signing(&c).unwrap().unwrap();
    let send = upload(&c).unwrap();
    assert_eq!(sign.id, "SIGN000001");
    assert!(sign.path.ends_with("AuthKey_SIGN000001.p8"));
    assert!(send.path.ends_with("AuthKey_SEND000001.p8"));
    assert_eq!(fs::read(&send.path).unwrap(), b"fixture");
    let folder = sign.path.parent().unwrap().to_owned();
    drop(sign);
    assert!(!folder.exists());
    assert!(send.path.is_file());
    drop(send);
    assert_eq!(fs::read_dir(dir.path().join("private")).unwrap().count(), 1);
}

#[test]
fn ambiguous_missing_unprotected_and_malformed_references_are_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let (mut c, v) = config(dir.path());
    let path = c.host_keys.clone().unwrap();
    c.private_key_path = dir.path().join("AuthKey_SEND000001.p8");
    write(&c.private_key_path, "fixture", 0o600);
    assert!(c.validate().is_err());
    assert!(upload(&c).is_err());
    c.private_key_path.clear();
    for (field, bad) in [
        ("/signing/id", "SEND000001"),
        ("/signing/id", "path/../x"),
        ("/testflight/id", "DIFF000001"),
        ("/signing/secret", "upload-example"),
        ("/testflight/secret", "--bad"),
        ("/project", "bad/path"),
        ("/context", ""),
        ("/keychain_service", ""),
        ("/keychain_account", ""),
        ("/gcloud", "relative"),
    ] {
        let mut changed = v.clone();
        *changed.pointer_mut(field).unwrap() = json!(bad);
        write(&path, &changed.to_string(), 0o600);
        assert!(c.validate().is_err(), "{field}");
    }
    for bad in [json!(0), json!("latest")] {
        let mut changed = v.clone();
        changed["signing"]["version"] = bad;
        write(&path, &changed.to_string(), 0o600);
        assert!(c.validate().is_err());
    }
    write(&path, &v.to_string(), 0o644);
    assert!(c.validate().is_err());
    write(&path, &v.to_string(), 0o600);
    fs::set_permissions(path.parent().unwrap(), fs::Permissions::from_mode(0o755)).unwrap();
    assert!(c.validate().is_err());
    fs::set_permissions(path.parent().unwrap(), fs::Permissions::from_mode(0o700)).unwrap();
    let moved = path.with_extension("backup");
    fs::rename(&path, &moved).unwrap();
    assert!(upload(&c).is_err());
    symlink(&moved, &path).unwrap();
    assert!(c.validate().is_err());
}

#[test]
fn provider_and_helper_failures_never_fall_back_or_leave_key_files() {
    let dir = tempfile::tempdir().unwrap();
    let (c, _) = config(dir.path());
    let bin = dir.path().join("bin");
    for body in [
        "exit 1",
        "exit 0",
        "umask 022; echo partial > \"$4/AuthKey_$3.p8\"; chmod 644 \"$4/AuthKey_$3.p8\"",
        "touch \"$4/AuthKey_$3.p8\"; exit 2",
    ] {
        write(
            &bin.join("release-seal"),
            &format!("#!/bin/sh\n{body}\n"),
            0o700,
        );
        assert!(upload(&c).is_err());
        assert_eq!(fs::read_dir(dir.path().join("private")).unwrap().count(), 1);
    }
    for body in ["echo provider-detail >&2; exit 1", "printf '!!!'", "exit 0"] {
        write(&bin.join("cloud"), &format!("#!/bin/sh\n{body}\n"), 0o700);
        let error = upload(&c).err().unwrap();
        assert!(!error.contains("provider-detail"));
    }
    fs::remove_file(bin.join("cloud")).unwrap();
    assert!(c.validate().is_err());
}
