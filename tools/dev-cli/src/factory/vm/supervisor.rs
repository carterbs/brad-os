//! One independently supervised host process owns the listeners and Tart jobs.
//! The executor can disappear without handing a bearer secret to disk.
use super::*;
use crate::factory::{
    codex::Binding, service::identity::ROOT, store::Store, Policy, RunPhase, Snapshot,
};
use std::{
    collections::BTreeMap,
    net::TcpListener,
    os::unix::{
        fs::MetadataExt,
        net::{UnixListener, UnixStream},
    },
    thread,
};

pub(in crate::factory) mod candidate;

pub(in crate::factory) fn pool() -> PathBuf {
    Path::new(ROOT).join("private/vm")
}

const GRACE: Duration = Duration::from_secs(120);

struct Slot {
    lease: Lease,
    listener: Option<TcpListener>,
    since: Option<Instant>,
    candidate: Option<candidate::Enrollment>,
}

fn owner(s: &Snapshot, id: u64, prior: &str) -> Option<Option<String>> {
    let r = s.runs.get(&id)?;
    if r.stopped.is_some() || r.quarantine.is_some() || s.paused.contains(&r.issue) {
        return None;
    }
    if r.phase == RunPhase::Launching
        && r.session.is_none()
        && prior.is_empty()
        && !s.recovering.contains(&id)
    {
        return Some(None);
    }
    let session = r.session.as_ref()?;
    if Binding::restore(session).ok()?.run() != id || (!prior.is_empty() && session != prior) {
        return None;
    }
    match (&r.phase, s.recovering.contains(&id)) {
        (RunPhase::Running, false) => Some(Some(session.clone())),
        // A provider read can be inconclusive even without executor recovery.
        // Preserve only an already-bound lease whose exact identity still matches.
        (RunPhase::Unknown, _) if !prior.is_empty() => Some(None),
        _ => None,
    }
}

impl Slot {
    fn wait(&mut self, now: Instant) -> bool {
        self.lease.suspend(true);
        now.duration_since(*self.since.get_or_insert(now)) < GRACE
    }

    fn observe(&mut self, s: &Snapshot, root: &Path, id: u64, now: Instant) -> bool {
        if self.lease.until <= now || self.since.is_some_and(|since| now - since >= GRACE) {
            return false;
        }
        match owner(s, id, &self.lease.binding) {
            None => false,
            Some(None) => self.wait(now),
            Some(Some(session)) => {
                self.since = None;
                if let Some(socket) = self.listener.take() {
                    self.lease.bind(socket, session, root.to_owned(), id);
                }
                self.lease.suspend(false);
                true
            }
        }
    }
}

// Control socket is inside the operator-only pool. Status queries never return
// a token, and a run cannot reserve again, even following a broker crash.
fn control(
    slots: &mut BTreeMap<u64, Slot>,
    root: &Path,
    s: &Snapshot,
    id: u64,
    create: bool,
) -> io::Result<String> {
    require(
        !candidate::is_id(id),
        "candidate ID on ordinary control path",
    )?;
    if create {
        require(
            !slots.contains_key(&id) && owner(s, id, "") == Some(None),
            "not a fresh launch",
        )?;
        let (mut lease, listener) = Lease::reserve()?;
        fs::create_dir(root.join("receipts").join(id.to_string()))?;
        lease.durable = true;
        let secret = lease.credential().to_owned();
        slots.insert(
            id,
            Slot {
                lease,
                listener: Some(listener),
                since: Some(Instant::now()),
                candidate: None,
            },
        );
        Ok(secret)
    } else {
        let slot = slots.get(&id).ok_or(Error::other("no active broker"))?;
        require(
            !slot.lease.binding.is_empty() && slot.since.is_none(),
            "unconfirmed owner",
        )?;
        Ok(hex(slot.lease.binding.as_bytes()))
    }
}

fn exchange(root: &Path, id: u64, create: bool) -> io::Result<String> {
    request(UnixStream::connect(root.join("qa.sock"))?, id, create)
}

fn request(conn: UnixStream, id: u64, create: bool) -> io::Result<String> {
    request_with(conn, id, create, None)
}

