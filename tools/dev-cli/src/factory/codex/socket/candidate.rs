//! Dedicated acceptance QA launch. The host supplies the registered simulator
//! endpoint and an isolated job. The candidate never supplies an executable,
//! credential, permission profile, or inherited MCP server.
use super::*;
use crate::factory::codex::{snapshot, Binding};
use std::{
    fs,
    os::unix::fs::{FileTypeExt, MetadataExt},
    path::Path,
};

const PROFILE: &str = "candidate-qa";
const BAD_PATH: &str = "invalid candidate QA paths";
const BAD_SETTINGS: &str = "unexpected candidate QA execution settings";
const BAD_MCP: &str = "unavailable or unexpected candidate QA MCP tools";
const TOOLS: [&str; 11] = [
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

pub(in crate::factory) struct CandidateLaunch<'a> {
    pub source: &'a Path,
    pub scratch: &'a Path,
    pub relay: &'a Path,
    pub model: &'a str,
    pub effort: &'a str,
    pub instructions: &'a str,
    pub prompt: &'a str,
    pub schema: Value,
}

pub(in crate::factory) struct CandidateContinuation<'a> {
    pub original: &'a Binding,
    pub source: &'a Path,
    pub model: &'a str,
    pub effort: &'a str,
    pub prompt: &'a str,
    pub schema: Value,
}

fn checked(path: &Path) -> Result<fs::Metadata, String> {
    let meta = path.symlink_metadata().map_err(|_| BAD_PATH)?;
    if path.canonicalize().ok().as_deref() != Some(path)
        || meta.uid() != rustix::process::geteuid().as_raw()
        || meta.mode() & 0o022 != 0
    {
        return Err(BAD_PATH.into());
    }
    Ok(meta)
}

impl CandidateLaunch<'_> {
    fn configure(&self, deployment: &Path, home: &Path) -> Result<Value, String> {
        let job = self.source.parent().ok_or(BAD_PATH)?;
        if !home.is_absolute()
            || self.source != job.join("worktree")
            || self.scratch != job.join("scratch")
            || job.starts_with(deployment)
            || job.starts_with(home)
            || self.relay.parent() != Some(deployment.join("private").as_path())
        {
            return Err(BAD_PATH.into());
        }
        let dir = checked(job)?;
        let socket = checked(self.relay)?;
        let bin = deployment.join("bin/factory-vm");
        if !dir.is_dir()
            || dir.mode() & 0o777 != 0o700
            || !checked(self.source)?.is_dir()
            || !checked(self.scratch)?.is_dir()
            || !socket.file_type().is_socket()
            || socket.mode() & 0o777 != 0o600
            || !checked(&bin)?.is_file()
        {
            return Err(BAD_PATH.into());
        }
        if [self.model, self.effort, self.instructions, self.prompt]
            .iter()
            .any(|s| s.trim().is_empty())
            || self.schema["type"] != "object"
        {
            return Err("invalid candidate QA assignment".into());
        }
        let scratch = self.scratch.to_str().ok_or(BAD_PATH)?;
        let source = self.source.to_str().ok_or(BAD_PATH)?;
        let job = job.to_str().ok_or(BAD_PATH)?;
        let home = home.to_str().ok_or(BAD_PATH)?;
        let operator = deployment.to_str().ok_or(BAD_PATH)?;
        let mut filesystem = json!({
            home:"deny", operator:"deny", "/tmp":"deny", "/private/tmp":"deny", job:"read",
            source:"read", scratch:"write"
        });
        // Candidate workers need a disposable job, not the jobs directory.
        // More specific job/worktree and scratch entries grant their own access.
        if let Some(parent) = Path::new(job).parent().filter(|p| *p != Path::new("/")) {
            filesystem[parent.to_str().ok_or(BAD_PATH)?] = json!("deny");
        }
        // The operator authorizes these tools on this assigned candidate
        // server only. All other MCP calls still require approval.
        let approvals = TOOLS
            .into_iter()
            .map(|tool| (tool.into(), json!({"approval_mode":"approve"})))
            .collect::<serde_json::Map<String, Value>>();
        Ok(json!({
            "model": self.model, "modelProvider": "openai", "cwd": source,
            "developerInstructions": self.instructions, "ephemeral": false,
            "approvalPolicy": "never", "approvalsReviewer": "user",
            "config": {
                "model_reasoning_effort": self.effort,
                "features":{"apps":false,"plugins":false,"multi_agent":false},
                "projects": {source:{"trust_level":"untrusted"}},
                "default_permissions": PROFILE,
                "permissions": {PROFILE:{
                    "extends":":read-only", "filesystem":filesystem, "network":{"enabled":false}
                }},
                "shell_environment_policy":{
                    "inherit":"none", "set":{"PATH":"/usr/bin:/bin:/usr/sbin:/sbin","GIT_OPTIONAL_LOCKS":"0"}
                },
                "mcp_servers":{"simulator":{
                    "command":bin,"args":["--mcp-relay",self.relay],
                    "cwd":deployment.join("bin"),"enabled":true,"required":true,
                    "tool_timeout_sec":240,"enabled_tools":TOOLS,"default_tools_approval_mode":"prompt","tools":approvals
                }}
            }
        }))
    }

    fn matches(&self, response: &Value) -> bool {
        let sandbox = &response["sandbox"];
        response["modelProvider"] == "openai"
            && response["model"] == self.model
            && response["reasoningEffort"] == self.effort
            && response["cwd"] == json!(self.source)
            && response["runtimeWorkspaceRoots"] == json!([self.source])
            && response["thread"]["status"]["type"] == "idle"
            && response["thread"]["ephemeral"] == false
            && response["thread"]["turns"] == json!([])
            && response["activePermissionProfile"]["id"] == PROFILE
            && response["activePermissionProfile"]["extends"] == ":read-only"
            && response["approvalPolicy"] == "never"
            && response["approvalsReviewer"] == "user"
            && sandbox["type"] == "workspaceWrite"
            && sandbox["networkAccess"] == false
            && sandbox["writableRoots"] == json!([self.scratch])
            && sandbox["excludeSlashTmp"] == true
            && sandbox["excludeTmpdirEnvVar"] == true
    }
}

