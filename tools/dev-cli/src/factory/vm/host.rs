use super::*;
use super::{
    broker::Permit,
    stages::{Stage, Trace},
};
use std::{
    net::Shutdown,
    os::{fd::OwnedFd, unix::net::UnixDatagram},
    process::Child,
    thread,
};

mod handoff;
pub(super) use handoff::Handoff;

fn tart(root: &Path, args: &[&str]) -> Command {
    let mut c = Command::new(root.join("tart.app/Contents/MacOS/tart"));
    c.current_dir(root)
        .env_clear()
        .env("HOME", root)
        .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
        .env("TART_HOME", root.join("vms"))
        .env("TART_NO_AUTO_PRUNE", "1")
        .env("TART_NO_TELEMETRY", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .args(args);
    c
}
fn wait(mut child: Child, timeout: u64, permit: &Permit) -> io::Result<()> {
    let start = Instant::now();
    while start.elapsed().as_secs() < timeout && permit.active() {
        if let Some(status) = child.try_wait()? {
            return require(status.success(), "VM operation failed");
        }
        thread::sleep(Duration::from_millis(250));
    }
    let _ = child.kill();
    let _ = child.wait();
    Err(Error::other("VM operation timed out or lease expired"))
}
struct Guest<'a> {
    root: &'a Path,
    name: &'static str,
    _lock: File,
    running: Option<Child>,
    online: std::sync::Arc<()>,
    trace: Option<std::sync::Arc<Trace>>,
}
impl Guest<'_> {
    fn teardown(&mut self) -> io::Result<()> {
        if let Some(child) = &mut self.running {
            let _ = child.kill();
            let _ = child.wait();
        }
        // A failed deletion leaves the slot unavailable.
        wait(
            tart(self.root, &["delete", self.name]).spawn()?,
            30,
            &Permit::new(),
        )
    }
}

