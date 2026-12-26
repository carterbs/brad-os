//! Worker-side only. The host supplies the assignment before the worker creates
//! its clone. No MCP argument chooses a checkout or changes the assigned base.
use super::{git_output, require};
use rustix::fs::{open, Mode, OFlags};
use std::{
    fs::File,
    io::{self, Error, Read},
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    process::Command,
};

#[derive(Clone)]
pub(super) struct Assignment {
    pub(super) root: PathBuf,
    pub(super) issue: u64,
    pub(super) run: u64,
    pub(super) head: String,
}

// Keep the original directories open so a removed inode cannot be recycled.
pub(super) struct BoundCheckout {
    assignment: Assignment,
    pins: Vec<(PathBuf, File)>,
    registration: PathBuf,
}

pub(super) struct Candidate {
    tree: String,
    scratch: PathBuf,
    pin: File,
}

impl Candidate {
    pub(super) fn new(root: &Path, tree: &str) -> io::Result<Self> {
        let scratch = root.join("scratch");
        let pin = open(
            &scratch,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW,
            Mode::empty(),
        )?
        .into();
        let candidate = Self {
            tree: tree.into(),
            scratch,
            pin,
        };
        candidate.scratch()?;
        require(
            crate::factory::github::valid_sha(tree),
            "invalid candidate tree",
        )?;
        Ok(candidate)
    }

    pub(super) fn tree(&self) -> &str {
        &self.tree
    }

    pub(super) fn scratch(&self) -> io::Result<&Path> {
        let m = self.scratch.symlink_metadata()?;
        let pin = self.pin.metadata()?;
        require(
            m.is_dir()
                && m.uid() == rustix::process::geteuid().as_raw()
                && m.mode() & 0o777 == 0o700
                && (m.dev(), m.ino()) == (pin.dev(), pin.ino())
                && self.scratch.canonicalize()? == self.scratch,
            "invalid candidate scratch",
        )?;
        Ok(&self.scratch)
    }
}

pub(super) fn pinned_git(repo: &Path) -> Command {
    let mut git = Command::new("/usr/bin/git");
    git.current_dir(repo)
        .env_clear()
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_NO_REPLACE_OBJECTS", "1")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .args(["-c", "core.fsmonitor=false"]);
    git
}

pub(super) fn exact_tree(repo: &Path, tree: &str) -> io::Result<()> {
    let mut git = pinned_git(repo);
    let actual = git_output(
        git.args(["rev-parse", "--verify", "HEAD^{tree}"]),
        "candidate tree",
    )?;
    require(
        actual == format!("{tree}\n").as_bytes(),
        "wrong candidate tree",
    )?;
    for cached in [false, true] {
        let mut git = pinned_git(repo);
        git.args(["diff", "--quiet", "--no-ext-diff", "--no-textconv"]);
        if cached {
            git.arg("--cached");
        }
        git.args(["HEAD", "--"]);
        git_output(&mut git, "clean candidate source")?;
    }
    Ok(())
}

fn metadata_line(path: &Path) -> io::Result<String> {
    let file: File = open(
        path,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK,
        Mode::empty(),
    )?
    .into();
    let meta = file.metadata()?;
    require(meta.is_file() && meta.len() <= 4096, "invalid Git metadata")?;
    let mut data = String::new();
    file.take(4097).read_to_string(&mut data)?;
    require(data.len() <= 4096, "oversized Git metadata")?;
    Ok(data.trim_end_matches(['\r', '\n']).to_owned())
}

impl Assignment {
    pub(super) fn bind(&self) -> io::Result<BoundCheckout> {
        let mut pins = Vec::new();
        let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW;
        let private = self.registration()?;
        for name in [
            "",
            "source",
            "source/.git",
            "source/.git/worktrees",
            "worktree",
        ]
        .map(|name| self.root.join(name))
        .into_iter()
        .chain([private.clone()])
        {
            let file = open(&name, flags, Mode::empty())?;
            pins.push((name, file.into()));
        }
        let bound = BoundCheckout {
            assignment: self.clone(),
            registration: private,
            pins,
        };
        bound.verify()?;
        Ok(bound)
    }

