//! Local Codex App Server protocol for a single non-planning assignment.
//! The trusted host owns an isolated worker and fences it before releasing a slot.
//! Never let agent-controlled output supply the run, session, or stop evidence.
use super::{store::Store, Actor, Command, Envelope, Kind, Report, Transition};
use serde_json::{json, Value};

pub const BLOCKER_BYTES: usize = 128 * 1024;
mod client;
pub(super) mod snapshot;
pub mod socket;
pub use client::Client;

#[doc(hidden)]
pub mod stdio_test_support {
    pub use tungstenite::{accept, Error as WsError, Message, WebSocket};
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Signal {
    Running,
    Attention(&'static str),
    Uncertain(&'static str),
    Submitted,
    Blocked(String),
}

/// Supply as turn/start.outputSchema. Validate the response independently.
pub fn output_schema() -> Value {
    json!({
        "type":"object",
        "additionalProperties":false,
        "required":["outcome","reason"],
        "properties":{
            "outcome":{"type":"string","enum":["submitted","blocked"],
                "description":"Submit work for independent checking, or report that progress requires intervention."},
            "reason":{"type":"string","description":"Empty for submitted. For blocked, give a concise reason (1-131072 UTF-8 bytes, excluding an optional DOT: prefix) without secrets or personal data."}
        }
    })
}

/// Use result.thread from a fresh thread/read with includeTurns. Notifications
/// only wake the reader. Bind both IDs from trusted start responses.
pub fn classify(thread: &Value, thread_id: &str, turn_id: &str) -> Signal {
    snapshot::classify(thread, thread_id, turn_id)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ownership {
    Unresolved,
    /// Supervisor has independently established that the assigned worker and
    /// any descendants can no longer modify the checkout.
    Stopped,
}

impl Signal {
    pub fn report(&self, ownership: Ownership) -> Report {
        match (ownership, self) {
            (Ownership::Stopped, Self::Submitted) => Report::Submitted,
            // Don't persist arbitrary model prose in the scheduler's SQLite log.
            (Ownership::Stopped, Self::Blocked(_)) => {
                Report::Blocked("Codex reported a blocker".into())
            }
            _ => Report::Unknown,
        }
    }
}

/// Trusted response identities, persisted together in the existing session
/// column. A resumed thread gets a new turn and a fresh session binding.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Binding {
    run: u64,
    thread: String,
    turn: String,
}

/// The exact stopped transcript a resumed worker must still be able to read
/// before the executor sends its successor turn.
#[derive(Clone, Copy)]
pub(crate) struct ResumeCheckpoint<'a> {
    pub issue: u64,
    pub task: &'a str,
    pub revision: u64,
    pub digest: &'a str,
}

impl Binding {
    pub fn new(run: u64, thread: String, turn: String) -> Result<Self, String> {
        if run == 0 || thread.trim().is_empty() || turn.trim().is_empty() {
            return Err("missing Codex assignment identity".into());
        }
        Ok(Self { run, thread, turn })
    }

    /// Use only after verifying the actual model, effort and isolated checkout.
    pub fn started(&self, model: super::Model) -> Report {
        Report::Started {
            session: json!(self).to_string(),
            model,
        }
    }

    pub fn started_settings(
        &self,
        model: super::Model,
        provider_model: &str,
        effort: &str,
    ) -> Report {
        Report::StartedSettings {
            session: json!(self).to_string(),
            model,
            provider_model: provider_model.into(),
            effort: effort.into(),
        }
    }

    pub fn restore(session: &str) -> Result<Self, String> {
        let b: Self = serde_json::from_str(session).map_err(|_| "invalid Codex binding")?;
        Self::new(b.run, b.thread, b.turn)
    }

    pub fn turn(&self) -> &str {
        &self.turn
    }

    pub fn run(&self) -> u64 {
        self.run
    }

    pub fn thread(&self) -> &str {
        &self.thread
    }

    /// Read *after* the supervisor's ownership check. No database transaction
    /// spans the read. Never promote a cached pre-stop signal on a later poll.
    pub fn reconcile<R: std::io::BufRead, W: std::io::Write>(
        &self,
        store: &mut Store,
        client: &mut Client<R, W>,
        ownership: Ownership,
        at: u64,
    ) -> Result<(Signal, Option<Transition>), String> {
        self.observe(store, ownership, at, || client.read(&self.thread))
    }

    fn observe(
        &self,
        store: &mut Store,
        ownership: Ownership,
        at: u64,
        read: impl FnOnce() -> Result<Value, String>,
    ) -> Result<(Signal, Option<Transition>), String> {
        let state = store.snapshot()?;
        let run = state.runs.get(&self.run).ok_or("unknown Codex run")?;
        if run.stopped.is_some() {
            return Ok((Signal::Uncertain("retired run"), None));
        }
        if run
            .session
            .as_deref()
            .map(Self::restore)
            .transpose()?
            .as_ref()
            != Some(self)
            || state.issues[&run.issue]
                .tasks
                .get(&run.key)
                .is_none_or(|t| t.spec.kind == Kind::Planning)
        {
            return Err("unbound or incompatible Codex assignment".into());
        }
        let signal = match read() {
            Ok(thread) => classify(&thread, &self.thread, &self.turn),
            Err(_) => Signal::Uncertain("Codex snapshot unavailable"),
        };
        let report = signal.report(ownership);
        if run.phase == super::RunPhase::Running
            && !state.recovering.contains(&self.run)
            && matches!(signal, Signal::Running | Signal::Attention(_))
            && ownership == Ownership::Unresolved
        {
            return Ok((signal, None));
        }
        let change = store.apply(&Envelope {
            source: "codex".into(),
            actor: Actor::Provider,
            schema: 1,
            id: format!("{}/{}/{}", self.run, state.version, at),
            expected: Some(state.version),
            at,
            command: Command::Observe {
                run: self.run,
                report,
            },
        })?;
        Ok((signal, Some(change)))
    }
}

#[cfg(test)]
mod tests;
