//! Optional, host-installed simulator bridge. Only the scheduler chooses a
//! profile, checkout, executable and base. The relay receives no VM credential.
use super::*;
use std::os::unix::fs::MetadataExt;

pub(super) struct Worker {
    relay: relay::Registration,
    _slot: File,
}

#[allow(clippy::too_many_arguments)]
pub(super) fn worker_command(
    sandbox: &Path,
    profile: &str,
    binary: &Path,
    root: &Path,
    issue: u64,
    run: u64,
    head: &str,
    credential: &str,
    tree: Option<&str>,
) -> io::Result<Command> {
    let meta = root.symlink_metadata()?;
    require(
        meta.is_dir()
            && meta.mode() & 0o077 == 0
            && root.canonicalize()? == root
            && meta.uid() == rustix::process::geteuid().as_raw()
            && issue > 0
            && run > 0
            && crate::factory::github::valid_sha(head)
            && !credential.is_empty()
            && matches!(
                profile,
                "profile1" | "profile2" | "profile3" | "profile4" | "profile5"
            ),
        "invalid simulator registration",
    )?;
    if let Some(tree) = tree {
        checkout::Candidate::new(root, tree)?;
    }
    let mut command = Command::new(sandbox.join("codex-aarch64-apple-darwin"));
    command
        .env_clear()
        .env(
            "HOME",
            std::env::var_os("HOME").ok_or(Error::other("missing home"))?,
        )
        .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
        .env("CODEX_HOME", sandbox.join(profile))
        .env(ENV, credential)
        .current_dir(root)
        .args(["sandbox", "-P", "code", "--"])
        .arg(binary)
        .arg(if tree.is_some() {
            "--assigned-candidate-mcp"
        } else {
            "--assigned-mcp"
        })
        .arg(issue.to_string())
        .arg(run.to_string())
        .arg(head)
        .arg(meta.dev().to_string())
        .arg(meta.ino().to_string())
        .stderr(Stdio::null());
    command.args(tree);
    Ok(command)
}

fn checked(path: &Path) -> io::Result<File> {
    let m = path.symlink_metadata()?;
    require(
        m.is_file()
            && path.canonicalize()? == path
            && m.mode() & 0o022 == 0
            && m.uid() == rustix::process::geteuid().as_raw(),
        "invalid simulator deployment",
    )?;
    File::open(path)
}

fn digest(path: &Path) -> io::Result<String> {
    let mut hash = Sha256::new();
    io::copy(&mut checked(path)?, &mut hash)?;
    Ok(format!("{:x}", hash.finalize()))
}

fn slot(sandbox: &Path, binary: &Path, kit: &Path) -> io::Result<(String, File)> {
    let mut receipt = String::new();
    checked(&sandbox.join("qualified"))?
        .take(1024)
        .read_to_string(&mut receipt)?;
    let exe = digest(binary)?;
    require(exe == digest(kit)?, "mismatched simulator binaries")?;
    let mut hashes = vec![exe, digest(&sandbox.join("codex-aarch64-apple-darwin"))?];
    let mut free = None;
    for index in 1..=5 {
        let name = format!("profile{index}");
        let path = sandbox.join(&name).join("config.toml");
        hashes.push(digest(&path)?);
        if free.is_none() {
            let lock = checked(&path)?;
            if lock.try_lock().is_ok() {
                free = Some((name, lock));
            }
        }
    }
    require(
        receipt == format!("{}\n", hashes.join("\n")),
        "unqualified simulator registration",
    )?;
    free.ok_or(Error::other("no simulator profile"))
}

