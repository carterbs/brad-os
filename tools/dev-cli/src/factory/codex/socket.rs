//! Synchronous transport for a dedicated, trusted loopback App Server.
//! The durable caller owns operation keys. Never retry an ambiguous launch.
use crate::factory::service::identity;
use serde_json::{json, Value};
use std::net::{Ipv4Addr, TcpStream};
use std::path::Path;
use std::time::{Duration, Instant};
use tungstenite::client::IntoClientRequest;
use tungstenite::{client::client_with_config, protocol::WebSocketConfig, Message, WebSocket};

mod candidate;
#[cfg(test)]
pub(in crate::factory) use candidate::tests::{candidate_inventory, candidate_settings};
pub(in crate::factory) use candidate::{CandidateContinuation, CandidateLaunch};

const SIMULATOR_TOOLS: [&str; 11] = [
    "simulator_inspect",
    "simulator_reset",
    "simulator_start",
    "simulator_status",
    "simulator_stop",
    "simulator_swipe",
    "simulator_tap",
    "simulator_tap_at",
    "simulator_tap_id",
    "simulator_type",
    "simulator_type_focused",
];

fn assigned_simulator(deployment: &Path, relay: &Path) -> Value {
    // This relay is assigned by the host for one VM lease.
    let approvals = SIMULATOR_TOOLS
        .into_iter()
        .map(|tool| (tool.into(), json!({"approval_mode":"approve"})))
        .collect::<serde_json::Map<String, Value>>();
    let bin = deployment.join("bin");
    json!({"simulator": {
        "command":bin.join("factory-vm"), "cwd":bin, "args":["--mcp-relay",relay],
        "enabled":true, "required":true, "tool_timeout_sec":240,
        "enabled_tools":SIMULATOR_TOOLS, "default_tools_approval_mode":"prompt", "tools":approvals
    }})
}

pub(crate) enum ArtifactAccess {
    Source,
    Output(std::path::PathBuf),
}
impl ArtifactAccess {
    fn configure(&self, params: &mut Value, cwd: &str) -> Result<(), String> {
        let home = std::env::var("HOME").map_err(|_| "missing home")?;
        if !std::path::Path::new(&home).is_absolute() {
            return Err("invalid home".into());
        }
        let mut fs = json!({home:"deny",cwd:"read"});
        if let Self::Output(file) = self {
            if file.parent()
                != Some(
                    std::path::Path::new(cwd)
                        .join(".cache/factory-artifacts")
                        .as_path(),
                )
            {
                return Err("output outside repository artifact directory".into());
            }
            fs[file.to_str().ok_or("invalid output")?] = json!("write");
        }
        params.as_object_mut().unwrap().remove("sandbox");
        let cfg = &mut params["config"];
        cfg["permissions"] = json!({"factory-artifact":{"extends":":read-only","filesystem":fs}});
        cfg["default_permissions"] = json!("factory-artifact");
        cfg["shell_environment_policy"] = json!({"inherit":"none","set":{"PATH":"/usr/bin:/bin:/usr/sbin:/sbin","GIT_OPTIONAL_LOCKS":"0"}});
        Ok(())
    }
    fn matches(&self, response: &Value) -> bool {
        let sandbox = &response["sandbox"];
        response["activePermissionProfile"]["id"] == "factory-artifact"
            && response["activePermissionProfile"]["extends"] == ":read-only"
            && sandbox["networkAccess"] == false
            && match self {
                Self::Source => sandbox["type"] == "readOnly",
                Self::Output(path) => {
                    sandbox["type"] == "workspaceWrite"
                        && sandbox["writableRoots"] == json!([path])
                        && sandbox["excludeSlashTmp"] == true
                        && sandbox["excludeTmpdirEnvVar"] == true
                }
            }
    }
}
const MAX_FRAME: usize = 8 * 1024 * 1024;
// thread/read returns the entire history, including command output.
const MAX_HISTORY: usize = 64 * 1024 * 1024;
const MAX_BUFFER: usize = 16 * 1024 * 1024;
const TIMEOUT: Duration = Duration::from_secs(15);
const INVALID: &str = "invalid Codex App Server message";
pub(in crate::factory) const RPC_REJECTED: &str = "Codex request failed";
pub(in crate::factory) const HISTORY_LIMIT: &str =
    "Codex WebSocket capacity exceeded (64 MiB receive limit)";
pub(in crate::factory) const REQUEST_LIMIT: &str = "oversized Codex request";
pub(in crate::factory) const EVENT_COUNT: &str = "Codex event count exceeded";
pub(in crate::factory) const EVENT_BYTES: &str = "Codex event bytes exceeded";
pub(in crate::factory) const RESPONSE_TIMEOUT: &str = "Codex response timeout";
pub(in crate::factory) const TRANSPORT: &str = "Codex App Server transport failure";

trait Stream: std::io::Read + std::io::Write + Send {
    fn timeout(&self, duration: Duration) -> std::io::Result<()>;
}
impl Stream for TcpStream {
    fn timeout(&self, duration: Duration) -> std::io::Result<()> {
        self.set_read_timeout(Some(duration))
    }
}

pub struct Socket {
    ws: WebSocket<Box<dyn Stream>>,
    seq: u64,
    pending: Vec<Value>,
    buffered: usize,
}

fn id(v: &Value) -> Result<&str, String> {
    v.as_str()
        .filter(|s| !s.trim().is_empty() && s.len() <= 512 && !s.chars().any(char::is_control))
        .ok_or_else(|| INVALID.into())
}

