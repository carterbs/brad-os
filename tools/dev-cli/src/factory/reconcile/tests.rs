use super::*;
use crate::factory::fixtures::*;

fn manifest_path() -> std::path::PathBuf {
    std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml")
}
fn deployment(a: &agents::Agents) -> store::cutover::Cutover<'_> {
    store::cutover::Cutover {
        workspace: std::path::Path::new(env!("CARGO_MANIFEST_DIR")),
        agents: a,
        rates: None,
        merge: false,
    }
}
fn seed(db: &mut Store) -> Request {
    seed_head(db, &"a".repeat(40))
}
fn seed_head(db: &mut Store, parent: &str) -> Request {
    let a = agents::Agents::load(&manifest_path()).unwrap();
    let (_, pin) = deployment(&a).pins().unwrap();
    db.service_init(&pin).unwrap();
    let mut a = agree(1);
    if let Command::Agree { head, .. } = &mut a.command {
        *head = parent.into()
    }
    db.apply(&a).unwrap();
    db.service_claim().unwrap().unwrap();
    let mut graph = plan();
    graph.tasks.push(Spec {
        key: "review".into(),
        kind: Kind::Review,
        review: Some("a".into()),
        deps: BTreeSet::from(["a".into()]),
        ..spec()
    });
    let mut send = |command, actor| {
        let s = db.snapshot().unwrap();
        if matches!(command, Command::Observe { run: 2, .. }) {
            let (key, _) = db.service_claim().unwrap().unwrap();
            let binding = codex::Binding::new(2, "thread".into(), "turn".into()).unwrap();
            db.bind(&key, &serde_json::json!(binding).to_string())
                .unwrap();
            db.apply(&Envelope {
                actor: Actor::Provider,
                command: Command::Observe {
                    run: 2,
                    report: binding.started(Model::Luna),
                },
                id: "start".into(),
                expected: Some(s.version),
                ..agree(1)
            })
            .unwrap();
        }
        let s = db.snapshot().unwrap();
        db.apply(&Envelope {
            command,
            actor,
            expected: Some(s.version),
            id: s.version.to_string(),
            source: "fixture".into(),
            schema: 1,
            at: 0,
        })
        .unwrap();
    };
    send(
        Command::Observe {
            run: 1,
            report: Report::Plan(graph),
        },
        Actor::Provider,
    );
    send(
        Command::Observe {
            run: 2,
            report: Report::Blocked("conflict".into()),
        },
        Actor::Provider,
    );
    send(
        Command::Hold {
            issue: 1,
            reason: "conflict".into(),
        },
        Actor::Dot,
    );
    let s = db.snapshot().unwrap();
    Request {
        revision_carry: None,
        resolution: None,
        recheck: None,
        adoption: None,
        delivery_ref: DELIVERY_REF.into(),
        service_pin: pin,
        id: "r".into(),
        issue: 1,
        version: s.version,
        project: s.project,
        intent: s.issues[&1].digest.clone(),
        pr: None,
        head: parent.into(),
        base: "b".repeat(40),
        candidate: "c".repeat(40),
        tree: "d".repeat(40),
        evidence: "e".repeat(64),
    }
}
#[test]
fn durable() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db");
    let mut db = Store::open(&path, policy()).unwrap();
    let mut r = seed(&mut db);
    let agents = agents::Agents::load(&manifest_path()).unwrap();
    let deployment = deployment(&agents);
    let evidence = dir.path().join("evidence");
    let bytes=serde_json::to_vec(&serde_json::json!({"delivery_ref":r.delivery_ref,"service_pin":r.service_pin,"issue":1,"intent":r.intent,"head":r.head,"base":r.base,"candidate":r.candidate,"tree":r.tree,"passed":["npm run validate"],"log_digest":"e".repeat(64)})).unwrap();
    use sha2::{Digest, Sha256};
    std::fs::write(&evidence, &bytes).unwrap();
    r.evidence = format!("{:x}", Sha256::digest(&bytes));
    assert!(host(
        &deployment,
        &mut db,
        &policy(),
        &Request {
            version: 0,
            ..r.clone()
        },
        &path,
        &evidence
    )
    .is_err());
    assert!(host(
        &deployment,
        &mut db,
        &policy(),
        &Request {
            tree: r.base.clone(),
            ..r.clone()
        },
        &path,
        &evidence
    )
    .is_err());
    let initial = db.snapshot().unwrap();
    let mut input = r.envelope(None, &initial);
    assert!(db.apply(&input).is_err());
    for actor in [Actor::Provider, Actor::Worker, Actor::Dot] {
        input.actor = actor;
        assert!(decide(&initial, &input, &policy()).is_err());
    }
    let mut remote = Fake {
        tip: r.head.clone(),
        integration: r.base.clone(),
        pushes: 0,
        lose: true,
    };
    assert!(execute(&mut db, &r, &mut remote).is_err());
    drop(db);
    let mut db = Store::open_existing(&path, policy()).unwrap();
    let s = db.snapshot().unwrap();
    assert_eq!(s.issues[&1].head, r.head);
    assert!(decide(
        &s,
        &Envelope {
            command: Command::Resolve {
                issue: 1,
                key: None,
                reason: "premature".into()
            },
            actor: Actor::Dot,
            expected: Some(s.version),
            ..input
        },
        &policy()
    )
    .is_err());
    remote.lose = false;
    remote.integration = "f".repeat(40);
    execute(&mut db, &r, &mut remote).unwrap();
    execute(&mut db, &r, &mut remote).unwrap();
    assert_eq!(remote.pushes, 1);
    assert_eq!(
        db.snapshot().unwrap().reconciliations["r"]
            .observed_base
            .as_ref(),
        Some(&remote.integration)
    );
    let now = db.snapshot().unwrap();
    assert_eq!(now.issues[&1].head, r.candidate);
    assert_eq!(now.runs, initial.runs);
    assert!(now.paused.contains(&1));
    host(&deployment, &mut db, &policy(), &r, &path, &path).unwrap();
    db.verify_replay().unwrap();

    // Synthetic-only pin transition. This tests replay and authorization in
    // isolation, without implementing or approving a deployment migration.
    let mut revised = agents.clone();
    revised
        .roles
        .get_mut(&agents::Role::Integrator)
        .unwrap()
        .prompt = "Use the approved configured base.".into();
    revised.digest = hash(&(
        &revised.repo,
        &revised.base,
        &revised.endpoint,
        &revised.roles,
    ));
    let rotated = store::cutover::Cutover {
        agents: &revised,
        ..deployment
    };
    let next = rotated.pins().unwrap().1;
    let mut fixture = rusqlite::Connection::open(&path).unwrap();
    let tx = fixture.transaction().unwrap();
    assert_eq!(
        tx.execute(
            "UPDATE service_config SET digest=? WHERE singleton=1 AND digest=?",
            rusqlite::params![next, r.service_pin],
        )
        .unwrap(),
        1
    );
    tx.commit().unwrap();

    assert_eq!(db.snapshot().unwrap(), now);
    db.verify_replay().unwrap();
    db.require_pin(&next).unwrap();
    assert_eq!(
        host(&rotated, &mut db, &policy(), &r, &path, &path).unwrap_err(),
        "wrong integration service pin or ref"
    );
    let current = Request {
        service_pin: next,
        ..r.clone()
    };
    assert_eq!(
        transport::verify_evidence(&bytes, &current).unwrap_err(),
        "wrong test subject"
    );
    assert_eq!(
        host(&rotated, &mut db, &policy(), &current, &path, &path).unwrap_err(),
        "conflicting request"
    );
    assert_eq!(
        db.ingest(&r.envelope(Some(r.base.clone()), &now))
            .unwrap_err(),
        "service pin mismatch"
    );
    assert_eq!(db.snapshot().unwrap(), now);

    let tx = fixture.transaction().unwrap();
    tx.execute("UPDATE inbox SET response='{}' WHERE seq=1", [])
        .unwrap();
    tx.commit().unwrap();
    assert_eq!(
        db.verify_replay().unwrap_err(),
        "replay mismatch at input 1"
    );
    eprintln!("historical reconciliation replay passed after synthetic rotation; stale authorization and damaged replay rejected");
}
struct Fake {
    tip: String,
    integration: String,
    pushes: usize,
    lose: bool,
}
impl Remote for Fake {
    fn observe(&self, _: &Request) -> Result<(String, String), String> {
        Ok((self.tip.clone(), self.integration.clone()))
    }
    fn publish(&mut self, r: &Request) -> Result<(), String> {
        self.pushes += 1;
        self.tip = r.candidate.clone();
        if self.lose {
            return Err("connection lost".into());
        }
        Ok(())
    }
}

#[test]
fn reject_stale_inputs_and_preserve_review_boundary() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = Store::open(&dir.path().join("db"), policy()).unwrap();
    let r = seed(&mut db);
    let mut remote = Fake {
        tip: r.head.clone(),
        integration: r.base.clone(),
        pushes: 0,
        lose: false,
    };
    for bad in [
        Request {
            version: 0,
            ..r.clone()
        },
        Request {
            pr: Some("7".into()),
            ..r.clone()
        },
        Request {
            intent: "wrong".into(),
            ..r.clone()
        },
        Request {
            head: r.tree.clone(),
            ..r.clone()
        },
        Request {
            base: r.tree.clone(),
            ..r.clone()
        },
        Request {
            candidate: "bad".into(),
            ..r.clone()
        },
    ] {
        assert!(execute(&mut db, &bad, &mut remote).is_err());
    }
    remote.tip = r.tree.clone();
    assert!(execute(&mut db, &r, &mut remote).is_err());
    assert_eq!(remote.pushes, 0);
    let mut s = db.snapshot().unwrap();
    s.runs.get_mut(&2).unwrap().stopped = None;
    assert!(r.validate(&s).is_err());
    s = db.snapshot().unwrap();
    s.issues
        .get_mut(&1)
        .unwrap()
        .tasks
        .get_mut("review")
        .unwrap()
        .status = Status::Satisfied(3);
    let s = decide(&s, &r.envelope(None, &s), &policy()).unwrap().state;
    let s = decide(&s, &r.envelope(Some(r.base.clone()), &s), &policy())
        .unwrap()
        .state;
    assert_eq!(s.issues[&1].tasks["review"].status, Status::Waiting);
    remote.tip = r.head.clone();
    execute(&mut db, &r, &mut remote).unwrap();
    assert!(execute(
        &mut db,
        &Request {
            evidence: "f".repeat(64),
            ..r
        },
        &mut remote
    )
    .is_err());
}

