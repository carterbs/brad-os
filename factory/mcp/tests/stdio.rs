//! Exercise the real MCP process and use an independent scheduler connection
//! to commit work while the stdio client is idle.
use dev_cli::factory::{store::Store, *};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{BufRead, BufReader, Write},
    net::{TcpListener, TcpStream},
    path::Path,
    process::{Child, Command as Process, Stdio},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc::{self, Receiver},
        Arc, Mutex,
    },
    thread,
    time::Duration,
};
use tungstenite::{accept, Error as WsError, Message, WebSocket};

#[path = "../../../tools/dev-cli/src/factory/fixtures.rs"]
mod fixtures;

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
        let mut cmd = Process::new(env!("CARGO_BIN_EXE_factory-mcp"));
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
        let server = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        Self::connect(server)
    }

    fn dot_with_models(
        db: &Path,
        policy: &Path,
        approvals: &Path,
        port: &Path,
        models: &Path,
    ) -> Self {
        let server = Process::new(env!("CARGO_BIN_EXE_factory-mcp"))
            .args([
                db.as_os_str(),
                policy.as_os_str(),
                std::ffi::OsStr::new("--dot"),
                approvals.as_os_str(),
                std::ffi::OsStr::new("--accept"),
                port.as_os_str(),
                std::ffi::OsStr::new("--recovery"),
                std::ffi::OsStr::new("--models"),
                models.as_os_str(),
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        Self::connect(server)
    }

    fn connect(mut server: Child) -> Self {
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
fn trusted_model_override_is_versioned_idempotent_and_read_back_from_the_mailbox() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let db_path = root.join("state.db");
    let policy_path = root.join("policy.json");
    let approvals = root.join("approvals.json");
    let port = root.join("port.json");
    let agents = root.join("agents.toml");
    let mut policy = fixtures::policy();
    policy
        .runners
        .get_mut("local")
        .unwrap()
        .efforts
        .insert("high".into());
    fs::write(&policy_path, serde_json::to_vec(&policy).unwrap()).unwrap();
    fs::write(&approvals, r#"{"project":"demo","decisions":[]}"#).unwrap();
    fs::write(
        &port,
        format!(r#"{{"project":"demo","repository":"{}","retired":[]}}"#, root.display()),
    )
    .unwrap();
    for role in ["foreman", "planner", "worker", "inspector", "integrator"] {
        fs::write(root.join(format!("{role}.md")), format!("{role} prompt")).unwrap();
    }
    fs::write(
        &agents,
        r#"repo='owner/demo'
base='main'
endpoint='ws://127.0.0.1:4500'
[roles.foreman]
model='gpt-5.4'
tier='Sol'
effort='medium'
prompt='foreman.md'
[roles.planner]
model='gpt-5.4'
tier='Sol'
effort='medium'
prompt='planner.md'
[roles.worker]
model='gpt-5.4-mini'
tier='Luna'
effort='medium'
prompt='worker.md'
[[roles.worker.capabilities]]
tier='Astra'
model='gpt-5.4'
effort='high'
[roles.inspector]
model='gpt-5.4'
tier='Sol'
effort='medium'
prompt='inspector.md'
[roles.integrator]
model='gpt-5.4'
tier='Sol'
effort='medium'
prompt='integrator.md'
"#,
    )
    .unwrap();

    let mut store = Store::open(&db_path, policy.clone()).unwrap();
    store.service_init("model-override-fixture").unwrap();
    let mut agreement = fixtures::agree(1);
    agreement.at = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    store.apply(&agreement).unwrap();
    let state = store.snapshot().unwrap();
    store
        .apply(&dev_cli::factory::Envelope {
            source: "fixture".into(),
            id: "queue-the-task".into(),
            actor: dev_cli::factory::Actor::Dot,
            expected: Some(state.version),
            at: state.now + 1,
            schema: 1,
            command: dev_cli::factory::Command::Capacity {
                limit: 0,
                runners: BTreeMap::from([("local".into(), 0)]),
            },
        })
        .unwrap();
    let state = store.snapshot().unwrap();
    store
        .apply(&dev_cli::factory::Envelope {
            source: "scripted-provider".into(),
            id: "planner-stop".into(),
            actor: dev_cli::factory::Actor::Provider,
            expected: Some(state.version),
            at: state.now + 1,
            schema: 1,
            command: dev_cli::factory::Command::Observe {
                run: 1,
                report: dev_cli::factory::Report::Plan(fixtures::plan()),
            },
        })
        .unwrap();
    let before = store.snapshot().unwrap();
    assert!(matches!(before.issues[&1].tasks["a"].status, Status::Ready { .. }));
    assert!(before.runs.values().all(|run| run.key != "a"));
    drop(store);

    let mut client = Client::dot_with_models(&db_path, &policy_path, &approvals, &port, &agents);
    let listed = client.request(2, "tools/list", json!({}));
    assert!(listed["tools"].as_array().unwrap().iter().any(|tool| {
        tool["name"] == "live_override_task_model" && tool["annotations"]["readOnlyHint"] == false
    }));
    let request = json!({
        "request_id":"override-1",
        "expected_version":before.version,
        "issue":1,
        "task":"a",
        "target":{"state":"queued"},
        "model":"Astra",
        "effort":"high",
        "reason":"The Luna assignment has stalled; checkpoint and hand off this task."
    });
    assert_eq!(
        client.call(3, "live_override_task_model", request.clone())["status"],
        "queued"
    );
    let queued = client.call(4, "live_get_request", json!({"request_id":"override-1"}));
    assert_eq!(queued["status"], "queued");
    assert_eq!(queued["override"]["actor"], "Dot");
    assert_eq!(queued["override"]["requested"]["tier"], "Astra");
    assert_eq!(queued["override"]["requested"]["effort"], "high");
    assert_eq!(queued["override"]["requested"]["provider_model"], "gpt-5.4");
    assert_eq!(queued["override"]["actual"]["provider_model"], Value::Null);
    assert_eq!(queued["override"]["handoff"]["previous_run"], Value::Null);

    let mut service_store = Store::open_existing(&db_path, policy.clone()).unwrap();
    assert!(service_store.consume().unwrap());
    let accepted = service_store.snapshot().unwrap();
    assert_eq!(accepted.claims().len(), 0);
    assert_eq!(
        accepted.overrides["override-1"].status,
        dev_cli::factory::OverrideStatus::Queued
    );
    let applied = client.call(5, "live_get_request", json!({"request_id":"override-1"}));
    assert_eq!(applied["status"], "applied");
    assert_eq!(applied["override"]["handoff"]["status"], "queued");
    assert_eq!(
        client.call(6, "live_override_task_model", request.clone())["status"],
        "applied"
    );

    let mut conflict_args = request.clone();
    conflict_args["reason"] = json!("different request body");
    let conflict = client.request(
        7,
        "tools/call",
        json!({
            "name":"live_override_task_model",
            "arguments":conflict_args
        }),
    );
    assert_eq!(conflict["isError"], true);
    let mut stale_args = request.clone();
    stale_args["request_id"] = json!("stale-override");
    let stale = client.request(
        8,
        "tools/call",
        json!({
            "name":"live_override_task_model",
            "arguments":stale_args
        }),
    );
    assert_eq!(stale["isError"], true);
    let mut unsupported_args = request.clone();
    unsupported_args["request_id"] = json!("unsupported");
    unsupported_args["expected_version"] = json!(accepted.version);
    unsupported_args["effort"] = json!("xhigh");
    let unsupported = client.request(
        9,
        "tools/call",
        json!({
            "name":"live_override_task_model",
            "arguments":unsupported_args
        }),
    );
    assert_eq!(unsupported["isError"], true);
    assert_eq!(service_store.snapshot().unwrap().claims().len(), 0);
    assert!(service_store
        .mailbox_status("foreman-mcp", "stale-override")
        .unwrap()
        .is_none());

    let snapshot = service_store.snapshot().unwrap();
    service_store
        .apply(&dev_cli::factory::Envelope {
            source: "fixture".into(),
            id: "restore-capacity".into(),
            actor: dev_cli::factory::Actor::Dot,
            expected: Some(snapshot.version),
            at: snapshot.now + 1,
            schema: 1,
            command: dev_cli::factory::Command::Capacity {
                limit: 5,
                runners: BTreeMap::from([("local".into(), 5)]),
            },
        })
        .unwrap();
    let launching = service_store.snapshot().unwrap();
    assert_eq!(launching.overrides["override-1"].successor_run, Some(2));
    assert_eq!(launching.runs[&2].model, dev_cli::factory::Model::Astra);
    assert_eq!(launching.runs[&2].effort, "high");

    let binding = dev_cli::factory::codex::Binding::new(
        2,
        "confirmed-stopped-thread".into(),
        "confirmed-stopped-turn".into(),
    )
    .unwrap();
    let snapshot = service_store.snapshot().unwrap();
    service_store
        .apply(&dev_cli::factory::Envelope {
            source: "scripted-provider".into(),
            id: "queued-successor-start".into(),
            actor: dev_cli::factory::Actor::Provider,
            expected: Some(snapshot.version),
            at: snapshot.now + 1,
            schema: 1,
            command: dev_cli::factory::Command::Observe {
                run: 2,
                report: binding.started_settings(
                    dev_cli::factory::Model::Astra,
                    "gpt-5.4",
                    "high",
                ),
            },
        })
        .unwrap();
    let snapshot = service_store.snapshot().unwrap();
    service_store
        .apply(&dev_cli::factory::Envelope {
            source: "scripted-provider".into(),
            id: "confirmed-stopped".into(),
            actor: dev_cli::factory::Actor::Provider,
            expected: Some(snapshot.version),
            at: snapshot.now + 1,
            schema: 1,
            command: dev_cli::factory::Command::Observe {
                run: 2,
                report: dev_cli::factory::Report::Blocked(
                    "stopped with retained partial work".into(),
                ),
            },
        })
        .unwrap();
    let stopped = service_store.snapshot().unwrap();
    assert!(stopped.runs[&2].stopped.is_some());
    let stopped_request = json!({
        "request_id":"stopped-override",
        "expected_version":stopped.version,
        "issue":1,
        "task":"a",
        "target":{"state":"stopped","run":2},
        "model":"Luna",
        "effort":"medium",
        "reason":"Resume the exact confirmed stopped run with its saved session."
    });
    assert_eq!(
        client.call(10, "live_override_task_model", stopped_request)["status"],
        "queued"
    );
    assert!(service_store.consume().unwrap());
    let resumed = service_store.snapshot().unwrap();
    assert_eq!(resumed.overrides["stopped-override"].previous_run, Some(2));
    assert_eq!(resumed.overrides["stopped-override"].successor_run, Some(3));
    assert_eq!(
        resumed.overrides["stopped-override"].status,
        dev_cli::factory::OverrideStatus::SuccessorLaunching
    );
    assert_eq!(resumed.runs[&3].parent, Some(2));
    assert_eq!(resumed.runs[&3].model, dev_cli::factory::Model::Luna);
    assert_eq!(resumed.runs[&3].effort, "medium");
    let saved_binding = serde_json::to_string(&binding).unwrap();
    assert!(resumed.pending.values().any(|effect| matches!(
        effect,
        dev_cli::factory::Effect::Launch { run: 3, resume: Some(session), .. }
            if session == &saved_binding
    )));
    assert_eq!(resumed.issues[&1].tasks["a"].spec.model, dev_cli::factory::Model::Luna);
    assert_eq!(resumed.claims().len(), 1);
    let readback = client.call(11, "live_get_request", json!({"request_id":"stopped-override"}));
    assert_eq!(readback["override"]["handoff"]["previous_run"], 2);
    assert_eq!(readback["override"]["handoff"]["successor_run"], 3);
    assert_eq!(readback["override"]["actual"]["tier"], Value::Null);
    drop(client);

    let mut unauthenticated = Client::start(&db_path, &policy_path, &approvals);
    let listed = unauthenticated.request(2, "tools/list", json!({}));
    assert!(!listed["tools"].as_array().unwrap().iter().any(|tool| {
        tool["name"] == "override_task_model"
    }));
    unauthenticated.send(json!({
        "jsonrpc":"2.0","id":3,"method":"tools/call",
        "params":{"name":"override_task_model","arguments":{}}
    }));
    assert_eq!(unauthenticated.receive()["error"]["code"], -32602);
}

#[derive(Debug, Default)]
struct ProviderFixture {
    next_thread: usize,
    turns: BTreeMap<String, String>,
    interrupted: bool,
    resumed: bool,
    interrupt_count: usize,
    resume_count: usize,
    ambiguous_interrupt: bool,
    resumed_prompt: Option<Value>,
    retained_transcript_seen: bool,
    methods: Vec<String>,
}

fn respond(ws: &mut WebSocket<TcpStream>, request: &Value, result: Value) {
    ws.send(Message::text(
        json!({"id":request["id"],"result":result}).to_string(),
    ))
    .unwrap();
}

fn run_loopback_provider(
    listener: TcpListener,
    state: Arc<Mutex<ProviderFixture>>,
    stop: Arc<AtomicBool>,
) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        listener.set_nonblocking(true).unwrap();
        while !stop.load(Ordering::SeqCst) {
            match listener.accept() {
                Ok((stream, _)) => serve_provider_connection(stream, &state),
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(10));
                }
                Err(error) => panic!("loopback provider accept failed: {error}"),
            }
        }
    })
}

