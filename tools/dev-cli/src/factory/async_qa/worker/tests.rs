use super::*;
use serde_json::json;
use std::os::unix::fs::symlink;

pub(super) fn private_jobs(root: &Path) -> PathBuf {
    let jobs = root.join("jobs");
    fs::DirBuilder::new().mode(0o700).create(&jobs).unwrap();
    jobs
}

pub(super) fn source(root: &Path) -> (String, String) {
    git(root, ["init", "--template="]).unwrap();
    fs::write(root.join("app.txt"), "approved").unwrap();
    git(root, ["add", "app.txt"]).unwrap();
    git(
        root,
        [
            "-c",
            "user.name=QA",
            "-c",
            "user.email=qa@example.invalid",
            "commit",
            "-m",
            "candidate",
        ],
    )
    .unwrap();
    (
        git(root, ["rev-parse", "HEAD"]).unwrap(),
        git(root, ["rev-parse", "HEAD^{tree}"]).unwrap(),
    )
}

pub(super) fn batch(commit: String, tree: String) -> Batch {
    Batch {
        candidate: "c".repeat(64),
        revision: 1,
        run: 55,
        commit,
        tree,
        features: vec![
            Feature {
                issue: 701,
                outcome: "Health history links".into(),
                constraints: "Synthetic data".into(),
                criteria: BTreeSet::from(["opens history".into(), "preserves filters".into()]),
                paths: BTreeSet::from(["ios/BradOS".into()]),
            },
            Feature {
                issue: 702,
                outcome: "Barcode scanning".into(),
                constraints: String::new(),
                criteria: BTreeSet::from(["opens camera fallback".into()]),
                paths: BTreeSet::new(),
            },
        ],
    }
}

#[test]
fn assembles_read_only_assignment_and_keeps_registration_until_teardown() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let repo = root.join("repo");
    fs::create_dir(&repo).unwrap();
    let (head, tree) = source(&repo);
    let jobs = private_jobs(&root);
    let endpoint = root.join("private.sock");
    let prepared = prepare_batch(batch(head.clone(), tree.clone()), &repo, &jobs).unwrap();
    let registration_lifetime = std::rc::Rc::new(());
    let weak_registration = std::rc::Rc::downgrade(&registration_lifetime);
    let job = prepared.job.path().to_owned();
    let running = prepared
        .launch(
            |r| {
                assert_eq!(r.job, job);
                assert_eq!(r.issue, 701);
                assert_eq!(r.run, 55);
                assert_eq!(r.head, head);
                assert_eq!(r.tree, tree);
                assert_eq!(r.scratch, job.join("scratch"));
                Ok((endpoint.clone(), registration_lifetime))
            },
            |la| {
                assert_eq!(la.relay, endpoint);
                assert_eq!(la.source, job.join("worktree"));
                assert_eq!(la.scratch, job.join("scratch"));
                assert!(la.instructions.contains("simulator_reset"));
                assert!(la.instructions.contains("inconclusive"));
                let packet: Value = serde_json::from_str(la.assignment).unwrap();
                assert_eq!(packet["commit"], head);
                assert_eq!(packet["tree"], tree);
                assert_eq!(packet["qa_run"], 55);
                assert_eq!(packet["features"][1]["issue"], 702);
                assert!(!la.assignment.contains("private.sock"));
                assert_eq!(la.schema["properties"]["commit"]["enum"], json!([head]));
                assert_eq!(
                    la.schema["properties"]["observations"]["properties"]["701"]["required"],
                    json!(["opens history", "preserves filters"])
                );
                assert_eq!(
                    la.schema["properties"]["observations"]["additionalProperties"],
                    false
                );
                Ok("thread-and-turn")
            },
        )
        .unwrap();
    running.verify().unwrap();
    assert_eq!(running.turn(), &"thread-and-turn");
    assert!(weak_registration.upgrade().is_some());
    drop(running);
    assert!(weak_registration.upgrade().is_none());
    assert!(!job.exists());
}

#[test]
fn rejects_bad_candidate_and_discards_partial_checkout() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let repo = root.join("repo");
    fs::create_dir(&repo).unwrap();
    let (head, tree) = source(&repo);
    let jobs = private_jobs(&root);
    let link = root.join("link");
    symlink(&jobs, &link).unwrap();
    assert!(prepare_batch(batch(head.clone(), tree.clone()), &repo, &link).is_err());
    let mut duplicate = batch(head.clone(), tree.clone());
    duplicate.features[1].issue = 701;
    assert!(prepare_batch(duplicate, &repo, &jobs).is_err());
    assert!(prepare_batch(batch(head, "f".repeat(40)), &repo, &jobs).is_err());
    assert!(prepare_batch(batch("f".repeat(40), tree), &repo, &jobs).is_err());
    assert_eq!(fs::read_dir(jobs).unwrap().count(), 0);
}

