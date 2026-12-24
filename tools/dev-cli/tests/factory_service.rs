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
        "contract":{"inputs":[]},"deps":[],"paths":[],"criteria":fixtures::plan().tasks[0].criteria,"review":null})
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Scenario {
    Ordinary,
    LostBinding,
    Crash,
    Rejoin,
    Checkpoint,
}

const PROGRESS: &str =
    "Upper-bound fixture built. Verify the final minute after the test runner restarts.";
const LOWER: &str = "A record at the first minute is included.";
const UPPER: &str = "The final minute is included and the following minute excluded.";

fn assignment(req: &Value) -> Value {
    let text = req["input"].as_array().unwrap().last().unwrap()["content"][0]["text"]
        .as_str()
        .unwrap();
    serde_json::from_str(text).unwrap()
}

fn checkpoint_result(prompt: &Value, seen: &mut BTreeSet<&'static str>) -> Value {
    let submitted = |proof: &str| {
        json!({"outcome":"submitted","reason":"","target":"",
        "head":prompt["head"],"tree":"","observations":[{"criterion":"inclusive","result":proof}]})
    };
    assert_eq!(prompt["allowed_paths"], json!([]));
    assert_eq!(prompt["task"]["criteria"], json!(["inclusive"]));
    assert_eq!(prompt["task"]["contract"]["delivery"], "Verified");
    let run = prompt["run"].as_u64().unwrap();
    match (run, prompt["task"]["key"].as_str().unwrap()) {
        (2, "a") => {
            assert!(seen.insert("lower"));
            submitted(LOWER)
        }
        (3, "b") => {
            assert!(seen.insert("fixture"));
            assert_eq!(prompt["prior_run"], Value::Null);
            json!({"outcome":"continue","reason":PROGRESS,"target":"",
                "head":prompt["head"],"tree":"","observations":[]})
        }
        (4, "b") => {
            assert!(seen.contains("fixture") && seen.insert("upper"));
            assert_eq!(prompt["prior_run"], 3);
            assert_eq!(prompt["feedback"], format!("Worker checkpoint: {PROGRESS}"));
            submitted(UPPER)
        }
        (5, "c") => {
            assert!(seen.contains("lower") && seen.contains("upper") && seen.insert("range"));
            let deps = prompt["dependency_outputs"].as_array().unwrap();
            assert_eq!(deps.len(), 2);
            for (receipt, (key, predecessor, observation)) in
                deps.iter().zip([("a", 2, LOWER), ("b", 4, UPPER)])
            {
                assert_eq!(receipt["task"], key);
                assert_eq!(receipt["run"], predecessor);
                assert_eq!(receipt["proof"]["head"], prompt["head"]);
                assert_eq!(receipt["proof"]["observations"]["inclusive"], observation);
            }
            submitted("Both endpoints passed on the assigned revision.")
        }
        unknown => panic!("unexpected launch {unknown:?}"),
    }
}