fn serve_provider_connection(stream: TcpStream, state: &Arc<Mutex<ProviderFixture>>) {
    stream
        .set_read_timeout(Some(Duration::from_millis(250)))
        .unwrap();
    let mut ws = accept(stream).unwrap();
    loop {
        let frame = match ws.read() {
            Ok(Message::Text(text)) => text,
            Ok(Message::Ping(_) | Message::Pong(_) | Message::Frame(_)) => continue,
            Ok(Message::Binary(_)) => panic!("loopback provider received a binary frame"),
            Ok(Message::Close(_)) => return,
            Err(WsError::Io(error))
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                continue
            }
            Err(_) => return,
        };
        let request: Value = serde_json::from_str(frame.as_str()).unwrap();
        let Some(method) = request["method"].as_str() else {
            continue;
        };
        if method == "initialized" {
            continue;
        }
        state.lock().unwrap().methods.push(method.to_owned());
        let params = &request["params"];
        let result = match method {
            "initialize" => json!({"userAgent":format!(
                "codex/{} synthetic-loopback",
                include_str!("../../../tools/dev-cli/src/factory/codex/CODEX_VERSION").trim()
            )}),
            "thread/start" => {
                assert_eq!(params["model"], "gpt-5.4-mini");
                assert_eq!(params["config"]["model_reasoning_effort"], "medium");
                let mut fixture = state.lock().unwrap();
                fixture.next_thread += 1;
                let thread_id = match fixture.next_thread {
                    1 => "luna-thread",
                    2 => "unrelated-thread",
                    _ => panic!("unexpected new worker thread"),
                };
                json!({
                    "thread":{"id":thread_id,"status":{"type":"idle"}},
                    "modelProvider":"openai","model":params["model"],
                    "reasoningEffort":"medium","cwd":params["cwd"],
                    "approvalPolicy":"on-request","approvalsReviewer":"user",
                    "sandbox":{"type":"workspaceWrite","networkAccess":false}
                })
            }
            "thread/resume" => {
                assert_eq!(params["threadId"], "luna-thread");
                assert_eq!(params["model"], "gpt-5.4");
                assert_eq!(params["config"]["model_reasoning_effort"], "high");
                let mut fixture = state.lock().unwrap();
                fixture.resumed = true;
                fixture.resume_count += 1;
                json!({
                    "thread":{"id":"luna-thread","status":{"type":"idle"}},
                    "modelProvider":"openai","model":"gpt-5.4",
                    "reasoningEffort":"high","cwd":params["cwd"],
                    "approvalPolicy":"on-request","approvalsReviewer":"user",
                    "sandbox":{"type":"workspaceWrite","networkAccess":false}
                })
            }
            "turn/start" => {
                let prompt: Value = serde_json::from_str(
                    params["input"][0]["text"].as_str().unwrap(),
                )
                .unwrap();
                let thread_id = params["threadId"].as_str().unwrap();
                let mut fixture = state.lock().unwrap();
                if thread_id == "luna-thread" && fixture.resumed {
                    assert_eq!(params["model"], "gpt-5.4");
                    assert_eq!(params["effort"], "high");
                    assert_eq!(prompt["issue"], 1);
                    assert_eq!(prompt["run"], 5);
                    assert_eq!(prompt["task"]["key"], "a");
                    fixture.resumed_prompt = Some(prompt);
                    fixture.turns.insert(thread_id.into(), "astra-turn".into());
                    json!({"turn":{"id":"astra-turn"}})
                } else {
                    let (expected_issue, expected_run, turn) = match thread_id {
                        "luna-thread" => (1, 2, "luna-turn"),
                        "unrelated-thread" => (2, 4, "unrelated-turn"),
                        _ => panic!("turn/start on unexpected thread"),
                    };
                    assert_eq!(prompt["issue"], expected_issue);
                    assert_eq!(prompt["run"], expected_run);
                    assert_eq!(prompt["task"]["key"], "a");
                    fixture.turns.insert(thread_id.into(), turn.into());
                    json!({"turn":{"id":turn}})
                }
            }
            "turn/interrupt" => {
                assert_eq!(params["threadId"], "luna-thread");
                assert_eq!(params["turnId"], "luna-turn");
                let mut fixture = state.lock().unwrap();
                fixture.interrupt_count += 1;
                let ambiguous = fixture.ambiguous_interrupt;
                if !ambiguous {
                    fixture.interrupted = true;
                }
                drop(fixture);
                if ambiguous {
                    ws.send(Message::text(
                        json!({
                            "id":request["id"],
                            "error":{"code":-32000,"message":"synthetic ambiguous send"}
                        })
                        .to_string(),
                    ))
                    .unwrap();
                    continue;
                }
                json!({})
            }
            "thread/read" => {
                let thread_id = params["threadId"].as_str().unwrap();
                let mut fixture = state.lock().unwrap();
                let turns = fixture.turns.get(thread_id).cloned().unwrap_or_else(|| {
                    panic!("read before thread launch: {thread_id}")
                });
                let original_interrupted = thread_id == "luna-thread" && fixture.interrupted;
                let idle_checkpoint = original_interrupted && !fixture.resumed;
                let original_turn = if thread_id == "luna-thread" {
                    "luna-turn"
                } else {
                    "unrelated-turn"
                };
                let retained = json!({
                    "id":original_turn,
                    "status":if original_interrupted {"interrupted"} else {"inProgress"},
                    "error":null,"itemsView":"full",
                    "items":[
                        {"type":"agentMessage","text":"synthetic retained patch; evidence: local check passed"},
                        {"type":"commandExecution","status":if original_interrupted {"completed"} else {"inProgress"}}
                    ]
                });
                let history = if thread_id == "luna-thread" && fixture.resumed {
                    fixture.retained_transcript_seen = true;
                    json!([
                        retained,
                        {"id":turns,"status":"inProgress","error":null,"itemsView":"full",
                         "items":[{"type":"commandExecution","status":"inProgress"}]}
                    ])
                } else {
                    json!([retained])
                };
                let status = if idle_checkpoint {
                    json!({"type":"idle"})
                } else {
                    json!({"type":"active","activeFlags":[]})
                };
                json!({"thread":{
                    "id":thread_id,
                    "status":status,
                    "turns":history
                }})
            }
            other => panic!("unexpected App Server method: {other}"),
        };
        respond(&mut ws, &request, result);
    }
}