impl Drop for Guest<'_> {
    fn drop(&mut self) {
        if let Some(trace) = self.trace.take() {
            let _ = trace.run(Stage::Teardown, || self.teardown());
        } else {
            let _ = self.teardown();
        }
    }
}
// Only called with the slot's exclusive lock. A surviving Tart process,
// an unknown state or a failed delete must never authorize reuse.
fn reclaim(root: &Path, name: &str, permit: &Permit) -> io::Result<()> {
    let disk = root.join("vms/vms").join(name);
    require(disk.symlink_metadata()?.is_dir(), "unexpected VM entry")?;
    let mut child = tart(root, &["get", name, "--format", "json"])
        .stdout(Stdio::piped())
        .spawn()?;
    let stdout = child.stdout.take().unwrap();
    wait(child, 5, permit)?;
    let info: serde_json::Value = serde_json::from_reader(stdout.take(4096))?;
    require(
        info["State"] == "stopped" && info["Running"] == false && permit.active(),
        "unconfirmed VM stop",
    )?;
    wait(tart(root, &["delete", name]).spawn()?, 30, permit)?;
    require(!disk.try_exists()?, "VM deletion not confirmed")
}
// One live executor owns the brokers. Serialize just admission for each
// pool. File locks still enforce exclusive guests across processes.
use std::sync::{Arc, Mutex};
static WAITING: Mutex<Vec<(PathBuf, Arc<()>)>> = Mutex::new(Vec::new());
struct Ticket(Arc<()>);
impl Ticket {
    fn enter(root: &Path) -> Self {
        let id = Arc::new(());
        WAITING
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push((root.to_owned(), id.clone()));
        Self(id)
    }
    fn first(&self, root: &Path) -> bool {
        WAITING
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .find(|(pool, _)| pool == root)
            .is_some_and(|(_, id)| Arc::ptr_eq(id, &self.0))
    }
}
impl Drop for Ticket {
    fn drop(&mut self) {
        WAITING
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .retain(|(_, id)| !Arc::ptr_eq(id, &self.0));
    }
}
#[cfg(test)]
fn claim<'a>(root: &'a Path, permit: &Permit) -> io::Result<Guest<'a>> {
    claim_before(root, permit, || Ok(()))
}
fn claim_before<'a>(
    root: &'a Path,
    permit: &Permit,
    mut admit: impl FnMut() -> io::Result<()>,
) -> io::Result<Guest<'a>> {
    let start = Instant::now();
    let ticket = Ticket::enter(root);
    let mut retry = std::collections::BTreeMap::new();
    while start.elapsed().as_secs() < 1200 && permit.active() {
        admit()?;
        if !ticket.first(root) {
            thread::sleep(Duration::from_millis(100));
            continue;
        }
        for name in ["factory-qa-1", "factory-qa-2"] {
            let lock = File::options()
                .create(true)
                .truncate(false)
                .write(true)
                .open(root.join(format!("{name}.lock")))?;
            if lock.try_lock().is_err() {
                continue;
            }
            if root.join("vms/vms").join(name).try_exists()? {
                if retry
                    .get(name)
                    .is_some_and(|t: &Instant| t.elapsed().as_secs() < 30)
                {
                    continue;
                }
                if let Err(err) = reclaim(root, name, permit) {
                    eprintln!("QA slot {name} unavailable: {}", err.kind());
                    retry.insert(name, Instant::now());
                    continue;
                }
            }
            require(permit.active(), "cancelled VM claim")?;
            return Ok(Guest {
                root,
                name,
                _lock: lock,
                running: None,
                online: std::sync::Arc::new(()),
                trace: None,
            });
        }
        thread::sleep(Duration::from_secs(1));
    }
    Err(Error::other("no clean VM available"))
}
fn network(c: &mut Command) -> io::Result<UnixDatagram> {
    let (nic, sink) = UnixDatagram::pair()?;
    // fd 0 is a private datagram socket, never a bridge or NAT adapter.
    c.stdin(Stdio::from(OwnedFd::from(nic))).arg("--net-fd=0");
    sink.set_read_timeout(Some(Duration::from_secs(1)))?;
    Ok(sink)
}
fn boot(vm: &mut Guest, job: &Path, permit: &Permit) -> io::Result<()> {
    let root = vm.root;
    let name = vm.name;
    let mut run = tart(
        root,
        &[
            "run",
            name,
            "--no-graphics",
            "--no-audio",
            "--no-usb-accessories",
            "--no-clipboard",
        ],
    );
    run.arg(format!("--dir=kit:{}:ro", root.join("kit").display()))
        .arg(format!("--dir=job:{}:ro", job.display()));
    let sink = network(&mut run)?;
    vm.running = Some(run.spawn()?);
    let flag = std::sync::Arc::downgrade(&vm.online);
    thread::spawn(move || {
        let mut buf = [0; 65536];
        while flag.strong_count() > 0 {
            let _ = sink.recv(&mut buf);
        }
        let _ = sink.shutdown(Shutdown::Both);
    });
    for _ in 0..10 {
        require(
            permit.active() && vm.running.as_mut().unwrap().try_wait()?.is_none(),
            "VM exited during boot",
        )?;
        thread::sleep(Duration::from_secs(3));
        if wait(
            tart(root, &["exec", name, "/usr/bin/true"]).spawn()?,
            20,
            permit,
        )
        .is_ok()
        {
            return Ok(());
        }
    }
    Err(Error::other("VM agent unavailable"))
}
pub(super) enum Input<'a> {
    Standard {
        swift: &'a [u8],
        archive: &'a [u8],
    },
    Batch {
        plan: batch::BatchPlan,
        archive: &'a [u8],
    },
}

impl<'a> Input<'a> {
    pub(super) fn decode(body: &'a [u8]) -> io::Result<Self> {
        if batch::marked(body) {
            let (plan, archive) = batch::unpack(body)?;
            return Ok(Self::Batch { plan, archive });
        }
        let (swift, archive) = unpack(body)?;
        Ok(Self::Standard { swift, archive })
    }

    fn archive(&self) -> &[u8] {
        match self {
            Self::Standard { archive, .. } | Self::Batch { archive, .. } => archive,
        }
    }
}

pub(super) fn run<'a>(
    root: &'a Path,
    permit: &Permit,
    input: &Input<'_>,
    controller: Option<&explore::Controller>,
    usage: &'a usage::Usage,
    handoff: &mut Handoff<'a>,
    mut admit: impl FnMut() -> io::Result<()>,
) -> io::Result<Vec<u8>> {
    let trace = std::sync::Arc::new(Trace::default());
    let result = run_traced(
        root, permit, input, controller, usage, handoff, &mut admit, &trace,
    );
    eprintln!("VM QA host stages {}", trace.json());
    result
}