fn handshake(
    endpoint: &str,
    load: impl FnOnce() -> Result<String, &'static str>,
) -> Result<tungstenite::handshake::client::Request, String> {
    let mut request = endpoint.into_client_request().map_err(|_| TRANSPORT)?;
    if endpoint == identity::ENDPOINT {
        let cap = load()?;
        let cap = cap.trim();
        if cap.is_empty() || cap.chars().any(char::is_whitespace) {
            return Err(TRANSPORT.into());
        }
        let mut header = tungstenite::http::HeaderValue::from_str(&format!("Bearer {cap}"))
            .map_err(|_| TRANSPORT)?;
        header.set_sensitive(true);
        request.headers_mut().insert("Authorization", header);
    }
    Ok(request)
}

impl Socket {
    pub fn connect(endpoint: &str) -> Result<Self, String> {
        Self::dial(endpoint, false)
    }
    pub(in crate::factory) fn connect_host() -> Result<Self, String> {
        Self::dial(identity::ENDPOINT, true)
    }
    fn dial(endpoint: &str, host: bool) -> Result<Self, String> {
        let port = endpoint
            .strip_prefix("ws://127.0.0.1:")
            .map(|s| s.strip_suffix('/').unwrap_or(s))
            .filter(|s| s.bytes().all(|x| x.is_ascii_digit()))
            .and_then(|s| s.parse::<u16>().ok())
            .filter(|&p| p != 0)
            .ok_or("expected ws://127.0.0.1:port")?;
        if port == 4572 && (!host || endpoint != identity::ENDPOINT) {
            return Err(TRANSPORT.into());
        }
        // Dial the literal address. Do not resolve names or follow redirects.
        let stream = TcpStream::connect_timeout(&(Ipv4Addr::LOCALHOST, port).into(), TIMEOUT)
            .map_err(|_| TRANSPORT)?;
        stream
            .set_read_timeout(Some(TIMEOUT))
            .map_err(|_| TRANSPORT)?;
        stream
            .set_write_timeout(Some(TIMEOUT))
            .map_err(|_| TRANSPORT)?;
        Self::initialize(endpoint, Box::new(stream))
    }

    fn initialize(endpoint: &str, stream: Box<dyn Stream>) -> Result<Self, String> {
        let config = WebSocketConfig::default()
            .max_message_size(Some(MAX_HISTORY))
            .max_frame_size(Some(MAX_HISTORY));
        let request = handshake(endpoint, || {
            std::fs::read_to_string(format!("{}/private/ws", identity::ROOT)).map_err(|_| TRANSPORT)
        })?;
        let (ws, _) = client_with_config(request, stream, Some(config)).map_err(|_| TRANSPORT)?;
        let mut client = Self {
            ws,
            seq: 0,
            pending: Vec::new(),
            buffered: 0,
        };
        let init = client.call(
            "initialize",
            json!({"capabilities":{"experimentalApi":true},"clientInfo":{"name":"brados_factory","version":env!("CARGO_PKG_VERSION")}}),
        )?;
        let pin = include_str!("CODEX_VERSION").trim();
        if init["userAgent"]
            .as_str()
            .and_then(|ua| ua.split_ascii_whitespace().next())
            .and_then(|agent| agent.rsplit_once('/'))
            .map(|(_, v)| v)
            != Some(pin)
        {
            return Err("unsupported Codex App Server version".into());
        }
        client.send(json!({"method":"initialized","params":{}}))?;
        Ok(client)
    }

    fn send(&mut self, frame: Value) -> Result<(), String> {
        let text = frame.to_string();
        if text.len() > MAX_FRAME {
            return Err(REQUEST_LIMIT.into());
        }
        self.ws
            .send(Message::text(text))
            .map_err(|_| TRANSPORT.into())
    }

    fn call(&mut self, method: &str, params: Value) -> Result<Value, String> {
        self.seq = self.seq.checked_add(1).ok_or("request ID overflow")?;
        let key = format!("factory-{}", self.seq);
        self.send(json!({"id":key,"method":method,"params":params}))?;
        self.receive(Some(&key), TIMEOUT)?
            .ok_or_else(|| RESPONSE_TIMEOUT.into())
    }

