use super::*;
use std::{
    io::{BufRead, BufReader},
    net::{TcpListener, TcpStream},
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc,
    },
    thread,
};
#[derive(Clone)]
pub(super) struct Permit(pub(super) Arc<AtomicBool>, Option<Instant>);
impl Permit {
    pub(super) fn new() -> Self {
        Self(Arc::new(AtomicBool::new(true)), None)
    }
    pub(super) fn active(&self) -> bool {
        self.0.load(Ordering::Acquire) && self.1.is_none_or(|end| Instant::now() < end)
    }
}
pub(crate) struct Lease {
    pub(super) credential: String,
    permit: Permit,
    pub(in crate::factory) binding: String,
    pub(super) until: Instant,
    pub(super) durable: bool,
    epoch: Arc<AtomicU64>,
    pub(super) registration: Option<super::registration::Worker>,
}
impl Drop for Lease {
    fn drop(&mut self) {
        self.permit.0.store(false, Ordering::Release);
    }
}
pub(super) fn read(stream: impl Read, token: &str) -> io::Result<(Vec<u8>, Option<String>)> {
    read_request(stream, token, false)
}
fn read_request(
    stream: impl Read,
    token: &str,
    candidate: bool,
) -> io::Result<(Vec<u8>, Option<String>)> {
    let mut reader = BufReader::new(stream);
    let mut headers = String::new();
    loop {
        let mut line = String::new();
        let size = reader.by_ref().take(8192).read_line(&mut line)?;
        require(
            size > 0 && line.ends_with("\r\n") && headers.len() + size <= 8192,
            "bad request",
        )?;
        if line == "\r\n" {
            break;
        }
        headers.push_str(&line);
    }
    let mut lines = headers.lines();
    require(lines.next() == Some("POST /qa HTTP/1.1"), "bad operation")?;
    let mut length = None;
    let mut auth = false;
    let mut tree = None;
    for line in lines {
        let (key, value) = line.split_once(':').ok_or(Error::other("invalid header"))?;
        match key.to_ascii_lowercase().as_str() {
            "x-factory-tree" => {
                require(
                    tree.is_none() && crate::factory::github::valid_sha(value.trim()),
                    "bad tree",
                )?;
                tree = Some(value.trim().to_owned());
            }
            "authorization" => {
                require(!auth && value.trim() == format!("Bearer {token}"), "denied")?;
                auth = true;
            }
            "content-length" => {
                require(length.is_none(), "duplicate length")?;
                length = Some(value.trim().parse::<usize>().map_err(Error::other)?);
            }
            "transfer-encoding" => return Err(Error::other("unsupported framing")),
            _ => {}
        }
    }
    let len = length.unwrap_or(0);
    let max = if candidate {
        batch::MAX_REQUEST
    } else {
        MAX_TEST + MAX_SOURCE + 4
    };
    require(
        auth && (6..=max).contains(&len),
        "unauthorized or oversized",
    )?;
    let mut marker = [0; 4];
    reader.read_exact(&mut marker)?;
    if batch::marked(&marker) {
        require(candidate, "batch requires an independent candidate lease")?;
    } else {
        require(
            len <= MAX_TEST + MAX_SOURCE + 4,
            "oversized ordinary QA request",
        )?;
    }
    let mut bytes = vec![0; len];
    bytes[..4].copy_from_slice(&marker);
    reader.read_exact(&mut bytes[4..])?;
    if !batch::marked(&marker) {
        unpack(&bytes)?;
    }
    Ok((bytes, tree))
}
pub(super) fn respond(mut socket: TcpStream, status: &str, body: &[u8]) -> io::Result<()> {
    write!(socket,"HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",body.len())?;
    socket.write_all(body)
}
// Absolute authorization bounds never slide. Admission charges the independent
// occupation meter. The hard checkpoint can still interrupt an admitted job.
pub(super) const LEASE_LIFETIME: Duration = Duration::from_secs(7200);
const CHECKPOINT: Duration = Duration::from_secs(120);

fn stop_reason(
    permit: &Permit,
    until: Instant,
    now: Instant,
    budget_exhausted: bool,
) -> Option<&'static str> {
    if now >= until {
        Some("vm_expired")
    } else if !permit.0.load(Ordering::Acquire) {
        Some("vm_revoked")
    } else if until - now <= CHECKPOINT {
        Some("vm_checkpoint")
    } else if budget_exhausted {
        Some("vm_budget")
    } else {
        None
    }
}

fn reject(stream: TcpStream, run: u64, reason: &str, until: Instant) {
    let remaining = until.saturating_duration_since(Instant::now()).as_secs();
    eprintln!("VM QA run={run} reason={reason} remaining_s={remaining}");
    let message = serde_json::json!({"reason":reason,"run":run,"remaining_s":remaining});
    let _ = respond(stream, "409 Conflict", message.to_string().as_bytes());
}

