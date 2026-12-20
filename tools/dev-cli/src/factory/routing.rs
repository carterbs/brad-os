//! Foreman routing is independent of product intent and worker permissions.
use super::*;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Routing {
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub by_kind: BTreeMap<Kind, Route>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub by_task: BTreeMap<String, Route>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Route {
    pub model: Model,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
}

impl Routing {
    pub fn is_empty(&self) -> bool {
        self.by_kind.is_empty() && self.by_task.is_empty()
    }

    pub fn validate(&self, p: &Policy) -> Result<(), String> {
        require(
            self.by_task.len() <= 128
                && self
                    .by_task
                    .keys()
                    .all(|k| k.len() <= 128 && plan::identifier(k)),
            "invalid routing task keys",
        )?;
        for route in self.by_kind.values().chain(self.by_task.values()) {
            require(
                p.runners.values().any(|r| {
                    r.models.contains(&route.model)
                        && route.effort.as_ref().is_none_or(|e| r.efforts.contains(e))
                }),
                "unsupported model or effort",
            )?;
        }
        self.planner(p).validate(p)
    }

    pub(super) fn route_plan(&self, plan: &mut Plan) -> Result<(), String> {
        for key in self.by_task.keys() {
            require(
                plan.tasks.iter().any(|t| &t.key == key),
                &format!("routing references missing task {key}"),
            )?;
        }
        for spec in &mut plan.tasks {
            self.apply(spec);
        }
        Ok(())
    }

    pub fn apply(&self, spec: &mut Spec) {
        if let Some(route) = self.by_kind.get(&spec.kind) {
            route.apply(spec);
        }
        if spec.kind != Kind::Planning {
            if let Some(route) = self.by_task.get(&spec.key) {
                route.apply(spec);
            }
        }
    }

    pub fn planner(&self, p: &Policy) -> Spec {
        let mut spec = p.planner.clone();
        self.apply(&mut spec);
        spec
    }
}

impl Route {
    fn apply(&self, spec: &mut Spec) {
        spec.model = self.model;
        if let Some(effort) = &self.effort {
            spec.effort.clone_from(effort);
        }
    }
}

impl Snapshot {
    pub(super) fn set_task_model(
        &mut self,
        p: &Policy,
        id: u64,
        key: String,
        route: Route,
    ) -> Result<(), String> {
        require(
            !self
                .runs
                .values()
                .any(|r| r.issue == id && r.key == key && r.stopped.is_none()),
            "task has live ownership",
        )?;
        let i = self.get(id)?;
        require(
            matches!(i.phase, Phase::Planning | Phase::Active | Phase::Blocked(_)),
            "issue is closed or delivering",
        )?;
        let t = i.tasks.get_mut(&key).ok_or("unknown task")?;
        require(
            matches!(
                t.status,
                Status::Ready { .. } | Status::Waiting | Status::Backoff(_) | Status::Blocked(_)
            ),
            "task already in progress or satisfied",
        )?;
        route.apply(&mut t.spec);
        t.spec.validate(p)?;
        let effective = Route {
            model: t.spec.model,
            effort: Some(t.spec.effort.clone()),
        };
        let event = format!(
            "issue {id} task {key} routed {:?} {}",
            t.spec.model, t.spec.effort
        );
        if t.spec.kind == Kind::Planning {
            i.routing.by_kind.insert(Kind::Planning, effective);
        } else {
            i.routing.by_task.insert(key, effective);
            i.graph = Some(
                Plan {
                    project: p.project.clone(),
                    digest: i.digest.clone(),
                    tasks: i.tasks.values().map(|t| t.spec.clone()).collect(),
                }
                .validate(p, &i.intent)?,
            );
        }
        self.events.push(event);
        Ok(())
    }
}
