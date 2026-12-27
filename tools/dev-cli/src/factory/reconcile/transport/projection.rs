use super::*;

// Run from the authenticated host's freshly fetched checkout. Reconstruct
// from the unbundled parents again at publication, independently of this repo.
pub(in crate::factory) fn projection_preflight(
    x: &ProjectConflict,
    paths: &BTreeSet<String>,
) -> Result<(), String> {
    preflight(Path::new("."), x, paths)
}

fn preflight(dir: &Path, x: &ProjectConflict, paths: &BTreeSet<String>) -> Result<(), String> {
    check_refs(dir,x)?;
    projected_tree(dir, x, paths).map(|_| ())
}

fn check_refs(dir: &Path,x: &ProjectConflict) -> Result<(),String> {
    for (name, sha) in [
        ("integration".to_string(), &x.base),
        (format!("factory/issue-{}", x.issue), &x.head),
        (format!("factory/task-{}-{}", x.issue, x.run), &x.head),
    ] {
        let reference = format!("refs/remotes/origin/{name}");
        require(
            run(git(dir).args(["rev-parse", "--verify", &reference]))?.trim() == sha,
            "refresh exact protected and candidate refs",
        )?;
    }
    Ok(())
}

pub(in crate::factory) fn published_preflight(
    dir: &Path, x: &ProjectConflict, paths: &BTreeSet<String>,
) -> Result<String, String> {
    check_refs(dir,x)?;
    require(exact_merge_base(dir,&x.head,&x.base)? == x.snapshot, "changed common ancestor")?;
    check_paths(dir,&x.snapshot,&x.head,paths)?;
    let tree = conflicts(dir,&x.head,&x.base,None,paths)?;
    check_paths(dir,&x.base,&tree,paths)?;
    let parent = run(git(dir).args(["show","-s","--format=%P",&x.head]))?;
    require(valid_hex(parent.trim(),40),"expected one published parent")?;
    Ok(parent.trim().to_owned())
}

pub(super) fn projected_tree(
    dir: &Path,
    x: &ProjectConflict,
    paths: &BTreeSet<String>,
) -> Result<String, String> {
    let common = exact_merge_base(dir, &x.head, &x.base)?;
    let history =
        run(git(dir).args(["rev-list", "--first-parent", &x.base, &format!("^{common}")]))?;
    require(
        x.snapshot != x.base && history.lines().any(|h| h == x.snapshot),
        "snapshot is not on protected first-parent history",
    )?;
    run(git(dir).args(["merge-base", "--is-ancestor", &common, &x.snapshot]))?;
    check_paths(dir, &x.snapshot, &x.head, paths)?;
    let tree = conflicts(dir, &x.head, &x.base, Some(&x.snapshot), paths)?;
    check_paths(dir, &x.base, &tree, paths)?;
    Ok(tree)
}

pub(super) fn conflicts(
    dir: &Path,
    head: &str,
    base: &str,
    snapshot: Option<&str>,
    paths: &BTreeSet<String>,
) -> Result<String, String> {
    conflict_tree(dir, head, base, snapshot, paths).map(|(tree, _)| tree)
}

pub(super) fn conflict_tree(
    dir: &Path,
    head: &str,
    base: &str,
    snapshot: Option<&str>,
    paths: &BTreeSet<String>,
) -> Result<(String, BTreeSet<String>), String> {
    let mut cmd = git(dir);
    cmd.args([
        "merge-tree",
        "--write-tree",
        "--name-only",
        "--no-messages",
        "-z",
    ]);
    if let Some(sha) = snapshot {
        cmd.arg(format!("--merge-base={sha}"));
    }
    let output = cmd.args([head, base]).output().map_err(|e| e.to_string())?;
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
    Ok((
        tree.into(),
        names.split_terminator('\0').map(str::to_owned).collect(),
    ))
}