impl Lease {
    pub(super) fn proxy(credential: String, binding: String) -> Self {
        Self {
            credential,
            binding,
            permit: Permit::new(),
            until: Instant::now() + LEASE_LIFETIME,
            durable: true,
            epoch: Arc::new(AtomicU64::new(0)),
            registration: None,
        }
    }
    pub(super) fn suspend(&self, value: bool) {
        // Odd epochs are suspended. Returning to confirmed ownership invalidates
        // commands and interactive frames from the preceding confirmed epoch.
        let _ = self
            .epoch
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |epoch| {
                ((epoch % 2 == 1) != value).then(|| epoch + 1)
            });
    }
    pub(crate) fn reserve() -> io::Result<(Self, TcpListener)> {
        let listener = TcpListener::bind("127.0.0.1:0")?;
        listener.set_nonblocking(true)?;
        let mut key = [0; 32];
        File::open("/dev/urandom")?.read_exact(&mut key)?;
        let credential = format!("{}.{}", listener.local_addr()?.port(), hex(&key));
        Ok((
            Self {
                credential,
                permit: Permit::new(),
                binding: String::new(),
                epoch: Arc::new(AtomicU64::new(0)),
                registration: None,
                durable: false,
                until: Instant::now() + LEASE_LIFETIME,
            },
            listener,
        ))
    }
    pub(crate) fn credential(&self) -> &str {
        &self.credential
    }
    pub(crate) fn current(&self, run: &crate::factory::Run) -> bool {
        self.until > Instant::now()
            && run.phase == crate::factory::RunPhase::Running
            && run.quarantine.is_none()
            && run.session.as_ref() == Some(&self.binding)
    }
    pub(crate) fn bind(&mut self, listener: TcpListener, binding: String, root: PathBuf, run: u64) {
        self.start(listener, binding, root, true, run, None);
    }
    pub(super) fn bind_candidate(
        &mut self,
        listener: TcpListener,
        binding: String,
        root: PathBuf,
        run: u64,
        tree: String,
        plan: Option<String>,
    ) {
        self.start(listener, binding, root, true, run, Some((tree, plan)));
    }
    #[cfg(test)]
    pub(super) fn lab_warm(
        &mut self,
        listener: TcpListener,
        root: PathBuf,
        tree: String,
        digest: String,
    ) {
        self.start(
            listener,
            "diagnostic".into(),
            root,
            false,
            0,
            Some((tree, Some(digest))),
        );
    }

    #[cfg(test)]
    pub(super) fn lab(&mut self, listener: TcpListener, binding: String, root: PathBuf) {
        self.start(listener, binding, root, false, 0, None);
    }
    fn start(
        &mut self,
        listener: TcpListener,
        binding: String,
        root: PathBuf,
        production: bool,
        run: u64,
        candidate: Option<(String, Option<String>)>,
    ) {
        let (expected_tree, plan) =
            candidate.map_or((None, None), |(tree, plan)| (Some(tree), plan));
        self.binding = binding;
        let token = self.credential.split_once('.').unwrap().1.to_owned();
        let durable = self.durable;
        let epoch = self.epoch.clone();
        let session = self.binding.clone();
        let permit = self.permit.clone();
        let until = self.until;
        thread::spawn(move || {
            let usage = usage::Usage::default();
            let mut handoff = host::Handoff::new(plan);
            let mut last_attempt: Option<Instant> = None;
            let mut attempt = 0u64;
            let current_epoch = || {
                let observed = epoch.load(Ordering::Acquire);
                (observed % 2 == 0 && permit.active() && Instant::now() < until - CHECKPOINT)
                    .then_some(observed)
            };
            while permit.active() && Instant::now() < until && !handoff.expired() {
                let accepted_epoch = current_epoch();
                let (stream, _) = match listener.accept() {
                    Ok(pair) => pair,
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(100));
                        continue;
                    }
                    Err(_) => break,
                };
                if stream.set_nonblocking(false).is_err() {
                    continue;
                }
                let _ = stream.set_read_timeout(Some(Duration::from_secs(15)));
                let _ = stream.set_write_timeout(Some(Duration::from_secs(20)));
                let Ok((body, tree)) = read_request(&stream, &token, handoff.enabled()) else {
                    let _ = respond(stream, "403 Forbidden", b"");
                    continue;
                };
                if let Some(reason) = stop_reason(&permit, until, Instant::now(), !usage.admits()) {
                    reject(stream, run, reason, until);
                    continue;
                }
                if accepted_epoch.is_none() || accepted_epoch != current_epoch() {
                    let _ = respond(stream, "503 Unavailable", b"");
                    continue;
                }
                let ready = || {
                    while current_epoch().is_none()
                        && permit.active()
                        && Instant::now() < until - CHECKPOINT
                    {
                        thread::sleep(Duration::from_millis(100));
                    }
                    require(current_epoch().is_some(), "lease unavailable")
                };
                let started = Instant::now();
                attempt = attempt.saturating_add(1);
                let retry_gap_ms = last_attempt.map(|ended| ended.elapsed().as_millis());
                eprintln!(
                    "VM QA attempt run={run} ordinal={attempt} retry_gap_ms={retry_gap_ms:?}"
                );
                let validate = || {
                    require(!durable || tree.is_some(), "missing staged tree")?;
                    require(
                        expected_tree
                            .as_ref()
                            .is_none_or(|expected| tree.as_ref() == Some(expected)),
                        "candidate tree changed",
                    )?;
                    require(
                        !production || qualified(&root),
                        "guest requires qualification",
                    )
                };
                let job = Permit(permit.0.clone(), Some(until - CHECKPOINT));
                let Ok(input) = host::Input::decode(&body) else {
                    let _ = respond(stream, "409 Conflict", b"");
                    continue;
                };
                let exploring = match &input {
                    host::Input::Standard { swift, .. } => explore::session(swift),
                    host::Input::Batch { .. } => Ok(None),
                };
                let Ok(exploring) = exploring else {
                    let _ = respond(stream, "409 Conflict", b"");
                    continue;
                };
                if exploring.is_some() && stream.set_nonblocking(true).is_err() {
                    continue;
                }
                let controller = exploring.map(|id| explore::Controller {
                    owner: &stream,
                    listener: &listener,
                    token: &token,
                    tree: tree.as_deref().unwrap_or_default(),
                    session: id,
                    epoch: &current_epoch,
                    check: &validate,
                });

                let result = validate()
                    .and_then(|_| {
                        require(
                            accepted_epoch == current_epoch(),
                            "lease changed during request",
                        )?;
                        if durable {
                            proof::begin(&root, run)?;
                        }
                        host::run(
                            &root,
                            &job,
                            &input,
                            controller.as_ref(),
                            &usage,
                            &mut handoff,
                            || {
                                ready()?;
                                require(
                                    job.active()
                                        && controller.as_ref().is_none_or(|c| c.connected()),
                                    "VM admission closed",
                                )
                            },
                        )
                    })
                    .and_then(|data| {
                        ready()?;
                        validate()?;
                        if durable && controller.is_none() {
                            let tree = tree.as_deref().ok_or(Error::other("missing QA tree"))?;
                            match &input {
                                host::Input::Standard { .. } => {
                                    proof::record(&root, run, &session, tree, &body, &data)?;
                                }
                                host::Input::Batch { plan, archive } => {
                                    let reply: batch::BatchReply = serde_json::from_slice(&data)?;
                                    proof::record_batch(
                                        &root, run, &session, tree, archive, plan, &reply,
                                    )?;
                                }
                            }
                            ready()?;
                            validate()?;
                        }
                        Ok(data)
                    });
                if exploring.is_some() && stream.set_nonblocking(false).is_err() {
                    continue;
                }
                finish(stream, run, &permit, until, started, result);
                last_attempt = Some(Instant::now());
            }
        });
    }
}