#[test]
fn protected_observation() {
    use serde_json::json;
    let dir = tempfile::tempdir().unwrap();
    let mut db = Store::open(&dir.path().join("db"), policy()).unwrap();
    let mut r = seed(&mut db);
    r.pr = Some("7".into());
    let verify = |strict: bool,
                  dup: bool,
                  wrong: bool,
                  base_name: &str,
                  prior: &str,
                  relation: &str| {
        github::reconciliation_refs(
            &r,
            &github::CHECKS.map(str::to_string).into_iter().collect(),
            |path| {
                if let Some(mut response) = github::fixture_protection(path) {
                    if let Some(checks) = response.get_mut("required_status_checks") {
                        checks["strict"] = json!(strict);
                    }
                    return Some(response);
                }
                let path = path.strip_prefix("repos/carterbs/brad-os/")?;
                let repo = "carterbs/brad-os";
                Some(match path {
                    "git/ref/heads/main" => panic!("queried main"),
                    "git/ref/heads/integration" => {
                        json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":r.base}})
                    }
                    "git/ref/heads/factory/issue-1" => {
                        json!({"ref":"refs/heads/factory/issue-1","object":{"type":"commit","sha":r.candidate}})
                    }
                    "pulls/7" => {
                        json!({"number":7,"state":"open","merged":false,"head":{"sha":r.candidate,"ref":"factory/issue-1","repo":{"full_name":repo}},"base":{"sha":prior,"ref":base_name,"repo":{"full_name":repo}}})
                    }
                    p if p == format!("compare/{prior}...{}", r.base) && relation != "missing" => {
                        json!({"status":relation,"merge_base_commit":{"sha":prior}})
                    }
                    p if p.starts_with("pulls?") => {
                        if dup {
                            json!([{"number":7},{"number":8}])
                        } else {
                            json!([{"number":7}])
                        }
                    }
                    p if p.starts_with("git/commits/") => {
                        json!({"sha":r.candidate,"tree":{"sha":r.tree},"parents":[{"sha":r.head},{"sha":if wrong{&r.head}else{&r.base}}]})
                    }
                    _ => return None,
                })
            },
        )
    };
    let prior = "f".repeat(40);
    for strict in [true, false] {
        assert!(verify(strict, false, false, "integration", &prior, "ahead").is_some());
        for result in ["missing", "diverged", "behind"] {
            assert!(verify(strict, false, false, "integration", &prior, result).is_none());
        }
        assert!(verify(strict, false, false, "main", &prior, "ahead").is_none());
        let check = |dup, wrong, name: &str| verify(strict, dup, wrong, name, &r.base, "missing");
        assert!(check(false, false, "main").is_none());
        assert!(check(false, false, "integration").is_some());
        assert!(check(true, false, "integration").is_none());
        assert!(check(false, true, "integration").is_none());
    }
}

#[test]
fn exclusive_claim_survives_crash_before_send() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db");
    let mut db = Store::open(&path, policy()).unwrap();
    let r = seed(&mut db);
    let initial = db.snapshot().unwrap();
    for effect in [
        Effect::Check {
            run: 2,
            parent: r.head.clone(),
        },
        Effect::Publish {
            run: 2,
            parent: r.head.clone(),
            candidate: r.tree.clone(),
        },
        Effect::Observe { run: 2 },
        Effect::Cancel { run: 2 },
        Effect::Merge {
            issue: 1,
            head: r.head.clone(),
            base: r.base.clone(),
            pr: "7".into(),
        },
        Effect::Gate {
            issue: 1,
            head: r.head.clone(),
        },
        Effect::Pr {
            issue: 1,
            head: r.head.clone(),
        },
    ] {
        let mut busy = initial.clone();
        busy.pending.insert("busy".into(), effect);
        assert!(r.validate(&busy).is_err());
    }
    db.ingest(&r.envelope(None, &initial)).unwrap();
    drop(db);
    let mut db = Store::open_existing(&path, policy()).unwrap();
    let s = db.snapshot().unwrap();
    let other = Request {
        id: "other".into(),
        version: s.version,
        ..r.clone()
    };
    assert!(db.ingest(&other.envelope(None, &s)).is_err());
    let mut remote = Fake {
        tip: r.tree.clone(),
        integration: r.base.clone(),
        pushes: 0,
        lose: false,
    };
    assert!(execute(&mut db, &r, &mut remote).is_err());
    remote.tip = r.head.clone();
    remote.integration = r.tree.clone();
    assert!(execute(&mut db, &r, &mut remote).is_err());
    assert_eq!(remote.pushes, 0);
    remote.integration = r.base.clone();
    execute(&mut db, &r, &mut remote).unwrap();
    assert_eq!(remote.pushes, 1);
    db.verify_replay().unwrap();
    drop(db);
    if let Some(exe) = std::env::var_os("BRAD_TEST_RECONCILER") {
        let p = dir.path().join("policy");
        let request = dir.path().join("request");
        std::fs::write(&p, serde_json::to_vec(&policy()).unwrap()).unwrap();
        std::fs::write(&request, serde_json::to_vec(&r).unwrap()).unwrap();
        let receipt = std::process::Command::new(exe)
            .arg(&path)
            .arg(p)
            .arg(manifest_path())
            .arg(env!("CARGO_MANIFEST_DIR"))
            .args(["manual", "-"])
            .arg(request)
            .args(["missing-bundle", "missing-evidence"])
            .env("PATH", "")
            .output()
            .unwrap();
        assert!(receipt.status.success(), "{:?}", receipt.stderr);
        assert_eq!(
            serde_json::from_slice::<Claim>(&receipt.stdout)
                .unwrap()
                .request,
            r
        );
    }
}

#[test]
fn old_pin_or_main_ref_rejected_even_at_identical_sha() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = Store::open(&dir.path().join("db"), policy()).unwrap();
    let r = seed(&mut db);
    let a = agents::Agents::load(&manifest_path()).unwrap();
    let deployment = deployment(&a);
    let old = deployment.pins().unwrap().0;
    let path = dir.path().join("missing");
    let mut legacy = serde_json::to_value(&r).unwrap();
    legacy.as_object_mut().unwrap().remove("delivery_ref");
    assert!(serde_json::from_value::<Request>(legacy).is_err());
    let main = Request {
        delivery_ref: "refs/heads/main".into(),
        ..r.clone()
    };
    let state = db.snapshot().unwrap();
    assert!(main.validate(&state).is_err());
    let mut old_db = Store::open(&dir.path().join("old"), policy()).unwrap();
    old_db.service_init(&old).unwrap();
    assert!(host(&deployment, &mut old_db, &policy(), &r, &path, &path)
        .unwrap_err()
        .contains("service pin"));
    let stale = Request {
        service_pin: old,
        ..r.clone()
    };
    assert!(host(&deployment, &mut db, &policy(), &stale, &path, &path)
        .unwrap_err()
        .contains("service pin"));
    assert_eq!(state, db.snapshot().unwrap());
}

#[test]
fn adopt_only_the_confirmed_blocked_publication() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = Store::open(&dir.path().join("db"), policy()).unwrap();
    let mut r = seed(&mut db);
    r.adoption = Some(Adoption {
        submitted: None,
        task: "a".into(),
        run: 2,
        tested_tree: "f".repeat(40),
    });
    let before = db.snapshot().unwrap();
    let mut remote = Fake {
        tip: r.head.clone(),
        integration: r.base.clone(),
        pushes: 0,
        lose: false,
    };
    assert!(execute(&mut db, &r, &mut remote).is_err());
    remote.tip = r.candidate.clone();
    remote.integration = r.tree.clone();
    assert!(execute(&mut db, &r, &mut remote).is_err());
    remote.integration = r.base.clone();
    for bad in [
        Request {
            version: 0,
            ..r.clone()
        },
        Request {
            intent: "other".into(),
            ..r.clone()
        },
        Request {
            delivery_ref: "refs/heads/main".into(),
            ..r.clone()
        },
        Request {
            adoption: Some(Adoption {
                run: 1,
                ..r.adoption.clone().unwrap()
            }),
            ..r.clone()
        },
    ] {
        assert!(execute(&mut db, &bad, &mut remote).is_err());
    }
    let mut competing = before.clone();
    competing.runs.insert(3, before.runs[&2].clone());
    assert!(r.validate(&competing).is_err());
    assert_eq!(before, db.snapshot().unwrap());
    struct Moved(std::cell::Cell<bool>);
    impl Remote for Moved {
        fn observe(&self, r: &Request) -> Result<(String, String), String> {
            let tip = if self.0.replace(true) {
                &r.head
            } else {
                &r.candidate
            };
            Ok((tip.clone(), r.base.clone()))
        }
        fn publish(&mut self, _: &Request) -> Result<(), String> {
            panic!("adoption cannot push")
        }
    }
    let mut moved = Moved(false.into());
    assert!(execute(&mut db, &r, &mut moved).is_err());
    let receipt = execute(&mut db, &r, &mut remote).unwrap();
    let after = db.snapshot().unwrap();
    assert_eq!(after.runs, before.runs);
    assert_eq!(after.paused, before.paused);
    assert_eq!(after.issues[&1].head, r.candidate);
    assert_eq!(after.issues[&1].tasks["a"].status, Status::Satisfied(2));
    assert_eq!(after.issues[&1].tasks["review"].status, Status::Waiting);
    assert_eq!(execute(&mut db, &r, &mut remote).unwrap(), receipt);
    r.tree = r.head.clone();
    assert!(execute(&mut db, &r, &mut remote).is_err());
    assert_eq!(after, db.snapshot().unwrap());
    assert_eq!(remote.pushes, 0);
    // A later integration reconciliation is a separate two-parent publication.
    let merge = Request {
        adoption: None,
        version: after.version,
        id: "merge".into(),
        head: r.candidate.clone(),
        candidate: "9".repeat(40),
        tree: "8".repeat(40),
        ..r
    };
    execute(&mut db, &merge, &mut remote).unwrap();
    assert_eq!(remote.pushes, 1);
    let merged = db.snapshot().unwrap();
    assert_eq!(merged.issues[&1].head, merge.candidate);
    assert_eq!(merged.issues[&1].tasks["review"].status, Status::Waiting);
    assert_eq!(merged.reconciliations.len(), 2);
    db.verify_replay().unwrap();
}