#[test]
fn fails_closed_on_checkout_changes_and_bad_registration() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let repo = root.join("repo");
    fs::create_dir(&repo).unwrap();
    let (head, tree) = source(&repo);
    let jobs = private_jobs(&root);
    let make = || prepare_batch(batch(head.clone(), tree.clone()), &repo, &jobs).unwrap();

    let prepared = make();
    fs::write(prepared.source.join("app.txt"), "dirty").unwrap();
    assert!(prepared
        .launch(
            |_| -> Result<_, String> { Ok((root.join("socket"), ())) },
            |_| -> Result<(), String> { panic!("launched stale checkout") }
        )
        .is_err());

    assert!(make()
        .launch(
            |_| Ok((PathBuf::from("relative"), ())),
            |_| -> Result<(), String> { panic!("launched without usable relay") }
        )
        .is_err());

    let prepared = make();
    let original = prepared.scratch.clone();
    fs::rename(&original, original.with_extension("old")).unwrap();
    fs::DirBuilder::new().mode(0o700).create(&original).unwrap();
    assert!(prepared.verify().is_err());

    let prepared = make();
    let job = prepared.job.path().to_owned();
    assert!(prepared
        .launch(
            |_| Ok((root.join("socket"), ())),
            |_| Err::<(), _>("transport lost".into())
        )
        .is_err());
    assert!(!job.exists());
}

