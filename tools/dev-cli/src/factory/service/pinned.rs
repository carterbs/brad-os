//! Local verification is independent of VM routing and publication authority.
use super::*;
use sha2::{Digest, Sha256};

const VERSION: &str = include_str!("../codex/CODEX_VERSION");
const NATIVE: &str = "npm/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin";
const CODEX_SHA: &str = "7341bb7415e1adb9c23d48d9a0e9ec13be90cd42929eafa364bfedc586cd76a0";
pub(super) const TLC_SHA: &str = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88";

// Stream the installed native executable without executing any package script.
// Reject links and special files. Never serialize paths or errors from disk.
pub(super) fn verified_file(path: &Path, expected: &str) -> bool {
    if !path.is_file() || path.canonicalize().as_deref().ok() != Some(path) {
        return false;
    }
    let mut digest = Sha256::new();
    File::open(path)
        .and_then(|mut f| std::io::copy(&mut f, &mut digest))
        .is_ok()
        && format!("{:x}", digest.finalize()) == expected
}

pub(super) fn installed() -> (bool, bool) {
    probe(
        &Path::new(identity::ROOT).join("bin/verification"),
        VERSION.trim(),
        CODEX_SHA,
        TLC_SHA,
    )
}
fn probe(root: &Path, version: &str, codex: &str, tlc: &str) -> (bool, bool) {
    // This native digest belongs to exactly this reviewed provider version.
    (
        version == "0.172.0-alpha.2" && verified_file(&root.join(NATIVE).join("codex"), codex),
        verified_file(&root.join("tla2tools.jar"), tlc),
    )
}

pub(super) fn attach(
    prompt: &mut Value,
    live: bool,
    kind: Kind,
    check: impl FnOnce() -> (bool, bool),
) {
    if !live || !matches!(kind, Kind::Code | Kind::Check | Kind::Review) {
        return;
    }
    let (codex, tlc) = check();
    let mut hint = format!("Only for assigned local verification. Installed tools are read-only. Use fresh private absolute TMPDIR and CODEX_HOME inside your job, JAVA_TOOL_OPTIONS=-Djava.io.tmpdir=$TMPDIR, Node 22 from {}/bin and Java 21 from /opt/homebrew/opt/openjdk@21/bin before system tools on PATH. Check versions and SHA256 against these pins and the assigned checkout before use. No downloads, global fallback, credentials or changes to QA, VM or publication rules. If a required tool is unavailable or mismatched, preserve evidence and report the missing prerequisite using the assigned result format.", identity::ROOT);
    if codex {
        hint.push_str(&format!(" For scripted loopback tests only, prepend {}/bin/verification/{NATIVE} to the test PATH. Require codex {} SHA256 {CODEX_SHA}. Use no live model calls.", identity::ROOT, VERSION.trim()));
    } else {
        hint.push_str(" Pinned Codex unavailable. Do not run it.");
    }
    if tlc {
        hint.push_str(&format!(
            " For verify_factory use {}/bin/verification/tla2tools.jar SHA256 {TLC_SHA}.",
            identity::ROOT
        ));
    } else {
        hint.push_str(" Pinned TLC unavailable. Do not run it.");
    }
    prompt["pinned_tools"] = json!(hint);
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn final_packets_preserve_routing_and_recovery() {
        for (kind, mut p) in [
            (
                Kind::Code,
                json!({"task":{"paths":["factory/mcp/src/read.rs"]},"mac_qa":"keep","local_vm":"lease","pr":"222"}),
            ),
            (
                Kind::Code,
                json!({"conflict":{"integration":"base","verification_method":"retained"},"allowed_paths":["x"]}),
            ),
            (
                Kind::Check,
                json!({"recheck":"private","scope":"read only"}),
            ),
            (
                Kind::Review,
                json!({"prior_run":315,"allowed_paths":[],"feedback":"review"}),
            ),
            (
                Kind::Code,
                json!({"task":{"paths":["src"]},"publication":"task only"}),
            ),
        ] {
            let original = p.clone();
            attach(&mut p, true, kind, || (true, true));
            let hint = p.as_object_mut().unwrap().remove("pinned_tools").unwrap();
            let text = hint.as_str().unwrap();
            for token in [
                "TMPDIR",
                "CODEX_HOME",
                "Node 22",
                "openjdk@21",
                "tla2tools.jar",
                NATIVE,
                VERSION.trim(),
                CODEX_SHA,
                TLC_SHA,
                "read-only",
            ] {
                assert!(text.contains(token), "{token}");
            }
            assert_eq!(original, p);
        }
        for (live, kind) in [
            (false, Kind::Code),
            (true, Kind::Planning),
            (true, Kind::Integration),
        ] {
            let mut p = json!({});
            attach(&mut p, live, kind, || panic!());
            assert_eq!(p, json!({}));
        }
    }

    #[test]
    fn refreshed_integration_remains_read_only() {
        let mut p = refresh_assignment(
            &json!({"task":{"kind":"Integration","key":"publish"},"publication":"old","local_tools":"untrusted"}),
        );
        let before = p.clone();
        let pins = if std::env::var_os("BRAD_TEST_INSTALLED_PINS").is_some() {
            let actual = installed();
            assert_eq!(actual, (true, true));
            actual
        } else {
            (true, true)
        };
        attach(&mut p, true, Kind::Check, || pins);
        assert!(p.as_object_mut().unwrap().remove("pinned_tools").is_some());
        assert_eq!(p, before);
        assert_eq!(p["allowed_paths"], json!([]));
        assert!(p.get("publication").is_none());
    }

    #[test]
    fn independently_withhold_untrusted_or_missing_files() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let bin = root.join(NATIVE);
        std::fs::create_dir_all(&bin).unwrap();
        let path = bin.join("codex");
        let jar = root.join("tla2tools.jar");
        let secret = "synthetic-sensitive-data";
        let hash = format!("{:x}", Sha256::digest(secret));
        let read = |version| probe(&root, version, &hash, &hash);
        let v = VERSION.trim();
        assert_eq!(read(v), (false, false));
        std::fs::write(&path, secret).unwrap();
        std::fs::write(&jar, secret).unwrap();
        assert_eq!(read(v), (true, true));
        assert_eq!(read("wrong"), (false, true));
        std::fs::write(&jar, "wrong").unwrap();
        assert_eq!(read(v), (true, false));
        std::fs::write(&path, "wrong").unwrap();
        assert_eq!(read(v), (false, false));
        #[cfg(unix)]
        {
            std::fs::remove_file(&jar).unwrap();
            std::fs::write(&path, secret).unwrap();
            std::os::unix::fs::symlink(&path, &jar).unwrap();
            assert_eq!(read(v), (true, false));
        }
        for (c, t) in [(false, false), (false, true), (true, false)] {
            let mut packet = json!({});
            attach(&mut packet, true, Kind::Check, || (c, t));
            let msg = packet["pinned_tools"].as_str().unwrap();
            assert_eq!(msg.contains(NATIVE), c);
            assert_eq!(msg.contains("tla2tools.jar"), t);
            assert_eq!(msg.contains("Codex unavailable"), !c);
            assert_eq!(msg.contains("TLC unavailable"), !t);
            assert!(msg.contains("report the missing prerequisite"));
            assert!(!msg.contains(secret) && !msg.contains(root.to_str().unwrap()));
        }
    }
}
