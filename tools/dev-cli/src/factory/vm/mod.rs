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
pub(in crate::factory) mod batch;
mod broker;
mod checkout;
mod registration;
pub(in crate::factory) mod relay;
#[cfg(test)]
use registration::worker_command;
pub(in crate::factory) mod supervisor;
pub use supervisor::serve as serve_broker;
mod core_retry;
mod explore;
mod fixture;
mod guest;
mod host;
mod native;
mod preflight;
pub(in crate::factory) mod proof;
mod qualification;
mod stages;
mod usage;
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
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    bundles: Vec<proof::Bundle>,
    #[serde(default)]
    captures: [usize; 2],
    passed: bool,
    log: String,
    images: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    core: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    native: Option<native::Mode>,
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
// Git diagnostics intentionally include only the known stage and status, never
// command output or environment values (which may contain credentials).
fn git_output(command: &mut Command, stage: &str) -> io::Result<Vec<u8>> {
    let out = command
        .output()
        .map_err(|e| Error::other(format!("{stage}: could not execute Git ({:?})", e.kind())))?;
    if !out.status.success() {
        return Err(Error::other(format!(
            "{stage}: Git failed ({})",
            out.status
        )));
    }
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
#[cfg(test)]
fn request(url: &str, body: &Path) -> io::Result<Vec<u8>> {
    send(url, body, &"a".repeat(40))
}
fn send(url: &str, body: &Path, tree: &str) -> io::Result<Vec<u8>> {
    send_with_limit(url, body, tree, MAX_REPLY)
}
fn send_with_limit(url: &str, body: &Path, tree: &str, limit: usize) -> io::Result<Vec<u8>> {
    require(
        crate::factory::github::valid_sha(tree),
        "invalid source tree",
    )?;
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
            "--fail-with-body",
            "-sS",
            "--noproxy",
            "*",
            "--header",
            "Content-Type: application/octet-stream",
            "-H",
            &format!("X-Factory-Tree: {tree}"),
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
        .take(limit as u64 + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() > limit {
        let _ = child.kill();
    }
    let status = child.wait()?;
    if status.code() == Some(22) {
        #[derive(Deserialize)]
        struct Stop {
            reason: String,
            run: u64,
            remaining_s: u64,
        }
        if let Ok(stop) = serde_json::from_slice::<Stop>(&bytes) {
            if matches!(
                stop.reason.as_str(),
                "vm_budget" | "vm_checkpoint" | "vm_expired" | "vm_revoked"
            ) {
                return Err(Error::other(format!(
                    "{} run={} remaining_s={}. Stop VM attempts now. The broker requires 30 minutes of unused VM time and a live lease outside checkpoint. Preserve the exact staged tree and prior private evidence for checkpoint. Report blocked with tree ID and outstanding QA. No pass or retry without fresh assignment and verification.",
                    stop.reason, stop.run, stop.remaining_s)));
            }
        }
    }
    require(
        status.success() && bytes.len() <= limit,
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
fn save(
    dir: &Path,
    reply: &[u8],
    source: &str,
    fresh_core: Option<&str>,
    retained: Option<&core_retry::Retained>,
    unverified: Option<&str>,
) -> io::Result<()> {
    let evidence: Evidence = serde_json::from_slice(reply)?;
    require(evidence.native.is_none(), "native build is not UI evidence")?;
    fs::create_dir(dir)?;
    if let Some(reason) = unverified {
        fs::write(dir.join("unverified.txt"), reason)?;
        // Do not create the source identity receipt used by normal worker QA.
        fs::write(dir.join("requested-source.txt"), source)?;
    } else {
        fs::write(dir.join("source.txt"), source)?;
    }
    fs::write(dir.join("services.txt"), preflight::SERVICES)?;
    fs::write(dir.join("journey.log"), &evidence.log)?;
    if let Some(previous) = retained {
        require(
            evidence.core.is_none(),
            "unexpected guest core result on UI-only retry",
        )?;
        fs::write(dir.join("core-reused-from.txt"), &previous.source)?;
        fs::write(dir.join("core.log"), &previous.core)?;
    } else if let Some(summary) = evidence.core.as_deref() {
        fs::write(dir.join("core.log"), summary)?;
    }
    for (i, encoded) in evidence.images.iter().enumerate() {
        let png = STANDARD.decode(encoded).map_err(Error::other)?;
        require(png.starts_with(b"\x89PNG\r\n\x1a\n"), "invalid screenshot")?;
        fs::write(dir.join(format!("screen-{i}.png")), png)?;
    }
    println!("{} screenshots in {}", evidence.images.len(), dir.display());
    if let Some(reason) = unverified {
        return Err(Error::other(reason));
    }
    if let Some(lease) = fresh_core {
        core_retry::record(dir, lease, source, &evidence)?;
    }
    if !evidence.passed
        || evidence.images.is_empty()
        || (fresh_core.is_some() && !evidence.core.is_some_and(|log| !log.trim().is_empty()))
    {
        return Err(preflight::failure(&evidence.log));
    }
    Ok(())
}
fn archive_args(tree: &str, core: bool) -> Vec<&str> {
    let mut args = vec![
        "archive",
        "--format=tar.gz",
        // A bare tree has no commit timestamp. Git otherwise embeds the
        // current time, invalidating identical inputs on every call.
        "--mtime=2000-01-01T00:00:00Z",
        tree,
        "--",
        "ios/BradOS",
        "packages/functions",
        "scripts/otel-collector",
        "package.json",
        "package-lock.json",
        "tsconfig.json",
    ];
    if core {
        args.extend([
            ".nvmrc",
            "scripts/check-node-version.js",
            "scripts/factory-worker-test",
        ]);
    }
    args
}
pub fn client(args: Vec<String>) -> io::Result<()> {
    match args.as_slice() {
        [flag, manifest, output] if flag == "--candidate-batch" => {
            return batch::run(Path::new(manifest), Path::new(output))
        }
        [flag, path] if flag == "--mcp-relay" => return relay::connect(Path::new(path)),
        [flag, issue, run, head, dev, ino] if flag == "--assigned-mcp" => {
            return explore::assigned(issue, run, head, dev, ino, None)
        }
        [flag, issue, run, head, dev, ino, tree] if flag == "--assigned-candidate-mcp" => {
            return explore::assigned(issue, run, head, dev, ino, Some(tree))
        }
        [flag] if flag == "--mcp" => return explore::serve(),
        [flag, dir] if flag == "--explore" => return explore::start(Path::new(dir)),
        [flag, dir, command] if flag == "--control" => {
            return explore::control(Path::new(dir), command)
        }
        [flag, index] if flag == "--guest-step" => {
            return explore::step(index.parse().map_err(Error::other)?)
        }
        _ => {}
    }
    match args.as_slice() {
        [flag] if flag == "--guest" => return guest::main(),
        [flag] if flag == "--guest-candidate" => return guest::candidate(),
        [flag] if flag == "--guest-handoff" => return guest::handoff(),
        [flag] if flag == "--guest-finish" => return guest::finish(),
        _ => {}
    }
    let (test, dest, core, prior) = match args.as_slice() {
        [flag, test] if flag == "--preflight" => {
            println!("{}", preflight::SERVICES);
            preflight::check(&fs::read(test)?)?;
            println!("No known literal fixture mismatches. No VM or tests ran.");
            return Ok(());
        }
        [test, dest] => (test, dest, false, None),
        [test, dest, flag] if flag == "--brados-core" => (test, dest, true, None),
        [test, dest, flag, reuse, prior] if flag == "--brados-core" && reuse == "--reuse-core" => {
            (test, dest, true, Some(prior))
        }
        _ => {
            return Err(Error::other(
                "usage: factory-vm --preflight Journey.swift | factory-vm Journey.swift NEW_EVIDENCE_DIRECTORY [--brados-core [--reuse-core PRIOR_DIRECTORY]] | factory-vm {--build-for-testing|--brados-tests} NEW_EVIDENCE_DIRECTORY | factory-vm --candidate-batch Batch.json NEW_EVIDENCE_DIRECTORY",
            ))
        }
    };
    let lease = std::env::var(ENV).map_err(|_| Error::other("no active factory Code lease"))?;
    let mode = native::Mode::flag(test);
    let swift = if let Some(mode) = mode {
        require(
            !core,
            "native build and hosted test modes take only an evidence directory",
        )?;
        mode.payload().to_vec()
    } else {
        println!("{}", preflight::SERVICES);
        fs::read(test)?
    };
    require(
        (1..=MAX_TEST).contains(&swift.len()) && !Path::new(dest).exists(),
        "empty/oversize journey or output already exists",
    )?;
    if mode.is_none() {
        fixture::read(std::str::from_utf8(&swift).map_err(Error::other)?)?;
        if let Err(e) = preflight::check(&swift) {
            eprintln!("Fixture warning (may be deliberate for adverse tests): {e}");
        }
    }
    let git = || {
        let mut c = Command::new("/usr/bin/git");
        c.env_remove(ENV);
        c
    };
    let tree = String::from_utf8(git_output(
        git().arg("write-tree"),
        "pre-request staged-tree read",
    )?)
    .map_err(|_| Error::other("pre-request staged-tree read: non-UTF-8 Git output"))?;
    let tree = tree.trim();
    let archive = |core: bool| -> io::Result<Vec<u8>> {
        let mut archive = git();
        archive.args(archive_args(tree, core));
        let archive = git_output(&mut archive, "pre-request source archive")?;
        require(archive.len() <= MAX_SOURCE, "archive too large")?;
        Ok(archive)
    };
    let full = archive(core)?;
    let retained = prior.and_then(|dir| match core_retry::load(Path::new(dir), &lease, tree, &hex(&full)) {
        Ok(proof) => {
            println!("Reusing only BradOSCore from {dir}. Running fresh UI and any requested hosted tests.");
            println!("Workout request counts require a fresh --brados-core.");
            Some(proof)
        }
        Err(e) => {
            println!("Running fresh BradOSCore because prior evidence is unavailable or stale ({e}).");
            None
        }
    });
    let archive = if retained.is_some() {
        archive(false)?
    } else {
        full
    };
    let mut file = tempfile::NamedTempFile::new_in(".")?;
    file.write_all(&(swift.len() as u32).to_be_bytes())?;
    file.write_all(&swift)?;
    file.write_all(&archive)?;
    println!(
        "staged tree {tree}, journey {}, archive {}",
        hex(&swift),
        hex(&archive)
    );
    let reply = send(&lease, file.path(), tree)?;
    let checked_tree = git_output(git().arg("write-tree"), "post-request staged-tree read");
    let source = format!("{tree}\n{}\n{}\n", hex(&swift), hex(&archive));
    if let Some(mode) = mode {
        return native::save(Path::new(dest), &reply, &source, mode, tree, checked_tree);
    }
    let result = save_checked(
        Path::new(dest),
        &reply,
        &source,
        (core && retained.is_none()).then_some(lease.as_str()),
        retained.as_ref(),
        tree,
        checked_tree,
    );
    if result.is_ok() && hosted_requested(&swift) {
        let evidence: Evidence = serde_json::from_slice(&reply).map_err(Error::other)?;
        check_hosted(&swift, &evidence.log)?;
    }
    result
}

// Preserve guest diagnostics even when the index cannot be re-read or moved,
// but never produce the verified source or reusable core receipts in that case.
fn save_checked(
    dir: &Path,
    reply: &[u8],
    source: &str,
    fresh_core: Option<&str>,
    retained: Option<&core_retry::Retained>,
    tree: &str,
    checked_tree: io::Result<Vec<u8>>,
) -> io::Result<()> {
    let unverified = match checked_tree {
        Ok(actual) if actual == format!("{tree}\n").as_bytes() => None,
        Ok(_) => {
            Some("UNVERIFIED: index changed during QA; guest evidence is diagnostic only".into())
        }
        Err(e) => Some(format!(
            "UNVERIFIED: {e}; guest evidence is diagnostic only"
        )),
    };
    // Even if the guest reported pass, unverified evidence cannot be accepted.
    save(
        dir,
        reply,
        source,
        if unverified.is_none() {
            fresh_core
        } else {
            None
        },
        if unverified.is_none() { retained } else { None },
        unverified.as_deref(),
    )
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
        let native = std::env::var("VM_NATIVE_MODE").ok();
        if let Some(flag) = native.as_deref() {
            assert!(super::native::Mode::flag(flag).is_some());
            assert!(!qualify, "native compile/tests cannot qualify the pool");
            // Match worker receipt handling. Run zero exists only in this private lab.
            fs::create_dir_all(pool.join("receipts/0")).unwrap();
            lease.durable = true;
        }
        lease.lab(socket, "lab".into(), pool.clone());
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
                native.as_deref().unwrap_or("Journey.swift"),
                "proof",
            ])
            .status()
            .unwrap();
        assert!(status.success());
        if native.is_some() {
            assert_eq!(
                fs::read(pool.join("receipts/0/latest")).unwrap(),
                b"pending"
            );
            assert!(!work.join("proof/source.txt").exists());
            let source = fs::read_to_string(work.join("proof/native-source.txt")).unwrap();
            assert_eq!(
                source.lines().next().unwrap().as_bytes(),
                output(Command::new("git").current_dir(&work).arg("write-tree"))
                    .unwrap()
                    .strip_suffix(b"\n")
                    .unwrap()
            );
        } else {
            assert!(work.join("proof/screen-1.png").is_file());
        }
        if let Some(v) = before {
            qualification::record(&pool, &work, &v).unwrap();
        }
    }
}

#[cfg(test)]
pub(in crate::factory) mod integration {
    use super::*;
    use std::{net::TcpStream, os::unix::fs::PermissionsExt};

    pub(in crate::factory) fn synthetic_lease(root: &Path, binding: String) -> Lease {
        synthetic_guest(root);
        let (mut lease, socket) = Lease::reserve().unwrap();
        lease.lab(socket, binding, root.to_owned());
        lease
    }

    pub(super) fn synthetic_guest(root: &Path) -> PathBuf {
        let tart = root.join("tart.app/Contents/MacOS/tart");
        fs::create_dir_all(tart.parent().unwrap()).unwrap();
        fs::write(
            &tart,
            r#"#!/bin/sh
echo "$@" >> operations
if test "$1" = exec && test "$2" = -i; then
    if test "$5" = --guest-finish; then
        cat > warm-plan.json
        test -s warm-plan.json && test -e warm-handoff || exit 4
        cat supervised.json
        exit 0
    fi
    test "$5" = --guest-step || exit 2
    case "$(cat)" in
      '{"operation":"inspect"}')
        echo '{"image":"iVBORw0KGgo=","hierarchy":"Profile"}' ;;
      '{"operation":"reset"}')
        test ! -e reset-fails || exit 3
        echo '{"image":"iVBORw0KGgo=","hierarchy":"Today"}' ;;
      *) exit 3 ;;
    esac
    exit 0
fi
case "$1:$3" in
run:*) exec /bin/sleep 30 ;;
exec:*/factory-vm)
  if test "$4" = --guest-candidate; then
    touch warm-candidate-running
    attempts=0
    until test -e warm-handoff; do
      attempts=$((attempts + 1))
      test "$attempts" -lt 300 || exit 4
      /bin/sleep 0.1
    done
    exit 0
  elif test "$4" = --guest-handoff; then
    test -e warm-candidate-running || exit 4
    touch warm-handoff
    exit 0
  fi
  archive=$(find . -name source.tar.gz -print -quit)
  if test -e explore-run; then
    touch interactive-running
    exec /bin/sleep 30
  elif test -e supervised.json; then
    touch guest-running
    cat supervised.json
  elif test -e failed-journey; then
    echo '{"passed":false,"log":"journey result Err(UI tests: exit status: 65)","images":["iVBORw0KGgo="]}'
  elif test -e expect-core; then
    for f in .nvmrc scripts/check-node-version.js scripts/factory-worker-test; do
      tar tf "$archive" | grep -Fxq "$f" || exit 1
    done
    echo '{"passed":false,"log":"journey result Err(UI tests: exit status: 65)","images":["iVBORw0KGgo="],"core":"✔ Test run with 476 tests in 64 suites passed after 0.429 seconds."}'
  else
    if tar tf "$archive" | grep -Fxq .nvmrc; then exit 2; fi
    echo '{"passed":true,"log":"guest","images":["iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="]}'
  fi ;;
