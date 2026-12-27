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
    projection: Option<ProjectConflict>,
    carried: Option<(&'a Request, u64)>,
}
impl<F: Fn(&str, Instant) -> Option<serde_json::Value>> Remote for Host<'_, F> {
    fn observe(&self, r: &Request) -> Result<(String, String), String> {
        let deadline = Instant::now() + Duration::from_secs(45);
        if let Some((original, stopped)) = self.carried {
            let x = &r.resolution.as_ref().ok_or("missing conflict target")?.target;
            github::carry_refs(original, x, stopped, false, |path| (self.fetch)(path, deadline))
                .ok_or("changed carried QA refs")?;
        }
        github::reconciliation_refs(r, self.checks, |path| (self.fetch)(path, deadline))
            .ok_or("unverified protection, PR or refs".into())
    }
    fn publish(&mut self, r: &Request) -> Result<(), String> {
        push(self.dir, r, self.target, self.exe)
    }
    fn verify(&self, r: &Request) -> Result<(), String> {
        prepare_with(
            self.projection.as_ref(), self.carried.map(|(original,_)|original),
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
#[cfg(test)]
pub(super) fn prepare(dir:&Path,r:&Request,bundle:&Path,paths:&BTreeSet<String>)->Result<(),String>{
    prepare_with(None,None,dir,r,bundle,paths)
}
fn prepare_with(
    projection: Option<&ProjectConflict>,
    carried: Option<&Request>,
    dir: &Path,
    r: &Request,
    bundle: &Path,
    paths: &BTreeSet<String>,
) -> Result<(), String> {
    run(git(dir).args(["init", "--bare", "--template="]))?;
    run(git(dir).args(["bundle", "unbundle"]).arg(bundle))?;
    run(git(dir).args(["fsck", "--strict", "--no-reflogs", &r.candidate]))?;
    let meta = run(git(dir).args(["show", "-s", "--format=%H %T %P", &r.candidate]))?;
    let from = if let Some(a) = &r.revision_carry {
        revision_carry_tree(dir, r, a, paths, &meta)?;
        // This mode already verifies whole candidate scope and the exact
        // conflict-only delta separately; do not use generic path widening.
        return Ok(());
    } else if let Some(a) = &r.recheck {
        require(
            meta.trim() == format!("{} {} {} {}", r.candidate, r.tree, a.published, r.base),
            "wrong recovery parents or tree",
        )?;
        let prior = run(git(dir).args(["show", "-s", "--format=%P", &a.published]))?;
        require(prior.trim() == a.parent(r), "unexpected published parent")?;
        run(git(dir).args(["fsck", "--strict", "--no-reflogs", &a.retained]))?;
        let parent = run(git(dir).args(["rev-parse", &format!("{}^", a.retained)]))?;
        let parent = parent.trim();
        let retained = run(git(dir).args(["show", "-s", "--format=%T %P", &a.retained]))?;
        require(
            retained.trim() == format!("{} {}", a.retained_tree, parent),
            "wrong retained tree or ancestry",
        )?;
        if let Some(review) = &a.published_conflict {
            return check_published_conflict(dir, r, a, review, parent, paths);
        }
        for (from, to) in [(r.head.as_str(), parent), (parent, r.base.as_str())] {
            run(git(dir).args(["merge-base", "--is-ancestor", from, to]))?;
        }
        if let Some(c) = &a.correction {
            require(
                parent == r.head
                    && run(git(dir).args(["show", "-s", "--format=%T", &a.published]))?.trim()
                        == c.published_tree,
                "wrong submitted or retained subject",
            )?;
            for (from, to) in [
                (&r.head, &c.published_parent),
                (&c.published_parent, &r.base),
            ] {
                run(git(dir).args(["merge-base", "--is-ancestor", from, to]))?;
            }
        }
        for (from, to) in [(a.parent(r), &a.published), (parent, &a.retained)] {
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
            meta.trim() == format!("{} {} {}", r.candidate, r.tree, a.parent(r)),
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
        a.parent(r)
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
        if let Some(x) = projection {
            require(x.issue == r.issue && x.head == r.head && x.head == a.target.tip
                && x.base == r.base && r.pr.as_ref() == Some(&x.pr)
                && a.target.prior.is_none() && a.target.intermediate.is_none(),
                "changed historical conflict target")?;
            let tree = projected_tree(dir, x, paths)?;
            check_paths(dir, &tree, &r.candidate, paths)?;
            safe_modes(dir,r)?;
        } else {
            check_resolution(dir, r, a, paths)?;
            if let Some(original) = carried {
                return carried_tree(dir, original, r, &a.target);
            }
        }
    }
    check_paths(dir, from, &r.candidate, paths)
}

fn check_published_conflict(
    dir: &Path,
    r: &Request,
    a: &Recheck,
    review: &PublishedConflict,
    retained_parent: &str,
    paths: &BTreeSet<String>,
) -> Result<(), String> {
    let published_tree = run(git(dir).args(["show", "-s", "--format=%T", &a.published]))?;
    require(
        retained_parent == r.base
            && a.retained_tree == r.tree
            && published_tree.trim() == review.published_tree,
        "wrong published or reviewed current-base tree",
    )?;
    check_paths(dir, &r.head, &a.published, paths)?;
    let merge_base = exact_merge_base(dir, &a.published, &r.base)?;
    let (raw, conflicts) = conflict_tree(dir, &a.published, &r.base, Some(&merge_base), paths)?;
    require(
        conflicts == review.conflicts && changed(dir, &raw, &r.candidate)? == conflicts,
        "resolution differs outside the reviewed conflicting paths",
    )?;
    check_paths(dir, &r.base, &r.candidate, paths)?;
    safe_modes(dir, r)
}

fn exact_merge_base(dir:&Path,head:&str,base:&str)->Result<String,String> {
    let result=run(git(dir).args(["merge-base","--all",head,base]))?;
    require(result.lines().count()==1 && valid_hex(result.trim(),40),"ambiguous retained history merge base")?;
    Ok(result.trim().to_owned())
}

mod inherited;
use inherited::{carried_tree,changed,literal_only};

fn revision_carry_tree(
    dir: &Path,
    r: &Request,
    a: &RevisionCarry,
    paths: &BTreeSet<String>,
    meta: &str,
) -> Result<(), String> {
    require(
        meta.trim() == format!("{} {} {} {}", r.candidate, r.tree, a.published, r.base),
        "wrong revision carry parents or tree",
    )?;
    require(run(git(dir).args(["rev-parse",&format!("{}:{CARRY_PROJECT}",r.candidate)]))?.trim()==a.project_blob,
        "candidate generated project differs from independently approved blob")?;
    require(
        run(git(dir).args(["show", "-s", "--format=%P", &a.published]))?.trim() == r.head,
        "retained published commit has wrong parent",
    )?;
    // Both special files are tracked non-executable regular files at every
    // relevant frozen parent and candidate. No chmod, symlink or type change.
    let regular_modes = |revision:&str| -> Result<(),String> {
        for path in [CARRY_CONTRACT,CARRY_PROJECT] {
            let mode=run(git(dir).args(["ls-tree",revision,"--",path]))?;
            require(mode.split_whitespace().next()==Some("100644"),"carry special file mode changed")?;
        }
        Ok(())
    };
    for revision in [&r.head,&a.published,&r.base,&r.candidate] {regular_modes(revision)?;}
    for proof in a.verified.values() {
        regular_modes(&proof.head)?;
        let mut parent=&proof.head;
        for (head,base) in &proof.lineage {
            regular_modes(head)?;
            if let Some(base)=base {regular_modes(base)?;}
            let parents=run(git(dir).args(["show","-s","--format=%P",head]))?;
            let expected=base.as_ref().map_or_else(||parent.clone(),|b|format!("{parent} {b}"));
            require(parents.trim()==expected,"verified publication lineage changed")?;
            parent=head;
        }
        require(parent==&r.head,"verified publication not carried to retained head")?;
        require(run(git(dir).args(["merge-base","--is-ancestor",&proof.head,&a.published])).is_ok(),
            "verified publication is not an ancestor of carried tip")?;
    }

    require(
        changed(dir, &r.head, &a.published)? == BTreeSet::from([CARRY_CONTRACT.into()]),
        "published revision modified more than the contract",
    )?;
    literal_only(dir, &r.head, &a.published)?;
    literal_only(dir, &r.base, &r.candidate)?;
    let merge_base=exact_merge_base(dir,&r.head,&r.base)?;
    regular_modes(merge_base.trim())?;
    let retained = changed(dir, merge_base.trim(), &r.head)?;
    require(
        !retained.is_empty()
            && retained
                .iter()
                .all(|p| paths.iter().any(|x| Path::new(p).starts_with(x))),
        "retained implementation outside its verified plan",
    )?;
    let mut expected = retained.clone();
    expected.insert(CARRY_CONTRACT.into());
    require(
        changed(dir, &r.base, &r.candidate)? == expected,
        "retained paths changed",
    )?;
    let output = git(dir)
        .args([
            "merge-tree",
            "--write-tree",
            "--name-only",
            "--no-messages",
            "-z",
            &a.published,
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
            && names
                .split_terminator('\0')
                .map(str::to_owned)
                .collect::<BTreeSet<_>>()
                == a.conflicts
            && changed(dir, tree, &r.candidate)? == a.conflicts,
        "resolution changed anything outside exact approved conflicts",
    )?;
    let modes = run(git(dir).args(["diff", "--raw", "--no-renames", "-z", &r.base, &r.candidate]))?;
    for row in modes.split_terminator('\0').step_by(2) {
        let mut p = row.split_whitespace();
        require(
            matches!(p.next(), Some(":100644" | ":000000" | ":100755"))
                && matches!(p.next(), Some("100644" | "000000" | "100755")),
            "unsafe object mode",
        )?;
    }
    Ok(())
}

// Reconstruct Git's conflicted result in a bare repository. Checking both
// comparisons also catches reverting an unapproved file to its base value.
fn check_resolution(
    dir: &Path,
    r: &Request,
    a: &Proposal,
    paths: &BTreeSet<String>,
) -> Result<(), String> {
    let tree = conflicts(dir,&a.target.tip,&r.base,None,paths)?;
    check_paths(dir,&tree,&r.candidate,paths)?;
    safe_modes(dir,r)
}

fn safe_modes(dir:&Path,r:&Request)->Result<(),String>{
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

mod projection;
use projection::{conflict_tree, conflicts, projected_tree};
pub(in crate::factory) use projection::{projection_preflight, published_preflight};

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
    revision_carry: Option<RevisionCarry>,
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
                && v.revision_carry == r.revision_carry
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
            && (r.revision_carry.is_none() || ["cargo test --locked -p dev-cli --test factory_contract",
                "XcodeGen exact generated project", "factory models and mutation checks"]
                .iter().all(|check| e.passed.contains(*check)))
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
        if let Some(proposal) = &r.resolution {
            require(
                crate::factory::vm::proof::verified(&s, proposal.run, &r.candidate)?,
                "missing VM evidence for conflict proposal",
            )?;
        }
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
    let paths = if let Some(a) = &r.revision_carry {
        let (previous, verified) = db.retained_revision(r.issue, a.previous_revision)?;
        require(
            previous.digest == r.intent
                && previous.head == r.head
                && previous.graph.as_ref() == Some(&a.previous_graph)
                && verified == a.verified,
            "prior reviewed revision does not bind retained head and intent",
        )?;
        let paths: BTreeSet<_> = previous
            .tasks
            .iter()
            .filter(|(k, t)| t.spec.kind == Kind::Code && verified.contains_key(*k))
            .flat_map(|(_, t)| t.spec.paths.iter().cloned())
            .collect();
        require(
            paths.contains(CARRY_PROJECT),
            "generated project not in previous verified plan",
        )?;
        paths
    } else if let Some(a) = &r.resolution {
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
    } else if let Some(a) = r.recheck.as_ref().filter(|a| a.correction.is_some()) {
        db.verify_replay()?;
        a.correction
            .as_ref()
            .unwrap()
            .plan(r, a, i, policy)?
            .tasks
            .into_iter()
            .find(|t| t.key == a.task)
            .ok_or("missing task")?
            .paths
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
            carried: r.resolution.as_ref().and_then(|a| {
                let worker=s.runs.get(&a.run)?;
                Some((carried::receipt(&s,worker,&a.target)?,worker.parent?))
            }),
            projection: r.resolution.as_ref().filter(|a|s.runs[&a.run].deps.is_empty())
                .map(|a| db.projection(a.run, &s.runs[&a.run])).transpose()?.flatten(),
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
    fn carry_rejects_crisscross_history() {
        let tmp=tempfile::tempdir().unwrap();
        let g=|args:&[&str]|run(git(tmp.path()).args(["-c","user.name=Fixture","-c","user.email=fixture@example.invalid"]).args(args)).unwrap().trim().to_owned();
        g(&["init","-b","main","--template="]);
        g(&["commit","--allow-empty","-m","root"]);
        let root=g(&["rev-parse","HEAD"]);let tree=g(&["rev-parse","HEAD^{tree}"]);
        let a=g(&["commit-tree",&tree,"-p",&root,"-m","a"]);
        let b=g(&["commit-tree",&tree,"-p",&root,"-m","b"]);
        let x=g(&["commit-tree",&tree,"-p",&a,"-p",&b,"-m","left"]);
        let y=g(&["commit-tree",&tree,"-p",&b,"-p",&a,"-m","right"]);
        assert_eq!(exact_merge_base(tmp.path(),&a,&b).unwrap(),root);
        assert!(exact_merge_base(tmp.path(),&x,&y).is_err());
    }
    #[test]
    fn exact_revision_carry_rejects_unrelated_old_path_modification() {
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
        let put = |path: &str, value: &str| {
            let p = repo.join(path);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(p, value).unwrap();
        };
        let lit = |c: char| {
            format!(
                "Revision == \"{}\"\nOther invariant\n",
                c.to_string().repeat(64)
            )
        };
        let app = "ios/BradOS/BradOS/App/Foo.swift";
        g(&["init", "-b", "main", "--template="]);
        put(CARRY_CONTRACT, &lit('a'));
        put(CARRY_PROJECT, "old project");
        put(app, "old app");
        g(&["add", "."]);
        g(&["commit", "-m", "root"]);
        g(&["switch", "-c", "issue"]);
        put(CARRY_PROJECT, "prior project");
        put(app, "prior implementation");
        g(&["add", "."]);
        g(&["commit", "-m", "retained"]);
        let head = g(&["rev-parse", "HEAD"]);
        put(CARRY_CONTRACT, &lit('b'));
        g(&["add", "."]);
        g(&["commit", "-m", "literal only"]);
        let published = g(&["rev-parse", "HEAD"]);
        g(&["switch", "main"]);
        put(CARRY_PROJECT, "integration project");
        put(CARRY_CONTRACT, &lit('c'));
        g(&["add", "."]);
        g(&["commit", "-m", "base"]);
        let base = g(&["rev-parse", "HEAD"]);
        g(&["switch", "issue"]);
        assert!(
            git(repo)
                .args(["-c","user.name=Test","-c","user.email=test@example.invalid","merge", "--no-commit", "main"])
                .output()
                .unwrap()
                .status
                .code()
                == Some(1)
        );
        put(CARRY_PROJECT, "generated both");
        put(CARRY_CONTRACT, &lit('d'));
        g(&["add", "."]);
        g(&["commit", "-m", "resolve"]);
        let candidate = g(&["rev-parse", "HEAD"]);
        let tree = g(&["rev-parse", "HEAD^{tree}"]);
        let mut r = Request {
            revision_carry: Some(RevisionCarry {
                task: "contract-revision".into(),
                run: 3,
                published_run: 2,
                published: published.clone(),
                previous_revision: 1,
                previous_graph: "a".repeat(64),
                verified:BTreeMap::from([("prior".into(),VerifiedRevisionProof{run:1,head:head.clone(),lineage:vec![]})]),
                project_blob: g(&["rev-parse", &format!("HEAD:{CARRY_PROJECT}")]),
                owner_decision: "fixture-approved".into(),
                conflicts: BTreeSet::from([CARRY_CONTRACT.into(), CARRY_PROJECT.into()]),
            }),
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
            id: "carry".into(),
            project: "demo".into(),
            version: 1,
            pr: Some("7".into()),
            intent: "b".repeat(64),
            evidence: "c".repeat(64),
        };
        let paths = BTreeSet::from([CARRY_PROJECT.into(), "ios/BradOS/BradOS/App".into()]);
        let check = |r: &Request, paths: &BTreeSet<String>| {
            let meta = g(&["show", "-s", "--format=%H %T %P", &r.candidate]);
            revision_carry_tree(repo, r, r.revision_carry.as_ref().unwrap(), paths, &meta)
        };
        assert!(check(&r, &paths).is_ok());
        let proof=r.revision_carry.as_mut().unwrap().verified.get_mut("prior").unwrap();
        let saved=proof.head.clone();
        proof.head=r.base.clone();
        assert!(check(&r,&paths).is_err());
        r.revision_carry.as_mut().unwrap().verified.get_mut("prior").unwrap().head=saved;
        // Same contents, different mode is not the approved mechanical repair.
        for path in [CARRY_CONTRACT,CARRY_PROJECT] {
            g(&["update-index","--chmod=+x",path]);
            g(&["commit","--amend","--no-edit"]);
            let old_candidate=r.candidate.clone();let old_tree=r.tree.clone();
            r.candidate=g(&["rev-parse","HEAD"]);r.tree=g(&["rev-parse","HEAD^{tree}"]);
            assert!(check(&r,&paths).is_err());
            g(&["reset","--hard",&old_candidate]);
            r.candidate=old_candidate;r.tree=old_tree;
        }
        assert!(check(&r, &BTreeSet::from(["ios/BradOS/BradOS/App".into()])).is_err());
        r.revision_carry
            .as_mut()
            .unwrap()
            .conflicts
            .insert(app.into());
        assert!(check(&r, &paths).is_err());
        r.revision_carry.as_mut().unwrap().conflicts.remove(app);
        // A rejected QA-only submission can be the parent of a real
        // current-base proposal, but inherited files are never editable.
        g(&["switch","-c","verified"]);
        g(&["commit","--allow-empty","-m","rechecked"]);
        let tip=g(&["rev-parse","HEAD"]);
        g(&["switch","main"]);
        put(CARRY_CONTRACT,&lit('e'));
        put("outside","protected");
        g(&["add","."]);
        g(&["commit","-m","advanced"]);
        let next=g(&["rev-parse","HEAD"]);
        g(&["switch","verified"]);
        assert_eq!(git(repo).args(["-c","user.name=Test","-c","user.email=test@example.invalid",
            "merge","--no-commit","main"]).output().unwrap().status.code(),Some(1));
        put(CARRY_CONTRACT,&lit('f'));
        g(&["add","."]);
        g(&["commit","-m","tested proposal"]);
        let mut proposed=Request{revision_carry:None,head:r.candidate.clone(),base:next.clone(),
            resolution:Some(Proposal{run:7,log:"a".repeat(64),target:Resolution{tip,base:next,prior:Some(5),
                verification_method:Some("verify".into()),intermediate:None}}),..r.clone()};
        let validate=|req:&mut Request,old:&Request| {
            req.candidate=g(&["rev-parse","HEAD"]);
            req.tree=g(&["rev-parse","HEAD^{tree}"]);
            let bundle=tmp.path().join("proposal.bundle");
            g(&["bundle","create",bundle.to_str().unwrap(),"verified"]);
            let dst=tempfile::tempdir().unwrap();
            prepare_with(None,Some(old),dst.path(),req,&bundle,&BTreeSet::from([CARRY_CONTRACT.into()]))
        };
        assert_eq!(validate(&mut proposed,&r),Ok(()));
        assert!(validate(&mut proposed,&Request{tree:"8".repeat(40),..r.clone()}).is_err());
        put(CARRY_CONTRACT,"unsafe change");
        g(&["commit","-am","unsafe","--amend"]);
        assert!(validate(&mut proposed,&r).is_err());
        put(CARRY_CONTRACT,&lit('f'));
        put(app,"tampered");
        g(&["commit","-am","outside","--amend"]);
        assert!(validate(&mut proposed,&r).is_err());
        g(&["switch","issue"]);
        put(app, "unrelated changed payload");
        g(&["add", "."]);
        g(&["commit", "--amend", "--no-edit"]);
        r.candidate = g(&["rev-parse", "HEAD"]);
        r.tree = g(&["rev-parse", "HEAD^{tree}"]);
        assert!(check(&r, &paths).is_err());
    }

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
            revision_carry: None,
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
                intermediate: None,
                verification_method: None,
                tip: r.head.clone(),
                base: r.base.clone(),
                prior: None,
            },
        });
        let private = tempfile::tempdir().unwrap();
        prepare(private.path(), &resolved, &bundle, &paths).unwrap();
        assert!(
            check_resolution(
                private.path(),
                &resolved,
                resolved.resolution.as_ref().unwrap(),
                &BTreeSet::from(["other".into()])
            )
            .is_err()
        );
        let work = tempfile::tempdir().unwrap();
        let dir = work.path();
        assert!(
            prepare(
                dir,
                &Request {
                    base: r.head.clone(),
                    head: r.base.clone(),
                    ..r.clone()
                },
                &bundle,
                &paths
            )
            .is_err()
        );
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
            projection: None,
            carried: None,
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
