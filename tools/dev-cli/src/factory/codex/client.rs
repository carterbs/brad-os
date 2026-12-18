//! One initialized App Server process per assignment. The supervisor owns
//! deadlines, isolation, process lifetime and recovery. Treat any transport
//! error as ambiguous. Never repeat turn/start after a lost reply.
use super::{json, output_schema, Value};
use std::collections::BTreeSet;
use std::io::{BufRead, Read, Write};

const MAX_FRAME: u64 = 8 * 1024 * 1024;
const MAX_PROMPT: usize = 1024 * 1024;
const INVALID: &str = "invalid App Server frame";

/// A synchronous client for one dedicated worker. Only trusted responses
/// establish identity. Notifications and server requests are wakeups only.
pub struct Client<R, W> {
    reader: R,
    writer: W,
    attempted: bool,
    binding: Option<(String, String)>,
    wakes: BTreeSet<String>,
    reads: u64,
    remaining: u64,
}

fn identifier(v: &Value) -> Result<&str, String> {
    v.as_str()
        .filter(|s| valid_id(s))
        .ok_or_else(|| INVALID.into())
}

fn valid_id(s: &str) -> bool {
    s.len() <= 512 && !s.trim().is_empty() && !s.chars().any(char::is_control)
}

impl<R: BufRead, W: Write> Client<R, W> {
    /// Bind the transport to the userAgent from this connection's initialize response.
    pub fn new(reader: R, writer: W, initialized: &Value) -> Result<Self, String> {
        let version = initialized["userAgent"]
            .as_str()
            .and_then(|s| s.split_ascii_whitespace().next())
            .and_then(|s| s.rsplit_once('/'))
            .map(|(_, v)| v);
        if version != Some(include_str!("CODEX_VERSION").trim()) {
            return Err("unsupported Codex App Server version".into());
        }
        Ok(Self::connected(reader, writer))
    }

    fn connected(reader: R, writer: W) -> Self {
        Self {
            reader,
            writer,
            attempted: false,
            binding: None,
            wakes: BTreeSet::new(),
            reads: 0,
            remaining: 64 * 1024 * 1024,
        }
    }

    fn send(&mut self, request: Value) -> Result<(), String> {
        serde_json::to_writer(&mut self.writer, &request)
            .map_err(|_| "App Server request write failed")?;
        self.writer
            .write_all(b"\n")
            .and_then(|_| self.writer.flush())
            .map_err(|_| "App Server request flush failed".into())
    }

    // NDJSON over stdio. Bound the read before allocation, including for
    // malformed frames without a delimiter. Never log provider payloads.
    fn frame(&mut self) -> Result<Value, String> {
        let mut buf = Vec::new();
        let len = (&mut self.reader)
            .take(MAX_FRAME.min(self.remaining))
            .read_until(b'\n', &mut buf)
            .map_err(|_| "App Server read failed")?;
        self.remaining -= len as u64;
        if buf.last() != Some(&b'\n') {
            return Err("incomplete or oversized App Server stream".into());
        }
        let frame: Value = serde_json::from_slice(&buf).map_err(|_| INVALID)?;
        if !frame.is_object() || frame.get("error").is_some() {
            return Err("invalid or failed App Server message".into());
        }
        Ok(frame)
    }

    fn receive(&mut self, thread: &str, expected: Option<&str>) -> Result<Option<Value>, String> {
        let mut frame = self.frame()?;
        let Some(method) = frame.get("method") else {
            if expected != Some(identifier(&frame["id"])?) || !frame["result"].is_object() {
                return Err("unexpected App Server response".into());
            }
            return Ok(Some(frame["result"].take()));
        };
        if frame.get("result").is_some() {
            return Err(INVALID.into());
        }
        let method = identifier(method)?;
        let params = &frame["params"];
        let turn = match (frame.get("id"), method) {
            (None, "turn/completed") => identifier(&params["turn"]["id"])?,
            (None, _) => return Ok(None),
            (
                Some(id),
                "item/commandExecution/requestApproval"
                | "item/fileChange/requestApproval"
                | "item/permissions/requestApproval"
                | "item/tool/requestUserInput"
                | "mcpServer/elicitation/request",
            ) if id.is_i64() || id.as_str().is_some_and(valid_id) => identifier(&params["turnId"])?,
            (Some(_), _) => return Err("unsupported App Server request".into()),
        };
        if identifier(&params["threadId"])? == thread {
            // A fast turn can finish before the start response arrives.
            self.wakes.insert(turn.to_owned());
            if self.wakes.len() > 64 {
                return Err("excess unmatched App Server events".into());
            }
        }
        Ok(None)
    }

