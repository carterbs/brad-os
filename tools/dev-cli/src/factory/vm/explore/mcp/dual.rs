//! Offline operator canary. Two separate staged checkouts, stdio clients and
//! disconnected guests share one disposable two-slot pool.
//!
//! VM_LAB holds the pinned sandbox and profiles 2 and 3. VM_ROOT holds
//! the matching operator kit and both free slots. Use fresh VM_WORK_A and
//! VM_WORK_B job roots with linked factory/task-101-1 and factory/task-102-2
//! checkouts. Stage "QA Alpha" and "QA Beta" in the Profile navigation
//! titles, keeping the tab label "Profile". All roots live under /private/tmp.
//! Screens saved in each root's diagnostics directory give no QA credit.
use super::*;
use crate::factory::vm::{relay::Registration, worker_command};
use std::{
    io::BufReader,
    os::unix::fs::DirBuilderExt,
    process::{Child, ChildStdin},
    sync::mpsc::{self, Receiver},
};

fn lab_path(key: &str) -> PathBuf {
    let path = PathBuf::from(std::env::var_os(key).unwrap())
        .canonicalize()
        .unwrap();
    assert!(path.starts_with("/private/tmp") && path != Path::new("/private/tmp"));
    path
}

fn git(work: &Path, args: &[&str]) -> Vec<u8> {
    git_output(
        Command::new("/usr/bin/git")
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .current_dir(work)
            .args(args),
        "lab index",
    )
    .unwrap()
}

struct Worker {
    _registration: Registration,
    lease: Lease,
    child: Child,
    input: Option<ChildStdin>,
    replies: Receiver<String>,
    id: u32,
    work: PathBuf,
}

impl Drop for Worker {
    fn drop(&mut self) {
        self.input.take();
        if !matches!(self.child.try_wait(), Ok(Some(_))) {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
        // Lease drop revokes this binding even on test failure.
    }
}

impl Worker {
    fn launch(lab: &Path, root: &Path, work: PathBuf, profile: &str, issue: u64, run: u64) -> Self {
        assert!(!work.join("proof").try_exists().unwrap());
        fs::DirBuilder::new()
            .mode(0o700)
            .create(work.join("diagnostics"))
            .unwrap();
        let (mut lease, socket) = Lease::reserve().unwrap();
        lease.lab(socket, format!("dual-{profile}"), root.into());
        let head = String::from_utf8(git(&work.join("worktree"), &["rev-parse", "HEAD"])).unwrap();
        let command = worker_command(
            lab,
            profile,
            &work.join("factory-vm"),
            &work,
            issue,
            run,
            head.trim(),
            lease.credential(),
            None,
        )
        .unwrap();
        let registration = Registration::new(&root.join("interactive/socket"), command).unwrap();
        // The relay runs outside the sandbox. Only execute the operator kit binary.
        let mut child = Command::new(root.join("kit/factory-vm"))
            .env_clear()
            .arg("--mcp-relay")
            .arg(registration.path())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let input = child.stdin.take();
        let mut output = BufReader::new(child.stdout.take().unwrap());
        let (tx, replies) = mpsc::sync_channel(1);
        thread::spawn(move || loop {
            let mut line = String::new();
            if !matches!(output.by_ref().take(8<<20).read_line(&mut line),Ok(n) if n>0)
                || !line.ends_with('\n')
                || tx.send(line).is_err()
            {
                break;
            }
        });
        let mut w = Self {
            _registration: registration,
            lease,
            child,
            input,
            replies,
            id: 0,
            work,
        };
        let hello = w.rpc(
            "initialize",
            json!({"protocolVersion":VERSIONS[0],"capabilities":{},
            "clientInfo":{"name":"dual-lab","version":"1"}}),
        );
        assert!(hello["capabilities"]["tools"].is_object());
        w.send(json!({"jsonrpc":"2.0","method":"notifications/initialized"}));
        let tools = w.rpc("tools/list", json!({}));
        for name in [
            "simulator_start",
            "simulator_inspect",
            "simulator_tap_id",
            "simulator_stop",
        ] {
            assert!(tools["tools"]
                .as_array()
                .unwrap()
                .iter()
                .any(|tool| tool["name"] == name));
        }
        w
    }