impl Lease {
    pub(in crate::factory) fn register(
        &mut self,
        deployment: &Path,
        job: &Path,
        issue: u64,
        run: u64,
        head: &str,
    ) -> io::Result<()> {
        self.register_worker(deployment, job, issue, run, head, None)
    }
    pub(in crate::factory) fn register_candidate(
        &mut self,
        deployment: &Path,
        job: &Path,
        issue: u64,
        run: u64,
        head: &str,
        tree: &str,
    ) -> io::Result<()> {
        self.register_worker(deployment, job, issue, run, head, Some(tree))
    }
    fn register_worker(
        &mut self,
        deployment: &Path,
        job: &Path,
        issue: u64,
        run: u64,
        head: &str,
        tree: Option<&str>,
    ) -> io::Result<()> {
        let private = deployment.join("private");
        let sandbox = private.join("simulator");
        let binary = deployment.join("bin/factory-vm");
        let (profile, lock) = slot(&sandbox, &binary, &private.join("vm/kit/factory-vm"))?;
        let command = worker_command(
            &sandbox,
            &profile,
            &binary,
            job,
            issue,
            run,
            head,
            self.credential(),
            tree,
        )?;
        let relay = relay::Registration::new(&private, command)?;
        self.registration = Some(Worker { relay, _slot: lock });
        Ok(())
    }
    pub(in crate::factory) fn simulator(&self) -> Option<&Path> {
        self.registration.as_ref().map(|w| w.relay.path())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{symlink, PermissionsExt};

    #[test]
    fn registration_requires_matching_pins_and_an_exclusive_profile() {
        let d = tempfile::tempdir_in("/tmp").unwrap();
        let root = d.path().canonicalize().unwrap();
        let private = root.join("private");
        let sandbox = private.join("simulator");
        let binary = root.join("bin/factory-vm");
        let kit = private.join("vm/kit/factory-vm");
        let codex = sandbox.join("codex-aarch64-apple-darwin");
        let receipt = sandbox.join("qualified");
        let mut pins = String::new();
        for path in [binary.clone(), kit.clone(), codex.clone()]
            .into_iter()
            .chain((1..=5).map(|n| sandbox.join(format!("profile{n}/config.toml"))))
        {
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, b"fixture").unwrap();
            if path != kit {
                pins.push_str(&format!("{}\n", digest(&path).unwrap()));
            }
        }
        fs::set_permissions(&private, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
        assert!(slot(&sandbox, &binary, &kit).is_err());
        fs::write(&receipt, pins).unwrap();
        let mut locks = vec![];
        for i in 1..=5 {
            let (name, file) = slot(&sandbox, &binary, &kit).unwrap();
            assert_eq!(name, format!("profile{i}"));
            locks.push(file);
        }
        assert!(slot(&sandbox, &binary, &kit).is_err());
        locks.clear();
        let mut lease = Lease::proxy("private-marker".into(), "test".into());
        let head = "a".repeat(40);
        assert!(lease.simulator().is_none());
        lease.register(&root, &root, 101, 1, &head).unwrap();
        let path = lease.simulator().unwrap().to_owned();
        assert!(path.exists());
        drop(lease);
        assert!(!path.exists());
        let command = worker_command(
            &sandbox,
            "profile1",
            &binary,
            &root,
            101,
            1,
            &head,
            "private-marker",
            None,
        )
        .unwrap();
        assert!(command.get_args().all(|v| v != "private-marker"));
        assert_eq!(command.get_envs().count(), 4);
        let mut lease = Lease::proxy("private-marker".into(), "test".into());
        let tree = "b".repeat(40);
        assert!(lease
            .register_candidate(&root, &root, 101, 1, &head, &tree)
            .is_err());
        let scratch = root.join("scratch");
        fs::create_dir(&scratch).unwrap();
        fs::set_permissions(&scratch, fs::Permissions::from_mode(0o700)).unwrap();
        let candidate = worker_command(
            &sandbox,
            "profile1",
            &binary,
            &root,
            101,
            1,
            &head,
            "private-marker",
            Some(&tree),
        )
        .unwrap();
        assert!(candidate
            .get_args()
            .any(|v| v == "--assigned-candidate-mcp"));
        assert_eq!(candidate.get_args().last().unwrap(), tree.as_str());
        assert!(candidate.get_args().all(|v| v != "private-marker"));
        lease
            .register_candidate(&root, &root, 101, 1, &head, &tree)
            .unwrap();
        let path = lease.simulator().unwrap().to_owned();
        assert!(path.exists());
        drop(lease);
        assert!(!path.exists());
        assert!(
            worker_command(&sandbox, "../code", &binary, &root, 101, 1, &head, "dummy", None)
                .is_err()
        );
        fs::write(&kit, b"changed").unwrap();
        assert!(slot(&sandbox, &binary, &kit).is_err());
        fs::write(&kit, b"fixture").unwrap();
        fs::write(&codex, b"changed").unwrap();
        assert!(slot(&sandbox, &binary, &kit).is_err());
        fs::remove_file(&codex).unwrap();
        symlink(&kit, &codex).unwrap();
        assert!(slot(&sandbox, &binary, &kit).is_err());
    }
}
