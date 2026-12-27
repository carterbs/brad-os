use super::super::tests::{init, reply, serve, take};
use super::*;
use std::{
    os::unix::{fs::PermissionsExt, net::UnixListener},
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
};

struct Fixture {
    _root: tempfile::TempDir,
    _listener: UnixListener,
    deployment: PathBuf,
    home: PathBuf,
    source: PathBuf,
    scratch: PathBuf,
    relay: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let root = tempfile::Builder::new()
            .prefix("cqa-")
            .tempdir_in("/tmp")
            .unwrap();
        let base = root.path().canonicalize().unwrap();
        let deployment = base.join("operator");
        let home = base.join("home");
        let source = base.join("jobs/job/worktree");
        let scratch = base.join("jobs/job/scratch");
        for dir in [
            deployment.join("private"),
            deployment.join("bin"),
            home.clone(),
            source.clone(),
            scratch.clone(),
        ] {
            fs::create_dir_all(dir).unwrap();
        }
        fs::set_permissions(source.parent().unwrap(), fs::Permissions::from_mode(0o700)).unwrap();
        let relay = deployment.join("private/m-fixture");
        let listener = UnixListener::bind(&relay).unwrap();
        fs::set_permissions(&relay, fs::Permissions::from_mode(0o600)).unwrap();
        fs::write(deployment.join("bin/factory-vm"), b"fixture").unwrap();
        Self {
            _root: root,
            _listener: listener,
            deployment,
            home,
            source,
            scratch,
            relay,
        }
    }

    fn request(&self) -> CandidateLaunch<'_> {
        CandidateLaunch {
            source: &self.source,
            scratch: &self.scratch,
            relay: &self.relay,
            model: "qa-model",
            effort: "medium",
            instructions: "Read-only candidate QA",
            prompt: "Candidate assignment",
            schema: json!({"type":"object"}),
        }
    }

    fn settings(&self) -> Value {
        candidate_settings(&self.source, &self.scratch)
    }
}

pub(in crate::factory) fn candidate_settings(source: &Path, scratch: &Path) -> Value {
    json!({
        "thread":{"id":"qa-thread","ephemeral":false,"status":{"type":"idle"},"turns":[]},
        "model":"qa-model","modelProvider":"openai","reasoningEffort":"medium",
        "cwd":source,"runtimeWorkspaceRoots":[source],
        "approvalPolicy":"never","approvalsReviewer":"user",
        "activePermissionProfile":{"id":PROFILE,"extends":":read-only"},
        "sandbox":{"type":"workspaceWrite","networkAccess":false,
            "writableRoots":[scratch],"excludeSlashTmp":true,"excludeTmpdirEnvVar":true}
    })
}

pub(in crate::factory) fn candidate_inventory() -> Value {
    let tools = SIMULATOR_TOOLS
        .into_iter()
        .map(|name| (name.to_owned(), json!({"name":name})))
        .collect::<serde_json::Map<String, Value>>();
    json!({"data":[{
        "name":"simulator","runtimeStatus":"connected","authStatus":"unsupported",
        "serverInfo":{"name":"factory-vm"},"resources":[],"resourceTemplates":[],"tools":tools
    }],"nextCursor":null})
}

