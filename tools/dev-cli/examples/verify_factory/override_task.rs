use dev_cli::factory::*;
use std::{
    collections::{BTreeMap, BTreeSet},
    error::Error,
    fs,
    path::Path,
    process::Command as Process,
};

#[allow(dead_code)]
#[path = "../../src/factory/fixtures.rs"]
mod fixtures;

type Projection = Vec<String>;

fn projections(path: &Path) -> Result<BTreeSet<Projection>, Box<dyn Error>> {
    let dump = fs::read_to_string(path)?;
    let mut states = BTreeSet::new();
    for block in dump.split("State ").skip(1) {
        let (_, tuple) = block
            .split_once("state = <<")
            .ok_or("missing override vector")?;
        let (tuple, _) = tuple.split_once(">>").ok_or("invalid override vector")?;
        let fields = tuple
            .split(',')
            .map(|field| {
                field
                    .trim()
                    .trim_matches('"')
                    .replace("TRUE", "true")
                    .replace("FALSE", "false")
            })
            .collect::<Vec<_>>();
        if fields.len() != 17 || !states.insert(fields) {
            return Err("duplicate or malformed override vector".into());
        }
    }
    Ok(states)
}

fn tlc_states(path: &Path) -> Result<BTreeSet<Projection>, Box<dyn Error>> {
    let states = projections(path)?;
    if states.len() != 42 {
        return Err(format!("incomplete override state space: {}", states.len()).into());
    }
    Ok(states)
}

fn apply(
    state: &Snapshot,
    policy: &Policy,
    id: &str,
    actor: Actor,
    command: Command,
) -> Result<Snapshot, Box<dyn Error>> {
    let input = Envelope {
        source: "override-refinement".into(),
        id: id.into(),
        actor,
        expected: (actor == Actor::Dot).then_some(state.version),
        at: state.now.saturating_add(1),
        schema: 1,
        command,
    };
    Ok(decide(state, &input, policy)?.state)
}

fn projection(
    state: &Snapshot,
    request_id: &str,
    old_run: u64,
    issue: u64,
    key: &str,
    unrelated_run: u64,
) -> Projection {
    let old = &state.runs[&old_run];
    let other = &state.runs[&unrelated_run];
    let request = state.overrides.get(request_id);
    let status = request.map_or("None", |request| match request.status {
        OverrideStatus::Queued => "Queued",
        OverrideStatus::CheckpointRequested => "CheckpointRequested",
        OverrideStatus::CheckpointSending => "CheckpointSending",
        OverrideStatus::CheckpointSent => "CheckpointSent",
        OverrideStatus::CheckpointVerified => "CheckpointVerified",
        OverrideStatus::SuccessorLaunching => "SuccessorLaunching",
        OverrideStatus::SuccessorRunning => "SuccessorRunning",
        OverrideStatus::Completed => "Completed",
        OverrideStatus::Blocked => "Blocked",
        OverrideStatus::Cancelled => "Cancelled",
        OverrideStatus::Superseded => "Superseded",
    });
    let successor_run = request.and_then(|request| request.successor_run);
    let owner = if old.stopped.is_none() {
        "Old"
    } else if successor_run.is_some_and(|run| state.runs[&run].stopped.is_none()) {
        "Successor"
    } else {
        "None"
    };
    let phase = match status {
        "None" => {
            if old.stopped.is_none() {
                "RunningOld"
            } else {
                "Stopped"
            }
        }
        "Queued" => "Ready",
        "CheckpointRequested" => "RunningOld",
        "CheckpointSending" => "CheckpointSending",
        "CheckpointSent" => "CheckpointSent",
        "CheckpointVerified" => "CheckpointVerified",
        "SuccessorLaunching" => "SuccessorLaunching",
        "SuccessorRunning" => "SuccessorRunning",
        _ => "Blocked",
    };
    let task = &state.issues[&issue].tasks[key];
    let actual = request.map_or("Unknown", |request| {
        match (request.actual_tier, request.actual_effort.as_deref()) {
            (Some(Model::Astra), Some("high")) => "AstraHigh",
            (None, None) => "Unknown",
            _ => "Mismatch",
        }
    });
    vec![
        "Active".into(),
        phase.into(),
        owner.into(),
        status.into(),
        task.settings_override.is_some().to_string(),
        old.stopped.is_some().to_string(),
        state
            .runs
            .values()
            .filter(|run| run.override_request.as_deref() == Some(request_id))
            .count()
            .to_string(),
        actual.into(),
        if request.is_some() { "1" } else { "0" }.into(),
        (other.phase == RunPhase::Running).to_string(),
        old.session.is_some().to_string(),
        request.is_some().to_string(),
        "false".into(),
        if request.is_some_and(|request| request.checkpoint_digest.is_some()) {
            "Verified"
        } else {
            "None"
        }
        .into(),
        if request.is_some() {
            "AstraHigh"
        } else {
            "None"
        }
        .into(),
        "true".into(),
        "true".into(),
    ]
}