fn configured_simulator(response: &Value) -> Option<&Value> {
    let [server] = response["data"].as_array()?.as_slice() else {
        return None;
    };
    (response["nextCursor"].is_null()
        && server["name"] == "simulator"
        && server["httpOrigin"].is_null()
        && server["pluginId"].is_null()
        && server["environmentId"].is_null())
    .then_some(server)
}

fn simulator_only(response: &Value) -> bool {
    let Some(server) = configured_simulator(response) else {
        return false;
    };
    server["runtimeStatus"] == "connected"
        && server["serverInfo"]["name"] == "factory-vm"
        && server["authStatus"] == "unsupported"
        && server["toolsError"].is_null()
        && server["resources"] == json!([])
        && server["resourceTemplates"] == json!([])
        && server["tools"].as_object().is_some_and(|tools| {
            tools.len() == TOOLS.len()
                && TOOLS
                    .iter()
                    .all(|name| tools.get(*name).is_some_and(|tool| tool["name"] == *name))
        })
}

impl Socket {
    /// Verify the dedicated profile and connected relay before the caller
    /// journals the thread ID. A turn error is ambiguous after that callback.
    pub(in crate::factory) fn launch_candidate(
        &mut self,
        assignment: CandidateLaunch<'_>,
        before_send: impl FnOnce(&str) -> Result<String, String>,
    ) -> Result<(String, String), String> {
        let home = std::env::var_os("HOME").ok_or(BAD_PATH)?;
        self.launch_candidate_at(
            assignment,
            Path::new(identity::ROOT),
            Path::new(&home),
            before_send,
        )
    }

    #[cfg(test)]
    pub(in crate::factory) fn launch_candidate_test(
        &mut self,
        assignment: CandidateLaunch<'_>,
        deployment: &Path,
        home: &Path,
        before_send: impl FnOnce(&str) -> Result<String, String>,
    ) -> Result<(String, String), String> {
        self.launch_candidate_at(assignment, deployment, home, before_send)
    }

    fn launch_candidate_at(
        &mut self,
        assignment: CandidateLaunch<'_>,
        deployment: &Path,
        home: &Path,
        before_send: impl FnOnce(&str) -> Result<String, String>,
    ) -> Result<(String, String), String> {
        let started = self.call("thread/start", assignment.configure(deployment, home)?)?;
        let thread = id(&started["thread"]["id"])?;
        if !assignment.matches(&started) {
            return Err(BAD_SETTINGS.into());
        }
        self.verify_candidate_simulator(thread)?;
        let tag = before_send(thread)?;
        let turn = self.call(
            "turn/start",
            json!({
                "threadId":thread,"clientUserMessageId":tag,
                "input":[{"type":"text","text":assignment.prompt}],"outputSchema":assignment.schema,
                "model":assignment.model,"effort":assignment.effort
            }),
        )?;
        Ok((thread.to_owned(), id(&turn["turn"]["id"])?.to_owned()))
    }

