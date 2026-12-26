//! Disposable real Git refs and commits with a synthetic PR and CI provider.
use super::*;
use std::{
    collections::{BTreeMap, BTreeSet},
    io::Write,
    path::Path,
    process::{Command, Stdio},
};

pub(crate) struct LocalRemote {
    repo: tempfile::TempDir,
    pulls: BTreeMap<String, Pull>,
    green: BTreeSet<String>,
    drift_at_merge: bool,
}

impl LocalRemote {
    pub(crate) fn new() -> Self {
        let remote = Self {
            repo: tempfile::tempdir().unwrap(),
            pulls: BTreeMap::new(),
            green: BTreeSet::new(),
            drift_at_merge: false,
        };
        remote
            .command(&["init", "--bare", "--initial-branch=main"], "")
            .unwrap();
        let (head, _) = remote.commit_source("baseline", None);
        for branch in ["main", "integration"] {
            remote
                .update_refs(&format!("create refs/heads/{branch} {head}\n"))
                .unwrap();
        }
        remote
    }

    pub(crate) fn path(&self) -> &Path {
        self.repo.path()
    }

    fn command(&self, args: &[&str], input: &str) -> Result<String, String> {
        let mut child = Command::new("git")
            .current_dir(self.path())
            .args([
                "-c",
                "user.name=QA",
                "-c",
                "user.email=qa@example.invalid",
                "-c",
                "commit.gpgSign=false",
            ])
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| e.to_string())?;
        child
            .stdin
            .take()
            .unwrap()
            .write_all(input.as_bytes())
            .map_err(|e| e.to_string())?;
        let result = child.wait_with_output().map_err(|e| e.to_string())?;
        if !result.status.success() {
            return Err(format!("fixture Git declined {}", args[0]));
        }
        Ok(String::from_utf8(result.stdout).unwrap().trim().to_owned())
    }

    fn commit_source(&self, label: &str, parent: Option<&str>) -> (String, String) {
        let blob = self
            .command(&["hash-object", "-w", "--stdin"], label)
            .unwrap();
        let tree = self
            .command(&["mktree"], &format!("100644 blob {blob}\trelease.txt\n"))
            .unwrap();
        let mut args = vec!["commit-tree", &tree];
        if let Some(parent) = parent {
            args.extend(["-p", parent]);
        }
        let head = self.command(&args, label).unwrap();
        (head, tree)
    }

    fn update_refs(&self, input: &str) -> Result<(), String> {
        self.command(&["update-ref", "--stdin"], input).map(|_| ())
    }

    pub(crate) fn mark_green(&mut self, head: &str) {
        self.green.insert(head.to_owned());
    }

    pub(crate) fn add_integration(&mut self, label: &str) -> (String, String) {
        let old = self.tip("integration").unwrap().unwrap();
        let (head, tree) = self.commit_source(label, Some(&old));
        self.update_refs(&format!("update refs/heads/integration {head} {old}\n"))
            .unwrap();
        (head, tree)
    }

    pub(crate) fn move_main_during_next_merge(&mut self) {
        self.drift_at_merge = true;
    }

    fn transact_merge(
        &mut self,
        target: &Target,
        number: u64,
        protection: &str,
    ) -> Result<(), String> {
        let branch = target.branch()?;
        let pull = self.pull(&branch)?.ok_or("missing pull")?;
        if number != pull.number
            || pull.base != target.predecessor
            || pull.head != target.head
            || pull.state != (PullState::Open { clean: true })
            || protection != self.protection()?
        {
            return Err("promotion check changed".into());
        }
        let merge = self.command(
            &[
                "commit-tree",
                &target.tree,
                "-p",
                &target.predecessor,
                "-p",
                &target.head,
            ],
            "promotion",
        )?;
        if std::mem::take(&mut self.drift_at_merge) {
            let (contender, _) =
                self.commit_source("concurrent main change", Some(&target.predecessor));
            self.update_refs(&format!(
                "update refs/heads/main {contender} {}\n",
                target.predecessor
            ))?;
        }
        self.update_refs(&format!(
            "verify refs/heads/{branch} {}\nupdate refs/heads/main {merge} {}\n",
            target.head, target.predecessor,
        ))?;
        self.pulls.get_mut(&branch).unwrap().state = PullState::Merged(merge);
        Ok(())
    }
}

impl Remote for LocalRemote {
    fn protection(&mut self) -> Result<String, String> {
        Ok("c".repeat(64))
    }

    fn tip(&mut self, branch: &str) -> Result<Option<String>, String> {
        let reference = format!("refs/heads/{branch}");
        // The fixture owns its repository and the only expected rev-parse
        // failure is a ref that has not been created.
        Ok(self
            .command(&["rev-parse", "--verify", "--quiet", &reference], "")
            .ok()
            .filter(|tip| valid_sha(tip)))
    }

    fn commit(&mut self, head: &str) -> Result<Commit, String> {
        git::object(self.path(), head)
    }

    fn contains(&mut self, ancestor: &str, head: &str) -> Result<bool, String> {
        git::contains(self.path(), ancestor, head)
    }

    fn pull(&mut self, branch: &str) -> Result<Option<Pull>, String> {
        Ok(self.pulls.get(branch).cloned().map(|mut pull| {
            if matches!(pull.state, PullState::Open { .. }) {
                pull.state = PullState::Open {
                    clean: self.green.contains(&pull.head),
                };
            }
            pull
        }))
    }

    fn checks_passed(&mut self, head: &str) -> Result<bool, String> {
        Ok(self.green.contains(head))
    }
}

impl RemoteWriter for LocalRemote {
    fn send(&mut self, action: &Action) -> Result<(), String> {
        match action {
            Action::PublishRef(target) => {
                let branch = target.branch()?;
                self.update_refs(&format!(
                    "verify refs/heads/main {}\ncreate refs/heads/{branch} {}\n",
                    target.predecessor, target.head,
                ))
            }
            Action::OpenPull(target) => {
                let branch = target.branch()?;
                self.update_refs(&format!(
                    "verify refs/heads/main {}\nverify refs/heads/{branch} {}\n",
                    target.predecessor, target.head,
                ))?;
                if self.pulls.contains_key(&branch) {
                    return Err("fixture PR already exists".into());
                }
                self.pulls.insert(
                    branch,
                    Pull {
                        number: self.pulls.len() as u64 + 1,
                        base: target.predecessor.clone(),
                        head: target.head.clone(),
                        state: PullState::Open { clean: false },
                    },
                );
                Ok(())
            }
            Action::AuthorizeMerge { .. } => return Err("unsupported provider merge check".into()),
            Action::MergePull {
                target,
                number,
                protection,
            } => self.transact_merge(target, *number, protection),
        }
    }
}
