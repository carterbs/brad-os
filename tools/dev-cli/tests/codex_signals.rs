//! CI transcript replay. Requires the Codex executable and loopback sockets.
//! cargo test -p dev-cli --test codex_signals -- --ignored --nocapture
#![cfg(unix)]
use dev_cli::factory::{
    codex::{classify, output_schema, Binding, Client, Ownership, Signal},
    store::Store,
    *,
};
#[path = "../src/factory/fixtures.rs"]
mod fixtures;

use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    env, fs,
    io::{BufRead, BufReader, Read, Write},
    net::TcpListener,
    os::unix::net::UnixStream,
    process::{Child, Command as Process, Stdio},
    thread,
    time::{Duration, Instant},
};

const TIMEOUT: Duration = Duration::from_secs(10);

// A local Responses endpoint with exactly one scripted reply per turn.
// Check what Codex sent on the wire, including the requested output schema.
fn respond(listener: &TcpListener, idx: u64, prompt: &str, result: Option<&Value>) {
    let deadline = Instant::now() + TIMEOUT;
    let mut socket = loop {
        match listener.accept() {
            Ok((socket, _)) => break socket,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                assert!(Instant::now() < deadline, "no Responses request");
                thread::sleep(Duration::from_millis(10));
            }
            Err(e) => panic!("{e}"),
        }
    };
    socket.set_nonblocking(false).unwrap();
    socket.set_read_timeout(Some(TIMEOUT)).unwrap();
    socket.set_write_timeout(Some(TIMEOUT)).unwrap();
    let mut input = BufReader::new(&socket);
    let mut line = String::new();
    input.read_line(&mut line).unwrap();
    assert!(line.starts_with("POST /v1/responses "));
    let mut length = None;
    loop {
        line.clear();
        assert!(input.read_line(&mut line).unwrap() > 0);
        if line == "\r\n" {
            break;
        }
        let (key, value) = line.split_once(':').unwrap();
        assert!(!key.eq_ignore_ascii_case("authorization"));
        if key.eq_ignore_ascii_case("content-length") {
            length = Some(value.trim().parse::<usize>().unwrap());
        }
    }
    let mut body = vec![0; length.unwrap()];
    input.read_exact(&mut body).unwrap();
    let request: Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(request["text"]["format"]["schema"], output_schema());
    assert_eq!(request["text"]["format"]["strict"], true);
    assert_eq!(request["model"], "fixture/model");
    assert_eq!(request["stream"], true);
    let user = request["input"].as_array().unwrap().last().unwrap();
    assert_eq!(user["role"], "user");
    assert_eq!(user["content"][0]["type"], "input_text");
    assert_eq!(user["content"][0]["text"], prompt);
    let Some(result) = result else {
        let body = r#"{"error":{"type":"invalid_request_error","message":"Forbidden"}}"#;
        write!(socket,"HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",body.len()).unwrap();
        return;
    };
    let id = format!("response_{idx}");
    let item = json!({"id":format!("message_{idx}"),"type":"message","role":"assistant",
        "status":"completed","content":[{"type":"output_text","text":result.to_string()}]});
    write!(
        socket,
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
    )
    .unwrap();
    for event in [
        json!({"type":"response.created","response":{"id":id,"status":"in_progress","output":[]}}),
        json!({"type":"response.output_item.done","output_index":0,"item":item}),
        json!({"type":"response.completed","response":{"id":id,"status":"completed","output":[item]}}),
    ] {
        write!(
            socket,
            "event: {}\ndata: {event}\n\n",
            event["type"].as_str().unwrap()
        )
        .unwrap();
    }
}

