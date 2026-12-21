//! Exercise admission only. No actual worker, GitHub or approval file.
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

pub(super) fn verify(path: &Path) -> Result<(), Box<dyn Error>> {
    let mut seen = BTreeSet::new();
    let policy = fixtures::policy();
    for line in fs::read_to_string(path)?.split("State ").skip(1) {
        let (_, fields) = line.split_once("<<").ok_or("missing foreman vector")?;
        let (tuple, _) = fields.split_once(">>").ok_or("invalid foreman vector")?;
        let tuple = tuple.replace("TRUE", "true").replace("FALSE", "false");
        let (actor, current, exists, intact, spent, linked, expected): (
            String,
            bool,
            bool,
            bool,
            bool,
            bool,
            bool,
        ) = serde_json::from_str(&format!("[{tuple}]"))?;
        let mut state = Snapshot::default();
        let key = "pilot".to_owned();
        if exists || linked {
            let proposal = Envelope {
                command: Command::Propose {
                    key: key.clone(),
                    text: "Inert example".into(),
                },
                ..fixtures::agree(3)
            };
            state = decide(&state, &proposal, &policy)?.state;
            if !state.issues.is_empty() || !state.runs.is_empty() {
                return Err("proposal launched work".into());
            }
        }
        if spent || linked {
            let mut prior = fixtures::agree(1);
            if let Command::Agree { proposal, .. } = &mut prior.command {
                *proposal = linked.then_some(key.clone());
            }
            state = decide(&state, &prior, &policy)?.state;
        }
        let mut input = fixtures::agree(2);
        input.actor = match actor.as_str() {
            "Dot" => Actor::Dot,
            "Worker" => Actor::Worker,
            "Reconciler" => Actor::Reconciler,
            "Provider" => Actor::Provider,
            _ => return Err(actor.into()),
        };
        input.expected = Some(state.version + u64::from(!current));
        if let Command::Agree {
            decision,
            digest,
            proposal,
            ..
        } = &mut input.command
        {
            *proposal = Some(if exists { key.clone() } else { "absent".into() });
            if spent {
                *decision = "decision-1".into();
            }
            if !intact {
                digest.clear();
            }
        }
        let result = decide(&state, &input, &policy);
        if result.is_ok() != expected
            || !seen.insert((actor, current, exists, intact, spent, linked))
        {
            return Err(format!("foreman mismatch {line}").into());
        }
        if let Ok(t) = result {
            let adopted = t.state;
            if adopted.links.get(&key) != Some(&2)
                || adopted.issues.len() != 1
                || adopted.issues[&2].tasks.len() != 1
                || adopted.issues[&2].phase != Phase::Planning
                || decide(&adopted, &input, &policy).is_ok()
            {
                return Err(
                    "agreement must create just one planning task and reject stale replay".into(),
                );
            }
        }
    }
    if seen.len() != 128 {
        return Err("incomplete foreman decision set".into());
    }
    println!("All 128 foreman admission decisions match the scheduler");
    Ok(())
}
