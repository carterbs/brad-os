//! Differential check the stopped-attempt fence through the actual reducer.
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
    let mut base = decide(&Snapshot::default(), &fixtures::agree(1), &policy)?.state;
    let binding = codex::Binding::new(1, "task".into(), "turn".into())?;
    for report in [
        binding.started(Model::Sol),
        Report::Blocked("question".into()),
    ] {
        base = decide(
            &base,
            &Envelope {
                actor: Actor::Provider,
                command: Command::Observe { run: 1, report },
                ..fixtures::agree(1)
            },
            &policy,
        )?
        .state;
    }
    let mut changed = fixtures::intent();
    changed.outcome = "Revised filter".into();
    base.proposals
        .insert("next".into(), serde_json::to_string(&changed)?);
    let mut seen = BTreeSet::new();
    for row in fs::read_to_string(path)?.split("State ").skip(1) {
        let (_, fields) = row.split_once("<<").ok_or("missing decision")?;
        let (tuple, _) = fields.split_once(">>").ok_or("invalid decision")?;
        let tuple = tuple.replace("TRUE", "true").replace("FALSE", "false");
        let (a, p, fresh, exact, blocked, bound, clear, revision, approved, result): (
            String,
            String,
            bool,
            bool,
            bool,
            bool,
            bool,
            bool,
            bool,
            String,
        ) = serde_json::from_str(&format!("[{tuple}]"))?;
        let mut s = base.clone();
        let actor = match a.as_str() {
            "Dot" => Actor::Dot,
            "Worker" => Actor::Worker,
            "Reconciler" => Actor::Reconciler,
            "Provider" => Actor::Provider,
            _ => return Err(a.into()),
        };
        let run = s.runs.get_mut(&1).unwrap();
        run.phase = match p.as_str() {
            "Launching" => RunPhase::Launching,
            "Running" => RunPhase::Running,
            "Unknown" => RunPhase::Unknown,
            "Escalated" => RunPhase::Escalated,
            "Draining" => RunPhase::Draining,
            "Stopped" => RunPhase::Stopped("blocked".into()),
            _ => return Err(p.into()),
        };
        if p != "Stopped" {
            run.stopped = None;
        }
        if !bound {
            run.session = None;
        }
        if !clear {
            s.attention.insert(1);
        }
        if !blocked {
            s.issues
                .get_mut(&1)
                .unwrap()
                .tasks
                .get_mut("plan")
                .unwrap()
                .status = Status::Satisfied(1);
        }
        let action = if revision {
            Recovery::Revise {
                proposal: "next".into(),
                digest: hash(&changed),
                current_digest: s.issues[&1].digest.clone(),
                owner_decision: if approved {
                    "fresh".into()
                } else {
                    "decision-1".into()
                },
            }
        } else {
            Recovery::Guide {
                rationale: "feedback".into(),
                options: None,
            }
        };
        let input = Envelope {
            actor,
            expected: Some(s.version + u64::from(!fresh)),
            command: Command::RecoverTask {
                issue: 1,
                key: "plan".into(),
                run: if exact { 1 } else { 2 },
                action,
            },
            ..fixtures::agree(1)
        };
        let actual = match decide(&s, &input, &policy) {
            Err(_) => "Reject",
            Ok(t) => {
                let after = t.state;
                if after.claims().len() != 1
                    || after.runs[&1] != base.runs[&1]
                    || after.issues.len() != 1
                {
                    return Err("ownership mismatch".into());
                }
                match (after.issues[&1].revision, after.runs[&2].parent) {
                    (0, Some(1)) if after.feedback[&1] == "feedback" => "Resume",
                    (1, None) if after.issues[&1].intent == changed && after.links["next"] == 1 => {
                        "Replan"
                    }
                    _ => return Err("bad successor".into()),
                }
            }
        };
        if actual != result
            || !seen.insert((
                a, p, fresh, exact, blocked, bound, clear, revision, approved,
            ))
        {
            return Err(format!("recovery mismatch {row}").into());
        }
    }
    if seen.len() != 3072 {
        return Err("incomplete recovery exploration".into());
    }
    println!(
        "All {} task recovery decisions match the scheduler",
        seen.len()
    );
    Ok(())
}
