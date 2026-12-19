//! Exact-task model changes are only exposed by the trusted Dot launcher.
use super::*;
use dev_cli::factory::{agents::Agents, Model, OverrideTarget, Policy};
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Args {
    request_id: String,
    expected_version: u64,
    issue: u64,
    task: String,
    target: OverrideTarget,
    model: Model,
    effort: String,
    reason: String,
}

pub fn override_task(
    db: &mut Store,
    policy: &Policy,
    agents: &Agents,
    mut args: Value,
) -> Result<Value, String> {
    let parsed: Args = serde_json::from_value(args.take()).map_err(|_| INVALID)?;
    if !id(&parsed.request_id)
        || !id(&parsed.task)
        || parsed.issue == 0
        || parsed.reason.trim().is_empty()
        || parsed.reason.len() > 4096
        || parsed.reason.chars().any(char::is_control)
    {
        return Err(INVALID.into());
    }
    let command = |provider_model: String| Command::OverrideTask {
        issue: parsed.issue,
        task: parsed.task.clone(),
        target: parsed.target.clone(),
        model: parsed.model,
        effort: parsed.effort.clone(),
        provider_model,
        reason: parsed.reason.clone(),
    };

    // Resolve the exact operation before consulting a potentially stale task
    // snapshot. An identical retry remains readable after reconciliation.
    if let Some((saved, status)) = db.mailbox_status(SOURCE, &parsed.request_id)? {
        let provider_model = saved
            .command
            .clone()
            .into_override_provider_model()
            .ok_or_else(|| CONFLICT.to_owned())?;
        if saved.actor == Actor::Dot
            && saved.expected == Some(parsed.expected_version)
            && saved.command == command(provider_model)
        {
            return Ok(receipt(&parsed.request_id, &status));
        }
        return Err(CONFLICT.into());
    }

    if db.incident().map_err(|_| UNAVAILABLE)?.is_some() {
        return Err("project quarantined".into());
    }
    let snapshot = db.snapshot().map_err(|_| UNAVAILABLE)?;
    if snapshot.version != parsed.expected_version {
        return Err("stale version, refresh and reconcile".into());
    }
    let task = snapshot
        .issues
        .get(&parsed.issue)
        .and_then(|issue| issue.tasks.get(&parsed.task))
        .ok_or("unknown task")?;
    let provider_model = agents
        .provider_model(task.spec.kind, parsed.model, &parsed.effort)
        .ok_or("unsupported provider model and effort for task role")?
        .to_owned();
    snapshot.validate_override(
        policy,
        parsed.issue,
        &parsed.task,
        &parsed.target,
        parsed.model,
        &parsed.effort,
        &provider_model,
        &parsed.reason,
    )?;
    enqueue(
        db,
        parsed.request_id,
        parsed.expected_version,
        command(provider_model),
    )
}

trait OverrideProviderModel {
    fn into_override_provider_model(self) -> Option<String>;
}

impl OverrideProviderModel for Command {
    fn into_override_provider_model(self) -> Option<String> {
        match self {
            Command::OverrideTask { provider_model, .. } => Some(provider_model),
            _ => None,
        }
    }
}
