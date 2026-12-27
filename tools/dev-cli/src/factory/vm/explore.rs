//! Diagnostic-only simulator interactions. These frames are never evidence.
use super::*;

mod mcp;
mod telemetry;
#[cfg(test)]
mod tests;

pub(super) fn serve() -> io::Result<()> {
    mcp::serve(None, None)
}
pub(super) fn assigned(
    issue: &str,
    run: &str,
    head: &str,
    dev: &str,
    ino: &str,
    tree: Option<&str>,
) -> io::Result<()> {
    use std::os::unix::fs::MetadataExt;
    let parse = |s: &str| {
        s.parse::<u64>()
            .map_err(|_| Error::other("invalid worker registration"))
    };
    let root = std::env::current_dir()?;
    let pin = File::open(&root)?;
    let m = pin.metadata()?;
    require(
        (m.dev(), m.ino()) == (parse(dev)?, parse(ino)?),
        "job replaced",
    )?;
    let candidate = tree
        .map(|tree| checkout::Candidate::new(&root, tree))
        .transpose()?;
    let assignment = checkout::Assignment {
        root,
        issue: parse(issue)?,
        run: parse(run)?,
        head: head.into(),
    };
    mcp::serve(Some((assignment, pin)), candidate)
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "operation", rename_all = "snake_case", deny_unknown_fields)]
enum Action {
    Inspect {},
    Reset {},
    TapId { frame: u32, label: String },
    TapAt { frame: u32, x: f64, y: f64 },
    TypeFocused { frame: u32, text: String },
    Tap { element: Element, label: String },
    Type { label: String, text: String },
    Swipe { direction: Direction },
    Stop {},
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Element {
    Button,
    StaticText,
    TextField,
    Cell,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Direction {
    Up,
    Down,
    Left,
    Right,
}

fn action(bytes: &[u8]) -> io::Result<Action> {
    let action: Action =
        serde_json::from_slice(bytes).map_err(|_| Error::other("invalid simulator action"))?;
    let valid = |s: &str| !s.trim().is_empty() && s.len() <= 256 && !s.contains(char::is_control);
    let ok = match &action {
        Action::TapAt { x, y, .. } => *x > 0.0 && *x < 1.0 && *y > 0.0 && *y < 1.0,
        Action::TypeFocused { text, .. } => valid(text),
        Action::TapId { label, .. } | Action::Tap { label, .. } => valid(label),
        Action::Type { label, text } => valid(label) && valid(text),
        _ => true,
    };
    require(ok, "invalid simulator coordinates, label or text")?;
    Ok(action)
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Frame {
    image: String,
    hierarchy: String,
}

const LIMIT: usize = 4 << 20;
pub(super) const SOURCE: &[u8] = include_bytes!("explore/Explore.swift");

fn bounded(path: &Path, limit: usize) -> io::Result<Vec<u8>> {
    let mut data = Vec::new();
    File::open(path)?
        .take(limit as u64 + 1)
        .read_to_end(&mut data)?;
    require(
        !data.is_empty() && data.len() <= limit,
        "invalid diagnostic size",
    )?;
    Ok(data)
}

#[derive(Serialize)]
struct Step {
    index: u32,
    command: Action,
}

fn exchange(folder: &Path, index: u32, command: Action) -> io::Result<Frame> {
    let hierarchy = folder.join(format!("tree-{index}.txt"));
    let request = folder.join("request.json");
    if !hierarchy.try_exists()? && !request.try_exists()? {
        let mut temp = tempfile::NamedTempFile::new_in(folder)?;
        serde_json::to_writer(&mut temp, &Step { index, command })?;
        temp.persist_noclobber(request)?;
    }
    let started = Instant::now();
    while !hierarchy.try_exists()? {
        require(
            started.elapsed().as_secs() < 25,
            "simulator response timeout",
        )?;
        std::thread::sleep(Duration::from_millis(100));
    }
    let image = folder.join(format!("image-{index}.png"));
    let frame = Frame {
        image: STANDARD.encode(bounded(&image, LIMIT)?),
        hierarchy: String::from_utf8_lossy(&bounded(&hierarchy, 65536)?).into_owned(),
    };
    fs::remove_file(hierarchy)?;
    fs::remove_file(image)?;
    Ok(frame)
}

// Only inside the offline guest. The phone was created by this guest run.
// No caller-supplied device, path, process name or argument enters simctl.
pub(super) fn step(index: u32) -> io::Result<()> {
    step_in(
        index,
        Path::new("/Volumes/My Shared Files/job"),
        Path::new("/private/tmp/qa/explore-phone"),
        output,
        io::stdin(),
        io::stdout(),
    )
}

fn step_in(
    index: u32,
    job: &Path,
    phone: &Path,
    mut resolve: impl FnMut(&mut Command) -> io::Result<Vec<u8>>,
    input: impl Read,
    writer: impl Write,
) -> io::Result<()> {
    require(
        fs::read(job.join("Journey.swift"))? == SOURCE,
        "unexpected journey",
    )?;
    let device = fs::read_to_string(phone)?;
    require(
        device.trim().len() == 36
            && device
                .trim()
                .bytes()
                .all(|b| b.is_ascii_hexdigit() || b == b'-'),
        "invalid simulator identifier",
    )?;
    let mut bytes = Vec::new();
    use io::BufRead;
    io::BufReader::new(input.take(4097)).read_until(b'\n', &mut bytes)?;
    require(bytes.len() <= 4096, "oversized action")?;
    let mut command = action(&bytes)?;
    let reset = matches!(command, Action::Reset {});
    if reset {
        require(index > 0, "inspect before resetting")?;
        reset_guest(
            phone
                .parent()
                .ok_or(Error::other("invalid exploration directory"))?,
            index,
        )?;
        command = Action::Inspect {};
    }
    let started = Instant::now();
    let folder = loop {
        let path = resolve(Command::new("/usr/bin/xcrun").args([
            "simctl",
            "get_app_container",
            device.trim(),
            "local.qa.Checks.xctrunner",
            "data",
        ]));
        match path {
            Err(_) if reset && started.elapsed() < Duration::from_secs(55) => {
                std::thread::sleep(Duration::from_millis(100));
            }
            other => {
                let path = other?;
                let folder =
                    Path::new(std::str::from_utf8(&path).map_err(Error::other)?.trim()).join("tmp");
                require(folder.is_absolute(), "invalid simulator container")?;
                if reset && !folder.join("runner-ready").is_file() {
                    require(
                        started.elapsed() < Duration::from_secs(55),
                        "fresh runner did not start",
                    )?;
                    std::thread::sleep(Duration::from_millis(200));
                    continue;
                }
                break folder;
            }
        }
    };
    serde_json::to_writer(writer, &exchange(&folder, index, command)?)?;
    Ok(())
}

fn reset_guest(work: &Path, index: u32) -> io::Result<()> {
    let ready = work.join("reset-ready");
    require(
        !ready.try_exists()?,
        "unexpected scenario reset acknowledgement",
    )?;
    let mut temp = tempfile::NamedTempFile::new_in(work)?;
    write!(temp, "{index}")?;
    temp.persist_noclobber(work.join("reset-request"))?;
    let start = Instant::now();
    while !ready.try_exists()? {
        require(
            start.elapsed() < Duration::from_secs(125),
            "scenario reset timed out",
        )?;
        std::thread::sleep(Duration::from_millis(100));
    }
    require(
        fs::read_to_string(&ready)? == index.to_string(),
        "wrong scenario reset acknowledgement",
    )?;
    fs::remove_file(ready)
}

pub(super) const CONTROL: &[u8] = b"\0factory-control-v1";

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Input {
    session: String,
    index: u32,
    command: Action,
}

pub(super) fn control(dir: &Path, command: &str) -> io::Result<()> {
    let lease = std::env::var(ENV).map_err(|_| Error::other("no VM lease"))?;
    control_with(&lease, dir, command, Path::new("."))
}

#[derive(Debug)]
struct StaleTree;
impl std::fmt::Display for StaleTree {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("stale_tree. Stop and start a new simulator for the changed staged tree.")
    }
}
impl std::error::Error for StaleTree {}

fn control_with(lease: &str, dir: &Path, command: &str, repo: &Path) -> io::Result<()> {
    control_for(lease, dir, command, repo, None)
}

fn control_for(
    lease: &str,
    dir: &Path,
    command: &str,
    repo: &Path,
    pinned_tree: Option<&str>,
) -> io::Result<()> {
    let session = fs::read_to_string(dir.join("session"))?;
    let tree = fs::read_to_string(dir.join("tree"))?;
    let command = action(command.as_bytes())?;
    // A stale build must still be releasable by its original owner.
    if !matches!(command, Action::Stop {}) {
        if source_tree(repo, pinned_tree)? != tree {
            return Err(Error::other(StaleTree));
        }
    }
    let next = dir.join("next");
    let index = fs::read_to_string(&next)?
        .parse::<u32>()
        .map_err(Error::other)?;
    let input = Input {
        session,
        index,
        command,
    };
    let mut file = tempfile::NamedTempFile::new_in(dir)?;
    file.write_all(&(CONTROL.len() as u32).to_be_bytes())?;
    file.write_all(CONTROL)?;
    serde_json::to_writer(&mut file, &input)?;

    let reply = send(lease, file.path(), &tree)?;
    if matches!(input.command, Action::Stop {}) {
        require(reply == b"closed", "session closure not confirmed")?;
        return Ok(());
    }
    save(dir, index, &reply)?;
    fs::write(
        next,
        index
            .checked_add(1)
            .ok_or(Error::other("sequence overflow"))?
            .to_string(),
    )?;
    eprintln!("Diagnostic frame {index} saved");
    Ok(())
}

fn save(dir: &Path, index: u32, bytes: &[u8]) -> io::Result<()> {
    let frame: Frame = serde_json::from_slice(bytes)?;
    let image = STANDARD.decode(frame.image).map_err(Error::other)?;
    require(
        image.starts_with(b"\x89PNG\r\n\x1a\n")
            && image.len() <= LIMIT
            && !frame.hierarchy.is_empty()
            && frame.hierarchy.len() <= 65536,
        "invalid diagnostic frame",
    )?;
    fs::write(dir.join(format!("frame-{index}.png")), image)?;
    fs::write(dir.join(format!("frame-{index}.txt")), frame.hierarchy)
}

pub(super) fn start(dir: &Path) -> io::Result<()> {
    let lease = std::env::var(ENV).map_err(|_| Error::other("no VM lease"))?;
    start_with(&lease, dir, Path::new("."))
}

fn start_with(lease: &str, dir: &Path, repo: &Path) -> io::Result<()> {
    start_for(lease, dir, repo, None)
}

fn source_tree(repo: &Path, pinned_tree: Option<&str>) -> io::Result<String> {
    if let Some(tree) = pinned_tree {
        checkout::exact_tree(repo, tree).map_err(|_| Error::other(StaleTree))?;
        return Ok(tree.to_owned());
    }
    let result = git_output(
        Command::new("/usr/bin/git")
            .current_dir(repo)
            .env_remove(ENV)
            .arg("write-tree"),
        "staged tree",
    )?;
    Ok(String::from_utf8(result)
        .map_err(Error::other)?
        .trim()
        .to_owned())
}

fn start_for(lease: &str, dir: &Path, repo: &Path, pinned_tree: Option<&str>) -> io::Result<()> {
    let tree = source_tree(repo, pinned_tree)?;
    let mut git = if pinned_tree.is_some() {
        checkout::pinned_git(repo)
    } else {
        let mut git = Command::new("/usr/bin/git");
        git.current_dir(repo).env_remove(ENV);
        git
    };
    let archive = git_output(
        git.args(archive_args(&tree, pinned_tree.is_some())),
        "staged archive",
    )?;
    require(archive.len() <= MAX_SOURCE, "archive too large")?;
    let mut nonce = [0; 16];
    File::open("/dev/urandom")?.read_exact(&mut nonce)?;
    let session = hex(&nonce);
    use std::os::unix::fs::DirBuilderExt;
    fs::DirBuilder::new().mode(0o700).create(dir)?;
    fs::write(dir.join("session"), &session)?;
    fs::write(dir.join("tree"), &tree)?;
    fs::write(dir.join("next"), "0")?;
    let mut body = tempfile::NamedTempFile::new_in(dir)?;
    let marker = format!("\0factory-explore-v1 {session}");
    body.write_all(&(marker.len() as u32).to_be_bytes())?;
    body.write_all(marker.as_bytes())?;
    body.write_all(&archive)?;
    let reply = send(lease, body.path(), &tree)?;
    require(reply == b"closed", "exploration interrupted")
}

pub(super) fn session(swift: &[u8]) -> io::Result<Option<&str>> {
    if !swift.starts_with(&[0]) {
        return Ok(None);
    }
    let id = swift
        .strip_prefix(b"\0factory-explore-v1 ")
        .ok_or(Error::other("inactive exploration"))?;
    require(
        id.len() == 64 && id.iter().all(u8::is_ascii_hexdigit),
        "invalid exploration ID",
    )?;
    Ok(Some(std::str::from_utf8(id).map_err(Error::other)?))
}

pub(super) struct Controller<'a> {
    pub(super) owner: &'a std::net::TcpStream,
    pub(super) listener: &'a std::net::TcpListener,
    pub(super) token: &'a str,
    pub(super) tree: &'a str,
    pub(super) session: &'a str,
    pub(super) epoch: &'a dyn Fn() -> Option<u64>,
    pub(super) check: &'a dyn Fn() -> io::Result<()>,
}

// An idle socket timeout alone lets a slow sender keep the guest occupied.
struct Request<'a>(&'a std::net::TcpStream, Instant);