fn request_with(
    mut conn: UnixStream,
    id: u64,
    create: bool,
    activation: Option<&[u8; 32]>,
) -> io::Result<String> {
    conn.set_read_timeout(Some(Duration::from_secs(4)))?;
    conn.set_write_timeout(Some(Duration::from_secs(2)))?;
    conn.write_all(&[u8::from(create)])?;
    conn.write_all(&id.to_be_bytes())?;
    if let Some(activation) = activation {
        conn.write_all(activation)?;
    }
    let mut answer = String::new();
    conn.take(96).read_to_string(&mut answer)?;
    require(!answer.is_empty(), "VM broker refused")?;
    Ok(answer)
}

pub(in crate::factory) fn reserve(
    root: &Path,
    id: u64,
) -> io::Result<(Lease, Option<TcpListener>)> {
    require(!candidate::is_id(id), "candidate ID on ordinary lease path")?;
    if !root.join("receipts").try_exists()? {
        return Lease::reserve().map(|(l, s)| (l, Some(s)));
    }
    proxy_lease(exchange(root, id, true)?)
}

fn proxy_lease(token: String) -> io::Result<(Lease, Option<TcpListener>)> {
    require(
        token.split_once('.').is_some_and(|(p, k)| {
            p.parse::<u16>().is_ok_and(|n| n != 0)
                && k.len() == 64
                && k.bytes().all(|b| b.is_ascii_hexdigit())
        }),
        "invalid broker reply",
    )?;
    Ok((Lease::proxy(token, String::new()), None))
}

pub(in crate::factory) fn restore(root: &Path, s: &Snapshot, leases: &mut BTreeMap<u64, Lease>) {
    restore_with(root, s, leases, |id| exchange(root, id, false));
}

fn restore_with(
    root: &Path,
    s: &Snapshot,
    leases: &mut BTreeMap<u64, Lease>,
    status: impl Fn(u64) -> io::Result<String>,
) {
    for (&id, r) in &s.runs {
        if candidate::is_id(id)
            || r.phase != RunPhase::Running
            || leases.contains_key(&id)
            || !root.join("receipts").join(id.to_string()).is_dir()
        {
            continue;
        }
        if let Some(session) = &r.session {
            if status(id).is_ok_and(|v| v == hex(session.as_bytes())) {
                leases.insert(id, Lease::proxy(String::new(), session.clone()));
            }
        }
    }
}

fn serve_one(
    mut conn: UnixStream,
    slots: &mut BTreeMap<u64, Slot>,
    root: &Path,
    s: &Snapshot,
) -> io::Result<()> {
    conn.set_read_timeout(Some(Duration::from_secs(1)))?;
    conn.set_write_timeout(Some(Duration::from_secs(1)))?;
    let mut frame = [0u8; 9];
    conn.read_exact(&mut frame)?;
    require(frame[0] <= 1, "bad operation")?;
    let id = u64::from_be_bytes(frame[1..].try_into().unwrap());
    let create = frame[0] == 1;
    let answer = if candidate::is_id(id) {
        let mut activation = [0; 32];
        if create {
            conn.read_exact(&mut activation)?;
        }
        candidate::control(slots, root, id, create, create.then_some(&activation))?
    } else {
        control(slots, root, s, id, create)?
    };
    conn.write_all(answer.as_bytes())
}

pub fn serve() -> io::Result<()> {
    let live = Path::new(ROOT);
    let root = pool();
    let policy: Policy = serde_json::from_reader(File::open(live.join("state/policy.json"))?)?;
    require(policy.project == "brados-live", "wrong pool")?;
    serve_at(
        live,
        &root,
        || Store::release_snapshot(&live.join("state/project.db"), &policy).map_err(Error::other),
        || true,
    )
}

