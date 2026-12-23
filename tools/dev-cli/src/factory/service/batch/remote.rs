//! Offline GitHub read adapter. Pull requests and CI are the only simulated
//! metadata. Git supplies every object, parent, ref, diff and merge result.
use crate::factory::github::{self, BRADOS, CHECKS, INTEGRATION};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Write,
    path::Path,
    process::{Command, Output, Stdio},
};
use tempfile::TempDir;

#[test]
fn git_observations_track_real_conflict_resolution_and_check_identity() {
    let mut remote = Remote::new();
    let get = |r: &Remote, path: &str| r.fetch(&format!("repos/{BRADOS}/{path}")).unwrap();
    let root = remote.tip();
    let tree = remote.publish(7, 10, &root, false);
    let first = remote.issue_tip(7);
    let worker = remote.checkout(&tree);
    assert_eq!(git(worker.path(), &["write-tree"]), tree);
    assert_eq!(
        get(&remote, &format!("commits/{first}?per_page=100"))["files"][0]["filename"],
        "src/feature7.txt"
    );
    remote.advance(Some(7));
    assert!(github::protection::pair(|p| remote.fetch(p)).is_some());
    assert_eq!(
        github::current_base(&first, |p| remote.fetch(p)),
        Some(true)
    );
    assert_eq!(
        github::pr_needed(7, &first, None, |p| remote.fetch(p)),
        Some(true)
    );
    remote.open(7, &first);
    assert_eq!(get(&remote, "pulls/7")["mergeable_state"], "dirty");
    let checks = |r: &Remote, head: &str| {
        get(
            r,
            &format!("commits/{head}/check-runs?filter=latest&per_page=100"),
        )
    };
    remote.fail_ci(7);
    assert_eq!(
        checks(&remote, &first)["check_runs"][0]["conclusion"],
        "failure"
    );
    let base = remote.tip();
    remote.publish(7, 11, &first, true);
    let combined = remote.issue_tip(7);
    assert_eq!(get(&remote, "pulls/7")["mergeable_state"], "clean");
    assert_eq!(
        github::pr_needed(7, &combined, Some("7"), |p| remote.fetch(p)),
        Some(false)
    );
    assert_eq!(
        get(&remote, &format!("git/commits/{combined}"))["parents"],
        json!([{"sha":first},{"sha":base}])
    );
    assert_eq!(
        checks(&remote, &combined)["check_runs"][0]["conclusion"],
        "success"
    );
    remote.advance(None);
    remote.merge(7, &combined);
    let merged = remote.tip();
    assert_eq!(get(&remote, "pulls/7")["merge_commit_sha"], merged);
    let contents = git(
        remote.path(),
        &["show", &format!("{merged}:src/feature7.txt")],
    );
    assert!(
        contents.contains("protected")
            && contents.contains("run 10")
            && contents.contains("run 11")
    );
    assert_eq!(
        get(&remote, &format!("compare/{combined}...{merged}"))["status"],
        "ahead"
    );
}

#[test]
fn refs_enforce_operation_identity_and_duplicate_writes_fail() {
    let mut remote = Remote::new();
    let path = |suffix: &str| format!("repos/{BRADOS}/{suffix}");
    let root = remote.tip();
    let task = path("git/ref/heads/factory/task-2-12");
    let tasks = path("git/matching-refs/heads/factory/task-2-");
    let prs = path("pulls?state=all&head=carterbs%3Afactory%2Fissue-2&per_page=2");
    assert_eq!(remote.fetch(&task), None);
    assert_eq!(remote.fetch(&tasks), Some(json!([])));
    assert_eq!(remote.fetch(&prs), Some(json!([])));
    remote.publish(2, 12, &root, false);
    let head = remote.issue_tip(2);
    let row = remote.fetch(&task).unwrap();
    assert_eq!(row["object"]["sha"], head);
    assert_eq!(remote.fetch(&tasks), Some(json!([row])));
    let reject = |f: &mut dyn FnMut()| {
        assert!(std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).is_err())
    };
    reject(&mut || {
        remote.publish(2, 13, &root, false);
    });
    reject(&mut || {
        remote.publish(2, 12, &head, false);
    });
    assert_eq!(remote.issue_tip(2), head);
    remote.open(2, &head);
    reject(&mut || remote.open(2, &head));
    assert_eq!(remote.fetch(&prs).unwrap()[0]["number"], 2);
    remote.merge(2, &head);
    let merged = remote.tip();
    reject(&mut || remote.merge(2, &head));
    assert_eq!(remote.tip(), merged);
}