#[test]
fn verifies_fresh_thread_and_simulator_then_arms_before_the_turn() {
    let fixture = Fixture::new();
    let settings = fixture.settings();
    let request = fixture.request();
    let config = request
        .configure(&fixture.deployment, &fixture.home)
        .unwrap();
    let source = fixture.source.to_str().unwrap();
    let scratch = fixture.scratch.to_str().unwrap();
    let job = fixture.source.parent().unwrap().to_str().unwrap();
    let jobs = fixture
        .source
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .to_str()
        .unwrap();
    let home = fixture.home.to_str().unwrap();
    let operator = fixture.deployment.to_str().unwrap();
    assert_eq!(config["config"]["default_permissions"], PROFILE);
    assert_eq!(
        config["config"]["permissions"][PROFILE],
        json!({"extends":":read-only","network":{"enabled":false},"filesystem":{
            home:"deny",operator:"deny","/tmp":"deny","/private/tmp":"deny",jobs:"deny",job:"read",
            source:"read",scratch:"write"
        }})
    );
    assert_eq!(
        config["config"]["shell_environment_policy"],
        json!({"inherit":"none","set":{"PATH":"/usr/bin:/bin:/usr/sbin:/sbin","GIT_OPTIONAL_LOCKS":"0"}})
    );
    assert_eq!(
        config["config"]["projects"][source]["trust_level"],
        "untrusted"
    );
    assert_eq!(
        config["config"]["mcp_servers"],
        json!({"simulator":{
            "command":fixture.deployment.join("bin/factory-vm"),"cwd":fixture.deployment.join("bin"),
            "enabled":true,"required":true,"args":["--mcp-relay",fixture.relay],
            "tool_timeout_sec":240,"enabled_tools":SIMULATOR_TOOLS,"default_tools_approval_mode":"prompt",
            "tools":SIMULATOR_TOOLS.into_iter().map(|tool| (tool.into(),json!({"approval_mode":"approve"})))
                .collect::<serde_json::Map<String, Value>>()
        }})
    );
    let armed = Arc::new(AtomicBool::new(false));
    let observed = armed.clone();
    let (socket, server) = serve(move |ws| {
        init(ws);
        let r = take(ws, "thread/start");
        assert_eq!(r["params"], config);
        assert_eq!(r["params"]["approvalPolicy"], "never");
        assert_eq!(r["params"]["ephemeral"], false);
        assert!(!observed.load(Ordering::SeqCst));
        reply(ws, &r, settings);
        let r = take(ws, "mcpServerStatus/list");
        assert_eq!(r["params"], json!({"threadId":"qa-thread","limit":2}));
        assert!(!observed.load(Ordering::SeqCst));
        // The unfiltered probe can no longer attach to the one-use relay.
        reply(
            ws,
            &r,
            json!({"data":[{"name":"simulator","toolsError":"closed","tools":{}}]}),
        );
        let r = take(ws, "mcpServerStatus/list");
        assert_eq!(
            r["params"],
            json!({"threadId":"qa-thread","serverName":"simulator","limit":2})
        );
        assert!(!observed.load(Ordering::SeqCst));
        reply(ws, &r, candidate_inventory());
        let r = take(ws, "turn/start");
        assert!(observed.load(Ordering::SeqCst));
        assert_eq!(
            r["params"],
            json!({
                "threadId":"qa-thread","clientUserMessageId":"durable-key",
                "input":[{"type":"text","text":"Candidate assignment"}],
                "outputSchema":{"type":"object"},"model":"qa-model","effort":"medium"
            })
        );
        reply(ws, &r, json!({"turn":{"id":"qa-turn"}}));
    });
    assert_eq!(
        socket
            .unwrap()
            .launch_candidate_at(request, &fixture.deployment, &fixture.home, |thread| {
                assert_eq!(thread, "qa-thread");
                assert!(!armed.swap(true, Ordering::SeqCst));
                Ok("durable-key".into())
            })
            .unwrap(),
        ("qa-thread".to_owned(), "qa-turn".to_owned())
    );
    server.join().unwrap();
}

