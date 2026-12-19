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
    let a = agents::Agents::load(&manifest_path()).unwrap();
    let (_, pin) = deployment(&a).pins().unwrap();
    db.service_init(&pin).unwrap();
    let mut a = agree(1);
    if let Command::Agree { head, .. } = &mut a.command {
        *head = "a".repeat(40)
    }
    db.apply(&a).unwrap();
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
        delivery_ref: DELIVERY_REF.into(),
        service_pin: pin,
        id: "r".into(),
        issue: 1,
        version: s.version,
        project: s.project,
        intent: s.issues[&1].digest.clone(),
        pr: None,
        head: "a".repeat(40),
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
    let check = |strict: bool, dup: bool, wrong: bool, base_name: &str| {
        github::reconciliation_refs(
            &r,
            &github::CHECKS.map(str::to_string).into_iter().collect(),
            |path| {
                let path = path.strip_prefix("repos/carterbs/brad-os/")?;
                let repo = "carterbs/brad-os";
                Some(match path {
                    "branches/integration/protection" | "branches/main/protection" => {
                        json!({"required_pull_request_reviews":null,"allow_force_pushes":{"enabled":false},"allow_deletions":{"enabled":false},"enforce_admins":{"enabled":true},"required_status_checks":{"strict":strict,"checks":github::CHECKS.map(|name|json!({"context":name,"app_id":15368}))}})
                    }
                    "git/ref/heads/main" => panic!("queried main"),
                    "git/ref/heads/integration" => {
                        json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":r.base}})
                    }
                    "git/ref/heads/factory/issue-1" => {
                        json!({"ref":"refs/heads/factory/issue-1","object":{"type":"commit","sha":r.candidate}})
                    }
                    "pulls/7" => {
                        json!({"number":7,"state":"open","merged":false,"head":{"sha":r.candidate,"ref":"factory/issue-1","repo":{"full_name":repo}},"base":{"sha":r.base,"ref":base_name,"repo":{"full_name":repo}}})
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
    assert!(check(true, false, false, "main").is_none());
    assert!(check(true, false, false, "integration").is_some());
    assert!(check(false, false, false, "integration").is_none());
    assert!(check(true, true, false, "integration").is_none());
    assert!(check(true, false, true, "integration").is_none());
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
