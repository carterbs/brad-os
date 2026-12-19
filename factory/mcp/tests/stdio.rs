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
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_factory-mcp"));
        cmd.args([db, policy]);
        if !approvals.as_os_str().is_empty() {
            cmd.arg(mode).arg(approvals);
        }
        if let Some(path) = port {
            cmd.arg("--accept").arg(path);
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
        git(&["init", "-b", "main", repo.to_str().unwrap()]);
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