    fn send(&mut self, request: Value) {
        let stdin = self.input.as_mut().unwrap();
        writeln!(stdin, "{request}").unwrap();
        stdin.flush().unwrap();
    }

    fn rpc(&mut self, method: &str, params: Value) -> Value {
        self.id += 1;
        self.send(json!({"jsonrpc":"2.0","id":self.id,"method":method,"params":params}));
        let line = self.replies.recv_timeout(Duration::from_secs(75)).unwrap();
        assert!(!line.contains(self.lease.credential()));
        let reply: Value = serde_json::from_str(&line).unwrap();
        assert!(reply["id"] == self.id && reply.get("error").is_none());
        reply["result"].clone()
    }

    fn tool(&mut self, name: &str, args: Value) -> Value {
        self.rpc("tools/call", json!({"name":name,"arguments":args}))
    }

    fn initial(&mut self, started: Instant) -> String {
        loop {
            assert!(started.elapsed() < Duration::from_secs(1080));
            let result = self.tool("simulator_inspect", json!({}));
            if result["content"][1]["type"] == "image" {
                let (index, rows) = self.capture("initial", &result);
                assert_eq!(index, 0);
                let mut profile = rows
                    .iter()
                    .filter(|row| row["role"] == "button" && row["label"] == "Profile");
                let target = profile.next().unwrap();
                assert!(profile.next().is_none() && target["enabled"] == true);
                return target["id"].as_str().unwrap().to_owned();
            }
            let status = self.tool("simulator_status", json!({}));
            assert!(status["content"][0]["text"] == "starting");
            thread::sleep(Duration::from_secs(4));
        }
    }

    fn capture(&self, name: &str, result: &Value) -> (u64, Vec<Value>) {
        assert!(result["isError"] == false && result["content"][1]["mimeType"] == "image/png");
        let image = STANDARD
            .decode(result["content"][1]["data"].as_str().unwrap())
            .unwrap();
        assert!(image.starts_with(b"\x89PNG\r\n\x1a\n") && image.len() > 1000);
        let map = result["content"][0]["text"].as_str().unwrap();
        let mut rows = map
            .lines()
            .skip(1)
            .map(|line| serde_json::from_str::<Value>(line).unwrap());
        let header = rows.next().unwrap();
        for (axis, offset) in [("width", 16), ("height", 20)] {
            assert!(
                header[axis] == u32::from_be_bytes(image[offset..offset + 4].try_into().unwrap())
            );
        }
        let dir = self.work.join("diagnostics");
        for (ext, data) in [("png", image.as_slice()), ("txt", map.as_bytes())] {
            File::create_new(dir.join(format!("{name}.{ext}")))
                .unwrap()
                .write_all(data)
                .unwrap();
        }
        (header["frame"].as_u64().unwrap(), rows.collect())
    }

    fn profile(&mut self, id: &str, own: &str, other: &str) -> u64 {
        let started = Instant::now();
        let mut result = self.tool("simulator_tap_id", json!({"label":id,"frame":0}));
        while !has_label(&result, own) && started.elapsed() < Duration::from_secs(12) {
            assert!(result["isError"] == false && !has_label(&result, other));
            thread::sleep(Duration::from_millis(300));
            result = self.tool("simulator_inspect", json!({}));
        }
        assert!(has_label(&result, own) && !has_label(&result, other));
        self.capture("profile", &result).0
    }