pub(super) fn verify(path: &Path) -> Result<(), Box<dyn Error>> {
    let states = tlc_states(path)?;
    let mut policy = fixtures::policy();
    policy
        .runners
        .get_mut("local")
        .ok_or("missing local runner")?
        .efforts
        .insert("high".into());
    let mut state = decide(&Snapshot::default(), &fixtures::agree(1), &policy)?.state;
    state = apply(
        &state,
        &policy,
        "plan-1",
        Actor::Provider,
        Command::Observe {
            run: 1,
            report: Report::Plan(fixtures::plan()),
        },
    )?;
    state = decide(&state, &fixtures::agree(2), &policy)?.state;
    state = apply(
        &state,
        &policy,
        "plan-2",
        Actor::Provider,
        Command::Observe {
            run: 3,
            report: Report::Plan(fixtures::plan()),
        },
    )?;
    let old = codex::Binding::new(2, "old-thread".into(), "luna-turn".into())?;
    let other = codex::Binding::new(4, "unrelated-thread".into(), "other-turn".into())?;
    state = apply(
        &state,
        &policy,
        "start-old",
        Actor::Provider,
        Command::Observe {
            run: 2,
            report: old.started_settings(Model::Luna, "gpt-5.4-mini", "medium"),
        },
    )?;
    state = apply(
        &state,
        &policy,
        "start-other",
        Actor::Provider,
        Command::Observe {
            run: 4,
            report: other.started_settings(Model::Luna, "gpt-5.4-mini", "medium"),
        },
    )?;
    let checkpoint = serde_json::to_string(&old)?;
    let checkpoint_digest = "a".repeat(64);
    let initial = projection(&state, "override-refinement", 2, 1, "a", 4);
    if !states.contains(&initial) {
        return Err(format!("initial reducer state absent from TLC vectors: {initial:?}").into());
    }
    let steps = [
        (
            "override-refinement",
            Actor::Dot,
            Command::OverrideTask {
                issue: 1,
                task: "a".into(),
                target: OverrideTarget::Running { run: 2 },
                model: Model::Astra,
                effort: "high".into(),
                provider_model: "gpt-5.4".into(),
                reason: "TLC refinement fixture".into(),
            },
        ),
        (
            "checkpoint-attempt",
            Actor::Provider,
            Command::CheckpointAttempt {
                run: 2,
                request_id: "override-refinement".into(),
            },
        ),
        (
            "checkpoint-sent",
            Actor::Provider,
            Command::CheckpointAck {
                run: 2,
                request_id: "override-refinement".into(),
            },
        ),
    ];
    for (id, actor, command) in steps {
        state = apply(&state, &policy, id, actor, command)?;
        let projected = projection(&state, "override-refinement", 2, 1, "a", 4);
        if !states.contains(&projected) {
            return Err(format!("reducer state absent from TLC vectors: {projected:?}").into());
        }
    }
    state = apply(
        &state,
        &policy,
        "checkpoint-verified",
        Actor::Provider,
        Command::Observe {
            run: 2,
            report: Report::Checkpointed {
                session: checkpoint,
                digest: checkpoint_digest,
            },
        },
    )?;
    let projected = projection(&state, "override-refinement", 2, 1, "a", 4);
    if !states.contains(&projected) {
        return Err(format!(
            "reducer successor reservation absent from TLC vectors: {projected:?}"
        )
        .into());
    }
    let successor = state.overrides["override-refinement"]
        .successor_run
        .ok_or("missing successor")?;
    let next = codex::Binding::new(successor, "old-thread".into(), "astra-turn".into())?;
    state = apply(
        &state,
        &policy,
        "successor-settings",
        Actor::Provider,
        Command::Observe {
            run: successor,
            report: next.started_settings(Model::Astra, "gpt-5.4", "high"),
        },
    )?;
    let projected = projection(&state, "override-refinement", 2, 1, "a", 4);
    if !states.contains(&projected) {
        return Err(
            format!("reducer effective settings absent from TLC vectors: {projected:?}").into(),
        );
    }
    if state.runs[&4].session != Some(serde_json::to_string(&other)?)
        || state.claims().len() != 2
        || state.runs[&successor].parent != Some(2)
    {
        return Err("unrelated claim or successor ancestry differs from the model".into());
    }
    println!("All 42 TaskOverride states checked; active handoff matches reducer reservations, checkpoint evidence and effective settings");
    Ok(())
}