    fn receive(&mut self, key: Option<&str>, timeout: Duration) -> Result<Option<Value>, String> {
        let deadline = Instant::now() + timeout;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Ok(None);
            }
            self.ws.get_ref().timeout(left).map_err(|_| TRANSPORT)?;
            let text = match self.ws.read() {
                Ok(Message::Text(text)) => text,
                Ok(Message::Ping(_) | Message::Pong(_)) => continue,
                Err(tungstenite::Error::Io(e))
                    if matches!(
                        e.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                    ) =>
                {
                    return Ok(None)
                }
                Err(tungstenite::Error::Capacity(_)) => return Err(HISTORY_LIMIT.into()),
                _ => return Err(TRANSPORT.into()),
            };
            let mut frame: Value = serde_json::from_str(&text).map_err(|_| INVALID)?;
            if frame.get("error").is_some() {
                return Err(if key.is_some()
                    && frame["id"].as_str() == key
                    && frame["error"].is_object()
                    && frame.get("result").is_none()
                    && frame.get("method").is_none()
                {
                    RPC_REJECTED
                } else {
                    INVALID
                }
                .into());
            }
            if let Some(method) = frame.get("method") {
                id(method)?;
                if frame.get("result").is_some() {
                    return Err(INVALID.into());
                }
                if self.pending.len() >= 4096 {
                    return Err(EVENT_COUNT.into());
                }
                if self.buffered + text.len() > MAX_BUFFER {
                    return Err(EVENT_BYTES.into());
                }
                // Preserve requests, including approval prompts, without replying.
                self.buffered += text.len();
                self.pending.push(frame);
            } else if key.is_some() && frame["id"].as_str() == key && frame["result"].is_object() {
                return Ok(Some(frame["result"].take()));
            } else {
                return Err(INVALID.into());
            }
        }
    }

    // A required local simulator may still hit App Server's per-tool approval
    // gate. Report infrastructure failure for the bound unattended start only.
    pub(in crate::factory) fn fail_unavailable_simulator_start(
        &mut self,
        event: &Value,
        assignments: impl IntoIterator<Item = super::Binding>,
    ) -> Result<bool, String> {
        let request_id = &event["id"];
        let params = &event["params"];
        let meta = &params["_meta"];
        if event["method"] != "mcpServer/elicitation/request"
            || !(request_id.is_i64() || request_id.is_u64() || id(request_id).is_ok())
            || params["serverName"] != "simulator"
            || params["mode"] != "form"
            || meta["codex_approval_kind"] != "mcp_tool_call"
            || meta["tool_name"] != "simulator_start"
            || !meta["tool_params"]
                .as_object()
                .is_some_and(|args| args.is_empty())
            || !assignments.into_iter().any(|binding| {
                params["threadId"] == binding.thread() && params["turnId"] == binding.turn()
            })
        {
            return Ok(false);
        }
        self.send(json!({
            "id": request_id,
            "error": {"code": -32000, "message": "simulator_start_unavailable"}
        }))?;
        Ok(true)
    }

    pub fn events(&mut self) -> Vec<Value> {
        self.buffered = 0;
        std::mem::take(&mut self.pending)
    }

    pub fn pump(&mut self) -> Result<(), String> {
        self.receive(None, Duration::from_millis(20)).map(|_| ())
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn launch(
        &mut self,
        profile: Option<&str>,
        vm: Option<&str>,
        simulator: Option<&std::path::Path>,
        artifact: Option<&ArtifactAccess>,
        model: &str,
        effort: &str,
        cwd: &str,
        instructions: &str,
        prompt: &str,
        schema: Value,
        resume: Option<&str>,
        before_send: impl FnOnce(&str) -> Result<String, String>,
    ) -> Result<(String, String), String> {
        if !std::path::Path::new(cwd).is_absolute()
            || [model, effort, prompt].iter().any(|s| s.trim().is_empty())
            || resume.is_some_and(|v| v.trim().is_empty())
        {
            return Err("invalid Codex assignment".into());
        }
        let mut params = json!({
            "model":model,"modelProvider":"openai","cwd":cwd,"developerInstructions":instructions,
            "config":{"model_reasoning_effort":effort},"sandbox":"workspace-write",
            "approvalPolicy":"on-request","approvalsReviewer":"user"
        });
        if let Some(access) = artifact {
            if profile.is_some() {
                return Err("artifact cannot use GitHub profile".into());
            }
            access.configure(&mut params, cwd)?;
        } else if let Some(name) = profile {
            if !["code", "integration", "read"].contains(&name) {
                return Err("unexpected role".into());
            }
            params.as_object_mut().unwrap().remove("sandbox");
            params["config"]["default_permissions"] = json!(name);
            params["config"]["shell_environment_policy"] = json!({"inherit":"all","set":{"GH_CONFIG_DIR":format!("{}/{name}",identity::ROOT)}});
        }
        if let Some(credential) = vm {
            if !matches!(profile, Some("code" | "read"))
                || artifact.is_some()
                || resume.is_some()
                || (profile == Some("code") && simulator.is_none())
            {
                return Err("VM requires a fresh Code or read-only verification turn".into());
            }
            params["config"]["shell_environment_policy"]["set"]["BRAD_VM_LEASE"] =
                json!(credential);
        }
        if let Some(path) = simulator {
            if profile != Some("code") || vm.is_none() || resume.is_some() || artifact.is_some() {
                return Err("simulator requires a fresh Code VM".into());
            }
            params["config"]["mcp_servers"] = assigned_simulator(Path::new(identity::ROOT), path);
        }
        let method = if let Some(thread) = resume {
            params["threadId"] = json!(thread);
            "thread/resume"
        } else {
            params["ephemeral"] = json!(false);
            "thread/start"
        };
        let started = self.call(method, params)?;
        let thread = id(&started["thread"]["id"])?;
        if started["modelProvider"] != "openai"
            || started["model"] != model
            || started["reasoningEffort"] != effort
            || started["cwd"] != cwd
            || resume.is_some_and(|s| s != thread || started["thread"]["status"]["type"] != "idle")
            || if let Some(access) = artifact {
                !access.matches(&started)
            } else {
                started["sandbox"]["type"] != "workspaceWrite"
                    || started["sandbox"]["networkAccess"] != profile.is_some()
                    || profile.is_some_and(|name| {
                        started["activePermissionProfile"]["id"] != name
                            || started["activePermissionProfile"]["extends"] != ":workspace"
                            || started["sandbox"]["writableRoots"] != json!([])
                    })
            }
            || started["approvalPolicy"] != "on-request"
            || started["approvalsReviewer"] != "user"
        {
            return Err("unexpected Codex execution settings".into());
        }
        let tag = before_send(thread)?;
        let turn = self.call(
            "turn/start",
            json!({
                "threadId":thread,"clientUserMessageId":tag,"input":[{"type":"text","text":prompt}],
                "outputSchema":schema,"model":model,"effort":effort
            }),
        )?;
        Ok((thread.to_owned(), id(&turn["turn"]["id"])?.to_owned()))
    }

    // A read verifies ownership but does not subscribe to usage events.
    // The pinned server rejoins an active thread by ID without a new turn,
    // new settings, an answer to an approval or a change to its sandbox.
    pub(in crate::factory) fn rejoin_live(
        &mut self,
        observed: &Value,
        binding: &super::Binding,
    ) -> Result<(), String> {
        let thread = binding.thread();
        if !matches!(
            super::snapshot::terminal(observed, thread, binding.turn()),
            Err(super::Signal::Running | super::Signal::Attention(_))
        ) {
            return Ok(());
        }
        let reply = self.call(
            "thread/resume",
            json!({"threadId":thread,"excludeTurns":true}),
        )?;
        if reply["thread"]["id"] != thread {
            return Err(INVALID.into());
        }
        Ok(())
    }

    pub fn read(&mut self, thread: &str) -> Result<Value, String> {
        let mut reply = self.call(
            "thread/read",
            json!({"threadId":thread,"includeTurns":true}),
        )?;
        if id(&reply["thread"]["id"])? != thread {
            return Err("unexpected Codex thread".into());
        }
        Ok(reply["thread"].take())
    }

    pub fn interrupt(&mut self, thread: &str, turn: &str) -> Result<(), String> {
        self.call("turn/interrupt", json!({"threadId":thread,"turnId":turn}))
            .map(|_| ())
    }
}

