use super::*;
use std::{
    io::{BufRead, BufReader},
    net::{TcpListener, TcpStream},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    thread,
};
#[derive(Clone)]
pub(super) struct Permit(pub(super) Arc<AtomicBool>);
impl Permit {
    pub(super) fn new() -> Self {
        Self(Arc::new(AtomicBool::new(true)))
    }
    pub(super) fn active(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}
pub(crate) struct Lease {
    pub(super) credential: String,
    permit: Permit,
    binding: String,
    until: Instant,
}
impl Drop for Lease {
    fn drop(&mut self) {
        self.permit.0.store(false, Ordering::Release);
    }
}
fn read(stream: impl Read, token: &str) -> io::Result<Vec<u8>> {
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
    for line in lines {
        let (key, value) = line.split_once(':').ok_or(Error::other("invalid header"))?;
        match key.to_ascii_lowercase().as_str() {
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
    require(
        auth && (6..=MAX_TEST + MAX_SOURCE + 4).contains(&len),
        "unauthorized or oversized",
    )?;
    let mut bytes = vec![0; len];
    reader.read_exact(&mut bytes)?;
    unpack(&bytes)?;
    Ok(bytes)
}
fn respond(mut socket: TcpStream, status: &str, body: &[u8]) -> io::Result<()> {
    write!(socket,"HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",body.len())?;
    socket.write_all(body)
}
impl Lease {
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
                until: Instant::now() + Duration::from_secs(7200),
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
    pub(crate) fn bind(&mut self, listener: TcpListener, binding: String, root: PathBuf) {
        self.start(listener, binding, root, true);
    }
    #[cfg(test)]
    pub(super) fn lab(&mut self, listener: TcpListener, binding: String, root: PathBuf) {
        self.start(listener, binding, root, false);
    }
    fn start(&mut self, listener: TcpListener, binding: String, root: PathBuf, production: bool) {
        self.binding = binding;
        let token = self.credential.split_once('.').unwrap().1.to_owned();
        let permit = self.permit.clone();
        let until = self.until;
        thread::spawn(move || {
            while permit.active() && Instant::now() < until {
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
                let Ok(body) = read(&stream, &token) else {
                    let _ = respond(stream, "403 Forbidden", b"");
                    continue;
                };
                if !permit.active() || Instant::now() >= until {
                    break;
                }
                let started = Instant::now();
                let check = || {
                    require(
                        !production || qualified(&root),
                        "guest requires qualification",
                    )
                };
                let result = check()
                    .and_then(|_| host::run(&root, &permit, &body))
                    .and_then(|data| check().map(|_| data));
                if !permit.active() || Instant::now() >= until {
                    break;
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
        });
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
        assert_eq!(request(valid).unwrap(), b"\0\0\0\x01st");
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