#[test]
fn refuses_drift_extra_servers_missing_reset_and_journal_failure() {
    let f = Fixture::new();
    let request = f.request();
    assert!(request.matches(&f.settings()));
    for (key, value) in [
        ("modelProvider", json!("other")),
        ("model", json!("other")),
        ("reasoningEffort", json!("other")),
        ("cwd", json!("/other")),
        ("runtimeWorkspaceRoots", json!([])),
        ("approvalPolicy", json!("on-request")),
        ("approvalsReviewer", json!("other")),
    ] {
        let mut settings = f.settings();
        settings[key] = value;
        assert!(!request.matches(&settings), "{key}");
    }
    for (group, fields) in [
        (
            "thread",
            vec![
                ("status", json!({"type":"active"})),
                ("ephemeral", json!(true)),
                ("turns", json!([{"id":"other"}])),
            ],
        ),
        (
            "activePermissionProfile",
            vec![("id", json!("code")), ("extends", json!(":workspace"))],
        ),
        (
            "sandbox",
            vec![
                ("type", json!("dangerFullAccess")),
                ("networkAccess", json!(true)),
                ("writableRoots", json!([f.source, f.scratch])),
                ("excludeSlashTmp", json!(false)),
                ("excludeTmpdirEnvVar", json!(false)),
            ],
        ),
    ] {
        for (key, value) in fields {
            let mut settings = f.settings();
            settings[group][key] = value;
            assert!(!request.matches(&settings), "{group}.{key}");
        }
    }
    for (key, value) in [
        ("name", json!("unregistered")),
        ("runtimeStatus", json!("failed")),
        ("serverInfo", json!({"name":"other"})),
        ("authStatus", json!("bearer")),
        ("httpOrigin", json!("http://127.0.0.1")),
        ("pluginId", json!("app")),
        ("environmentId", json!("other")),
        ("toolsError", json!("failure")),
        ("resources", json!([{}])),
        ("resourceTemplates", json!([{}])),
    ] {
        let mut bad = candidate_inventory();
        bad["data"][0][key] = value;
        assert!(!simulator_only(&bad), "{key}");
    }
    let mut paged = candidate_inventory();
    paged["nextCursor"] = json!("another page");
    assert!(!simulator_only(&paged));
    let mut missing = candidate_inventory();
    missing["data"][0]["tools"]
        .as_object_mut()
        .unwrap()
        .remove("simulator_reset");
    assert!(!simulator_only(&missing));
    let mut wrong_tool = candidate_inventory();
    wrong_tool["data"][0]["tools"]["simulator_reset"]["name"] = json!("wrong");
    assert!(!simulator_only(&wrong_tool));
    let mut extra = candidate_inventory();
    extra["data"]
        .as_array_mut()
        .unwrap()
        .push(json!({"name":"extra"}));
    let mut bad_settings = f.settings();
    bad_settings["approvalPolicy"] = json!("on-request");
    for (settings, tools, actual, expected) in [
        (bad_settings, None, None, BAD_SETTINGS),
        (f.settings(), Some(extra), None, BAD_MCP),
        (
            f.settings(),
            Some(candidate_inventory()),
            Some(missing),
            BAD_MCP,
        ),
        (
            f.settings(),
            Some(candidate_inventory()),
            Some(candidate_inventory()),
            "journal unavailable",
        ),
    ] {
        let (socket, server) = serve(move |ws| {
            init(ws);
            let r = take(ws, "thread/start");
            reply(ws, &r, settings);
            if let Some(tools) = tools {
                let r = take(ws, "mcpServerStatus/list");
                reply(ws, &r, tools);
            }
            if let Some(actual) = actual {
                let r = take(ws, "mcpServerStatus/list");
                assert_eq!(
                    r["params"],
                    json!({"threadId":"qa-thread","serverName":"simulator","limit":2})
                );
                reply(ws, &r, actual);
            }
        });
        let r = socket
            .unwrap()
            .launch_candidate_at(f.request(), &f.deployment, &f.home, |_| {
                assert_eq!(expected, "journal unavailable");
                Err("journal unavailable".into())
            });
        assert_eq!(r.unwrap_err(), expected);
        server.join().unwrap();
    }
}

#[test]
fn rejects_untrusted_paths_and_malformed_settings_before_contact() {
    let f = Fixture::new();
    let mut r = f.request();
    let job = f.source.parent().unwrap();
    assert_eq!(
        r.configure(&f.deployment, Path::new(".")).unwrap_err(),
        BAD_PATH
    );
    assert_eq!(r.configure(&f.deployment, job).unwrap_err(), BAD_PATH);
    r.scratch = &f.source;
    assert_eq!(r.configure(&f.deployment, &f.home).unwrap_err(), BAD_PATH);
    let mut r = f.request();
    r.relay = &f.scratch;
    assert_eq!(r.configure(&f.deployment, &f.home).unwrap_err(), BAD_PATH);
    let mut r = f.request();
    r.schema = json!({});
    assert_eq!(
        r.configure(&f.deployment, &f.home).unwrap_err(),
        "invalid candidate QA assignment"
    );
    for (path, bad, good) in [
        (&f.relay as &Path, 0o644, 0o600),
        (job, 0o750, 0o700),
        (&f.scratch, 0o770, 0o700),
    ] {
        fs::set_permissions(path, fs::Permissions::from_mode(bad)).unwrap();
        assert_eq!(
            f.request().configure(&f.deployment, &f.home).unwrap_err(),
            BAD_PATH
        );
        fs::set_permissions(path, fs::Permissions::from_mode(good)).unwrap();
    }
}

