//! One stdio transport per MCP client. Worker profiles deny reads of the
//! registration directory. A socket name alone is insufficient. No lease, command,
//! checkout or sandbox setting is transmitted over this rendezvous.
use super::require;
use crate::runner::{spawn_in_process_group, terminate_process_group};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use std::{
    fs::{self, File},
    io::{self, Error, Read, Write},
    net::Shutdown,
    os::unix::{
        fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt},
        net::{UnixListener, UnixStream},
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::mpsc::{self, Receiver, RecvTimeoutError, Sender},
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

const TICK: Duration = Duration::from_millis(25);
const START: Duration = Duration::from_secs(120);

fn private_dir(dir: &Path) -> io::Result<()> {
    let meta = dir.symlink_metadata()?;
    require(
        dir.is_absolute()
            && dir.canonicalize()? == dir
            && meta.is_dir()
            && meta.uid() == rustix::process::geteuid().as_raw()
            && meta.mode() & 0o777 == 0o700,
        "invalid simulator relay directory",
    )
}

fn endpoint(path: &Path) -> io::Result<()> {
    private_dir(
        path.parent()
            .ok_or(Error::other("missing relay directory"))?,
    )?;
    let nonce = path
        .file_name()
        .and_then(|p| p.to_str())
        .and_then(|s| s.strip_prefix("m-"));
    let meta = path.symlink_metadata()?;
    require(
        nonce.is_some_and(|n| n.len() == 22 && URL_SAFE_NO_PAD.decode(n).is_ok())
            && meta.file_type().is_socket()
            && meta.nlink() == 1
            && meta.mode() & 0o777 == 0o600
            && meta.uid() == rustix::process::geteuid().as_raw(),
        "invalid simulator relay",
    )
}

// A known Unix socket can still be reachable under a filesystem deny rule.
// Generate a separate, single-use capability in an operator-only regular file.
const AUTH: Duration = Duration::from_millis(250);
struct Challenge {
    path: PathBuf,
    file: File,
    nonce: [u8; 32],
}

impl Challenge {
    fn issue(socket: &Path) -> io::Result<Self> {
        let mut nonce = [0; 32];
        File::open("/dev/urandom")?.read_exact(&mut nonce)?;
        let path = socket.with_extension("auth");
        let file = File::options()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)?;
        let mut auth = Self { path, file, nonce };
        auth.file.write_all(&auth.nonce)?;
        Ok(auth)
    }

    fn remove(&self) -> io::Result<()> {
        let current = self.path.symlink_metadata()?;
        let pinned = self.file.metadata()?;
        require(
            current.is_file() && current.ino() == pinned.ino() && current.dev() == pinned.dev(),
            "changed simulator challenge",
        )?;
        fs::remove_file(&self.path)
    }

    fn verify(&self, mut client: &UnixStream, deadline: Instant) -> io::Result<()> {
        let until = deadline.min(Instant::now() + AUTH);
        let mut received = [0u8; 32];
        let mut buf = &mut received[..];
        while !buf.is_empty() {
            let left = until.saturating_duration_since(Instant::now());
            require(!left.is_zero(), "simulator authorization timeout")?;
            client.set_read_timeout(Some(left))?;
            let count = client.read(buf)?;
            require(count != 0, "incomplete simulator authorization")?;
            buf = &mut buf[count..];
        }
        let mismatch = received
            .iter()
            .zip(&self.nonce)
            .fold(0u8, |diff, (a, b)| diff | (a ^ b));
        require(
            mismatch == 0 && Instant::now() < until,
            "simulator authorization refused",
        )?;
        client.set_read_timeout(None)
    }
}

impl Drop for Challenge {
    fn drop(&mut self) {
        let _ = self.remove();
    }
}

fn authenticated(path: &Path) -> io::Result<UnixStream> {
    use rustix::fs::{open, Mode, OFlags};
    endpoint(path)?;
    let mut file: File = open(
        path.with_extension("auth"),
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK,
        Mode::empty(),
    )?
    .into();
    let meta = file.metadata()?;
    require(
        meta.is_file()
            && meta.uid() == rustix::process::geteuid().as_raw()
            && meta.nlink() == 1
            && meta.mode() & 0o777 == 0o600
            && meta.len() == 32,
        "invalid simulator challenge",
    )?;
    let mut bytes = [0; 32];
    file.read_exact(&mut bytes)?;
    let mut client = UnixStream::connect(path)?;
    client.set_write_timeout(Some(AUTH))?;
    client.write_all(&bytes)?;
    client.set_write_timeout(None)?;
    Ok(client)
}