    fn response(&mut self, thread: &str, id: &str) -> Result<Value, String> {
        loop {
            if let Some(result) = self.receive(thread, Some(id))? {
                return Ok(result);
            }
        }
    }

    /// Return the server-issued turn ID so the supervisor can persist it
    /// before waiting. Even a failed send consumes the one launch attempt.
    pub fn start(&mut self, thread_id: &str, prompt: &str) -> Result<String, String> {
        if self.attempted
            || !valid_id(thread_id)
            || prompt.len() > MAX_PROMPT
            || prompt.trim().is_empty()
        {
            return Err("invalid or repeated App Server launch".into());
        }
        self.attempted = true;
        self.wakes.clear();
        self.send(json!({"id":"factory-start","method":"turn/start","params":{
            "threadId":thread_id,"input":[{"type":"text","text":prompt}],
            "outputSchema":output_schema()
        }}))?;
        let reply = self.response(thread_id, "factory-start")?;
        let turn = identifier(&reply["turn"]["id"])?;
        self.binding = Some((thread_id.into(), turn.into()));
        Ok(turn.into())
    }

    /// A fresh thread/read is also available to a reattached supervisor.
    pub fn read(&mut self, thread_id: &str) -> Result<Value, String> {
        if !valid_id(thread_id)
            || self
                .binding
                .as_ref()
                .is_some_and(|(thread, _)| thread != thread_id)
        {
            return Err("unexpected App Server thread".into());
        }
        self.reads = self
            .reads
            .checked_add(1)
            .ok_or("App Server read sequence overflow")?;
        let id = format!("factory-read-{}", self.reads);
        self.send(json!({"id":id,"method":"thread/read","params":{"threadId":thread_id,"includeTurns":true}}))?;
        let mut result = self.response(thread_id, &id)?;
        let thread = result["thread"].take();
        if identifier(&thread["id"])? != thread_id || !thread["turns"].is_array() {
            return Err("mismatched App Server thread snapshot".into());
        }
        Ok(thread)
    }

    /// A live approval or user input request triggers a read. Never answer it.
    /// The caller classifies this snapshot separately from ownership evidence.
    pub fn wait(&mut self, thread_id: &str, turn_id: &str) -> Result<Value, String> {
        if !self
            .binding
            .as_ref()
            .is_some_and(|(thread, turn)| thread == thread_id && turn == turn_id)
        {
            return Err("unbound App Server turn".into());
        }
        while !self.wakes.remove(turn_id) {
            self.receive(thread_id, None)?;
        }
        let thread = self.read(thread_id)?;
        let turns = thread["turns"].as_array().ok_or(INVALID)?;
        if turns.last().is_none_or(|v| v["id"] != turn_id)
            || turns.iter().filter(|v| v["id"] == turn_id).count() != 1
        {
            return Err("mismatched App Server turn snapshot".into());
        }
        Ok(thread)
    }