#[test]
fn checked_adoption_cli() {
    use serde_json::json;
    use sha2::{Digest, Sha256};
    use std::{fs, os::unix::fs::PermissionsExt, process::Command};
    let exe = std::env::var_os("BRAD_TEST_RECONCILER");
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let g = |args: &[&str]| {
        let result = Command::new("git")
            .current_dir(root)
            .args([
                "-c",
                "user.email=test@example.invalid",
                "-c",
                "user.name=Test",
                "-c",
                "commit.gpgsign=false",
            ])
            .args(args)
            .output()
            .unwrap();
        assert!(result.status.success(), "{:?}", result.stderr);
        String::from_utf8(result.stdout).unwrap().trim().to_string()
    };
    g(&["init", "--template=", "-b", "integration"]);
    g(&["commit", "--allow-empty", "-m", "parent"]);
    let parent = g(&["rev-parse", "HEAD"]);
    g(&["switch", "-c", "child"]);
    fs::create_dir(root.join("src")).unwrap();
    fs::write(root.join("src/test"), "fixture").unwrap();
    g(&["add", "src"]);
    g(&["commit", "-m", "child"]);
    let child = g(&["rev-parse", "HEAD"]);
    let tree = g(&["rev-parse", "HEAD^{tree}"]);
    g(&["switch", "integration"]);
    fs::write(root.join("other"), "integration").unwrap();
    g(&["add", "other"]);
    g(&["commit", "-m", "advance"]);
    g(&["bundle", "create", "bundle", "integration", "child"]);
    let mut p = policy();
    p.checks = github::CHECKS.map(str::to_string).into_iter().collect();
    let mut db = Store::open(&root.join("db"), p.clone()).unwrap();
    let mut r = seed_head(&mut db, &parent);
    let initial = db.snapshot().unwrap();
    drop(db);
    r.base = g(&["rev-parse", "integration"]);
    r.tree = tree;
    r.candidate = child;
    r.adoption = Some(Adoption {
        submitted: None,
        task: "a".into(),
        run: 2,
        tested_tree: g(&["merge-tree", "--write-tree", "integration", "child"]),
    });
    let evidence = serde_json::to_vec(&json!({
        "delivery_ref":r.delivery_ref, "service_pin":r.service_pin,
        "issue":1, "intent":r.intent, "head":parent, "base":r.base,
        "candidate":r.candidate, "tree":r.tree, "passed":["npm run validate"],
        "log_digest":format!("{:x}",Sha256::digest(b"fixture passed")),
        "review":{"adoption":r.adoption,"version":r.version,"reviewer":"fixture",
                  "approved":true,"test_log":"fixture passed"}
    }))
    .unwrap();
    r.evidence = format!("{:x}", Sha256::digest(&evidence));
    fs::write(root.join("request"), serde_json::to_vec(&r).unwrap()).unwrap();
    fs::write(root.join("policy"), serde_json::to_vec(&p).unwrap()).unwrap();
    // Only serve fixture files to authenticated-GET-shaped reads. No network fallback.
    let gh = root.join("gh");
    fs::write(
        &gh,
        "#!/bin/sh\ntest \"$5\" = GET && /bin/cat \"$6.json\"\n",
    )
    .unwrap();
    fs::set_permissions(&gh, fs::Permissions::from_mode(0o700)).unwrap();
    let serve = |path: &str, value: serde_json::Value| {
        let file = root.join("repos/carterbs/brad-os").join(path);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, value.to_string()).unwrap();
    };
    for name in ["main", "integration"] {
        for suffix in ["", "/required_pull_request_reviews"] {
            let path = format!("branches/{name}/protection{suffix}");
            let value =
                github::fixture_protection(&format!("repos/carterbs/brad-os/{path}")).unwrap();
            serve(&format!("{path}.json"), value);
        }
    }
    let tip = |name: &str, sha: &str| {
        serve(
            &format!("git/ref/heads/{name}.json"),
            json!({"ref":format!("refs/heads/{name}"),"object":{"type":"commit","sha":sha}}),
        )
    };
    tip("integration", &r.base);
    tip("factory/issue-1", &r.candidate);
    tip("factory/task-1-2", &parent);
    serve(
        "pulls?state=all&head=carterbs%3Afactory%2Fissue-1&per_page=2.json",
        json!([]),
    );
    let commit = |parents: serde_json::Value| {
        serve(
            &format!("git/commits/{}.json", r.candidate),
            json!({"sha":r.candidate,"tree":{"sha":r.tree},"parents":parents}),
        )
    };
    commit(json!([{"sha":parent},{"sha":r.base}]));
    let paths = BTreeSet::from(["src".into()]);
    let work = tempfile::tempdir().unwrap();
    transport::prepare(work.path(), &r, &root.join("bundle"), &paths).unwrap();
    let mut wrong = r.clone();
    wrong.adoption.as_mut().unwrap().tested_tree = r.tree.clone();
    assert!(transport::prepare(work.path(), &wrong, &root.join("bundle"), &paths).is_err());
    transport::verify_evidence(&evidence, &r).unwrap();
    assert!(transport::verify_evidence(&evidence, &wrong).is_err());
    assert!(transport::verify_evidence(b"changed", &r).is_err());
    let observe = || {
        github::reconciliation_refs(&r, &p.checks, |path| {
            serde_json::from_slice(&fs::read(root.join(format!("{path}.json"))).ok()?).ok()
        })
    };
    assert!(observe().is_none());
    tip("factory/task-1-2", &r.candidate);
    assert!(observe().is_none());
    commit(json!([{"sha":parent}]));
    assert_eq!(observe(), Some((r.candidate.clone(), r.base.clone())));

    // A later private candidate must reproduce the earlier publication on
    // integration exactly. A conflicting or missing remote read is not absence.
    let merged = &r.adoption.as_ref().unwrap().tested_tree;
    let retained = g(&["commit-tree", merged, "-p", &r.base, "-m", "retained"]);
    let resolution = g(&[
        "commit-tree",
        merged,
        "-p",
        &r.candidate,
        "-p",
        &r.base,
        "-m",
        "resolution",
    ]);
    g(&["branch", "retained", &retained]);
    g(&["branch", "resolution", &resolution]);
    g(&[
        "bundle",
        "create",
        "recheck.bundle",
        "retained",
        "resolution",
    ]);
    let mut retry = Request {
        adoption: None,
        resolution: None,
        recheck: Some(Recheck {
            correction: None,
            published_conflict: None,
            task: "a".into(),
            run: 3,
            published_run: 2,
            published: r.candidate.clone(),
            retained,
            retained_tree: merged.clone(),
        }),
        candidate: resolution,
        tree: merged.clone(),
        ..r.clone()
    };
    let verify = |req: &Request, allowed: &BTreeSet<String>| {
        transport::prepare(work.path(), req, &root.join("recheck.bundle"), allowed)
    };
    verify(&retry, &paths).unwrap();
    assert!(verify(&retry, &BTreeSet::new()).is_err());
    let mut changed = retry.clone();
    changed.recheck.as_mut().unwrap().retained_tree = r.tree.clone();
    assert!(verify(&changed, &paths).is_err());
    changed = retry.clone();
    changed.head = r.base.clone();
    assert!(verify(&changed, &paths).is_err());
    let review=serde_json::to_vec(&json!({
        "delivery_ref":retry.delivery_ref,"service_pin":retry.service_pin,
        "issue":1,"intent":retry.intent,"head":parent,"base":retry.base,
        "candidate":retry.candidate,"tree":retry.tree,"passed":["npm run validate"],
        "log_digest":format!("{:x}",Sha256::digest(b"fixture passed")),
        "review":{"recheck":retry.recheck,"version":retry.version,"reviewer":"fixture","approved":true,"test_log":"fixture passed"}
    })).unwrap();
    retry.evidence = format!("{:x}", Sha256::digest(&review));
    transport::verify_evidence(&review, &retry).unwrap();
    let mut altered = retry.clone();
    altered.recheck.as_mut().unwrap().run = 4;
    assert!(transport::verify_evidence(&review, &altered).is_err());
    let observe_retry = || {
        github::reconciliation_refs(&retry, &p.checks, |path| {
            serde_json::from_slice(&fs::read(root.join(format!("{path}.json"))).ok()?).ok()
        })
    };
    let missing = "git/matching-refs/heads/factory/task-1-3.json";
    assert!(observe_retry().is_none());
    serve(missing, json!([{"ref":"refs/heads/factory/task-1-3"}]));
    assert!(observe_retry().is_none());
    serve(missing, json!([]));
    assert_eq!(observe_retry(), Some((r.candidate.clone(), r.base.clone())));
    tip("factory/issue-1", &retry.candidate);
    serve(
        &format!("git/commits/{}.json", retry.candidate),
        json!({"sha":retry.candidate,"tree":{"sha":retry.tree},"parents":[{"sha":r.candidate},{"sha":r.base}]}),
    );
    assert_eq!(
        observe_retry(),
        Some((retry.candidate.clone(), r.base.clone()))
    );
    tip("factory/issue-1", &r.candidate);
    let Some(exe) = exe else { return };
    tip("factory/task-1-2", &parent);
    commit(json!([{"sha":parent},{"sha":r.base}]));
    let invoke = || {
        Command::new(&exe)
            .current_dir(root)
            .env("PATH", format!("{}:/usr/bin:/bin", root.display()))
            .args(["db", "policy"])
            .arg(manifest_path())
            .arg(env!("CARGO_MANIFEST_DIR"))
            .args(["manual", "-", "request", "bundle", "evidence"])
            .output()
            .unwrap()
    };
    assert!(!invoke().status.success());
    fs::write(root.join("evidence"), &evidence).unwrap();
    assert!(!invoke().status.success());
    tip("factory/task-1-2", &r.candidate);
    assert!(!invoke().status.success());
    commit(json!([{"sha":parent}]));
    assert_eq!(
        Store::open_existing(&root.join("db"), p.clone())
            .unwrap()
            .snapshot()
            .unwrap(),
        initial
    );
    let result = invoke();
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert_eq!(
        serde_json::from_slice::<Claim>(&result.stdout)
            .unwrap()
            .request,
        r
    );
    fs::write(gh, "#!/bin/sh\nexit 1\n").unwrap();
    fs::remove_file(root.join("evidence")).unwrap();
    assert_eq!(invoke().stdout, result.stdout);
    let db = Store::open_existing(&root.join("db"), p).unwrap();
    assert_eq!(db.snapshot().unwrap().issues[&1].head, r.candidate);
    db.verify_replay().unwrap();
}