struct Pending {
    listener: UnixListener,
    path: PathBuf,
    inode: u64,
    challenge: Challenge,
}

impl Drop for Pending {
    fn drop(&mut self) {
        if self
            .path
            .symlink_metadata()
            .is_ok_and(|m| m.ino() == self.inode && m.file_type().is_socket())
        {
            let _ = fs::remove_file(&self.path);
        }
    }
}

impl Pending {
    fn bind(private: &Path) -> io::Result<Self> {
        private_dir(private)?;
        let mut nonce = [0_u8; 16];
        File::open("/dev/urandom")?.read_exact(&mut nonce)?;
        let path = private.join(format!("m-{}", URL_SAFE_NO_PAD.encode(nonce)));
        require(
            path.as_os_str().len() < 104,
            "simulator relay path too long",
        )?;
        let challenge = Challenge::issue(&path)?;
        let listener = UnixListener::bind(&path)?;
        let inode = path.symlink_metadata()?.ino();
        let pending = Self {
            listener,
            path,
            inode,
            challenge,
        };
        fs::set_permissions(&pending.path, fs::Permissions::from_mode(0o600))?;
        pending.listener.set_nonblocking(true)?;
        Ok(pending)
    }

    fn accept(self, shutdown: &Receiver<()>, deadline: Instant) -> io::Result<UnixStream> {
        while Instant::now() < deadline
            && matches!(shutdown.try_recv(), Err(mpsc::TryRecvError::Empty))
        {
            match self.listener.accept() {
                Ok((client, _)) => {
                    client.set_nonblocking(false)?;
                    if self.challenge.verify(&client, deadline).is_err() {
                        continue;
                    }
                    require(
                        matches!(shutdown.try_recv(), Err(mpsc::TryRecvError::Empty)),
                        "simulator registration revoked",
                    )?;
                    self.challenge.remove()?;
                    // Remove access before spawning. Closing the listener also
                    // drops any connections already queued behind this one.
                    endpoint(&self.path)?;
                    require(
                        self.path.symlink_metadata()?.ino() == self.inode,
                        "replaced simulator relay",
                    )?;
                    fs::remove_file(&self.path)?;
                    return Ok(client);
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => (),
                Err(e) => return Err(e),
            }
            if !matches!(shutdown.recv_timeout(TICK), Err(RecvTimeoutError::Timeout)) {
                break;
            }
        }
        Err(Error::other("simulator registration ended"))
    }
}

pub(in crate::factory) struct Registration {
    path: PathBuf,
    shutdown: Sender<()>,
    worker: Option<JoinHandle<()>>,
}

impl Registration {
    // The caller constructs and verifies the pinned sandbox command. It
    // retains this handle with the assignment until ownership ends.
    pub(in crate::factory) fn new(private: &Path, mut command: Command) -> io::Result<Self> {
        let program = Path::new(command.get_program());
        require(
            program.is_absolute() && program.symlink_metadata()?.is_file(),
            "invalid sandbox executable",
        )?;
        let pending = Pending::bind(private)?;
        let path = pending.path.clone();
        let (shutdown, run) = mpsc::channel();
        let deadline = Instant::now() + START;
        let worker = thread::Builder::new().spawn(move || {
            if let Ok(client) = pending.accept(&run, deadline) {
                let _ = supervise(client, &mut command, &run);
            }
        })?;
        Ok(Self {
            path,
            shutdown,
            worker: Some(worker),
        })
    }
    pub(in crate::factory) fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for Registration {
    fn drop(&mut self) {
        let _ = self.shutdown.send(());
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

// A peer may wait for a reply after just a few bytes. Forward each
// successful read before reading again, including on Linux socket/pipe pairs.
fn forward(input: &mut impl Read, output: &mut impl Write) -> io::Result<()> {
    let mut bytes = [0u8; 16384];
    loop {
        match input.read(&mut bytes) {
            Ok(0) => return Ok(()),
            Ok(n) => {
                output.write_all(&bytes[..n])?;
                output.flush()?;
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
}

fn supervise(client: UnixStream, command: &mut Command, run: &Receiver<()>) -> io::Result<()> {
    let mut source = client.try_clone()?;
    let mut dest = client.try_clone()?;
    command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let (mut child, group) = spawn_in_process_group(command)?;
    let mut input = child.stdin.take().unwrap();
    let mut output = child.stdout.take().unwrap();
    // Relay EOF closes the child's stdin. Only wait briefly for an orderly
    // exit before terminating the owned process group, including pending I/O.
    let incoming = thread::Builder::new().spawn(move || forward(&mut source, &mut input));
    let outgoing = thread::Builder::new().spawn(move || forward(&mut output, &mut dest));
    if let (Ok(rx), Ok(tx)) = (&incoming, &outgoing) {
        let mut closing = None;
        while !tx.is_finished() && matches!(run.recv_timeout(TICK), Err(RecvTimeoutError::Timeout))
        {
            if (rx.is_finished() || !matches!(child.try_wait(), Ok(None)))
                && Instant::now()
                    >= *closing.get_or_insert_with(|| Instant::now() + Duration::from_millis(500))
            {
                break;
            }
        }
    }
    let _ = client.shutdown(Shutdown::Both);
    terminate_process_group(&mut child, group, Duration::from_millis(250));
    Ok(())
}

fn pipe(
    stream: UnixStream,
    mut input: impl Read + Send + 'static,
    mut output: impl Write,
) -> io::Result<()> {
    let mut source = stream.try_clone()?;
    thread::Builder::new().spawn(move || {
        let _ = forward(&mut input, &mut source);
        let _ = source.shutdown(Shutdown::Write);
    })?;
    forward(&mut &stream, &mut output)?;
    output.flush()
}

pub(in crate::factory) fn connect(path: &Path) -> io::Result<()> {
    pipe(authenticated(path)?, io::stdin(), io::stdout().lock())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn forwards_each_short_read_before_the_peer_sends_more() {
        let (mut a, mut b) = UnixStream::pair().unwrap();
        b.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let mut reader = a.try_clone().unwrap();
        let worker = thread::spawn(move || forward(&mut reader, &mut io::BufWriter::new(&mut a)));
        for byte in b"ab" {
            b.write_all(&[*byte]).unwrap();
            let mut reply = [0];
            b.read_exact(&mut reply).unwrap();
            assert_eq!(reply, [*byte]);
        }
        b.shutdown(Shutdown::Write).unwrap();
        worker.join().unwrap().unwrap();
        assert!(forward(&mut &b"x"[..], &mut &mut [][..]).is_err());
    }

    fn echo_fixture() -> Command {
        // Echo each read immediately, even without a newline or EOF.
        let mut command = Command::new(fs::canonicalize("/usr/bin/python3").unwrap());
        command.args([
            "-I",
            "-u",
            "-c",
            "import os\nwhile data := os.read(0, 1024): os.write(1, data)",
        ]);
        command
    }

    fn private() -> tempfile::TempDir {
        let dir = tempfile::tempdir_in("/tmp").unwrap();
        fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
        dir
    }

    #[test]
    fn endpoint_rejects_nonprivate_paths_other_sockets_and_replacements() {
        let dir = private();
        let root = dir.path().canonicalize().unwrap();
        assert!(Registration::new(&root, Command::new("cat")).is_err());
        let linked = root.join("linked-cat");
        symlink("/bin/cat", &linked).unwrap();
        assert!(Registration::new(&root, Command::new(linked)).is_err());
        let alias = root.join("alias");
        symlink(&root, &alias).unwrap();
        assert!(private_dir(&alias).is_err());
        let path = root.join("other");
        let _listener = UnixListener::bind(&path).unwrap();
        assert!(connect(&path).is_err());
        let over = root.join("a".repeat(80));
        fs::create_dir(&over).unwrap();
        fs::set_permissions(&over, fs::Permissions::from_mode(0o700)).unwrap();
        assert!(Pending::bind(&over).is_err());

        let pending = Pending::bind(&root).unwrap();
        let path = pending.path.clone();
        endpoint(&path).unwrap();
        fs::remove_file(&path).unwrap();
        fs::write(&path, "replacement").unwrap();
        drop(pending);
        assert_eq!(fs::read(&path).unwrap(), b"replacement");
        assert!(connect(&path).is_err());
        fs::set_permissions(&root, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(Pending::bind(&root).is_err());
    }

    #[test]
    fn pending_relay_expires_or_revokes_before_launch() {
        let dir = private();
        let root = dir.path().canonicalize().unwrap();
        let pending = Pending::bind(&root).unwrap();
        let path = pending.path.clone();
        let (_tx, rx) = mpsc::channel();
        assert!(pending.accept(&rx, Instant::now()).is_err());
        assert!(!path.exists());
        assert!(!path.with_extension("auth").exists());

        let registration = Registration::new(&root, echo_fixture()).unwrap();
        let path = registration.path().to_owned();
        drop(registration);
        assert!(!path.exists());
        assert!(!path.with_extension("auth").exists());
    }

    #[test]
    fn two_independent_clients_reject_replay_and_revoke_only_the_owner() {
        let dir = private();
        let root = dir.path().canonicalize().unwrap();
        let register = || Registration::new(&root, echo_fixture()).unwrap();
        let first = register();
        let second = register();
        assert_ne!(first.path(), second.path());
        let open = |path: &Path| {
            let stream = authenticated(path).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            stream
        };
        let mut a = open(first.path());
        let mut b = open(second.path());
        a.write_all(b"alpha\n").unwrap();
        b.write_all(b"bravo\n").unwrap();
        let mut result = [0; 6];
        a.read_exact(&mut result).unwrap();
        assert_eq!(&result, b"alpha\n");
        assert!(UnixStream::connect(first.path()).is_err());
        drop(first);
        assert_eq!(a.read(&mut result).unwrap(), 0);
        b.read_exact(&mut result).unwrap();
        assert_eq!(&result, b"bravo\n");
        b.write_all(b"again\n").unwrap();
        b.read_exact(&mut result).unwrap();
        assert_eq!(&result, b"again\n");
        drop(b);
        let deadline = Instant::now() + Duration::from_secs(5);
        while !second.worker.as_ref().unwrap().is_finished() {
            assert!(Instant::now() < deadline);
            thread::sleep(TICK);
        }
    }

    #[test]
    fn wrong_truncated_and_idle_clients_cannot_consume_the_registration() {
        let dir = private();
        let root = dir.path().canonicalize().unwrap();
        let registration = Registration::new(&root, echo_fixture()).unwrap();
        let path = registration.path();
        let marker = path.with_extension("auth");
        assert_eq!(marker.metadata().unwrap().mode() & 0o777, 0o600);
        assert!(Challenge::issue(path).is_err());
        for bytes in [&b"short"[..], &[0u8; 32][..], &[][..]] {
            let mut invalid = UnixStream::connect(path).unwrap();
            invalid
                .set_read_timeout(Some(Duration::from_secs(4)))
                .unwrap();
            if !bytes.is_empty() {
                invalid.write_all(bytes).unwrap();
                invalid.shutdown(Shutdown::Write).unwrap();
            }
            let mut response = [0; 1];
            assert_eq!(invalid.read(&mut response).unwrap(), 0);
            assert!(marker.is_file() && path.exists());
        }
        let mut valid = authenticated(path).unwrap();
        valid
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        valid.write_all(b"ok").unwrap();
        let mut answer = [0; 2];
        valid.read_exact(&mut answer).unwrap();
        assert_eq!(&answer, b"ok");
        assert!(!marker.exists() && !path.exists());
        assert!(authenticated(path).is_err());
    }

    #[test]
    fn altered_marker_is_never_followed_or_deleted() {
        let dir = private();
        let root = dir.path().canonicalize().unwrap();
        let pending = Pending::bind(&root).unwrap();
        let marker = pending.path.with_extension("auth");
        let replacement = root.join("replacement");
        fs::set_permissions(&marker, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(authenticated(&pending.path).is_err());
        fs::rename(&marker, &replacement).unwrap();
        symlink(&replacement, &marker).unwrap();
        assert!(authenticated(&pending.path).is_err());
        drop(pending);
        assert!(marker.is_symlink() && replacement.is_file());
    }

    #[test]
    fn relay_preserves_both_streams_and_finishes_on_eof() {
        let (app, host) = UnixStream::pair().unwrap();
        let echo = thread::spawn(move || {
            let mut input = &host;
            let mut output = &host;
            io::copy(&mut input, &mut output).unwrap();
        });
        let mut result = Vec::new();
        pipe(app, &b"one\ntwo\n"[..], &mut result).unwrap();
        echo.join().unwrap();
        assert_eq!(result, b"one\ntwo\n");
    }
}