    pub fn run(&mut self, thread_id: &str, prompt: &str) -> Result<(String, Value), String> {
        let turn = self.start(thread_id, prompt)?;
        let snapshot = self.wait(thread_id, &turn)?;
        Ok((turn, snapshot))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn reject_unqualified_versions_before_sending() {
        for init in [json!({}), json!({"userAgent":"factory/unknown (test)"})] {
            assert!(Client::new(&[][..], Vec::new(), &init).is_err());
        }
    }

    fn start() -> Value {
        json!({"id":"factory-start","result":{"turn":{"id":"T"}}})
    }
    fn done() -> Value {
        json!({"method":"turn/completed","params":{"threadId":"A","turn":{"id":"T"}}})
    }
    fn read(n: u32) -> Value {
        json!({"id":format!("factory-read-{n}"),"result":{"thread":{"id":"A","turns":[{"id":"T"}]}}})
    }
    fn client(messages: impl IntoIterator<Item = Value>) -> Client<Cursor<Vec<u8>>, Vec<u8>> {
        let mut input = vec![];
        for msg in messages {
            writeln!(input, "{msg}").unwrap();
        }
        Client::connected(Cursor::new(input), vec![])
    }
    fn sent(bytes: &[u8]) -> Vec<Value> {
        bytes
            .lines()
            .map(|s| serde_json::from_str(&s.unwrap()).unwrap())
            .collect()
    }

    #[test]
    fn early_interleaved_and_duplicate_events_only_prompt_one_read() {
        let mut other = done();
        other["params"]["threadId"] = json!("B");
        let mut old = done();
        old["params"]["turn"]["id"] = json!("older");
        let delta = json!({"method":"item/agentMessage/delta","params":{"delta":"submitted"}});
        let mut c = client([
            other,
            old,
            delta,
            done(),
            done(),
            start(),
            done(),
            read(1),
            read(2),
        ]);
        let (turn, snapshot) = c.run("A", "task").unwrap();
        assert_eq!(turn, "T");
        assert_eq!(snapshot, read(1)["result"]["thread"]);
        assert!(c.start("A", "again").is_err());
        assert!(c.read("B").is_err());
        assert_eq!(c.read("A").unwrap(), snapshot);
        let requests = sent(&c.writer);
        assert_eq!(requests.len(), 3);
        assert_eq!(requests[0]["method"], "turn/start");
        assert_eq!(requests[0]["params"]["outputSchema"], output_schema());
        assert_eq!(
            requests[0]["params"]["input"],
            json!([{"type":"text","text":"task"}])
        );
        assert_eq!(requests[1]["method"], "thread/read");
        assert_eq!(
            requests[1]["params"],
            json!({"threadId":"A","includeTurns":true})
        );
        assert_ne!(requests[1]["id"], requests[2]["id"]);
    }

    #[test]
    fn live_request_does_not_trigger_an_approval_response() {
        for method in [
            "item/tool/requestUserInput",
            "item/commandExecution/requestApproval",
            "item/fileChange/requestApproval",
            "item/permissions/requestApproval",
            "mcpServer/elicitation/request",
        ] {
            let request = json!({"id":7,"method":method,"params":{"threadId":"A","turnId":"T"}});
            let mut c = client([start(), request, read(1)]);
            assert_eq!(c.start("A", "work").unwrap(), "T");
            assert!(c.wait("A", "wrong").is_err());
            assert!(c.wait("A", "T").is_ok());
            let requests = sent(&c.writer);
            assert_eq!(requests.len(), 2);
            assert_eq!(requests[1]["method"], "thread/read");
        }
    }

    #[test]
    fn missing_or_mismatched_evidence_never_succeeds() {
        let mut other = done();
        other["params"]["turn"]["id"] = json!("unrelated");
        let mut wrong_thread = read(1);
        wrong_thread["result"]["thread"]["id"] = json!("B");
        let mut duplicate = read(1);
        duplicate["result"]["thread"]["turns"] = json!([{"id":"T"},{"id":"T"}]);
        for stream in [
            vec![],
            vec![start(), other],
            vec![start(), start(), done(), read(1)],
            vec![start(), json!({"id":7,"method":"item/tool/call"})],
            vec![start(), json!({"method":"turn/completed","params":{}})],
            vec![start(), done(), wrong_thread],
            vec![start(), done(), duplicate],
            vec![start(), done(), read(2)],
            vec![json!({"id":"factory-start","result":{"turn":{"id":""}}})],
            vec![json!({"id":"factory-start","error":{"message":"secret"}})],
            vec![json!({"method":"bad","result":{}})],
        ] {
            let mut c = client(stream);
            let error = c.run("A", "secret").unwrap_err();
            assert!(!error.contains("secret"));
            assert!(c.start("A", "again").is_err());
        }
    }

    #[test]
    fn malformed_or_excessive_input_is_bounded() {
        for bad in ["not json\n", "{}", "null\n"] {
            assert!(Client::connected(bad.as_bytes(), vec![])
                .start("A", "task")
                .is_err());
        }
        let mut c = client([start()]);
        assert!(c.start("", "task").is_err());
        assert!(c.start("A", &"x".repeat(MAX_PROMPT + 1)).is_err());
        assert!(c.writer.is_empty());
        c.remaining = 10;
        assert!(c.start("A", "task").is_err());
        assert_eq!(c.reader.position(), 10);
        let events = (0..65).map(|id| {
            let mut msg = done();
            msg["params"]["turn"]["id"] = json!(id.to_string());
            msg
        });
        let mut c = client(events);
        assert!(c.start("A", "task").unwrap_err().contains("excess"));
    }
}