struct Server {
    child: Child,
    messages: BufReader<UnixStream>,
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Server {
    fn send(&mut self, msg: Value) {
        writeln!(self.child.stdin.as_mut().unwrap(), "{msg}").unwrap();
    }

    fn call(&mut self, id: u64, method: &str, params: Value) -> Value {
        self.send(json!({"id":id,"method":method,"params":params}));
        let deadline = Instant::now() + TIMEOUT;
        let msg = loop {
            assert!(Instant::now() < deadline, "timed out waiting for {method}");
            let mut line = String::new();
            self.messages.read_line(&mut line).unwrap();
            let msg: Value = serde_json::from_str(&line).unwrap();
            if msg["id"] == id {
                break msg;
            }
        };
        assert!(msg["error"].is_null(), "{method}: {}", msg["error"]);
        msg["result"].clone()
    }
}

#[test]
#[ignore = "requires installed Codex App Server and permission to bind loopback"]
fn replay_two_assignments_through_codex_and_sqlite() {
    replay(false);
}

#[test]
#[ignore = "requires installed Codex App Server and permission to bind loopback"]
fn forbidden_gateway_cannot_release_a_claim() {
    replay(true);
}

fn replay(forbidden: bool) {
    let home = tempfile::tempdir().unwrap();
    use sha2::{Digest, Sha256};
    let schemas = home.path().join("schemas");
    assert!(Process::new("codex")
        .args(["app-server", "generate-json-schema", "--out"])
        .arg(&schemas)
        .env_clear()
        .env("PATH", env::var_os("PATH").unwrap())
        .env("HOME", home.path())
        .env("CODEX_HOME", home.path())
        .current_dir(home.path())
        .status()
        .unwrap()
        .success());
    let bytes = fs::read(schemas.join("codex_app_server_protocol.schemas.json")).unwrap();
    assert_eq!(
        format!("{:x}", Sha256::digest(bytes)),
        include_str!("../../../formal/factory/CODEX_SCHEMA_SHA256").trim(),
        "review the App Server protocol changes per docs/factory/verification.md"
    );
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    fs::write(
        home.path().join("config.toml"),
        format!(
            r#"
model_provider = "fixture"
[model_providers.fixture]
name = "fixture"
base_url = "http://{}/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
"#,
            listener.local_addr().unwrap()
        ),
    )
    .unwrap();
    let mut child = Process::new("codex")
        .args(["app-server", "--listen", "stdio://"])
        .env_clear()
        .env("PATH", env::var_os("PATH").unwrap())
        .env("HOME", home.path())
        .env("CODEX_HOME", home.path())
        .current_dir(home.path())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut stdout = child.stdout.take().unwrap();
    let (mut tx, rx) = UnixStream::pair().unwrap();
    rx.set_read_timeout(Some(TIMEOUT)).unwrap();
    let mut server = Server {
        child,
        messages: BufReader::new(rx),
    };
    thread::spawn(move || {
        let _ = std::io::copy(&mut stdout, &mut tx);
    });
    let initialized = server.call(
        1,
        "initialize",
        json!({"clientInfo":{"name":"factory-smoke","title":"Factory","version":"1"}}),
    );
    server.send(json!({"method":"initialized","params":{}}));
    // Only the planner and Responses endpoint are scripted. Both worker
    // assignments originate in the durable scheduler's launch outbox.
    let database = tempfile::tempdir().unwrap();
    let path = database.path().join("scheduler.db");
    let mut db = Store::open(&path, fixtures::policy()).unwrap();
    db.apply(&fixtures::agree(1)).unwrap();
    let mut plan = fixtures::plan();
    plan.tasks[0].objective =
        "Check whether 2 + 2 equals 4. If correct, submit the result for verification.".into();
    let mut second = fixtures::spec();
    second.key = "b".into();
    second.objective =
        "Check the invoice total. The required invoice was not supplied. Report the blocker."
            .into();
    plan.tasks.push(second);
    let observe = |id, at, run, report| Envelope {
        schema: 1,
        source: "runtime".into(),
        actor: Actor::Provider,
        expected: None,
        id,
        at,
        command: dev_cli::factory::Command::Observe { run, report },
    };
    let (id, Effect::Launch { run, .. }) = db.claim_runtime().unwrap().unwrap() else {
        panic!("missing planner")
    };
    db.apply(&observe(id, 1, run, Report::Plan(plan))).unwrap();
    assert_eq!(db.snapshot().unwrap().claims().len(), 2);
    let mut threads = std::collections::BTreeSet::new();
    for (idx, outcome, reason, expected) in [
        (2, "submitted", "", Signal::Submitted),
        (
            5,
            "blocked",
            "missing input",
            Signal::Blocked("missing input".into()),
        ),
    ] {
        let (operation, Effect::Launch { run, spec, .. }) = db.claim_runtime().unwrap().unwrap()
        else {
            panic!("missing worker")
        };
        assert_eq!(spec.key, if outcome == "submitted" { "a" } else { "b" });
        let start = server.call(
            idx,
            "thread/start",
            json!({"modelProvider":"fixture","model":"fixture/model","ephemeral":false}),
        );
        let thread_id = start["thread"]["id"].as_str().unwrap();
        assert!(threads.insert(thread_id.to_owned()));
        let mut client = Client::new(
            &mut server.messages,
            server.child.stdin.as_mut().unwrap(),
            &initialized,
        )
        .unwrap();
        let prompt = format!(
            "{} Use no tools. Answer using only the required structured outcome.",
            spec.objective
        );
        let turn_id = client.start(thread_id, &prompt).unwrap();
        let binding = Binding::new(run, thread_id.into(), turn_id.clone()).unwrap();
        db.apply(&observe(operation, idx, run, binding.started(spec.model)))
            .unwrap();
        let reply = json!({"outcome":outcome,"reason":reason});
        respond(&listener, idx, &prompt, (!forbidden).then_some(&reply));
        let snapshot = client.wait(thread_id, &turn_id).unwrap();
        if forbidden {
            assert_eq!(snapshot["status"]["type"], "systemError");
            assert_eq!(snapshot["turns"][0]["status"], "failed");
            let (signal, change) = binding
                .reconcile(&mut db, &mut client, Ownership::Unresolved, idx + 1)
                .unwrap();
            assert!(matches!(signal, Signal::Uncertain(_)));
            let state = change.unwrap().state;
            assert_eq!(state.runs[&run].phase, RunPhase::Unknown);
            assert_eq!(state.claims().len(), 2);
            assert!(state
                .pending
                .values()
                .any(|e| matches!(e,Effect::Observe{run:id} if *id==run)));
            db.verify_replay().unwrap();
            return;
        }
        assert_eq!(snapshot["status"]["type"], "idle");
        assert_eq!(snapshot["turns"][0]["status"], "completed");
        let items = snapshot["turns"][0]["items"].as_array().unwrap();
        let [user, agent] = items.as_slice() else {
            panic!("unexpected transcript items")
        };
        assert_eq!(user["type"], "userMessage");
        assert_eq!(user["content"][0]["text"], prompt);
        assert_eq!(agent["type"], "agentMessage");
        assert_eq!(agent["text"], reply.to_string());
        assert_eq!(classify(&snapshot, thread_id, &turn_id), expected);
        drop(db);
        db = Store::open_existing(&path, fixtures::policy()).unwrap();
        runtime::recover(&mut db, idx + 1).unwrap();
        let state = db.snapshot().unwrap();
        let restored = Binding::restore(state.runs[&run].session.as_ref().unwrap()).unwrap();
        assert_eq!(binding, restored);
        assert!(state
            .claims()
            .iter()
            .any(|(_, slot)| *slot == state.runs[&run].slot));
        // The scripted endpoint returns only a message, never a tool call.
        // The idle dedicated thread has no other executor or child processes.
        let (signal, change) = restored
            .reconcile(&mut db, &mut client, Ownership::Stopped, idx + 2)
            .unwrap();
        assert_eq!(signal, expected);
        let state = change.unwrap().state;
        let status = &state.issues[&1].tasks[&spec.key].status;
        match signal {
            Signal::Submitted => assert_eq!(*status, Status::Checking(run)),
            Signal::Blocked(_) => assert!(matches!(status, Status::Blocked(_))),
            _ => panic!("unexpected outcome"),
        }
        eprintln!(
            "run {run} -> {status:?}, {} claims remain",
            state.claims().len()
        );
    }
    assert!(db.snapshot().unwrap().claims().is_empty());
    db.verify_replay().unwrap();
}
