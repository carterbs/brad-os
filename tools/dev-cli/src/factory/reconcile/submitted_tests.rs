use super::*;
use crate::factory::fixtures::*;
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{fs, os::unix::fs::PermissionsExt};

fn send(db: &mut Store, source: &str, actor: Actor, command: Command) {
    let version = db.snapshot().unwrap().version;
    db.apply(&Envelope {
        source: source.into(),
        id: version.to_string(),
        actor,
        expected: Some(version),
        at: 0,
        schema: 1,
        command,
    })
    .unwrap();
}

fn seed(db: &mut Store, head: &str, base: &str, candidate: &str, tree: &str) {
    let mut agreement = agree(1);
    if let Command::Agree { head: h, .. } = &mut agreement.command {
        *h = head.into();
    }
    db.apply(&agreement).unwrap();
    db.service_claim().unwrap().unwrap();
    let mut graph = plan();
    graph.tasks[0]
        .paths
        .insert("ios/BradOS/BradOS/BradOSTests/Views".into());
    graph.tasks[0].rationale = github::WORKER_QA.into();
    graph.tasks.push(Spec {
        key: "integration".into(),
        kind: Kind::Integration,
        deps: BTreeSet::from(["a".into()]),
        paths: BTreeSet::new(),
        ..spec()
    });
    let provider = |db: &mut Store, c| send(db, "factory-service", Actor::Provider, c);
    provider(
        db,
        Command::Observe {
            run: 1,
            report: Report::Plan(graph),
        },
    );
    for run in 2..=5 {
        let (key, e) = db.service_claim().unwrap().unwrap();
        assert!(matches!(e,Effect::Launch{run:n,..} if n==run));
        let binding =
            codex::Binding::new(run, format!("thread{run}"), format!("turn{run}")).unwrap();
        db.bind(&key, &serde_json::to_string(&binding).unwrap())
            .unwrap();
        provider(
            db,
            Command::Observe {
                run,
                report: binding.started(Model::Luna),
            },
        );
        if run == 5 {
            db.record_question(run, &format!("CONTINUE {candidate} {} /fixture", tree))
                .unwrap();
        }
        if run == 4 {
            provider(
                db,
                Command::Observe {
                    run,
                    report: Report::Submitted,
                },
            );
            let (key, e) = db.claim().unwrap().unwrap();
            assert_eq!(
                e,
                Effect::Check {
                    run,
                    parent: head.into()
                }
            );
            let reason = format!("Published {candidate} on intermediate parent {base}, expected {head}. Preserve both refs. Reconcile the intervening history before publishing again.");
            provider(
                db,
                Command::Receipt {
                    key,
                    result: Receipt::Failed(reason),
                },
            );
        } else {
            provider(
                db,
                Command::Observe {
                    run,
                    report: Report::Blocked("stopped".into()),
                },
            );
            if run < 5 {
                let (source, rationale) = if run == 2 {
                    (
                        "worker-recovery",
                        format!("Private Code recovery on {base}\nreview"),
                    )
                } else {
                    ("foreman-mcp", "resume with renewed grant".into())
                };
                send(
                    db,
                    source,
                    Actor::Dot,
                    Command::RecoverTask {
                        issue: 1,
                        key: "a".into(),
                        run,
                        action: Recovery::Guide {
                            rationale,
                            options: None,
                        },
                    },
                );
            }
        }
    }
    send(
        db,
        "dot",
        Actor::Dot,
        Command::Hold {
            issue: 1,
            reason: "inspect".into(),
        },
    );
}