    fn registration(&self) -> io::Result<PathBuf> {
        let meta = self.root.symlink_metadata()?;
        require(
            self.issue > 0
                && self.run > 0
                && crate::factory::github::valid_sha(&self.head)
                && meta.is_dir()
                && meta.mode() & 0o077 == 0
                && meta.uid() == rustix::process::geteuid().as_raw()
                && self.root.canonicalize()? == self.root,
            "invalid QA assignment",
        )?;
        let repo = self.root.join("worktree");
        let common = self.root.join("source/.git");
        let registry = common.join("worktrees");
        let link = repo.join(".git");
        require(
            repo.canonicalize()? == repo && registry.canonicalize()? == registry,
            "invalid checkout path",
        )?;
        let pointer = metadata_line(&link)?;
        let private = repo.join(
            pointer
                .strip_prefix("gitdir: ")
                .ok_or(Error::other("unlinked checkout"))?,
        );
        require(
            private.parent() == Some(registry.as_path())
                && private.canonicalize()? == private
                && private.join(metadata_line(&private.join("gitdir"))?) == link
                && metadata_line(&private.join("HEAD"))?
                    == format!("ref: refs/heads/factory/task-{}-{}", self.issue, self.run),
            "unregistered task checkout",
        )?;
        Ok(private)
    }

    pub(super) fn verify(&self) -> io::Result<PathBuf> {
        let private = self.registration()?;
        let repo = self.root.join("worktree");
        let common = self.root.join("source/.git");
        let data = git_output(
            Command::new("/usr/bin/git")
                .current_dir(&repo)
                .env_clear()
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .env("GIT_NO_REPLACE_OBJECTS", "1")
                .args([
                    "rev-parse",
                    "--path-format=absolute",
                    "--show-toplevel",
                    "--absolute-git-dir",
                    "--git-common-dir",
                    "--verify",
                    "HEAD^{commit}",
                ]),
            "assigned checkout",
        )?;
        let expected = format!(
            "{}\n{}\n{}\n{}\n",
            repo.display(),
            private.display(),
            common.display(),
            self.head
        );
        require(data == expected.as_bytes(), "stale task checkout")?;
        Ok(repo)
    }
}

impl BoundCheckout {
    pub(super) fn verify(&self) -> io::Result<PathBuf> {
        let repo = self.assignment.verify()?;
        require(
            self.assignment.registration()? == self.registration,
            "changed task registration",
        )?;
        for (path, pin) in &self.pins {
            let original = pin.metadata()?;
            let current = path.symlink_metadata()?;
            require(
                current.is_dir()
                    && (current.dev(), current.ino()) == (original.dev(), original.ino()),
                "replaced task checkout",
            )?;
        }
        Ok(repo)
    }
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use std::{
        fs,
        os::unix::fs::{symlink, PermissionsExt},
    };

    fn git(at: &Path, args: &[&str]) -> String {
        let out = Command::new("/usr/bin/git")
            .current_dir(at)
            .env_clear()
            .args(["-c", "user.name=QA", "-c", "user.email=qa@example.invalid"])
            .args(args)
            .output()
            .unwrap();
        assert!(out.status.success(), "{:?}", out.stderr);
        String::from_utf8(out.stdout).unwrap().trim().to_owned()
    }

    pub(in crate::factory::vm) fn job() -> (tempfile::TempDir, Assignment) {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
        git(&root, &["init", "source"]);
        let source = root.join("source");
        git(&source, &["commit", "--allow-empty", "-m", "base"]);
        let head = git(&source, &["rev-parse", "HEAD"]);
        git(
            &source,
            &["worktree", "add", "-b", "factory/task-9-2", "../worktree"],
        );
        (
            dir,
            Assignment {
                root,
                issue: 9,
                run: 2,
                head,
            },
        )
    }

