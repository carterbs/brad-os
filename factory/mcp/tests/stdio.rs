//! Exercise the real MCP process and use an independent scheduler connection
//! to commit work while the stdio client is idle.
use dev_cli::factory::store::Store;
use serde_json::{json, Value};
use std::{
    collections::BTreeSet,
    fs,
    io::{BufRead, BufReader, Write},
    path::Path,
    process::{Child, Command, Stdio},
    sync::mpsc::{self, Receiver},
    thread,
    time::Duration,
};

struct Client {
    server: Child,
    lines: Receiver<String>,
}

impl Drop for Client {
    fn drop(&mut self) {
        drop(self.server.stdin.take());
        for _ in 0..100 {
            if self.server.try_wait().unwrap().is_some() {
                return;
            }
            thread::sleep(Duration::from_millis(10));
        }
        let _ = self.server.kill();
        let _ = self.server.wait();
    }
}

impl Client {
    fn start(db: &Path, policy: &Path, approvals: &Path) -> Self {
        Self::launch(db, policy, approvals, "--foreman")
    }

    fn launch(db: &Path, policy: &Path, approvals: &Path, mode: &str) -> Self {
        Self::configured(db, policy, approvals, mode, None)
    }
    fn configured(
        db: &Path,
        policy: &Path,
        approvals: &Path,
        mode: &str,
        port: Option<&Path>,
    ) -> Self {
        Self::options(db, policy, approvals, mode, port, false)
    }
    fn options(
        db: &Path,
        policy: &Path,
        approvals: &Path,
        mode: &str,
        port: Option<&Path>,
        recovery: bool,
    ) -> Self {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_factory-mcp"));
        cmd.args([db, policy]);
        if !approvals.as_os_str().is_empty() {
            cmd.arg(mode).arg(approvals);
        }
        if let Some(path) = port {
            cmd.arg("--accept").arg(path);
        }
        if recovery {
            cmd.arg("--recovery");
        }
        let mut server = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let out = server.stdout.take().unwrap();
        let (tx, lines) = mpsc::channel();
        thread::spawn(move || {
            for line in BufReader::new(out).lines() {
                if tx.send(line.unwrap()).is_err() {
                    break;
                }
            }
        });
        let mut client = Self { server, lines };
        let init = client.request(
            1,
            "initialize",
            json!({
                "protocolVersion":"2025-11-25",
                "capabilities":{},
                "clientInfo":{"name":"fixture","version":"1"}
            }),
        );
        assert_eq!(init["capabilities"]["resources"]["subscribe"], true);
        client.send(json!({"jsonrpc":"2.0","method":"notifications/initialized"}));
        client
    }

    fn send(&mut self, msg: Value) {
        writeln!(self.server.stdin.as_mut().unwrap(), "{msg}").unwrap();
    }

    fn receive(&self) -> Value {
        let line = self
            .lines
            .recv_timeout(Duration::from_secs(10))
            .expect("missing MCP frame");
        let message: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(message["jsonrpc"], "2.0");
        message
    }

    fn request(&mut self, id: u64, method: &str, params: Value) -> Value {
        let response = self.request_raw(id, method, params);
        assert!(response.get("error").is_none(), "{response}");
        response["result"].clone()
    }

    fn request_raw(&mut self, id: u64, method: &str, params: Value) -> Value {
        self.send(json!({"jsonrpc":"2.0","id":id,"method":method,"params":params}));
        let response = self.receive();
        assert_eq!(response["id"], id, "{response}");
        response
    }

    fn call(&mut self, id: u64, name: &str, args: Value) -> Value {
        let result = self.request(id, "tools/call", json!({"name":name,"arguments":args}));
        assert_eq!(result["isError"], false, "{result}");
        serde_json::from_str(result["content"][0]["text"].as_str().unwrap()).unwrap()
    }

    fn assert_no_frame(&self) {
        match self.lines.recv_timeout(Duration::from_millis(350)) {
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Ok(frame) => panic!("unexpected MCP notification: {frame}"),
            Err(error) => panic!("MCP stream closed unexpectedly: {error}"),
        }
    }
}

fn tool_call_failed(response: &Value) -> bool {
    response.get("error").is_some() || response["result"]["isError"] == true
}