#[allow(clippy::too_many_arguments)]
fn run_traced<'a>(
    root: &'a Path,
    permit: &Permit,
    input: &Input<'_>,
    controller: Option<&explore::Controller>,
    usage: &'a usage::Usage,
    handoff: &mut Handoff<'a>,
    mut admit: impl FnMut() -> io::Result<()>,
    trace: &std::sync::Arc<Trace>,
) -> io::Result<Vec<u8>> {
    if let Input::Batch { plan, archive } = input {
        if handoff.enabled() {
            admit()?;
            return trace.run(Stage::Guest, || {
                handoff.resume(plan, archive, permit, trace)
            });
        }
    }
    handoff.start(controller.is_some())?;
    let archive = input.archive();
    let digest = match input {
        Input::Standard { swift, .. } => hex(swift),
        Input::Batch { plan, .. } => plan.digest(),
    };
    let queued = Instant::now();
    // Keep the read-only job mounted until the guest relinquishes the slot.
    let dir;
    // Declare the guard first so teardown is charged on every exit path.
    let _occupied;
    let mut vm = trace.run(Stage::Queue, || {
        admit()?;
        claim_before(root, permit, &mut admit)
    })?;
    _occupied = usage.claim();
    vm.trace = Some(trace.clone());
    admit()?;
    eprintln!(
        "VM QA slot={} queue_ms={} source={} journey={}",
        vm.name,
        queued.elapsed().as_millis(),
        hex(archive),
        digest
    );
    dir = tempfile::tempdir_in(root)?;
    let job = dir.path().join("job");
    fs::create_dir(&job)?;
    fs::write(job.join("source.tar.gz"), archive)?;
    match input {
        Input::Standard { swift, .. } => {
            fs::write(
                job.join("Journey.swift"),
                if controller.is_some() {
                    explore::SOURCE
                } else {
                    swift
                },
            )?;
        }
        Input::Batch { plan, .. } => {
            require(
                controller.is_none(),
                "candidate batch does not accept interactive control",
            )?;
            serde_json::to_writer(File::create(job.join("Batch.json"))?, plan)?;
        }
    }
    trace.run(Stage::Clone, || {
        wait(
            tart(root, &["clone", "factory-base", vm.name]).spawn()?,
            90,
            permit,
        )
    })?;
    trace.run(Stage::Boot, || boot(&mut vm, &job, permit))?;
    trace.run(Stage::Guest, || {
        if let Some(controller) = controller {
            let mut runner = tart(
                root,
                &[
                    "exec",
                    vm.name,
                    "/Volumes/My Shared Files/kit/factory-vm",
                    if handoff.enabled() {
                        "--guest-candidate"
                    } else {
                        "--guest"
                    },
                ],
            )
            .spawn()?;
            let result = controller.drive(
                queued,
                || permit.active() && matches!(runner.try_wait(), Ok(None)),
                |index, action, timeout| {
                    // Frame actions through stdin. No mutable shared paths or
                    // private text in host or guest process arguments.
                    use std::io::Seek;
                    let mut input = tempfile::tempfile_in(root)?;
                    input.write_all(action)?;
                    input.write_all(b"\n")?;
                    input.rewind()?;
                    let mut step = tart(
                        root,
                        &[
                            "exec",
                            "-i",
                            vm.name,
                            "/Volumes/My Shared Files/kit/factory-vm",
                            "--guest-step",
                            &index.to_string(),
                        ],
                    );
                    step.stdin(input);
                    capture(step, timeout.as_secs(), permit, MAX_REPLY)
                },
            );
            if handoff.enabled() && result.as_deref().is_ok_and(|reply| reply == b"closed") {
                handoff::stop(&vm, runner, permit)?;
                handoff.park(vm, dir, _occupied, archive);
                return result;
            }
            let _ = runner.kill();
            let _ = runner.wait();
            return result;
        }
        collect(root, vm.name, permit, queued, input)
    })
}

fn collect(
    root: &Path,
    name: &str,
    permit: &Permit,
    queued: Instant,
    input: &Input<'_>,
) -> io::Result<Vec<u8>> {
    let exec = tart(
        root,
        &[
            "exec",
            name,
            "/Volumes/My Shared Files/kit/factory-vm",
            "--guest",
        ],
    );
    if let Input::Batch { plan, .. } = input {
        let bytes = capture(exec, batch::GUEST_TIMEOUT, permit, batch::MAX_BATCH_REPLY)?;
        let reply: batch::BatchReply = serde_json::from_slice(&bytes)?;
        reply.validate(plan)?;
        let passed = reply.scenarios.iter().filter(|s| s.evidence.passed).count();
        eprintln!(
            "VM QA slot={name} completed_journeys={} passed_journeys={passed} elapsed_ms={}",
            reply.scenarios.len(),
            queued.elapsed().as_millis()
        );
        return Ok(bytes);
    }
    let reply = capture(exec, 1200, permit, MAX_REPLY)?;
    let evidence: Evidence = serde_json::from_slice(&reply)?;
    eprintln!(
        "VM QA slot={} reported_pass={} attachments={} elapsed_ms={}",
        name,
        evidence.passed,
        evidence.images.len(),
        queued.elapsed().as_millis()
    );
    Ok(reply)
}

