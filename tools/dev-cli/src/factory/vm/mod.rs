//! One disposable Mac per request. The untrusted client never supplies a host
//! path, command, VM name, destination address or scheduler identity.
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File},
    io::{self, Error, Read, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};
mod broker;
mod guest;
mod host;
mod qualification;
pub(crate) use broker::Lease;
pub(crate) use qualification::qualified;
const ENV: &str = "BRAD_VM_LEASE";
const MAX_SOURCE: usize = 48 << 20;
const MAX_TEST: usize = 128 << 10;
const MAX_REPLY: usize = 12 << 20;
const LOCK: &str =
    "ios/BradOS/BradOS.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved";

#[derive(Serialize, Deserialize)]
struct Evidence {
    passed: bool,
    log: String,
    images: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    core: Option<String>,
}
fn require(ok: bool, message: &'static str) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(Error::other(message))
    }
}
fn output(command: &mut Command) -> io::Result<Vec<u8>> {
    let out = command.output()?;
    require(out.status.success(), "command failed")?;
    Ok(out.stdout)
}
fn hex(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}
fn unpack(body: &[u8]) -> io::Result<(&[u8], &[u8])> {
    let size = u32::from_be_bytes(
        body.get(..4)
            .ok_or(Error::other("missing test size"))?
            .try_into()
            .unwrap(),
    ) as usize;
    require(
        (1..=MAX_TEST).contains(&size)
            && body.len() > 4 + size
            && body.len() <= 4 + size + MAX_SOURCE,
        "invalid QA input size",
    )?;
    Ok(body[4..].split_at(size))
}
fn request(url: &str, body: &Path) -> io::Result<Vec<u8>> {
    let (port, key) = url.split_once('.').ok_or(Error::other("no VM lease"))?;
    let port = port
        .parse::<u16>()
        .map_err(|_| Error::other("invalid VM port"))?;
    require(
        port != 0 && key.len() == 64 && key.bytes().all(|b| b.is_ascii_hexdigit()),
        "invalid VM lease",
    )?;
    let mut child = Command::new("/usr/bin/curl")
        .env_remove(ENV)
        .args([
            "-q",
            "-fsS",
            "--header",
            "Content-Type: application/octet-stream",
            "--max-time",
            "2700",
            "--config",
            "-",
            "-H",
            "Expect:",
            "--data-binary",
        ])
        .arg(format!("@{}", body.display()))
        .arg(format!("http://127.0.0.1:{port}/qa"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    writeln!(
        child.stdin.take().unwrap(),
        "header = \"Authorization: Bearer {key}\""
    )?;
    let mut bytes = Vec::new();
    child
        .stdout
        .take()
        .unwrap()
        .take(MAX_REPLY as u64 + 1)
        .read_to_end(&mut bytes)?;
    require(
        child.wait()?.success() && bytes.len() <= MAX_REPLY,
        "VM unavailable or reply exceeded limit",
    )?;
    Ok(bytes)
}
const HOSTED: &str = "// factory-vm: BradOSTests";
fn hosted_requested(swift: &[u8]) -> bool {
    std::str::from_utf8(swift)
        .ok()
        .and_then(|s| s.lines().next())
        == Some(HOSTED)
}
fn check_hosted(swift: &[u8], log: &str) -> io::Result<()> {
    if hosted_requested(swift) {
        let (_, section) = log
            .rsplit_once("\nBradOSTests hosted suite\n")
            .ok_or(Error::other("missing hosted test evidence"))?;
        require(
            section.contains("** TEST SUCCEEDED **"),
            "missing hosted success",
        )?;
    }
    Ok(())
}
#[test]
fn older_guest_cannot_satisfy_hosted_request() {
    let swift = format!("{HOSTED}\r\nimport XCTest");
    assert!(check_hosted(swift.as_bytes(), "** TEST SUCCEEDED **").is_err());
    assert!(check_hosted(swift.as_bytes(), "\nBradOSTests hosted suite\nfailed").is_err());
    assert!(check_hosted(
        swift.as_bytes(),
        "\nBradOSTests hosted suite\n** TEST SUCCEEDED **"
    )
    .is_ok());
    assert!(check_hosted(b"import XCTest", "").is_ok());
}
fn save(dir: &Path, reply: &[u8], source: &str, core: bool) -> io::Result<()> {
    let evidence: Evidence = serde_json::from_slice(reply)?;
    fs::create_dir(dir)?;
    fs::write(dir.join("source.txt"), source)?;
    fs::write(dir.join("journey.log"), &evidence.log)?;
    if let Some(summary) = evidence.core.as_deref() {
        fs::write(dir.join("core.log"), summary)?;
    }
    for (i, encoded) in evidence.images.iter().enumerate() {
        let png = STANDARD.decode(encoded).map_err(Error::other)?;
        require(png.starts_with(b"\x89PNG\r\n\x1a\n"), "invalid screenshot")?;
        fs::write(dir.join(format!("screen-{i}.png")), png)?;
    }
    println!("{} screenshots in {}", evidence.images.len(), dir.display());
    require(
        evidence.passed
            && !evidence.images.is_empty()
            && (!core || evidence.core.is_some_and(|log| !log.trim().is_empty())),
        "QA failed, inspect journey.log",
    )
}
pub fn client(args: Vec<String>) -> io::Result<()> {
    if args == ["--guest"] {
        return guest::main();
    }
    let (test, dest, core) = match args.as_slice() {
        [test, dest] => (test, dest, false),
        [test, dest, flag] if flag == "--brados-core" => (test, dest, true),
        _ => {
            return Err(Error::other(
                "usage: factory-vm Journey.swift NEW_EVIDENCE_DIRECTORY [--brados-core]",
            ))
        }
    };
    let lease = std::env::var(ENV).map_err(|_| Error::other("no active factory Code lease"))?;
    let swift = fs::read(test)?;
    require(
        (1..=MAX_TEST).contains(&swift.len()) && !Path::new(dest).exists(),
        "empty/oversize journey or output already exists",
    )?;
    let git = || {
        let mut c = Command::new("/usr/bin/git");
        c.env_remove(ENV);
        c
    };
    let tree = String::from_utf8(output(git().arg("write-tree"))?).map_err(Error::other)?;
    let tree = tree.trim();
    let mut archive = git();
    archive.args([
        "archive",
        "--format=tar.gz",
        tree,
        "--",
        "ios/BradOS",
        "packages/functions",
        "scripts/otel-collector",
        "package.json",
        "package-lock.json",
        "tsconfig.json",
    ]);
    if core {
        archive.args([
            ".nvmrc",
            "scripts/check-node-version.js",
            "scripts/factory-worker-test",
        ]);
    }
    let archive = output(&mut archive)?;
    require(archive.len() <= MAX_SOURCE, "archive too large")?;
    let mut file = tempfile::NamedTempFile::new_in(".")?;
    file.write_all(&(swift.len() as u32).to_be_bytes())?;
    file.write_all(&swift)?;
    file.write_all(&archive)?;
    println!(
        "staged tree {tree}, journey {}, archive {}",
        hex(&swift),
        hex(&archive)
    );
    let reply = request(&lease, file.path())?;
    let result = save(
        Path::new(dest),
        &reply,
        &format!("{tree}\n{}\n{}\n", hex(&swift), hex(&archive)),
        core,
    );
    if result.is_ok() && hosted_requested(&swift) {
        let evidence: Evidence = serde_json::from_slice(&reply).map_err(Error::other)?;
        check_hosted(&swift, &evidence.log)?;
    }
    require(
        output(git().arg("write-tree"))? == format!("{tree}\n").as_bytes(),
        "index changed during QA",
    )?;
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "requires disposable offline Tart installation, pinned Codex and an isolated checkout"]
    fn sandbox_canary() {
        let path = |key| PathBuf::from(std::env::var_os(key).unwrap());
        let root = path("VM_LAB");
        let work = path("VM_WORK");
        let pool = std::env::var_os("VM_ROOT")
            .map(PathBuf::from)
            .unwrap_or_else(|| root.clone());
        let qualify = std::env::var("VM_QUALIFY").as_deref() == Ok("1");
        let before = qualify.then(|| qualification::version(&pool).unwrap());
        let (mut lease, socket) = Lease::reserve().unwrap();
        lease.lab(
            socket,
            "lab".into(),
            std::env::var_os("VM_ROOT")
                .map(PathBuf::from)
                .unwrap_or_else(|| root.clone()),
        );
        let status = Command::new(root.join("codex-aarch64-apple-darwin"))
            .current_dir(&work)
            .env_clear()
            .env("HOME", std::env::var_os("HOME").unwrap())
            .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
            .env(
                "CODEX_HOME",
                root.join(std::env::var("VM_PROFILE").unwrap_or_else(|_| "profile1".into())),
            )
            .env(ENV, lease.credential())
            .args([
                "sandbox",
                "-P",
                "code",
                "--",
                "./factory-vm",
                "Journey.swift",
                "proof",
            ])
            .status()
            .unwrap();
        assert!(status.success());
        assert!(work.join("proof/screen-1.png").is_file());
        if let Some(v) = before {
            qualification::record(&pool, &work, &v).unwrap();
        }
    }
}

#[cfg(test)]
mod integration {
    use super::*;
    use std::{net::TcpStream, os::unix::fs::PermissionsExt};
    #[test]
    fn client_and_broker() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let tart = root.join("tart.app/Contents/MacOS/tart");
        fs::create_dir_all(tart.parent().unwrap()).unwrap();
        fs::write(
            &tart,
            r#"#!/bin/sh
echo "$@" >> operations
case "$1:$3" in
run:*) exec /bin/sleep 30 ;;
exec:*/factory-vm)
  if test -e expect-core; then
    archive=$(find . -name source.tar.gz -print -quit)
    for f in .nvmrc scripts/check-node-version.js scripts/factory-worker-test; do
      tar tf "$archive" | grep -Fxq "$f" || exit 1
    done
    echo '{"passed":true,"log":"guest","images":["iVBORw0KGgo="],"core":"swift passed"}'
  else
    echo '{"passed":true,"log":"guest","images":["iVBORw0KGgo="]}'
  fi ;;
esac
"#,
        )
        .unwrap();
        fs::set_permissions(&tart, fs::Permissions::from_mode(0o700)).unwrap();
        let (mut lease, socket) = Lease::reserve().unwrap();
        let addr = socket.local_addr().unwrap();
        lease.lab(socket, "session".into(), root.clone());
        let mut denied = TcpStream::connect(addr).unwrap();
        denied.write_all(b"GET / HTTP/1.1\r\n\r\n").unwrap();
        let mut buf = String::new();
        denied.read_to_string(&mut buf).unwrap();
        assert!(buf.starts_with("HTTP/1.1 403"));
        let worker = root.join("worker");
        fs::create_dir(&worker).unwrap();
        let git = |args: &[&str]| {
            assert!(Command::new("git")
                .current_dir(&worker)
                .args(args)
                .status()
                .unwrap()
                .success())
        };
        git(&["init", "-q"]);
        for p in [
            "ios/BradOS/app",
            "packages/functions/api",
            ".nvmrc",
            "scripts/check-node-version.js",
            "scripts/factory-worker-test",
            "scripts/otel-collector/tool",
            "package.json",
            "package-lock.json",
            "tsconfig.json",
            "Journey.swift",
        ] {
            let f = worker.join(p);
            fs::create_dir_all(f.parent().unwrap()).unwrap();
            fs::write(f, "staged").unwrap();
        }
        git(&["add", "."]);
        let call = || {
            Command::new(std::env::current_exe().unwrap())
                .current_dir(&worker)
                .env(ENV, lease.credential())
                .env("BRAD_TEST_VM_CLIENT", "1")
                .env("NO_PROXY", "127.0.0.1")
                .args([
                    "--exact",
                    "factory::vm::integration::isolated_client",
                    "--nocapture",
                ])
                .status()
                .unwrap()
        };
        assert!(call().success());
        assert_eq!(
            fs::read_to_string(worker.join("proof/journey.log")).unwrap(),
            "guest"
        );
        assert!(worker.join("proof/source.txt").is_file());
        let ops = fs::read_to_string(root.join("operations")).unwrap();
        assert!(ops.contains("--net-fd=0") && ops.matches(":ro").count() == 2);
        assert!(ops.ends_with("delete factory-qa-1\n"));
        fs::write(root.join("expect-core"), "test").unwrap();
        assert!(call().success());
        assert_eq!(
            fs::read_to_string(worker.join("second/core.log")).unwrap(),
            "swift passed"
        );
        assert_eq!(
            fs::read_to_string(worker.join("proof/source.txt"))
                .unwrap()
                .lines()
                .next(),
            fs::read_to_string(worker.join("second/source.txt"))
                .unwrap()
                .lines()
                .next()
        );
        fs::remove_file(tart).unwrap();
        let file = root.join("bad");
        fs::write(&file, b"\0\0\0\x01st").unwrap();
        assert!(request(lease.credential(), &file).is_err());
    }
    #[test]
    fn isolated_client() {
        if std::env::var_os("BRAD_TEST_VM_CLIENT").is_some() {
            if Path::new("proof").exists() {
                client(vec![
                    "Journey.swift".into(),
                    "second".into(),
                    "--brados-core".into(),
                ])
                .unwrap();
            } else {
                client(vec!["Journey.swift".into(), "proof".into()]).unwrap();
            }
        }
    }
    #[test]
    fn malformed_evidence_and_requests() {
        let dir = tempfile::tempdir().unwrap();
        for (i, s) in [
            "{}",
            "{\"passed\":true,\"log\":\"x\",\"images\":[]}",
            "{\"passed\":true,\"log\":\"x\",\"images\":[\"YQ==\"]}",
        ]
        .iter()
        .enumerate()
        {
            assert!(save(
                &dir.path().join(i.to_string()),
                s.as_bytes(),
                "source",
                false
            )
            .is_err());
        }
        let legacy = br#"{"passed":true,"log":"guest","images":["iVBORw0KGgo="]}"#;
        assert!(save(&dir.path().join("missing-core"), legacy, "tree", true).is_err());
        let ok =
            br#"{"passed":true,"log":"guest","images":["iVBORw0KGgo="],"core":"tests passed"}"#;
        {
            let dest = dir.path().join("core");
            save(&dest, ok, "tree", true).unwrap();
            assert_eq!(
                fs::read_to_string(dest.join("core.log")).unwrap(),
                "tests passed"
            );
        }
        assert!(client(vec![]).is_err());
        for lease in ["", "no.port", "0.abc", "1234.abc\n"] {
            assert!(request(lease, dir.path()).is_err());
        }
        assert!(unpack(b"").is_err());
        assert!(unpack(&[0xff; 7]).is_err());
    }
}
