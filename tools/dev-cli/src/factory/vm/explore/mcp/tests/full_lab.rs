//! Exercise the assigned MCP and authenticated batch CLI on one disposable VM.
use super::*;
use crate::factory::vm::batch::BatchPlan;
use crate::runner::{spawn_in_process_group, terminate_process_group, ProcessGroup};
use std::{
    os::unix::fs::MetadataExt,
    process::{Child, ExitStatus},
};

const SLOTS: [&str; 2] = ["factory-qa-1", "factory-qa-2"];

#[derive(Debug, PartialEq, Eq)]
struct Guest {
    name: &'static str,
    device: u64,
    inode: u64,
}

fn guest(pool: &Path) -> io::Result<Option<Guest>> {
    let mut found = None;
    for name in SLOTS {
        match pool.join("vms/vms").join(name).symlink_metadata() {
            Ok(meta) => {
                require(
                    meta.is_dir() && found.is_none(),
                    "expected one disposable guest",
                )?;
                found = Some(Guest {
                    name,
                    device: meta.dev(),
                    inode: meta.ino(),
                });
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => (),
            Err(e) => return Err(e),
        }
    }
    Ok(found)
}

struct Lab {
    lease: Option<Lease>,
    pool: PathBuf,
}

impl Lab {
    fn close(&mut self) -> io::Result<()> {
        drop(self.lease.take());
        let started = Instant::now();
        while guest(&self.pool)?.is_some() {
            require(
                started.elapsed() < Duration::from_secs(45),
                "disposable guest deletion unconfirmed",
            )?;
            thread::sleep(Duration::from_millis(100));
        }
        Ok(())
    }
}

impl Drop for Lab {
    fn drop(&mut self) {
        if self.lease.is_some() && self.close().is_err() {
            eprintln!("Disposable guest deletion unconfirmed after lab failure");
        }
    }
}

struct Process {
    child: Child,
    group: Option<ProcessGroup>,
}

impl Process {
    fn spawn(command: &mut Command) -> io::Result<Self> {
        let (child, group) = spawn_in_process_group(command)?;
        Ok(Self {
            child,
            group: Some(group),
        })
    }

    fn wait(
        &mut self,
        timeout: Duration,
        mut observe: impl FnMut() -> io::Result<()>,
    ) -> io::Result<ExitStatus> {
        let start = Instant::now();
        loop {
            observe()?;
            if let Some(status) = self.child.try_wait()? {
                self.terminate();
                return Ok(status);
            }
            require(start.elapsed() < timeout, "lab client did not exit")?;
            thread::sleep(Duration::from_millis(100));
        }
    }

    fn terminate(&mut self) {
        if let Some(group) = self.group.take() {
            terminate_process_group(&mut self.child, group, Duration::from_secs(2));
        }
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        self.terminate();
    }
}

fn absolute(key: &str) -> PathBuf {
    let path = PathBuf::from(std::env::var_os(key).expect("missing opt-in lab input"));
    assert!(path.is_absolute(), "{key} must be an absolute lab path");
    path.canonicalize().unwrap()
}

fn sha(path: &Path) -> String {
    hex(&fs::read(path).unwrap())
}

fn check_receipts(proof: &Path, plan: &BatchPlan, tree: &str) {
    let result: Value =
        serde_json::from_slice(&fs::read(proof.join("batch.json")).unwrap()).unwrap();
    assert_eq!(result["tree"], tree);
    assert_eq!(result["plan_sha256"], plan.digest());
    let cases = result["scenarios"].as_array().unwrap();
    assert_eq!(cases.len(), plan.scenarios.len());
    let mut archive = None;
    for (case, scenario) in cases.iter().zip(&plan.scenarios) {
        assert_eq!(case["issue"], scenario.issue);
        assert_eq!(case["passed"], true);
        let journey = hex(scenario.swift.as_bytes());
        assert_eq!(case["journey_sha256"], journey);
        let dir = proof.join(scenario.issue.to_string());
        let receipt = fs::read_to_string(dir.join("source.txt")).unwrap();
        let lines: Vec<_> = receipt.lines().collect();
        assert_eq!(lines.len(), 3);
        assert_eq!(lines[..2], [tree, journey.as_str()]);
        assert!(lines[2].len() == 64 && lines[2].bytes().all(|b| b.is_ascii_hexdigit()));
        if let Some(previous) = &archive {
            assert_eq!(previous, lines[2]);
        } else {
            archive = Some(lines[2].to_owned());
        }
        assert!(!dir.join("unverified.txt").exists());
        assert_eq!(dir.join("core.log").is_file(), plan.brados_core);
        let log = fs::read_to_string(dir.join("journey.log")).unwrap();
        assert_eq!(log.lines().next(), Some("journey result Ok(())"));
        assert!(log
            .lines()
            .any(|line| line.starts_with("VM timing batch_app_reused=")));
        let stages: Value = serde_json::from_str(
            log.lines()
                .find_map(|line| line.strip_prefix("VM QA stages "))
                .expect("missing candidate stage outcomes"),
        )
        .unwrap();
        assert!(stages["first_failure"].is_null());
        let stages = stages["stages"].as_array().unwrap();
        for required in [
            "simulator",
            "backend_ready",
            "phone_ui",
            "evidence",
            "teardown",
        ] {
            assert!(
                stages
                    .iter()
                    .any(|stage| stage["stage"] == required && stage["passed"] == true),
                "issue {} missing fresh scenario stage {required}",
                scenario.issue
            );
        }
        assert!(stages.iter().all(|stage| stage["stage"] != "app_build"));
        for screen in ["screen-0.png", "screen-1.png"] {
            let image = fs::read(dir.join(screen)).unwrap();
            assert!(image.len() > 1_000 && image.starts_with(b"\x89PNG\r\n\x1a\n"));
        }
    }
}

#[test]
#[ignore = "requires one isolated offline Tart guest, pinned Codex, a linked checkout and VM_PLAN"]
fn sandbox_mcp_then_warm_batch() {
    let work = absolute("VM_WORK");
    let sandbox = absolute("VM_LAB");
    let pool = absolute("VM_ROOT");
    let manifest = absolute("VM_PLAN");
    let plan: BatchPlan = serde_json::from_slice(&fs::read(&manifest).unwrap()).unwrap();
    plan.validate().unwrap();
    assert!(
        plan.scenarios.len() >= 2,
        "use multiple scenarios to exercise reset"
    );
    assert_ne!(pool, supervisor::pool(), "use an isolated disposable pool");
    assert!(guest(&pool).unwrap().is_none(), "pool already has a guest");
    let head = std::env::var("VM_CANDIDATE_HEAD").unwrap();
    let tree = std::env::var("VM_CANDIDATE_TREE").unwrap();
    let repo = work.join("worktree");
    let actual_head = git_output(
        checkout::pinned_git(&repo).args(["rev-parse", "--verify", "HEAD^{commit}"]),
        "lab candidate commit",
    )
    .unwrap();
    assert_eq!(actual_head, format!("{head}\n").as_bytes());
    checkout::exact_tree(&repo, &tree).unwrap();
    let binary = work.join("factory-vm");
    assert_eq!(sha(&binary), sha(&pool.join("kit/factory-vm")));
    let scratch = work.join("scratch");
    let artifacts = scratch.join("full-lab-diagnostics");
    let proof = scratch.join("full-lab-proof");
    fs::create_dir(&artifacts).unwrap();

    let (mut lease, listener) = Lease::reserve().unwrap();
    lease.lab_warm(listener, pool.clone(), tree.clone(), plan.digest());
    let mut lab = Lab {
        lease: Some(lease),
        pool,
    };
    let lease = lab.lease.as_ref().unwrap();
    let mut command = crate::factory::vm::registration::worker_command(
        &sandbox,
        "profile1",
        &binary,
        &work,
        1,
        1,
        &head,
        lease.credential(),
        Some(&tree),
    )
    .unwrap();
    command.stdin(Stdio::piped()).stdout(Stdio::piped());
    let mut mcp = Process::spawn(&mut command).unwrap();
    let mut input = mcp.child.stdin.take().unwrap();
    let mut output = BufReader::new(mcp.child.stdout.take().unwrap());
    let mut expected_guest = None;
    run_mcp_canary(
        |request| {
            writeln!(input, "{request}").unwrap();
            input.flush().unwrap();
            if request.get("id").is_none() {
                return Value::Null;
            }
            let mut line = String::new();
            assert!(
                output.read_line(&mut line).unwrap() > 0,
                "assigned MCP closed"
            );
            let reply: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(reply["id"], request["id"]);
            assert!(reply["error"].is_null(), "assigned MCP RPC failed");
            let result = &reply["result"];
            if result["content"][1]["type"] == "image" {
                let active = guest(&lab.pool).unwrap().expect("MCP frame without guest");
                if let Some((pinned, _)) = &expected_guest {
                    assert_eq!(pinned, &active, "MCP switched guests");
                } else {
                    // Keep the old directory open so a replacement cannot
                    // accidentally compare equal by recycling its inode.
                    let pin = File::open(lab.pool.join("vms/vms").join(active.name)).unwrap();
                    let meta = pin.metadata().unwrap();
                    assert_eq!((active.device, active.inode), (meta.dev(), meta.ino()));
                    expected_guest = Some((active, pin));
                }
            }
            result.clone()
        },
        &artifacts,
    );
    drop(input);
    assert!(mcp
        .wait(Duration::from_secs(35), || Ok(()))
        .unwrap()
        .success());

    let (pinned, _pin) = expected_guest.expect("assigned simulator session never produced a frame");
    assert_eq!(
        guest(&lab.pool).unwrap().as_ref(),
        Some(&pinned),
        "MCP stop discarded the warm guest"
    );
    let start = Instant::now();
    let mut command = Command::new(&binary);
    command
        .current_dir(&repo)
        .env_clear()
        .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
        .env("TMPDIR", &scratch)
        .env(ENV, lease.credential())
        .args(["--candidate-batch"])
        .arg(&manifest)
        .arg(&proof)
        .stdin(Stdio::null());
    let mut batch = Process::spawn(&mut command).unwrap();
    let status = batch
        .wait(Duration::from_secs(2700), || {
            if let Some(active) = guest(&lab.pool)? {
                require(active == pinned, "candidate batch replaced the warm guest")?;
            }
            Ok(())
        })
        .unwrap();
    assert!(status.success(), "candidate batch command failed");
    check_receipts(&proof, &plan, &tree);
    eprintln!(
        "Warm candidate command verified {} reset scenarios in {}ms",
        plan.scenarios.len(),
        start.elapsed().as_millis()
    );
    lab.close().unwrap();
}
