use super::*;
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::Read,
    path::Path,
    process::Command as Git,
    time::{Duration, Instant},
};

const TARGET: &str = "git@github.com:carterbs/brad-os.git";
struct Host<'a, F> {
    target: &'a str,
    exe: &'a Path,
    fetch: F,
    dir: &'a Path,
    checks: &'a BTreeSet<String>,
    paths: BTreeSet<String>,
    bundle: &'a Path,
}
impl<F: Fn(&str, Instant) -> Option<serde_json::Value>> Remote for Host<'_, F> {
    fn observe(&self, r: &Request) -> Result<(String, String), String> {
        let deadline = Instant::now() + Duration::from_secs(45);
        github::reconciliation_refs(r, self.checks, |path| (self.fetch)(path, deadline))
            .ok_or("unverified protection, PR or refs".into())
    }
    fn publish(&mut self, r: &Request) -> Result<(), String> {
        push(self.dir, r, self.target, self.exe)
    }
    fn verify(&self, r: &Request) -> Result<(), String> {
        prepare(
            self.dir,
            r,
            &self.bundle.canonicalize().map_err(|e| e.to_string())?,
            &self.paths,
        )
    }
}
fn git(dir: &Path) -> Git {
    let mut g = Git::new("git");
    for (name, _) in std::env::vars_os() {
        if name.to_string_lossy().starts_with("GIT_") {
            g.env_remove(name);
        }
    }
    g.current_dir(dir)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_NO_REPLACE_OBJECTS", "1");
    g
}
fn run(g: &mut Git) -> Result<String, String> {
    let out = g.output().map_err(|e| e.to_string())?;
    require(
        out.status.success(),
        "git verification or publication failed; inspect before retry",
    )?;
    String::from_utf8(out.stdout).map_err(|_| "non UTF-8 Git data".into())
}
pub(super) fn prepare(
    dir: &Path,
    r: &Request,
    bundle: &Path,
    paths: &BTreeSet<String>,
) -> Result<(), String> {
    run(git(dir).args(["init", "--bare", "--template="]))?;
    run(git(dir).args(["bundle", "unbundle"]).arg(bundle))?;
    run(git(dir).args(["fsck", "--strict", "--no-reflogs", &r.candidate]))?;
    let meta = run(git(dir).args(["show", "-s", "--format=%H %T %P", &r.candidate]))?;
    let from = if let Some(a) = &r.recheck {
        require(
            meta.trim() == format!("{} {} {} {}", r.candidate, r.tree, a.published, r.base),
            "wrong recovery parents or tree",
        )?;
        let prior = run(git(dir).args(["show", "-s", "--format=%P", &a.published]))?;
        require(prior.trim() == r.head, "unexpected published parent")?;
        run(git(dir).args(["fsck", "--strict", "--no-reflogs", &a.retained]))?;
        let parent = run(git(dir).args(["rev-parse", &format!("{}^", a.retained)]))?;
        let parent = parent.trim();
        let retained = run(git(dir).args(["show", "-s", "--format=%T %P", &a.retained]))?;
        require(
            retained.trim() == format!("{} {}", a.retained_tree, parent),
            "wrong retained tree or ancestry",
        )?;
        for (from, to) in [(r.head.as_str(), parent), (parent, r.base.as_str())] {
            run(git(dir).args(["merge-base", "--is-ancestor", from, to]))?;
        }
        for (from, to) in [(r.head.as_str(), &a.published), (parent, &a.retained)] {
            check_paths(dir, from, to, paths)?;
            let merged = run(git(dir).args(["merge-tree", "--write-tree", &r.base, to]))?;
            require(
                merged.trim() == r.tree,
                "retained and published changes do not match",
            )?;
        }
        &r.base
    } else if let Some(a) = &r.adoption {
        require(
            meta.trim() == format!("{} {} {}", r.candidate, r.tree, r.head),
            "not the assigned single-parent commit",
        )?;
        run(git(dir).args(["merge-base", "--is-ancestor", &r.head, &r.base]))?;
        let tested = run(git(dir).args(["merge-tree", "--write-tree", &r.base, &r.candidate]))?;
        require(
            tested.trim() == a.tested_tree
                && tested.trim()
                    != run(git(dir).args(["rev-parse", &format!("{}^{{tree}}", r.base)]))?.trim(),
            "wrong or empty tested merge",
        )?;
        &r.head
    } else {
        require(
            meta.trim()
                == format!(
                    "{} {} {} {}",
                    r.candidate,
                    r.tree,
                    r.publication_parent(),
                    r.base
                ),
            "wrong tree or parent order",
        )?;
        let merge_base = run(git(dir).args(["merge-base", r.publication_parent(), &r.base]))?;
        require(
            merge_base.trim() != r.publication_parent() && merge_base.trim() != r.base,
            "histories already ordered",
        )?;
        &r.base
    };
    if let Some(a) = &r.resolution {
        check_resolution(dir, r, a, paths)?;
    }
    check_paths(dir, from, &r.candidate, paths)
}