fn serve_at(
    live: &Path,
    root: &Path,
    snapshot: impl Fn() -> io::Result<Snapshot>,
    running: impl Fn() -> bool,
) -> io::Result<()> {
    for dir in [root.to_owned(), root.join("receipts")] {
        let meta = dir.symlink_metadata()?;
        require(
            meta.is_dir() && meta.mode() & 0o077 == 0 && meta.uid() == live.metadata()?.uid(),
            "private pool required",
        )?;
    }
    let lock = File::options()
        .create(true)
        .truncate(false)
        .write(true)
        .open(root.join("broker.lock"))?;
    lock.try_lock()?;
    let path = root.join("qa.sock");
    if path.try_exists()? {
        fs::remove_file(&path)?;
    }
    let socket = UnixListener::bind(path)?;
    socket.set_nonblocking(true)?;
    serve_connections(root, snapshot, running, || match socket.accept() {
        Ok((conn, _)) => Ok(Some(conn)),
        Err(e) if e.kind() == io::ErrorKind::WouldBlock => Ok(None),
        Err(e) => Err(e),
    })
}

fn serve_connections(
    root: &Path,
    snapshot: impl Fn() -> io::Result<Snapshot>,
    running: impl Fn() -> bool,
    accept: impl Fn() -> io::Result<Option<UnixStream>>,
) -> io::Result<()> {
    let mut slots = BTreeMap::<u64, Slot>::new();
    while running() {
        let pending = accept()?;
        if !slots.is_empty() || pending.is_some() {
            let s = snapshot()?;
            slots.retain(|&id, slot| {
                if candidate::is_id(id) {
                    candidate::observe(slot, root, id, Instant::now())
                } else {
                    slot.observe(&s, root, id, Instant::now())
                }
            });
            if let Some(conn) = pending {
                if let Err(e) = serve_one(conn, &mut slots, root, &s) {
                    eprintln!("QA broker refused control request: {:?}", e.kind());
                }
                continue;
            }
        }
        thread::sleep(Duration::from_millis(250));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::{decide, fixtures, Actor, Command, Envelope, Report};
    use std::{
        net::TcpStream,
        os::unix::fs::PermissionsExt,
        sync::{
            atomic::{AtomicBool, Ordering},
            Mutex,
        },
    };

    fn initial() -> Snapshot {
        decide(
            &Snapshot::default(),
            &fixtures::agree(1),
            &fixtures::policy(),
        )
        .unwrap()
        .state
    }
    fn start(s: &mut Snapshot, turn: &str) {
        let r = s.runs.get_mut(&1).unwrap();
        r.phase = RunPhase::Running;
        r.session = Some(
            serde_json::to_string(&Binding::new(1, "thread".into(), turn.into()).unwrap()).unwrap(),
        );
        s.recovering.remove(&1);
    }
    fn report(s: &mut Snapshot, report: Report) {
        *s = decide(
            s,
            &Envelope {
                source: "runtime".into(),
                id: s.version.to_string(),
                actor: Actor::Provider,
                expected: Some(s.version),
                schema: 1,
                at: s.now + 1,
                command: Command::Observe { run: 1, report },
            },
            &fixtures::policy(),
        )
        .unwrap()
        .state;
    }

    #[test]
    fn suspension_is_bounded_and_requires_the_exact_prior_owner() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut s = initial();
        assert!(reserve(root, 1).unwrap().1.is_some());
        fs::create_dir(root.join("receipts")).unwrap();
        assert!(reserve(root, 1).is_err());
        let mut slots = BTreeMap::new();
        control(&mut slots, root, &s, 1, true).unwrap();
        assert!(control(&mut slots, root, &s, 1, true).is_err());
        let mut slot = slots.remove(&1).unwrap();
        let now = Instant::now();
        assert!(slot.observe(&s, root, 1, now));
        start(&mut s, "turn");
        assert!(slot.observe(&s, root, 1, now));
        let deadline = slot.lease.until;
        let binding = slot.lease.binding.clone();
        assert_eq!(owner(&s, 1, &binding), Some(Some(binding.clone())));

        let claims = s.claims();
        report(&mut s, Report::Unknown);
        assert_eq!(s.claims(), claims);
        assert!(s.recovering.is_empty());
        assert!(owner(&s, 1, "").is_none());
        assert!(slot.observe(&s, root, 1, now));
        assert!(slot.observe(&s, root, 1, now + GRACE - Duration::from_secs(1)));
        assert!(!slot.observe(&s, root, 1, now + GRACE));

        let invalid: [fn(&mut Snapshot); 9] = [
            |s| {
                s.paused.insert(1);
            },
            |s| s.runs.get_mut(&1).unwrap().quarantine = Some("hold".into()),
            |s| s.runs.get_mut(&1).unwrap().stopped = Some(s.now),
            |s| s.runs.get_mut(&1).unwrap().phase = RunPhase::Draining,
            |s| s.runs.get_mut(&1).unwrap().phase = RunPhase::Escalated,
            |s| s.runs.get_mut(&1).unwrap().session = None,
            |s| s.runs.get_mut(&1).unwrap().session = Some("invalid".into()),
            |s| {
                s.runs.remove(&1);
            },
            |s| start(s, "changed"),
        ];
        for change in invalid {
            let mut rejected = s.clone();
            change(&mut rejected);
            assert!(!slot.observe(&rejected, root, 1, now));
        }

        start(&mut s, "turn");
        assert!(!slot.observe(&s, root, 1, now + GRACE));
        assert!(slot.observe(&s, root, 1, now + GRACE - Duration::from_secs(1)));
        assert_eq!(slot.lease.until, deadline);
        assert!(!slot.observe(&s, root, 1, deadline));
        drop(slot);
        assert!(control(&mut slots, root, &initial(), 1, true).is_err());
    }

    #[test]
    fn executor_disconnect_and_recovery_keep_the_same_socket_without_reissuing_the_token() {
        recovery_exercise(false, true);
    }

    #[test]
    fn restart_uses_real_control_frames_when_the_worker_cannot_bind_socket_paths() {
        recovery_exercise(true, true);
    }

    #[test]
    fn ordinary_provider_unknown_preserves_in_flight_journey() {
        recovery_exercise(false, false);
    }

    fn with_broker(
        paired: bool,
        exercise: impl FnOnce(&Path, &Mutex<Snapshot>, &dyn Fn(u64, bool) -> io::Result<String>, bool),
    ) {
        let dir = tempfile::tempdir_in("/tmp").unwrap();
        let root = dir.path();
        fs::create_dir(root.join("receipts")).unwrap();
        for d in [root.to_owned(), root.join("receipts")] {
            fs::set_permissions(d, fs::Permissions::from_mode(0o700)).unwrap();
        }
        for f in qualification::INPUTS {
            let path = root.join(f);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, "fixture").unwrap();
        }
        integration::synthetic_guest(root);
        fs::write(
            root.join("qualified"),
            qualification::version(root).unwrap(),
        )
        .unwrap();
        fs::write(
            root.join("supervised.json"),
            serde_json::to_vec(&proof::tests::reply()).unwrap(),
        )
        .unwrap();
        // A worker may have loopback access but no filesystem socket permission.
        // Never skip the exchange, suspension or guest assertions in that case.
        let paired = paired
            || match UnixListener::bind(root.join("probe.sock")) {
                Ok(_) => false,
                Err(e) if e.kind() == io::ErrorKind::PermissionDenied => true,
                Err(e) => panic!("socket preflight failed: {e}"),
            };
        let running = AtomicBool::new(true);
        let state = Mutex::new(initial());
        thread::scope(|scope| {
            let (tx, rx) = std::sync::mpsc::channel();
            let (state, running) = (&state, &running);
            let server = scope.spawn(move || {
                if paired {
                    return serve_connections(
                        root,
                        || Ok(state.lock().unwrap().clone()),
                        || running.load(Ordering::Acquire),
                        || Ok(rx.try_recv().ok()),
                    );
                }
                serve_at(
                    root,
                    root,
                    || Ok(state.lock().unwrap().clone()),
                    || running.load(Ordering::Acquire),
                )
            });
            struct Stop<'a>(&'a AtomicBool);
            impl Drop for Stop<'_> {
                fn drop(&mut self) {
                    self.0.store(false, Ordering::Release);
                }
            }
            let _stop = Stop(running);
            let exchange = |root: &Path, id, create| {
                if !paired {
                    return super::exchange(root, id, create);
                }
                let (client, server) = UnixStream::pair()?;
                tx.send(server).unwrap();
                request(client, id, create)
            };
            for _ in 0..200 {
                if paired || root.join("qa.sock").exists() {
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
            exercise(
                root,
                state,
                &|id, create| exchange(root, id, create),
                paired,
            );
            running.store(false, Ordering::Release);
            server.join().unwrap().unwrap();
        });
    }

    fn recovery_exercise(paired: bool, restarting: bool) {
        with_broker(paired, |root, state, exchange, paired| {
            let (proxy, socket) = if paired {
                proxy_lease(exchange(1, true).unwrap()).unwrap()
            } else {
                reserve(root, 1).unwrap()
            };
            assert!(socket.is_none());
            let port = proxy
                .credential()
                .split_once('.')
                .unwrap()
                .0
                .parse::<u16>()
                .unwrap();
            start(&mut state.lock().unwrap(), "original");
            let status = exchange(1, false).unwrap();
            assert_ne!(status, proxy.credential());
            let mut active = TcpStream::connect(("127.0.0.1", port)).unwrap();
            active
                .set_read_timeout(Some(Duration::from_secs(15)))
                .unwrap();
            let key = proxy.credential().split_once('.').unwrap().1;
            let tree = "b".repeat(40);
            write!(active,"POST /qa HTTP/1.1\r\nAuthorization: Bearer {key}\r\nContent-Length: 6\r\nX-Factory-Tree: {tree}\r\n\r\n\0\0\0\x01st").unwrap();
            for _ in 0..500 {
                if root.join("operations").exists() {
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
            assert!(root.join("operations").exists());
            drop(proxy);
            {
                let mut s = state.lock().unwrap();
                let claims = s.claims();
                report(&mut s, Report::Unknown);
                assert_eq!(s.claims(), claims);
                if restarting {
                    s.recovering.insert(1);
                }
            }
            assert!(exchange(1, false).is_err());
            for _ in 0..1000 {
                if root.join("guest-running").exists() {
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
            assert!(root.join("guest-running").exists());
            let latest = root.join("receipts/1/latest");
            assert_eq!(fs::read_to_string(&latest).unwrap(), "pending");
            {
                let mut s = state.lock().unwrap();
                let binding = Binding::restore(s.runs[&1].session.as_ref().unwrap()).unwrap();
                let model = s.runs[&1].model;
                report(&mut s, binding.started(model));
            }
            let s = state.lock().unwrap().clone();
            let mut leases = BTreeMap::new();
            if paired {
                restore_with(root, &s, &mut leases, |id| exchange(id, false));
            } else {
                restore(root, &s, &mut leases);
            }
            assert!(leases[&1].current(&s.runs[&1]));
            assert!(leases[&1].credential().is_empty());
            assert_eq!(exchange(1, false).unwrap(), status);

            let mut response = String::new();
            active.read_to_string(&mut response).unwrap();
            assert!(response.starts_with("HTTP/1.1 200"));
            assert_eq!(fs::read_to_string(latest).unwrap().len(), 64);
            assert_eq!(
                fs::read_to_string(root.join("operations"))
                    .unwrap()
                    .lines()
                    .filter(|l| l.starts_with("clone "))
                    .count(),
                1
            );
            start(&mut state.lock().unwrap(), "new");
            assert!(exchange(1, false).is_err());
        });
    }

    #[test]
    fn provider_unknown_fences_interactive_frames_and_fresh_journey_admission() {
        with_broker(false, |root, state, exchange, _| {
            fs::write(root.join("explore-run"), "").unwrap();
            let lease = exchange(1, true).unwrap();
            start(&mut state.lock().unwrap(), "original");
            let status = exchange(1, false).unwrap();

            let (port, key) = lease.split_once('.').unwrap();
            let tree = "b".repeat(40);
            let post = |kind: &[u8], payload: &[u8]| {
                let mut conn =
                    TcpStream::connect(("127.0.0.1", port.parse::<u16>().unwrap())).unwrap();
                conn.set_read_timeout(Some(Duration::from_secs(15)))
                    .unwrap();
                let len = 4 + kind.len() + payload.len();
                write!(conn, "POST /qa HTTP/1.1\r\nAuthorization: Bearer {key}\r\nContent-Length: {len}\r\nX-Factory-Tree: {tree}\r\n\r\n").unwrap();
                conn.write_all(&(kind.len() as u32).to_be_bytes()).unwrap();
                conn.write_all(kind).unwrap();
                conn.write_all(payload).unwrap();
                conn
            };
            let response = |mut conn: TcpStream| {
                let mut data = String::new();
                conn.read_to_string(&mut data).unwrap();
                data
            };
            let session = "a".repeat(64);
            let owner = post(format!("\0factory-explore-v1 {session}").as_bytes(), b"t");
            for _ in 0..1000 {
                if root.join("interactive-running").exists() {
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
            assert!(root.join("interactive-running").exists());
            let cmd = |index, command| {
                let payload = serde_json::json!({
                    "session": session,
                    "index": index,
                    "command": command,
                });
                response(post(explore::CONTROL, payload.to_string().as_bytes()))
            };
            let inspect = || serde_json::json!({"operation":"inspect"});
            let reset = || serde_json::json!({"operation":"reset"});
            assert!(cmd(0, inspect()).starts_with("HTTP/1.1 200"));

            let claims = state.lock().unwrap().claims();
            let unknown = || {
                let mut s = state.lock().unwrap();
                report(&mut s, Report::Unknown);
                assert!(s.recovering.is_empty());
                assert_eq!(s.claims(), claims);
            };
            let recover = || {
                let mut s = state.lock().unwrap();
                let binding = Binding::restore(s.runs[&1].session.as_ref().unwrap()).unwrap();
                let model = s.runs[&1].model;
                report(&mut s, binding.started(model));
                assert_eq!(s.claims(), claims);
            };
            unknown();
            assert!(exchange(1, false).is_err());
            assert!(exchange(1, true).is_err());
            let operations = || fs::read_to_string(root.join("operations")).unwrap();
            let before = operations();
            assert!(cmd(1, reset()).starts_with("HTTP/1.1 503"));
            assert!(cmd(1, inspect()).starts_with("HTTP/1.1 503"));
            assert_eq!(operations(), before);

            recover();
            assert_eq!(exchange(1, false).unwrap(), status);
            let stale = serde_json::json!({"operation":"tap_at","frame":0,"x":0.5,"y":0.5});
            assert!(cmd(1, stale).starts_with("HTTP/1.1 409"));
            assert!(cmd(1, reset()).starts_with("HTTP/1.1 409"));
            assert_eq!(operations(), before);
            assert!(cmd(1, inspect()).starts_with("HTTP/1.1 200"));
            assert!(cmd(2, reset()).starts_with("HTTP/1.1 200"));
            assert!(cmd(3, serde_json::json!({"operation":"stop"})).starts_with("HTTP/1.1 200"));
            assert!(response(owner).starts_with("HTTP/1.1 200"));
            fs::remove_file(root.join("explore-run")).unwrap();
            assert_eq!(
                operations()
                    .lines()
                    .filter(|l| l.starts_with("delete "))
                    .count(),
                1
            );

            unknown();
            assert!(exchange(1, false).is_err());
            let before = operations();
            assert!(response(post(b"s", b"t")).starts_with("HTTP/1.1 503"));
            assert_eq!(operations(), before);
            assert_eq!(
                fs::read_to_string(root.join("receipts/1/latest")).unwrap(),
                "pending"
            );
            recover();
            assert_eq!(exchange(1, false).unwrap(), status);
            assert!(response(post(b"s", b"t")).starts_with("HTTP/1.1 200"));
            let ops = operations();
            assert_eq!(ops.lines().filter(|l| l.starts_with("clone ")).count(), 2);
            assert_eq!(ops.lines().filter(|l| l.starts_with("delete ")).count(), 2);
            assert!(ops.find("delete ").unwrap() < ops.rfind("clone ").unwrap());
            assert_eq!(
                fs::read_to_string(root.join("receipts/1/latest"))
                    .unwrap()
                    .len(),
                64
            );

            report(
                &mut state.lock().unwrap(),
                Report::Blocked("stopped".into()),
            );
            assert!(exchange(1, false).is_err());
            assert!(state.lock().unwrap().claims().is_empty());
            assert!(exchange(1, true).is_err());
        });
    }
}