fn capture(mut exec: Command, timeout: u64, permit: &Permit, limit: usize) -> io::Result<Vec<u8>> {
    let mut child = exec.stdout(Stdio::piped()).spawn()?;
    let stdout = child.stdout.take().unwrap();
    let reader = thread::spawn(move || {
        let mut buf = Vec::new();
        stdout.take(limit as u64 + 1).read_to_end(&mut buf)?;
        require(buf.len() <= limit, "VM reply exceeded limit")?;
        Ok::<_, Error>(buf)
    });
    wait(child, timeout, permit)?;
    let reply = reader
        .join()
        .map_err(|_| Error::other("VM output interrupted"))??;
    Ok(reply)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::Ordering;
    #[test]
    fn exclusive_until_cleanup_and_cancel() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path();
        let permit = Permit::new();
        let a = claim(path, &permit).unwrap();
        let b = claim(path, &permit).unwrap();
        assert_ne!(a.name, b.name);
        let check = Permit::new();
        let cancel = check.clone();
        thread::scope(|scope| {
            let waiting = scope.spawn(|| claim(path, &check));
            thread::sleep(Duration::from_millis(50));
            assert!(!waiting.is_finished());
            cancel.0.store(false, Ordering::Release);
            assert!(waiting.join().unwrap().is_err());
        });
        fs::create_dir_all(path.join("vms/vms").join(a.name)).unwrap();
        let reusable = b.name;
        drop(a);
        drop(b);
        assert_eq!(claim(path, &permit).unwrap().name, reusable);
        let child = Command::new("sleep").arg("30").spawn().unwrap();
        assert!(wait(child, 60, &cancel).is_err());
    }
}

#[test]
fn restart_reclaims_only_confirmed_stopped_disks() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let bin = root.join("tart.app/Contents/MacOS/tart");
    fs::create_dir_all(bin.parent().unwrap()).unwrap();
    fs::write(
        &bin,
        r#"#!/bin/sh
case "$1:$2" in
get:factory-qa-1) echo '{"State":"running","Running":true}' ;;
get:factory-qa-2) echo '{"State":"stopped","Running":false}' ;;
delete:factory-qa-2) rmdir vms/vms/factory-qa-2 ;;
*) touch unexpected; exit 1 ;;
esac
"#,
    )
    .unwrap();
    fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
    for name in ["factory-qa-1", "factory-qa-2"] {
        fs::create_dir_all(root.join("vms/vms").join(name)).unwrap();
    }
    let permit = Permit::new();
    let cancel = permit.clone();
    let guest = thread::scope(|s| {
        s.spawn(move || {
            thread::sleep(Duration::from_secs(2));
            cancel.0.store(false, std::sync::atomic::Ordering::Release);
        });
        claim(root, &permit)
    })
    .unwrap();
    assert_eq!(guest.name, "factory-qa-2");
    assert!(!root.join("unexpected").exists());
    assert!(!root.join("vms/vms/factory-qa-2").exists());
    assert!(root.join("vms/vms/factory-qa-1").exists());
}

#[test]
fn newer_requests_cannot_race_the_oldest_waiter() {
    use std::sync::atomic::Ordering;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path();
    let oldest = Ticket::enter(path);
    let cancelled = Ticket::enter(path);
    let second = Ticket::enter(path);
    let other = Ticket::enter(&path.join("other"));
    assert!(other.first(&path.join("other")));
    assert!(!second.first(path));
    drop(cancelled);
    let permit = Permit::new();
    thread::scope(|scope| {
        let newer = scope.spawn(|| claim(path, &permit));
        let start = Instant::now();
        while WAITING
            .lock()
            .unwrap()
            .iter()
            .filter(|(pool, _)| pool == path)
            .count()
            != 3
        {
            assert!(start.elapsed() < Duration::from_secs(5));
            thread::yield_now();
        }
        drop(oldest);
        assert!(second.first(path));
        assert!(!newer.is_finished());
        drop(second);
        let guest = newer.join().unwrap().unwrap();
        let other_guest = claim(path, &permit).unwrap();
        assert_ne!(guest.name, other_guest.name);
    });
    permit.0.store(false, Ordering::Release);
    assert!(claim(path, &permit).is_err());
    let invalid = path.join("absent");
    assert!(claim(&invalid, &Permit::new()).is_err());
    assert!(Ticket::enter(&invalid).first(&invalid));
    assert!(Ticket::enter(path).first(path));
}
