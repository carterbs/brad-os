//! Derive the runnable plan from approved work and the installed factory.
use super::*;
#[cfg(test)]
mod live;
mod restart;
#[cfg(test)]
mod tests;

/// One replayable deployment configuration for the entire scheduler.
/// Only the trusted executor installs this at restart.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Execution {
    // Prompt/model changes can leave tiers unchanged. An unsent assignment
    // from the prior manifest still needs a fresh operation key.
    manifest: String,
    roles: BTreeMap<Kind, (Model, String)>,
}

impl Execution {
    pub(super) fn from_agents(agents: &agents::Agents) -> Self {
        Self {
            manifest: agents.digest.clone(),
            roles: [Kind::Code, Kind::Check, Kind::Review, Kind::Integration]
                .into_iter()
                .filter_map(|kind| {
                    let agent = agents.roles.get(&agents::Role::for_kind(kind))?;
                    Some((kind, (agent.tier, agent.effort.clone())))
                })
                .collect(),
        }
    }

    pub(super) fn resolve(
        &self,
        p: &Policy,
        issue: &Issue,
        mut tasks: Vec<Spec>,
    ) -> Result<Plan, String> {
        let code = tasks.iter().any(|t| t.kind == Kind::Code);
        let jobs: BTreeSet<_> = tasks
            .iter()
            .filter(|t| t.kind != Kind::Integration)
            .map(|t| t.key.clone())
            .collect();
        let legacy = tasks.iter().any(|s| s.contract.is_none());
        if code && !tasks.iter().any(|t| t.kind == Kind::Integration) {
            let mut key = "integration".to_owned();
            while jobs.contains(&key) || key == p.planner.key {
                key.push('-');
            }
            tasks.push(Spec {
                key,
                kind: Kind::Integration,
                objective: "Deliver the verified issue head to integration".into(),
                evidence: "Confirm the exact published head and required checks".into(),
                paths: BTreeSet::new(),
                resources: BTreeSet::new(),
                ..p.planner.clone()
            });
        }
        // Old plans could assign evidence exclusively to the delivery step.
        // The host cannot attest to a worker observation.
        if legacy {
            let mut missing = issue.intent.criteria.clone();
            for spec in tasks.iter().filter(|s| s.kind != Kind::Integration) {
                missing.retain(|c| !spec.criteria.contains(c));
            }
            if !missing.is_empty() {
                let owner = tasks
                    .iter_mut()
                    .filter(|s| matches!(s.kind, Kind::Check | Kind::Code))
                    .min_by_key(|s| s.kind != Kind::Check)
                    .ok_or("missing worker for delivery criteria")?;
                owner.criteria.extend(missing);
            }
        }
        for spec in &mut tasks {
            let kind = spec.kind;
            if kind == Kind::Planning {
                return Err("planner in accepted work".into());
            }
            if kind == Kind::Integration {
                spec.deps.clone_from(&jobs);
                spec.criteria.clear();
            }
            let inputs = spec.contract.take().map(|c| c.inputs).unwrap_or_default();
            spec.contract = Some(TaskContract::for_job(kind, &issue.intent, code, inputs));
            // Preserve the route used by an assignment already handed out.
            if issue.tasks.get(&spec.key).is_some_and(|t| {
                matches!(
                    t.status,
                    Status::Assigned(_)
                        | Status::Checking(_)
                        | Status::Integrating(_)
                        | Status::Satisfied(_)
                ) && t.spec.contract.is_some()
            }) {
                continue;
            }
            let (model, effort) = self.roles.get(&kind).ok_or("missing execution role")?;
            spec.model = *model;
            spec.effort.clone_from(effort);
            spec.runners = vec!["local".into()];
            spec.rationale = if kind == Kind::Code && p.project == "brados-live" {
                github::WORKER_QA.into()
            } else {
                format!("Configured {:?}", agents::Role::for_kind(kind))
            };
            issue.routing.apply(spec);
        }
        let plan = Plan {
            project: p.project.clone(),
            digest: issue.digest.clone(),
            tasks,
        };
        plan.validate_contracts(&issue.intent)?;
        Ok(plan)
    }
}

impl Snapshot {
    /// The graph and its digest are a materialized view. The journal retains
    /// the previous assignments, so an upgrade never rewrites history.
    pub(super) fn project_execution(&mut self, p: &Policy) -> Result<(), String> {
        let Some(execution) = &self.execution else {
            return Ok(());
        };
        for (&id, issue) in &mut self.issues {
            if issue.phase != Phase::Active || self.paused.contains(&id) {
                continue;
            }
            let legacy = issue.tasks.values().any(|t| t.spec.contract.is_none());
            if legacy
                && (issue.tasks.values().any(|t| {
                    matches!(
                        t.status,
                        Status::Assigned(_) | Status::Checking(_) | Status::Integrating(_)
                    )
                }) || self
                    .runs
                    .values()
                    .any(|r| r.issue == id && r.stopped.is_none()))
            {
                continue;
            }
            let tasks = issue.tasks.values().map(|t| t.spec.clone()).collect();
            let projected = execution.resolve(p, issue, tasks).and_then(|plan| {
                let digest = plan.validate(p, &issue.intent)?;
                Ok((plan, digest))
            });
            let (plan, digest) = match projected {
                Ok(pair) => pair,
                Err(reason) => {
                    let message = format!("current execution requires replan: {reason}");
                    self.events.push(format!("Dot: issue {id} {message}"));
                    issue.phase = Phase::Blocked(message);
                    continue;
                }
            };
            if issue.graph.as_ref() == Some(&digest) {
                continue;
            }
            for spec in plan.tasks {
                let task = issue
                    .tasks
                    .entry(spec.key.clone())
                    .or_insert_with(|| Task::new(spec.clone()));
                // No typed proof exists for a legacy success. Re-observe
                // reads and never publish the same writer automatically.
                if legacy && matches!(task.status, Status::Satisfied(_)) {
                    task.status = if task.spec.kind == Kind::Code {
                        Status::Blocked(
                            "Existing change needs verified publication evidence".into(),
                        )
                    } else {
                        Status::Waiting
                    };
                }
                task.spec = spec;
            }
            issue.graph = Some(digest);
            self.events.push(format!(
                "issue {id} applied current execution configuration"
            ));
        }
        Ok(())
    }
}
