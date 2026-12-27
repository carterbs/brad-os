//! Pinned App Server approval regression using a one-use fake simulator and a
//! loopback Responses endpoint. Neither fixture opens a real VM.
use super::*;
use std::{
    io::{BufRead, BufReader, Read, Write},
    net::TcpListener,
    process::{Child, Command, Stdio},
    thread,
};

struct Daemon(Child);
impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

const UNLISTED: &str = "simulator_unlisted_fixture";

fn fixture_relay(f: &Fixture) -> PathBuf {
    let executable = f.deployment.join("bin/factory-vm");
    fs::write(
        &executable,
        format!(
            r#"#!/usr/bin/python3
import json, pathlib, sys
try:
    pathlib.Path("used-once").open("x").close()
except FileExistsError:
    sys.exit(9)
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    method = req["method"]
    if method == "initialize":
        result = {{"protocolVersion":req["params"]["protocolVersion"],
                  "capabilities":{{"tools":{{}}}},"serverInfo":{{"name":"factory-vm","version":"1"}}}}
    elif method == "tools/list":
        result = {{"tools":[{{"name":name,"inputSchema":{{"type":"object"}}}} for name in {}]}}
    elif method == "tools/call":
        name = req["params"]["name"]
        with pathlib.Path("tool-executed").open("a") as executed:
            executed.write(name + "\n")
        result = {{"content":[{{"type":"text","text":"fixture invoked " + name}}],"isError":False}}
    else:
        result = {{}}
    print(json.dumps({{"jsonrpc":"2.0","id":req["id"],"result":result}}), flush=True)
"#,
            json!(SIMULATOR_TOOLS.into_iter().chain([UNLISTED]).collect::<Vec<_>>())
        ),
    )
    .unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    f.deployment.join("bin/tool-executed")
}

fn fixture_provider(gateway: TcpListener, steps: &[(&str, String)]) {
    gateway.set_nonblocking(true).unwrap();
    let deadline = Instant::now() + Duration::from_secs(24);
    let mut post = 0;
    while post <= steps.len() {
        assert!(Instant::now() < deadline, "fixture model request timed out");
        let mut stream = match gateway.accept() {
            Ok((stream, _)) => stream,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(15));
                continue;
            }
            Err(e) => panic!("{e}"),
        };
        stream.set_nonblocking(false).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(3)))
            .unwrap();
        stream
            .set_write_timeout(Some(Duration::from_secs(3)))
            .unwrap();
        let mut reader = BufReader::new(&stream);
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        if !line.starts_with("POST /v1/responses ") {
            write!(
                stream,
                "HTTP/1.1 426 Upgrade Required\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
            )
            .unwrap();
            continue;
        }
        let mut length = 0;
        loop {
            line.clear();
            assert!(reader.read_line(&mut line).unwrap() > 0);
            if line == "\r\n" {
                break;
            }
            let (name, value) = line.split_once(':').unwrap();
            if name.eq_ignore_ascii_case("content-length") {
                length = value.trim().parse().unwrap();
            }
        }
        assert!((1..MAX_FRAME).contains(&length));
        let mut body = vec![0; length];
        reader.read_exact(&mut body).unwrap();
        let request: Value = serde_json::from_slice(&body).unwrap();
        let namespaces = request["tools"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|tool| tool["type"] == "namespace")
            .collect::<Vec<_>>();
        let [simulator] = namespaces.as_slice() else {
            panic!("expected only simulator MCP")
        };
        assert_eq!(simulator["name"], "mcp__simulator");
        let names = simulator["tools"]
            .as_array()
            .unwrap()
            .iter()
            .map(|tool| tool["name"].as_str().unwrap())
            .collect::<std::collections::BTreeSet<_>>();
        assert_eq!(names, SIMULATOR_TOOLS.into_iter().collect());

        if post > 0 {
            let id = format!("call-{}", post - 1);
            let (_, expected) = &steps[post - 1];
            let input = request["input"].as_array().unwrap();
            let output = input
                .iter()
                .find(|item| item["type"] == "function_call_output" && item["call_id"] == id)
                .expect("tool call returned no result");
            assert!(
                output["output"].to_string().contains(expected),
                "fixture result did not contain {expected}: {}",
                output["output"]
            );
        }
        let item = if let Some((tool, _)) = steps.get(post) {
            json!({"id":format!("fixture_tool_{post}"),"type":"function_call","namespace":"mcp__simulator",
                "name":tool,"call_id":format!("call-{post}"),"arguments":"{}","status":"completed"})
        } else {
            json!({"id":"fixture_message","type":"message","role":"assistant","status":"completed",
                "content":[{"type":"output_text","text":"{\"result\":\"fixture complete\"}"}]})
        };
        post += 1;
        let id = format!("fixture_response_{post}");
        write!(
            stream,
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
        )
        .unwrap();
        let usage = json!({"input_tokens":10,"input_tokens_details":{"cached_tokens":0},
            "output_tokens":4,"output_tokens_details":{"reasoning_tokens":0},"total_tokens":14});
        for event in [
            json!({"type":"response.created","response":{"id":id,"status":"in_progress","output":[]}}),
            json!({"type":"response.output_item.added","output_index":0,"item":item}),
            json!({"type":"response.output_item.done","output_index":0,"item":item}),
            json!({"type":"response.completed","response":{"id":id,"status":"completed","output":[item],"usage":usage}}),
        ] {
            write!(
                stream,
                "event: {}\ndata: {event}\n\n",
                event["type"].as_str().unwrap()
            )
            .unwrap();
        }
    }
}