#[test]
fn copied_base_requires_exact_refs_history_and_both_scope_checks() {
    if let Ok(raw) = std::env::var("BRAD_PROJECTION_FIXTURE") {
        return dispatch_fixture(serde_json::from_str(&raw).unwrap());
    }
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
    g(&["init", "--template=", "-b", "integration"]);
    let commit = |inside: &str, outside: &str| {
        fs::write(repo.join("src"), inside).unwrap();
        fs::write(repo.join("outside"), outside).unwrap();
        g(&["add", "src", "outside"]);
        g(&["commit", "-m", inside]);
        g(&["rev-parse", "HEAD"])
    };
    let common = commit("old", "old");
    let snapshot = commit("then", "protected");
    let base = commit("now", "updated");
    g(&["switch", "-c", "issue", &common]);
    let head = commit("feature", "protected");
    let paths = BTreeSet::from(["src".into()]);
    let x = ProjectConflict {
        issue: 1,
        key: "a".into(),
        pr: "3".into(),
        revision: 1,
        run: 2,
        base: base.clone(),
        head: head.clone(),
        snapshot,
    };
    assert!(preflight(repo, &x, &paths).is_err());
    for (name, oid) in [
        ("integration", &base),
        ("factory/issue-1", &head),
        ("factory/task-1-2", &head),
    ] {
        g(&["update-ref", &format!("refs/remotes/origin/{name}"), oid]);
    }
    assert!(conflicts(repo, &head, &base, None, &paths).is_err());
    preflight(repo, &x, &paths).unwrap();
    // Exercise the real Store entry point without changing other tests' cwd.
    let out = std::process::Command::new(std::env::current_exe().unwrap())
        .current_dir(repo)
        .env(
            "BRAD_PROJECTION_FIXTURE",
            serde_json::to_string(&x).unwrap(),
        )
        .arg("copied_base_requires_exact_refs_history_and_both_scope_checks")
        .output()
        .unwrap();
    assert!(
        out.status.success() && String::from_utf8_lossy(&out.stdout).contains("1 passed"),
        "{}",
        String::from_utf8_lossy(&out.stdout)
    );
    for wrong in [common, head.clone(), base.clone()] {
        assert!(projected_tree(
            repo,
            &ProjectConflict {
                snapshot: wrong,
                ..x.clone()
            },
            &paths
        )
        .is_err());
    }
    let changed = commit("feature", "unapproved");
    assert!(projected_tree(
        repo,
        &ProjectConflict {
            head: changed,
            ..x.clone()
        },
        &paths
    )
    .is_err());
    g(&["switch", "-c", "proposal", &head]);
    let merge = git(repo)
        .args([
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "merge",
            "--no-commit",
            "--no-ff",
            &base,
        ])
        .output()
        .unwrap();
    assert_eq!(merge.status.code(), Some(1));
    let candidate = commit("resolved", "updated");
    let mut r = Request {
        revision_carry: None,
        resolution: Some(Proposal {
            run: 5,
            log: "a".repeat(64),
            target: Resolution {
                base: base.clone(),
                tip: head.clone(),
                prior: None,
                intermediate: None,
                verification_method: None,
            },
        }),
        recheck: None,
        adoption: None,
        delivery_ref: DELIVERY_REF.into(),
        service_pin: "b".repeat(64),
        head,
        base,
        tree: g(&["rev-parse", "HEAD^{tree}"]),
        candidate,
        issue: 1,
        id: "candidate".into(),
        project: "demo".into(),
        version: 1,
        pr: Some("3".into()),
        intent: "intent".into(),
        evidence: "c".repeat(64),
    };
    let check = |req: &Request, proof: Option<&ProjectConflict>| {
        g(&["bundle", "create", "full.bundle", "proposal"]);
        let dest = tempfile::tempdir().unwrap();
        prepare_with(proof, None, dest.path(), req, &repo.join("full.bundle"), &paths)
    };
    check(&r, Some(&x)).unwrap();
    assert!(check(&r, None).is_err());
    assert!(check(
        &r,
        Some(&ProjectConflict {
            pr: "4".into(),
            ..x.clone()
        })
    )
    .is_err());
    fs::write(repo.join("outside"), "rollback").unwrap();
    g(&["add", "outside"]);
    g(&["commit", "--amend", "--no-edit"]);
    r.tree = g(&["rev-parse", "HEAD^{tree}"]);
    r.candidate = g(&["rev-parse", "HEAD"]);
    assert!(check(&r, Some(&x)).is_err());
}

#[cfg(test)]
fn dispatch_fixture(x: ProjectConflict) {
    use crate::factory::fixtures::*;
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("db");
    let mut db = Store::open(&path, policy()).unwrap();
    db.service_init("fixture").unwrap();
    runtime::recover(&mut db, 1).unwrap();
    db.apply(&agree(1)).unwrap();
    let input = |db: &Store, command, actor| {
        let version = db.snapshot().unwrap().version;
        Envelope {
            actor,
            command,
            expected: Some(version),
            id: format!("fixture-{version}"),
            at: 1,
            ..agree(1)
        }
    };
    let apply = |db: &mut Store, command| db.apply(&input(db, command, Actor::Provider)).unwrap();
    for (run, report) in [(1, Report::Plan(plan())), (2, Report::Submitted)] {
        db.service_claim().unwrap().unwrap();
        apply(&mut db, Command::Observe { run, report });
    }
    for result in [Receipt::Verified{candidate:Some(x.head.clone())},Receipt::Published(x.head.clone()),Receipt::PullRequest(x.pr.clone()),Receipt::Failed(format!("{}issue 1 against integration {}. issue changes extend beyond the implementation task's approved paths",service::CONFLICT_SCOPE,x.base))]{
        let (key,_)=db.claim().unwrap().unwrap();
        apply(&mut db,Command::Receipt{key,result});
    }
    let cmd = input(&db, Command::ProjectConflict(x.clone()), Actor::Dot);
    assert!(db.enqueue(&cmd).is_err());
    let s = db.apply(&cmd).unwrap().state;
    let (key, effect) = db.service_claim().unwrap().unwrap();
    assert!(matches!(effect, Effect::Launch { run: 3, .. }));
    let binding = codex::Binding::new(3, "new-thread".into(), "new-turn".into()).unwrap();
    db.bind(&key, &serde_json::to_string(&binding).unwrap())
        .unwrap();
    apply(
        &mut db,
        Command::Observe {
            run: 3,
            report: binding.started(Model::Luna),
        },
    );
    apply(
        &mut db,
        Command::Observe {
            run: 3,
            report: Report::Blocked("proposal".into()),
        },
    );
    drop(db);
    let mut db = Store::open_existing(&path, policy()).unwrap();
    assert_eq!(db.apply(&cmd).unwrap().state, s);
    let stopped = db.snapshot().unwrap();
    stopped.confirm_blocked(1, "a", 3).unwrap();
    assert_eq!(db.projection(3, &stopped.runs[&3]).unwrap(), Some(x));
    assert_eq!(db.projection(2, &stopped.runs[&2]).unwrap(), None);
    assert!(db.service_claim().unwrap().is_none());
    db.verify_replay().unwrap();
}