// Reconstruct Git's conflicted result in a bare repository. Checking both
// comparisons also catches reverting an unapproved file to its base value.
fn check_resolution(
    dir: &Path,
    r: &Request,
    a: &Proposal,
    paths: &BTreeSet<String>,
) -> Result<(), String> {
    let output = git(dir)
        .args([
            "merge-tree",
            "--write-tree",
            "--name-only",
            "--no-messages",
            "-z",
            &a.target.tip,
            &r.base,
        ])
        .output()
        .map_err(|e| e.to_string())?;
    let raw = std::str::from_utf8(&output.stdout).map_err(|_| "non-UTF8 conflict")?;
    let (tree, names) = raw.split_once('\0').ok_or("missing Git result")?;
    require(
        output.status.code() == Some(1)
            && valid_hex(tree, 40)
            && names.ends_with('\0')
            && !names.is_empty()
            && names.split_terminator('\0').all(|name| {
                !name.is_empty() && paths.iter().any(|path| Path::new(name).starts_with(path))
            }),
        "expected in-scope conflicts",
    )?;
    check_paths(dir, tree, &r.candidate, paths)?;
    let modes = run(git(dir).args(["diff", "--raw", "--no-renames", "-z", &r.base, &r.candidate]))?;
    for row in modes.split_terminator('\0').step_by(2) {
        let mut parts = row.split_whitespace();
        require(
            matches!(parts.next(), Some(":100644" | ":000000" | ":100755"))
                && matches!(parts.next(), Some("100644" | "000000" | "100755")),
            "unsafe object mode",
        )?;
    }
    Ok(())
}

fn check_paths(dir: &Path, from: &str, to: &str, paths: &BTreeSet<String>) -> Result<(), String> {
    let diff = run(git(dir).args(["diff", "--no-renames", "--name-only", "-z", from, to]))?;
    require(
        !diff.is_empty()
            && diff
                .split_terminator('\0')
                .all(|f| paths.iter().any(|p| Path::new(f).starts_with(p))),
        "outside agreed code paths",
    )
}

