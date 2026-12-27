//! Local fixture that runs the real supervisor and broker with a simulated
//! guest executable. Candidate authentication and proof collection stay intact.

use super::*;
use std::{
    os::unix::fs::FileTypeExt,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    thread::JoinHandle,
};

pub(in crate::factory) struct Broker {
    running: Arc<AtomicBool>,
    server: Option<JoinHandle<io::Result<()>>>,
}

impl Broker {
    pub(in crate::factory) fn stop(mut self) -> io::Result<()> {
        self.stop_inner()
    }

    fn stop_inner(&mut self) -> io::Result<()> {
        self.running.store(false, Ordering::Release);
        if let Some(server) = self.server.take() {
            server
                .join()
                .map_err(|_| Error::other("synthetic QA supervisor panicked"))??;
        }
        Ok(())
    }
}

impl Drop for Broker {
    fn drop(&mut self) {
        let _ = self.stop_inner();
    }
}

fn create_private(path: &Path) -> io::Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)?;
    private(path)
}

pub(in crate::factory) fn start(root: &Path, reply_bytes: &[u8]) -> io::Result<Broker> {
    // Refuse to create a fixture anywhere near the installed factory pool.
    let temp = Path::new("/tmp").canonicalize()?;
    require(
        root.starts_with(&temp) && root != temp,
        "test pool must be disposable",
    )?;
    create_private(root)?;
    for name in ["candidate-owners", "candidate-receipts", "receipts"] {
        create_private(&root.join(name))?;
    }
    for entry in ["qualified", "qa.sock", "tart.app"] {
        match root.join(entry).symlink_metadata() {
            Err(error) if error.kind() == io::ErrorKind::NotFound => (),
            Err(error) => return Err(error),
            Ok(_) => return Err(Error::other("test pool already used")),
        }
    }
    integration::synthetic_guest(root);
    for input in qualification::INPUTS {
        let path = root.join(input);
        if !path.try_exists()? {
            fs::create_dir_all(path.parent().expect("input has a directory"))?;
            File::options().write(true).create_new(true).open(path)?;
        }
    }
    let mut reply = File::options()
        .write(true)
        .create_new(true)
        .open(root.join("supervised.json"))?;
    reply.write_all(reply_bytes)?;
    let mut pin = File::options()
        .write(true)
        .create_new(true)
        .open(root.join("qualified"))?;
    pin.write_all(qualification::version(root)?.as_bytes())?;

    let running = Arc::new(AtomicBool::new(true));
    let keep_running = running.clone();
    let path = root.to_owned();
    let server = thread::spawn(move || {
        serve_at(
            &path,
            &path,
            || Ok(Snapshot::default()),
            || keep_running.load(Ordering::Acquire),
        )
    });
    let mut broker = Broker {
        running,
        server: Some(server),
    };
    let started = Instant::now();
    while started.elapsed() < Duration::from_secs(4) {
        if root
            .join("qa.sock")
            .symlink_metadata()
            .is_ok_and(|m| m.file_type().is_socket())
        {
            return Ok(broker);
        }
        if broker.server.as_ref().is_some_and(JoinHandle::is_finished) {
            broker.stop_inner()?;
            return Err(Error::other(
                "synthetic QA supervisor exited before readiness",
            ));
        }
        thread::sleep(Duration::from_millis(10));
    }
    Err(Error::other("synthetic QA supervisor readiness timed out"))
}
