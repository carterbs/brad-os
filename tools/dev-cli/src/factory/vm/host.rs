use super::broker::Permit;
use super::*;
use std::{
    net::Shutdown,
    os::{fd::OwnedFd, unix::net::UnixDatagram},
    process::Child,
    thread,
};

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
}
impl Drop for Guest<'_> {
    fn drop(&mut self) {
        if let Some(child) = &mut self.running {
            let _ = child.kill();
            let _ = child.wait();
        }
        // Never recycle a dirty disk, even when the executor died mid-request.
        // A failed deletion leaves the slot unavailable.
        if let Ok(child) = tart(self.root, &["delete", self.name]).spawn() {
            let _ = wait(child, 30, &Permit::new());
        }
    }
}
fn claim<'a>(root: &'a Path, permit: &Permit) -> io::Result<Guest<'a>> {
    let start = Instant::now();
    while start.elapsed().as_secs() < 1200 && permit.active() {
        for name in ["factory-qa-1", "factory-qa-2"] {
            let lock = File::options()
                .create(true)
                .truncate(false)
                .write(true)
                .open(root.join(format!("{name}.lock")))?;
            if lock.try_lock().is_err() || root.join("vms/vms").join(name).try_exists()? {
                continue;
            }
            return Ok(Guest {
                root,
                name,
                _lock: lock,
                running: None,
                online: std::sync::Arc::new(()),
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
    wait(
        tart(root, &["clone", "factory-base", name]).spawn()?,
        90,
        permit,
    )?;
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
pub(super) fn run(root: &Path, permit: &Permit, body: &[u8]) -> io::Result<Vec<u8>> {
    let (swift, archive) = unpack(body)?;
    let queued = Instant::now();
    let mut vm = claim(root, permit)?;
    eprintln!(
        "VM QA slot={} queue_ms={} source={} journey={}",
        vm.name,
        queued.elapsed().as_millis(),
        hex(archive),
        hex(swift)
    );
    let dir = tempfile::tempdir_in(root)?;
    let job = dir.path().join("job");
    fs::create_dir(&job)?;
    fs::write(job.join("source.tar.gz"), archive)?;
    fs::write(job.join("Journey.swift"), swift)?;
    boot(&mut vm, &job, permit)?;
    let mut exec = tart(
        root,
        &[
            "exec",
            vm.name,
            "/Volumes/My Shared Files/kit/factory-vm",
            "--guest",
        ],
    );
    let mut child = exec.stdout(Stdio::piped()).spawn()?;
    let stdout = child.stdout.take().unwrap();
    let reader = thread::spawn(move || {
        let mut buf = Vec::new();
        stdout.take(MAX_REPLY as u64 + 1).read_to_end(&mut buf)?;
        require(buf.len() <= MAX_REPLY, "VM reply exceeded limit")?;
        Ok::<_, Error>(buf)
    });
    wait(child, 1200, permit)?;
    let reply = reader
        .join()
        .map_err(|_| Error::other("VM output interrupted"))??;
    let evidence: Evidence = serde_json::from_slice(&reply)?;
    eprintln!(
        "VM QA slot={} reported_pass={} attachments={} elapsed_ms={}",
        vm.name,
        evidence.passed,
        evidence.images.len(),
        queued.elapsed().as_millis()
    );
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
