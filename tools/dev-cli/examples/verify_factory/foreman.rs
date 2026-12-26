//! Compare authenticated decisions and revision guards with the Foreman model.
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

fn apply(
    state: &Snapshot,
    actor: Actor,
    current: bool,
    command: Command,
    policy: &Policy,
) -> Result<Transition, String> {
    decide(
        state,
        &Envelope {
            actor,
            expected: Some(state.version + u64::from(!current)),
            command,
            ..fixtures::agree(2)
        },
        policy,
    )
}

fn proposal(state: &Snapshot, key: &str, idea: &str, policy: &Policy) -> Result<Snapshot, String> {
    apply(
        state,
        Actor::Worker,
        true,
        Command::Propose {
            key: key.into(),
            text: idea.into(),
        },
        policy,
    )
    .map(|change| change.state)
}

fn rejection(proposal: Option<&str>, idea: &str) -> Rejection {
    Rejection {
        idea: idea.into(),
        rationale: "Prior owner decision".into(),
        decided_on: "2000-01-01".into(),
        proposal: proposal.map(str::to_owned),
    }
}

fn amend_state(
    idea: &str,
    spent: bool,
    rejected: bool,
    policy: &Policy,
) -> Result<Snapshot, Box<dyn Error>> {
    let mut state = Snapshot::default();
    if rejected {
        state.rejections.insert(
            if spent {
                "decision-1"
            } else {
                "prior-rejection"
            }
            .into(),
            rejection(None, idea),
        );
    } else if spent {
        let mut prior = fixtures::intent();
        prior.outcome = "Prior agreement".into();
        state = apply(
            &state,
            Actor::Dot,
            true,
            Command::Agree {
                routing: Default::default(),
                issue: 1,
                digest: hash(&prior),
                intent: prior,
                decision: "decision-1".into(),
                priority: 1,
                head: "main".into(),
                proposal: None,
            },
            policy,
        )?
        .state;
    }

    let mut current = fixtures::intent();
    current.outcome = "Current agreement".into();
    apply(
        &state,
        Actor::Dot,
        true,
        Command::Agree {
            routing: Default::default(),
            issue: 2,
            digest: hash(&current),
            intent: current,
            decision: "current-agreement".into(),
            priority: 1,
            head: "main".into(),
            proposal: None,
        },
        policy,
    )
    .map(|change| change.state)
    .map_err(Into::into)
}

fn blocked_revision_state(
    source: &str,
    exists: bool,
    spent: bool,
    linked: bool,
    rejected: bool,
    key: &str,
    idea: &str,
    policy: &Policy,
) -> Result<Snapshot, Box<dyn Error>> {
    let mut state = apply(
        &Snapshot::default(),
        Actor::Dot,
        true,
        fixtures::agree(1).command,
        policy,
    )?
    .state;
    let binding = codex::Binding::new(1, "thread".into(), "turn".into())?;
    state = apply(
        &state,
        Actor::Provider,
        true,
        Command::Observe {
            run: 1,
            report: binding.started(Model::Sol),
        },
        policy,
    )?
    .state;
    state = apply(
        &state,
        Actor::Provider,
        true,
        Command::Observe {
            run: 1,
            report: Report::Blocked("owner input required".into()),
        },
        policy,
    )?
    .state;
    if source == "Proposal" && exists {
        state = proposal(&state, key, idea, policy)?;
    }
    if linked && source == "Proposal" && exists {
        state.links.insert(key.into(), 2);
    }
    if rejected {
        state.rejections.insert(
            if spent {
                "decision-1"
            } else {
                "prior-rejection"
            }
            .into(),
            rejection((source == "Proposal" && exists).then_some(key), idea),
        );
    }
    Ok(state)
}