    /// Consume wake notifications on the dedicated candidate connection.
    /// Keep all requests except the exact unavailable bound simulator start.
    pub(in crate::factory) fn candidate_events(&mut self, binding: &Binding) -> Result<(), String> {
        self.pending.retain(|event| event.get("id").is_some());
        self.buffered = self
            .pending
            .iter()
            .map(|event| event.to_string().len())
            .sum();
        for index in 0..self.pending.len() {
            let event = &self.pending[index];
            if event["method"] != "mcpServer/elicitation/request"
                || event["params"]["threadId"] != binding.thread()
                || event["params"]["turnId"] != binding.turn()
            {
                continue;
            }
            let event = event.clone();
            if self.fail_unavailable_simulator_start(&event, [binding.clone()])? {
                self.pending.remove(index);
                self.buffered = self.buffered.saturating_sub(event.to_string().len());
                return Err("simulator_start_unavailable".into());
            }
        }
        Ok(())
    }

    /// Confirm the assigned exploratory simulator is idle before scheduling
    /// a scripted journey. The original enrollment remains the evidence owner.
    pub(in crate::factory) fn close_candidate_simulator(
        &mut self,
        original: &Binding,
    ) -> Result<(), String> {
        let thread = original.thread();
        let previous = self.read(thread)?;
        if snapshot::terminal(&previous, thread, original.turn()).is_err() {
            return Err("candidate QA simulator closure requires the pinned completed turn".into());
        }
        self.verify_candidate_simulator(thread)?;
        match self.simulator_state(thread, "simulator_status")?.as_str() {
            "idle" => Ok(()),
            "active" | "ended"
                if self.simulator_state(thread, "simulator_stop")? == "closed"
                    && self.simulator_state(thread, "simulator_status")? == "idle" =>
            {
                Ok(())
            }
            _ => Err("candidate QA simulator closure unconfirmed".into()),
        }
    }

    fn verify_candidate_simulator(&mut self, thread: &str) -> Result<(), String> {
        // Unfiltered inventory detects additional configured servers, but
        // probes a separate client which cannot reattach to the one-use relay.
        let configured = self.call("mcpServerStatus/list", json!({"threadId":thread,"limit":2}))?;
        if configured_simulator(&configured).is_none() {
            return Err(BAD_MCP.into());
        }
        // The named request reuses the assigned thread's connected client.
        let actual = self.call(
            "mcpServerStatus/list",
            json!({"threadId":thread,"serverName":"simulator","limit":2}),
        )?;
        if !simulator_only(&actual) {
            return Err(BAD_MCP.into());
        }
        Ok(())
    }

    fn simulator_state(&mut self, thread: &str, tool: &str) -> Result<String, String> {
        let response = self.call(
            "mcpServer/tool/call",
            json!({"threadId":thread,"server":"simulator","tool":tool,"arguments":{}}),
        )?;
        let completed = "candidate QA simulator closure unconfirmed";
        let Some([content]) = response["content"].as_array().map(Vec::as_slice) else {
            return Err(completed.into());
        };
        if response["isError"] != false
            || !response["structuredContent"].is_null()
            || content["type"] != "text"
        {
            return Err(completed.into());
        }
        content["text"]
            .as_str()
            .map(str::to_owned)
            .ok_or_else(|| completed.into())
    }

    /// The host must fence the exploratory session before submitting fresh,
    /// independently verified evidence to the same read-only thread. A new
    /// turn does not change the original VM ownership or permission settings.
    pub(in crate::factory) fn continue_candidate(
        &mut self,
        assignment: CandidateContinuation<'_>,
        arm: impl FnOnce(&str) -> Result<String, String>,
    ) -> Result<(String, String), String> {
        let CandidateContinuation {
            original,
            source,
            model,
            effort,
            prompt,
            schema,
        } = assignment;
        if !source.is_absolute()
            || [model, effort, prompt]
                .iter()
                .any(|field| field.trim().is_empty())
            || schema["type"] != "object"
        {
            return Err("invalid candidate QA continuation".into());
        }
        let thread = original.thread();
        let previous = self.read(thread)?;
        if previous["cwd"] != json!(source)
            || previous["modelProvider"] != "openai"
            || previous["model"] != model
            || previous["reasoningEffort"] != effort
            || previous["ephemeral"] != false
            || snapshot::terminal(&previous, thread, original.turn()).is_err()
        {
            return Err("candidate QA continuation requires the pinned completed turn".into());
        }
        let tag = arm(thread)?;
        let started = self.call(
            "turn/start",
            json!({
                "threadId":thread,"clientUserMessageId":tag,
                "input":[{"type":"text","text":prompt}],"outputSchema":schema
            }),
        )?;
        let turn = id(&started["turn"]["id"])?;
        if turn == original.turn() {
            return Err("unexpected repeated candidate QA turn".into());
        }
        Ok((thread.to_owned(), turn.to_owned()))
    }
}

#[cfg(test)]
pub(in crate::factory) mod tests;