pub(super) fn verify_missing_checkpoint_evidence(path: &Path) -> Result<(), Box<dyn Error>> {
    let states = projections(path)?;
    if !states.iter().any(|state| {
        state[0] == "Active"
            && state[1] == "Blocked"
            && state[2] == "None"
            && state[3] == "Blocked"
            && state[5] == "true"
            && state[6] == "0"
            && state[13] == "None"
            && state[15] == "false"
            && state[16] == "true"
    }) {
        return Err("missing checkpoint evidence did not block handoff without a successor".into());
    }
    println!("Missing checkpoint transcript blocks admission after stop proof");
    Ok(())
}

pub(super) fn verify_unsupported_resume(path: &Path) -> Result<(), Box<dyn Error>> {
    let states = projections(path)?;
    if !states.iter().any(|state| {
        state[0] == "Active"
            && state[1] == "Blocked"
            && state[2] == "None"
            && state[3] == "Blocked"
            && state[5] == "true"
            && state[6] == "0"
            && state[13] == "Verified"
            && state[15] == "true"
            && state[16] == "false"
    }) {
        return Err("unsupported resume did not block the verified checkpoint handoff".into());
    }
    println!("Verified checkpoint remains unlaunched when the runner cannot resume it");
    Ok(())
}

pub(super) fn verify_missing_resume_evidence(path: &Path) -> Result<(), Box<dyn Error>> {
    let states = projections(path)?;
    if !states.iter().any(|state| {
        state[0] == "Active"
            && state[1] == "Blocked"
            && state[2] == "None"
            && state[3] == "Blocked"
            && state[5] == "true"
            && state[6] == "0"
            && state[13] == "Verified"
            && state[15] == "true"
            && state[16] == "true"
    }) {
        return Err("resumed thread without the verified transcript was not blocked".into());
    }
    println!("Resumed thread without the exact verified transcript blocks before successor launch");
    Ok(())
}

pub(super) fn verify_route_drop(path: &Path) -> Result<(), Box<dyn Error>> {
    let states = projections(path)?;
    if !states.iter().any(|state| {
        state[0] == "Active"
            && state[1] == "Blocked"
            && state[2] == "None"
            && state[3] == "Blocked"
            && state[5] == "true"
            && state[6] == "0"
            && state[13] == "Verified"
            && state[15] == "true"
            && state[16] == "true"
    }) {
        return Err("route that drops the verified resume binding was not blocked".into());
    }
    println!("VM or refresh route that drops the verified resume binding blocks admission");
    Ok(())
}

pub(super) fn verify_unsafe(root: &Path, jar: &Path, temp: &Path) -> Result<(), Box<dyn Error>> {
    let dir = temp.join("UnsafeTaskOverride");
    fs::create_dir(&dir)?;
    for name in ["TaskOverride.tla", "UnsafeTaskOverride.cfg", "Contract.tla"] {
        fs::copy(root.join(name), dir.join(name))?;
    }
    let output = Process::new("java")
        .current_dir(&dir)
        .args(["-XX:+UseParallelGC", "-Xmx1g", "-cp"])
        .arg(jar)
        .args([
            "tlc2.TLC",
            "-workers",
            "1",
            "-fp",
            "0",
            "-seed",
            "42",
            "-dump",
            "vectors",
            "-config",
            "UnsafeTaskOverride.cfg",
            "TaskOverride.tla",
        ])
        .output()?;
    let log = String::from_utf8(output.stdout)?;
    println!("--- UnsafeTaskOverride ---\n{log}");
    if output.status.code() != Some(12)
        || !log.contains("Invariant Safety is violated.")
        || !log.contains("UnsafePrematureLaunch")
        || !log.contains("State 3:")
    {
        return Err(
            "premature successor negative control did not fail at the expected state".into(),
        );
    }
    Ok(())
}
