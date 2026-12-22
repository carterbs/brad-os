//! CI supplies the pinned Codex executable. All Responses traffic terminates
//! at this test's loopback socket. No credentials or model calls are required.
#![cfg(unix)]

use dev_cli::factory::{codex, store::Store, *};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    env, fs,
    io::{BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream},
    path::Path,
    process::{Child, Command as Process, Stdio},
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

#[path = "../src/factory/fixtures.rs"]
mod fixtures;

struct Daemon(Child);
impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn isolated(program: &str, home: &Path) -> Process {
    let mut cmd = Process::new(program);
    cmd.env_clear()
        .env("PATH", env::var_os("PATH").unwrap())
        .env("HOME", home)
        .env("CODEX_HOME", home)
        .current_dir(home)
        .stdin(Stdio::null());
    cmd
}

fn request(socket: &mut TcpStream) -> Option<Value> {
    socket.set_nonblocking(false).unwrap();
    socket
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    socket
        .set_write_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    let mut input = BufReader::new(&*socket);
    let mut line = String::new();
    input.read_line(&mut line).unwrap();
    let post = line.starts_with("POST /v1/responses ");
    let mut length = None;
    loop {
        line.clear();
        assert!(input.read_line(&mut line).unwrap() > 0);
        if line == "\r\n" {
            break;
        }
        let (name, value) = line.split_once(':').unwrap();
        if name.eq_ignore_ascii_case("content-length") {
            length = Some(value.trim().parse::<usize>().unwrap());
        }
        if name.eq_ignore_ascii_case("authorization") {
            assert_eq!(value.trim(), "Bearer fixture");
        }
    }
    if !post {
        // Codex probes Responses WebSocket support before falling back to SSE.
        write!(
            socket,
            "HTTP/1.1 426 Upgrade Required\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
        )
        .unwrap();
        return None;
    }
    let mut body = vec![0; length.unwrap()];
    input.read_exact(&mut body).unwrap();
    let req: Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(req["text"]["format"]["strict"], true);
    assert_eq!(req["stream"], true);
    Some(req)
}

fn job(key: &str, objective: &str) -> Value {
    json!({"key":key,"kind":"Check","objective":objective,"evidence":"Verification result",
        "deps":[],"paths":[],"criteria":fixtures::plan().tasks[0].criteria,"review":null})
}

fn reply(socket: &mut TcpStream, req: &Value, seen: &mut BTreeSet<&'static str>) {
    let schema = &req["text"]["format"]["schema"];
    let text = req["input"].as_array().unwrap().last().unwrap()["content"][0]["text"]
        .as_str()
        .unwrap();
    let prompt: Value = serde_json::from_str(text).unwrap();
    assert_eq!(prompt["issue"], 1);
    assert_eq!(prompt["intent"]["outcome"], fixtures::intent().outcome);
    let result = if schema["properties"]["tasks"].is_object() {
        assert_eq!(prompt["role"], "Planner");
        assert_eq!(prompt["run"], 1);
        assert!(seen.insert("planner"));
        assert_eq!(req["model"], "gpt-5.4");
        json!({"outcome":"submitted","reason":"","tasks":[
            job("a","Verify arithmetic"),job("b","Check missing invoice")]})
    } else {
        assert!(seen.contains("planner"));
        let required = schema["required"].as_array().unwrap();
        for field in ["outcome", "reason", "head", "evidence"] {
            assert!(required.iter().any(|name| name == field));
        }
        assert_eq!(prompt["head"], "main");
        if prompt["task"]["key"] == "a" {
            assert_eq!(req["model"], "gpt-6.3-astra");
            assert_eq!(req["reasoning"]["effort"], "high");
        } else {
            assert_eq!(req["model"], "gpt-5.4-mini");
        }
        assert_eq!(prompt["role"], "Worker");
        if prompt["task"]["key"] == "a" {
            assert_eq!(prompt["run"], 2);
            assert_eq!(prompt["task"]["objective"], "Verify arithmetic");
            assert!(seen.insert("a"));
            json!({"outcome":"submitted","reason":"","head":prompt["head"],"evidence":"2 + 2 equals 4"})
        } else {
            assert_eq!(prompt["run"], 3);
            assert_eq!(prompt["task"]["key"], "b");
            assert_eq!(prompt["task"]["objective"], "Check missing invoice");
            assert!(seen.insert("b"));
            json!({"outcome":"blocked","reason":"DOT: Missing invoice. Can I use a synthetic fixture?","head":prompt["head"],"evidence":""})
        }
    };
    let id = format!("response_{}", seen.len());
    let item = json!({"id":format!("msg_{}",seen.len()),"type":"message","role":"assistant",
        "status":"completed","content":[{"type":"output_text","text":result.to_string()}]});
    let usage = json!({"input_tokens":20,"input_tokens_details":{"cached_tokens":2},"output_tokens":10,
        "output_tokens_details":{"reasoning_tokens":5},"total_tokens":30});
    write!(
        socket,
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
    )
    .unwrap();
    for event in [
        json!({"type":"response.created","response":{"id":id,"status":"in_progress","output":[]}}),
        json!({"type":"response.output_item.done","output_index":0,"item":item}),
        json!({"type":"response.completed","response":{"id":id,"status":"completed","output":[item],"usage":usage}}),
    ] {
        write!(
            socket,
            "event: {}\ndata: {event}\n\n",
            event["type"].as_str().unwrap()
        )
        .unwrap();
    }
}

