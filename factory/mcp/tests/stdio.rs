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
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_factory-mcp"));
        cmd.args([db, policy]);
        if !approvals.as_os_str().is_empty() {
            cmd.arg("--foreman").arg(approvals);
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
        outcome: "Filter dates".into(),
        constraints: "Local only".into(),
        criteria: ["inclusive".into()].into(),
    };
    send(
        &mut store,
        Actor::Dot,
        Command::Agree {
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
    let blocked = restarted.call(3, "get_blockers", json!({}));
    assert_eq!(
        blocked["blockers"],
        json!([{"issue":1,"task":"plan","kind":"Blocked","category":"Provider","run":1,"question":"May I use synthetic data?"}])
    );
    assert!(store.snapshot().unwrap().claims().is_empty());
    let policy = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tools/dev-cli/factory-policy.example.json");
    let mut viewer = Client::start(&dir.path().join("state.db"), &policy, Path::new(""));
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
    store.verify_replay().unwrap();
}
