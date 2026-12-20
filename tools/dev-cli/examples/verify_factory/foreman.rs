//! Compare authenticated acceptance and rejection guards with the Foreman model.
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
    let policy = fixtures::policy();
    let idea = serde_json::to_string(&fixtures::intent())?;
    let key = "pilot".to_owned();
    let mut seen = BTreeSet::new();
    for line in fs::read_to_string(path)?.split("State ").skip(1) {
        let (_, fields) = line.split_once("<<").ok_or("missing foreman vector")?;
        let (tuple, _) = fields.split_once(">>").ok_or("invalid foreman vector")?;
        let tuple = tuple.replace("TRUE", "true").replace("FALSE", "false");
        let (operation, actor, current, source, exists, intact, spent, linked, rejected, expected): (
            String,
            String,
            bool,
            String,
            bool,
            bool,
            bool,
            bool,
            bool,
            bool,
        ) = serde_json::from_str(&format!("[{tuple}]"))?;
        let actor = match actor.as_str() {
            "Dot" => Actor::Dot,
            "Worker" => Actor::Worker,
            "Reconciler" => Actor::Reconciler,
            "Provider" => Actor::Provider,
            _ => return Err(actor.into()),
        };
        let mut state = Snapshot::default();
        if source == "Proposal" && exists {
            state = decide(
                &state,
                &Envelope {
                    command: Command::Propose {
                        key: key.clone(),
                        text: idea.clone(),
                    },
                    ..fixtures::agree(3)
                },
                &policy,
            )?
            .state;
        }

        if rejected && !linked && (source == "Chat" || exists) {
            state = decide(
                &state,
                &Envelope {
                    expected: Some(state.version),
                    command: Command::Reject {
                        decision: "prior-rejection".into(),
                        proposal: (source == "Proposal").then(|| key.clone()),
                        idea: idea.clone(),
                        rationale: "Prior owner decision".into(),
                    },
                    ..fixtures::agree(4)
                },
                &policy,
            )?
            .state;
        } else if linked || (spent && !rejected) {
            let prior_intent = Intent::from_proposal(&idea)?;
            state = decide(
                &state,
                &Envelope {
                    command: Command::Agree {
                        routing: Default::default(),
                        issue: 1,
                        digest: hash(&prior_intent),
                        intent: prior_intent,
                        decision: if spent {
                            "decision-1".into()
                        } else {
                            "prior-agreement".into()
                        },
                        priority: 1,
                        head: "main".into(),
                        proposal: (source == "Proposal" && linked && exists).then(|| key.clone()),
                    },
                    ..fixtures::agree(1)
                },
                &policy,
            )?
            .state;
        }

        let reference = if spent { "decision-1" } else { "decision-2" };
        let proposal = (source == "Proposal").then(|| key.clone());
        let command = match operation.as_str() {
            "Accept" => {
                let approved = Intent::from_proposal(&idea)?;
                Command::Agree {
                    routing: Default::default(),
                    issue: 2,
                    digest: if intact {
                        hash(&approved)
                    } else {
                        String::new()
                    },
                    intent: approved,
                    decision: reference.into(),
                    priority: 1,
                    head: "main".into(),
                    proposal: Some(if source == "Proposal" {
                        key.clone()
                    } else {
                        "absent".into()
                    }),
                }
            }
            "Reject" => Command::Reject {
                decision: reference.into(),
                proposal,
                idea: if intact { idea.clone() } else { String::new() },
                rationale: "Owner declined this idea".into(),
            },
            _ => return Err(operation.into()),
        };
        let input = Envelope {
            actor,
            expected: Some(state.version + u64::from(!current)),
            command,
            ..fixtures::agree(2)
        };
        let result = decide(&state, &input, &policy);
        if result.is_ok() != expected
            || !seen.insert((
                operation.clone(),
                format!("{actor:?}"),
                current,
                source.clone(),
                exists,
                intact,
                spent,
                linked,
                rejected,
            ))
        {
            return Err(format!("foreman mismatch {line}").into());
        }
        if let Ok(transition) = result {
            match operation.as_str() {
                "Accept" => {
                    let adopted = transition.state;
                    if adopted.links.get(&key) != Some(&2)
                        || adopted.issues.len() != 1
                        || adopted.issues[&2].tasks.len() != 1
                        || adopted.issues[&2].phase != Phase::Planning
                        || decide(&adopted, &input, &policy).is_ok()
                    {
                        return Err(
                            "agreement must create one planning task and reject replay".into()
                        );
                    }
                }
                "Reject" => {
                    if !transition.events.is_empty()
                        || transition.state.issues != state.issues
                        || transition.state.runs != state.runs
                        || transition.state.claims() != state.claims()
                        || transition.state.pending != state.pending
                        || transition.state.ledger != state.ledger
                        || transition.state.rejections.len() != state.rejections.len() + 1
                    {
                        return Err("rejection changed runnable or public factory state".into());
                    }
                }
                _ => unreachable!(),
            }
        }
    }
    if seen.len() != 1024 {
        return Err(format!("only {} foreman decisions", seen.len()).into());
    }
    println!(
        "All {} foreman accept/reject decisions match the scheduler",
        seen.len()
    );
    Ok(())
}
