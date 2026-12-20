//! Exercise the real MCP process and use an independent scheduler connection
//! to commit work while the stdio client is idle.
use dev_cli::factory::store::Store;
use serde_json::{json, Value};
use std::{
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
        self.send(json!({"jsonrpc":"2.0","id":id,"method":method,"params":params}));
        let response = self.receive();
        assert_eq!(response["id"], id, "{response}");
        assert!(response.get("error").is_none(), "{response}");
        response["result"].clone()
    }

    fn call(&mut self, id: u64, name: &str, args: Value) -> Value {
        let result = self.request(id, "tools/call", json!({"name":name,"arguments":args}));
        assert_eq!(result["isError"], false, "{result}");
        serde_json::from_str(result["content"][0]["text"].as_str().unwrap()).unwrap()
    }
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
fn dot_reads_verified_activity_on_demand_without_alerts_or_provider_ids() {
    use dev_cli::factory::{
        codex::Binding, store::ActivityKind, Actor, Command, Envelope, Intent, Model, Report,
    };

    let (dir, mut store, _) = fixture();
    let intent = Intent {
        artifact: None,
        outcome: "Read worker activity".into(),
        constraints: "No provider data".into(),
        criteria: ["Preserve worker ownership".into()].into(),
    };
    let digest = dev_cli::factory::hash(&intent);
    store
        .apply(&Envelope {
            schema: 1,
            source: "fixture".into(),
            id: "agree-activity".into(),
            actor: Actor::Dot,
            at: 1,
            expected: Some(0),
            command: Command::Agree {
                routing: Default::default(),
                issue: 1,
                digest,
                intent,
                decision: "activity-decision".into(),
                priority: 1,
                head: "main".into(),
                proposal: None,
            },
        })
        .unwrap();
    let (key, _) = store.service_claim().unwrap().unwrap();
    let binding = Binding::new(1, "private-thread-id".into(), "private-turn-id".into()).unwrap();
    let session = serde_json::to_string(&binding).unwrap();
    store.bind(&key, &session).unwrap();
    let state = store.snapshot().unwrap();
    store
        .apply(&Envelope {
            schema: 1,
            source: "fixture".into(),
            id: "started-activity".into(),
            actor: Actor::Provider,
            at: state.now,
            expected: Some(state.version),
            command: Command::Observe {
                run: 1,
                report: Report::Started {
                    session,
                    model: Model::Sol,
                },
            },
        })
        .unwrap();
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    store
        .start_activity(&binding, now_ms.saturating_sub(60_000), false)
        .unwrap();
    store
        .observe_activity(
            &binding,
            now_ms.saturating_sub(30_000),
            ActivityKind::ToolStarted,
        )
        .unwrap();
    let events_before = store.event_head().unwrap();

    let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tools/dev-cli/factory-policy.example.json");
    let approvals = dir.path().join("approvals.json");
    let mut dot = Client::launch(&dir.path().join("state.db"), &policy, &approvals, "--dot");
    let catalog = dot.request(2, "tools/list", json!({}));
    let tool = catalog["tools"]
        .as_array()
        .unwrap()
        .iter()
        .find(|tool| tool["name"] == "live_get_activity")
        .unwrap();
    assert_eq!(tool["annotations"]["readOnlyHint"], true);
    let activity = dot.call(3, "live_get_activity", json!({}));
    assert_eq!(activity["runs"][0]["issue"], 1);
    assert_eq!(activity["runs"][0]["task"], "plan");
    assert_eq!(activity["runs"][0]["status"], "productive");
    assert_eq!(activity["runs"][0]["tool_running"], true);
    assert_eq!(activity["counts"]["productive"], 1);
    assert_eq!(dot.call(4, "live_get_activity", json!({})), activity);
    assert_eq!(store.event_head().unwrap(), events_before);
    let text = activity.to_string();
    assert!(!text.contains("private-thread-id"));
    assert!(!text.contains("private-turn-id"));
    assert!(!text.contains("private-item-id"));

    let mut viewer = Client::launch(&dir.path().join("state.db"), &policy, Path::new(""), "");
    let catalog = viewer.request(2, "tools/list", json!({}));
    assert!(!catalog["tools"]
        .as_array()
        .unwrap()
        .iter()
        .any(|tool| tool["name"] == "get_activity" || tool["name"] == "live_get_activity"));
    drop(viewer);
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
            assert_eq!(entries.len(), 13);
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
fn recovery_is_explicit_scoped_and_replay_safe() {
    use dev_cli::factory::{hash, Actor, Command, Effect, Envelope, Intent, Model, Phase, Report};
    for (revise, reroute) in [(false, false), (true, false), (false, true)] {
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