// The previous worker published both refs, then a retry stopped on a private
// integration-based candidate. Neither run has been accepted.
#[test]
fn retained_recheck_requires_proof_and_a_fresh_code_assignment() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = Store::open(&dir.path().join("factory.db"), policy()).unwrap();
    let mut r = seed(&mut db);
    db.apply(&Envelope {
        at: std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs(),
        id: "recover-clock".into(),
        actor: Actor::Provider,
        command: Command::Recover,
        ..agree(1)
    })
    .unwrap();
    let control = |db: &mut Store, key: Option<&str>| {
        let s = db.snapshot().unwrap();
        db.apply(&Envelope {
            id: format!("resolve-{}", s.version),
            expected: Some(s.version),
            command: Command::Resolve {
                issue: 1,
                key: key.map(str::to_owned),
                reason: "fixture".into(),
            },
            ..agree(1)
        })
        .unwrap();
    };
    control(&mut db, None);
    control(&mut db, Some("a"));
    let (key, _) = db.service_claim().unwrap().unwrap();
    let binding = codex::Binding::new(3, "prior".into(), "turn3".into()).unwrap();
    db.bind(&key, &serde_json::json!(binding).to_string())
        .unwrap();
    for report in [
        binding.started(Model::Luna),
        Report::Blocked("retained".into()),
    ] {
        let version = db.snapshot().unwrap().version;
        db.apply(&Envelope {
            actor: Actor::Provider,
            id: format!("report-{version}"),
            command: Command::Observe { run: 3, report },
            ..agree(1)
        })
        .unwrap();
    }
    let mut remote = Fake {
        tip: "f".repeat(40),
        integration: r.base.clone(),
        pushes: 0,
        lose: true,
    };
    let mut value = serde_json::to_value(&r).unwrap();
    value["recheck"] = serde_json::json!({"task":"a","run":3,"published_run":2,"published":remote.tip,
        "retained":"1".repeat(40),"retained_tree":"2".repeat(40)});
    r = serde_json::from_value(value).expect("retained Code recovery");
    r.version = db.snapshot().unwrap().version;
    assert!(execute(&mut db, &r, &mut remote).is_err());
    db.apply(&Envelope {
        id: "hold".into(),
        expected: Some(r.version),
        command: Command::Hold {
            issue: 1,
            reason: "fixture".into(),
        },
        ..agree(1)
    })
    .unwrap();
    let before = db.snapshot().unwrap();
    r.version = before.version;
    for (field, bad) in [
        ("published_run", serde_json::json!(1)),
        ("run", serde_json::json!(2)),
        ("retained", serde_json::json!("bad")),
    ] {
        let mut value = serde_json::to_value(&r).unwrap();
        value["recheck"][field] = bad;
        let wrong = serde_json::from_value(value).unwrap();
        assert!(execute(&mut db, &wrong, &mut remote).is_err());
    }
    assert_eq!(remote.pushes, 0);
    assert!(execute(&mut db, &r, &mut remote).is_err());
    assert_eq!(remote.pushes, 1);
    let sent = remote.tip.clone();
    remote.tip = "f".repeat(40);
    assert!(execute(&mut db, &r, &mut remote).is_err());
    remote.tip = sent;
    execute(&mut db, &r, &mut remote).unwrap();
    assert_eq!(remote.pushes, 1);
    let held = db.snapshot().unwrap();
    assert_eq!(held.runs, before.runs);
    assert_eq!(held.paused, before.paused);
    assert_eq!(held.issues[&1].tasks, before.issues[&1].tasks);
    assert_eq!(held.issues[&1].head, r.candidate);
    control(&mut db, None);
    let version = db.snapshot().unwrap().version;
    if std::env::var_os("FACTORY_MCP_BIN").is_some() {
        use crate::factory::service::tests::resolve_over_mcp;
        resolve_over_mcp(dir.path(), version, 3, false);
        assert!(db.consume().unwrap());
        resolve_over_mcp(dir.path(), version, 3, true);
    } else {
        db.apply(&Envelope {
            id: "guide".into(),
            expected: Some(version),
            command: Command::RecoverTask {
                issue: 1,
                key: "a".into(),
                run: 3,
                action: Recovery::Guide {
                    rationale: "test the merged tree".into(),
                    options: None,
                },
            },
            ..agree(1)
        })
        .unwrap();
    }
    let s = db.snapshot().unwrap();
    assert_eq!(s.runs[&4].parent, Some(3));
    let [Effect::Launch {
        run: 4,
        issue: 1,
        spec,
        head,
        resume: None,
        ..
    }] = s.pending.values().collect::<Vec<_>>()[..]
    else {
        panic!("expected one fresh assignment")
    };
    assert_eq!(spec.kind, Kind::Code);
    assert_eq!(head, &r.candidate);
    let (launch, _) = db.service_claim().unwrap().unwrap();
    let active = codex::Binding::new(4, "fresh".into(), "turn4".into()).unwrap();
    db.bind(&launch, &serde_json::json!(active).to_string())
        .unwrap();
    for report in [
        active.started(spec.model),
        Report::Blocked("broker unavailable".into()),
    ] {
        db.apply(&Envelope {
            actor: Actor::Provider,
            id: format!("blocked-{}", db.snapshot().unwrap().version),
            command: Command::Observe { run: 4, report },
            ..agree(1)
        })
        .unwrap();
    }
    let blocked = db.snapshot().unwrap();
    assert!(blocked.recheck_parent(Some(4)));
    let mut changed = blocked.clone();
    changed.issues.get_mut(&1).unwrap().head = "e".repeat(40);
    assert!(!changed.recheck_parent(Some(4)));
    let mut changed = blocked.clone();
    changed.runs.get_mut(&4).unwrap().revision += 1;
    assert!(!changed.recheck_parent(Some(4)));
    let version = blocked.version;
    if std::env::var_os("FACTORY_MCP_BIN").is_some() {
        use crate::factory::service::tests::resolve_over_mcp;
        resolve_over_mcp(dir.path(), version, 4, false);
        assert!(db.consume().unwrap());
        resolve_over_mcp(dir.path(), version, 4, true);
    } else {
        control(&mut db, Some("a"));
    }
    let retried = db.snapshot().unwrap();
    assert_eq!(retried.runs[&5].parent, Some(4));
    assert!(matches!(
        retried.pending.values().collect::<Vec<_>>()[..],
        [Effect::Launch {
            run: 5,
            issue: 1,
            resume: None,
            ..
        }]
    ));
    assert!(retried.recheck_parent(retried.runs[&5].parent));
    db.verify_replay().unwrap();
}

#[test]
fn conflict_proposal_replays_lost_host_response_and_keeps_review_required() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db");
    let mut db = Store::open(&path, policy()).unwrap();
    let mut r = seed(&mut db);
    runtime::recover(&mut db, 1).unwrap();
    let apply = |db: &mut Store, actor, command| {
        let version = db.snapshot().unwrap().version;
        db.apply(&Envelope {
            actor,
            command,
            expected: Some(version),
            id: format!("proposal{version}"),
            at: 1,
            ..agree(1)
        })
        .unwrap();
    };
    let resolve = |key| Command::Resolve {
        issue: 1,
        key,
        reason: "Read-only recovery assessment v1".into(),
    };
    apply(&mut db, Actor::Dot, resolve(Some("a".into())));
    apply(&mut db, Actor::Dot, resolve(None));
    let stop = |db: &mut Store, n, reason: &str| {
        let (key, _) = db.service_claim().unwrap().unwrap();
        let b = codex::Binding::new(n, format!("thread{n}"), "turn".into()).unwrap();
        db.bind(&key, &serde_json::json!(b).to_string()).unwrap();
        apply(
            db,
            Actor::Provider,
            Command::Observe {
                run: n,
                report: b.started(Model::Luna),
            },
        );
        apply(
            db,
            Actor::Provider,
            Command::Observe {
                run: n,
                report: Report::Blocked(reason.into()),
            },
        );
    };
    stop(&mut db, 3, "Recovery assessment needs attention");
    let s = db.snapshot().unwrap();
    let x = Resolution {
        intermediate: None,
        verification_method: Some("Use a fixed calendar and real UI taps.".into()),
        tip: r.head.clone(),
        base: r.base.clone(),
        prior: None,
    };
    let pick =
        |s: &Snapshot| service::conflict::choose(&policy(), s, 1, true, |_, _, _| Some(x.clone()));
    let mut held = s.clone();
    held.paused.insert(1);
    assert!(pick(&held).is_none());
    assert!(service::conflict::choose(&policy(), &s, 1, false, |_, _, _| panic!()).is_none());
    assert!(service::conflict::ancestor(&s, &s.runs[&3], 2));
    assert!(!service::conflict::ancestor(&s, &s.runs[&3], 1));
    let mut downstream = s.clone();
    let i = downstream.issues.get_mut(&1).unwrap();
    let mut task = i.tasks.remove("review").unwrap();
    task.spec.kind = Kind::Integration;
    task.last = Some(3);
    task.status = i.tasks["a"].status.clone();
    i.tasks.insert("review".into(), task);
    let code = i.tasks.get_mut("a").unwrap();
    code.last = Some(2);
    code.status = Status::Satisfied(2);
    downstream.runs.get_mut(&3).unwrap().key = "review".into();
    assert!(matches!(
        pick(&downstream).unwrap().command,
        Command::Feedback { .. }
    ));
    db.apply(&pick(&s).unwrap()).unwrap();
    let assigned = db.snapshot().unwrap();
    let mut prompt = serde_json::json!({"scope":"old","repair":"old"});
    service::conflict::configure(&assigned, &assigned.runs[&4], &mut prompt, &x, |_| panic!());
    assert!(prompt["feedback"]
        .as_str()
        .unwrap()
        .contains("Never push the issue branch"));
    assert!(prompt["scope"].is_null() && prompt["repair"].is_null());
    assert_eq!(prompt["allowed_paths"], serde_json::json!(["src"]));
    assert_eq!(
        prompt["conflict"]["verification_method"],
        "Use a fixed calendar and real UI taps."
    );
    let mut legacy = serde_json::to_value(&x).unwrap();
    legacy
        .as_object_mut()
        .unwrap()
        .remove("verification_method");
    let plain: Resolution = serde_json::from_value(legacy.clone()).unwrap();
    assert_eq!(serde_json::to_value(&plain).unwrap(), legacy);
    assert!(plain.verification_method.is_none());
    for text in ["".to_owned(), "x".repeat(2049)] {
        let mut wrong = assigned.clone();
        let mut changed = x.clone();
        changed.verification_method = Some(text);
        wrong.feedback.insert(
            3,
            format!(
                "Conflict proposal v1\n{}",
                serde_json::to_string(&changed).unwrap()
            ),
        );
        assert!(service::conflict::target(&wrong, &wrong.runs[&4]).is_none());
    }
    stop(&mut db, 4, "proposed");
    let stopped = db.snapshot().unwrap();
    assert!(pick(&stopped).is_none());
    let allowed = |n, q: &str| service::conflict::eligible_report(&stopped, &stopped.runs[&n], q);
    assert!(allowed(3, "Assessment requires review: conflict"));
    assert!(allowed(4, &format!("INTEGRATION_MOVED {}", x.base)));
    assert!(!allowed(4, &format!("INTEGRATION_MOVED {}", x.tip)));
    let notes = "Dismiss must clear the timer. After dismissal relaunch and check Ready.";
    let handoff = format!("INTEGRATION_MOVED {} NOTES {notes}", x.base);
    assert!(allowed(4, &handoff));
    for invalid in ["".to_owned(), " ".into(), "x".repeat(2049), "a\nb".into()] {
        assert!(!allowed(
            4,
            &format!("INTEGRATION_MOVED {} NOTES {invalid}", x.base)
        ));
    }
    assert!(!allowed(
        4,
        &format!("INTEGRATION_MOVED {} NOTES {notes}", x.tip)
    ));
    assert!(!allowed(4, &format!("INTEGRATION_MOVED {} extra", x.base)));
    assert!(!allowed(4, "unclear intent"));
    assert!(!allowed(4, "Provider safety flag"));
    assert!(allowed(
        4,
        &format!(
            "RESOLUTION {} {} {} {}",
            x.base,
            r.tree,
            "a".repeat(64),
            r.candidate
        )
    ));
    assert!(!allowed(
        4,
        &format!(
            "RESOLUTION {} {} {} {}",
            x.base,
            r.tree,
            "z".repeat(64),
            r.candidate
        )
    ));
    let again = |s: &Snapshot, next: Resolution| {
        service::conflict::choose(&policy(), s, 1, true, |_, _, _| Some(next.clone()))
    };
    let moved = Resolution {
        base: "f".repeat(40),
        ..x.clone()
    };
    assert_ne!(moved.base, x.base);
    let retry = again(
        &stopped,
        Resolution {
            intermediate: None,
            verification_method: None,
            ..moved.clone()
        },
    )
    .expect("changed integration must reopen QA");
    let fresh = decide(&stopped, &retry, &policy()).unwrap().state;
    assert_eq!(
        service::conflict::target(&fresh, &fresh.runs[&5]),
        Some(moved.clone())
    );
    assert_eq!(fresh.runs[&5].parent, Some(4));
    let render = |next: &Resolution, q: Option<String>| {
        let mut p = serde_json::json!({});
        service::conflict::configure(&fresh, &fresh.runs[&5], &mut p, next, |n| {
            assert_eq!(n, 4);
            q
        });
        p
    };
    // Controller restart between successful launch and the first QA result.
    // A normal blocker on the same base remains stopped.
    let mut lost = stopped.clone();
    lost.issues
        .get_mut(&1)
        .unwrap()
        .tasks
        .get_mut("a")
        .unwrap()
        .status = Status::Blocked("Factory simulator lease lost before publication".into());
    assert!(pick(&stopped).is_none());
    assert!(service::conflict::choose(&policy(), &lost, 1, false, |_, _, _| panic!()).is_none());
    let restart = pick(&lost).expect("confirmed lost lease gets one fresh assignment");
    let resumed = decide(&lost, &restart, &policy()).unwrap().state;
    assert_eq!(resumed.runs[&5].parent, Some(4));
    assert_eq!(
        service::conflict::target(&resumed, &resumed.runs[&5]),
        Some(x.clone())
    );
    let question = format!("VM_LOST {} NOTES {notes}", x.base);
    let mut prompt = serde_json::json!({});
    service::conflict::configure(&resumed, &resumed.runs[&5], &mut prompt, &x, |n| {
        assert_eq!(n, 4);
        Some(question.clone())
    });
    assert_eq!(prompt["conflict"]["previous_observations"], notes);
    assert!(prompt["conflict"]["evidence"].is_null());
    assert!(again(&lost, moved.clone()).is_none());
    let mut repeated = lost.clone();
    repeated.runs.insert(5, lost.runs[&4].clone());
    assert!(pick(&repeated).is_none());
    let mut third = lost.clone();
    for n in [5, 6] {
        let mut old = lost.runs[&4].clone();
        old.parent = Some(n + 10);
        let prior = Resolution {
            base: format!("{n:040x}"),
            ..x.clone()
        };
        third.runs.insert(n, old);
        third.feedback.insert(
            n + 10,
            format!(
                "Conflict proposal v1\n{}",
                serde_json::to_string(&prior).unwrap()
            ),
        );
    }
    assert!(pick(&third).is_some());
    third.runs.insert(7, lost.runs[&4].clone());
    assert!(pick(&third).is_none());
    let guided = render(&moved, Some(handoff.clone()));
    assert_eq!(guided["conflict"]["previous_observations"], notes);
    assert_eq!(
        guided["conflict"]["verification_method"],
        "Use a fixed calendar and real UI taps."
    );
    assert_eq!(guided["allowed_paths"], serde_json::json!(["src"]));
    assert!(render(&moved, None)["conflict"]["previous_observations"].is_null());
    assert!(
        render(&moved, Some("unrelated".into()))["conflict"]["previous_observations"].is_null()
    );
    for wrong in [
        x.clone(),
        Resolution {
            tip: "e".repeat(40),
            ..moved.clone()
        },
        Resolution {
            prior: Some(99),
            ..moved.clone()
        },
    ] {
        assert!(
            render(&wrong, Some(handoff.clone()))["conflict"]["previous_observations"].is_null()
        );
    }
    assert!(again(
        &stopped,
        Resolution {
            tip: "e".repeat(40),
            ..moved.clone()
        }
    )
    .is_none());
    let mut exhausted = stopped.clone();
    for n in [5, 6] {
        exhausted.runs.insert(n, stopped.runs[&4].clone());
    }
    assert!(again(&exhausted, moved).is_none());
    apply(
        &mut db,
        Actor::Dot,
        Command::Hold {
            issue: 1,
            reason: "conflict".into(),
        },
    );
    r.resolution = Some(Proposal {
        run: 4,
        target: x,
        log: "f".repeat(64),
    });
    r.version = db.snapshot().unwrap().version;
    let mut remote = Fake {
        tip: r.head.clone(),
        // The adapter has verified a descendant of the tested base.
        integration: "9".repeat(40),
        pushes: 0,
        lose: true,
    };
    let mut removed = r.clone();
    removed
        .resolution
        .as_mut()
        .unwrap()
        .target
        .verification_method = None;
    assert!(execute(&mut db, &removed, &mut remote).is_err());
    let mut forged = r.clone();
    forged.resolution.as_mut().unwrap().target.tip = "f".repeat(40);
    assert!(execute(&mut db, &forged, &mut remote).is_err());
    assert_eq!(remote.pushes, 0);
    assert_eq!(
        execute(&mut db, &r, &mut remote).unwrap_err(),
        "connection lost"
    );
    assert_eq!(
        execute(&mut db, &r, &mut remote).unwrap().observed_base,
        Some("9".repeat(40))
    );
    assert_eq!(remote.pushes, 1);
    let after = db.snapshot().unwrap();
    assert_eq!(after.issues[&1].head, r.candidate);
    assert_eq!(after.issues[&1].tasks["a"].status, Status::Satisfied(4));
    assert_eq!(after.issues[&1].tasks["review"].status, Status::Waiting);
    assert!(after.paused.contains(&1));
    apply(&mut db, Actor::Dot, resolve(None));
    let after = db.snapshot().unwrap();
    assert!(matches!(
        after.issues[&1].tasks["review"].status,
        Status::Assigned(_)
    ));
    db.verify_replay().unwrap();
}