    #[test]
    fn verifies_assigned_branch_and_base_at_every_action() {
        let (_dir, mut assignment) = job();
        let repo = assignment.root.join("worktree");
        let bound = assignment.bind().unwrap();
        fs::write(repo.join("new"), "staged").unwrap();
        git(&repo, &["add", "new"]);
        assert_eq!(bound.verify().unwrap(), repo);
        assignment.issue += 1;
        assert!(assignment.verify().is_err());
        assignment.run = 0;
        assert!(assignment.verify().is_err());
        git(&repo, &["checkout", "--detach"]);
        assert!(bound.verify().is_err());
        git(&repo, &["checkout", "factory/task-9-2"]);
        git(&repo, &["commit", "-m", "other base"]);
        assert!(bound.verify().is_err());
    }

    #[test]
    fn rejects_replaced_checkout_even_with_valid_git_registration() {
        let (_dir, assignment) = job();
        let repo = assignment.root.join("worktree");
        let bound = assignment.bind().unwrap();
        let moved = assignment.root.join("moved");
        fs::rename(&repo, &moved).unwrap();
        symlink(&moved, &repo).unwrap();
        assert!(bound.verify().is_err());
        fs::remove_file(&repo).unwrap();
        fs::create_dir(&repo).unwrap();
        fs::copy(moved.join(".git"), repo.join(".git")).unwrap();
        assert_eq!(assignment.verify().unwrap(), repo);
        assert!(bound.verify().is_err());
    }

    #[test]
    fn rejects_unregistered_checkout_and_nonprivate_job() {
        let (_dir, assignment) = job();
        let root = &assignment.root;
        let backlink = root.join("source/.git/worktrees/worktree/gitdir");
        fs::write(backlink, "/wrong/worktree/.git\n").unwrap();
        assert!(assignment.verify().is_err());
        fs::set_permissions(root, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(assignment.bind().is_err());
    }

    #[test]
    fn candidate_tree_requires_immutable_clean_checkout() {
        let (_dir, assignment) = job();
        let repo = assignment.root.join("worktree");
        let path = repo.join("fixture");
        let write = |text| fs::write(&path, text).unwrap();
        write("committed");
        git(&repo, &["add", "fixture"]);
        git(&repo, &["commit", "-m", "fixture"]);
        let tree = git(&repo, &["rev-parse", "HEAD^{tree}"]);
        exact_tree(&repo, &tree).unwrap();
        assert!(exact_tree(&repo, &"b".repeat(40)).is_err());
        write("unstaged");
        assert!(exact_tree(&repo, &tree).is_err());
        git(&repo, &["add", "fixture"]);
        write("committed");
        assert!(exact_tree(&repo, &tree).is_err());
        git(&repo, &["reset", "--hard"]);
        exact_tree(&repo, &tree).unwrap();
    }

    #[test]
    fn candidate_scratch_must_be_private_and_keep_its_inode() {
        let (_dir, assignment) = job();
        let root = assignment.root;
        let scratch = root.join("scratch");
        assert!(Candidate::new(&root, &"a".repeat(40)).is_err());
        fs::create_dir(&scratch).unwrap();
        fs::set_permissions(&scratch, fs::Permissions::from_mode(0o700)).unwrap();
        assert!(Candidate::new(&root, "bad").is_err());
        let candidate = Candidate::new(&root, &"a".repeat(40)).unwrap();
        assert_eq!(candidate.scratch().unwrap(), scratch);
        fs::set_permissions(&scratch, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(candidate.scratch().is_err());
        let moved = root.join("moved-scratch");
        fs::rename(&scratch, &moved).unwrap();
        symlink(&moved, &scratch).unwrap();
        assert!(candidate.scratch().is_err());
        assert!(Candidate::new(&root, &"a".repeat(40)).is_err());
        fs::remove_file(&scratch).unwrap();
        fs::create_dir(&scratch).unwrap();
        fs::set_permissions(&scratch, fs::Permissions::from_mode(0o700)).unwrap();
        assert!(candidate.scratch().is_err());
    }
}