#[test]
fn model_override_survives_service_restart_and_resumes_one_verified_successor() {
    use dev_cli::factory::{
        agents::Agents, service::Service, store::Store, Actor, Command, Envelope, Model, OverrideStatus,
        Report, RunPhase,
    };

    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let repo = root.join("repo");
    fs::create_dir(&repo).unwrap();
    let init = Process::new("git")
        .args(["init", "--initial-branch=main"])
        .current_dir(&repo)
        .output()
        .unwrap();
    assert!(init.status.success());

    let policy_path = root.join("policy.json");
    let approvals = root.join("approvals.json");
    let port = root.join("port.json");
    let manifest = root.join("agents.toml");
    let db_path = root.join("scheduler.db");
    let mut policy = fixtures::policy();
    let local = policy.runners.get_mut("local").unwrap();
    local.efforts.insert("high".into());
    fs::write(&policy_path, serde_json::to_vec(&policy).unwrap()).unwrap();
    fs::write(&approvals, r#"{"project":"demo","decisions":[]}"#).unwrap();
    fs::write(
        &port,
        format!(r#"{{"project":"demo","repository":"{}","retired":[]}}"#, repo.display()),
    )
    .unwrap();
    for role in ["foreman", "planner", "worker", "inspector", "integrator"] {
        fs::write(root.join(format!("{role}.md")), format!("{role} prompt")).unwrap();
    }
    let provider = TcpListener::bind("127.0.0.1:0").unwrap();
    let endpoint = format!("ws://{}", provider.local_addr().unwrap());
    fs::write(
        &manifest,
        format!(
            "repo='owner/demo'\nbase='main'\nendpoint='{endpoint}'\n\
             [roles.foreman]\nmodel='gpt-5.4'\ntier='Sol'\neffort='medium'\nprompt='foreman.md'\n\
             [roles.planner]\nmodel='gpt-5.4'\ntier='Sol'\neffort='medium'\nprompt='planner.md'\n\
             [roles.worker]\nmodel='gpt-5.4-mini'\ntier='Luna'\neffort='medium'\nprompt='worker.md'\n\
             [[roles.worker.capabilities]]\ntier='Astra'\nmodel='gpt-5.4'\neffort='high'\n\
             [roles.inspector]\nmodel='gpt-5.4'\ntier='Sol'\neffort='medium'\nprompt='inspector.md'\n\
             [roles.integrator]\nmodel='gpt-5.4'\ntier='Sol'\neffort='medium'\nprompt='integrator.md'\n"
        ),
    )
    .unwrap();

    let mut db = Store::open(&db_path, policy.clone()).unwrap();
    for issue in [1, 2] {
        let mut agreement = fixtures::agree(issue);
        agreement.at = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs();
        db.apply(&agreement).unwrap();
        let snapshot = db.snapshot().unwrap();
        db.apply(&Envelope {
            source: "scripted-provider".into(),
            id: format!("plan-{issue}"),
            actor: Actor::Provider,
            expected: Some(snapshot.version),
            at: snapshot.now + 1,
            schema: 1,
            command: Command::Observe {
                run: if issue == 1 { 1 } else { 3 },
                report: Report::Plan(fixtures::plan()),
            },
        })
        .unwrap();
    }
    drop(db);

    let provider_state = Arc::new(Mutex::new(ProviderFixture {
        ambiguous_interrupt: true,
        ..ProviderFixture::default()
    }));
    let stop_provider = Arc::new(AtomicBool::new(false));
    let provider_thread = run_loopback_provider(
        provider,
        provider_state.clone(),
        stop_provider.clone(),
    );
    let agents = Agents::load(&manifest).unwrap();
    let mut service = Service::open(&db_path, policy.clone(), agents.clone(), &repo, None, false)
        .unwrap();
    if let Err(error) = service.step() {
        let incident = Store::open_existing(&db_path, policy.clone())
            .unwrap()
            .incident()
            .unwrap();
        panic!("service checkpoint step failed: {error}; incident={incident:#?}");
    }
    {
        let snapshot = Store::open_existing(&db_path, policy.clone())
            .unwrap()
            .snapshot()
            .unwrap();
        assert_eq!(snapshot.runs[&2].phase, RunPhase::Running);
        assert_eq!(snapshot.runs[&4].phase, RunPhase::Running);
        assert_eq!(snapshot.claims().len(), 2);
    }

    let mut client = Client::dot_with_models(&db_path, &policy_path, &approvals, &port, &manifest);
    let version = Store::open_existing(&db_path, policy.clone())
        .unwrap()
        .snapshot()
        .unwrap()
        .version;
    let request = json!({
        "request_id":"restart-handoff",
        "expected_version":version,
        "issue":1,
        "task":"a",
        "target":{"state":"running","run":2},
        "model":"Astra",
        "effort":"high",
        "reason":"The Luna assignment stalled; retain its verified checkpoint and continue this task."
    });
    assert_eq!(
        client.call(3, "live_override_task_model", request)["status"],
        "queued"
    );
    drop(service);

    // Intake and the running claim survive executor restart. Reconciliation
    // must establish provider ownership before the one-shot interrupt is sent.
    service = Service::open(&db_path, policy.clone(), agents.clone(), &repo, None, false)
        .unwrap();
    if let Err(error) = service.step() {
        let incident = Store::open_existing(&db_path, policy.clone())
            .unwrap()
            .incident()
            .unwrap();
        panic!("service checkpoint step failed: {error}; incident={incident:#?}");
    }
    {
        let snapshot = Store::open_existing(&db_path, policy.clone())
            .unwrap()
            .snapshot()
            .unwrap();
        assert_eq!(snapshot.runs[&2].phase, RunPhase::Running, "recovery did not confirm the bound provider turn; state={:?}", *provider_state.lock().unwrap());
        assert!(snapshot.runs[&2].stopped.is_none());
        assert_eq!(snapshot.overrides["restart-handoff"].status, OverrideStatus::CheckpointRequested);
        assert_eq!(provider_state.lock().unwrap().interrupt_count, 0);
    }
    service.step().unwrap();
    {
        let snapshot = Store::open_existing(&db_path, policy.clone())
            .unwrap()
            .snapshot()
            .unwrap();
        assert!(snapshot.runs[&2].stopped.is_none());
        assert_eq!(snapshot.overrides["restart-handoff"].status, OverrideStatus::CheckpointSending);
        assert!(snapshot.pending.values().all(|effect| !matches!(
            effect,
            dev_cli::factory::Effect::Checkpoint { run: 2, request_id }
                if request_id == "restart-handoff"
        )));
        assert_eq!(snapshot.claims().len(), 2);
        assert_eq!(provider_state.lock().unwrap().interrupt_count, 1);
    }

    // The interrupt reply was ambiguous and the provider still appears active.
    // The spent one-shot is reconciled, never sent again.
    drop(service);
    service = Service::open(&db_path, policy.clone(), agents.clone(), &repo, None, false)
        .unwrap();
    service.step().unwrap();
    {
        let snapshot = Store::open_existing(&db_path, policy.clone())
            .unwrap()
            .snapshot()
            .unwrap();
        assert!(snapshot.runs[&2].stopped.is_none());
        assert_eq!(snapshot.runs[&2].phase, RunPhase::Running);
        assert_eq!(snapshot.overrides["restart-handoff"].status, OverrideStatus::CheckpointSending);
        assert!(snapshot.pending.values().all(|effect| !matches!(
            effect,
            dev_cli::factory::Effect::Checkpoint { run: 2, request_id }
                if request_id == "restart-handoff"
        )));
        assert_eq!(snapshot.claims().len(), 2);
        assert_eq!(provider_state.lock().unwrap().interrupt_count, 1);
    }

    // The provider later exposes an idle, tool-quiescent stop for the same
    // binding. Only then may the reducer checkpoint it and admit a successor.
    provider_state.lock().unwrap().interrupted = true;
    drop(service);
    service = Service::open(&db_path, policy.clone(), agents.clone(), &repo, None, false)
        .unwrap();
    service.step().unwrap();
    {
        let snapshot = Store::open_existing(&db_path, policy.clone())
            .unwrap()
            .snapshot()
            .unwrap();
        assert!(snapshot.runs[&2].stopped.is_some());
        assert!(snapshot.runs[&2].checkpoint_digest.is_some());
        assert_eq!(snapshot.runs[&4].phase, RunPhase::Running);
        assert_eq!(snapshot.runs[&5].parent, Some(2));
        assert_eq!(snapshot.runs[&5].phase, RunPhase::Launching);
        assert_eq!(snapshot.claims().len(), 2);
        assert_eq!(provider_state.lock().unwrap().interrupt_count, 1);
    }

    service.step().unwrap();
    let snapshot = Store::open_existing(&db_path, policy.clone())
        .unwrap()
        .snapshot()
        .unwrap();
    let successor = snapshot.overrides["restart-handoff"].successor_run.unwrap();
    assert_eq!(snapshot.overrides["restart-handoff"].status, OverrideStatus::SuccessorRunning);
    assert_eq!(successor, 5);
    assert_eq!(snapshot.runs[&successor].parent, Some(2));
    assert_eq!(snapshot.runs[&successor].model, Model::Astra);
    assert_eq!(snapshot.runs[&successor].effort, "high");
    assert_eq!(snapshot.runs[&successor].actual_provider_model.as_deref(), Some("gpt-5.4"));
    assert_eq!(snapshot.runs[&successor].actual_effort.as_deref(), Some("high"));
    assert_eq!(snapshot.runs[&4].phase, RunPhase::Running);
    assert_eq!(snapshot.claims().len(), 2);
    assert_eq!(
        snapshot.runs.values().filter(|run| run.override_request.as_deref() == Some("restart-handoff")).count(),
        1
    );
    let provider = provider_state.lock().unwrap();
    assert_eq!(provider.resume_count, 1);
    assert_eq!(provider.interrupt_count, 1);
    assert!(provider.retained_transcript_seen);
    assert_eq!(provider.resumed_prompt.as_ref().unwrap()["task"]["objective"], "Add filter");
    drop(provider);

    drop(service);
    service = Service::open(&db_path, policy.clone(), agents, &repo, None, false).unwrap();
    service.step().unwrap();
    let after_restart = Store::open_existing(&db_path, policy.clone()).unwrap();
    after_restart.verify_replay().unwrap();
    let actual = client.call(4, "live_get_request", json!({"request_id":"restart-handoff"}));
    assert_eq!(actual["override"]["actual"]["tier"], "Astra");
    assert_eq!(actual["override"]["actual"]["provider_model"], "gpt-5.4");
    assert_eq!(actual["override"]["actual"]["effort"], "high");
    assert_eq!(actual["override"]["handoff"]["previous_run"], 2);
    assert_eq!(actual["override"]["handoff"]["successor_run"], 5);
    assert_eq!(actual["override"]["handoff"]["status"], "successor_running");
    assert_eq!(after_restart.snapshot().unwrap().claims().len(), 2);

    drop((service, client, after_restart));
    stop_provider.store(true, Ordering::SeqCst);
    provider_thread.join().unwrap();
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
            assert_eq!(entries.len(), 11);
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
        let out = Process::new("git")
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
    let head = git(&["-C", "remote", "rev-parse", "HEAD"]);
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
    let args = json!({"request_id":"accept","decision":"dot-123","proposal":"pilot","digest":view["reviewable"]["pilot"]["digest"],"expected_version":3});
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
    let mut other = args.clone();
    other["request_id"] = json!("race");
    other["decision"] = json!("other");
    dot.call(9, name, other.clone());
    assert!(store.consume().unwrap());
    assert!(store.consume().unwrap_err().contains("stale version"));
    drop(dot);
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
    for revise in [false, true] {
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