#[test]
fn revision_carry_is_an_exact_new_owner_decision_and_stopped_lineage() {
    let dir=tempfile::tempdir().unwrap();
    let mut db = Store::open(&dir.path().join("carry.db"), policy()).unwrap();
    let mut req=seed(&mut db);
    let mut state=db.snapshot().unwrap();
    state.strict_priority=true;
    let issue=state.issues.get_mut(&1).unwrap();
    issue.revision=2;
    issue.pr=Some("17".into());
    let mut task=issue.tasks.remove("a").unwrap();
    task.spec.key="contract-revision".into();
    task.spec.paths=BTreeSet::from([CARRY_CONTRACT.into()]);
    task.last=Some(3);
    issue.tasks.values_mut().for_each(|t|t.status=Status::Waiting);
    issue.tasks.insert("contract-revision".into(),task);
    let prior=state.runs.get_mut(&2).unwrap();
    prior.key="contract-revision".into();
    prior.revision=2;
    let mut latest=prior.clone();
    latest.parent=Some(2);
    latest.session=Some(serde_json::to_string(&codex::Binding::new(3,"thread3".into(),"turn3".into()).unwrap()).unwrap());
    state.runs.insert(3,latest);
    req.pr=Some("17".into());
    let carry=RevisionCarry{task:"contract-revision".into(),run:3,published_run:2,published:"f".repeat(40),
        previous_graph:"a".repeat(64),verified:BTreeMap::from([("old".into(),VerifiedRevisionProof{run:1,head:req.head.clone(),lineage:vec![]})]),project_blob:"b".repeat(40),previous_revision:1,owner_decision:"fixture-owner-carry".into(),
        conflicts:BTreeSet::from([CARRY_CONTRACT.into(),CARRY_PROJECT.into()])};
    req.revision_carry=Some(carry.clone());
    assert!(req.validate_revision_carry(&state,&carry).is_ok());
    let mut bad=carry.clone();
    bad.conflicts.insert("ios/BradOS/BradOS/App/Foo.swift".into());
    assert!(req.validate_revision_carry(&state,&bad).is_err());
    let mut bad=carry.clone();bad.previous_revision=0;
    assert!(req.validate_revision_carry(&state,&bad).is_err());
    let mut bad=carry.clone();bad.owner_decision=String::new();
    assert!(req.validate_revision_carry(&state,&bad).is_err());
    let mut copy=req.clone();copy.id="other".into();
    state.reconciliations.insert(copy.id.clone(),Claim{request:copy,observed_base:None});
    assert!(req.validate_revision_carry(&state,&carry).is_err());
    assert!(state.consumed(&carry.owner_decision));
    let mut reused=agree(9);
    if let Command::Agree{decision,..}=&mut reused.command {*decision=carry.owner_decision.clone();}
    assert!(decide(&state,&reused,&policy()).is_err());
}


#[test]
fn retained_revision_requires_checked_history_and_does_not_credit_blocked_code() {
    let dir=tempfile::tempdir().unwrap();
    let mut db=Store::open(&dir.path().join("history.db"),policy()).unwrap();
    let req=seed(&mut db);
    let current=db.snapshot().unwrap();
    let revision=current.issues[&req.issue].revision;
    let (prior,satisfied)=db.retained_revision(req.issue,revision).unwrap();
    assert_eq!(prior,current.issues[&req.issue]);
    assert!(!satisfied.contains_key("a"));
    assert!(db.retained_revision(req.issue,revision+1).is_err());
    assert!(db.retained_revision(req.issue+1,revision).is_err());
}