pub(super) fn verify(path: &Path) -> Result<(), Box<dyn Error>> {
    let policy = fixtures::policy();
    let mut target = fixtures::intent();
    target.outcome = "Revised scope".into();
    let idea = serde_json::to_string(&target)?;
    let key = "pilot".to_owned();
    let mut seen = BTreeSet::new();
    for line in fs::read_to_string(path)?.split("State ").skip(1) {
        let (_, fields) = line.split_once("<<").ok_or("missing foreman vector")?;
        let (tuple, _) = fields.split_once(">>").ok_or("invalid foreman vector")?;
        let tuple = tuple.replace("TRUE", "true").replace("FALSE", "false");
        let (
            operation,
            actor,
            current,
            source,
            exists,
            intact,
            spent,
            linked,
            rejected,
            expected,
        ): (String, String, bool, String, bool, bool, bool, bool, bool, bool) =
            serde_json::from_str(&format!("[{tuple}]"))?;
        let actor = match actor.as_str() {
            "Dot" => Actor::Dot,
            "Worker" => Actor::Worker,
            "Reconciler" => Actor::Reconciler,
            "Provider" => Actor::Provider,
            _ => return Err(actor.into()),
        };
        let reference = if spent { "decision-1" } else { "decision-2" };
        let proposal_key = (source == "Proposal").then(|| key.clone());
        let state = match operation.as_str() {
            "Accept" | "Reject" => {
                let mut state = Snapshot::default();
                if source == "Proposal" && exists {
                    state = proposal(&state, &key, &idea, &policy)?;
                }
                if rejected && !linked && (source == "Chat" || exists) {
                    state.rejections.insert(
                        "prior-rejection".into(),
                        rejection((source == "Proposal").then_some(key.as_str()), &idea),
                    );
                } else if linked || (spent && !rejected) {
                    let prior_intent = Intent::from_proposal(&idea)?;
                    state = apply(
                        &state,
                        Actor::Dot,
                        true,
                        Command::Agree {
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
                            proposal: (source == "Proposal" && linked && exists)
                                .then(|| key.clone()),
                        },
                        &policy,
                    )?
                    .state;
                }
                state
            }
            "Amend" => amend_state(&idea, spent, rejected, &policy)?,
            "Revise" => blocked_revision_state(
                &source, exists, spent, linked, rejected, &key, &idea, &policy,
            )?,
            _ => return Err(operation.into()),
        };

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
                proposal: proposal_key,
                idea: if intact { idea.clone() } else { String::new() },
                rationale: "Owner declined this idea".into(),
            },
            "Amend" => {
                let intent = Intent::from_proposal(&idea)?;
                Command::Amend {
                    issue: 2,
                    digest: if intact { hash(&intent) } else { String::new() },
                    intent,
                    decision: reference.into(),
                }
            }
            "Revise" => Command::RecoverTask {
                issue: 1,
                key: "plan".into(),
                run: 1,
                action: Recovery::Revise {
                    current_digest: if current {
                        hash(&fixtures::intent())
                    } else {
                        "stale".into()
                    },
                    proposal: if source == "Proposal" {
                        key.clone()
                    } else {
                        "absent".into()
                    },
                    digest: if intact { hash(&target) } else { String::new() },
                    owner_decision: reference.into(),
                },
            },
            _ => unreachable!(),
        };
        let result = apply(&state, actor, current, command.clone(), &policy);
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
                    let replay = Envelope {
                        actor,
                        expected: Some(state.version + u64::from(!current)),
                        command: command.clone(),
                        ..fixtures::agree(2)
                    };
                    if adopted.links.get(&key) != Some(&2)
                        || adopted.issues.len() != 1
                        || adopted.issues[&2].tasks.len() != 1
                        || adopted.issues[&2].phase != Phase::Planning
                        || decide(&adopted, &replay, &policy).is_ok()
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
                "Amend" => {
                    if transition.state.issues[&2].intent != target
                        || !transition.state.issues[&2]
                            .previous_decisions
                            .contains("current-agreement")
                    {
                        return Err("amendment did not preserve fresh agreement history".into());
                    }
                }
                "Revise" => {
                    if transition.state.issues[&1].intent != target
                        || transition.state.links.get(&key) != Some(&1)
                        || transition.state.issues[&1].revision != 1
                    {
                        return Err("blocked revision did not atomically adopt the proposal".into());
                    }
                }
                _ => unreachable!(),
            }
        }
    }
    if seen.len() != 2048 {
        return Err(format!("only {} foreman decisions", seen.len()).into());
    }
    println!(
        "All {} foreman accept/reject/amend/revise decisions match the scheduler",
        seen.len()
    );
    Ok(())
}