#[test]
fn submitted_recovery() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let git = |args: &[&str]| {
        let out = std::process::Command::new("git")
            .current_dir(root)
            .args([
                "-c",
                "user.name=Fixture",
                "-c",
                "user.email=test@example.invalid",
                "-c",
                "commit.gpgsign=false",
            ])
            .args(args)
            .output()
            .unwrap();
        assert!(out.status.success());
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    };
    git(&["init", "--template=", "-b", "integration"]);
    git(&["commit", "--allow-empty", "-m", "old"]);
    let head = git(&["rev-parse", "HEAD"]);
    git(&["commit", "--allow-empty", "-m", "advance"]);
    let base = git(&["rev-parse", "HEAD"]);
    git(&["switch", "-c", "child"]);
    fs::create_dir(root.join("src")).unwrap();
    fs::write(root.join("src/test"), "fixture").unwrap();
    git(&["add", "src"]);
    let tree = git(&["write-tree"]);
    let message = format!("QA-Tree: {tree}\nQA-Tests: passed\nQA-Review: passed\nQA-UI: observed");
    git(&["commit", "-m", &message]);
    let candidate = git(&["rev-parse", "HEAD"]);
    git(&["bundle", "create", "bundle", "integration", "child"]);
    let mut p = policy();
    p.paths.insert("ios".into());
    p.checks = github::CHECKS.map(str::to_string).into_iter().collect();
    let mut db = Store::open(&root.join("db"), p.clone()).unwrap();
    let manifest =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml");
    let agents = agents::Agents::load(&manifest).unwrap();
    let deployment = store::cutover::Cutover {
        workspace: std::path::Path::new(env!("CARGO_MANIFEST_DIR")),
        agents: &agents,
        rates: None,
        merge: false,
    };
    let pin = deployment.integration_pin().unwrap();
    db.service_init(&pin).unwrap();
    seed(&mut db, &head, &base, &candidate, &tree);
    let s = db.snapshot().unwrap();
    let mut r: Request = serde_json::from_value(json!({
        "delivery_ref":DELIVERY_REF,"service_pin":pin,"id":"fixture","issue":1,
        "project":s.project,"version":s.version,"intent":s.issues[&1].digest,
        "head":head,"base":base,"candidate":candidate,"tree":tree,"evidence":"e".repeat(64),
        "adoption":{"run":5,"task":"a","tested_tree":tree,"submitted":{
            "sources":[format!("{tree}\n{}\n{}", "a".repeat(64),"b".repeat(64))],
            "run":4,"revision":s.issues[&1].revision}}
    }))
    .unwrap();
    r.validate(&s).unwrap();
    let evidence = serde_json::to_vec(&json!({
        "delivery_ref":DELIVERY_REF,"service_pin":pin,"issue":1,"intent":r.intent,
        "head":head,"base":base,"candidate":candidate,"tree":tree,"passed":["npm run validate"],
        "log_digest":format!("{:x}",Sha256::digest(b"reviewed fixture results")),
        "review":{"adoption":r.adoption,"version":s.version,"reviewer":"fixture","approved":true,"test_log":"reviewed fixture results"}
    })).unwrap();
    r.evidence = format!("{:x}", Sha256::digest(&evidence));
    transport::verify_evidence(&evidence, &r).unwrap();
    for (field, value) in [
        ("run", json!(3)),
        ("revision", json!(42)),
        ("sources", json!([])),
        ("sources", json!([head])),
    ] {
        let mut bad = serde_json::to_value(&r).unwrap();
        bad["adoption"]["submitted"][field] = value;
        let bad = serde_json::from_value::<Request>(bad).unwrap();
        assert!(bad.validate(&s).is_err());
        assert!(transport::verify_evidence(&evidence, &bad).is_err());
    }
    for bad in [
        Request {
            candidate: base.clone(),
            ..r.clone()
        },
        Request {
            base: tree.clone(),
            ..r.clone()
        },
        Request {
            tree: head.clone(),
            ..r.clone()
        },
    ] {
        assert!(bad.validate(&s).is_err());
    }
    let mut drift = s.clone();
    drift.runs.get_mut(&4).unwrap().revision += 1;
    assert!(r.validate(&drift).is_err());
    let mut drift = s.clone();
    drift.paused.clear();
    assert!(r.validate(&drift).is_err());
    let mut drift = s.clone();
    drift.feedback.remove(&2);
    assert!(r.validate(&drift).is_err());
    // Lose the durable publisher binding, check claim or launch provenance
    // in a rolled-back fixture transaction. Snapshot feedback alone cannot pass.
    let mut conn = rusqlite::Connection::open(root.join("db")).unwrap();
    for sql in [
        "DELETE FROM service_bindings WHERE operation=(SELECT key FROM outbox WHERE launch='4')",
        "UPDATE outbox SET sent=0 WHERE json_extract(effect,'$.Check.run')=4",
        "UPDATE inbox SET source='foreman-mcp' WHERE source='worker-recovery'",
    ] {
        let tx = conn.transaction().unwrap();
        assert_eq!(tx.execute(sql, []).unwrap(), 1);
        assert!(r
            .adoption
            .as_ref()
            .unwrap()
            .check_launches(&tx, &s, &r)
            .is_err());
        tx.rollback().unwrap();
    }
    drop(conn);
    let gh = root.join("gh");
    fs::write(
        &gh,
        "#!/bin/sh\ntest \"$5\" = GET && /bin/cat \"$6.json\"\n",
    )
    .unwrap();
    fs::set_permissions(&gh, fs::Permissions::from_mode(0o700)).unwrap();
    let serve = |path: &str, v: serde_json::Value| {
        let file = root.join(format!("repos/carterbs/brad-os/{path}.json"));
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, v.to_string()).unwrap();
    };
    let tip = |name: &str, sha: &str| {
        serve(
            &format!("git/ref/heads/{name}"),
            json!({"ref":format!("refs/heads/{name}"),"object":{"type":"commit","sha":sha}}),
        )
    };
    let commit = |parent: &str, t: &str, msg: &str| {
        serve(
            &format!("git/commits/{candidate}"),
            json!({"sha":candidate,"tree":{"sha":t},"message":msg,"parents":[{"sha":parent}]}),
        )
    };
    let observe = || {
        github::reconciliation_refs(&r, &p.checks, |path| {
            serde_json::from_slice(&fs::read(root.join(format!("{path}.json"))).ok()?).ok()
        })
    };
    tip("integration", &base);
    tip("factory/issue-1", &candidate);
    tip("factory/task-1-4", &candidate);
    serve(
        "pulls?state=all&head=carterbs%3Afactory%2Fissue-1&per_page=2",
        json!([]),
    );
    commit(&base, &tree, &message);
    let successor = "git/matching-refs/heads/factory/task-1-5";
    assert!(observe().is_none());
    for name in ["integration", "main"] {
        for suffix in ["", "/required_pull_request_reviews"] {
            let path = format!("branches/{name}/protection{suffix}");
            serve(
                &path,
                github::fixture_protection(&format!("repos/carterbs/brad-os/{path}")).unwrap(),
            );
        }
    }
    assert!(observe().is_none());
    serve(successor, json!([{}]));
    assert!(observe().is_none());
    serve(successor, json!([]));
    for (parent, t, msg) in [
        (&head, &tree, message.as_str()),
        (&base, &head, &message),
        (&base, &tree, ""),
    ] {
        commit(parent, t, msg);
        assert!(observe().is_none());
    }
    commit(&base, &tree, &message);
    tip("factory/task-1-4", &head);
    assert!(observe().is_none());
    tip("factory/task-1-4", &candidate);
    tip("integration", &head);
    assert!(observe().is_none());
    tip("integration", &base);
    assert!(observe().is_some());
    let work = tempfile::tempdir().unwrap();
    transport::prepare(work.path(), &r, &root.join("bundle"), &spec().paths).unwrap();
    assert!(transport::prepare(
        work.path(),
        &r,
        &root.join("bundle"),
        &BTreeSet::from(["src/src".into()])
    )
    .is_err());
    // A later integration tip makes adoption impossible. Reproduce both
    // trees and prove that a separate scope receipt grants no QA credit.
    let retained = git(&["commit-tree", &tree, "-p", &head, "-m", "private"]);
    git(&["switch", "integration"]);
    fs::write(root.join("infra"), "new").unwrap();
    git(&["add", "infra"]);
    git(&["commit", "-m", "later"]);
    let later = git(&["rev-parse", "HEAD"]);
    let combined = git(&["merge-tree", "--write-tree", &later, &candidate]);
    let proposal = git(&[
        "commit-tree",
        &combined,
        "-p",
        &candidate,
        "-p",
        &later,
        "-m",
        "combined",
    ]);
    git(&["branch", "private", &retained]);
    git(&["branch", "combined", &proposal]);
    git(&["bundle", "create", "both", "private", "combined"]);
    let mut held = Store::open(&root.join("held"), p.clone()).unwrap();
    held.service_init(&pin).unwrap();
    seed(&mut held, &head, &base, &candidate, &tree);
    let mut request = serde_json::to_value(&r).unwrap();
    request["recheck"] = json!({"run":5,"published_run":4,"task":"a","published":candidate,
        "retained":retained,"retained_tree":tree,"correction":{
        "owner_decision":"owner-review","previous_graph":s.issues[&1].graph,
        "published_parent":base,"published_tree":tree,"submitted":request["adoption"]["submitted"]}});
    request["adoption"] = json!(null);
    request["candidate"] = json!(proposal);
    request["base"] = json!(later);
    request["tree"] = json!(combined);
    let corrected: Request = serde_json::from_value(request.clone()).unwrap();
    corrected.validate(&s).unwrap();
    for key in [
        "previous_graph",
        "published_parent",
        "published_tree",
        "owner_decision",
    ] {
        let mut bad = request.clone();
        bad["recheck"]["correction"][key] = json!("");
        assert!(serde_json::from_value::<Request>(bad)
            .unwrap()
            .validate(&s)
            .is_err());
    }
    tip("integration", &later);
    let read = || {
        github::reconciliation_refs(&corrected, &p.checks, |path| {
            serde_json::from_slice(&fs::read(root.join(format!("{path}.json"))).ok()?).ok()
        })
    };
    assert!(read().is_some());
    commit(&base, &tree, "");
    assert!(read().is_none());
    commit(&base, &tree, &message);
    tip("integration", &base);
    let verify =
        |req: &Request| transport::prepare(work.path(), req, &root.join("both"), &spec().paths);
    verify(&corrected).unwrap();
    let mut bad = corrected.clone();
    bad.recheck
        .as_mut()
        .unwrap()
        .correction
        .as_mut()
        .unwrap()
        .published_parent = head.clone();
    assert!(verify(&bad).is_err());
    let mut wrong = corrected.clone();
    wrong.recheck.as_mut().unwrap().retained_tree = head.clone();
    assert!(held.ingest(&wrong.envelope(None, &s)).is_err());
    let claim = held.ingest(&corrected.envelope(None, &s)).unwrap().state;
    assert!(claim.consumed("owner-review"));
    assert!(decide(&claim, &corrected.envelope(Some(head.clone()), &claim), &p).is_err());
    let receipt = corrected.envelope(Some(later), &claim);
    let after = held.ingest(&receipt).unwrap().state;
    assert_eq!(after, held.ingest(&receipt).unwrap().state);
    assert!(after.recheck_parent(Some(5)));
    let task = &after.issues[&1].tasks["a"];
    assert!(task.spec.paths.contains("ios/BradOS/BradOSTests/Views"));
    assert!(matches!(task.status, Status::Blocked(_)));
    assert!(after.paused.contains(&1));
    held.verify_replay().unwrap();
    send(
        &mut held,
        "dot",
        Actor::Dot,
        Command::Resolve {
            issue: 1,
            key: None,
            reason: "release".into(),
        },
    );
    send(
        &mut held,
        "foreman-mcp",
        Actor::Dot,
        Command::RecoverTask {
            issue: 1,
            key: "a".into(),
            run: 5,
            action: Recovery::Guide {
                rationale: "verify merged tree".into(),
                options: None,
            },
        },
    );
    let mut fresh = held.snapshot().unwrap();
    assert!(
        matches!(fresh.pending.values().next(),Some(Effect::Launch{run:6,head,resume:None,..}) if head==&proposal)
    );
    fresh.project = "brados-live".into();
    let qa =
        format!("QA-Tree: {combined}\nQA-Tests: fresh tests\nQA-Review: passed\nQA-UI: journey");
    let mut diff = json!({"sha":head,"files":[],"commit":{"tree":{"sha":combined},"message":qa}});
    let publish = |diff: &serde_json::Value| github::test_publication(&fresh, &p, diff, 6, &head);
    assert_eq!(publish(&diff), Some(Receipt::Published(head.clone())));
    diff["commit"]["message"] = json!(message);
    assert!(matches!(publish(&diff), Some(Receipt::Failed(_))));
    diff["commit"]["tree"]["sha"] = json!(tree);
    assert!(matches!(publish(&diff), Some(Receipt::Failed(_))));
    held.verify_replay().unwrap();
    let wrong = Request {
        base: head.clone(),
        ..r.clone()
    };
    assert!(transport::prepare(work.path(), &wrong, &root.join("bundle"), &spec().paths).is_err());
    fs::write(root.join("policy"), serde_json::to_vec(&p).unwrap()).unwrap();
    fs::write(root.join("request"), serde_json::to_vec(&r).unwrap()).unwrap();
    fs::write(root.join("evidence"), evidence).unwrap();
    if let Some(exe) = std::env::var_os("BRAD_TEST_RECONCILER") {
        drop(db);
        let invoke = || {
            std::process::Command::new(&exe)
                .current_dir(root)
                .env("PATH", format!("{}:/usr/bin:/bin", root.display()))
                .args(["db", "policy"])
                .arg(&manifest)
                .arg(env!("CARGO_MANIFEST_DIR"))
                .args(["manual", "-", "request", "bundle", "evidence"])
                .output()
                .unwrap()
        };
        let result = invoke();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        assert_eq!(invoke().stdout, result.stdout);
        db = Store::open_existing(&root.join("db"), p.clone()).unwrap();
    } else {
        struct ReadOnly;
        impl Remote for ReadOnly {
            fn observe(&self, r: &Request) -> Result<(String, String), String> {
                Ok((r.candidate.clone(), r.base.clone()))
            }
            fn publish(&mut self, _: &Request) -> Result<(), String> {
                panic!("unexpected write")
            }
        }
        let claim = execute(&mut db, &r, &mut ReadOnly).unwrap();
        assert_eq!(execute(&mut db, &r, &mut ReadOnly).unwrap(), claim);
    }
    let after = db.snapshot().unwrap();
    assert_eq!(after.version, s.version + 1);
    assert_eq!(after.runs, s.runs);
    assert_eq!(after.paused, s.paused);
    assert_eq!(after.issues[&1].tasks["a"].status, Status::Satisfied(4));
    send(
        &mut db,
        "dot",
        Actor::Dot,
        Command::Resolve {
            issue: 1,
            key: None,
            reason: "resume integration".into(),
        },
    );
    let next = db.snapshot().unwrap();
    assert_eq!(next.runs.len(), s.runs.len() + 1);
    assert_eq!(next.runs[&6].key, "integration");
    assert_eq!(next.runs[&6].deps["a"], 4);
    assert_eq!(next.issues[&1].phase, Phase::Active);
    assert!(next
        .pending
        .values()
        .all(|e| matches!(e,Effect::Launch{run:6,head,..} if head==&candidate)));
    let (key, _) = db.service_claim().unwrap().unwrap();
    let binding = codex::Binding::new(6, "integration".into(), "turn".into()).unwrap();
    db.bind(&key, &serde_json::to_string(&binding).unwrap())
        .unwrap();
    for report in [binding.started(Model::Luna), Report::Submitted] {
        send(
            &mut db,
            "factory-service",
            Actor::Provider,
            Command::Observe { run: 6, report },
        );
    }
    for result in [
        Receipt::Verified { candidate: None },
        Receipt::PullRequest("7".into()),
    ] {
        let (key, _) = db.claim().unwrap().unwrap();
        send(
            &mut db,
            "factory-service",
            Actor::Provider,
            Command::Receipt { key, result },
        );
    }
    let (key, effect) = db.claim().unwrap().unwrap();
    assert!(matches!(effect, Effect::Gate { issue: 1, .. }));
    let gated = db.snapshot().unwrap();
    for (protected, checks, publisher) in [
        (false, p.checks.clone(), 4),
        (true, BTreeSet::new(), 4),
        (true, p.checks.clone(), 5),
        (true, p.checks.clone(), 4),
    ] {
        let mut branch = gated.clone();
        let valid = protected && publisher == 4 && !checks.is_empty();
        let result = branch.receive(
            &p,
            key.clone(),
            Receipt::Evidence {
                base: base.clone(),
                checks,
                protected,
                acceptance: gated.issues[&1].intent.criteria.clone(),
                verified_tasks: BTreeMap::from([
                    ("a".into(), publisher),
                    ("integration".into(), 6),
                ]),
            },
        );
        assert_eq!(result.is_ok(), valid);
        assert_eq!(
            branch
                .pending
                .values()
                .any(|e| matches!(e, Effect::Merge { .. })),
            result.is_ok()
        );
    }
    db.verify_replay().unwrap();
}

