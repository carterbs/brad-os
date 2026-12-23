use super::*;
use serde_json::json;
const FILE: &str = "tools/dev-cli/examples/verify_factory.rs";

#[test]
fn published_conflict_rechecks_history_and_requires_new_review() {
    if let Ok(data) = std::env::var("FACTORY_PUBLISHED_TEST") {
        return exercise(serde_json::from_str(&data).unwrap());
    }
    let tmp = tempfile::tempdir().unwrap();
    let repo = tmp.path();
    let git = |args: &[&str]| {
        let out = std::process::Command::new("git")
            .current_dir(repo)
            .args([
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "-c",
                "core.hooksPath=/dev/null",
            ])
            .args(args)
            .output()
            .unwrap();
        assert!(out.status.success(), "{:?}", out.stderr);
        String::from_utf8(out.stdout).unwrap().trim().to_owned()
    };
    git(&["init", "--template=", "-b", "integration"]);
    std::fs::create_dir_all(repo.join("tools/dev-cli/examples")).unwrap();
    let commit = |line: &str| {
        std::fs::write(repo.join(FILE), line).unwrap();
        git(&["add", FILE]);
        git(&["commit", "-m", line]);
        git(&["rev-parse", "HEAD"])
    };
    let snapshot = commit("original");
    let base = commit("protected");
    git(&["switch", "-c", "issue", &snapshot]);
    let head = commit("optimization");
    let x = ProjectConflict {
        issue: 1,
        key: "a".into(),
        run: 3,
        revision: 1,
        pr: "7".into(),
        head,
        base,
        snapshot,
    };
    let paths = BTreeSet::from([FILE.into()]);
    assert!(published_preflight(repo, &x, &paths).is_err());
    for (name, sha) in [
        ("integration", &x.base),
        ("factory/issue-1", &x.head),
        ("factory/task-1-3", &x.head),
    ] {
        git(&["update-ref", &format!("refs/remotes/origin/{name}"), sha]);
    }
    assert!(published_preflight(repo, &x, &BTreeSet::new()).is_err());
    assert!(published_preflight(
        repo,
        &ProjectConflict {
            snapshot: "f".repeat(40),
            ..x.clone()
        },
        &paths
    )
    .is_err());
    assert_eq!(published_preflight(repo, &x, &paths).unwrap(), x.snapshot);
    let result = std::process::Command::new(std::env::current_exe().unwrap())
        .current_dir(repo)
        .env("FACTORY_PUBLISHED_TEST", serde_json::to_string(&x).unwrap())
        .args(["published_conflict_rechecks_history", "--nocapture"])
        .output()
        .unwrap();
    assert!(
        result.status.success() && String::from_utf8_lossy(&result.stdout).contains("1 passed"),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
}

fn exercise(x: ProjectConflict) {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("fixture.db");
    let mut p = policy();
    p.paths.insert("tools".into());
    let mut db = Store::open(&path, p.clone()).unwrap();
    db.service_init(&"b".repeat(64)).unwrap();
    let mut first = agree(1);
    if let Command::Agree { head, .. } = &mut first.command {
        *head = x.snapshot.clone();
    }
    db.apply(&first).unwrap();
    db.service_claim().unwrap().unwrap();
    runtime::recover(&mut db, 1).unwrap();
    let send = |db: &mut Store, actor, command| {
        let s = db.snapshot().unwrap();
        db.apply(&Envelope {
            actor,
            command,
            source: "test".into(),
            id: s.version.to_string(),
            expected: Some(s.version),
            at: s.now,
            schema: 1,
        })
        .unwrap();
    };
    let observe =
        |db: &mut Store, run, report| send(db, Actor::Provider, Command::Observe { run, report });
    let receipt = |db: &mut Store, result| {
        let (key, _) = db.claim().unwrap().unwrap();
        send(db, Actor::Provider, Command::Receipt { key, result });
    };
    observe(&mut db, 1, Report::Plan(tooling_plan(FILE)));
    let start = |db: &mut Store, n| {
        let (key, _) = db.service_claim().unwrap().unwrap();
        let b = codex::Binding::new(n, format!("thread{n}"), "turn".into()).unwrap();
        db.bind(&key, &serde_json::to_string(&b).unwrap()).unwrap();
        observe(db, n, b.started(Model::Luna));
    };
    for n in 2..=5 {
        start(&mut db, n);
        if n == 2 || n == 4 {
            db.save_report(
                n,
                if n == 2 { &x.snapshot } else { &x.head },
                "evidence",
                false,
            )
            .unwrap();
        }
        observe(&mut db, n, Report::Submitted);
        receipt(
            &mut db,
            Receipt::Verified {
                candidate: (n == 3).then(|| x.head.clone()),
            },
        );
        if n == 3 {
            receipt(&mut db, Receipt::Published(x.head.clone()));
        }
    }
    receipt(&mut db, Receipt::PullRequest(x.pr.clone()));
    receipt(&mut db,Receipt::Failed(format!("{}issue 1 against integration {}. the repair requires a single implementation owner with independent scope",service::CONFLICT_SCOPE,x.base)));
    let s = db.snapshot().unwrap();
    let cmd = Envelope {
        actor: Actor::Dot,
        command: Command::ProjectConflict(x.clone()),
        expected: Some(s.version),
        at: s.now,
        id: "review".into(),
        source: "host-projection".into(),
        schema: 1,
    };
    assert!(decide(
        &s,
        &Envelope {
            source: "other".into(),
            ..cmd.clone()
        },
        &p
    )
    .is_err());
    let mut conn = rusqlite::Connection::open(&path).unwrap();
    for sql in [
        "DELETE FROM service_reports WHERE run=2",
        "UPDATE service_reports SET head='wrong' WHERE run=4",
        "DELETE FROM service_bindings",
    ] {
        let tx = conn.transaction().unwrap();
        tx.execute(sql, []).unwrap();
        assert!(baseline::published_history(&tx, &s, &x).is_err());
        tx.rollback().unwrap();
    }
    let next = db.apply(&cmd).unwrap().state;
    assert_eq!(db.apply(&cmd).unwrap().state, next);
    let target = service::conflict::target(&next, &next.runs[&6]).unwrap();
    for bad in ["", "draft", "base", "scope", "task", "new", "issue"] {
        let fetch = |path: &str| {
            if path.contains("matching-refs") {
                return Some(if bad == "new" { json!([{}]) } else { json!([]) });
            }
            if path.ends_with("pulls/7") {
                return Some(
                    json!({"number":7,"state":"open","draft":bad=="draft","merged":false,
 "head":{"repo":{"full_name":github::BRADOS},"ref":"factory/issue-1","sha":x.head},
 "base":{"repo":{"full_name":github::BRADOS},"ref":"integration","sha":x.base}}),
                );
            }
            if path.contains("compare/") {
                return Some(
                    json!({"status":"diverged","merge_base_commit":{"sha":x.snapshot},"files":[{"filename":if bad=="scope"{"other"}else{FILE}}]}),
                );
            }
            let name = path.split_once("git/ref/heads/")?.1;
            let sha = if name == "integration" && bad != "base" {
                &x.base
            } else if (bad == "issue" && name.contains("issue"))
                || (bad == "task" && name.contains("task"))
            {
                &x.snapshot
            } else {
                &x.head
            };
            Some(json!({"ref":format!("refs/heads/{name}"),"object":{"type":"commit","sha":sha}}))
        };
        assert_eq!(
            baseline::preflight(&next, 6, &target, fetch).is_some(),
            bad.is_empty(),
            "{bad}"
        );
    }
    start(&mut db, 6);
    db.check_published_projection(6, &next.runs[&6], &target, "7")
        .unwrap();
    assert!(db
        .check_published_projection(6, &next.runs[&6], &target, "8")
        .is_err());
    observe(&mut db, 6, Report::Blocked("proposal".into()));
    send(
        &mut db,
        Actor::Dot,
        Command::Hold {
            issue: 1,
            reason: "verify".into(),
        },
    );
    let s = db.snapshot().unwrap();
    let r = Request {
        project: s.project.clone(),
        version: s.version,
        id: "test".into(),
        issue: 1,
        delivery_ref: DELIVERY_REF.into(),
        service_pin: "b".repeat(64),
        intent: s.issues[&1].digest.clone(),
        pr: Some(x.pr),
        head: x.head,
        base: x.base,
        candidate: "e".repeat(40),
        tree: "f".repeat(40),
        evidence: "a".repeat(64),
        resolution: Some(Proposal {
            target,
            run: 6,
            log: "d".repeat(64),
        }),
        adoption: None,
        recheck: None,
        revision_carry: None,
    };
    let tx = conn.transaction().unwrap();
    tx.execute(
        "UPDATE inbox SET source='other' WHERE source='host-projection'",
        [],
    )
    .unwrap();
    assert!(baseline::provenance(&tx, &s, &r, r.resolution.as_ref().unwrap()).is_err());
    tx.rollback().unwrap();
    let claim = db.ingest(&r.envelope(None, &s)).unwrap().state;
    let done = r.envelope(Some(r.base.clone()), &claim);
    let after = db.ingest(&done).unwrap().state;
    assert_eq!(db.ingest(&done).unwrap().state, after);
    send(
        &mut db,
        Actor::Dot,
        Command::Resolve {
            issue: 1,
            key: None,
            reason: "release".into(),
        },
    );
    let state = db.snapshot().unwrap();
    let i = &state.issues[&1];
    assert_eq!(i.tasks[baseline::KEY].status, Status::Satisfied(2));
    assert_eq!(i.tasks["review"].status, Status::Assigned(7));
    assert_eq!(i.tasks["integration"].status, Status::Waiting);
    assert_eq!(i.pr.as_deref(), Some("7"));
    db.verify_replay().unwrap();
}