#[test]
fn candidate_checkout_reaches_pinned_app_server_with_the_expected_mcp() {
    use crate::factory::async_qa::evidence::{Evidence, Observation, TrustedProof};
    use crate::factory::codex::{
        socket::{
            candidate_inventory, candidate_settings,
            tests::{init, reply, serve, take},
        },
        Binding,
    };
    use std::{collections::BTreeMap, os::unix::net::UnixListener};

    let dir = tempfile::Builder::new()
        .prefix("qa-")
        .tempdir_in("/tmp")
        .unwrap();
    let root = dir.path().canonicalize().unwrap();
    let repo = root.join("repo");
    fs::create_dir(&repo).unwrap();
    let (head, tree) = source(&repo);
    let jobs = private_jobs(&root);
    let prepared = prepare_batch(batch(head.clone(), tree.clone()), &repo, &jobs).unwrap();
    let source = prepared.source.clone();
    let scratch = prepared.scratch.clone();
    let deployment = root.join("operator");
    let home = root.join("home");
    for dir in [
        deployment.join("bin"),
        deployment.join("private"),
        home.clone(),
    ] {
        fs::create_dir_all(dir).unwrap();
    }
    fs::write(deployment.join("bin/factory-vm"), b"synthetic client").unwrap();
    let relay = deployment.join("private/relay");
    let listener = UnixListener::bind(&relay).unwrap();
    fs::set_permissions(&relay, fs::Permissions::from_mode(0o600)).unwrap();
    let expected_head = head.clone();
    let expected_tree = tree.clone();
    let (socket, server) = serve(move |ws| {
        init(ws);
        let start = take(ws, "thread/start");
        assert_eq!(
            start["params"]["config"]["shell_environment_policy"]["inherit"],
            "none"
        );
        assert_eq!(
            start["params"]["config"]["mcp_servers"]["simulator"]["required"],
            true
        );
        assert_eq!(
            start["params"]["config"]["permissions"]["candidate-qa"]["filesystem"]
                [source.to_str().unwrap()],
            "read"
        );
        assert!(!start["params"].to_string().contains("BRAD_VM_LEASE"));
        reply(ws, &start, candidate_settings(&source, &scratch));
        let configured = take(ws, "mcpServerStatus/list");
        assert_eq!(
            configured["params"],
            json!({"threadId":"qa-thread","limit":2})
        );
        reply(
            ws,
            &configured,
            json!({"data":[{"name":"simulator","toolsError":"closed","tools":{}}]}),
        );
        let inventory = take(ws, "mcpServerStatus/list");
        assert_eq!(
            inventory["params"],
            json!({"threadId":"qa-thread","serverName":"simulator","limit":2})
        );
        reply(ws, &inventory, candidate_inventory());
        let turn = take(ws, "turn/start");
        assert_eq!(turn["params"]["clientUserMessageId"], "armed-55");
        let packet: Value =
            serde_json::from_str(turn["params"]["input"][0]["text"].as_str().unwrap()).unwrap();
        assert_eq!(packet["commit"], expected_head);
        assert_eq!(packet["tree"], expected_tree);
        assert_eq!(packet["qa_run"], 55);
        assert!(!packet.to_string().contains("private/relay"));
        reply(ws, &turn, json!({"turn":{"id":"qa-turn"}}));
        let completed = json!({"thread":{
            "id":"qa-thread", "ephemeral":false, "cwd":source,
            "modelProvider":"openai", "model":"qa-model", "reasoningEffort":"medium",
            "status":{"type":"idle"}, "turns":[{"id":"qa-turn","status":"completed","items":[
                {"type":"agentMessage","text":"Completed exploratory QA"}
            ]}]
        }});
        let read = take(ws, "thread/read");
        reply(ws, &read, completed.clone());
        let configured = take(ws, "mcpServerStatus/list");
        assert_eq!(
            configured["params"],
            json!({"threadId":"qa-thread","limit":2})
        );
        reply(
            ws,
            &configured,
            json!({"data":[{"name":"simulator","toolsError":"closed","tools":{}}]}),
        );
        let inventory = take(ws, "mcpServerStatus/list");
        assert_eq!(
            inventory["params"],
            json!({"threadId":"qa-thread","serverName":"simulator","limit":2})
        );
        reply(ws, &inventory, candidate_inventory());
        for (tool, state) in [
            ("simulator_status", "active"),
            ("simulator_stop", "closed"),
            ("simulator_status", "idle"),
        ] {
            let call = take(ws, "mcpServer/tool/call");
            assert_eq!(call["params"]["threadId"], "qa-thread");
            assert_eq!(call["params"]["server"], "simulator");
            assert_eq!(call["params"]["tool"], tool);
            reply(
                ws,
                &call,
                json!({"content":[{"type":"text","text":state}],"isError":false}),
            );
        }
        let read = take(ws, "thread/read");
        reply(ws, &read, completed);
        let review = take(ws, "turn/start");
        let review_packet: Value =
            serde_json::from_str(review["params"]["input"][0]["text"].as_str().unwrap()).unwrap();
        assert_eq!(review["params"]["clientUserMessageId"], "receipt-arm-55");
        assert_eq!(review["params"]["threadId"], "qa-thread");
        assert!(review["params"]["config"].is_null());
        assert_eq!(review_packet["candidate"]["commit"], expected_head);
        assert_eq!(
            review_packet["criterion_receipts"]["701"]["opens history"]["artifacts"],
            json!(["a".repeat(64)])
        );
        reply(ws, &review, json!({"turn":{"id":"receipt-turn"}}));
    });
    let mut socket = socket.unwrap();
    let run = prepared
        .launch(
            |_| Ok((relay, listener)),
            |launch| {
                let (thread, turn) = socket.launch_candidate_test(
                    launch.socket_assignment("qa-model", "medium"),
                    &deployment,
                    &home,
                    |thread| {
                        assert_eq!(thread, "qa-thread");
                        Ok("armed-55".into())
                    },
                )?;
                Binding::new((1 << 63) | 55, thread, turn)
            },
        )
        .unwrap();
    assert_eq!(run.turn().run(), (1 << 63) | 55);
    assert_eq!(run.turn().turn(), "qa-turn");
    run.verify().unwrap();
    socket.close_candidate_simulator(run.turn()).unwrap();
    let unresolved = Observation::Inconclusive {
        reason: "Exploration only".into(),
    };
    let exploration = Evidence {
        commit: head.clone(),
        tree: tree.clone(),
        qa_run: 55,
        observations: BTreeMap::from([
            (
                701,
                BTreeMap::from([
                    ("opens history".into(), unresolved.clone()),
                    ("preserves filters".into(), unresolved.clone()),
                ]),
            ),
            (
                702,
                BTreeMap::from([("opens camera fallback".into(), unresolved)]),
            ),
        ]),
    };
    let artifacts = BTreeSet::from(["a".repeat(64)]);
    let proof = TrustedProof {
        commit: head,
        tree,
        qa_run: 55,
        checks_passed: true,
        product_failures: BTreeSet::new(),
        batch: None,
        artifacts: artifacts.clone(),
    };
    let review = run
        .receipt_review(
            &exploration,
            &proof,
            BTreeMap::from([(
                701,
                BTreeMap::from([(
                    "opens history".into(),
                    CriterionReceipt {
                        observed: "History test passed".into(),
                        artifacts,
                        supports_pass: true,
                    },
                )]),
            )]),
        )
        .unwrap();
    let (thread, turn) = socket
        .continue_candidate(
            review.socket_continuation(run.turn(), "qa-model", "medium"),
            |thread| {
                assert_eq!(thread, "qa-thread");
                Ok("receipt-arm-55".into())
            },
        )
        .unwrap();
    assert_eq!(
        (thread.as_str(), turn.as_str()),
        ("qa-thread", "receipt-turn")
    );
    review.verify_scope(&exploration).unwrap();
    server.join().unwrap();
}