fn fixture() -> (tempfile::TempDir, Store, impl Fn() -> Client) {
    let temp = tempfile::tempdir().unwrap();
    let db = temp.path().join("state.db");
    let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tools/dev-cli/factory-policy.example.json");
    let approvals = temp.path().join("approvals.json");
    fs::write(&approvals, r#"{"project":"demo","decisions":[]}"#).unwrap();
    let mut store = Store::open(
        &db,
        serde_json::from_slice(&fs::read(&policy).unwrap()).unwrap(),
    )
    .unwrap();
    store.service_init("fixture").unwrap();

    (temp, store, move || Client::start(&db, &policy, &approvals))
}

#[test]
fn repeated_proposal_commits_once_and_wakes_idle_subscriber() {
    let (_dir, mut store, connect) = fixture();
    let mut client = connect();
    let list = client.request(2, "tools/list", json!({}));
    assert!(list["tools"]
        .as_array()
        .unwrap()
        .iter()
        .any(|tool| tool["name"] == "propose_issue"));
    let resource = json!({"uri":"factory://events/latest"});
    client.request(3, "resources/subscribe", resource.clone());
    let proposal =
        json!({"key":"date","text":"Add date filter","request_id":"req1","expected_version":0});
    for id in [4, 5] {
        let receipt = client.call(id, "propose_issue", proposal.clone());
        assert_eq!(receipt["status"], "queued");
    }
    assert_eq!(store.event_head().unwrap(), 0);
    assert!(store.consume().unwrap());
    assert!(!store.consume().unwrap());
    let snapshot = store.snapshot().unwrap();
    assert_eq!(snapshot.version, 1);
    assert_eq!(snapshot.proposals["date"], "Add date filter");
    assert!(snapshot.issues.is_empty() && snapshot.claims().is_empty());

    let wake = client.receive();
    assert_eq!(wake["method"], "notifications/resources/updated");
    assert_eq!(wake["params"]["uri"], resource["uri"]);
    let page = client.call(6, "list_events", json!({"after":0,"limit":100}));
    assert_eq!(page["events"].as_array().unwrap().len(), 1);
    assert_eq!(page["events"][0]["summary"], "proposal date submitted");
    assert_eq!(page["next_after"], 1);
    assert_eq!(client.call(20, "needs_attention", json!({})), false);
    let status = client.call(7, "get_request", json!({"request_id":"req1"}));
    assert_eq!(status["status"], "applied");
}

#[test]
fn attention_keeps_ownership_and_reconnect_replays_the_missed_stop() {
    use dev_cli::factory::{hash, Actor, Command, Envelope, Intent, Model, Report};
    let (dir, mut store, connect) = fixture();
    let send = |store: &mut Store, actor, command| {
        let version = store.snapshot().unwrap().version;
        store
            .apply(&Envelope {
                schema: 1,
                source: "fixture".into(),
                id: version.to_string(),
                actor,
                at: std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_secs(),
                expected: Some(version),
                command,
            })
            .unwrap();
    };
    let intent = Intent {
        artifact: None,
        outcome: "Filter dates".into(),
        constraints: "Local only".into(),
        criteria: ["inclusive".into()].into(),
    };
    send(
        &mut store,
        Actor::Dot,
        Command::Agree {
            routing: Default::default(),
            issue: 1,
            digest: hash(&intent),
            intent,
            decision: "d1".into(),
            priority: 1,
            head: "main".into(),
            proposal: None,
        },
    );
    let (key, _) = store.service_claim().unwrap().unwrap();
    let binding =
        dev_cli::factory::codex::Binding::new(1, "private-session".into(), "turn".into()).unwrap();
    let session = json!(binding).to_string();
    store.bind(&key, &session).unwrap();
    send(
        &mut store,
        Actor::Provider,
        Command::Observe {
            run: 1,
            report: Report::Started {
                session,
                model: Model::Sol,
            },
        },
    );
    let claims = store.snapshot().unwrap().claims();
    assert_eq!(claims.len(), 1);
    let before = store.event_head().unwrap();
    let mut client = connect();
    assert_eq!(
        client.call(10, "get_issue", json!({"issue":1}))["artifacts"],
        json!([])
    );
    let resource = json!({"uri":"factory://events/latest"});
    client.request(2, "resources/subscribe", resource.clone());
    send(
        &mut store,
        Actor::Provider,
        Command::Attention {
            run: 1,
            waiting: true,
        },
    );
    let wake = client.receive();
    assert_eq!(wake["method"], "notifications/resources/updated");
    assert_eq!(wake["params"]["uri"], resource["uri"]);
    assert_eq!(client.call(21, "needs_attention", json!({})), true);
    let waiting = client.call(3, "get_blockers", json!({}));
    assert_eq!(
        waiting["blockers"],
        json!([{"issue":1,"task":"plan","run":1,"kind":"AwaitingInput"}])
    );
    assert_eq!(store.snapshot().unwrap().claims(), claims);
    let page = client.call(4, "list_events", json!({"after":before,"limit":100}));
    assert_eq!(page["events"][0]["summary"], "Dot: run 1 awaiting input");
    let cursor = page["next_after"].as_u64().unwrap();
    drop(client);
    store
        .record_question(1, "May I use synthetic data?")
        .unwrap();

    send(
        &mut store,
        Actor::Provider,
        Command::Observe {
            run: 1,
            report: Report::Blocked("private diagnostic".into()),
        },
    );
    let mut restarted = connect();
    let missed = restarted.call(2, "list_events", json!({"after":cursor,"limit":100}));
    let events = missed["events"].as_array().unwrap();
    assert_eq!(events[0]["sequence"], cursor + 1);
    assert!(
        events
            .iter()
            .any(|event| event["summary"] == "run 1 blocked"),
        "{missed}"
    );
    assert!(!missed.to_string().contains("private diagnostic"));
    assert_eq!(missed["next_after"], store.event_head().unwrap());
    assert_eq!(restarted.call(22, "needs_attention", json!({})), true);
    let blocked = restarted.call(3, "get_blockers", json!({}));
    assert_eq!(
        blocked["blockers"],
        json!([{"issue":1,"task":"plan","kind":"Blocked","category":"Provider","run":1,"question":"May I use synthetic data?"}])
    );
    assert!(store.snapshot().unwrap().claims().is_empty());
    let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tools/dev-cli/factory-policy.example.json");
    let mut viewer = Client::start(&dir.path().join("state.db"), &policy, Path::new(""));
    assert!(viewer
        .call(11, "get_issue", json!({"issue":1}))
        .get("artifacts")
        .is_none());
    assert!(!viewer
        .call(2, "get_blockers", json!({}))
        .to_string()
        .contains("synthetic data"));
    viewer.send(json!({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cancel_issue","arguments":{"issue":1,"request_id":"forged","expected_version":4}}}));
    assert_eq!(viewer.receive()["error"]["code"], -32602);
    let reply=restarted.call(4,"resolve_blocker",json!({"issue":1,"key":"plan","request_id":"answer-1","expected_version":blocked["version"],"reason":"Use synthetic data"}));
    assert_eq!(reply["status"], "queued");
    assert!(store.consume().unwrap());
    let resumed = store.snapshot().unwrap();
    assert_eq!(resumed.feedback[&1], "Use synthetic data");
    assert_eq!(resumed.runs[&2].parent, Some(1));
    assert_eq!(resumed.claims().len(), 1);
    assert_eq!(restarted.call(23, "needs_attention", json!({})), false);
    store.verify_replay().unwrap();
}

#[test]
fn scoped_artifact_reads_use_the_authenticated_tool_namespace() {
    let (dir, store, _) = fixture();
    let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tools/dev-cli/factory-policy.example.json");
    let registry = dir.path().join("approvals.json");
    for (mode, prefix, approvals) in [
        ("", "", Path::new("")),
        ("--foreman", "", registry.as_path()),
        ("--dot", "live_", registry.as_path()),
    ] {
        let mut client = Client::launch(&dir.path().join("state.db"), &policy, approvals, mode);
        let list = client.request(2, "tools/list", json!({}));
        let name = format!("{prefix}get_artifact");
        let entries = list["tools"].as_array().unwrap();
        if mode == "--dot" {
            assert_eq!(entries.len(), 12);
            assert_eq!(client.call(50, "live_needs_attention", json!({})), false);
            assert!(entries
                .iter()
                .all(|tool| tool["name"].as_str().unwrap().starts_with("live_")));
        }
        if mode.is_empty() {
            assert!(!entries.iter().any(|t| matches!(
                t["name"].as_str(),
                Some("get_artifact" | "continue_artifact")
            )));
            continue;
        }
        let write = format!("{prefix}continue_artifact");
        assert_eq!(
            entries.iter().find(|t| t["name"] == write).unwrap()["annotations"]["readOnlyHint"],
            false
        );
        let tool = list["tools"]
            .as_array()
            .unwrap()
            .iter()
            .find(|t| t["name"] == name)
            .unwrap();
        assert_eq!(tool["annotations"]["readOnlyHint"], true);
        for (i, args) in [
            json!({"issue":1,"run":5}),
            json!({"issue":1,"run":5,"offset":32}),
            json!({"issue":1,"run":5,"path":"../../state.db"}),
        ]
        .into_iter()
        .enumerate()
        {
            let result = client.request(
                3 + i as u64,
                "tools/call",
                json!({"name":name,"arguments":args}),
            );
            assert_eq!(result["isError"], true);
            assert_eq!(
                result["content"][0]["text"],
                if i == 2 {
                    "invalid arguments"
                } else {
                    "artifact unavailable"
                }
            );
        }
    }
    assert_eq!(store.event_head().unwrap(), 0);
}

#[test]
fn dot_continuation_replays_one_scoped_request_without_authorizing_a_missing_run() {
    use dev_cli::factory::{Actor, Command};
    let (dir, mut store, _) = fixture();
    let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tools/dev-cli/factory-policy.example.json");
    let mut client = Client::launch(
        &dir.path().join("state.db"),
        &policy,
        &dir.path().join("approvals.json"),
        "--dot",
    );
    let args = json!({"request_id":"revise","expected_version":0,"issue":1,"run":5,"reason":"Increase contrast"});
    for id in 2..4 {
        assert_eq!(
            client.call(id, "live_continue_artifact", args.clone())["status"],
            "queued"
        );
    }
    let (request, _) = store
        .mailbox_status("foreman-mcp", "revise")
        .unwrap()
        .unwrap();
    assert_eq!(request.actor, Actor::Dot);
    assert_eq!(
        request.command,
        Command::ContinueArtifact {
            issue: 1,
            run: 5,
            reason: "Increase contrast".into()
        }
    );
    assert!(store.consume().is_err());
    assert!(!store.consume().unwrap());
    assert_eq!(
        client.call(4, "live_continue_artifact", args)["status"],
        "rejected"
    );
    assert_eq!(store.snapshot().unwrap().version, 0);
}

#[test]
fn dot_sees_an_empty_artifact_list_while_planning_and_viewer_sees_no_metadata() {
    use dev_cli::factory::{hash, Actor, Command, Envelope, Intent};
    let (dir, mut store, _) = fixture();
    let intent:Intent=serde_json::from_value(json!({"outcome":"Compare colors","constraints":"No code","criteria":["Contrast"],"artifact":"html"})).unwrap();
    store
        .apply(&Envelope {
            schema: 1,
            source: "fixture".into(),
            id: "agree".into(),
            actor: Actor::Dot,
            at: 1,
            expected: Some(0),
            command: Command::Agree {
                routing: Default::default(),
                issue: 1,
                digest: hash(&intent),
                intent,
                decision: "review".into(),
                priority: 1,
                head: "main".into(),
                proposal: None,
            },
        })
        .unwrap();
    let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tools/dev-cli/factory-policy.example.json");
    let mut client = Client::launch(
        &dir.path().join("state.db"),
        &policy,
        &dir.path().join("approvals.json"),
        "--dot",
    );
    let issue = client.call(2, "live_get_issue", json!({"issue":1}));
    assert_eq!(issue["phase"], "Planning");
    assert_eq!(issue["intent"]["artifact"], "html");
    assert_eq!(issue["artifacts"], json!([]));
    let mut viewer = Client::start(&dir.path().join("state.db"), &policy, Path::new(""));
    let issue = viewer.call(2, "get_issue", json!({"issue":1}));
    assert!(issue.get("artifacts").is_none());
    assert!(issue["intent"].get("artifact").is_none());
}

#[test]
fn dot_detects_fresh_owner_agreement_until_durable_handoff() {
    let (dir, mut store, _) = fixture();
    let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tools/dev-cli/factory-policy.example.json");
    let registry = dir.path().join("approvals.json");
    let mut dot = Client::launch(&dir.path().join("state.db"), &policy, &registry, "--dot");
    let check = "live_needs_attention";
    assert_eq!(dot.call(2, check, json!({})), false);
    dot.call(
        3,
        "live_propose_issue",
        json!({"key":"pilot","text":"Test","request_id":"p","expected_version":0}),
    );
    assert!(store.consume().unwrap());
    assert_eq!(dot.call(4, check, json!({})), false);
    let agreement = json!({"project":"demo","decisions":[{"decision":"approved","issue":7,"proposal":"pilot","priority":1,"head":"a".repeat(40),"intent":{"outcome":"Test","criteria":["test"],"constraints":"local"}}]});
    fs::write(&registry, agreement.to_string()).unwrap();
    assert_eq!(dot.call(5, check, json!({})), true);
    assert!(store.snapshot().unwrap().issues.is_empty());
    let mut viewer = Client::start(&dir.path().join("state.db"), &policy, Path::new(""));
    assert_eq!(viewer.call(2, "needs_attention", json!({})), false);
    dot.call(
        6,
        "live_approve_issue",
        json!({"request_id":"a","expected_version":1,"decision":"approved"}),
    );
    assert_eq!(dot.call(7, check, json!({})), false);
    assert!(store.consume().unwrap());
    assert_eq!(dot.call(8, check, json!({})), false);
    assert_eq!(store.snapshot().unwrap().issues.len(), 1);
    let mut standalone = agreement.clone();
    let d = &mut standalone["decisions"][0];
    d["issue"] = json!(8);
    d["proposal"] = Value::Null;
    d["decision"] = json!("standalone");
    fs::write(&registry, standalone.to_string()).unwrap();
    assert_eq!(dot.call(11, check, json!({})), true);
    let view = dot.call(12, "live_list_issues", json!({}));
    assert_eq!(view["registered_decisions"][0]["decision"], "standalone");
    assert_eq!(view["registered_decisions"][0]["proposal"], Value::Null);
    dot.call(
        13,
        "live_approve_issue",
        json!({"request_id":"b","expected_version":view["version"],"decision":"standalone"}),
    );
    for id in [14, 16] {
        assert_eq!(dot.call(id, check, json!({})), false);
        assert_eq!(
            dot.call(id + 1, "live_list_issues", json!({}))["registered_decisions"],
            json!([])
        );
        if id == 14 {
            assert!(store.consume().unwrap());
        }
    }
    fs::write(&registry, "invalid").unwrap();
    assert_eq!(
        dot.request(9, "tools/call", json!({"name":check,"arguments":{}}))["isError"],
        true
    );
}

#[test]
fn dot_accepts_exact_proposal_once_with_no_operator_registration() {
    let (dir, mut store, _) = fixture();
    let root = dir.path();
    let repo = root.join("remote");
    let git = |args: &[&str]| {
        let out = Command::new("git")
            .current_dir(root)
            .args(args)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "{:?}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8(out.stdout).unwrap().trim().to_owned()
    };
    git(&["init", "-b", "main", "remote"]);
    git(&[
        "-C",
        "remote",
        "-c",
        "user.name=Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "-c",
        "commit.gpgsign=false",
        "commit",
        "--allow-empty",
        "-m",
        "fixture",
    ]);
    git(&["-C", "remote", "switch", "-c", "integration"]);
    git(&[
        "-C",
        "remote",
        "-c",
        "user.name=Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "-c",
        "commit.gpgsign=false",
        "commit",
        "--allow-empty",
        "-m",
        "integration only",
    ]);
    let head = git(&["-C", "remote", "rev-parse", "HEAD"]);
    git(&["-C", "remote", "switch", "main"]);
    git(&[
        "-C",
        "remote",
        "-c",
        "user.name=Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "-c",
        "commit.gpgsign=false",
        "commit",
        "--allow-empty",
        "-m",
        "main only",
    ]);
    let main = git(&["-C", "remote", "rev-parse", "main"]);
    let common = git(&["-C", "remote", "merge-base", "main", "integration"]);
    assert_ne!(common, head);
    assert_ne!(common, main);
    let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tools/dev-cli/factory-policy.example.json");
    let db = root.join("state.db");
    let registry = root.join("approvals.json");
    let config = root.join("port.json");
    fs::write(
        &config,
        json!({"project":"demo","repository":repo,"retired":["obsolete"]}).to_string(),
    )
    .unwrap();
    let start = || Client::configured(&db, &policy, &registry, "--dot", Some(&config));
    let name = "live_accept_proposal";
    let discover = |client: &mut Client| {
        client.request(2, "tools/list", json!({}))["tools"]
            .as_array()
            .unwrap()
            .iter()
            .find(|t| t["name"] == name)
            .cloned()
    };
    assert!(discover(&mut Client::launch(&db, &policy, &registry, "--dot")).is_none());
    let mut dot = start();
    assert_eq!(
        discover(&mut dot).unwrap()["annotations"]["readOnlyHint"],
        false
    );
    let structured = json!({"outcome":"Show two views","constraints":"Offline","criteria":["One page"],"artifact":"html"});
    for (v, (k, text)) in [
        ("obsolete", "Already delivered".into()),
        ("pilot", "Make it readable".into()),
        ("art", structured.to_string()),
    ]
    .into_iter()
    .enumerate()
    {
        dot.call(
            3,
            "live_propose_issue",
            json!({"key":k,"text":text,"expected_version":v,"request_id":k}),
        );
        assert!(store.consume().unwrap());
    }
    let view = dot.call(4, "live_list_issues", json!({}));
    assert_eq!(view["reviewable"]["art"]["intent"], structured);
    assert_eq!(
        view["reviewable"]["pilot"]["intent"]["outcome"],
        "Make it readable"
    );
    assert!(view["reviewable"].get("obsolete").is_none());
    assert_eq!(dot.call(5, "live_needs_attention", json!({})), false);
    let args = json!({"routing":{"by_kind":{"Code":{"model":"Astra","effort":"high"}}},"request_id":"accept","decision":"dot-123","proposal":"pilot","digest":view["reviewable"]["pilot"]["digest"],"expected_version":3});
    let reject = |dot: &mut Client, args: Value| {
        assert_eq!(
            dot.request(6, "tools/call", json!({"name":name,"arguments":args}))["isError"],
            true
        );
    };
    for (field, value) in [
        ("proposal", json!("obsolete")),
        ("proposal", json!("missing")),
        ("proposal", json!("art")),
        ("head", json!("bad")),
        ("expected_version", json!(0)),
        ("actor", json!("Dot")),
        ("issue", json!(77)),
        ("intent", json!({})),
    ] {
        let mut bad = args.clone();
        bad[field] = value;
        reject(&mut dot, bad);
    }
    assert!(store.snapshot().unwrap().issues.is_empty());
    let queued = dot.call(7, name, args.clone());
    assert_eq!(
        queued,
        json!({"request_id":"accept","status":"queued","issue":1})
    );
    assert_eq!(dot.call(8, name, args.clone()), queued);
    let mut changed = args.clone();
    changed["routing"]["by_kind"]["Code"]["model"] = json!("Sol");
    reject(&mut dot, changed);
    let mut other = args.clone();
    other["request_id"] = json!("race");
    other["decision"] = json!("other");
    dot.call(9, name, other.clone());
    assert!(store.consume().unwrap());
    assert!(store.consume().unwrap_err().contains("stale version"));
    drop(dot);
    let snapshot = store.snapshot().unwrap();
    let Some(dev_cli::factory::Effect::Launch { head: assigned, .. }) =
        snapshot.pending.values().next()
    else {
        panic!("missing assignment")
    };
    assert_eq!(assigned, &head);
    git(&[
        "-C",
        "remote",
        "worktree",
        "add",
        "--detach",
        "../assigned",
        assigned,
    ]);
    assert_eq!(git(&["-C", "assigned", "rev-parse", "HEAD"]), head);
    assert_eq!(git(&["-C", "remote", "rev-parse", "main"]), main);
    git(&["-C", "remote", "worktree", "remove", "../assigned"]);
    fs::rename(&repo, root.join("offline")).unwrap();
    let mut dot = start();
    assert_eq!(dot.call(10, name, args.clone())["status"], "applied");
    other["expected_version"] = json!(4);
    other["request_id"] = json!("new");
    reject(&mut dot, other);
    let mut bad = args.clone();
    bad["decision"] = json!("changed");
    reject(&mut dot, bad);
    let mut art = args;
    art["proposal"] = json!("art");
    art["digest"] = view["reviewable"]["art"]["digest"].clone();
    art["request_id"] = json!("second");
    art["expected_version"] = json!(4);
    reject(&mut dot, art.clone());
    art["decision"] = json!("fresh");
    reject(&mut dot, art);
    let s = store.snapshot().unwrap();
    assert_eq!(s.issues.len(), 1);
    assert_eq!(s.issues[&1].head, head);
    assert_eq!(s.issues[&1].tasks.len(), 1);
    assert_eq!(
        json!(s.issues[&1].routing)["by_kind"]["Code"]["model"],
        "Astra"
    );
    assert_eq!(s.links["pilot"], 1);
    assert_eq!(dot.call(11, "live_needs_attention", json!({})), false);
    assert_eq!(
        fs::read_to_string(registry).unwrap(),
        r#"{"project":"demo","decisions":[]}"#
    );
}

#[test]
fn dot_records_both_rejection_sources_durably_without_work_or_wakeups() {
    let (dir, mut store, _) = fixture();
    let root = dir.path();
    let db = root.join("state.db");
    let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tools/dev-cli/factory-policy.example.json");
    let approvals = root.join("approvals.json");
    let port = root.join("port.json");
    fs::write(
        &port,
        json!({"project":"demo","repository":root.to_string_lossy(),"retired":[]}).to_string(),
    )
    .unwrap();
    let start_dot = || Client::configured(&db, &policy, &approvals, "--dot", Some(&port));
    let mut dot = start_dot();
    let names = dot.request(2, "tools/list", json!({}))["tools"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|tool| tool["name"].as_str())
        .map(str::to_owned)
        .collect::<BTreeSet<_>>();
    assert!(names.contains("live_reject_idea"));
    assert!(names.contains("live_list_rejections"));

    for mode in ["viewer", "worker"] {
        let mut client = Client::configured(&db, &policy, Path::new(""), mode, None);
        let listed = client.request(2, "tools/list", json!({}))["tools"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|tool| tool["name"].as_str())
            .map(str::to_owned)
            .collect::<BTreeSet<_>>();
        assert!(!listed.contains("live_reject_idea"));
        assert!(!listed.contains("live_list_rejections"));
        for (id, name, arguments) in [
            (3, "live_reject_idea", json!({"idea":"forbidden"})),
            (4, "live_list_rejections", json!({})),
            (5, "reject_idea", json!({"idea":"forbidden"})),
            (6, "list_rejections", json!({})),
        ] {
            let response =
                client.request_raw(id, "tools/call", json!({"name":name,"arguments":arguments}));
            assert!(
                tool_call_failed(&response),
                "{mode} invoked {name}: {response}"
            );
        }
    }
    let mut legacy = Client::start(&db, &policy, &approvals);
    let legacy_tools = legacy.request(2, "tools/list", json!({}))["tools"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|tool| tool["name"].as_str())
        .map(str::to_owned)
        .collect::<BTreeSet<_>>();
    assert!(!legacy_tools.contains("reject_idea"));
    assert!(!legacy_tools.contains("list_rejections"));
    for (id, name) in [(3, "reject_idea"), (4, "list_rejections")] {
        let response = legacy.request_raw(id, "tools/call", json!({"name":name,"arguments":{}}));
        assert!(tool_call_failed(&response));
    }

    let approved_intent = json!({
        "outcome":"Add a date range filter",
        "constraints":"Keep the history view local",
        "criteria":["Users can choose an inclusive start and end date"]
    });
    let original_idea = approved_intent.to_string();
    dot.call(
        3,
        "live_propose_issue",
        json!({"key":"pilot","text":original_idea,"request_id":"proposal","expected_version":0}),
    );
    assert!(store.consume().unwrap());
    let before_view = dot.call(4, "live_list_issues", json!({}));
    let digest = before_view["reviewable"]["pilot"]["digest"].clone();
    let stale_approval = json!({
        "project":"demo",
        "decisions":[{
            "decision":"legacy-pilot",
            "issue":7,
            "proposal":"pilot",
            "priority":1,
            "head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "intent":approved_intent
        }]
    });
    fs::write(&approvals, stale_approval.to_string()).unwrap();
    assert_eq!(dot.call(5, "live_needs_attention", json!({})), true);

    let resource = json!({"uri":"factory://events/latest"});
    dot.request(6, "resources/subscribe", resource);
    let before = store.snapshot().unwrap();
    let event_head = store.event_head().unwrap();
    let sent = store.sent().unwrap();
    let outstanding = store.service_outstanding().unwrap();
    let rejection = json!({
        "request_id":"reject-proposal",
        "expected_version":1,
        "proposal":"pilot",
        "rationale":"The owner wants to keep this view focused.",
        "decision":"declined-pilot"
    });
    let queued = dot.call(7, "live_reject_idea", rejection.clone());
    assert_eq!(queued["status"], "queued");
    assert_eq!(dot.call(8, "live_reject_idea", rejection.clone()), queued);
    assert_eq!(dot.call(9, "live_needs_attention", json!({})), false);
    let mut stale = rejection.clone();
    stale["request_id"] = json!("stale-rejection");
    stale["expected_version"] = json!(0);
    let response = dot.request_raw(
        10,
        "tools/call",
        json!({"name":"live_reject_idea","arguments":stale}),
    );
    assert!(tool_call_failed(&response));
    let mut conflict = rejection.clone();
    conflict["rationale"] = json!("A changed rationale");
    let response = dot.request_raw(
        11,
        "tools/call",
        json!({"name":"live_reject_idea","arguments":conflict}),
    );
    assert!(tool_call_failed(&response));
    assert_eq!(store.event_head().unwrap(), event_head);
    assert!(store.consume().unwrap());
    assert!(!store.consume().unwrap());
    let rejected = store.snapshot().unwrap();
    assert_eq!(rejected.version, before.version + 1);
    assert_eq!(rejected.issues, before.issues);
    assert_eq!(rejected.runs, before.runs);
    assert_eq!(rejected.claims(), before.claims());
    assert_eq!(rejected.pending, before.pending);
    assert_eq!(rejected.ledger, before.ledger);
    assert_eq!(rejected.links, before.links);
    assert_eq!(store.sent().unwrap(), sent);
    assert_eq!(store.service_outstanding().unwrap(), outstanding);
    assert!(store.service_claim().unwrap().is_none());
    assert_eq!(store.event_head().unwrap(), event_head);
    assert_eq!(dot.call(12, "live_needs_attention", json!({})), false);
    let active = dot.call(13, "live_list_issues", json!({}));
    assert!(active["proposals"].get("pilot").is_none());
    assert!(active["reviewable"].get("pilot").is_none());
    assert!(active["registered_decisions"]
        .as_array()
        .unwrap()
        .is_empty());
    dot.assert_no_frame();

    let history_before_restart = dot.call(14, "live_list_rejections", json!({}));
    let stored = &history_before_restart["decisions"][0];
    assert_eq!(stored["decision"], "declined-pilot");
    assert_eq!(stored["idea"], original_idea);
    assert_eq!(
        stored["rationale"],
        "The owner wants to keep this view focused."
    );
    assert_eq!(stored["proposal"], "pilot");
    assert!(stored["decision_date"].as_str().unwrap().len() == 10);
    drop(dot);

    let mut dot = start_dot();
    let replayed = dot.call(3, "live_reject_idea", rejection.clone());
    assert_eq!(replayed["status"], "applied");
    assert_eq!(
        dot.call(4, "live_list_rejections", json!({})),
        history_before_restart
    );
    assert_eq!(store.snapshot().unwrap().version, before.version + 1);
    let reused_reference = json!({
        "request_id":"reuse-reference",
        "expected_version":2,
        "idea":"A different proposal using the same reference",
        "rationale":"Another reason",
        "decision":"declined-pilot"
    });
    let response = dot.request_raw(
        5,
        "tools/call",
        json!({"name":"live_reject_idea","arguments":reused_reference}),
    );
    assert!(tool_call_failed(&response));
    let direct = json!({
        "request_id":"direct-after-rejection",
        "expected_version":2,
        "proposal":"pilot",
        "digest":digest,
        "decision":"fresh-direct-approval"
    });
    let response = dot.request_raw(
        6,
        "tools/call",
        json!({"name":"live_accept_proposal","arguments":direct}),
    );
    assert!(tool_call_failed(&response));
    let legacy = json!({
        "request_id":"legacy-after-rejection",
        "expected_version":2,
        "decision":"legacy-pilot"
    });
    let response = dot.request_raw(
        7,
        "tools/call",
        json!({"name":"live_approve_issue","arguments":legacy}),
    );
    assert!(tool_call_failed(&response));
    assert_eq!(dot.call(8, "live_needs_attention", json!({})), false);

    let revision = json!({
        "outcome":"Add date presets with a clear weekly range",
        "constraints":"Keep the history view local",
        "criteria":["Preset ranges preserve the inclusive date boundary"]
    })
    .to_string();
    dot.call(
        9,
        "live_propose_issue",
        json!({"key":"pilot-revised","text":revision,"request_id":"revised-proposal","expected_version":2}),
    );
    assert!(store.consume().unwrap());
    assert!(store.snapshot().unwrap().issues.is_empty());
    assert!(store.snapshot().unwrap().runs.is_empty());
    assert_eq!(dot.call(10, "live_needs_attention", json!({})), false);
    assert!(dot.call(11, "live_list_issues", json!({}))["reviewable"]
        .get("pilot-revised")
        .is_some());

    let before_chat = store.snapshot().unwrap();
    let chat_event_head = store.event_head().unwrap();
    let chat_sent = store.sent().unwrap();
    let chat_outstanding = store.service_outstanding().unwrap();
    let chat = json!({
        "request_id":"reject-chat",
        "expected_version":3,
        "idea":"Add an ambient sound player to the history screen",
        "rationale":"The owner wants this surface to remain about records.",
        "decision":"declined-chat"
    });
    let queued = dot.call(12, "live_reject_idea", chat.clone());
    assert_eq!(queued["status"], "queued");
    assert_eq!(dot.call(13, "live_reject_idea", chat.clone()), queued);
    assert!(store.consume().unwrap());
    let after_chat = store.snapshot().unwrap();
    assert_eq!(after_chat.version, before_chat.version + 1);
    assert_eq!(after_chat.issues, before_chat.issues);
    assert_eq!(after_chat.runs, before_chat.runs);
    assert_eq!(after_chat.claims(), before_chat.claims());
    assert_eq!(after_chat.pending, before_chat.pending);
    assert_eq!(after_chat.ledger, before_chat.ledger);
    assert_eq!(store.sent().unwrap(), chat_sent);
    assert_eq!(store.service_outstanding().unwrap(), chat_outstanding);
    assert!(store.service_claim().unwrap().is_none());
    assert_eq!(store.event_head().unwrap(), chat_event_head);
    assert_eq!(dot.call(14, "live_needs_attention", json!({})), false);
    let history = dot.call(15, "live_list_rejections", json!({}));
    assert_eq!(history["decisions"].as_array().unwrap().len(), 2);
    let chat_record = history["decisions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["decision"] == "declined-chat")
        .unwrap();
    assert_eq!(
        chat_record["idea"],
        "Add an ambient sound player to the history screen"
    );
    assert_eq!(
        chat_record["rationale"],
        "The owner wants this surface to remain about records."
    );
    assert!(chat_record.get("proposal").is_none());
    drop(dot);

    let mut dot = start_dot();
    assert_eq!(dot.call(3, "live_list_rejections", json!({})), history);
    assert_eq!(
        dot.call(4, "live_reject_idea", chat),
        json!({"request_id":"reject-chat","status":"applied"})
    );
    assert!(store.snapshot().unwrap().issues.is_empty());
    assert!(store.snapshot().unwrap().runs.is_empty());
    assert!(store.snapshot().unwrap().claims().is_empty());
    assert!(store.snapshot().unwrap().pending.is_empty());
    store.verify_replay().unwrap();
}

#[test]
fn approval_and_rejection_races_follow_mailbox_order_in_stdio() {
    for reject_first in [true, false] {
        let (dir, mut store, _) = fixture();
        let root = dir.path();
        let db = root.join("state.db");
        let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../tools/dev-cli/factory-policy.example.json");
        let approvals = root.join("approvals.json");
        let port = root.join("port.json");
        let repo = root.join("remote");
        let git = |args: &[&str]| {
            let output = Command::new("git")
                .current_dir(root)
                .args(args)
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "{:?}",
                String::from_utf8_lossy(&output.stderr)
            );
        };
        git(&["init", "-b", "integration", repo.to_str().unwrap()]);
        git(&[
            "-C",
            repo.to_str().unwrap(),
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "--allow-empty",
            "-m",
            "fixture",
        ]);
        fs::write(
            &port,
            json!({"project":"demo","repository":repo.to_string_lossy(),"retired":[]}).to_string(),
        )
        .unwrap();
        let mut dot = Client::configured(&db, &policy, &approvals, "--dot", Some(&port));
        let intent = json!({
            "outcome":"Add a date range filter",
            "constraints":"Keep the history view local",
            "criteria":["Users can choose an inclusive start and end date"]
        });
        let idea = intent.to_string();
        dot.call(
            3,
            "live_propose_issue",
            json!({"key":"pilot","text":idea,"request_id":"proposal","expected_version":0}),
        );
        assert!(store.consume().unwrap());
        let view = dot.call(4, "live_list_issues", json!({}));
        let approval = json!({
            "request_id":"approval-race",
            "expected_version":1,
            "proposal":"pilot",
            "digest":view["reviewable"]["pilot"]["digest"],
            "decision":"approved-race"
        });
        let rejection = json!({
            "request_id":"rejection-race",
            "expected_version":1,
            "proposal":"pilot",
            "rationale":"The owner wants a different direction.",
            "decision":"declined-race"
        });
        if reject_first {
            assert_eq!(
                dot.call(5, "live_reject_idea", rejection)["status"],
                "queued"
            );
            assert_eq!(
                dot.call(6, "live_accept_proposal", approval)["status"],
                "queued"
            );
        } else {
            assert_eq!(
                dot.call(5, "live_accept_proposal", approval)["status"],
                "queued"
            );
            assert_eq!(
                dot.call(6, "live_reject_idea", rejection)["status"],
                "queued"
            );
        }
        assert!(store.consume().unwrap());
        assert!(store.consume().unwrap_err().contains("stale version"));
        let state = store.snapshot().unwrap();
        if reject_first {
            assert!(state.issues.is_empty());
            assert!(state.runs.is_empty());
            assert_eq!(state.rejections.len(), 1);
            assert!(state.links.is_empty());
        } else {
            assert_eq!(state.issues.len(), 1);
            assert!(state.rejections.is_empty());
            assert_eq!(state.links.get("pilot"), Some(&1));
        }
        store.verify_replay().unwrap();
    }
}

#[test]
fn recovery_is_explicit_scoped_and_replay_safe() {
    use dev_cli::factory::{hash, Actor, Command, Effect, Envelope, Intent, Model, Phase, Report};
    for (revise, reroute) in [(false, false), (true, false), (false, true), (true, true)] {
        let (dir, mut db, _) = fixture();
        let root = dir.path();
        let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../tools/dev-cli/factory-policy.example.json");
        let config = root.join("port");
        fs::write(
            &config,
            json!({"project":"demo","repository":root,"retired":["old"]}).to_string(),
        )
        .unwrap();
        let start = |enabled| {
            Client::options(
                &root.join("state.db"),
                &policy,
                &root.join("approvals.json"),
                "--dot",
                Some(&config),
                enabled,
            )
        };
        let name = if revise {
            "live_revise_blocked_issue"
        } else {
            "live_resolve_stopped_task"
        };
        let mut legacy = start(false);
        legacy.send(json!({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":name,"arguments":{}}}));
        assert_eq!(legacy.receive()["error"]["code"], -32602);
        let mut client = start(true);
        let faults = client.call(
            500,
            "live_list_failures",
            json!({"after":0,"scheduler_after":0}),
        );
        let blockers = client.call(501, "live_get_blockers", json!({}));
        assert_eq!(blockers["executor"], faults["executor"]);
        assert_eq!(blockers["scheduler"], faults["scheduler"]);
        assert_eq!(faults["executor"]["kind"], "HealthJournalUnavailable");
        assert!(faults["scheduler"]["records"].is_array());
        let send = |db: &mut Store, actor, command| {
            let v = db.snapshot().unwrap().version;
            db.apply(&Envelope {
                schema: 1,
                id: v.to_string(),
                source: "fixture".into(),
                expected: Some(v),
                actor,
                command,
                at: std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_secs(),
            })
            .unwrap();
        };
        let mut intent = Intent {
            artifact: None,
            outcome: "Filter".into(),
            constraints: "Offline".into(),
            criteria: ["inclusive".into()].into(),
        };
        let old = hash(&intent);
        send(
            &mut db,
            Actor::Dot,
            Command::Agree {
                routing: Default::default(),
                issue: 9,
                intent: intent.clone(),
                digest: old.clone(),
                decision: "initial".into(),
                priority: 1,
                head: "main".into(),
                proposal: None,
            },
        );
        let (op, _) = db.service_claim().unwrap().unwrap();
        if revise && reroute {
            send(
                &mut db,
                Actor::Provider,
                Command::Observe {
                    run: 1,
                    report: Report::Unknown,
                },
            );
            send(
                &mut db,
                Actor::Provider,
                Command::Observe {
                    run: 1,
                    report: Report::Escalate,
                },
            );
            let view = client.call(502, "live_get_blockers", json!({}));
            let row = &view["blockers"][0];
            assert_eq!(row["ownership"], "Unbound");
            assert_eq!(row["launch_stage"], "Unverified");
            assert!(row["question"]
                .as_str()
                .unwrap()
                .contains("no authenticated"));
            assert_eq!(row["operation"], op);
            assert_eq!(row["source_head"], "main");
            assert_eq!(db.snapshot().unwrap().claims().len(), 1);
            continue;
        }
        let binding =
            dev_cli::factory::codex::Binding::new(1, "thread".into(), "turn".into()).unwrap();
        let session = json!(binding).to_string();
        db.bind(&op, &session).unwrap();
        send(
            &mut db,
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: binding.started(Model::Sol),
            },
        );
        intent.outcome = "Changed".into();
        send(
            &mut db,
            Actor::Dot,
            Command::Propose {
                key: "revision".into(),
                text: serde_json::to_string(&intent).unwrap(),
            },
        );
        let mut args =
            json!({"request_id":"answer","expected_version":3,"issue":9,"task":"plan","run":1});
        let extra = if revise {
            json!({"proposal":"revision","owner_decision":"separate","digest":hash(&intent),"current_digest":old})
        } else {
            json!({"rationale":"Available offline","options":["Try cached data","Use synthetic data"]})
        };
        args.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        let reject = |client: &mut Client, a: Value| {
            let r = client.request(5, "tools/call", json!({"name":name,"arguments":a}));
            assert_eq!(r["isError"], true, "{r}");
        };
        reject(&mut client, args.clone());
        send(
            &mut db,
            Actor::Provider,
            Command::Attention {
                run: 1,
                waiting: true,
            },
        );
        args["expected_version"] = json!(4);
        reject(&mut client, args.clone());
        send(
            &mut db,
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Unknown,
            },
        );
        args["expected_version"] = json!(5);
        reject(&mut client, args.clone());
        assert_eq!(db.snapshot().unwrap().claims().len(), 1);
        send(
            &mut db,
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Blocked("need input".into()),
            },
        );
        args["expected_version"] = json!(6);
        if reroute {
            let change = json!({"request_id":"reroute","expected_version":6,"issue":9,"task":"plan","model":"Astra","effort":"high"});
            assert_eq!(
                client.call(60, "live_set_task_model", change.clone())["status"],
                "queued"
            );
            assert!(db.consume().unwrap());
            assert_eq!(
                client.call(61, "live_set_task_model", change)["status"],
                "applied"
            );
            let view = client.call(62, "live_get_issue", json!({"issue":9}));
            assert_eq!(view["tasks"]["plan"]["model"], "Astra");
            assert_eq!(view["tasks"]["plan"]["effort"], "high");
            assert!(db.snapshot().unwrap().claims().is_empty());
            args["expected_version"] = json!(7);
        }
        let mut wrong = vec![
            ("expected_version", json!(3)),
            ("issue", json!(10)),
            ("task", json!("x")),
            ("run", json!(2)),
            ("actor", json!("Dot")),
        ];
        if revise {
            wrong.extend([
                ("owner_decision", json!("initial")),
                ("current_digest", json!("x")),
                ("digest", json!("y")),
                ("proposal", json!("old")),
                ("proposal", json!("missing")),
            ]);
        } else {
            wrong.extend([
                ("rationale", json!(" ")),
                ("options", json!(["x"])),
                ("options", json!(["x", "x"])),
                ("options", json!(["x", " "])),
                ("options", json!(["a", "b".repeat(4096)])),
            ]);
        }
        for (field, value) in wrong {
            let mut a = args.clone();
            a[field] = value;
            reject(&mut client, a);
        }
        assert!(db
            .mailbox_status("foreman-mcp", "answer")
            .unwrap()
            .is_none());
        let receipt = client.call(7, name, args.clone());
        assert_eq!(receipt["status"], "queued");
        assert_eq!(client.call(8, name, args.clone()), receipt);
        let mut race = args.clone();
        race["request_id"] = json!("competing");
        assert_eq!(client.call(9, name, race)["status"], "queued");
        assert!(db.consume().unwrap());
        assert!(db.consume().unwrap_err().contains("stale version"));
        drop(client);
        let mut resumed = start(true);
        assert_eq!(resumed.call(10, name, args.clone())["status"], "applied");
        args["run"] = json!(2);
        reject(&mut resumed, args);
        let s = db.snapshot().unwrap();
        assert_eq!(s.issues.len(), 1);
        assert_eq!(s.claims().len(), 1);
        let issue = &s.issues[&9];
        assert_eq!(issue.phase, Phase::Planning);
        if revise {
            assert_eq!(issue.revision, 1);
            assert_eq!(issue.intent, intent);
            assert!(issue.previous_decisions.contains("initial"));
            assert_eq!(s.links["revision"], 9);
            assert_eq!(s.runs[&2].parent, None);
            assert!(s.pending.values().any(|e| matches!(
                e,
                Effect::Launch {
                    run: 2,
                    resume: None,
                    ..
                }
            )));
        } else if reroute {
            assert_eq!(s.runs[&1].model, Model::Sol);
            assert_eq!(s.runs[&2].model, Model::Astra);
            assert!(s.pending.values().any(
                |e| matches!(e,Effect::Launch{run:2,resume:None,spec,..} if spec.effort=="high")
            ));
        } else {
            assert_eq!(issue.revision, 0);
            assert_eq!(s.runs[&2].parent, Some(1));
            assert!(s.feedback[&1].contains("2. Use synthetic data"));
            assert!(s
                .pending
                .values()
                .any(|e| matches!(e,Effect::Launch{run:2,resume:Some(v),..} if v==&session)));
        }
        db.verify_replay().unwrap();
    }
}

#[test]
fn blocked_revision_rejects_rejected_material_and_reference() {
    use dev_cli::factory::{
        hash, Actor, Command, Effect, Envelope, Intent, Model, Recovery, Report,
    };

    let (dir, mut db, _) = fixture();
    let root = dir.path();
    let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tools/dev-cli/factory-policy.example.json");
    let approvals = root.join("approvals.json");
    let port = root.join("port");
    fs::write(
        &port,
        json!({"project":"demo","repository":root,"retired":[]}).to_string(),
    )
    .unwrap();
    let current = Intent {
        artifact: None,
        outcome: "Current scope".into(),
        constraints: "Local only".into(),
        criteria: ["current".into()].into(),
    };
    let rejected = Intent {
        artifact: None,
        outcome: "Rejected material".into(),
        constraints: "Local only".into(),
        criteria: ["rejected".into()].into(),
    };
    let rejected_text = serde_json::to_string(&rejected).unwrap();
    let fresh = Intent {
        artifact: None,
        outcome: "Fresh material".into(),
        constraints: "Local only".into(),
        criteria: ["fresh".into()].into(),
    };
    let send = |db: &mut Store, id: &str, actor, command| {
        let version = db.snapshot().unwrap().version;
        db.apply(&Envelope {
            schema: 1,
            id: id.into(),
            source: "fixture".into(),
            expected: Some(version),
            actor,
            at: std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_secs(),
            command,
        })
        .unwrap();
    };
    send(
        &mut db,
        "propose-rejected",
        Actor::Worker,
        Command::Propose {
            key: "rejected-proposal".into(),
            text: rejected_text.clone(),
        },
    );
    send(
        &mut db,
        "reject-proposal",
        Actor::Dot,
        Command::Reject {
            decision: "spent-rejection-ref".into(),
            proposal: Some("rejected-proposal".into()),
            idea: rejected_text.clone(),
            rationale: "Keep the agreed scope".into(),
        },
    );
    send(
        &mut db,
        "agree-current",
        Actor::Dot,
        Command::Agree {
            routing: Default::default(),
            issue: 9,
            intent: current.clone(),
            digest: hash(&current),
            decision: "initial-agreement".into(),
            priority: 1,
            head: "main".into(),
            proposal: None,
        },
    );
    let (operation, effect) = db.service_claim().unwrap().unwrap();
    assert!(matches!(effect, Effect::Launch { run: 1, .. }));
    let binding =
        dev_cli::factory::codex::Binding::new(1, "revision-thread".into(), "revision-turn".into())
            .unwrap();
    db.bind(&operation, &json!(binding).to_string()).unwrap();
    send(
        &mut db,
        "start-current",
        Actor::Provider,
        Command::Observe {
            run: 1,
            report: binding.started(Model::Sol),
        },
    );
    send(
        &mut db,
        "block-current",
        Actor::Provider,
        Command::Observe {
            run: 1,
            report: Report::Blocked("needs a fresh plan".into()),
        },
    );
    send(
        &mut db,
        "propose-fresh",
        Actor::Worker,
        Command::Propose {
            key: "fresh-proposal".into(),
            text: serde_json::to_string(&fresh).unwrap(),
        },
    );
    let before = db.snapshot().unwrap();
    let mut client = Client::options(
        &root.join("state.db"),
        &policy,
        &approvals,
        "--dot",
        Some(&port),
        true,
    );
    let current_digest = hash(&current);
    let exact_args = json!({
        "request_id":"revision-rejected-material",
        "expected_version":before.version,
        "issue":9,
        "task":"plan",
        "run":1,
        "current_digest":current_digest.clone(),
        "proposal":"rejected-proposal",
        "digest":hash(&rejected),
        "owner_decision":"fresh-owner-decision"
    });
    let exact_response = client.request_raw(
        2,
        "tools/call",
        json!({"name":"live_revise_blocked_issue","arguments":exact_args}),
    );
    assert!(tool_call_failed(&exact_response), "{exact_response}");
    assert!(db
        .mailbox_status("foreman-mcp", "revision-rejected-material")
        .unwrap()
        .is_none());
    assert_eq!(db.snapshot().unwrap(), before);

    let reused_args = json!({
        "request_id":"revision-reused-rejection-ref",
        "expected_version":before.version,
        "issue":9,
        "task":"plan",
        "run":1,
        "current_digest":current_digest.clone(),
        "proposal":"fresh-proposal",
        "digest":hash(&fresh),
        "owner_decision":"spent-rejection-ref"
    });
    let reused_response = client.request_raw(
        3,
        "tools/call",
        json!({"name":"live_revise_blocked_issue","arguments":reused_args}),
    );
    assert!(tool_call_failed(&reused_response), "{reused_response}");
    assert!(db
        .mailbox_status("foreman-mcp", "revision-reused-rejection-ref")
        .unwrap()
        .is_none());
    assert_eq!(db.snapshot().unwrap(), before);

    for (id, proposal, revision, decision) in [
        (
            "direct-rejected-material",
            "rejected-proposal",
            rejected.clone(),
            "fresh-owner-decision",
        ),
        (
            "direct-reused-rejection-ref",
            "fresh-proposal",
            fresh.clone(),
            "spent-rejection-ref",
        ),
    ] {
        let input = Envelope {
            schema: 1,
            id: id.into(),
            source: "fixture-direct".into(),
            expected: Some(before.version),
            actor: Actor::Dot,
            at: 0,
            command: Command::RecoverTask {
                issue: 9,
                key: "plan".into(),
                run: 1,
                action: Recovery::Revise {
                    current_digest: current_digest.clone(),
                    proposal: proposal.into(),
                    digest: hash(&revision),
                    owner_decision: decision.into(),
                },
            },
        };
        assert!(db.apply(&input).is_err());
        assert_eq!(db.snapshot().unwrap(), before);
    }

    let stale_args = json!({
        "request_id":"revision-stale-version",
        "expected_version":before.version.saturating_sub(1),
        "issue":9,
        "task":"plan",
        "run":1,
        "current_digest":current_digest.clone(),
        "proposal":"fresh-proposal",
        "digest":hash(&fresh),
        "owner_decision":"another-fresh-owner-decision"
    });
    let stale_response = client.request_raw(
        4,
        "tools/call",
        json!({"name":"live_revise_blocked_issue","arguments":stale_args}),
    );
    assert!(tool_call_failed(&stale_response), "{stale_response}");
    assert!(db
        .mailbox_status("foreman-mcp", "revision-stale-version")
        .unwrap()
        .is_none());
    assert_eq!(db.snapshot().unwrap(), before);

    let fresh_args = json!({
        "request_id":"revision-fresh-material",
        "expected_version":before.version,
        "issue":9,
        "task":"plan",
        "run":1,
        "current_digest":current_digest.clone(),
        "proposal":"fresh-proposal",
        "digest":hash(&fresh),
        "owner_decision":"fresh-owner-decision"
    });
    let queued = client.call(5, "live_revise_blocked_issue", fresh_args.clone());
    assert_eq!(queued["status"], "queued");
    assert_eq!(
        client.call(6, "live_revise_blocked_issue", fresh_args.clone()),
        queued
    );
    let mut conflicting = fresh_args.clone();
    conflicting["owner_decision"] = json!("conflicting-owner-decision");
    let conflict_response = client.request_raw(
        7,
        "tools/call",
        json!({"name":"live_revise_blocked_issue","arguments":conflicting}),
    );
    assert!(tool_call_failed(&conflict_response), "{conflict_response}");
    assert!(db.consume().unwrap());
    assert_eq!(
        db.mailbox_status("foreman-mcp", "revision-fresh-material")
            .unwrap()
            .unwrap()
            .1,
        "applied"
    );
    assert_eq!(db.snapshot().unwrap().issues[&9].intent, fresh);
    assert_eq!(db.snapshot().unwrap().links["fresh-proposal"], 9);
    assert_eq!(db.snapshot().unwrap().issues[&9].revision, 1);
    drop(client);
    drop(db);

    let db = Store::open_existing(
        &root.join("state.db"),
        serde_json::from_slice(&fs::read(&policy).unwrap()).unwrap(),
    )
    .unwrap();
    assert_eq!(
        db.snapshot().unwrap().rejections["spent-rejection-ref"].idea,
        rejected_text
    );
    assert_eq!(db.snapshot().unwrap().issues[&9].intent, fresh);
    db.verify_replay().unwrap();
}
#[derive(Clone, Copy, PartialEq)]
enum Scenario {
    Normal,
    LateBinding,
    Stale,
    QaHold,
}

type Views = std::collections::BTreeSet<String>;

#[test]
fn exhausted_code_retry_is_one_shot() {
    let mut seen = Views::new();
    for bound in [false, true] {
        retry_fixture(Scenario::Normal, bound, &mut seen);
        retry_fixture(Scenario::Stale, bound, &mut seen);
    }
    retry_fixture(Scenario::LateBinding, false, &mut seen);
    assert_eq!(seen.len(), 14, "{seen:?}");
    if let Some(path) = std::env::var_os("FACTORY_MCP_VECTORS") {
        let expected: Views = fs::read_to_string(path)
            .unwrap()
            .lines()
            .filter_map(|line| line.strip_prefix("view = <<")?.strip_suffix(">>"))
            .map(|row| {
                serde_json::from_str::<Value>(&format!("[{row}]"))
                    .unwrap()
                    .to_string()
            })
            .collect();
        assert_eq!(seen, expected);
    }
}

#[test]
fn qa_queue_marks_holds_and_preserves_the_assignment() {
    retry_fixture(Scenario::QaHold, true, &mut Views::new());
}

fn retry_fixture(scenario: Scenario, bound: bool, seen: &mut Views) {
    let qa = scenario == Scenario::QaHold;
    use dev_cli::factory::{Actor, Command, Envelope, Report, Status};
    let (dir, mut db, _) = fixture();
    let root = dir.path();
    let port = root.join("port");
    fs::write(
        &port,
        json!({"project":"demo","repository":root,"retired":[]}).to_string(),
    )
    .unwrap();
    let mut client = Client::options(
        &root.join("state.db"),
        &Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../tools/dev-cli/factory-policy.example.json"),
        &root.join("approvals.json"),
        "--dot",
        Some(&port),
        true,
    );
    let mut at = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let send = |db: &mut Store, at, command| {
        let v = db.snapshot().unwrap().version;
        db.apply(&Envelope {
            actor: Actor::Provider,
            command,
            expected: Some(v),
            at,
            id: format!("step-{v}"),
            ..fixture_data::agree(1)
        })
        .unwrap();
    };
    let mut start = fixture_data::agree(1);
    start.at = at;
    if qa {
        let Command::Agree { head, .. } = &mut start.command else {
            unreachable!()
        };
        *head = "a".repeat(40);
    }
    db.apply(&start).unwrap();
    db.service_claim().unwrap().unwrap();
    send(
        &mut db,
        at,
        Command::Observe {
            run: 1,
            report: Report::Plan(fixture_data::plan()),
        },
    );
    let mut last = String::new();
    for (run, delay) in [(2, 30), (3, 120), (4, 0)] {
        last = db.service_claim().unwrap().unwrap().0;
        if run == 4 && bound {
            let binding =
                dev_cli::factory::codex::Binding::new(run, "worker".into(), "turn".into()).unwrap();
            db.bind(&last, &json!(binding).to_string()).unwrap();
            send(
                &mut db,
                at,
                Command::Observe {
                    run,
                    report: binding.started(dev_cli::factory::Model::Luna),
                },
            );
        }
        if run == 4 && qa {
            db.record_question(run, "MAC_QA verify staged candidate")
                .unwrap();
            send(
                &mut db,
                at,
                Command::Observe {
                    run,
                    report: Report::Blocked("need simulator".into()),
                },
            );
            let queue = client.call(50, "live_list_qa_requests", json!({}));
            let row = &queue["requests"][0];
            assert_eq!(row["assigned_head"], "a".repeat(40));
            assert_eq!(row["reportable"], true);
            let mut evidence = json!({"request_id":"qa","expected_version":queue["version"],"issue":1,"task":"a","run":4,
                "assigned_head":"b".repeat(40),"tested":"c".repeat(40),"verdict":"pass","evidence":"offline"});
            let report = |client: &mut Client, args: &Value| {
                client.request(
                    51,
                    "tools/call",
                    json!({"name":"live_report_qa","arguments":args}),
                )
            };
            assert_eq!(report(&mut client, &evidence)["isError"], true);
            db.apply(&Envelope {
                at,
                id: "hold".into(),
                expected: Some(db.snapshot().unwrap().version),
                command: Command::Hold {
                    issue: 1,
                    reason: "release hold".into(),
                },
                ..fixture_data::agree(1)
            })
            .unwrap();
            let held = client.call(52, "live_list_qa_requests", json!({}));
            assert_eq!(held["requests"][0]["reportable"], false);
            evidence["expected_version"] = held["version"].clone();
            evidence["assigned_head"] = row["assigned_head"].clone();
            assert_eq!(report(&mut client, &evidence)["isError"], true);
            assert!(db.snapshot().unwrap().paused.contains(&1));
            return;
        }
        send(
            &mut db,
            at,
            Command::Observe {
                run,
                report: Report::Transient,
            },
        );
        at += delay;
        send(&mut db, at, Command::Tick);
    }
    let s = db.snapshot().unwrap();
    let mut project = |db: &Store, client: &mut Client, sends: usize| {
        let state = db.snapshot().unwrap();
        let receipt = client.call(70, "live_get_request", json!({"request_id":"once"}));
        let blockers = client.call(71, "live_get_blockers", json!({}));
        let mode = blockers["blockers"][0]["recovery"]
            .as_str()
            .unwrap_or("none");
        let v = json!([
            u8::from(state.runs[&4].started.is_some()),
            receipt["status"],
            mode,
            state.claims().len(),
            state.runs.len() - 4,
            sends,
            state.issues[&1].tasks["a"].retries
        ])
        .to_string();
        seen.insert(v.clone());
        v
    };
    let initial = project(&db, &mut client, 0);
    let name = "live_resolve_stopped_task";
    let mut args = json!({"issue":1,"task":"a","run":4,"request_id":"once","expected_version":s.version,"rationale":"VM recovered"});
    assert_eq!(
        client.call(4, "live_get_blockers", json!({}))["blockers"][0]["category"],
        "Retry"
    );
    assert_eq!(
        client.call(40, "live_get_blockers", json!({}))["blockers"][0]["recovery"],
        "retry_once"
    );
    let reject = |client: &mut Client, a: Value| {
        let result = client.request(5, "tools/call", json!({"name":name,"arguments":a}));
        assert_eq!(result["isError"], true, "{result}");
        result
    };
    assert!(reject(&mut client, args.clone())
        .to_string()
        .contains("current confirmed stopped"));
    args["retry_once"] = json!({"revision":s.issues[&1].revision,"digest":s.issues[&1].digest,"head":"main","readiness":"qualified VM observation 1735"});
    for (key, value) in [
        ("expected_version", json!(0)),
        ("run", json!(3)),
        ("task", json!("other")),
        ("issue", json!(2)),
    ] {
        let mut bad = args.clone();
        bad[key] = value;
        reject(&mut client, bad);
    }
    for (key, value) in [
        ("head", json!("old")),
        ("digest", json!("other")),
        ("revision", json!(99)),
        ("readiness", json!(" ")),
    ] {
        let mut bad = args.clone();
        bad["retry_once"][key] = value;
        reject(&mut client, bad);
    }
    assert_eq!(initial, project(&db, &mut client, 0));
    let receipt = client.call(6, name, args.clone());
    assert_eq!(receipt["status"], "queued");
    let queued = project(&db, &mut client, 0);
    assert_eq!(client.call(7, name, args.clone()), receipt);
    assert_eq!(queued, project(&db, &mut client, 0));
    if scenario == Scenario::Stale {
        send(&mut db, at, Command::Tick);
        assert!(db.consume().unwrap_err().contains("stale version"));
        project(&db, &mut client, 0);
        db.verify_replay().unwrap();
        return;
    }
    if scenario == Scenario::LateBinding {
        let binding =
            dev_cli::factory::codex::Binding::new(4, "late".into(), "turn".into()).unwrap();
        db.bind(&last, &json!(binding).to_string()).unwrap();
        project(&db, &mut client, 0);
        assert!(db.consume().unwrap_err().contains("binding mismatch"));
        project(&db, &mut client, 0);
        assert!(!db.consume().unwrap());
        assert_eq!(db.snapshot().unwrap(), s);
        args["request_id"] = json!("later");
        reject(&mut client, args);
        db.verify_replay().unwrap();
        return;
    }
    assert!(db.consume().unwrap());
    assert_eq!(client.call(8, name, args.clone())["status"], "applied");
    let next = db.snapshot().unwrap();
    assert_eq!(next.runs[&5].parent, Some(4));
    assert_eq!(next.issues[&1].tasks["a"].retries, 2);
    project(&db, &mut client, 0);
    let (_, effect) = db.service_claim().unwrap().unwrap();
    assert!(matches!(
        effect,
        dev_cli::factory::Effect::Launch { run: 5, .. }
    ));
    assert!(db.service_claim().unwrap().is_none());
    project(&db, &mut client, 1);
    send(
        &mut db,
        at,
        Command::Observe {
            run: 5,
            report: Report::Transient,
        },
    );
    send(&mut db, at + 300, Command::Tick);
    project(&db, &mut client, 1);
    let end = db.snapshot().unwrap();
    assert_eq!(end.runs.len(), 5);
    assert_eq!(
        client.call(41, "live_get_blockers", json!({}))["blockers"][0]["recovery"],
        "inspect"
    );
    assert!(matches!(
        end.issues[&1].tasks["a"].status,
        Status::Blocked(_)
    ));
    args["run"] = json!(5);
    args["expected_version"] = json!(end.version);
    reject(&mut client, args.clone());
    args["request_id"] = json!("again");
    reject(&mut client, args);
    db.verify_replay().unwrap();
}

#[allow(dead_code)]
mod fixture_data {
    pub use data::*;
    use dev_cli::factory::*;
    use std::collections::{BTreeMap, BTreeSet};
    mod data {
        include!("../../../tools/dev-cli/src/factory/fixtures.rs");
    }
}