#[test]
fn submitted_merge_requires_original_check_and_exact_assessment_chain() {
    submitted_chain(false);
    submitted_chain(true);
}

fn submitted_chain(continued: bool) {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("db");
    let mut p = policy();
    p.paths.insert("ios".into());
    let mut db = Store::open(&path, p).unwrap();
    let pin = "a".repeat(64);
    db.service_init(&pin).unwrap();
    let head = "a".repeat(40);
    let parent = "b".repeat(40);
    let tip = "c".repeat(40);
    let base = "d".repeat(40);
    let integration = "e".repeat(40);
    let chain = Intermediate {
        parent: parent.clone(),
        integration: integration.clone(),
        stopped: [5, 6, 7],
        continuation: None,
    };
    let x = Resolution {
        prior: Some(4),
        tip: tip.clone(),
        base: base.clone(),
        verification_method: Some("Verify both changes".into()),
        intermediate: Some(chain.clone()),
    };
    seed(&mut db, &head, &parent, &tip, &"f".repeat(40));
    runtime::recover(&mut db, 0).unwrap();
    send(
        &mut db,
        "dot",
        Actor::Dot,
        Command::Resolve {
            issue: 1,
            key: None,
            reason: "inspect".into(),
        },
    );
    let tree = "7".repeat(40);
    let mut next = x.clone();
    let last = if continued { 10 } else { 8 };
    let mut guides = vec![
        (6, "foreman-mcp", "inspect again".into()),
        (
            7,
            "worker-recovery",
            "Read-only recovery assessment v1".into(),
        ),
        (8, "foreman-mcp", service::conflict::feedback(&x)),
    ];
    if continued {
        next.base = "9".repeat(40);
        next.intermediate.as_mut().unwrap().continuation = Some(Continuation {
            proposal: 8,
            verification: 9,
            base: base.clone(),
            tree: tree.clone(),
        });
        guides.push((9, "foreman-mcp", format!("Verify {tree}")));
        guides.push((10, "foreman-mcp", service::conflict::feedback(&next)));
    }
    let x = next;
    let chain = x.intermediate.as_ref().unwrap();
    for (n, source, rationale) in guides {
        send(
            &mut db,
            source,
            Actor::Dot,
            Command::RecoverTask {
                issue: 1,
                key: "a".into(),
                run: n - 1,
                action: Recovery::Guide {
                    rationale,
                    options: None,
                },
            },
        );
        let (op, _) = db.service_claim().unwrap().unwrap();
        let b = codex::Binding::new(n, format!("thread{n}"), "turn".into()).unwrap();
        if n == last {
            let s = db.snapshot().unwrap();
            db.check_intermediate(&s, n, &x).unwrap();
            for bad in [
                "",
                "parent",
                "tip",
                "integration",
                "scope",
                "reader",
                "new",
                "history",
                "prior-base",
                "prior-ref",
                "protection",
                "pr",
            ] {
                if !continued && bad.starts_with("prior-") {
                    continue;
                }
                let result = github::intermediate_preflight(&s, n, &x, |path| {
                    let name = path.strip_prefix("repos/carterbs/brad-os/")?;
                    Some(match name {
                        "branches/integration/protection" if bad == "protection" => json!({}),
                        "branches/integration/protection" => github::fixture_protection(path)?,
                        "git/ref/heads/factory/task-1-4"
                        | "git/ref/heads/factory/issue-1"
                        | "git/ref/heads/integration" => {
                            json!({"ref":name.trim_start_matches("git/").replacen("ref/","refs/",1),"object":{"type":"commit","sha":if name.ends_with("integration"){&x.base}else if bad=="tip"{&head}else{&tip}}})
                        }
                        v if v == format!("git/commits/{tip}") => {
                            json!({"sha":tip,"parents":[{"sha":parent}]})
                        }
                        v if v == format!("git/commits/{parent}") => {
                            json!({"sha":parent,"parents":[{"sha":if bad=="parent"{&tip}else{&head}},{"sha":integration}]})
                        }
                        v if v == format!("compare/{integration}...{}", x.base) => {
                            json!({"status":if bad=="integration"{"diverged"}else{"ahead"},"merge_base_commit":{"sha":integration}})
                        }
                        v if v == format!("compare/{base}...{}", x.base) => {
                            json!({"status":if bad=="prior-base"{"diverged"}else{"ahead"},"merge_base_commit":{"sha":base}})
                        }
                        v if v.starts_with("compare/") => {
                            json!({"status":if bad=="history"{"ahead"}else{"diverged"},"merge_base_commit":{"sha":integration},"files":[{"filename":if bad=="scope"{"other/file"}else{"src/file"}}]})
                        }
                        v if v.starts_with("git/matching-refs/") => {
                            if (bad == "reader" && v.ends_with("-7"))
                                || (bad == "new" && v.ends_with(&format!("-{last}"))
                                    || bad == "prior-ref" && v.ends_with("-9"))
                            {
                                json!([{}])
                            } else {
                                json!([])
                            }
                        }
                        v if v.starts_with("pulls?") => {
                            if bad == "pr" {
                                json!([{}])
                            } else {
                                json!([])
                            }
                        }
                        _ => panic!("{name}"),
                    })
                });
                assert_eq!(result.is_some(), bad.is_empty(), "{bad}");
            }
        }
        db.bind(&op, &serde_json::to_string(&b).unwrap()).unwrap();
        for report in [b.started(Model::Luna), Report::Blocked("stopped".into())] {
            if matches!(report, Report::Blocked(_)) && continued && (n == 8 || n == 9) {
                db.record_question(n, &format!("PREREQUISITE: verified tree {tree}"))
                    .unwrap();
            }
            send(
                &mut db,
                "factory-service",
                Actor::Provider,
                Command::Observe { run: n, report },
            );
        }
    }
    send(
        &mut db,
        "dot",
        Actor::Dot,
        Command::Hold {
            issue: 1,
            reason: "inspect".into(),
        },
    );
    let s = db.snapshot().unwrap();
    let base = x.base.clone();
    let r:Request=serde_json::from_value(json!({"delivery_ref":DELIVERY_REF,"service_pin":pin,"id":"fixture","issue":1,
        "project":s.project,"version":s.version,"intent":s.issues[&1].digest,"head":head,"base":base,"candidate":"f".repeat(40),"tree":"1".repeat(40),"evidence":"e".repeat(64),
        "resolution":{"run":last,"target":x,"log":"a".repeat(64)}})).unwrap();
    r.validate(&s).unwrap();
    for bad in [
        "feedback",
        "revision",
        "reader",
        "attention",
        "submitted",
        "skipped",
        "head",
    ] {
        let mut t = s.clone();
        match bad {
            "feedback" => {
                t.feedback.remove(&4);
            }
            "revision" => t.runs.get_mut(&6).unwrap().revision += 1,
            "reader" => {
                t.feedback.remove(&6);
            }
            "attention" => {
                t.attention.insert(4);
            }
            "submitted" => t.runs.get_mut(&4).unwrap().phase = RunPhase::Stopped("blocked".into()),
            "skipped" => t.runs.get_mut(&7).unwrap().parent = Some(5),
            _ => t.issues.get_mut(&1).unwrap().head = base.clone(),
        }
        assert!(r.validate(&t).is_err(), "{bad}");
    }
    let mut conn = rusqlite::Connection::open(path).unwrap();
    for sql in [
        "UPDATE outbox SET retired=0 WHERE launch='4'",
        "UPDATE outbox SET sent=0 WHERE json_extract(effect,'$.Check.run')=4",
        "UPDATE inbox SET source='other' WHERE source='worker-recovery'",
        "UPDATE inbox SET observed='{}' WHERE source='foreman-mcp'",
    ] {
        let tx = conn.transaction().unwrap();
        assert!(tx.execute(sql, []).unwrap() > 0);
        assert!(chain.authenticate(&tx, &s, last, &x, true).is_err());
    }
    if continued {
        for sql in [
            "DELETE FROM service_questions WHERE run=8",
            "UPDATE service_questions SET question='PREREQUISITE: other' WHERE run=9",
            "UPDATE inbox SET source='other' WHERE seq=(SELECT cause FROM outbox WHERE launch='9')",
            "DELETE FROM service_bindings WHERE operation=(SELECT key FROM outbox WHERE launch='8')",
        ] {
            let tx = conn.transaction().unwrap();
            assert_eq!(tx.execute(sql, []).unwrap(), 1);
            assert!(chain.authenticate(&tx, &s, last, &x, true).is_err());
        }
        for id in [8, 9] {
            let mut bad = s.clone();
            bad.runs.get_mut(&id).unwrap().parent = Some(6);
            assert!(r.validate(&bad).is_err());
        }
        let mut bad = s.clone();
        bad.feedback.remove(&7);
        assert!(r.validate(&bad).is_err());
    }
    let claim = db.ingest(&r.envelope(None, &s)).unwrap().state;
    let receipt = r.envelope(Some(base), &claim);
    let after = db.ingest(&receipt).unwrap().state;
    assert_eq!(db.ingest(&receipt).unwrap().state, after);
    assert_eq!(after.issues[&1].tasks["a"].status, Status::Satisfied(last));
    assert_eq!(
        after.issues[&1].tasks["integration"].status,
        Status::Waiting
    );
    db.verify_replay().unwrap();
}