#[cfg(test)]
pub(in crate::factory) mod tests {
    use super::*;
    use std::{
        cell::Cell,
        collections::VecDeque,
        io::{self, Read, Write},
        sync::mpsc::{channel, Receiver, Sender},
    };

    // A duplex byte stream exercises WebSocket framing without binding a port.
    pub(in crate::factory) struct Pipe {
        tx: Sender<Vec<u8>>,
        rx: Receiver<Vec<u8>>,
        timeout: Cell<Duration>,
        bytes: VecDeque<u8>,
    }
    impl Stream for Pipe {
        fn timeout(&self, duration: Duration) -> io::Result<()> {
            self.timeout.set(duration);
            Ok(())
        }
    }
    impl Read for Pipe {
        fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
            if self.bytes.is_empty() {
                let data = self
                    .rx
                    .recv_timeout(self.timeout.get())
                    .map_err(|_| io::ErrorKind::TimedOut)?;
                self.bytes.extend(data);
            }
            self.bytes.read(out)
        }
    }
    impl Write for Pipe {
        fn write(&mut self, data: &[u8]) -> io::Result<usize> {
            self.tx
                .send(data.to_vec())
                .map_err(|_| io::ErrorKind::BrokenPipe)?;
            Ok(data.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    pub(in crate::factory) type Peer = WebSocket<Pipe>;

    pub(in crate::factory) fn serve(
        f: impl FnOnce(&mut Peer) + Send + 'static,
    ) -> (Result<Socket, String>, std::thread::JoinHandle<()>) {
        let (tx1, rx1) = channel();
        let (tx2, rx2) = channel();
        let pipe = |tx, rx| Pipe {
            tx,
            rx,
            timeout: Cell::new(Duration::from_secs(3)),
            bytes: VecDeque::new(),
        };
        let client = pipe(tx1, rx2);
        let stream = pipe(tx2, rx1);
        let handle = std::thread::spawn(move || {
            let mut ws = tungstenite::accept(stream).unwrap();
            f(&mut ws);
        });
        (
            Socket::initialize("ws://127.0.0.1:8080", Box::new(client)),
            handle,
        )
    }

    pub(in crate::factory) fn take(ws: &mut Peer, method: &str) -> Value {
        let m: Value = serde_json::from_str(ws.read().unwrap().to_text().unwrap()).unwrap();
        assert_eq!(m["method"], method);
        m
    }
    pub(in crate::factory) fn reply(ws: &mut Peer, r: &Value, result: Value) {
        ws.send(Message::text(
            json!({"id":r["id"],"result":result}).to_string(),
        ))
        .unwrap();
    }
    pub(in crate::factory) fn init(ws: &mut Peer) {
        let r = take(ws, "initialize");
        reply(
            ws,
            &r,
            json!({"userAgent":format!("app/{} test",include_str!("CODEX_VERSION").trim())}),
        );
        take(ws, "initialized");
    }
    #[test]
    fn rejoin_only_an_exact_active_turn_without_overrides_or_approval_answers() {
        let (socket, server) = serve(move |ws| {
            init(ws);
            for thread in ["worker", "other"] {
                let r = take(ws, "thread/resume");
                assert_eq!(
                    r["params"],
                    json!({"threadId":"worker","excludeTurns":true})
                );
                reply(ws, &r, json!({"thread":{"id":thread}}));
            }
        });
        let mut socket = socket.unwrap();
        let binding =
            crate::factory::codex::Binding::new(2, "worker".into(), "turn".into()).unwrap();
        let mut thread = json!({"id":"worker","status":{"type":"active","activeFlags":[]},
            "turns":[{"id":"turn","status":"inProgress"}]});
        for bad in [
            json!(null),
            json!({"id":"other"}),
            json!({"id":"worker","turns":[]}),
        ] {
            socket.rejoin_live(&bad, &binding).unwrap();
        }
        thread["turns"][0]["id"] = json!("stale");
        socket.rejoin_live(&thread, &binding).unwrap();
        thread["turns"][0]["id"] = json!("turn");
        socket.rejoin_live(&thread, &binding).unwrap();
        thread["status"]["activeFlags"] = json!(["waitingOnApproval"]);
        assert_eq!(socket.rejoin_live(&thread, &binding).unwrap_err(), INVALID);
        server.join().unwrap();
    }

    pub(in crate::factory) fn terminal_reads(
        reads: Vec<Value>,
    ) -> (Socket, std::thread::JoinHandle<()>) {
        let (socket, server) = serve(move |ws| {
            init(ws);
            for thread in reads {
                let req = take(ws, "thread/read");
                assert_eq!(req["params"]["threadId"], thread["id"]);
                assert_eq!(req["params"]["includeTurns"], true);
                reply(ws, &req, json!({"thread":thread}));
            }
        });
        (socket.unwrap(), server)
    }
    pub(in crate::factory) fn early_read(recover: bool) -> (Socket, std::thread::JoinHandle<()>) {
        let (socket, server) = serve(move |ws| {
            init(ws);
            for i in 0..2 {
                let req = take(ws, "thread/read");
                assert_eq!(req["params"]["threadId"], "new");
                if i == 1 && recover {
                    reply(
                        ws,
                        &req,
                        json!({"thread":{"id":"new","status":{"type":"active","activeFlags":[]},
                        "turns":[{"id":"turn1","status":"inProgress","items":[]}]}}),
                    );
                } else {
                    ws.send(Message::text(json!({"id":req["id"],"error":{"code":-32600,"message":"not yet readable"}}).to_string())).unwrap();
                }
            }
        });
        (socket.unwrap(), server)
    }

    // Use a small receive budget to trigger tungstenite's real Capacity path.
    pub(in crate::factory) fn peer_read(oversized: bool) -> (Socket, std::thread::JoinHandle<()>) {
        let (socket, server) = serve(move |ws| {
            init(ws);
            let req = take(ws, "thread/read");
            if oversized {
                assert_eq!(req["params"]["threadId"], "bad");
                reply(
                    ws,
                    &req,
                    json!({"thread":{"id":"bad","output":"x".repeat(2048)}}),
                );
            } else {
                assert_eq!(req["params"]["threadId"], "good");
                reply(
                    ws,
                    &req,
                    json!({"thread":{"id":"good","status":{"type":"active","activeFlags":[]},
                    "turns":[{"id":"turn2","status":"inProgress","items":[]}]}}),
                );
            }
        });
        let mut socket = socket.unwrap();
        socket
            .ws
            .set_config(|cfg| cfg.max_message_size = Some(1024));
        (socket, server)
    }
    #[test]
    fn notification_count_fails_without_acknowledging_or_losing_queued_events() {
        let (socket, server) = serve(|ws| {
            init(ws);
            let _ = take(ws, "thread/read");
            ws.send(Message::text(r#"{"method":"wake"}"#)).unwrap();
        });
        let mut s = socket.unwrap();
        s.pending = vec![Value::Null; 4096];
        assert_eq!(s.read("task").unwrap_err(), EVENT_COUNT);
        assert_eq!(s.events().len(), 4096);
        server.join().unwrap();
    }
    pub(in crate::factory) fn input_waits() -> (Socket, std::thread::JoinHandle<()>) {
        let (socket, server) = serve(|ws| {
            init(ws);
            for flags in [
                json!(["waitingOnApproval"]),
                json!(["waitingOnUserInput"]),
                json!([]),
            ] {
                let request = take(ws, "thread/read");
                reply(
                    ws,
                    &request,
                    json!({"thread":{"id":"thread","status":{"type":"active","activeFlags":flags},
                    "turns":[{"id":"turn","status":"inProgress","items":[]}]}}),
                );
                if flags == json!(["waitingOnApproval"]) {
                    let req = take(ws, "thread/resume");
                    assert_eq!(
                        req["params"],
                        json!({"threadId":"thread","excludeTurns":true})
                    );
                    ws.send(Message::text(
                        json!({"id":req["id"],"error":{"code":-32600,"message":"rejected"}})
                            .to_string(),
                    ))
                    .unwrap();
                }
            }
        });
        (socket.unwrap(), server)
    }

    pub(in crate::factory) fn assignment(
        answer: Value,
        resume: bool,
    ) -> (Socket, std::thread::JoinHandle<()>) {
        assignment_fixture(answer, resume, None)
    }
    pub(in crate::factory) fn assignment_fixture(
        answer: Value,
        resume: bool,
        bytes: Option<Vec<u8>>,
    ) -> (Socket, std::thread::JoinHandle<()>) {
        let (socket, server) = serve(move |ws| {
            init(ws);
            let r = take(
                ws,
                if resume {
                    "thread/resume"
                } else {
                    "thread/start"
                },
            );
            let mut config = settings();
            config["model"] = r["params"]["model"].clone();
            config["cwd"] = r["params"]["cwd"].clone();
            if resume {
                assert_eq!(r["params"]["threadId"], "task");
            }
            let output = if bytes.is_some() {
                let cfg = &r["params"]["config"];
                assert_eq!(cfg["default_permissions"], "factory-artifact");
                let profile = &cfg["permissions"]["factory-artifact"];
                assert_eq!(profile["extends"], ":read-only");
                let path = profile["filesystem"]
                    .as_object()
                    .unwrap()
                    .iter()
                    .find(|(_, v)| **v == "write")
                    .unwrap()
                    .0
                    .clone();
                config["activePermissionProfile"] =
                    json!({"id":"factory-artifact","extends":":read-only"});
                config["sandbox"] = json!({"type":"workspaceWrite","networkAccess":false,"writableRoots":[path],"excludeTmpdirEnvVar":true,"excludeSlashTmp":true});
                Some(path)
            } else {
                None
            };
            reply(ws, &r, config);
            let r = take(ws, "turn/start");
            if resume && bytes.is_none() {
                let prompt: Value =
                    serde_json::from_str(r["params"]["input"][0]["text"].as_str().unwrap())
                        .unwrap();
                let feedback = prompt["feedback"].as_str().unwrap();
                assert!(
                    feedback == "fixed"
                        || (feedback.starts_with("fixed\n")
                            && feedback.contains("1. Use local data")
                            && feedback.contains("2. Try an empty fixture"))
                );
            }
            if let (Some(path), Some(data)) = (output, bytes) {
                assert_eq!(
                    r["params"]["outputSchema"]["properties"]["sha256"]["type"],
                    "string"
                );
                let prompt: Value =
                    serde_json::from_str(r["params"]["input"][0]["text"].as_str().unwrap())
                        .unwrap();
                assert_eq!(prompt["delivery"]["output_file"], path);
                if resume {
                    assert_eq!(prompt["feedback"], "Bigger headings");
                }
                std::fs::write(path, data).unwrap();
            }
            let turn = if resume { "second" } else { "first" };
            reply(ws, &r, json!({"turn":{"id":turn}}));
            if resume {
                let r = take(ws, "thread/read");
                ws.send(Message::text(
                    json!({"id":r["id"],"error":{"code":-32600,"message":"not ready"}}).to_string(),
                ))
                .unwrap();
                ws.send(Message::text(
                    json!({"method":"turn/completed","params":{}}).to_string(),
                ))
                .unwrap();
            }
            for _ in 0..2 {
                let r = take(ws, "thread/read");
                reply(
                    ws,
                    &r,
                    json!({"thread":{"id":"task","status":{"type":"idle"},
                    "turns":[{"id":turn,"status":"completed","items":[
                        {"type":"agentMessage","text":answer.to_string()}]}]}}),
                );
            }
        });
        (socket.unwrap(), server)
    }

    #[test]
    fn private_handshake_is_pinned_and_redacted() {
        let request = handshake(identity::ENDPOINT, || Ok("synthetic\n".into())).unwrap();
        let field = &request.headers()["Authorization"];
        assert!(field.is_sensitive());
        assert!(field == "Bearer synthetic");
        for bad in ["", " \n", "two words", "line\r\nheader"] {
            assert!(handshake(identity::ENDPOINT, || Ok(bad.into())).is_err());
        }
        assert!(handshake(identity::ENDPOINT, || Err(TRANSPORT)).is_err());
        let plain = handshake("ws://127.0.0.1:4500", || panic!()).unwrap();
        assert!(!plain.headers().contains_key("Authorization"));
        for endpoint in [identity::ENDPOINT, "ws://127.0.0.1:04572/"] {
            assert!(Socket::connect(endpoint).is_err());
        }
    }

    #[test]
    fn lease_cannot_reach_integrator_or_resumed_thread() {
        let (socket, server) = serve(|ws| {
            init(ws);
        });
        let mut s = socket.unwrap();
        for (profile, previous) in [
            (None, None),
            (Some("integration"), None),
            (Some("code"), None),
            (Some("read"), Some("old")),
            (Some("code"), Some("old")),
        ] {
            let err = s
                .launch(
                    profile,
                    Some("lab"),
                    None,
                    None,
                    "worker",
                    "medium",
                    "/worker",
                    "instructions",
                    "prompt",
                    json!({}),
                    previous,
                    |_| Ok("fixture".into()),
                )
                .unwrap_err();
            assert!(err.contains("fresh Code"));
        }
        server.join().unwrap();
    }

    #[test]
    fn live_requires_exact_workspace_profile() {
        for (name, network, extends, extra, ok) in [
            ("read", true, ":workspace", false, true),
            ("code", true, ":workspace", false, true),
            ("other", true, ":workspace", false, false),
            ("code", false, ":workspace", false, false),
            ("code", true, ":read-only", false, false),
            ("code", true, ":workspace", true, false),
        ] {
            let requested = if name == "read" { "read" } else { "code" };
            let (socket, server) = serve(move |ws| {
                init(ws);
                let r = take(ws, "thread/start");
                assert!(r["params"].get("sandbox").is_none());
                assert_eq!(
                    r["params"]["config"]["shell_environment_policy"]["set"]["BRAD_VM_LEASE"],
                    "lab"
                );
                let servers = &r["params"]["config"]["mcp_servers"];
                if requested == "code" {
                    assert_eq!(r["params"]["approvalPolicy"], "on-request");
                    assert_eq!(r["params"]["approvalsReviewer"], "user");
                    assert_eq!(servers.as_object().unwrap().len(), 1);
                    assert_eq!(servers["simulator"]["required"], true);
                    assert_eq!(
                        servers["simulator"]["args"],
                        json!(["--mcp-relay", "/test/sock"])
                    );
                    assert_eq!(servers["simulator"]["enabled_tools"], json!(SIMULATOR_TOOLS));
                    assert_eq!(servers["simulator"]["default_tools_approval_mode"], "prompt");
                    assert_eq!(
                        servers["simulator"]["tools"].as_object().unwrap().len(),
                        SIMULATOR_TOOLS.len()
                    );
                    for tool in SIMULATOR_TOOLS {
                        assert_eq!(
                            servers["simulator"]["tools"][tool],
                            json!({"approval_mode":"approve"})
                        );
                    }
                    assert!(!servers.to_string().contains("lab"));
                } else {
                    assert!(servers.is_null());
                }
                assert_eq!(r["params"]["config"]["default_permissions"], requested);
                assert_eq!(
                    r["params"]["config"]["shell_environment_policy"]["set"],
                    json!({"GH_CONFIG_DIR":format!("{}/{requested}",identity::ROOT),"BRAD_VM_LEASE":"lab"})
                );
                let mut t = settings();
                t["cwd"] = json!("/worker");
                t["sandbox"]["networkAccess"] = json!(network);
                t["sandbox"]["writableRoots"] = if extra { json!(["/tmp"]) } else { json!([]) };
                t["activePermissionProfile"] = json!({"id":name,"extends":extends});
                reply(ws, &r, t);
                if ok {
                    let r = take(ws, "turn/start");
                    reply(ws, &r, json!({"turn":{"id":"turn"}}));
                }
            });
            let result = socket.unwrap().launch(
                Some(requested),
                Some("lab"),
                (requested == "code").then_some(std::path::Path::new("/test/sock")),
                None,
                "worker",
                "medium",
                "/worker",
                "instructions",
                "prompt",
                json!({}),
                None,
                |_| Ok("fixture".into()),
            );
            assert_eq!(result.is_ok(), ok);
            server.join().unwrap();
        }
    }
    fn settings() -> Value {
        json!({"thread":{"id":"task","status":{"type":"idle"}},"modelProvider":"openai","model":"worker","reasoningEffort":"medium","cwd":"/worker",
        "approvalPolicy":"on-request","approvalsReviewer":"user","sandbox":{"type":"workspaceWrite","networkAccess":false}})
    }
    fn launch(socket: &mut Socket, resume: Option<&str>) -> Result<(String, String), String> {
        socket.launch(
            None,
            None,
            None,
            None,
            "worker",
            "medium",
            "/worker",
            "instructions",
            "prompt",
            json!({"type":"object"}),
            resume,
            |_| Ok("fixture".into()),
        )
    }

    #[test]
    fn starts_resumes_and_buffers_requests_without_sending_approval() {
        let (socket, server) = serve(|ws| {
            init(ws);
            for (method, turn) in [("thread/start", "one"), ("thread/resume", "two")] {
                let r = take(ws, method);
                assert_eq!(r["params"]["config"]["model_reasoning_effort"], "medium");
                if method == "thread/resume" {
                    assert_eq!(r["params"]["threadId"], "task");
                }
                reply(ws, &r, settings());
                let r = take(ws, "turn/start");
                assert_eq!(r["params"]["outputSchema"]["type"], "object");
                ws.send(Message::text(json!({"id":2,"method":"item/commandExecution/requestApproval","params":{"turnId":turn}}).to_string())).unwrap();
                reply(ws, &r, json!({"turn":{"id":turn}}));
                ws.send(Message::text(
                    json!({"method":"turn/completed","params":{}}).to_string(),
                ))
                .unwrap();
                let r = take(ws, "thread/read");
                assert_eq!(r["params"]["includeTurns"], true);
                reply(ws, &r, json!({"thread":{"id":"task"}}));
                let r = take(ws, "turn/interrupt");
                assert_eq!(r["params"]["turnId"], turn);
                reply(ws, &r, json!({}));
            }
        });
        let mut s = socket.unwrap();
        for (resume, turn) in [(None, "one"), (Some("task"), "two")] {
            assert_eq!(
                launch(&mut s, resume).unwrap(),
                ("task".into(), turn.into())
            );
            s.pump().unwrap();
            assert_eq!(s.read("task").unwrap()["id"], "task");
            let events = s.events();
            assert_eq!(events.len(), 2);
            assert_eq!(events[0]["id"], 2);
            assert_eq!(events[1]["method"], "turn/completed");
            assert!(s.events().is_empty());
            s.interrupt("task", turn).unwrap();
        }
        server.join().unwrap();
    }

    pub(in crate::factory) fn simulator_approval_peer(
        expect_response: bool,
    ) -> (Result<Socket, String>, std::thread::JoinHandle<()>) {
        serve(move |ws| {
            init(ws);
            ws.send(Message::text(json!({"method":"thread/status/changed","params":{}}).to_string()))
                .unwrap();
            let request = json!({
                "id":42,"method":"mcpServer/elicitation/request",
                "params":{"threadId":"thread","turnId":"turn","serverName":"simulator","mode":"form",
                    "_meta":{"codex_approval_kind":"mcp_tool_call","tool_name":"simulator_start",
                        "tool_params":{}}}
            });
            ws.send(Message::text(request.to_string())).unwrap();
            if expect_response {
                assert_eq!(
                    serde_json::from_str::<Value>(&ws.read().unwrap().into_text().unwrap()).unwrap(),
                    json!({"id":42,"error":{"code":-32000,"message":"simulator_start_unavailable"}})
                );
            }
        })
    }

    #[test]
    fn fails_only_the_bound_simulator_start_approval() {
        let (socket, server) = simulator_approval_peer(true);
        let mut socket = socket.unwrap();
        socket.pump().unwrap();
        let events = socket.events();
        let [_, request] = events.as_slice() else {
            panic!("expected a status change followed by one approval request");
        };
        let assignment = super::super::Binding::new(17, "thread".into(), "turn".into()).unwrap();
        for (path, value) in [
            ("/id", Value::Null),
            ("/method", json!("item/commandExecution/requestApproval")),
            ("/params/threadId", json!("other")),
            ("/params/turnId", json!("old")),
            ("/params/serverName", json!("other")),
            ("/params/mode", json!("url")),
            ("/params/_meta/codex_approval_kind", Value::Null),
            ("/params/_meta/tool_name", json!("simulator_stop")),
            ("/params/_meta/tool_params", json!({"lease":"unexpected"})),
        ] {
            let mut other = request.clone();
            *other.pointer_mut(path).unwrap() = value;
            assert!(!socket
                .fail_unavailable_simulator_start(&other, [assignment.clone()])
                .unwrap());
        }
        assert!(!socket
            .fail_unavailable_simulator_start(request, [])
            .unwrap());
        assert!(socket
            .fail_unavailable_simulator_start(request, [assignment])
            .unwrap());
        server.join().unwrap();
    }

    #[test]
    fn rejects_non_local_endpoints_and_wrong_version() {
        for url in [
            "wss://127.0.0.1:1",
            "ws://localhost:1",
            "ws://127.0.0.1:1@example.com",
            "ws://127.0.0.1:0",
            "ws://127.0.0.1:5555/path",
        ] {
            assert_eq!(
                Socket::connect(url).err().as_deref(),
                Some("expected ws://127.0.0.1:port")
            );
        }
        let (socket, server) = serve(|ws| {
            let r = take(ws, "initialize");
            reply(ws, &r, json!({"userAgent":"app/old"}));
        });
        assert!(socket.is_err());
        server.join().unwrap();
    }

    #[test]
    fn incompatible_execution_settings_cannot_start_turn() {
        let (socket, server) = serve(|ws| {
            init(ws);
            for key in [
                "modelProvider",
                "model",
                "reasoningEffort",
                "cwd",
                "approvalPolicy",
                "approvalsReviewer",
                "thread",
                "sandbox",
            ] {
                let r = take(ws, "thread/start");
                let mut result = settings();
                result[key] = Value::Null;
                reply(ws, &r, result);
            }
            let r = take(ws, "thread/resume");
            reply(ws, &r, settings());
            let r = take(ws, "thread/resume");
            let mut active = settings();
            active["thread"]["status"]["type"] = json!("active");
            reply(ws, &r, active);
            let r = take(ws, "thread/read");
            reply(ws, &r, json!({"thread":{"id":"different"}}));
            take(ws, "thread/read");
            ws.send(Message::text(r#"{"id":"other","result":{}}"#))
                .unwrap();
        });
        let mut s = socket.unwrap();
        for _ in 0..8 {
            assert!(launch(&mut s, None).is_err());
        }
        assert!(launch(&mut s, Some("wrong")).is_err());
        assert!(launch(&mut s, Some("task")).is_err());
        assert!(s.read("task").is_err());
        assert!(s.read("task").is_err());
        server.join().unwrap();
    }

    #[test]
    fn history_can_exceed_outbound_frame_budget() {
        let (socket, server) = serve(|ws| {
            init(ws);
            let request = take(ws, "thread/read");
            reply(
                ws,
                &request,
                json!({"thread":{"id":"large","output":"x".repeat(MAX_FRAME+1)}}),
            );
        });
        assert_eq!(
            socket.unwrap().read("large").unwrap()["output"]
                .as_str()
                .unwrap()
                .len(),
            MAX_FRAME + 1
        );
        server.join().unwrap();
    }

    #[test]
    fn malformed_or_oversized_messages_fail_closed() {
        let (socket, server) = serve(|ws| {
            init(ws);
            for reply in [
                r#"{"error":{"message":"private diagnostic"}}"#,
                r#"{"method":"event","result":{}}"#,
                r#"{"method":"notification"}"#,
                "invalid json",
            ] {
                take(ws, "thread/read");
                ws.send(Message::text(reply)).unwrap();
            }
        });
        let mut s = socket.unwrap();
        assert!(launch(&mut s, Some(" ")).is_err());
        assert!(s.send(json!("x".repeat(MAX_FRAME))).is_err());
        assert_eq!(s.read("task").unwrap_err(), INVALID);
        assert!(s.read("task").is_err());
        s.buffered = MAX_BUFFER;
        assert_eq!(s.read("task").unwrap_err(), EVENT_BYTES);
        assert!(s.read("task").is_err());
        assert!(s.events().is_empty());
        server.join().unwrap();
    }
}

#[test]
fn artifact_profiles_refuse_scope_drift() {
    let source = ArtifactAccess::Source;
    let mut params = json!({"config":{}});
    source.configure(&mut params, "/repo").unwrap();
    let mut reply = json!({"activePermissionProfile":{"id":"factory-artifact","extends":":read-only"},"sandbox":{"type":"readOnly","networkAccess":false}});
    assert!(source.matches(&reply));
    assert!(ArtifactAccess::Output("/tmp/bad".into())
        .configure(&mut params, "/repo")
        .is_err());
    let path = "/repo/.cache/factory-artifacts/run-1.html";
    let output = ArtifactAccess::Output(path.into());
    output.configure(&mut params, "/repo").unwrap();
    assert_eq!(
        params["config"]["permissions"]["factory-artifact"]["filesystem"][path],
        "write"
    );
    reply["sandbox"] = json!({"type":"workspaceWrite","networkAccess":false,"writableRoots":[path],"excludeSlashTmp":true,"excludeTmpdirEnvVar":true});
    assert!(output.matches(&reply));
    assert!(!source.matches(&reply));
    for (key, bad) in [
        ("networkAccess", json!(true)),
        ("writableRoots", json!(["/repo"])),
        ("excludeTmpdirEnvVar", json!(false)),
        ("excludeSlashTmp", json!(false)),
    ] {
        let mut wrong = reply.clone();
        wrong["sandbox"][key] = bad;
        assert!(!output.matches(&wrong));
    }
}