fn isolated_server(f: &Fixture, url: &str) -> (Socket, Daemon) {
    let config = f.home.join(".codex");
    fs::create_dir(&config).unwrap();
    fs::write(config.join("config.toml"),
        format!("openai_base_url = \"{url}\"\ncheck_for_update_on_startup = false\n[analytics]\nenabled = false\n")
    ).unwrap();
    let address = TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap();
    let endpoint = format!("ws://{address}");
    let codex = std::env::var_os("CANDIDATE_QA_CODEX").expect("supply pinned executable");
    assert!(Path::new(&codex).is_absolute());
    let mut server = Daemon(Command::new("/usr/bin/sandbox-exec")
        .args(["-p", r#"(version 1)(allow default)(deny network-outbound)(allow network-outbound (remote ip "localhost:*"))"#])
        .arg(codex)
        .args(["app-server","--listen",&endpoint])
        .current_dir(&f.source)
        .env_clear()
        .env("HOME",&f.home)
        .env("CODEX_HOME",config)
        .env("PATH","/usr/bin:/bin")
        .env("OPENAI_API_KEY","fixture")
        .env("CODEX_API_KEY","fixture")
        .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null())
        .spawn().unwrap());
    let deadline = Instant::now() + Duration::from_secs(5);
    while TcpStream::connect(address).is_err() {
        assert!(server.0.try_wait().unwrap().is_none());
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(20));
    }
    (Socket::connect(&endpoint).unwrap(), server)
}

#[test]
#[ignore = "requires pinned local Codex, macOS sandbox and loopback"]
fn pinned_app_server_denies_unapproved_simulator_start() {
    for (policy, expected) in [
        (
            "never",
            "MCP tool call requires approval, but approval policy is never",
        ),
        ("on-request", "user rejected MCP tool call"),
    ] {
        let f = Fixture::new();
        let marker = fixture_relay(&f);
        let gateway = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = format!("http://{}/v1", gateway.local_addr().unwrap());
        let (mut socket, _server) = isolated_server(&f, &endpoint);
        let provider = thread::spawn(move || {
            fixture_provider(gateway, &[("simulator_start", expected.into())]);
        });

        let mut ask = f.request();
        ask.model = "gpt-5.4";
        ask.schema = json!({"type":"object","additionalProperties":false,"required":["result"],
            "properties":{"result":{"type":"string"}}});
        let mut settings = ask.configure(&f.deployment, &f.home).unwrap();
        // Remove the exact grant in this fixture to reproduce an unapproved
        // start under both policies. The real candidate retains its allowance.
        settings["config"]["mcp_servers"]["simulator"]["tools"]
            .as_object_mut()
            .unwrap()
            .remove("simulator_start")
            .unwrap();
        settings["approvalPolicy"] = json!(policy);
        let started = socket.call("thread/start", settings).unwrap();
        assert_eq!(started["approvalPolicy"], policy);
        let thread_id = id(&started["thread"]["id"]).unwrap();
        socket.verify_candidate_simulator(thread_id).unwrap();
        let turn = socket
            .call(
                "turn/start",
                json!({"threadId":thread_id,"clientUserMessageId":"fixture-armed",
            "outputSchema":ask.schema,"input":[{"type":"text","text":ask.prompt}]}),
            )
            .unwrap();
        let binding =
            Binding::new(1, thread_id.into(), id(&turn["turn"]["id"]).unwrap().into()).unwrap();

        let deadline = Instant::now() + Duration::from_secs(24);
        let mut denied = false;
        loop {
            assert!(Instant::now() < deadline, "fixture turn timed out");
            match socket.read(binding.thread()) {
                Ok(view) => {
                    if let Err(e) = socket.candidate_events(&binding) {
                        assert_eq!(e, "simulator_start_unavailable");
                        assert_eq!(view["status"]["activeFlags"], json!(["waitingOnApproval"]));
                        assert_eq!(policy, "on-request");
                        assert!(!denied);
                        denied = true;
                    }
                    if snapshot::terminal(&view, binding.thread(), binding.turn()).is_ok() {
                        let items = view["turns"][0]["items"].as_array().unwrap();
                        assert!(items.iter().any(|item| item["type"] == "mcpToolCall"
                            && item["server"] == "simulator"
                            && item["tool"] == "simulator_start"
                            && item["status"] == "failed"
                            && item["arguments"] == json!({})
                            && item["error"]["message"] == expected
                            && item["result"].is_null()));
                        break;
                    }
                }
                Err(e) if e == RPC_REJECTED => (),
                Err(e) => panic!("{e}"),
            }
            thread::sleep(Duration::from_millis(40));
        }
        assert_eq!(denied, policy == "on-request");
        assert!(!marker.exists(), "unapproved simulator tool executed");
        provider.join().unwrap();
    }
}