impl Read for Request<'_> {
    fn read(&mut self, data: &mut [u8]) -> io::Result<usize> {
        require(Instant::now() < self.1, "control deadline")?;
        self.0.read(data)
    }
}

impl Controller<'_> {
    fn input(&self, stream: &std::net::TcpStream, index: u32) -> io::Result<Action> {
        stream.set_nonblocking(false)?;
        stream.set_read_timeout(Some(Duration::from_secs(2)))?;
        stream.set_write_timeout(Some(Duration::from_secs(5)))?;
        let reader = Request(stream, Instant::now() + Duration::from_secs(2));
        let (body, tree) = broker::read(reader.take(8192 + 4096 + 32), self.token)?;
        let (kind, bytes) = unpack(&body)?;
        require(
            kind == CONTROL && tree.as_deref() == Some(self.tree) && bytes.len() <= 4096,
            "wrong diagnostic request",
        )?;
        let input: Input = serde_json::from_slice(bytes)?;
        require(
            input.session == self.session && input.index == index,
            "stale diagnostic request",
        )?;
        if let Action::TapId { frame, .. }
        | Action::TapAt { frame, .. }
        | Action::TypeFocused { frame, .. } = &input.command
        {
            require(
                index.checked_sub(1) == Some(*frame),
                "stale simulator frame",
            )?;
        }
        action(&serde_json::to_vec(&input.command)?)
    }

    pub(super) fn connected(&self) -> bool {
        // The original POST is complete. Its client must still be waiting.
        matches!(self.owner.peek(&mut [0]), Err(e) if e.kind()==io::ErrorKind::WouldBlock)
    }

    pub(super) fn drive(
        &self,
        queued: Instant,
        mut active: impl FnMut() -> bool,
        mut step: impl FnMut(u32, &[u8], Duration) -> io::Result<Vec<u8>>,
    ) -> io::Result<Vec<u8>> {
        let mut telemetry = telemetry::Telemetry::since(queued);
        let mut index = 0;
        let mut frame_epoch = None;
        let start = Instant::now();
        while start.elapsed().as_secs() < 1200 && active() && self.connected() {
            let accepted_epoch = (self.epoch)();
            let stream = match self.listener.accept() {
                Ok((stream, _)) => stream,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(100));
                    continue;
                }
                Err(e) => return Err(e),
            };
            let Ok(command) = self.input(&stream, index) else {
                let _ = broker::respond(stream, "403 Forbidden", b"");
                continue;
            };
            if accepted_epoch.is_none() || accepted_epoch != (self.epoch)() {
                let _ = broker::respond(stream, "503 Unavailable", b"");
                continue;
            }
            (self.check)()?;
            require(active() && self.connected(), "exploration ended")?;
            if accepted_epoch != (self.epoch)() {
                let _ = broker::respond(stream, "503 Unavailable", b"");
                continue;
            }
            let step_started = Instant::now();
            if matches!(command, Action::Stop {}) {
                broker::respond(stream, "200 OK", b"closed")?;
                let result = Ok(b"closed".to_vec());
                telemetry.record(index, &command, step_started.elapsed(), &result);
                return result;
            }
            if frame_epoch != accepted_epoch && !matches!(command, Action::Inspect {}) {
                broker::respond(stream, "409 Conflict", b"")?;
                continue;
            }
            let result = step(
                index,
                &serde_json::to_vec(&command)?,
                Duration::from_secs(if matches!(command, Action::Reset {}) {
                    215
                } else {
                    35
                }),
            );
            (self.check)()?;
            if accepted_epoch != (self.epoch)() {
                let _ = broker::respond(stream, "503 Unavailable", b"");
                // A command was already dispatched. Its effects are ambiguous.
                return Err(Error::other("ownership changed during simulator action"));
            }
            require(active() && self.connected(), "exploration ended")?;
            telemetry.record(index, &command, step_started.elapsed(), &result);
            match result {
                Ok(bytes) => {
                    frame_epoch = accepted_epoch;
                    broker::respond(stream, "200 OK", &bytes)?;
                    index += 1;
                }
                Err(_) => {
                    broker::respond(stream, "503 Unavailable", b"")?;
                    // Only startup inspection can be polled. A lost action result
                    // has unknown effects, so discard this guest on ambiguity.
                    require(index == 0, "lost simulator response")?;
                }
            }
        }
        Err(Error::other("exploration ended"))
    }
}
