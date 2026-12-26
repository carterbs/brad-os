//! Protected promotion transport for an operator-owned qualification repository.
//! Git verifies exact refs for both source and authority together with the main
//! update. No network provider, credential, or approval writer lives here.
use super::{git, Action, Commit, Pull, PullState, Remote, RemoteWriter, Target};
use crate::factory::{
    github::{valid_sha, CHECKS},
    hash,
};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use std::{
    collections::BTreeSet,
    fs,
    io::Write,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    process::Stdio,
};

const POLICY: &str = "refs/factory/qualification/policy";
const PULLS: &str = "refs/factory/qualification/pulls";
const CI: &str = "refs/factory/qualification/ci";
const MAIN: &str = "refs/heads/main";

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Policy {
    version: u32,
    required_reviews: u32,
    checks: BTreeSet<String>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Review {
    number: u64,
    base: String,
    head: String,
    approved: bool,
    merged: Option<String>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct CheckRun {
    commit: String,
    passed: BTreeSet<String>,
}

#[derive(Debug)]
pub struct Local {
    repo: PathBuf,
}

impl Local {
    /// The repository is an isolated, private destination supplied by the
    /// operator. Its existing policy and review records are host input.
    pub fn open(repo: &Path) -> Result<Self, String> {
        let canonical = repo
            .canonicalize()
            .map_err(|_| "qualification repository unavailable")?;
        let meta =
            fs::symlink_metadata(repo).map_err(|_| "qualification repository unavailable")?;
        if repo != canonical
            || !meta.is_dir()
            || meta.mode() & 0o077 != 0
            || meta.uid() != rustix::process::geteuid().as_raw()
        {
            return Err(
                "qualification repository must be a canonical private operator directory".into(),
            );
        }
        let local = Self { repo: canonical };
        if local.run(&["rev-parse", "--is-bare-repository"], "")? != "true"
            || Path::new(&local.run(
                &["rev-parse", "--path-format=absolute", "--git-common-dir"],
                "",
            )?) != local.repo
            || !local.run(&["remote"], "")?.is_empty()
        {
            return Err("qualification requires a bare Git repository with no remotes".into());
        }
        local.policy()?;
        if local
            .run(
                &["config", "--local", "--includes", "--name-only", "--list"],
                "",
            )?
            .lines()
            .any(|line| line.eq_ignore_ascii_case("core.hookspath"))
            || match fs::read_dir(local.repo.join("hooks")) {
                Ok(entries) => entries.into_iter().any(|entry| {
                    entry.map_or(true, |entry| {
                        !entry.file_name().to_string_lossy().ends_with(".sample")
                    })
                }),
                Err(error) => error.kind() != std::io::ErrorKind::NotFound,
            }
        {
            return Err("qualification repository already has custom Git hooks".into());
        }
        Ok(local)
    }

    fn run(&self, args: &[&str], input: &str) -> Result<String, String> {
        git::command(&self.repo)
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .and_then(|mut child| {
                let written = child
                    .stdin
                    .take()
                    .ok_or_else(|| std::io::Error::other("missing Git input"))
                    .and_then(|mut stdin| stdin.write_all(input.as_bytes()));
                let output = child.wait_with_output()?;
                written?;
                Ok(output)
            })
            .map_err(|_| "qualification Git command unavailable")
            .and_then(|out| {
                if !out.status.success() {
                    return Err("qualification Git command or ref transaction rejected");
                }
                String::from_utf8(out.stdout).map_err(|_| "invalid qualification Git response")
            })
            .map(|text| text.trim().to_owned())
            .map_err(str::to_owned)
    }

    fn reference(&self, path: &str) -> Result<Option<String>, String> {
        let raw = self.run(
            &[
                "for-each-ref",
                "--format=%(refname) %(objectname) symref=%(symref)",
                path,
            ],
            "",
        )?;
        if raw.is_empty() {
            return Ok(None);
        }
        let mut row = raw.split(' ');
        let (Some(actual), Some(oid), Some("symref="), None) =
            (row.next(), row.next(), row.next(), row.next())
        else {
            return Err("malformed or symbolic qualification ref".into());
        };
        if actual != path || !valid_sha(oid) {
            return Err("ambiguous qualification ref".into());
        }
        Ok(Some(oid.to_owned()))
    }

    fn record<T: DeserializeOwned>(&self, path: &str) -> Result<Option<(String, T)>, String> {
        let Some(oid) = self.reference(path)? else {
            return Ok(None);
        };
        let raw = self.run(&["cat-file", "blob", &oid], "")?;
        let value =
            serde_json::from_str(&raw).map_err(|_| "invalid qualification authority record")?;
        Ok(Some((oid, value)))
    }

    fn prepare_record(&self, value: &impl Serialize) -> Result<String, String> {
        let raw =
            serde_json::to_string(value).map_err(|_| "cannot serialize qualification record")?;
        let oid = self.run(&["hash-object", "-w", "--stdin"], &raw)?;
        if !valid_sha(&oid) {
            return Err("qualification Git returned an invalid authority object".into());
        }
        Ok(oid)
    }

    fn policy(&self) -> Result<(String, Policy), String> {
        let (oid, policy): (_, Policy) =
            self.record(POLICY)?.ok_or("missing qualification policy")?;
        if policy.version != 1 || policy.required_reviews != 1 || policy.checks != required_checks()
        {
            return Err(
                "qualification policy requires the pinned CI checks and independent review".into(),
            );
        }
        Ok((oid, policy))
    }

    fn review(&self, branch: &str) -> Result<Option<(String, Review)>, String> {
        let path = pull_ref(branch)?;
        let value: Option<(_, Review)> = self.record(&path)?;
        if value.as_ref().is_some_and(|(_, review)| {
            review.number != number(branch)
                || !valid_sha(&review.base)
                || !valid_sha(&review.head)
                || review
                    .merged
                    .as_ref()
                    .is_some_and(|oid| !valid_sha(oid) || !review.approved)
        }) {
            return Err("invalid qualification review binding".into());
        }
        Ok(value)
    }

    fn ci(&self, commit: &str) -> Result<Option<String>, String> {
        if !valid_sha(commit) {
            return Err("invalid qualification CI identity".into());
        }
        let value: Option<(_, CheckRun)> = self.record(&format!("{CI}/{commit}"))?;
        match value {
            None => Ok(None),
            Some((oid, result))
                if result.commit == commit && result.passed == required_checks() =>
            {
                Ok(Some(oid))
            }
            Some((_, result)) if result.commit == commit => Ok(None),
            Some(_) => Err("qualification CI refers to another commit".into()),
        }
    }

    fn update(&self, commands: &str) -> Result<(), String> {
        self.run(&["update-ref", "--no-deref", "--stdin"], commands)
            .map(|_| ())
    }

    fn promote(
        &self,
        target: &Target,
        expected_number: u64,
        expected_policy: &str,
        before_update: impl FnOnce() -> Result<(), String>,
    ) -> Result<(), String> {
        let branch = target.branch()?;
        let path = pull_ref(&branch)?;
        let (policy_oid, policy) = self.policy()?;
        let (review_oid, mut review) = self
            .review(&branch)?
            .ok_or("qualification review unavailable")?;
        let checks_oid = self
            .ci(&target.head)?
            .ok_or("qualification candidate CI has not passed")?;
        if hash(&policy) != expected_policy
            || review.number != expected_number
            || !review.approved
            || review.base != target.predecessor
            || review.head != target.head
            || review.merged.is_some()
            || !git::contains(&self.repo, &target.predecessor, &target.head)?
            || git::object(&self.repo, &target.head)?.tree != target.tree
        {
            return Err("qualification promotion authority or candidate changed".into());
        }
        let merge = git::build_commit(&self.repo, target, &target.tree)?;
        review.merged = Some(merge.head.clone());
        let merged_review = self.prepare_record(&review)?;
        before_update()?;
        self.update(&format!(
            "verify {POLICY} {policy_oid}\nverify {CI}/{} {checks_oid}\nverify refs/heads/{branch} {}\nupdate {path} {merged_review} {review_oid}\nupdate {MAIN} {} {}\n",
            target.head, target.head, merge.head, target.predecessor,
        ))
    }
}

fn required_checks() -> BTreeSet<String> {
    CHECKS.into_iter().map(str::to_owned).collect()
}

fn pull_ref(branch: &str) -> Result<String, String> {
    let id = branch
        .strip_prefix("factory/release-")
        .filter(|id| id.len() == 64)
        .filter(|id| {
            id.bytes()
                .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
        })
        .ok_or("invalid qualification candidate branch")?;
    Ok(format!("{PULLS}/{id}"))
}

fn number(branch: &str) -> u64 {
    // Every valid branch contains a 64-digit digest. The number is only a
    // display/selection aid. Authorization uses the full candidate branch.
    let id = branch.strip_prefix("factory/release-").unwrap();
    u64::from_str_radix(&id[..15], 16).unwrap() + 1
}

impl Remote for Local {
    fn protection(&mut self) -> Result<String, String> {
        self.policy().map(|(_, policy)| hash(&policy))
    }

    fn tip(&mut self, branch: &str) -> Result<Option<String>, String> {
        if !matches!(branch, "main" | "integration") {
            pull_ref(branch)?;
        }
        self.reference(&format!("refs/heads/{branch}"))
    }

    fn commit(&mut self, head: &str) -> Result<Commit, String> {
        git::object(&self.repo, head)
    }

    fn contains(&mut self, ancestor: &str, head: &str) -> Result<bool, String> {
        git::contains(&self.repo, ancestor, head)
    }

    fn pull(&mut self, branch: &str) -> Result<Option<Pull>, String> {
        Ok(self.review(branch)?.map(|(_, review)| Pull {
            number: review.number,
            base: review.base,
            head: review.head,
            state: review.merged.map_or(
                PullState::Open {
                    clean: review.approved,
                },
                PullState::Merged,
            ),
        }))
    }

    fn checks_passed(&mut self, head: &str) -> Result<bool, String> {
        self.ci(head).map(|x| x.is_some())
    }
}

impl RemoteWriter for Local {
    fn send(&mut self, action: &Action) -> Result<(), String> {
        match action {
            Action::PublishRef(target) => {
                let branch = target.branch()?;
                let (policy, _) = self.policy()?;
                if git::object(&self.repo, &target.head)?.tree != target.tree
                    || !git::contains(&self.repo, &target.predecessor, &target.head)?
                {
                    return Err("qualification candidate tree or ancestry changed".into());
                }
                self.update(&format!(
                    "verify {POLICY} {policy}\nverify {MAIN} {}\ncreate refs/heads/{branch} {}\n",
                    target.predecessor, target.head
                ))
            }
            Action::OpenPull(target) => {
                let branch = target.branch()?;
                let path = pull_ref(&branch)?;
                let (policy, _) = self.policy()?;
                let review = self.prepare_record(&Review {
                    number: number(&branch),
                    base: target.predecessor.clone(),
                    head: target.head.clone(),
                    approved: false,
                    merged: None,
                })?;
                self.update(&format!("verify {POLICY} {policy}\nverify {MAIN} {}\nverify refs/heads/{branch} {}\ncreate {path} {review}\n",
                    target.predecessor, target.head))
            }
            Action::AuthorizeMerge { .. } => return Err("unsupported provider merge check".into()),
            Action::MergePull {
                target,
                number,
                protection,
            } => self.promote(target, *number, protection, || Ok(())),
        }
    }
}

#[cfg(test)]
mod tests;