#[test]
#[ignore = "requires pinned local Codex, macOS sandbox and loopback"]
fn pinned_independent_qa_runs_only_the_eleven_explicitly_approved_tools() {
    assert_pinned_assigned_tools("never");
}

#[test]
#[ignore = "requires pinned local Codex, macOS sandbox and loopback"]
fn pinned_worker_qa_uses_assigned_tools_with_on_request_policy() {
    assert_pinned_assigned_tools("on-request");
}

fn assert_pinned_assigned_tools(policy: &str) {
    let f = Fixture::new();
    let marker = fixture_relay(&f);
    let gateway = TcpListener::bind("127.0.0.1:0").unwrap();
    let endpoint = format!("http://{}/v1", gateway.local_addr().unwrap());
    let (mut socket, _server) = isolated_server(&f, &endpoint);
    let provider = thread::spawn(move || {
        let mut steps = SIMULATOR_TOOLS
            .into_iter()
            .map(|tool| (tool, format!("fixture invoked {tool}")))
            .collect::<Vec<_>>();
        // A scripted model can try an action even though it was never exposed.
        steps.push((UNLISTED, "unsupported call".into()));
        fixture_provider(gateway, &steps);
    });

    let mut ask = f.request();
    ask.model = "gpt-5.4";
    ask.schema = json!({"type":"object","additionalProperties":false,"required":["result"],
        "properties":{"result":{"type":"string"}}});
    let (thread_id, turn) = if policy == "never" {
        socket
            .launch_candidate_at(ask, &f.deployment, &f.home, |_| Ok("fixture-armed".into()))
            .unwrap()
    } else {
        // Use the shared relay configuration and the worker's general policy.
        let mut settings = ask.configure(&f.deployment, &f.home).unwrap();
        settings["approvalPolicy"] = json!(policy);
        let started = socket.call("thread/start", settings).unwrap();
        assert_eq!(started["approvalPolicy"], policy);
        assert_eq!(started["approvalsReviewer"], "user");
        let thread = id(&started["thread"]["id"]).unwrap();
        let turn = socket
            .call(
                "turn/start",
                json!({"threadId":thread,"clientUserMessageId":"fixture-armed",
                    "outputSchema":ask.schema,"input":[{"type":"text","text":ask.prompt}]}),
            )
            .unwrap();
        (thread.into(), id(&turn["turn"]["id"]).unwrap().into())
    };
    let binding = Binding::new(1, thread_id, turn).unwrap();

    let deadline = Instant::now() + Duration::from_secs(24);
    loop {
        assert!(Instant::now() < deadline, "fixture turn timed out");
        match socket.read(binding.thread()) {
            Ok(view) => {
                assert!(socket.candidate_events(&binding).is_ok());
                assert!(socket.events().is_empty(), "unexpected approval prompt");
                if snapshot::terminal(&view, binding.thread(), binding.turn()).is_ok() {
                    let called = view["turns"][0]["items"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .filter(|item| {
                            item["type"] == "mcpToolCall"
                                && item["server"] == "simulator"
                                && item["status"] == "completed"
                                && item["error"].is_null()
                        })
                        .map(|item| item["tool"].as_str().unwrap())
                        .collect::<Vec<_>>();
                    assert_eq!(called, SIMULATOR_TOOLS);
                    break;
                }
            }
            Err(e) if e == RPC_REJECTED => (),
            Err(e) => panic!("{e}"),
        }
        thread::sleep(Duration::from_millis(40));
    }
    assert_eq!(
        fs::read_to_string(marker)
            .unwrap()
            .lines()
            .collect::<Vec<_>>(),
        SIMULATOR_TOOLS
    );
    provider.join().unwrap();
}