// Normal push uses the advertised old OID in receive-pack's atomic update.
// Require that exact advertisement before allowing any command onto the wire.
fn push(dir: &Path, r: &Request, target: &str, exe: &Path) -> Result<(), String> {
    let hooks = tempfile::tempdir().map_err(|e| e.to_string())?;
    std::os::unix::fs::symlink(exe, hooks.path().join("pre-push")).map_err(|e| e.to_string())?;
    let branch = format!("refs/heads/factory/issue-{}", r.issue);
    run(git(dir)
        .env(
            "BRAD_EXPECT",
            format!(
                "{} {} {branch} {}\n",
                r.candidate,
                r.candidate,
                r.publication_parent()
            ),
        )
        .args([
            "-c",
            &format!("core.hooksPath={}", hooks.path().display()),
            "push",
            "--no-follow-tags",
            "--",
            target,
            &format!("{}:{branch}", r.candidate),
        ]))?;
    Ok(())
}
pub fn pre_push() -> Result<(), String> {
    let mut line = String::new();
    std::io::stdin()
        .take(1024)
        .read_to_string(&mut line)
        .map_err(|e| e.to_string())?;
    require(
        !line.is_empty() && line.len() < 1024 && std::env::var("BRAD_EXPECT").as_ref() == Ok(&line),
        "unexpected push advertisement",
    )
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Review {
    adoption: Option<Adoption>,
    recheck: Option<Recheck>,
    version: u64,
    reviewer: String,
    approved: bool,
    test_log: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Evidence {
    review: Option<Review>,
    delivery_ref: String,
    service_pin: String,
    issue: u64,
    intent: String,
    head: String,
    base: String,
    candidate: String,
    tree: String,
    passed: BTreeSet<String>,
    log_digest: String,
}

pub(super) fn verify_evidence(bytes: &[u8], r: &Request) -> Result<(), String> {
    require(
        format!("{:x}", Sha256::digest(bytes)) == r.evidence,
        "evidence digest mismatch",
    )?;
    let e: Evidence = serde_json::from_slice(bytes).map_err(|_| "invalid evidence")?;
    match (r.blocked_run(), &e.review) {
        (None, None) => (),
        (Some(_), Some(v)) => require(
            v.adoption == r.adoption
                && v.recheck == r.recheck
                && v.version == r.version
                && nonempty(&v.reviewer)
                && v.approved
                && nonempty(&v.test_log)
                && format!("{:x}", Sha256::digest(v.test_log.as_bytes())) == e.log_digest,
            "missing checked review or test log",
        )?,
        _ => return Err("wrong evidence type".into()),
    }
    require(
        e.delivery_ref == DELIVERY_REF
            && e.service_pin == r.service_pin
            && e.issue == r.issue
            && e.intent == r.intent
            && e.head == r.head
            && e.base == r.base
            && e.candidate == r.candidate
            && e.tree == r.tree
            && r.resolution.as_ref().is_none_or(|a| a.log == e.log_digest)
            && e.passed.contains("npm run validate")
            && valid_hex(&e.log_digest, 64),
        "wrong test subject",
    )
}

pub fn host(
    deployment: &store::cutover::Cutover<'_>,
    db: &mut Store,
    policy: &Policy,
    r: &Request,
    bundle: &Path,
    evidence: &Path,
) -> Result<Claim, String> {
    let expected = deployment.integration_pin()?;
    require(
        r.delivery_ref == DELIVERY_REF && r.service_pin == expected,
        "wrong integration service pin or ref",
    )?;
    db.require_pin(&expected)?;
    let temp = tempfile::tempdir().map_err(|e| e.to_string())?;
    let s = db.snapshot()?;
    let i = s.issues.get(&r.issue).ok_or("unknown issue")?;
    require(hash(policy) == i.policy_digest, "wrong policy")?;
    if let Some(c) = s.reconciliations.get(&r.id) {
        require(c.request == *r, "conflicting request")?;
        if c.observed_base.is_some() {
            return Ok(c.clone());
        }
    } else {
        verify_evidence(&fs::read(evidence).map_err(|e| e.to_string())?, r)?;
        if s.project == "brados-live" && r.adoption.is_none() && r.recheck.is_none() {
            github::verified::reviewed(i, r.issue, &r.head, &r.tree, github::verified::path)?;
        }
    }
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let task = r
        .adoption
        .as_ref()
        .map(|a| &a.task)
        .or_else(|| r.recheck.as_ref().map(|a| &a.task));
    let paths = if let Some(a) = &r.resolution {
        db.verify_replay()?;
        let worker = s.runs.get(&a.run).ok_or("unknown proposal")?;
        require(
            db.question(a.run)?
                == Some(format!(
                    "RESOLUTION {} {} {} {}",
                    r.base, r.tree, a.log, r.candidate
                )),
            "wrong worker evidence",
        )?;
        i.tasks
            .get(&worker.key)
            .ok_or("unknown task")?
            .spec
            .paths
            .clone()
    } else if let Some(key) = task {
        db.verify_replay()?;
        i.tasks.get(key).ok_or("unknown task")?.spec.paths.clone()
    } else {
        i.tasks
            .values()
            .filter(|t| t.spec.kind == Kind::Code)
            .flat_map(|t| t.spec.paths.iter().cloned())
            .chain(s.repair_paths(r.issue, None))
            .collect()
    };
    execute(
        db,
        r,
        &mut Host {
            target: TARGET,
            exe: &exe,
            fetch: github::get,
            dir: temp.path(),
            paths,
            checks: &policy.checks,
            bundle,
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    #[test]
    fn synthetic() {
        let tmp = tempfile::tempdir().unwrap();
        let repo = tmp.path();
        let g = |args: &[&str]| {
            run(git(repo)
                .args([
                    "-c",
                    "user.name=Test",
                    "-c",
                    "user.email=test@example.invalid",
                ])
                .args(args))
            .unwrap()
            .trim()
            .to_string()
        };
        g(&["init", "-b", "main", "--template="]);
        fs::create_dir(repo.join("src")).unwrap();
        let commit = |content: &str| {
            fs::write(repo.join("src/file"), content).unwrap();
            g(&["add", "src"]);
            g(&["commit", "-m", content]);
            g(&["rev-parse", "HEAD"])
        };
        let old = commit("old");
        g(&["switch", "-c", "issue"]);
        let head = commit("head");
        g(&["switch", "main"]);
        let main = commit("main-only");
        g(&["switch", "-c", "integration", &old]);
        let base = commit("base");
        g(&["switch", "issue"]);
        assert!(run(git(repo).args([
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "merge",
            "--no-commit",
            "integration"
        ]))
        .is_err());
        let candidate = commit("resolved");
        let tree = g(&["rev-parse", "HEAD^{tree}"]);
        let r = Request {
            resolution: None,
            recheck: None,
            adoption: None,
            delivery_ref: DELIVERY_REF.into(),
            service_pin: "a".repeat(64),
            head,
            base,
            tree,
            candidate,
            issue: 1,
            id: "x".into(),
            project: "demo".into(),
            version: 1,
            pr: None,
            intent: String::new(),
            evidence: String::new(),
        };
        let bundle = repo.join("full.bundle");
        g(&["bundle", "create", "full.bundle", "issue"]);
        let paths = BTreeSet::from(["src".into()]);
        let mut resolved = r.clone();
        resolved.resolution = Some(Proposal {
            run: 2,
            log: "f".repeat(64),
            target: Resolution {
                verification_method: None,
                tip: r.head.clone(),
                base: r.base.clone(),
                prior: None,
            },
        });
        let private = tempfile::tempdir().unwrap();
        prepare(private.path(), &resolved, &bundle, &paths).unwrap();
        assert!(check_resolution(
            private.path(),
            &resolved,
            resolved.resolution.as_ref().unwrap(),
            &BTreeSet::from(["other".into()])
        )
        .is_err());
        let work = tempfile::tempdir().unwrap();
        let dir = work.path();
        assert!(prepare(
            dir,
            &Request {
                base: r.head.clone(),
                head: r.base.clone(),
                ..r.clone()
            },
            &bundle,
            &paths
        )
        .is_err());
        assert!(prepare(dir, &r, &bundle, &BTreeSet::new()).is_err());
        prepare(dir, &r, &bundle, &paths).unwrap();
        let target = repo.to_str().unwrap();
        let branch = "refs/heads/factory/issue-1";
        let fixture = repo.join("hook");
        fs::write(&fixture,"#!/bin/sh\nread -r a b c d && test \"$a $b $c $d\" = \"$(printf %s \"$BRAD_EXPECT\")\"\n").unwrap();
        fs::set_permissions(&fixture, fs::Permissions::from_mode(0o700)).unwrap();
        let exe = std::env::var_os("BRAD_TEST_RECONCILER")
            .map(std::path::PathBuf::from)
            .unwrap_or(fixture);
        assert!(push(dir, &r, target, &exe).is_err());
        g(&["update-ref", branch, &old]);
        assert!(push(dir, &r, target, &exe).is_err());
        assert_eq!(g(&["rev-parse", branch]), old);
        g(&["update-ref", branch, &r.head]);
        let checks = BTreeSet::from(["ci".into()]);
        let mut host = Host {
            dir,
            paths,
            bundle: &bundle,
            target,
            exe: &exe,
            checks: &checks,
            fetch: |_: &str, _: Instant| None,
        };
        assert!(host.observe(&r).is_err());
        host.verify(&r).unwrap();
        host.publish(&r).unwrap();
        assert_eq!(g(&["rev-parse", branch]), r.candidate);
        assert_eq!(g(&["rev-parse", "main"]), main);
        assert_eq!(g(&["rev-parse", "integration"]), r.base);
    }
}
