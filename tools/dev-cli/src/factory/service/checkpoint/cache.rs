use super::*;
use rustix::fs::{fcntl_lock, openat, unlinkat, AtFlags, Dir, FlockOperation, Mode, OFlags};
use std::{io::Read, process::Command as Process};

fn ensure(ok: bool, why: &'static str) -> io::Result<()> {
    if ok {
        Ok(())
    } else {
        Err(io::Error::other(why))
    }
}

// No argv or descriptor names leave this probe.
fn busy(job: &Path) -> io::Result<bool> {
    let name = job.file_name().unwrap().as_encoded_bytes();
    if std::env::current_exe()?.starts_with(job) || std::env::current_dir()?.starts_with(job) {
        return Ok(true);
    }
    // Exclude our pinned directory handles and Cargo locks.
    let exclude = format!("^{}", std::process::id());
    for (program, args) in [
        ("/bin/ps", &["-axww", "-o", "command="][..]),
        ("/usr/sbin/lsof", &["-nP", "-Fn", "-p", &exclude][..]),
    ] {
        let mut child = Process::new(program)
            .args(args)
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()?;
        let stdout = child.stdout.take().unwrap();
        let reader = std::thread::spawn(move || {
            let mut data = Vec::new();
            stdout.take(16 << 20).read_to_end(&mut data)?;
            Ok::<_, io::Error>(data)
        });
        let deadline = Instant::now() + Duration::from_secs(3);
        while child.try_wait()?.is_none() {
            if Instant::now() >= deadline {
                let _ = child.kill();
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let result = child.wait_with_output()?;
        let data = reader
            .join()
            .map_err(|_| io::Error::other("process reader failed"))??;
        ensure(
            result.status.success()
                && result.stderr.is_empty()
                && !data.is_empty()
                && data.len() < 16 << 20,
            "process inventory unavailable",
        )?;
        if data.windows(name.len()).any(|w| w == name) {
            return Ok(true);
        }
    }
    Ok(false)
}

struct Owner {
    uid: u32,
    dev: u64,
}
impl Owner {
    fn child(&self, parent: &File, name: &str, flags: OFlags) -> io::Result<File> {
        let file = File::from(openat(
            parent,
            name,
            flags | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK,
            Mode::empty(),
        )?);
        let m = file.metadata()?;
        ensure(
            m.uid() == self.uid
                && m.dev() == self.dev
                && m.mode() & 0o022 == 0
                && if flags.contains(OFlags::DIRECTORY) {
                    m.is_dir()
                } else {
                    m.is_file() && m.nlink() == 1
                },
            "foreign, linked or shared entry",
        )?;
        Ok(file)
    }
    fn dir(&self, parent: &File, name: &str) -> io::Result<File> {
        self.child(parent, name, OFlags::RDONLY | OFlags::DIRECTORY)
    }
}

// Only outputs explicitly listed by rustc in the adjacent dep-info.
// Keep dep-info itself, build script trees, hard links and arbitrary evidence.
fn dep_info(name: &str) -> Option<String> {
    let stem = match name.split_once('.') {
        Some((stem, "rlib" | "rmeta" | "dylib" | "so")) => stem.strip_prefix("lib")?,
        None => name,
        _ => return None,
    };
    let (krate, hash) = stem.rsplit_once('-')?;
    (!krate.is_empty()
        && krate
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
        && hash.len() == 16
        && hash.bytes().all(|b| b.is_ascii_hexdigit()))
    .then(|| format!("{stem}.d"))
}

struct Batch {
    _lock: File,
    deps: ExecutorLock,
    files: Vec<(String, u64, u64)>,
}

fn inspect(owner: &Owner, target: &File, path: &Path, profile: &str) -> io::Result<Batch> {
    let dir = owner.dir(target, profile)?;
    let lock = owner.child(&dir, ".cargo-lock", OFlags::RDWR)?;
    fcntl_lock(&lock, FlockOperation::NonBlockingLockExclusive)?;
    let deps = owner.dir(&dir, "deps")?;
    // Darwin treats flock and fcntl as competing even within one process.
    // Serialize cleaners separately while retaining the Cargo file lock.
    deps.try_lock()
        .map_err(|_| io::Error::other("dependency directory busy"))?;
    // Explicitly unlock on every exit even if another thread forked mid-pass.
    let deps = ExecutorLock(deps);
    let base = path.join(profile).join("deps");
    let mut files = vec![];
    let mut budget = 64 * 1024 * 1024;
    for (i, item) in Dir::read_from(&deps.0)?.enumerate() {
        ensure(i < 16384, "directory limit")?;
        let item = item?;
        let name = item
            .file_name()
            .to_str()
            .map_err(|_| io::Error::other("invalid name"))?;
        if matches!(name, "." | "..") {
            continue;
        }
        let stat = rustix::fs::statat(&deps.0, name, AtFlags::SYMLINK_NOFOLLOW)?;
        ensure(
            rustix::fs::FileType::from_raw_mode(stat.st_mode) != rustix::fs::FileType::Symlink,
            "linked dependency",
        )?;
        let Some(info) = dep_info(name) else { continue };
        if stat.st_nlink != 1 {
            continue;
        }
        let mut file = owner.child(&deps.0, name, OFlags::RDONLY)?;
        let mut magic = [0; 8];
        if file.read_exact(&mut magic).is_err()
            || !match name.rsplit_once('.') {
                Some((_, "rlib")) => &magic == b"!<arch>\n",
                Some((_, "rmeta")) => magic.starts_with(b"rust\0"),
                _ => magic.starts_with(b"\xcf\xfa\xed\xfe") || magic.starts_with(b"\x7fELF"),
            }
        {
            continue;
        }
        let meta = file.metadata()?;
        let Ok(dep) = owner.child(&deps.0, &info, OFlags::RDONLY) else {
            continue;
        };
        let mut text = Vec::new();
        dep.take(1024 * 1024).read_to_end(&mut text)?;
        ensure(text.len() <= budget, "dep-info limit")?;
        budget -= text.len();
        let prefix = format!("{}: ", base.join(name).display());
        if text
            .split(|&b| b == b'\n')
            .any(|line| line.starts_with(prefix.as_bytes()))
        {
            files.push((name.to_owned(), meta.ino(), meta.blocks() * 512));
        }
    }
    Ok(Batch {
        _lock: lock,
        deps,
        files,
    })
}

#[derive(Default)]
struct Audit {
    before: u64,
    after: u64,
}

fn clean(
    private: &Path,
    jobs: &Path,
    state: &Snapshot,
    id: u64,
    dry: bool,
    probe: impl Fn(&Path) -> io::Result<bool>,
) -> io::Result<Audit> {
    let run = &state.runs[&id];
    let issue = state
        .issues
        .get(&run.issue)
        .ok_or(io::Error::other("missing issue"))?;
    let claimed = state.runs.iter().any(|(n, r)| {
        r.issue == run.issue
            && (r.stopped.is_none()
                || !matches!(r.phase, RunPhase::Stopped(_))
                || r.quarantine.is_some()
                || state.recovering.contains(n)
                || state.attention.contains(n))
    });
    let assigned = issue.tasks.values().any(|t| {
        matches!(
            t.status,
            Status::Assigned(_) | Status::Checking(_) | Status::Integrating(_)
        )
    });
    let pending = state.pending.values().any(|e| {
        matches!(e,
        Effect::Launch{run,..}|Effect::Observe{run}|Effect::Cancel{run}|
        Effect::Check{run,..}|Effect::Publish{run,..} if *run==id)
    });
    ensure(
        !claimed && !assigned && !pending,
        "active or uncertain claim",
    )?;
    ensure(
        !state.paused.contains(&run.issue)
            && !state
                .reconciliations
                .values()
                .any(|c| c.request.issue == run.issue),
        "held or reconciling",
    )?;
    ensure(
        private.canonicalize()? == private && private.metadata()?.mode() & 0o022 == 0,
        "untrusted registry root",
    )?;
    check_registry(private)?;
    let entry = record(private, jobs, id, run).ok_or(io::Error::other("no trusted checkpoint"))?;
    let job = entry.job;
    ensure(job.canonicalize()? == job, "noncanonical job")?;
    let owner = Owner {
        uid: private.symlink_metadata()?.uid(),
        dev: jobs.symlink_metadata()?.dev(),
    };
    let open_job = || {
        let dir = owner.dir(
            &File::open(jobs)?,
            job.file_name().unwrap().to_str().unwrap(),
        )?;
        let m = dir.metadata()?;
        ensure(
            m.mode() & 0o077 == 0 && entry.directory_id == Some((m.dev(), m.ino())),
            "unverified job identity",
        )?;
        Ok::<_, io::Error>(dir)
    };
    let tree = owner.dir(&open_job()?, "worktree")?;
    let target = owner.dir(&tree, "target")?;
    let mut tag = String::new();
    owner
        .child(&target, "CACHEDIR.TAG", OFlags::RDONLY)?
        .take(512)
        .read_to_string(&mut tag)?;
    ensure(tag.starts_with("Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n"),"not Cargo")?;
    let path = job.join("worktree/target");
    let mut batches = vec![];
    for profile in ["debug", "release"] {
        match owner.dir(&target, profile) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            other => {
                other?;
            }
        }
        batches.push(inspect(&owner, &target, &path, profile)?);
    }
    if batches.iter().any(|b| !b.files.is_empty()) {
        ensure(!probe(&job)?, "live process")?;
        let current = owner.dir(&owner.dir(&open_job()?, "worktree")?, "target")?;
        ensure(
            current.metadata()?.ino() == target.metadata()?.ino(),
            "target changed",
        )?;
    }
    let mut audit = Audit::default();
    let apply = || -> io::Result<()> {
        for batch in batches {
            for (name, ino, bytes) in batch.files {
                let handle = owner.child(&batch.deps.0, &name, OFlags::RDONLY)?;
                let current = handle.metadata()?;
                ensure(
                    current.ino() == ino && current.blocks() * 512 == bytes,
                    "changed output",
                )?;
                if dry {
                    audit.after += current.blocks() * 512;
                } else {
                    unlinkat(&batch.deps.0, name.as_str(), AtFlags::empty())?;
                    ensure(handle.metadata()?.nlink() == 0, "output still linked")?;
                }
                audit.before += bytes;
            }
        }
        Ok(())
    };
    if let Err(e) = apply() {
        eprintln!(
            "{}",
            json!({"event":"cargo-cache-interrupted","run":id,"dry_run":dry,"reason":e.to_string(),"confirmed_removed_bytes":audit.before-audit.after})
        );
        return Err(e);
    }
    Ok(audit)
}

#[cfg(test)]
mod tests {
    use super::super::tests::{assignment, launch, retry};
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn bounded_restart_and_terminal_priority() {
        let mut s = assignment();
        for n in 3..=25 {
            s.runs.insert(n, s.runs[&2].clone());
        }
        let mut r = Reaper::default();
        let now = Instant::now();
        assert_eq!(r.select(&s, now).len(), 8);
        assert!(r.select(&s, now).is_empty());
        r.stopped(2);
        assert_eq!(r.select(&s, now), BTreeSet::from([2]));
        assert!(r.select(&s, now + Duration::from_secs(31)).contains(&17));
        assert!(Reaper::default().select(&s, now).contains(&25));
    }

    #[test]
    fn process_inventory_fails_closed_or_sees_running_executable() {
        let temp = tempfile::Builder::new()
            .prefix("brados-job.")
            .tempdir()
            .unwrap();
        let job = temp.path().canonicalize().unwrap();
        let exe = job.join("probe");
        // Keep the writable executable descriptor out of the parallel test
        // runner. A concurrent fork can inherit it until exec, causing ETXTBSY.
        assert!(Process::new("/bin/cp")
            .arg("/bin/sleep")
            .arg(&exe)
            .status()
            .unwrap()
            .success());
        use std::os::unix::process::CommandExt;
        let mut child = Process::new(&exe).arg0("sleep").arg("20").spawn().unwrap();
        let active = busy(&job);
        child.kill().unwrap();
        child.wait().unwrap();
        assert!(active.as_ref().copied().unwrap_or(true));
        if std::env::var_os("BRAD_TEST_PROCESS_PROBE").is_some() {
            assert!(active.unwrap());
            assert!(!busy(&job).unwrap());
        }
    }

    #[test]
    fn stopped_build_rebuild_and_resume() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let mut state = assignment();
        let checkpoint = launch(&root, &state, 2);
        let job = Path::new(checkpoint["job"].as_str().unwrap());
        let tree = job.join("worktree");
        fs::create_dir_all(tree.join("src")).unwrap();
        fs::create_dir_all(tree.join("data/src")).unwrap();
        fs::write(
            tree.join("data/Cargo.toml"),
            "[package]\nname='data'\nversion='0.1.0'\nedition='2021'\n",
        )
        .unwrap();
        fs::write(
            tree.join("data/src/lib.rs"),
            "pub static DATA: [u8;1048576] = [1;1048576];",
        )
        .unwrap();
        fs::write(tree.join("Cargo.toml"),"[package]\nname='probe'\nversion='0.1.0'\nedition='2021'\n[dependencies]\ndata={path='data'}\n").unwrap();
        fs::write(
            tree.join("src/lib.rs"),
            "pub const X: &[u8] = &[1;1048576];",
        )
        .unwrap();
        fs::write(job.join("recovery.patch"), "keep").unwrap();
        let deps = tree.join("target/debug/deps");
        let build = || {
            assert!(std::process::Command::new(env!("CARGO"))
                .current_dir(&tree)
                .args(["build", "--offline", "--target-dir", "target"])
                .status()
                .unwrap()
                .success());
            // Cargo 1.100 always uses per-crate build directories. Recreate
            // the deployed Mac's older layout with real rustc outputs while
            // leaving the new layout outside the cleaner's allowlist.
            if tree.join("target/debug/build/data").is_dir() {
                fs::create_dir_all(&deps).unwrap();
                assert!(Process::new("rustc")
                    .current_dir(&tree)
                    .args([
                        "--crate-name",
                        "data",
                        "--crate-type",
                        "lib",
                        "--emit=dep-info,metadata,link",
                        "-C",
                        "extra-filename=-0123456789abcdef",
                        "--out-dir",
                    ])
                    .arg(&deps)
                    .arg("data/src/lib.rs")
                    .status()
                    .unwrap()
                    .success());
            }
        };
        build();
        let evidence = deps.join("qa.log");
        fs::write(&evidence, "keep").unwrap();
        let check = |s: &Snapshot, dry, busy| clean(&root, &root, s, 2, dry, |_| Ok(busy));
        assert!(check(&state, false, false).is_err());
        retry(&mut state, 2);
        assert!(check(&state, false, false).is_err());
        let mut next = state.runs.remove(&3).unwrap();
        let issue = state.runs[&2].issue;
        for task in state.issues.get_mut(&issue).unwrap().tasks.values_mut() {
            task.status = Status::Waiting;
        }
        state.pending.clear();
        state.runs.retain(|&id, _| id == 2);
        state.recovering.insert(2);
        assert!(check(&state, false, false).is_err());
        state.recovering.clear();
        state.runs.insert(3, next.clone());
        assert!(check(&state, false, false).is_err());
        state.runs.remove(&3);
        assert!(check(&state, false, true).is_err());
        let shared = fs::read_dir(&deps)
            .unwrap()
            .flatten()
            .map(|e| e.path())
            .find(|p| {
                p.file_name()
                    .unwrap()
                    .to_str()
                    .unwrap()
                    .starts_with("libdata-")
                    && p.extension().unwrap() == "rlib"
            })
            .unwrap();
        // A concurrent replacement after inspection must survive. On retry
        // the old dep-info alone cannot authorize deleting a non-binary.
        let saved = root.join("saved");
        let interrupted = clean(&root, &root, &state, 2, false, |_| {
            fs::rename(&shared, &saved)?;
            fs::write(&shared, "unpublished")?;
            Ok(false)
        });
        assert!(interrupted.is_err());
        let _ = check(&state, false, false).unwrap();
        assert_eq!(fs::read_to_string(&shared).unwrap(), "unpublished");
        fs::rename(saved, &shared).unwrap();
        build();
        let outside = root.join("shared");
        let unshared = check(&state, true, false).unwrap().before;
        let allocated = shared.metadata().unwrap().blocks() * 512;
        assert!(allocated > 0);
        fs::hard_link(&shared, &outside).unwrap();
        assert_eq!(
            check(&state, true, false).unwrap().before,
            unshared - allocated
        );
        fs::remove_file(outside).unwrap();
        let link = deps.join("linked");
        symlink(&evidence, &link).unwrap();
        assert!(check(&state, false, false).is_err());
        fs::remove_file(link).unwrap();
        let lock = File::open(&deps).unwrap();
        lock.try_lock().unwrap();
        assert!(check(&state, false, false).is_err());
        lock.unlock().unwrap();
        #[cfg(target_os = "macos")]
        {
            let cargo = File::open(tree.join("target/debug/.cargo-lock")).unwrap();
            cargo.try_lock().unwrap();
            assert!(check(&state, false, false).is_err());
            cargo.unlock().unwrap();
        }
        let mut restarted = Reaper::default();
        let mut leases = BTreeMap::new();
        if let Ok((lease, _)) = vm::Lease::reserve() {
            leases.insert(2, lease);
            restarted.pass(&root, &root, &state, &leases, false);
            leases.clear();
        }
        restarted.stopped(2);
        restarted.pass(&root, &root, &state, &leases, true);
        let preview = check(&state, true, false).unwrap();
        assert!(preview.before >= 1048576 && preview.before == preview.after);
        let actual = if std::env::var_os("BRAD_TEST_PROCESS_PROBE").is_some() {
            clean(&root, &root, &state, 2, false, busy).unwrap()
        } else {
            check(&state, false, false).unwrap()
        };
        eprintln!("allocated bytes {} -> {}", actual.before, actual.after);
        assert_eq!(actual.before, preview.before);
        assert_eq!(actual.after, 0);
        assert_eq!(check(&state, false, false).unwrap().before, 0);
        build();
        next.stopped = Some(9);
        next.phase = RunPhase::Stopped("Submitted".into());
        state.runs.insert(3, next);
        state.runs.get_mut(&2).unwrap().phase = RunPhase::Stopped("Submitted".into());
        assert!(check(&state, false, false).unwrap().before > 0);
        assert_eq!(fs::read_to_string(evidence).unwrap(), "keep");
        assert_eq!(
            fs::read_to_string(job.join("recovery.patch")).unwrap(),
            "keep"
        );
        assert_eq!(read(&root, &root, 2, &state.runs[&2]).unwrap(), job);
        let resumed = launch(&root, &state, 3);
        assert_eq!(resumed["prior"][0]["job"], checkpoint["job"]);
        fs::rename(tree.join("target"), job.join("external")).unwrap();
        assert!(check(&state, false, false).is_err());
        symlink(job.join("external"), tree.join("target")).unwrap();
        assert!(check(&state, false, false).is_err());
    }
}