fn finish(
    stream: TcpStream,
    run: u64,
    permit: &Permit,
    until: Instant,
    started: Instant,
    result: io::Result<Vec<u8>>,
) {
    if let Some(reason) = stop_reason(permit, until, Instant::now(), false) {
        reject(stream, run, reason, until);
        return;
    }
    match result {
        Ok(data) => {
            eprintln!("VM QA returned in {}s", started.elapsed().as_secs());
            let _ = respond(stream, "200 OK", &data);
        }
        Err(error) => {
            eprintln!("VM QA unavailable ({error})");
            let _ = respond(stream, "503 Unavailable", b"");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_ambiguous_bodies_and_wrong_credentials() {
        let request = |headers: &str| {
            read(
                format!("POST /qa HTTP/1.1\r\n{headers}\r\n\r\n\0\0\0\x01st").as_bytes(),
                "correct",
            )
        };
        let valid = "Authorization: Bearer correct\r\nContent-Length: 6";
        assert_eq!(request(valid).unwrap().0, b"\0\0\0\x01st");
        for header in [
            "authorization: Bearer other\r\ncontent-length: 6",
            "Content-length: 6",
            "Authorization: Bearer correct",
            "bad",
        ] {
            assert!(request(header).is_err());
        }
        for extra in [
            "Transfer-Encoding: chunked",
            "Content-length: 6",
            "Authorization: Bearer correct",
        ] {
            assert!(request(&format!("{valid}\r\n{extra}")).is_err());
        }
        for length in ["5", "7", "999999999999", "x"] {
            assert!(request(&valid.replace('6', length)).is_err());
        }
        assert!(read(b"GET /qa HTTP/1.1\r\n\r\n".as_slice(), "").is_err());
        assert!(read(&vec![b'a'; 8193][..], "").is_err());
    }
    #[test]
    fn bound_generation_only() {
        use crate::factory::{decide, fixtures, RunPhase, Snapshot};
        let s = decide(
            &Snapshot::default(),
            &fixtures::agree(1),
            &fixtures::policy(),
        )
        .unwrap()
        .state;
        let mut run = s.runs[&1].clone();
        let mut lease = Lease {
            credential: "protected".into(),
            epoch: Arc::new(AtomicU64::new(0)),
            registration: None,
            durable: false,
            binding: "session".into(),
            until: Instant::now() + Duration::from_secs(5),
            permit: Permit::new(),
        };
        assert!(!lease.current(&run));
        run.phase = RunPhase::Running;
        run.session = Some("session".into());
        assert!(lease.current(&run));
        run.quarantine = Some("hold".into());
        assert!(!lease.current(&run));
        run.quarantine = None;
        run.session = Some("next turn".into());
        assert!(!lease.current(&run));
        run.session = Some("session".into());
        lease.until = Instant::now();
        assert!(!lease.current(&run));
        let permit = lease.permit.clone();
        drop(lease);
        assert!(!permit.active());
    }
}

#[cfg(test)]
mod budget_tests {
    use super::*;

    #[test]
    fn late_first_request_uses_occupation_not_elapsed_assignment_time() {
        let root = tempfile::tempdir().unwrap();
        integration::synthetic_guest(root.path());
        let body = root.path().join("body");
        fs::write(&body, b"\0\0\0\x01st").unwrap();
        let (mut lease, listener) = Lease::reserve().unwrap();
        let hard_limit = Instant::now() + Duration::from_secs(170);
        lease.until = hard_limit;
        lease.lab(listener, "synthetic".into(), root.path().into());
        let reply = request(lease.credential(), &body).unwrap();
        assert!(serde_json::from_slice::<Evidence>(&reply).unwrap().passed);
        assert_eq!(lease.until, hard_limit);
        let operations = fs::read_to_string(root.path().join("operations")).unwrap();
        assert!(operations.contains("delete factory-qa-1"));
    }

    #[test]
    fn near_deadline_request_stops_before_host_and_replays_safely() {
        let root = tempfile::tempdir().unwrap();
        let body = root.path().join("body");
        fs::write(&body, b"\0\0\0\x01st").unwrap();
        let (mut lease, listener) = Lease::reserve().unwrap();
        lease.until = Instant::now() + CHECKPOINT;
        lease.start(
            listener,
            "private-session".into(),
            root.path().into(),
            false,
            289,
            None,
        );
        for _ in 0..2 {
            let msg = request(lease.credential(), &body).unwrap_err().to_string();
            assert!(
                msg.contains("vm_checkpoint") && msg.contains("289") && msg.contains("checkpoint"),
                "{msg}"
            );
            assert!(!msg.contains(lease.credential()) && !msg.contains("private-session"));
            assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
        }
    }

    #[test]
    fn expired_or_revoked_job_cannot_return_evidence() {
        for expired in [true, false] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let mut client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
            let (stream, _) = listener.accept().unwrap();
            let permit = Permit::new();
            let now = Instant::now();
            let until = if expired {
                now
            } else {
                permit.0.store(false, Ordering::Release);
                now + LEASE_LIFETIME
            };
            let job = Permit(permit.0.clone(), Some(until - CHECKPOINT));
            assert!(!job.active());
            finish(
                stream,
                289,
                &permit,
                until,
                now,
                Ok(b"private-result".to_vec()),
            );
            let mut reply = String::new();
            client.read_to_string(&mut reply).unwrap();
            assert!(reply.starts_with("HTTP/1.1 409"));
            assert!(reply.contains(if expired { "vm_expired" } else { "vm_revoked" }));
            assert!(!reply.contains("private-result"));
        }
    }

    #[test]
    fn late_success_is_discarded_and_revocation_is_distinct() {
        let now = Instant::now();
        let permit = Permit::new();
        assert_eq!(stop_reason(&permit, now, now, false), Some("vm_expired"));
        assert_eq!(
            stop_reason(&permit, now + Duration::from_secs(170), now, false),
            None
        );
        assert_eq!(
            stop_reason(&permit, now + CHECKPOINT, now, false),
            Some("vm_checkpoint")
        );
        assert_eq!(
            stop_reason(&permit, now + LEASE_LIFETIME, now, true),
            Some("vm_budget")
        );
        permit.0.store(false, Ordering::Release);
        assert_eq!(
            stop_reason(&permit, now + LEASE_LIFETIME, now, false),
            Some("vm_revoked")
        );
        assert!(Permit::new().active());
    }
}