    fn stop(mut self) {
        let result = self.tool("simulator_stop", json!({}));
        assert!(result["isError"] == false && result["content"][0]["text"] == "closed");
        assert!(self.tool("simulator_inspect", json!({}))["isError"] == true);
        self.input.take();
        let start = Instant::now();
        while self.child.try_wait().unwrap().is_none() {
            assert!(start.elapsed() < Duration::from_secs(15));
            thread::sleep(Duration::from_millis(100));
        }
        assert!(self.child.wait().unwrap().success());
        assert!(!self.work.join("proof").try_exists().unwrap());
    }
}

fn has_label(result: &Value, marker: &str) -> bool {
    result["content"][0]["text"]
        .as_str()
        .unwrap()
        .lines()
        .skip(1)
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .any(|row| row["label"].as_str().is_some_and(|s| s.contains(marker)))
}

fn clones(root: &Path) -> usize {
    ["factory-qa-1", "factory-qa-2"]
        .iter()
        .filter(|name| root.join("vms/vms").join(name).try_exists().unwrap())
        .count()
}

// Add a disposable index entry only. Leave the staged app and working files intact.
struct Drift {
    repo: PathBuf,
    marker: tempfile::NamedTempFile,
    original: Vec<u8>,
}
impl Drift {
    fn inject(work: &Path) -> Self {
        let repo = work.join("worktree");
        let original = git(&repo, &["write-tree"]);
        let marker = tempfile::NamedTempFile::new_in(repo.join("ios/BradOS")).unwrap();
        git(&repo, &["add", "-f", "--", marker.path().to_str().unwrap()]);
        let drift = Self {
            repo,
            marker,
            original,
        };
        assert!(git(&drift.repo, &["write-tree"]) != drift.original);
        drift
    }
}
impl Drop for Drift {
    fn drop(&mut self) {
        let result = Command::new("/usr/bin/git")
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .current_dir(&self.repo)
            .args(["update-index", "--force-remove", "--"])
            .arg(self.marker.path().strip_prefix(&self.repo).unwrap())
            .status();
        if !thread::panicking() {
            assert!(result.unwrap().success());
            assert!(git(&self.repo, &["write-tree"]) == self.original);
        }
    }
}

#[test]
#[ignore = "requires a dedicated offline lab, two clean slots and two distinct staged app markers"]
fn sandbox_mcp_pair() {
    let lab = lab_path("VM_LAB");
    let root = lab_path("VM_ROOT");
    let (a, b) = (lab_path("VM_WORK_A"), lab_path("VM_WORK_B"));
    assert!(
        a != b
            && git(&a.join("worktree"), &["write-tree"])
                != git(&b.join("worktree"), &["write-tree"])
    );
    fs::DirBuilder::new()
        .mode(0o700)
        .recursive(true)
        .create(root.join("interactive/socket"))
        .unwrap();
    assert_eq!(clones(&root), 0);
    let mut a = Worker::launch(&lab, &root, a, "profile2", 101, 1);
    let mut b = Worker::launch(&lab, &root, b, "profile3", 102, 2);
    assert!(a.lease.credential() != b.lease.credential());
    let started = Instant::now();
    for w in [&mut a, &mut b] {
        assert!(w.tool("simulator_start", json!({}))["isError"] == false);
    }
    let (id_a, id_b) = thread::scope(|scope| {
        let first = scope.spawn(|| a.initial(started));
        let second = b.initial(started);
        (first.join().unwrap(), second)
    });
    assert_eq!(clones(&root), 2);
    eprintln!(
        "MCP dual screens ready after {}ms",
        started.elapsed().as_millis()
    );
    let (left, right) = ("QA Alpha", "QA Beta");
    let last = thread::scope(|scope| {
        let first = scope.spawn(|| a.profile(&id_a, left, right));
        let second = b.profile(&id_b, right, left);
        assert!(first.join().unwrap() > 0 && second > 0);
        second
    });
    let drift = Drift::inject(&a.work);
    let denied = a.tool("simulator_inspect", json!({}));
    assert!(
        denied["isError"] == true
            && denied["content"][0]["text"]
                .as_str()
                .unwrap()
                .starts_with("stale_tree.")
            && denied["content"]
                .as_array()
                .unwrap()
                .iter()
                .all(|item| item["type"] == "text")
    );
    assert_eq!(clones(&root), 2);
    a.stop();
    drop(drift);
    assert_eq!(clones(&root), 1);
    let result = b.tool("simulator_inspect", json!({}));
    assert!(has_label(&result, right) && !has_label(&result, left));
    assert!(b.capture("after-peer-stop", &result).0 > last);
    b.stop();
    assert_eq!(clones(&root), 0);
    eprintln!(
        "MCP dual session clean after {}ms",
        started.elapsed().as_millis()
    );
}