#[test]
#[ignore = "CI provides pinned Codex App Server and loopback access"]
fn service_plans_and_refills_through_real_codex() {
    replay(false, false)
}

#[test]
#[ignore = "CI provides pinned Codex App Server and loopback access"]
fn worker_turns_survive_service_crash_without_duplicate_launches() {
    replay(true, false)
}

#[test]
#[ignore = "CI provides pinned Codex App Server and loopback access"]
fn lost_worker_binding_recovers_from_exact_provider_input() {
    replay(true, true)
}

fn replay(crash: bool, lose_binding: bool) {
    const SERVICE: &str = env!("CARGO_BIN_EXE_factory-service");
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let repo = home.join("repo");
    fs::create_dir(&repo).unwrap();
    let gateway = TcpListener::bind("127.0.0.1:0").unwrap();
    gateway.set_nonblocking(true).unwrap();
    let url = format!("http://{}/v1", gateway.local_addr().unwrap());
    fs::write(
        home.join("config.toml"),
        format!("openai_base_url = \"{url}\"\n"),
    )
    .unwrap();
    let address = TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap();
    let ws = format!("ws://{address}");
    let factory = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory");
    let manifest = home.join("agents.toml");
    fs::write(
        &manifest,
        fs::read_to_string(factory.join("agents.toml"))
            .unwrap()
            .replace("carterbs/brad-os", "fixture/offline")
            .replace("ws://127.0.0.1:4500", &ws),
    )
    .unwrap();
    fs::create_dir(home.join("prompts")).unwrap();
    for file in fs::read_dir(factory.join("prompts")).unwrap() {
        let file = file.unwrap();
        fs::copy(file.path(), home.join("prompts").join(file.file_name())).unwrap();
    }
    let policy = home.join("policy.json");
    let mut allowed = fixtures::policy();
    allowed
        .runners
        .get_mut("local")
        .unwrap()
        .efforts
        .insert("high".into());
    fs::write(&policy, serde_json::to_vec(&allowed).unwrap()).unwrap();
    let path = home.join("scheduler.db");
    let mut db = Store::open(&path, allowed.clone()).unwrap();
    let mut agreement = fixtures::agree(1);
    let Command::Agree { routing, .. } = &mut agreement.command else {
        unreachable!()
    };
    routing.by_task.insert(
        "a".into(),
        Route {
            model: Model::Astra,
            effort: Some("high".into()),
        },
    );
    agreement.at = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs();
    if crash {
        let mut cli = isolated(SERVICE, &home)
            .arg("enqueue")
            .arg(&path)
            .arg(&policy)
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        serde_json::to_writer(cli.stdin.take().unwrap(), &agreement).unwrap();
        assert!(cli.wait().unwrap().success());
        assert!(db.snapshot().unwrap().issues.is_empty());
    } else {
        db.apply(&agreement).unwrap();
    }

    let mut server = Daemon(
        isolated("codex", &home)
            .args(["app-server", "--listen", &ws])
            .env("OPENAI_BASE_URL", &url)
            .env("CODEX_API_KEY", "fixture")
            .env("OPENAI_API_KEY", "fixture")
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let deadline = Instant::now() + Duration::from_secs(30);
    while TcpStream::connect(address).is_err() {
        assert!(server.0.try_wait().unwrap().is_none(), "App Server exited");
        assert!(Instant::now() < deadline, "App Server unavailable");
        thread::sleep(Duration::from_millis(20));
    }
    let run = || {
        Daemon(
            isolated(SERVICE, &home)
                .arg("run")
                .arg(&path)
                .arg(&policy)
                .arg(&manifest)
                .arg(&repo)
                .spawn()
                .unwrap(),
        )
    };
    if lose_binding {
        // Crash only the disposable executor between turn/start and Started.
        rusqlite::Connection::open(&path).unwrap().execute_batch(
            "CREATE TRIGGER lose_binding BEFORE INSERT ON service_bindings
            WHEN json_extract(NEW.session,'$.run')=2 BEGIN SELECT RAISE(ABORT,'lost binding'); END;"
        ).unwrap();
    }
    let mut service = run();
    let mut workers = vec![];
    let mut restarted = false;
    let mut seen = BTreeSet::new();
    loop {
        if (!lose_binding || seen.contains("a")) && service.0.try_wait().unwrap().is_some() {
            let exit = service.0.wait().unwrap();
            assert!(
                lose_binding && !restarted && !exit.success(),
                "unexpected service exit"
            );
            let op = db.launch_key(2).unwrap().unwrap();
            assert!(db.binding(&op).unwrap().is_none());
            assert_eq!(db.snapshot().unwrap().claims().len(), 2);
            rusqlite::Connection::open(&path)
                .unwrap()
                .execute_batch("DROP TRIGGER lose_binding")
                .unwrap();
            let provider_thread: String = rusqlite::Connection::open(&path)
                .unwrap()
                .query_row(
                    "SELECT thread FROM service_launch WHERE operation=?",
                    [op],
                    |row| row.get(0),
                )
                .unwrap();
            let mut observer = codex::socket::Socket::connect(&ws).unwrap();
            loop {
                assert!(Instant::now() < deadline);
                let history = observer.read(&provider_thread).unwrap();
                if history["status"]["type"] == "idle" {
                    break;
                }
                thread::sleep(Duration::from_millis(20));
            }
            service = run();
            restarted = true;
        }
        match gateway.accept() {
            Ok((mut socket, _)) => {
                if let Some(req) = request(&mut socket) {
                    if crash && !lose_binding && !restarted && seen.contains("planner") {
                        workers.push((socket, req));
                    } else {
                        reply(&mut socket, &req, &mut seen);
                    }
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(20))
            }
            Err(e) => panic!("{e}"),
        }
        let state = db.snapshot().unwrap();
        if workers.len() == 2
            && [2, 3].iter().all(|id| {
                state
                    .runs
                    .get(id)
                    .is_some_and(|r| r.phase == RunPhase::Running && r.session.is_some())
            })
        {
            // Both live workers have crossed the provider boundary. Preserve
            // the App Server while the service loses its volatile notifications.
            assert_eq!(state.claims().len(), 2);
            drop(service);
            for (mut socket, req) in workers.drain(..) {
                reply(&mut socket, &req, &mut seen);
            }
            // Ensure completions and usage events really occurred offline
            // before restarting the scheduler, independent of machine speed.
            let mut observer = codex::socket::Socket::connect(&ws).unwrap();
            for id in [2, 3] {
                let binding =
                    codex::Binding::restore(state.runs[&id].session.as_ref().unwrap()).unwrap();
                loop {
                    assert!(
                        Instant::now() < deadline,
                        "provider did not finish worker {id}"
                    );
                    let history = observer.read(binding.thread()).unwrap();
                    let turn = history["turns"].as_array().unwrap().last().unwrap();
                    assert_eq!(turn["id"], binding.turn());
                    if turn["status"] == "completed" && history["status"]["type"] == "idle" {
                        assert!(
                            turn["items"][0]["clientId"]
                                .as_str()
                                .is_some_and(|s| s.len() == 64),
                            "missing clientId"
                        );
                        break;
                    }
                    thread::sleep(Duration::from_millis(20));
                }
            }
            drop(observer);
            service = run();
            restarted = true;
        }
        if state
            .issues
            .get(&1)
            .and_then(|i| i.tasks.get("a"))
            .is_some_and(|t| matches!(t.status, Status::Satisfied(_)))
            && state.claims().is_empty()
        {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "timeout after {seen:?}, runs {:?}, pending {:?}",
            state.runs,
            state.pending
        );
    }
    drop((service, server, db));
    assert_eq!(seen, BTreeSet::from(["planner", "a", "b"]));
    let db = Store::open_existing(&path, allowed.clone()).unwrap();
    db.verify_replay().unwrap();
    let state = db.snapshot().unwrap();
    let tasks = &state.issues[&1].tasks;
    assert_eq!(tasks["a"].status, Status::Satisfied(2));
    assert!(matches!(tasks["b"].status, Status::Blocked(_)));
    assert_eq!(state.usage.samples().count(), 3);
    assert_eq!(state.runs.len(), 3);
    assert_eq!(
        db.question(3).unwrap().as_deref(),
        Some("Missing invoice. Can I use a synthetic fixture?")
    );
    assert!(db
        .events(0, 100)
        .unwrap()
        .iter()
        .all(|e| !e.summary.contains("Missing invoice")));
    assert_eq!(restarted, crash);
    let output = isolated(SERVICE, &home)
        .arg("usage")
        .arg(&path)
        .arg(&policy)
        .output()
        .unwrap();
    assert!(output.status.success());
    let report: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report, meter::report(&state));
    assert_eq!(
        report["issues"]["1"]["tasks"]["plan"]["totals"]["input"],
        20
    );
    if crash {
        if !lose_binding {
            assert!(report["totals"]["input"].is_null());
        }
        for run in [2, 3] {
            let operation = db.launch_key(run).unwrap().unwrap();
            assert_eq!(db.binding(&operation).unwrap(), state.runs[&run].session);
        }
        return;
    }
    let totals = state.usage.totals([1, 2, 3]).unwrap();
    assert_eq!(totals.input, Some(60));
    assert_eq!(totals.cached, Some(6));
    assert_eq!(totals.output, Some(30));
    assert_eq!(totals.reasoning, Some(15));
}