pub(super) struct Remote {
    repo: TempDir,
    pulls: BTreeMap<u64, Option<String>>,
    failed: BTreeSet<String>,
}

fn command(path: &Path, args: &[&str], input: &str) -> Output {
    let mut child = Command::new("git")
        .current_dir(path)
        .env_clear()
        .env(
            "PATH",
            "/Library/Developer/CommandLineTools/usr/bin:/usr/bin:/bin",
        )
        .env("HOME", path)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_ALLOW_PROTOCOL", "")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_AUTHOR_DATE", "2026-01-01T00:00:00Z")
        .env("GIT_COMMITTER_DATE", "2026-01-01T00:00:00Z")
        .args([
            "-c",
            "core.hooksPath=/dev/null",
            "-c",
            "user.name=Factory Fixture",
            "-c",
            "user.email=fixture@example.invalid",
        ])
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(input.as_bytes())
        .unwrap();
    child.wait_with_output().unwrap()
}

fn checked(out: Output) -> String {
    assert!(
        out.status.success(),
        "git: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8(out.stdout).unwrap().trim_end().to_owned()
}

fn git(path: &Path, args: &[&str]) -> String {
    checked(command(path, args, ""))
}

fn repository() -> TempDir {
    let repo = tempfile::tempdir().unwrap();
    git(
        repo.path(),
        &[
            "init",
            "--template=",
            "--initial-branch=integration",
            "--object-format=sha1",
        ],
    );
    repo
}

fn feature(issue: u64) -> String {
    format!("src/feature{issue}.txt")
}

impl Remote {
    pub(super) fn new() -> Self {
        let repo = repository();
        for (name, contents) in [
            ("ios/BradOS/Fixture.swift", "struct Fixture {}\n"),
            ("packages/functions/index.ts", "export {};\n"),
            ("scripts/otel-collector/config.yaml", "receivers: {}\n"),
            ("package.json", "{}\n"),
            ("package-lock.json", "{}\n"),
            ("tsconfig.json", "{}\n"),
        ] {
            let path = repo.path().join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, contents).unwrap();
        }
        git(repo.path(), &["add", "--all"]);
        git(repo.path(), &["commit", "-m", "Initial protected source"]);
        Self {
            repo,
            pulls: BTreeMap::new(),
            failed: BTreeSet::new(),
        }
    }

    pub(super) fn path(&self) -> &Path {
        self.repo.path()
    }
    fn git(&self, args: &[&str]) -> String {
        git(self.path(), args)
    }
    pub(super) fn tip(&self) -> String {
        self.git(&["rev-parse", "refs/heads/integration"])
    }
    pub(super) fn issue_tip(&self, issue: u64) -> String {
        self.git(&["rev-parse", &format!("refs/heads/factory/issue-{issue}")])
    }

    pub(super) fn checkout(&self, sha_or_tree: &str) -> TempDir {
        assert!(github::valid_sha(sha_or_tree));
        let dir = repository();
        fs::write(
            dir.path().join(".git/objects/info/alternates"),
            format!("{}\n", self.path().join(".git/objects").display()),
        )
        .unwrap();
        let head = if self.git(&["cat-file", "-t", sha_or_tree]) == "tree" {
            git(
                dir.path(),
                &["commit-tree", sha_or_tree, "-m", "Worker checkout"],
            )
        } else {
            sha_or_tree.to_owned()
        };
        git(dir.path(), &["reset", "--hard", &head]);
        dir
    }

    // Start from a complete parent tree, then stage a single worker-owned file.
    fn stage(&self, parent: &str, file: &str, content: &str) -> String {
        self.git(&["read-tree", "--reset", "-u", parent]);
        let path = self.path().join(file);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, content).unwrap();
        self.git(&["add", "--", file]);
        self.git(&["write-tree"])
    }

    pub(super) fn publish(&mut self, issue: u64, run: u64, head: &str, combine: bool) -> String {
        assert!(
            !matches!(self.pulls.get(&issue), Some(Some(_))),
            "already delivered"
        );
        let branch = format!("refs/heads/factory/issue-{issue}");
        let existing = self.git(&["for-each-ref", "--format=%(objectname)", &branch]);
        if !existing.is_empty() {
            assert_eq!(existing, head, "stale publication");
        }
        let base = self.tip();
        let file = feature(issue);
        let mut contents = String::new();
        if combine {
            assert_ne!(head, base);
            contents.push_str(&self.git(&["show", &format!("{base}:{file}")]));
            contents.push('\n');
            contents.push_str(&self.git(&["show", &format!("{head}:{file}")]));
            contents.push('\n');
        }
        contents.push_str(&format!("feature {issue} run {run}\n"));
        let tree = self.stage(if combine { &base } else { head }, &file, &contents);
        let staged = self.git(&["show", &format!("{tree}:{file}")]);
        assert_eq!(staged, contents.trim_end());
        let log = format!("{:x}", Sha256::digest(staged.as_bytes()));
        let msg=format!("Feature {issue} run {run}\n\nQA-Tree: {tree}\nQA-Tests: verified staged feature\nQA-Review: inspected file contents\nQA-UI: fixture behavior recorded\nQA-Log: {log}\nQA-Resolution: preserved protected and worker behavior in the staged feature");
        let mut args = vec!["commit-tree", &tree, "-p", head, "-m", &msg];
        if combine {
            args.extend(["-p", &base]);
        }
        let sha = self.git(&args);
        // Both refs advance atomically. The task ref must be unique and an
        // existing issue ref must still point at the assigned first parent.
        let update = if existing.is_empty() {
            format!("create {branch} {sha}")
        } else {
            format!("update {branch} {sha} {existing}")
        };
        let transaction = format!("create refs/heads/factory/task-{issue}-{run} {sha}\n{update}\n");
        checked(command(
            self.path(),
            &["update-ref", "--stdin"],
            &transaction,
        ));
        tree
    }

    pub(super) fn open(&mut self, issue: u64, head: &str) {
        assert_eq!(self.issue_tip(issue), head);
        assert!(!self.pulls.contains_key(&issue), "duplicate pull request");
        self.pulls.insert(issue, None);
    }

    pub(super) fn fail_ci(&mut self, issue: u64) {
        assert!(self.failed.insert(self.issue_tip(issue)));
    }

    pub(super) fn advance(&mut self, conflict: Option<u64>) {
        let old = self.tip();
        let path = conflict
            .map(feature)
            .unwrap_or_else(|| "independent.txt".into());
        let tree = self.stage(&old, &path, &format!("protected advance after {old}\n"));
        let new = self.git(&[
            "commit-tree",
            &tree,
            "-p",
            &old,
            "-m",
            "Concurrent protected change",
        ]);
        self.git(&["update-ref", "refs/heads/integration", &new, &old]);
    }

    fn merged_tree(&self, base: &str, head: &str) -> Option<String> {
        let result = command(self.path(), &["merge-tree", "--write-tree", base, head], "");
        if result.status.code() == Some(1) {
            return None;
        }
        Some(checked(result).lines().next().unwrap().to_owned())
    }

    pub(super) fn merge(&mut self, issue: u64, head: &str) {
        assert_eq!(
            self.pulls.get(&issue),
            Some(&None),
            "missing or already merged PR"
        );
        assert_eq!(self.issue_tip(issue), head);
        assert!(!self.failed.contains(head), "CI is red");
        let base = self.tip();
        let tree = self.merged_tree(&base, head).expect("conflicted merge");
        let merged = self.git(&[
            "commit-tree",
            &tree,
            "-p",
            &base,
            "-p",
            head,
            "-m",
            &format!("Merge #{issue}"),
        ]);
        self.git(&["update-ref", "refs/heads/integration", &merged, &base]);
        self.pulls.insert(issue, Some(merged));
    }

    fn pr(&self, issue: u64) -> Option<Value> {
        let merged = self.pulls.get(&issue)?;
        let head = self.issue_tip(issue);
        let base = self.tip();
        let clean = merged.is_none() && self.merged_tree(&base, &head).is_some();
        Some(json!({
            "number":issue,"state":if merged.is_some(){"closed"}else{"open"},
            "merged":merged.is_some(),"merge_commit_sha":merged,"draft":false,
            "head":{"ref":format!("factory/issue-{issue}"),"sha":head,"repo":{"full_name":BRADOS}},
            "base":{"ref":INTEGRATION,"sha":base,"repo":{"full_name":BRADOS}},
            "mergeable":clean,"mergeable_state":if clean{"clean"}else{"dirty"}
        }))
    }

    fn files(&self, from: &str, to: &str) -> Vec<Value> {
        self.git(&[
            "diff",
            "--raw",
            "--no-abbrev",
            "--no-renames",
            from,
            to,
            "--",
        ])
        .lines()
        .map(|line| {
            let (meta, file) = line.split_once('\t').unwrap();
            let mut fields = meta.split_whitespace().rev();
            let status = match fields.next().unwrap() {
                "A" => "added",
                "M" => "modified",
                "D" => "removed",
                status => panic!("unexpected diff status {status}"),
            };
            json!({"filename":file,"status":status,"sha":fields.next().unwrap()})
        })
        .collect()
    }

    fn commit(&self, sha: &str) -> Value {
        let data = self.git(&["show", "-s", "--format=%H%n%T%n%P%n%B", sha]);
        let mut fields = data.splitn(4, '\n');
        let id = fields.next().unwrap();
        let tree = fields.next().unwrap();
        let parents: Vec<_> = fields
            .next()
            .unwrap()
            .split_whitespace()
            .map(|sha| json!({"sha":sha}))
            .collect();
        json!({"sha":id,"tree":{"sha":tree},"parents":parents,"message":fields.next().unwrap()})
    }

    pub(super) fn fetch(&self, path: &str) -> Option<Value> {
        if let Some(mut response) = github::fixture_protection(path) {
            if path.ends_with("/integration/protection") {
                response["required_status_checks"]["strict"] = json!(false);
            }
            return Some(response);
        }
        let path = path.strip_prefix(&format!("repos/{BRADOS}/"))?;
        if let Some(branch) = path
            .strip_prefix("git/ref/heads/")
            .or_else(|| path.strip_prefix("git/matching-refs/heads/"))
        {
            let prefix = format!("refs/heads/{branch}");
            let exact = path.starts_with("git/ref/");
            let refs = self.git(&[
                "for-each-ref",
                "--format=%(refname) %(objectname)",
                "refs/heads",
            ]);
            let mut rows = refs.lines().filter_map(|line| {
                let (name, sha) = line.split_once(' ')?;
                (if exact {
                    name == prefix
                } else {
                    name.starts_with(&prefix)
                })
                .then(|| json!({"ref":name,"object":{"type":"commit","sha":sha}}))
            });
            return if exact {
                rows.next()
            } else {
                Some(Value::Array(rows.collect()))
            };
        }
        if let Some(issue) = path.strip_prefix("pulls/") {
            return self.pr(issue.parse().ok()?);
        }
        if let Some(query) = path.strip_prefix("pulls?state=all&head=carterbs%3Afactory%2Fissue-") {
            let id = query.strip_suffix("&per_page=2")?.parse().ok()?;
            return Some(Value::Array(self.pr(id).into_iter().collect()));
        }
        if let Some(sha) = path.strip_prefix("git/commits/") {
            return Some(self.commit(sha));
        }
        if let Some(query) = path.strip_prefix("commits/") {
            if let Some(sha) = query.strip_suffix("?per_page=100") {
                let commit = self.commit(sha);
                let files = self.files(commit["parents"][0]["sha"].as_str()?, sha);
                return Some(json!({"sha":sha,"commit":commit,"files":files}));
            }
            let head = query.strip_suffix("/check-runs?filter=latest&per_page=100")?;
            let runs=CHECKS.map(|name|json!({
                "name":name,"app":{"id":15368},"head_sha":head,"status":"completed",
                "conclusion":if name==CHECKS[0] && self.failed.contains(head) {"failure"}else{"success"}
            }));
            return Some(json!({"total_count":runs.len(),"check_runs":runs}));
        }
        if let Some(query) = path.strip_prefix("compare/") {
            let (from, to) = query.split_once("...")?;
            let root = self.git(&["merge-base", from, to]);
            let status = if from == to {
                "identical"
            } else if from == root {
                "ahead"
            } else if to == root {
                "behind"
            } else {
                "diverged"
            };
            return Some(
                json!({"status":status,"merge_base_commit":{"sha":root},"files":self.files(&root,to)}),
            );
        }
        panic!("unexpected GitHub read: {path}");
    }
}