#[test]
fn revision_carry_journal_requires_retained_lineage_and_preserves_fresh_qa() {
    let dir=tempfile::tempdir().unwrap();
    let mut policy=policy();
    policy.paths.extend([CARRY_CONTRACT.into(),CARRY_PROJECT.into()]);
    let mut db=Store::open(&dir.path().join("carry-journal.db"),policy.clone()).unwrap();
    let agents=agents::Agents::load(&manifest_path()).unwrap();
    let (_,pin)=deployment(&agents).pins().unwrap();
    db.service_init(&pin).unwrap();
    db.apply(&Envelope{source:"runtime".into(),id:"priority-recover/fixture".into(),
      actor:Actor::Provider,expected:Some(db.snapshot().unwrap().version),at:0,schema:1,command:Command::Recover}).unwrap();
    let mut agreement=agree(1);
    if let Command::Agree {head,..}=&mut agreement.command {*head="a".repeat(40);}
    db.apply(&agreement).unwrap();
    let send=|db:&mut Store,actor,command| {
        let version=db.snapshot().unwrap().version;
        db.apply(&Envelope{source:"carry-fixture".into(),id:format!("step-{version}"),actor,expected:Some(version),at:0,schema:1,command}).unwrap();
    };
    db.service_claim().unwrap().unwrap();
    let mut original=plan();
    original.tasks[0].paths=BTreeSet::from([CARRY_PROJECT.into()]);
    send(&mut db,Actor::Provider,Command::Observe{run:1,report:Report::Plan(original)});
    let start=|db:&mut Store, id:u64| {
        let (key,_)=db.service_claim().unwrap().unwrap();
        let binding=codex::Binding::new(id,format!("thread{id}"),format!("turn{id}")).unwrap();
        db.bind(&key,&serde_json::to_string(&binding).unwrap()).unwrap();
        send(db,Actor::Provider,Command::Observe{run:id,report:binding.started(Model::Luna)});
    };
    start(&mut db,2);
    send(&mut db,Actor::Provider,Command::Observe{run:2,report:Report::Submitted});
    for result in [Receipt::Verified{candidate:Some("b".repeat(40))},Receipt::Published("b".repeat(40)),Receipt::PullRequest("17".into())] {
        let (key,_)=db.claim().unwrap().unwrap();
        send(&mut db,Actor::Provider,Command::Receipt{key,result});
    }
    let before=db.snapshot().unwrap();
    let previous_graph=before.issues[&1].graph.clone().unwrap();
    let revision=before.issues[&1].revision;
    let (_,verified)=db.retained_revision(1,revision).unwrap();
    assert_eq!(verified["a"].run,2);
    assert_eq!(verified["a"].head,"b".repeat(40));
    send(&mut db,Actor::Provider,Command::Feedback{issue:1,key:"a".into(),reason:"invalidated test".into()});
    let draining=db.snapshot().unwrap().issues[&1].tasks["a"].last.unwrap();
    start(&mut db,draining);
    send(&mut db,Actor::Dot,Command::Hold{issue:1,reason:"carry fixture".into()});
    db.service_claim().unwrap().unwrap(); // send cancellation
    send(&mut db,Actor::Provider,Command::Observe{run:draining,report:Report::Cancelled});
    assert!(db.retained_revision(1,revision).unwrap().1.is_empty());
    // A recorded ordinary host reconciliation carries the actual previous
    // publication forward, while an invalidated status alone has no authority.
    let current=db.snapshot().unwrap();
    let old=Request{revision_carry:None,resolution:None,recheck:None,adoption:None,
        delivery_ref:DELIVERY_REF.into(),service_pin:pin.clone(),id:"carry-old".into(),project:current.project.clone(),
        issue:1,version:current.version,intent:current.issues[&1].digest.clone(),pr:Some("17".into()),
        head:"b".repeat(40),base:"c".repeat(40),candidate:"d".repeat(40),tree:"e".repeat(40),evidence:"f".repeat(64)};
    let mut old_remote=Fake{tip:old.head.clone(),integration:old.base.clone(),pushes:0,lose:false};
    execute(&mut db,&old,&mut old_remote).unwrap();
    let (_,verified)=db.retained_revision(1,revision).unwrap();
    assert_eq!(verified["a"].head,"b".repeat(40));
    assert_eq!(verified["a"].lineage,vec![("d".repeat(40),Some("c".repeat(40)))]);
    let mut revised=plan();
    revised.tasks[0].key="contract-revision".into();
    revised.tasks[0].paths=BTreeSet::from([CARRY_CONTRACT.into()]);
    send(&mut db,Actor::Dot,Command::Revise{issue:1,plan:revised});
    let current=db.snapshot().unwrap();
    let published_run=current.issues[&1].tasks["contract-revision"].last.unwrap();
    start(&mut db,published_run);
    send(&mut db,Actor::Provider,Command::Observe{run:published_run,report:Report::Blocked("retained publication".into())});
    send(&mut db,Actor::Dot,Command::Resolve{issue:1,key:Some("contract-revision".into()),reason:"assess".into()});
    let run=db.snapshot().unwrap().issues[&1].tasks["contract-revision"].last.unwrap();
    start(&mut db,run);
    send(&mut db,Actor::Provider,Command::Observe{run,report:Report::Blocked("review".into())});
    send(&mut db,Actor::Dot,Command::Hold{issue:1,reason:"approved mechanical carry".into()});
    let before=db.snapshot().unwrap();
    let req=Request{revision_carry:Some(RevisionCarry{task:"contract-revision".into(),run,published_run,published:"1".repeat(40),
        previous_graph,verified,project_blob:"2".repeat(40),previous_revision:revision,owner_decision:"unique-carry".into(),
        conflicts:BTreeSet::from([CARRY_CONTRACT.into(),CARRY_PROJECT.into()])}),resolution:None,recheck:None,adoption:None,
        delivery_ref:DELIVERY_REF.into(),service_pin:pin,id:"carry-final".into(),project:before.project.clone(),
        issue:1,version:before.version,intent:before.issues[&1].digest.clone(),pr:Some("17".into()),
        head:"d".repeat(40),base:"3".repeat(40),candidate:"4".repeat(40),tree:"5".repeat(40),evidence:"6".repeat(64)};
    let mut remote=Fake{tip:"1".repeat(40),integration:req.base.clone(),pushes:0,lose:true};
    assert_eq!(execute(&mut db,&req,&mut remote).unwrap_err(),"connection lost");
    let sent=remote.tip.clone();
    remote.tip="1".repeat(40);
    assert!(execute(&mut db,&req,&mut remote).is_err());
    assert_eq!(remote.pushes,1);
    remote.tip=sent;
    execute(&mut db,&req,&mut remote).unwrap();
    let held=db.snapshot().unwrap();
    assert_eq!(held.issues[&1].head,req.candidate);
    assert_eq!(held.issues[&1].tasks,before.issues[&1].tasks);
    assert!(held.paused.contains(&1));
    assert_eq!(held.issues[&1].pr,Some("17".into()));
    let mut reused=agree(9);
    if let Command::Agree{decision,..}=&mut reused.command {*decision="unique-carry".into();}
    assert!(db.apply(&reused).is_err());
    let mut changed=intent();changed.outcome.push_str(" revised");
    assert!(db.apply(&Envelope{source:"carry-fixture".into(),id:"reused-amend".into(),actor:Actor::Dot,
        expected:Some(db.snapshot().unwrap().version),at:0,schema:1,command:Command::Amend {
          issue:1,digest:hash(&changed),intent:changed,decision:"unique-carry".into()
        }}).is_err());
    // Exact same receipt replays, but no second publication may occur.
    execute(&mut db,&req,&mut remote).unwrap();
    assert_eq!(remote.pushes,1);
    send(&mut db,Actor::Dot,Command::Resolve{issue:1,key:None,reason:"release verified carry".into()});
    send(&mut db,Actor::Dot,Command::RecoverTask{issue:1,key:"contract-revision".into(),run,
        action:Recovery::Guide{rationale:"fresh exact tree QA".into(),options:None}});
    let after=db.snapshot().unwrap();
    assert!(after.pending.values().any(|e|matches!(e,Effect::Launch{head,resume:None,..} if head==&req.candidate)));
    assert!(after.pending.values().all(|e|!matches!(e,Effect::Launch{head,..} if head==&"1".repeat(40))));
    // The recheck publisher may report fresh QA without editing any source.
    let mut live = after.clone();
    live.project = "brados-live".into();
    let writer = live.issues[&1].tasks["contract-revision"].last.unwrap();
    let sha = "7".repeat(40);
    let diff = serde_json::json!({"sha":sha,"files":[],"commit":{"tree":{"sha":req.tree},
        "message":format!("QA-Tree: {}\nQA-Tests: passed\nQA-Review: reviewed\nQA-UI: passed",req.tree)}});
    let publish = |s:&Snapshot,d:&serde_json::Value|github::test_publication(s,&policy,d,writer,&sha);
    assert_eq!(publish(&live,&diff),Some(Receipt::Published(sha.clone())));
    let mut bad=diff.clone();
    bad["commit"]["tree"]["sha"]=serde_json::json!("8".repeat(40));
    assert!(matches!(publish(&live,&bad),Some(Receipt::Failed(_))));
    let x=Resolution{tip:sha.clone(),prior:Some(writer),base:"9".repeat(40),intermediate:None,
        verification_method:Some("verify fresh".into())};
    let refs=|tip:&str,tree:&str,extra:bool|github::carry_refs(&req,&x,writer+1,true,|path|{
        use serde_json::json;
        if path.ends_with("/integration") {return Some(json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":x.base}}));}
        if path.ends_with("/issue-1") {return Some(json!({"ref":"refs/heads/factory/issue-1","object":{"type":"commit","sha":x.tip}}));}
        if path.contains("matching-refs") {return Some(if extra {json!([{}])}else{json!([])});}
        if path.contains("git/commits/") {return Some(json!({"sha":sha,"tree":{"sha":tree},
            "message":diff["commit"]["message"],"parents":[{"sha":req.candidate}]}));}
        Some(json!({"ref":format!("refs/heads/factory/task-1-{writer}"),"object":{"type":"commit","sha":tip}}))
    });
    assert_eq!(refs(&sha,&req.tree,false),Some(()));
    assert_eq!(refs(&req.head,&req.tree,false),None);
    assert_eq!(refs(&sha,&req.head,false),None);
    assert_eq!(refs(&sha,&req.tree,true),None);
    live.reconciliations.get_mut(&req.id).unwrap().observed_base=None;
    assert!(matches!(publish(&live,&diff),Some(Receipt::Failed(_))));
    start(&mut db,writer);
    send(&mut db,Actor::Provider,Command::Observe{run:writer,report:Report::Submitted});
    for result in [Receipt::Verified{candidate:Some(sha.clone())},Receipt::Failed(carried::DENIED.into())] {
        let (key,_)=db.claim().unwrap().unwrap();
        let version=db.snapshot().unwrap().version;
        db.apply(&Envelope{source:"factory-service".into(),id:format!("receipt-{version}"),actor:Actor::Provider,
            expected:Some(version),at:0,schema:1,command:Command::Receipt{key,result}}).unwrap();
    }
    let stopped=db.snapshot().unwrap().issues[&1].tasks["contract-revision"].last.unwrap();
    start(&mut db,stopped);
    send(&mut db,Actor::Provider,Command::Observe{run:stopped,report:Report::Blocked("no source diff".into())});
    exercise_carried_proposal(&mut db,&req,writer,sha,"9".repeat(40));
    db.verify_replay().unwrap();
}

#[test]
fn tooling_proposal_keeps_only_the_exact_historical_check_and_requires_review() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = Store::open(&dir.path().join("db"), policy()).unwrap();
    let mut r = seed(&mut db);
    let mut s = db.snapshot().unwrap();
    s.strict_priority = true;
    let i = s.issues.get_mut(&1).unwrap();
    let mut check = i.tasks["a"].clone();
    check.status = Status::Satisfied(2);
    check.spec.kind = Kind::Check;
    check.spec.key = "hosted-baseline".into();
    check.spec.paths.clear();
    i.tasks.insert(check.spec.key.clone(), check);
    let writer = i.tasks.get_mut("a").unwrap();
    writer.spec.paths = BTreeSet::from(["tools/dev-cli/examples/verify_factory.rs".into()]);
    writer.spec.deps.insert("hosted-baseline".into());
    writer.last = Some(4);
    let mut gate = i.tasks["review"].clone();
    gate.spec.key = "integration".into();
    gate.spec.kind = Kind::Integration;
    gate.spec.review = None;
    gate.spec.deps.insert("review".into());
    i.tasks.insert(gate.spec.key.clone(), gate);
    let mut worker = s.runs[&2].clone();
    let check = s.runs.get_mut(&2).unwrap();
    check.key = "hosted-baseline".into();
    check.phase = RunPhase::Stopped("Submitted".into());
    worker.deps.insert("hosted-baseline".into(), 2);
    for n in [3, 4] {
        worker.session = Some(
            serde_json::to_string(
                &codex::Binding::new(n, format!("thread{n}"), "turn".into()).unwrap(),
            )
            .unwrap(),
        );
        s.runs.insert(n, worker.clone());
        worker.parent = Some(n);
    }
    let target = Resolution {
        tip: r.head.clone(),
        base: r.base.clone(),
        prior: None,
        intermediate: None,
        verification_method: Some(
            "Verify retained change against the recorded hosted baseline.".into(),
        ),
    };
    s.feedback.insert(3, service::conflict::feedback(&target));
    r.resolution = Some(Proposal {
        target,
        run: 4,
        log: "a".repeat(64),
    });
    r.validate(&s).unwrap();
    for bad in [
        "revision",
        "check",
        "dependency",
        "writer",
        "scope",
        "review",
        "pending",
        "lineage",
        "held",
        "second",
    ] {
        let mut wrong = s.clone();
        let i = wrong.issues.get_mut(&1).unwrap();
        match bad {
            "revision" => wrong.runs.get_mut(&2).unwrap().revision += 1,
            "check" => i.tasks.get_mut("hosted-baseline").unwrap().spec.kind = Kind::Review,
            "dependency" => wrong.runs.get_mut(&4).unwrap().deps.clear(),
            "writer" => i
                .tasks
                .get_mut("a")
                .unwrap()
                .spec
                .paths
                .insert("ios".into())
                .then_some(())
                .unwrap(),
            "scope" => i
                .tasks
                .get_mut("hosted-baseline")
                .unwrap()
                .spec
                .paths
                .insert("src".into())
                .then_some(())
                .unwrap(),
            "review" => i.tasks.get_mut("review").unwrap().spec.review = None,
            "pending" => {
                wrong.attention.insert(2);
            }
            "lineage" => wrong.runs.get_mut(&3).unwrap().revision += 1,
            "held" => wrong.paused.clear(),
            _ => {
                i.tasks.insert("another".into(), i.tasks["a"].clone());
            }
        }
        assert!(r.validate(&wrong).is_err(), "{bad}");
    }
    let claim = decide(&s, &r.envelope(None, &s), &policy()).unwrap().state;
    let after = decide(&claim, &r.envelope(Some(r.base.clone()), &claim), &policy())
        .unwrap()
        .state;
    let tasks = &after.issues[&1].tasks;
    assert_eq!(
        tasks["hosted-baseline"],
        s.issues[&1].tasks["hosted-baseline"]
    );
    assert_eq!(tasks["a"].status, Status::Satisfied(4));
    assert_eq!(tasks["review"].status, Status::Waiting);
    assert_eq!(tasks["integration"].status, Status::Waiting);
    assert!(after.paused.contains(&1));
}

#[test]
fn baseline_recheck_requires_retired_bindings_foreman_and_unpublished_attempts() {
    use serde_json::json;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db");
    let mut p = policy();
    p.paths.insert("tools".into());
    let mut db = Store::open(&path, p).unwrap();
    let head = "a".repeat(40);
    let pin = "b".repeat(64);
    db.service_init(&pin).unwrap();
    let mut first = agree(1);
    if let Command::Agree { head: h, .. } = &mut first.command {
        *h = head.clone();
    }
    db.apply(&first).unwrap();
    db.service_claim().unwrap().unwrap();
    runtime::recover(&mut db, 1).unwrap();
    let apply = |db: &mut Store, actor, command| {
        let s = db.snapshot().unwrap();
        db.apply(&Envelope {
            source: if actor == Actor::Dot {
                "foreman-mcp"
            } else {
                "factory-service"
            }
            .into(),
            id: format!("fixture-{}", s.version),
            actor,
            expected: Some(s.version),
            at: s.now,
            schema: 1,
            command,
        })
        .unwrap();
    };
    let path_name = "tools/dev-cli/examples/verify_factory.rs";
    let graph = tooling_plan(path_name);
    apply(
        &mut db,
        Actor::Provider,
        Command::Observe {
            run: 1,
            report: Report::Plan(graph),
        },
    );
    let target = Resolution {
        tip: head.clone(),
        base: "c".repeat(40),
        prior: None,
        intermediate: None,
        verification_method: Some("Verify both histories against the historical baseline.".into()),
    };
    for n in 2..=5 {
        let (key, _) = db.service_claim().unwrap().unwrap();
        let binding = codex::Binding::new(n, format!("thread{n}"), "turn".into()).unwrap();
        db.bind(&key, &serde_json::to_string(&binding).unwrap())
            .unwrap();
        apply(
            &mut db,
            Actor::Provider,
            Command::Observe {
                run: n,
                report: binding.started(Model::Luna),
            },
        );
        if n == 2 {
            db.save_report(n, &head, "historical timing sample", false)
                .unwrap();
            apply(
                &mut db,
                Actor::Provider,
                Command::Observe {
                    run: n,
                    report: Report::Submitted,
                },
            );
            let (key, _) = db.claim().unwrap().unwrap();
            apply(
                &mut db,
                Actor::Provider,
                Command::Receipt {
                    key,
                    result: Receipt::Verified { candidate: None },
                },
            );
            continue;
        }
        if n == 5 {
            let s = db.snapshot().unwrap();
            for bad in ["", "scope", "moved", "published", "missing"] {
                let fetch = |p: &str| {
                    if p.contains("matching-refs") {
                        return match bad {
                            "missing" => None,
                            "published" => Some(json!([{}])),
                            _ => Some(json!([])),
                        };
                    }
                    if p.contains("compare/") {
                        return Some(
                            json!({"status":"diverged","merge_base_commit":{"sha":"e".repeat(40)},"files":[{"filename":if bad=="scope"{"other"}else{path_name}}]}),
                        );
                    }
                    if p.contains("pulls?") {
                        return Some(json!([]));
                    }
                    let name = p.split_once("git/ref/heads/")?.1;
                    Some(
                        json!({"ref":format!("refs/heads/{name}"),"object":{"type":"commit","sha":if name=="integration"&&bad!="moved"{&target.base}else{&head}}}),
                    )
                };
                assert_eq!(
                    baseline::preflight(&s, n, &target, fetch).is_some(),
                    bad.is_empty()
                );
            }
        }
        apply(
            &mut db,
            Actor::Provider,
            Command::Observe {
                run: n,
                report: Report::Blocked("refresh".into()),
            },
        );
        if n < 5 {
            apply(
                &mut db,
                Actor::Dot,
                Command::RecoverTask {
                    issue: 1,
                    key: "a".into(),
                    run: n,
                    action: Recovery::Guide {
                        rationale: if n == 3 {
                            "Retry with renewed grant".into()
                        } else {
                            service::conflict::feedback(&target)
                        },
                        options: None,
                    },
                },
            );
        }
    }
    apply(
        &mut db,
        Actor::Dot,
        Command::Hold {
            issue: 1,
            reason: "check".into(),
        },
    );
    let s = db.snapshot().unwrap();
    let r = Request {
        project: s.project.clone(),
        version: s.version,
        id: "test".into(),
        issue: 1,
        delivery_ref: DELIVERY_REF.into(),
        service_pin: pin,
        intent: s.issues[&1].digest.clone(),
        pr: None,
        head,
        base: target.base.clone(),
        candidate: "e".repeat(40),
        tree: "f".repeat(40),
        evidence: "a".repeat(64),
        resolution: Some(Proposal {
            target,
            run: 5,
            log: "d".repeat(64),
        }),
        adoption: None,
        recheck: None,
        revision_carry: None,
    };
    let mut conn = rusqlite::Connection::open(&path).unwrap();
    for sql in [
        "DELETE FROM service_reports",
        "UPDATE inbox SET source='other' WHERE source='foreman-mcp'",
        "DELETE FROM service_bindings",
    ] {
        let tx = conn.transaction().unwrap();
        assert!(tx.execute(sql, []).unwrap() > 0);
        assert!(baseline::provenance(&tx, &s, &r, r.resolution.as_ref().unwrap()).is_err());
        tx.rollback().unwrap();
    }
    let claim = db.ingest(&r.envelope(None, &s)).unwrap().state;
    let receipt = r.envelope(Some(r.base.clone()), &claim);
    let after = db.ingest(&receipt).unwrap().state;
    assert_eq!(db.ingest(&receipt).unwrap().state, after);
    apply(
        &mut db,
        Actor::Dot,
        Command::Resolve {
            issue: 1,
            key: None,
            reason: "release".into(),
        },
    );
    let next = db.snapshot().unwrap();
    assert_eq!(next.issues[&1].tasks["review"].status, Status::Assigned(6));
    assert_eq!(next.issues[&1].tasks["integration"].status, Status::Waiting);
    db.verify_replay().unwrap();
}

#[path = "carried_tests.rs"]
mod carried_tests;
use carried_tests::exercise_carried_proposal;

fn tooling_plan(path_name: &str) -> Plan {
    let mut graph = plan();
    graph.tasks[0].paths = BTreeSet::from([path_name.into()]);
    graph.tasks[0].deps.insert(baseline::KEY.into());
    graph.tasks.push(Spec {
        key: baseline::KEY.into(),
        kind: Kind::Check,
        paths: BTreeSet::new(),
        ..spec()
    });
    graph.tasks.push(Spec {
        key: "review".into(),
        kind: Kind::Review,
        paths: BTreeSet::new(),
        deps: BTreeSet::from(["a".into()]),
        review: Some("a".into()),
        ..spec()
    });
    graph.tasks.push(Spec {
        key: "integration".into(),
        kind: Kind::Integration,
        paths: BTreeSet::new(),
        deps: BTreeSet::from(["a".into(), "review".into()]),
        ..spec()
    });
    graph
}

#[path = "published_tests.rs"]
mod published_tests;

#[test]
fn rejected_publication_remains_blocked_until_fresh_qa_assignment() {
    let dir = tempfile::tempdir().unwrap();
    let p = policy();
    let mut db = Store::open(&dir.path().join("factory.db"), p.clone()).unwrap();
    let mut request = seed(&mut db);
    let mut initial = db.snapshot().unwrap();
    let run = 2;
    let key = "a";
    let published_tree = "1".repeat(40);
    initial.runs.get_mut(&run).unwrap().phase = RunPhase::Stopped("Submitted".into());
    let task = initial
        .issues
        .get_mut(&1)
        .unwrap()
        .tasks
        .get_mut(key)
        .unwrap();
    task.repairs = p.repair_limit;
    task.status = Status::Blocked(MISSING_PUBLISHED_QA.into());
    task.spec.contract = Some(TaskContract {
        inputs: BTreeSet::new(),
        output: OutputKind::Change,
        delivery: Destination::Integration,
    });
    initial.assigned_sources.insert(run, request.head.clone());
    initial.proofs.insert(
        run,
        TaskProof {
            head: request.head.clone(),
            tree: Some(published_tree.clone()),
            observations: BTreeMap::from([("inclusive".into(), "synthetic check".into())]),
        },
    );
    request.recheck = Some(Recheck {
        correction: None,
        published_conflict: Some(PublishedConflict {
            owner_decision: "owner-reviewed-conflict".into(),
            published_tree,
            conflicts: BTreeSet::from(["src/conflict.swift".into()]),
        }),
        task: key.into(),
        run,
        published_run: run,
        published: "2".repeat(40),
        retained: "3".repeat(40),
        retained_tree: request.tree.clone(),
    });
    let claim = request.envelope(None, &initial);
    let guide = |state: &Snapshot| Envelope {
        id: "guide".into(),
        expected: Some(state.version),
        command: Command::RecoverTask {
            issue: 1,
            key: key.into(),
            run,
            action: Recovery::Guide {
                rationale: "retest resolved tree".into(),
                options: None,
            },
        },
        ..agree(1)
    };
    for (edit, message) in [
        (
            (|s: &mut Snapshot| {
                s.paused.remove(&1);
            }) as fn(&mut Snapshot),
            "hold and drain",
        ),
        (
            |s| {
                s.proofs.get_mut(&2).unwrap().tree = Some("4".repeat(40));
            },
            "exact stopped",
        ),
        (
            |s| {
                s.attention.insert(2);
            },
            "exact stopped",
        ),
        (
            |s| {
                s.issues
                    .get_mut(&1)
                    .unwrap()
                    .tasks
                    .get_mut("a")
                    .unwrap()
                    .repairs -= 1;
            },
            "budget remains",
        ),
    ] {
        let mut bad = initial.clone();
        edit(&mut bad);
        assert!(decide(&bad, &claim, &p).unwrap_err().contains(message));
    }
    assert!(decide(&initial, &guide(&initial), &p).is_err());
    let claimed = decide(&initial, &claim, &p).unwrap().state;
    assert!(decide(&claimed, &guide(&claimed), &p).is_err());
    let confirmed = decide(
        &claimed,
        &request.envelope(Some(request.base.clone()), &claimed),
        &p,
    )
    .unwrap()
    .state;
    assert_eq!(confirmed.issues[&1].head, request.candidate);
    assert_eq!(confirmed.issues[&1].tasks, initial.issues[&1].tasks);
    assert_eq!(confirmed.runs, initial.runs);
    assert_eq!(confirmed.proofs, initial.proofs);
    assert!(confirmed.paused.contains(&1));
    let released = decide(
        &confirmed,
        &Envelope {
            id: "release-hold".into(),
            expected: Some(confirmed.version),
            command: Command::Resolve {
                issue: 1,
                key: None,
                reason: "confirmed repair".into(),
            },
            ..agree(1)
        },
        &p,
    )
    .unwrap()
    .state;
    assert_eq!(released.stopped_recovery(1, key, run), Some("guidance"));
    let launched = decide(&released, &guide(&released), &p).unwrap().state;
    assert_eq!(launched.runs[&3].parent, Some(run));
    assert!(launched.recheck_parent(launched.runs[&3].parent));
    assert!(
        matches!(launched.pending.values().collect::<Vec<_>>().as_slice(),
        [Effect::Launch { run: 3, resume: None, head, .. }] if head == &request.candidate)
    );

    let mut rejected = launched;
    let attempt = rejected.runs.get_mut(&3).unwrap();
    attempt.phase = RunPhase::Stopped("Submitted".into());
    attempt.started = Some(1);
    attempt.stopped = Some(2);
    let binding = codex::Binding::new(3, "fresh".into(), "turn".into()).unwrap();
    attempt.session = Some(serde_json::to_string(&binding).unwrap());
    rejected
        .issues
        .get_mut(&1)
        .unwrap()
        .tasks
        .get_mut(key)
        .unwrap()
        .status = Status::Blocked("rebuild candidate".into());
    rejected
        .assigned_sources
        .insert(3, request.candidate.clone());
    rejected.proofs.insert(
        3,
        TaskProof {
            head: request.candidate.clone(),
            tree: Some(request.tree.clone()),
            observations: initial.proofs[&run].observations.clone(),
        },
    );
    assert_eq!(rejected.recheck_receipt(Some(3)), Some(&request));
    assert!(rejected.recheck_launch_without_resume(Some(run)));
    assert!(!rejected.recheck_launch_without_resume(Some(3)));
    assert_eq!(rejected.stopped_recovery(1, key, 3), Some("guidance"));
    let mut other_tree = rejected.clone();
    other_tree.proofs.get_mut(&3).unwrap().tree = Some("4".repeat(40));
    assert!(other_tree.recheck_receipt(Some(3)).is_none());
    assert_eq!(other_tree.stopped_recovery(1, key, 3), None);
    let mut other_source = rejected.clone();
    other_source
        .assigned_sources
        .insert(3, request.head.clone());
    assert!(other_source.recheck_receipt(Some(3)).is_none());
    rejected
        .reconciliations
        .get_mut(&request.id)
        .unwrap()
        .request
        .recheck
        .as_mut()
        .unwrap()
        .published_conflict = None;
    assert!(rejected.recheck_receipt(Some(3)).is_none());
}

#[test]
fn rejected_publication_checks_exact_refs_and_conflict_only_resolution() {
    use serde_json::json;
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let git = |args: &[&str]| {
        let out = std::process::Command::new("git")
            .current_dir(root)
            .args([
                "-c",
                "user.name=Fixture",
                "-c",
                "user.email=fixture@example.invalid",
            ])
            .args(args)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8(out.stdout).unwrap().trim().to_owned()
    };
    git(&["init", "--template=", "-b", "integration"]);
    std::fs::create_dir(root.join("src")).unwrap();
    let path = "src/fixture.swift";
    let write = |path, content| std::fs::write(root.join(path), content).unwrap();
    let tree = || git(&["write-tree"]);
    write(path, "original\n");
    git(&["add", path]);
    git(&["commit", "-m", "original"]);
    let head = git(&["rev-parse", "HEAD"]);
    git(&["switch", "-c", "published"]);
    write(path, "worker copy\n");
    git(&["add", path]);
    git(&["commit", "-m", "worker"]);
    let published = git(&["rev-parse", "HEAD"]);
    let published_tree = tree();
    git(&["switch", "integration"]);
    write(path, "integration fixture\n");
    git(&["add", path]);
    git(&["commit", "-m", "integration"]);
    let base = git(&["rev-parse", "HEAD"]);
    write(path, "worker copy and integration fixture\n");
    git(&["add", path]);
    let mut db = Store::open(&root.join("fixture.db"), policy()).unwrap();
    let mut request = seed_head(&mut db, &head);
    request.base = base;
    let offer = |mut request: Request| {
        request.tree = tree();
        let retained = git(&[
            "commit-tree",
            &request.tree,
            "-p",
            &request.base,
            "-m",
            "snapshot",
        ]);
        request.candidate = git(&[
            "commit-tree",
            &request.tree,
            "-p",
            &published,
            "-p",
            &request.base,
            "-m",
            "resolution",
        ]);
        git(&["update-ref", "refs/heads/retained", &retained]);
        git(&["update-ref", "refs/heads/resolution", &request.candidate]);
        git(&[
            "bundle",
            "create",
            "resolution.bundle",
            "retained",
            "resolution",
        ]);
        request.recheck = Some(Recheck {
            correction: None,
            published_conflict: Some(PublishedConflict {
                owner_decision: "fixture-decision".into(),
                published_tree: published_tree.clone(),
                conflicts: BTreeSet::from([path.into()]),
            }),
            task: "a".into(),
            run: 2,
            published_run: 2,
            published: published.clone(),
            retained,
            retained_tree: request.tree.clone(),
        });
        request
    };
    let request = offer(request);
    let allowed = BTreeSet::from(["src".into()]);
    let work = tempfile::tempdir().unwrap();
    let verify = |r: &Request, paths: &BTreeSet<String>| {
        transport::prepare(work.path(), r, &root.join("resolution.bundle"), paths)
    };
    verify(&request, &allowed).unwrap();
    assert!(verify(&request, &BTreeSet::from(["other".into()])).is_err());
    let mut wrong = request.clone();
    wrong
        .recheck
        .as_mut()
        .unwrap()
        .published_conflict
        .as_mut()
        .unwrap()
        .published_tree = request.tree.clone();
    assert!(
        verify(&wrong, &allowed)
            .unwrap_err()
            .contains("wrong published")
    );
    let mut wrong = request.clone();
    wrong
        .recheck
        .as_mut()
        .unwrap()
        .published_conflict
        .as_mut()
        .unwrap()
        .conflicts
        .insert("src/other".into());
    assert!(
        verify(&wrong, &allowed)
            .unwrap_err()
            .contains("outside the reviewed")
    );

    let checks = github::CHECKS.map(str::to_string).into_iter().collect();
    let observe = |task_tip: &str, integration: &str, issue_tip: &str, message: &str| {
        github::reconciliation_refs(&request, &checks, |raw| {
            let path = raw.strip_prefix("repos/carterbs/brad-os/")?;
            if let Some(name) = path.strip_prefix("git/ref/heads/") {
                let sha = match name {
                    "integration" => integration,
                    "factory/issue-1" => issue_tip,
                    "factory/task-1-2" => task_tip,
                    _ => return None,
                };
                return Some(
                    json!({"ref": format!("refs/heads/{name}"), "object":{"type":"commit","sha":sha}}),
                );
            }
            if let Some(sha) = path.strip_prefix("git/commits/") {
                if sha == published {
                    return Some(
                        json!({"sha":sha,"tree":{"sha":published_tree},"parents":[{"sha":head}],"message":message}),
                    );
                }
                if sha == request.candidate {
                    return Some(
                        json!({"sha":sha,"tree":{"sha":request.tree},"parents":[{"sha":published},{"sha":request.base}]}),
                    );
                }
                return None;
            }
            if path == "pulls?state=all&head=carterbs%3Afactory%2Fissue-1&per_page=2" {
                return Some(json!([]));
            }
            github::fixture_protection(raw)
        })
    };
    assert_eq!(
        observe(&published, &request.base, &published, "QA-Tree: wrong"),
        Some((published.clone(), request.base.clone()))
    );
    let valid =
        format!("QA-Tree: {published_tree}\nQA-Tests: passed\nQA-Review: passed\nQA-UI: passed");
    assert!(observe(&published, &request.base, &published, &valid).is_none());
    assert!(observe(&head, &request.base, &published, "QA-Tree: wrong").is_none());
    assert!(observe(&published, &head, &published, "QA-Tree: wrong").is_none());
    assert_eq!(
        observe(&published, &head, &request.candidate, "QA-Tree: wrong"),
        Some((request.candidate.clone(), head.clone()))
    );

    write("src/other", "unrelated\n");
    git(&["add", "src/other"]);
    let adulterated = offer(request);
    assert!(
        verify(&adulterated, &allowed)
            .unwrap_err()
            .contains("outside the reviewed")
    );
}