// Only called by the pinned, exclusive executor. A restart loses the
// optimization queue, never the checkpoint or the durable stop record.
#[derive(Default)]
pub(in crate::factory::service) struct Reaper {
    urgent: BTreeSet<u64>,
    cursor: u64,
    next: Option<Instant>,
}

impl Reaper {
    pub(in crate::factory::service) fn stopped(&mut self, id: u64) {
        self.urgent.insert(id);
    }

    fn select(&mut self, state: &Snapshot, now: Instant) -> BTreeSet<u64> {
        let mut ids = BTreeSet::new();
        if let Some(id) = self.urgent.pop_first() {
            ids.insert(id);
        }
        if self.next.is_none_or(|deadline| now >= deadline) {
            self.next = Some(now + Duration::from_secs(30));
            let mut scan = state.runs.range(..=self.cursor).rev();
            if self.cursor == 0 {
                scan = state.runs.range(..=u64::MAX).rev();
            }
            for (&id, _) in scan.take(8) {
                self.cursor = id.saturating_sub(1);
                ids.insert(id);
            }
            if state.runs.range(..=self.cursor).next().is_none() {
                self.cursor = 0
            }
        }
        ids
    }

    pub(in crate::factory::service) fn tick(
        &mut self,
        state: &Snapshot,
        leases: &BTreeMap<u64, vm::Lease>,
    ) {
        let private = Path::new(identity::ROOT).join("private");
        let dry = std::env::var_os("BRAD_FACTORY_CACHE_MODE").as_deref()
            != Some(std::ffi::OsStr::new("apply"));
        self.pass(&private, Path::new("/private/tmp"), state, leases, dry);
    }

    fn pass(
        &mut self,
        private: &Path,
        jobs: &Path,
        state: &Snapshot,
        leases: &BTreeMap<u64, vm::Lease>,
        dry: bool,
    ) {
        let deadline = Instant::now() + Duration::from_secs(8);
        for id in self.select(state, Instant::now()) {
            if Instant::now() >= deadline {
                self.stopped(id);
                continue;
            }
            let result = if leases.keys().any(|n| {
                state
                    .runs
                    .get(n)
                    .is_none_or(|r| r.issue == state.runs[&id].issue)
            }) {
                Err(io::Error::other("VM lease"))
            } else {
                clean(private, jobs, state, id, dry, busy)
            };
            let audit = match result {
                Ok(a) => {
                    json!({"reason":if dry{"preview"}else{"verified Cargo outputs"},"allocated_before":a.before,"allocated_after":a.after,"removed_bytes":a.before-a.after})
                }
                Err(e) => json!({"reason":e.to_string(),"status":"deferred"}),
            };
            eprintln!(
                "{}",
                json!({"event":"cargo-cache","run":id,"dry_run":dry,"audit":audit})
            );
        }
    }
}