esac
"#,
        )
        .unwrap();
        fs::set_permissions(&tart, fs::Permissions::from_mode(0o700)).unwrap();
        tart
    }

    #[test]
    fn durable_native_modes_return_logs_without_superseding_a_journey_with_a_pass() {
        let tmp = tempfile::tempdir().unwrap();
        let pool = tmp.path();
        synthetic_guest(pool);
        let receipts = pool.join("receipts/0");
        fs::create_dir_all(&receipts).unwrap();
        let (mut lease, socket) = Lease::reserve().unwrap();
        lease.durable = true;
        lease.lab(socket, "worker".into(), pool.into());
        let submit = |mode: native::Mode, reply: serde_json::Value| {
            let payload = mode.payload();
            let file = pool.join("request");
            fs::write(
                &file,
                [
                    &(payload.len() as u32).to_be_bytes()[..],
                    payload,
                    b"archive",
                ]
                .concat(),
            )
            .unwrap();
            fs::write(pool.join("supervised.json"), reply.to_string()).unwrap();
            fs::write(receipts.join("latest"), "previous").unwrap();
            let result = request(lease.credential(), &file);
            assert_eq!(fs::read(receipts.join("latest")).unwrap(), b"pending");
            assert_eq!(fs::read_dir(&receipts).unwrap().count(), 1);
            result
        };
        for mode in [native::Mode::BuildForTesting, native::Mode::BradOSTests] {
            for passed in [true, false] {
                let log = if passed {
                    "native result Ok(())"
                } else {
                    "native result Err(build)"
                };
                let reply =
                    serde_json::json!({"native":mode,"log":log,"images":[],"passed":passed});
                assert_eq!(
                    submit(mode, reply.clone()).unwrap(),
                    reply.to_string().as_bytes()
                );
            }
            assert!(submit(mode, proof::tests::reply()).is_err());
        }
    }

    #[test]
    fn client_and_broker() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let tart = synthetic_guest(&root);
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
        assert!(worker.join("second/core.receipt").is_file());
        assert!(fs::read_to_string(worker.join("second/core.log"))
            .unwrap()
            .contains("476 tests"));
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
        // Repair only the external test and request a new guest. Neither
        // the original failing UI result nor any screenshots travel with core.
        fs::remove_file(root.join("expect-core")).unwrap();
        fs::write(worker.join("Journey.swift"), "changed XCTest").unwrap();
        assert!(call().success());
        let read = |path: &str| fs::read_to_string(worker.join(path)).unwrap();
        assert_eq!(read("third/core.log"), read("second/core.log"));
        assert_eq!(
            read("third/core-reused-from.txt"),
            read("second/source.txt")
        );
        assert_ne!(read("third/source.txt"), read("second/source.txt"));
        assert_eq!(read("third/journey.log"), "guest");
        assert!(read("third/services.txt").contains("demo-brad-factory"));
        assert!(!worker.join("third/core.receipt").exists());
        // Tree change forces the full core archive and exposes a new failure.
        fs::write(worker.join("ios/BradOS/app"), "app change").unwrap();
        git(&["add", "ios/BradOS/app"]);
        fs::write(root.join("expect-core"), "test").unwrap();
        assert!(call().success());
        assert!(worker.join("fourth/core.receipt").is_file());
        assert!(!worker.join("fourth/core-reused-from.txt").exists());
        fs::write(root.join("supervised.json"), r#"{"passed":true,"log":"offline build passed","images":[],"native":"build_for_testing"}"#).unwrap();
        assert!(call().success());
        assert!(worker.join("native-proof/native-source.txt").is_file());
        assert!(!worker.join("native-proof/source.txt").exists());
        fs::remove_file(tart).unwrap();
        let file = root.join("bad");
        fs::write(&file, b"\0\0\0\x01st").unwrap();
        assert!(request(lease.credential(), &file).is_err());
    }
    #[test]
    fn isolated_client() {
        if std::env::var_os("BRAD_TEST_VM_CLIENT").is_some() {
            if Path::new("fourth").exists() {
                client(vec!["--build-for-testing".into(), "native-proof".into()]).unwrap();
            } else if Path::new("second").exists() {
                let changed = Path::new("third").exists();
                let dest = if changed { "fourth" } else { "third" };
                let result = client(vec![
                    "Journey.swift".into(),
                    dest.into(),
                    "--brados-core".into(),
                    "--reuse-core".into(),
                    "second".into(),
                ]);
                assert_eq!(result.is_err(), changed);
            } else if Path::new("proof").exists() {
                let error = client(vec![
                    "Journey.swift".into(),
                    "second".into(),
                    "--brados-core".into(),
                ])
                .unwrap_err();
                assert!(error.to_string().contains("XCTest"));
            } else {
                client(vec!["Journey.swift".into(), "proof".into()]).unwrap();
            }
        }
    }
    #[test]
    fn git_diagnostics_report_stage_and_status_not_command_output() {
        let error = git_output(
            Command::new("/bin/sh").args(["-c", "echo private-fixture-output >&2; exit 69"]),
            "post-request staged-tree read",
        )
        .unwrap_err()
        .to_string();
        assert!(error.contains("post-request staged-tree read"));
        assert!(error.contains("69"));
        assert!(!error.contains("private-fixture-output"));
    }

    #[test]
    fn unverified_tree_preserves_guest_diagnostics_without_qa_credit() {
        let tmp = tempfile::tempdir().unwrap();
        let reply = br#"{"passed":true,"log":"guest success","images":["iVBORw0KGgo="],"core":"tests passed"}"#;
        let tree = "tree";
        let source = "tree\njourney\narchive\n";
        for (name, checked_tree) in [
            ("changed", Ok(b"other\n".to_vec())),
            (
                "failed",
                Err(Error::other(
                    "post-request staged-tree read: Git failed (exit status: 69)",
                )),
            ),
        ] {
            let dir = tmp.path().join(name);
            let err = save_checked(
                &dir,
                reply,
                source,
                Some("fixture"),
                None,
                tree,
                checked_tree,
            )
            .unwrap_err();
            assert!(err.to_string().contains("UNVERIFIED"));
            assert!(dir.join("unverified.txt").is_file());
            assert_eq!(
                fs::read_to_string(dir.join("requested-source.txt")).unwrap(),
                source
            );
            assert_eq!(
                fs::read_to_string(dir.join("journey.log")).unwrap(),
                "guest success"
            );
            assert!(dir.join("screen-0.png").is_file());
            assert!(!dir.join("source.txt").exists());
            assert!(!dir.join("core.receipt").exists());
        }
        let dir = tmp.path().join("exact");
        assert!(save_checked(
            &dir,
            reply,
            source,
            None,
            None,
            tree,
            Ok(b"tree\n".to_vec())
        )
        .is_ok());
        assert_eq!(fs::read_to_string(dir.join("source.txt")).unwrap(), source);
        assert!(!dir.join("unverified.txt").exists());
    }

    #[test]
    fn malformed_evidence_and_requests() {
        let save = |dir: &Path, reply: &[u8], source: &str, core: bool| {
            super::save(dir, reply, source, core.then_some("lease"), None, None)
        };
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
