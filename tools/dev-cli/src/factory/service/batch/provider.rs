use super::*;
use std::{
    net::{SocketAddr, TcpStream},
    sync::atomic::{AtomicBool, Ordering},
    thread::{self, JoinHandle},
};

pub(super) struct Server {
    stop: Arc<AtomicBool>,
    addr: SocketAddr,
    thread: Option<JoinHandle<()>>,
}
impl Drop for Server {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        let _ = TcpStream::connect(self.addr);
        if self.thread.take().unwrap().join().is_err() && !thread::panicking() {
            panic!("provider failed")
        }
    }
}
fn plan(issue: u64) -> Value {
    let code = issue != 1;
    let mut work = json!({"key":"work","kind":"Check","objective":"Check the boundary","evidence":"Observe inclusive date","paths":[],"deps":[],"criteria":["inclusive"],"review":null,"contract":{"inputs":[],"delivery":"Verified","output":"Evidence"}});
    if code {
        work["kind"] = json!("Code");
        work["paths"] = json!(["src"]);
        work["contract"] = json!({"inputs":[],"delivery":"Integration","output":"Change"});
    }
    if issue == 10 {
        work["contract"]["inputs"] = json!([{"issue":2,"revision":1,"task":"work","output":"Change"},{"issue":1,"revision":1,"task":"work","output":"Evidence"}]);
    }
    let mut tasks = vec![work];
    if code {
        tasks.push(json!({"key":"deliver","kind":"Integration","objective":"Deliver issue","evidence":"Protected merge","paths":[],"deps":["work"],"criteria":[],"review":null,"contract":{"inputs":[],"delivery":"Integration","output":"Integration"}}));
    }
    json!({"outcome":"submitted","reason":"","tasks":tasks})
}
fn work(w: &mut World, prompt: &Value, issue: u64, run: u64, with_native: bool) -> Value {
    let head = prompt["head"].as_str().unwrap();
    assert_eq!(prompt["revision"], 1);
    if issue == 10 {
        assert!(w.merged.contains(&2));
        assert_eq!(prompt["external_inputs"].as_array().unwrap().len(), 2);
    }
    if issue == 9 {
        if !w.checkpoint {
            w.checkpoint = true;
            return json!({"outcome":"continue","head":head,"tree":"","target":"","reason":"Private work saved. Verify inclusive dates next.","observations":[]});
        }
        assert!(!prompt["feedback"].is_null());
    }
    let mut observation = "The first day is included exactly once".to_owned();
    let tree = if issue == 1 {
        String::new()
    } else {
        let tree = w.remote.publish(issue, run, head, issue == 7 && w.conflict);
        if issue == 5 && with_native {
            let checkout = w.remote.checkout(&tree);
            let (tested, evidence) = native::journey(checkout.path(), run);
            assert_eq!(tested, tree);
            observation = evidence;
            w.native = true;
        }
        tree
    };
    json!({"outcome":"submitted","reason":"","target":"","head":head,"tree":tree,"observations":[{"criterion":"inclusive","result":observation}]})
}
pub(super) fn serve(listener: TcpListener, world: Arc<Mutex<World>>, with_native: bool) -> Server {
    let stop = Arc::new(AtomicBool::new(false));
    let quit = stop.clone();
    let addr = listener.local_addr().unwrap();
    let thread = thread::spawn(move || {
        let mut threads = BTreeMap::<String, Value>::new();
        let mut n = 0;
        for stream in listener.incoming() {
            if quit.load(Ordering::Acquire) {
                break;
            }
            let mut ws = tungstenite::accept(stream.unwrap()).unwrap();
            while let Ok(msg) = ws.read() {
                if msg.is_close() {
                    break;
                }
                let req: Value = serde_json::from_str(msg.to_text().unwrap()).unwrap();
                let p = &req["params"];
                let result = match req["method"].as_str().unwrap() {
                    "initialize" => {
                        json!({"userAgent":format!("app/{} test",include_str!("../../codex/CODEX_VERSION").trim())})
                    }
                    "initialized" => continue,
                    "thread/start" | "thread/resume" => {
                        n += 1;
                        let id = p["threadId"]
                            .as_str()
                            .map(str::to_owned)
                            .unwrap_or_else(|| format!("worker-{n}"));
                        json!({"thread":{"id":id,"status":{"type":"idle"}},"modelProvider":"openai","model":p["model"],"reasoningEffort":p["config"]["model_reasoning_effort"],"cwd":p["cwd"],"sandbox":{"type":"workspaceWrite","networkAccess":false},"approvalPolicy":"on-request","approvalsReviewer":"user"})
                    }
                    "turn/start" => {
                        let mut w = world.lock().unwrap();
                        let prompt: Value =
                            serde_json::from_str(p["input"][0]["text"].as_str().unwrap()).unwrap();
                        let run = prompt["run"].as_u64().unwrap();
                        let issue = prompt["issue"].as_u64().unwrap();
                        assert!(w.turns.insert(run), "duplicate turn for {run}");
                        let id = p["threadId"].as_str().unwrap();
                        let tid = format!("turn-{run}");
                        let mut t = json!({"id":id,"status":{"type":"idle"},"turns":[{"id":tid,"status":"completed","itemsView":"full","error":null,"completedAt":1800000000,"items":[{"type":"userMessage","id":"u","clientId":p["clientUserMessageId"],"content":p["input"]}]}]});
                        let planner = prompt["task"]["kind"] == "Planning";
                        if issue == 11 {
                            w.broken = true;
                            t["status"] = json!({"type":"active","activeFlags":[]});
                            t["turns"][0]["status"] = json!("inProgress");
                            t["turns"][0]["completedAt"] = Value::Null;
                        } else {
                            let answer = if planner {
                                plan(issue)
                            } else {
                                work(&mut w, &prompt, issue, run, with_native)
                            };
                            t["turns"][0]["items"].as_array_mut().unwrap().push(json!({"type":"agentMessage","id":"a","text":answer.to_string(),"phase":"final_answer"}));
                        }
                        threads.insert(id.to_owned(), t);
                        if !planner && issue == 2 && !w.lost {
                            w.lost = true;
                            break;
                        }
                        json!({"turn":{"id":tid}})
                    }
                    "thread/read" => json!({"thread":threads[p["threadId"].as_str().unwrap()]}),
                    m => panic!("unexpected provider call {m}"),
                };
                ws.send(tungstenite::Message::Text(
                    json!({"id":req["id"],"result":result}).to_string().into(),
                ))
                .unwrap();
            }
        }
    });
    Server {
        stop,
        addr,
        thread: Some(thread),
    }
}