fn reply(
    socket: &mut TcpStream,
    req: &Value,
    seen: &mut BTreeSet<&'static str>,
    scenario: Scenario,
) {
    let schema = &req["text"]["format"]["schema"];
    let prompt = assignment(req);
    let guidance = req["input"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|item| item["role"] == "developer")
        .flat_map(|item| item["content"].as_array().unwrap())
        .filter_map(|item| item["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n");
    assert_eq!(prompt["issue"], 1);
    assert_eq!(prompt["intent"]["outcome"], fixtures::intent().outcome);
    let result = if schema["properties"]["tasks"].is_object() {
        assert!(guidance.contains("required `contract`") && guidance.contains("available_inputs"));
        let job_schema = &schema["properties"]["tasks"]["items"]["properties"];
        assert_eq!(job_schema["contract"]["required"], json!(["inputs"]));
        assert_eq!(job_schema["kind"]["enum"], json!(["Code", "Check", "Review"]));
        assert_eq!(prompt["available_inputs"], json!([]));
        assert_eq!(prompt["role"], "Planner");
        assert_eq!(prompt["run"], 1);
        assert!(seen.insert("planner"));
        assert_eq!(req["model"], "gpt-5.4");
        if scenario == Scenario::Checkpoint {
            let mut last = job("c", "Check both endpoints on the same source revision");
            last["deps"] = json!(["a", "b"]);
            json!({"outcome":"submitted","reason":"","tasks":[
                job("a","Verify lower endpoint"), job("b","Verify upper endpoint"), last]})
        } else {
            json!({"outcome":"submitted","reason":"","tasks":[
                job("a","Verify arithmetic"),job("b","Check missing invoice")]})
        }
    } else {
        assert!(seen.contains("planner"));
        assert!(
            guidance.contains("This assignment is read-only") && guidance.contains("`continue`")
        );
        assert!(!guidance.contains("follow these steps") && !guidance.contains("in `evidence`"));
        let required = schema["required"].as_array().unwrap();
        for field in [
            "outcome",
            "reason",
            "target",
            "head",
            "tree",
            "observations",
        ] {
            assert!(required.iter().any(|name| name == field));
        }
        assert_eq!(prompt["head"], "1".repeat(40));
        if prompt["task"]["key"] == "a" {
            assert_eq!(req["model"], "gpt-6.3-astra");
            assert_eq!(req["reasoning"]["effort"], "high");
        } else {
            assert_eq!(req["model"], "gpt-5.4-mini");
        }
        assert_eq!(prompt["role"], "Worker");
        if scenario == Scenario::Checkpoint {
            checkpoint_result(&prompt, seen)
        } else if prompt["task"]["key"] == "a" {
            assert_eq!(prompt["run"], 2);
            assert_eq!(prompt["task"]["objective"], "Verify arithmetic");
            assert!(seen.insert("a"));
            json!({"outcome":"submitted","reason":"","head":prompt["head"],"target":"","tree":"","observations":[{"criterion":"inclusive","result":"2 + 2 equals 4"}]})
        } else {
            assert_eq!(prompt["run"], 3);
            assert_eq!(prompt["task"]["key"], "b");
            assert_eq!(prompt["task"]["objective"], "Check missing invoice");
            assert!(seen.insert("b"));
            json!({"outcome":"blocked","reason":"DOT: Missing invoice. Can I use a synthetic fixture?","head":prompt["head"],"target":"","tree":"","observations":[]})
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
    replay(Scenario::Ordinary)
}

#[test]
#[ignore = "CI provides pinned Codex App Server and loopback access"]
fn worker_turns_survive_service_crash_without_duplicate_launches() {
    replay(Scenario::Crash)
}

#[test]
#[ignore = "CI provides pinned Codex App Server and loopback access"]
fn reconnect_before_completion_keeps_both_workers_and_usage() {
    replay(Scenario::Rejoin)
}

#[test]
#[ignore = "CI provides pinned Codex App Server and loopback access"]
fn lost_worker_binding_recovers_from_exact_provider_input() {
    replay(Scenario::LostBinding)
}

#[test]
#[ignore = "CI provides pinned Codex App Server and loopback access"]
fn worker_checkpoint_survives_crash_and_unblocks_dependent_without_intervention() {
    replay(Scenario::Checkpoint)
}

fn replay(scenario: Scenario) {
    let crash = scenario != Scenario::Ordinary;
    let lose_binding = scenario == Scenario::LostBinding;
    let paused: &[u64] = match scenario {
        Scenario::Crash | Scenario::Rejoin => &[2, 3],
        Scenario::Checkpoint => &[4],
        _ => &[],
    };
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
    let Command::Agree { routing, head, .. } = &mut agreement.command else {
        unreachable!()
    };
    *head = "1".repeat(40);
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
                    if !restarted && paused.contains(&assignment(&req)["run"].as_u64().unwrap()) {
                        workers.push((socket, req));
                    } else {
                        reply(&mut socket, &req, &mut seen, scenario);
                    }
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(20))
            }
            Err(e) => panic!("{e}"),
        }
        let state = db.snapshot().unwrap();
        if !paused.is_empty()
            && workers.len() == paused.len()
            && paused.iter().all(|id| {
                state
                    .runs
                    .get(id)
                    .is_some_and(|r| r.phase == RunPhase::Running && r.session.is_some())
            })
        {
            // The selected workers have crossed the provider boundary. Preserve
            // the App Server while the service loses its volatile notifications.
            if scenario == Scenario::Checkpoint {
                assert_eq!(state.feedback[&3], format!("Worker checkpoint: {PROGRESS}"));
                assert_eq!(state.runs[&4].parent, Some(3));
                assert_eq!(state.issues[&1].tasks["c"].status, Status::Waiting);
            } else {
                assert_eq!(state.claims().len(), 2);
            }
            drop(service);
            if scenario == Scenario::Rejoin {
                service = run();
                restarted = true;
                // Both original workers are still in progress. Only return
                // their final usage once the executor has observed both.
                loop {
                    assert!(Instant::now() < deadline, "reconciliation timeout");
                    let after = db.snapshot().unwrap();
                    if after.version > state.version
                        && after.recovering.is_empty()
                        && paused.iter().all(|id| {
                            after.runs[id].phase == RunPhase::Running
                                && after.runs[id].session == state.runs[id].session
                        })
                    {
                        break;
                    }
                    thread::sleep(Duration::from_millis(20));
                }
                for (mut socket, req) in workers.drain(..) {
                    reply(&mut socket, &req, &mut seen, scenario);
                }
                continue;
            }
            for (mut socket, req) in workers.drain(..) {
                reply(&mut socket, &req, &mut seen, scenario);
            }
            // Ensure completions and usage events really occurred offline
            // before restarting the scheduler, independent of machine speed.
            let mut observer = codex::socket::Socket::connect(&ws).unwrap();
            for &id in paused {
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
        if scenario == Scenario::Checkpoint {
            if state
                .issues
                .get(&1)
                .is_some_and(|i| i.phase == Phase::Verified)
            {
                break;
            }
        } else if state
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
    let db = Store::open_existing(&path, allowed.clone()).unwrap();
    db.verify_replay().unwrap();
    let state = db.snapshot().unwrap();
    let tasks = &state.issues[&1].tasks;
    assert_eq!(restarted, crash);
    if scenario == Scenario::Checkpoint {
        assert_eq!(
            seen,
            BTreeSet::from(["planner", "lower", "fixture", "upper", "range"])
        );
        assert_eq!(state.runs.len(), 5);
        assert_eq!(state.issues[&1].phase, Phase::Verified);
        assert!(
            state.claims().is_empty() && state.pending.is_empty() && state.attention.is_empty()
        );
        assert_eq!(state.runs[&3].phase, RunPhase::Stopped("Continue".into()));
        assert_eq!(state.runs[&4].parent, Some(3));
        assert_eq!(state.feedback[&3], format!("Worker checkpoint: {PROGRESS}"));
        assert!(!state.proofs.contains_key(&3));
        assert_eq!(state.proofs[&4].observations["inclusive"], UPPER);
        assert_eq!(state.usage.samples().count(), 5);
        for (key, run) in [("a", 2), ("b", 4), ("c", 5)] {
            assert_eq!(tasks[key].status, Status::Satisfied(run));
            assert_eq!((tasks[key].repairs, tasks[key].retries), (0, 0));
        }
        for run in 1..=5 {
            assert!(db.question(run).unwrap().is_none());
            let op = db.launch_key(run).unwrap().unwrap();
            assert_eq!(db.binding(&op).unwrap(), state.runs[&run].session);
        }
        return;
    }
    assert_eq!(seen, BTreeSet::from(["planner", "a", "b"]));
    assert_eq!(tasks["a"].status, Status::Satisfied(2));
    assert_eq!(state.proofs[&2].observations["inclusive"], "2 + 2 equals 4");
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
    if crash && scenario != Scenario::Rejoin {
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
