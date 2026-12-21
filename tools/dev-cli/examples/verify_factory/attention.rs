//! Replay every bounded attention observation against a real planning claim.
use dev_cli::factory::*;
use std::{
    collections::{BTreeMap, BTreeSet},
    error::Error,
    fs,
    path::Path,
};

#[allow(dead_code)]
#[path = "../../src/factory/fixtures.rs"]
mod fixtures;

fn send(state: &Snapshot, actor: Actor, command: Command) -> Result<Transition, String> {
    let input = Envelope {
        source: "observer".into(),
        id: state.version.to_string(),
        actor,
        command,
        at: state.now,
        expected: Some(state.version),
        schema: 1,
    };
    decide(state, &input, &fixtures::policy())
}

fn running(run: u64, waiting: bool) -> Result<Snapshot, String> {
    let mut state = decide(
        &Snapshot::default(),
        &fixtures::agree(1),
        &fixtures::policy(),
    )?
    .state;
    if run == 2 {
        state = send(
            &state,
            Actor::Provider,
            Command::Observe {
                run: 1,
                report: Report::Transient,
            },
        )?
        .state;
        let tick = Envelope {
            actor: Actor::Provider,
            at: 30,
            command: Command::Tick,
            ..fixtures::agree(2)
        };
        state = decide(&state, &tick, &fixtures::policy())?.state;
    }
    state = send(&state, Actor::Provider, start(run))?.state;
    if waiting {
        state = send(&state, Actor::Provider, Command::Attention { run, waiting })?.state;
    }
    if state.attention.contains(&run) != waiting || state.claims().len() != 1 {
        return Err("invalid starting claim or wait".into());
    }
    Ok(state)
}

fn start(run: u64) -> Command {
    Command::Observe {
        run,
        report: Report::Started {
            session: format!("thread-{run}"),
            model: Model::Sol,
        },
    }
}

pub fn verify(path: &Path) -> Result<(), Box<dyn Error>> {
    let mut seen = BTreeSet::new();
    for line in fs::read_to_string(path)?.lines() {
        let Some(fields) = line.strip_prefix("decision = <<") else {
            continue;
        };
        let tuple = fields
            .strip_suffix(">>")
            .ok_or("invalid decision")?
            .replace("TRUE", "true")
            .replace("FALSE", "false");
        let (run, before, action, reject, after, change, phase, claims): (
            u64,
            u8,
            String,
            bool,
            u8,
            String,
            String,
            usize,
        ) = serde_json::from_str(&format!("[{tuple}]"))?;
        if !(1..=2).contains(&run)
            || before > 1
            || after > 1
            || !seen.insert((run, before, action.clone()))
        {
            return Err(format!("bad or repeated input {line}").into());
        }
        let state = running(run, before == 1)?;
        let mut actor = Actor::Provider;
        let command = match action.as_str() {
            "Wait" | "Clear" => Command::Attention {
                run,
                waiting: action == "Wait",
            },
            "StaleWait" | "StaleClear" => Command::Attention {
                run: run - 1,
                waiting: action == "StaleWait",
            },
            "WorkerWait" => {
                actor = Actor::Worker;
                Command::Attention { run, waiting: true }
            }
            "DuplicateStart" => start(run),
            "Stop" => Command::Observe {
                run,
                report: Report::Cancelled,
            },
            "Unknown" => Command::Observe {
                run,
                report: Report::Unknown,
            },
            "Cancel" => {
                actor = Actor::Dot;
                Command::Cancel(1)
            }
            "Reboot" => Command::Recover,
            _ => return Err(format!("unknown input {line}").into()),
        };
        let result = send(&state, actor, command);
        if result.is_err() != reject {
            return Err(format!("unexpected acceptance or rejection: {line}").into());
        }
        let (next, events) = match result {
            Ok(t) => (t.state, t.events),
            Err(_) => (state.clone(), vec![]),
        };
        let actual = match next.runs[&run].phase {
            RunPhase::Running => "Running",
            RunPhase::Unknown => "Unknown",
            RunPhase::Escalated => "Escalated",
            RunPhase::Draining => "Draining",
            RunPhase::Stopped(_) => "Stopped",
            RunPhase::Launching => "Launching",
        };
        let raised = format!("Dot: run {run} awaiting input");
        let cleared = format!("Dot: run {run} attention cleared");
        let notices = events
            .iter()
            .filter(|e| **e == raised || **e == cleared)
            .collect::<Vec<_>>();
        let expected = match change.as_str() {
            "None" => vec![],
            "Raised" => vec![&raised],
            "Cleared" => vec![&cleared],
            _ => return Err(format!("invalid change {change}").into()),
        };
        if next.attention.len() != usize::from(after)
            || next.attention.contains(&run) != (after == 1)
            || next.claims().len() != claims
            || (claims == 1 && next.claims() != state.claims())
            || phase != actual
            || notices != expected
        {
            return Err(format!(
                "mismatch {line}: {actual}, {:?}, {:?}, {events:?}",
                next.attention,
                next.claims()
            )
            .into());
        }
    }
    if seen.len() != 40 {
        return Err(format!("incomplete attention coverage: {}", seen.len()).into());
    }
    println!("All 40 attention decisions match production transitions");
    Ok(())
}