#[cfg(target_os = "macos")]
#[test]
#[ignore = "requires the pinned local Codex executable and a loopback socket"]
fn pinned_app_server_accepts_only_the_registered_qa_profile() {
    use std::{
        net::TcpListener,
        process::{Child, Command, Stdio},
        thread,
    };
    struct AppServer(Child);
    impl Drop for AppServer {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let f = Fixture::new();
    // This would block initialization if the repository were able to add an MCP
    // server. The only accepted server is supplied by the test operator.
    fs::create_dir(f.source.join(".codex")).unwrap();
    fs::write(
        f.source.join(".codex/config.toml"),
        "[mcp_servers.untrusted]\ncommand = '/usr/bin/false'\nrequired = true\n",
    )
    .unwrap();
    let relay = f.deployment.join("bin/factory-vm");
    fs::write(
        &relay,
        format!(
            r#"#!/usr/bin/python3
import json, pathlib, sys

# A leased relay accepts only one attach. Inventory must reuse that client.
try:
    pathlib.Path("relay-claimed").open("x").close()
except FileExistsError:
    sys.exit(9)

for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg:
        continue
    if msg["method"] == "initialize":
        result = {{"protocolVersion":msg["params"]["protocolVersion"],
                   "capabilities":{{"tools":{{}}}},"serverInfo":{{"name":"factory-vm","version":"1"}}}}
    elif msg["method"] == "tools/list":
        result = {{"tools":[{{"name":name,"inputSchema":{{"type":"object"}}}} for name in {}]}}
    else:
        result = {{}}
    print(json.dumps({{"jsonrpc":"2.0","id":msg["id"],"result":result}}), flush=True)
"#,
            json!(SIMULATOR_TOOLS)
        ),
    )
    .unwrap();
    fs::set_permissions(&relay, fs::Permissions::from_mode(0o700)).unwrap();
    let config_home = f.home.join(".codex");
    fs::create_dir(&config_home).unwrap();
    fs::write(
        config_home.join("config.toml"),
        "check_for_update_on_startup = false\n[analytics]\nenabled = false\n",
    )
    .unwrap();
    let address = TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap();
    let endpoint = format!("ws://{address}");
    let codex = std::env::var_os("CANDIDATE_QA_CODEX")
        .expect("set CANDIDATE_QA_CODEX to the pinned executable");
    assert!(Path::new(&codex).is_absolute());
    let mut server = AppServer(
        Command::new(codex)
            .args(["app-server", "--listen", &endpoint])
            .current_dir(&f.source)
            .env_clear()
            .env("HOME", &f.home)
            .env("CODEX_HOME", &config_home)
            .env("PATH", "/usr/bin:/bin")
            .env("OPENAI_BASE_URL", "http://127.0.0.1:1/v1")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let deadline = Instant::now() + Duration::from_secs(5);
    while TcpStream::connect(address).is_err() {
        assert!(server.0.try_wait().unwrap().is_none(), "App Server exited");
        assert!(Instant::now() < deadline, "App Server unavailable");
        thread::sleep(Duration::from_millis(20));
    }
    let mut socket = Socket::connect(&endpoint).unwrap();
    let mut request = f.request();
    request.model = "gpt-5.4";
    assert_eq!(
        socket
            .launch_candidate_at(request, &f.deployment, &f.home, |thread| {
                assert!(!thread.is_empty());
                Err("fixture stopped before model request".into())
            })
            .unwrap_err(),
        "fixture stopped before model request"
    );
}

#[test]
fn follows_a_completed_candidate_only_after_durable_arm_with_no_new_capability() {
    let old = Binding::new(1, "qa-thread".into(), "explore".into()).unwrap();
    let source = Path::new("/candidate/worktree");
    let prior = json!({
        "id":"qa-thread","ephemeral":false,"cwd":source,"modelProvider":"openai",
        "model":"qa-model","reasoningEffort":"medium","status":{"type":"idle"},
        "turns":[{"id":"explore","status":"completed","items":[
            {"type":"agentMessage","text":"Stopped interactive QA"}
        ]}]
    });
    let armed = Arc::new(AtomicBool::new(false));
    let observed = armed.clone();
    let (socket, server) = serve(move |ws| {
        init(ws);
        for (key, value) in [
            ("cwd", json!("/other")),
            ("modelProvider", json!(null)),
            ("model", json!("other")),
            ("reasoningEffort", json!("high")),
            ("ephemeral", json!(true)),
            ("status", json!({"type":"active","activeFlags":[]})),
            (
                "turns",
                json!([{"id":"other","status":"completed","items":[]}]),
            ),
        ] {
            let r = take(ws, "thread/read");
            assert_eq!(
                r["params"],
                json!({"threadId":"qa-thread","includeTurns":true})
            );
            let mut wrong = prior.clone();
            wrong[key] = value;
            reply(ws, &r, json!({"thread":wrong}));
        }
        let r = take(ws, "thread/read");
        reply(ws, &r, json!({"thread":prior}));
        let r = take(ws, "thread/read");
        assert!(!observed.load(Ordering::SeqCst));
        reply(ws, &r, json!({"thread":prior}));
        let r = take(ws, "turn/start");
        assert!(observed.load(Ordering::SeqCst));
        assert_eq!(
            r["params"],
            json!({
                "threadId":"qa-thread","clientUserMessageId":"verified-receipt",
                "input":[{"type":"text","text":"Independent evidence"}],
                "outputSchema":{"type":"object"}
            })
        );
        reply(ws, &r, json!({"turn":{"id":"adjudication"}}));
        let r = take(ws, "thread/read");
        reply(ws, &r, json!({"thread":prior}));
        let r = take(ws, "turn/start");
        reply(ws, &r, json!({"turn":{"id":"explore"}}));
    });
    let request = || CandidateContinuation {
        original: &old,
        source,
        model: "qa-model",
        effort: "medium",
        prompt: "Independent evidence",
        schema: json!({"type":"object"}),
    };
    let mut socket = socket.unwrap();
    let mut bad = request();
    bad.schema = json!({});
    assert_eq!(
        socket
            .continue_candidate(bad, |_| panic!("unexpected arm"))
            .unwrap_err(),
        "invalid candidate QA continuation"
    );
    for _ in 0..7 {
        assert_eq!(
            socket
                .continue_candidate(request(), |_| panic!("unexpected arm"))
                .unwrap_err(),
            "candidate QA continuation requires the pinned completed turn"
        );
    }
    assert_eq!(
        socket
            .continue_candidate(request(), |_| Err("durable arm failed".into()))
            .unwrap_err(),
        "durable arm failed"
    );
    assert_eq!(
        socket
            .continue_candidate(request(), |thread| {
                assert_eq!(thread, "qa-thread");
                assert!(!armed.swap(true, Ordering::SeqCst));
                Ok("verified-receipt".into())
            })
            .unwrap(),
        ("qa-thread".to_owned(), "adjudication".to_owned())
    );
    assert_eq!(
        socket
            .continue_candidate(request(), |_| Ok("second-fixture-arm".into()))
            .unwrap_err(),
        "unexpected repeated candidate QA turn"
    );
    server.join().unwrap();
}

#[test]
fn scripted_handoff_requires_a_completed_turn_and_confirmed_simulator_stop() {
    let original = Binding::new(1, "qa-thread".into(), "explore".into()).unwrap();
    let terminal = json!({
        "id":"qa-thread","status":{"type":"idle"},
        "turns":[{"id":"explore","status":"completed","items":[
            {"type":"agentMessage","text":"Exploration complete."}
        ]}]
    });
    let result = |text| json!({"content":[{"type":"text","text":text}],"isError":false});
    let status = |text| ("simulator_status", result(text));
    let stop = |text| ("simulator_stop", result(text));
    let closed = ["active", "ended"].map(|state| {
        (
            terminal.clone(),
            Some(candidate_inventory()),
            vec![status(state), stop("closed"), status("idle")],
            true,
        )
    });
    let invalid = [
        json!({"content":[{"type":"text","text":"idle"}],"isError":true}),
        json!({"content":[],"isError":false}),
        json!({"content":[{"type":"text","text":"idle"},{"type":"text","text":"extra"}],"isError":false}),
        json!({"content":[{"type":"image","text":"idle"}],"isError":false}),
        json!({"content":[{"type":"text","text":17}],"isError":false}),
        json!({"content":[{"type":"text","text":"idle"}],"isError":false,"structuredContent":{}}),
    ].map(|response| (
        terminal.clone(), Some(candidate_inventory()), vec![("simulator_status", response)], false
    ));
    let scenarios = [
        (
            terminal.clone(),
            Some(candidate_inventory()),
            vec![status("idle")],
            true,
        ),
        (
            terminal.clone(),
            Some(candidate_inventory()),
            vec![status("starting")],
            false,
        ),
        (
            terminal.clone(),
            Some(candidate_inventory()),
            vec![status("active"), stop("maybe")],
            false,
        ),
        (
            terminal.clone(),
            Some(candidate_inventory()),
            vec![status("active"), stop("closed"), status("active")],
            false,
        ),
        (terminal.clone(), Some(json!({"data":[]})), vec![], false),
        (
            json!({"id":"qa-thread","status":{"type":"active","activeFlags":[]},
             "turns":[{"id":"explore","status":"inProgress"}]}),
            None,
            vec![],
            false,
        ),
    ];
    for (thread, inventory, steps, expected) in scenarios.into_iter().chain(closed).chain(invalid) {
        let (socket, server) = serve(move |ws| {
            init(ws);
            let r = take(ws, "thread/read");
            assert_eq!(
                r["params"],
                json!({"threadId":"qa-thread","includeTurns":true})
            );
            reply(ws, &r, json!({"thread":thread}));
            if let Some(inventory) = inventory {
                let r = take(ws, "mcpServerStatus/list");
                assert_eq!(r["params"], json!({"threadId":"qa-thread","limit":2}));
                let has_simulator = inventory["data"] != json!([]);
                reply(ws, &r, inventory);
                if has_simulator {
                    let r = take(ws, "mcpServerStatus/list");
                    assert_eq!(
                        r["params"],
                        json!({"threadId":"qa-thread","serverName":"simulator","limit":2})
                    );
                    reply(ws, &r, candidate_inventory());
                }
            }
            for (tool, response) in steps {
                let r = take(ws, "mcpServer/tool/call");
                assert_eq!(
                    r["params"],
                    json!({
                        "threadId":"qa-thread","server":"simulator","tool":tool,"arguments":{}
                    })
                );
                reply(ws, &r, response);
            }
        });
        assert_eq!(
            socket.unwrap().close_candidate_simulator(&original).is_ok(),
            expected
        );
        server.join().unwrap();
    }
}

#[test]
fn candidate_events_fails_only_its_simulator_start_and_preserves_other_requests() {
    let request = json!({
        "id":42,"method":"mcpServer/elicitation/request",
        "params":{"threadId":"qa-thread","turnId":"explore","serverName":"simulator","mode":"form",
            "_meta":{"codex_approval_kind":"mcp_tool_call","tool_name":"simulator_start","tool_params":{}}}
    });
    let mut other_worker = request.clone();
    other_worker["id"] = json!(13);
    other_worker["params"]["threadId"] = json!("unrelated");
    let mut other_tool = request.clone();
    other_tool["id"] = json!("new");
    other_tool["params"]["_meta"]["tool_name"] = json!("simulator_stop");
    let genuine = json!({"id":99,"method":"item/permissions/requestApproval",
        "params":{"threadId":"qa-thread","turnId":"explore"}});
    let expected = vec![other_worker, other_tool, genuine];
    let unrelated = expected.clone();
    let (socket, peer) = serve(move |ws| {
        init(ws);
        let r = take(ws, "thread/read");
        for event in unrelated.into_iter().chain([
            json!({"method":"thread/status/changed","params":{"threadId":"qa-thread"}}),
            request,
        ]) {
            ws.send(Message::text(event.to_string())).unwrap();
        }
        reply(ws, &r, json!({"thread":{"id":"qa-thread"}}));
        let response: Value = serde_json::from_str(ws.read().unwrap().to_text().unwrap()).unwrap();
        assert_eq!(
            response,
            json!({"id":42,"error":{"code":-32000,"message":"simulator_start_unavailable"}})
        );
    });
    let mut socket = socket.unwrap();
    socket.read("qa-thread").unwrap();
    let stale = Binding::new(1, "qa-thread".into(), "stale".into()).unwrap();
    assert!(socket.candidate_events(&stale).is_ok());
    let binding = Binding::new(1, "qa-thread".into(), "explore".into()).unwrap();
    assert_eq!(
        socket.candidate_events(&binding).unwrap_err(),
        "simulator_start_unavailable"
    );
    assert_eq!(socket.events(), expected);
    peer.join().unwrap();
}

#[cfg(target_os = "macos")]
mod approval;
