//! Owns the diagnostic runner and synthetic services in a disposable guest.
use super::*;
use crate::runner::{spawn_in_process_group, terminate_process_group, ProcessGroup};
use std::process::Child;

struct Process {
    child: Child,
    group: Option<ProcessGroup>,
}

impl Process {
    fn spawn(mut command: Command) -> io::Result<Self> {
        let (child, group) = spawn_in_process_group(&mut command)?;
        Ok(Self {
            child,
            group: Some(group),
        })
    }

    fn stop(&mut self) -> io::Result<()> {
        if let Some(group) = self.group.take() {
            terminate_process_group(&mut self.child, group, Duration::from_secs(2));
        }
        self.child.wait().map(|_| ())
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.stop();
    }
}

pub(super) struct Backend {
    processes: Vec<Process>,
    pub(super) meals: Option<meals::Server>,
}

impl Backend {
    pub(super) fn new() -> Self {
        Self {
            processes: Vec::with_capacity(3),
            meals: None,
        }
    }

    pub(super) fn start(&mut self, command: Command) -> io::Result<()> {
        self.processes.push(Process::spawn(command)?);
        Ok(())
    }

    pub(super) fn stop(self) -> io::Result<()> {
        // Stop clients before starting a fresh emulator and API. A process
        // reported as stopped must also have released its loopback port.
        for mut service in self.processes.into_iter().rev() {
            service.stop()?;
        }
        drop(self.meals);
        for port in [18221, 18223, 18224] {
            match std::net::TcpStream::connect((std::net::Ipv4Addr::LOCALHOST, port)) {
                Err(e) if e.kind() == io::ErrorKind::ConnectionRefused => (),
                _ => return Err(Error::other("synthetic service still reachable")),
            }
        }
        Ok(())
    }
}

fn launch_runner(dest: &str) -> io::Result<Process> {
    let mut command = phone_test_command("test-without-building", dest);
    command.args([
        "-test-timeouts-enabled",
        "YES",
        "-default-test-execution-time-allowance",
        "1200",
    ]);
    Process::spawn(logged_command(command)?.0)
}

fn reset(
    id: &str,
    dest: &str,
    mut runner: Process,
    backend: Backend,
) -> io::Result<(Process, Backend)> {
    runner.stop()?;
    // Shut down before stopping services so background app tasks cannot
    // repopulate the new database. Erase removes even state outside the
    // app container, including Keychain, permissions, and HealthKit.
    let simctl = |args: &[&str]| logged(cmd("/usr/bin/xcrun", args), false);
    simctl(&["simctl", "shutdown", id])?;
    backend.stop()?;
    fs::remove_dir_all("otel")?;
    simctl(&["simctl", "erase", id])?;
    simctl(&["simctl", "boot", id])?;
    let backend = start_backend()?;
    simctl(&["simctl", "bootstatus", id, "-b"])?;
    install_phone(id)?;
    launch_phone(id)?;
    Ok((launch_runner(dest)?, backend))
}

pub(super) fn drive(id: &str, dest: &str, backend: Backend, trace: &Trace) -> io::Result<()> {
    drive_until_stop(id, dest, backend, trace, false).map(drop)
}

pub(super) fn drive_candidate(
    id: &str,
    dest: &str,
    backend: Backend,
    trace: &Trace,
) -> io::Result<Backend> {
    drive_until_stop(id, dest, backend, trace, true)
}

fn drive_until_stop(
    id: &str,
    dest: &str,
    backend: Backend,
    trace: &Trace,
    candidate: bool,
) -> io::Result<Backend> {
    trace.with_log(Stage::PhoneUi, "qa.log", || {
        logged(phone_test_command("build-for-testing", dest), false)
    })?;
    let runner = launch_runner(dest)?;
    let phone = Path::new("explore-phone");
    fs::write(phone, id)?;
    if candidate {
        File::options()
            .create_new(true)
            .write(true)
            .open("candidate-diagnostic")?;
    }
    let mut session = Some((runner, backend));
    let mut generation = 0;
    loop {
        let (runner, _) = session.as_mut().expect("active diagnostic runner");
        require(
            runner.child.try_wait()?.is_none(),
            "exploratory XCTest exited",
        )?;
        if candidate && Path::new("candidate-handoff").try_exists()? {
            let (mut runner, backend) = session.take().expect("active diagnostic runner");
            runner.stop()?;
            return Ok(backend);
        }
        serve_reset(Path::new("."), &mut generation, || {
            let (runner, backend) = session.take().expect("active diagnostic runner");
            session = Some(reset(id, dest, runner, backend)?);
            Ok(())
        })?;
        sleep(Duration::from_millis(100));
    }
}

fn serve_reset(
    work: &Path,
    generation: &mut u32,
    reset: impl FnOnce() -> io::Result<()>,
) -> io::Result<()> {
    let requested = work.join("reset-request");
    if !requested.try_exists()? {
        return Ok(());
    }
    let index = fs::read_to_string(&requested)?
        .parse::<u32>()
        .map_err(Error::other)?;
    require(index > *generation, "stale scenario reset")?;
    let ready = work.join("reset-ready");
    require(!ready.try_exists()?, "reset acknowledgement outstanding")?;
    fs::remove_file(requested)?;
    reset()?;
    *generation = index;
    let mut ack = tempfile::NamedTempFile::new_in(work)?;
    write!(ack, "{generation}")?;
    ack.persist_noclobber(ready)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reset_acknowledges_only_completed_new_scenarios() {
        let work = tempfile::tempdir().unwrap();
        let work = work.path();
        let request = work.join("reset-request");
        let ready = work.join("reset-ready");
        let mut generation = 0;
        serve_reset(work, &mut generation, || panic!("unexpected reset")).unwrap();
        fs::write(&request, "invalid").unwrap();
        assert!(serve_reset(work, &mut generation, || panic!("unexpected reset")).is_err());
        fs::write(&request, "2").unwrap();
        assert!(serve_reset(work, &mut generation, || Err(Error::other(
            "restart failed"
        )))
        .is_err());
        assert_eq!(generation, 0);
        assert!(!ready.exists());
        fs::write(&request, "2").unwrap();
        serve_reset(work, &mut generation, || Ok(())).unwrap();
        assert_eq!(generation, 2);
        assert_eq!(fs::read_to_string(&ready).unwrap(), "2");
        fs::write(&request, "3").unwrap();
        assert!(serve_reset(work, &mut generation, || panic!(
            "unconsumed acknowledgement"
        ))
        .is_err());
        fs::remove_file(&ready).unwrap();
        fs::write(&request, "2").unwrap();
        assert!(serve_reset(work, &mut generation, || panic!("stale request")).is_err());
        fs::write(&request, "9").unwrap();
        serve_reset(work, &mut generation, || Ok(())).unwrap();
        assert_eq!(fs::read_to_string(&ready).unwrap(), "9");
    }

    #[test]
    fn stops_and_reaps_owned_subprocess_before_replacement() {
        let mut command = Command::new("/bin/sleep");
        command.arg("10");
        let mut process = Process::spawn(command).unwrap();
        assert!(process.child.try_wait().unwrap().is_none());
        process.stop().unwrap();
        assert!(process.child.try_wait().unwrap().is_some());
        assert!(process.group.is_none());
    }
}
