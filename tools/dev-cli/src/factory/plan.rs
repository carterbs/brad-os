//! Structural validation only. The planner owns semantic adequacy.
use super::*;
use sha2::{Digest, Sha256};

#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ArtifactFormat {
    Html,
    Pdf,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd, Serialize, Deserialize)]
pub enum Model {
    Luna,
    Sol,
    Astra,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd, Serialize, Deserialize)]
pub enum Kind {
    Planning,
    Code,
    Check,
    Review,
    Integration,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Intent {
    /// Part of the trusted agreement. Omitted on legacy intents to preserve replay.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub artifact: Option<ArtifactFormat>,
    pub outcome: String,
    pub constraints: String,
    pub criteria: BTreeSet<String>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Plan {
    pub project: String,
    pub digest: String,
    pub tasks: Vec<Spec>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Spec {
    /// Absent only on the bootstrap planner and pre-contract journal entries.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contract: Option<TaskContract>,
    pub key: String,
    pub kind: Kind,
    pub objective: String,
    pub evidence: String,
    pub deps: BTreeSet<String>,
    pub resources: BTreeSet<String>,
    pub model: Model,
    pub effort: String,
    pub rationale: String,
    /// Ordered by preference. Ordering affects the graph digest.
    pub runners: Vec<String>,
    pub paths: BTreeSet<String>,
    pub criteria: BTreeSet<String>,
    /// Primary subject key. Additional subjects are explicit predecessors.
    pub review: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Policy {
    pub project: String,
    pub limit: u32,
    pub aging: u64,
    pub runners: BTreeMap<String, Runner>,
    pub paths: BTreeSet<String>,
    pub resources: BTreeSet<String>,
    pub planner: Spec,
    pub release_count: u32,
    pub idle: u64,
    pub checks: BTreeSet<String>,
    pub repair_limit: u32,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Runner {
    pub limit: u32,
    pub models: BTreeSet<Model>,
    pub efforts: BTreeSet<String>,
    pub resume: bool,
}

/// Domain records use ordered collections and JSON-compatible keys.
pub fn hash(value: &impl Serialize) -> String {
    let bytes = serde_json::to_vec(value).expect("factory records are JSON serializable");
    format!("{:x}", Sha256::digest(bytes))
}

fn blank(value: &str) -> bool {
    value.trim().is_empty()
}

pub(super) fn identifier(value: &str) -> bool {
    !value.is_empty()
        && !matches!(value, "." | "..")
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
}

// The executor must also enforce checkout containment after resolving symlinks.
fn valid_path(path: &str) -> bool {
    !path.contains(['\\', ':'])
        && !path.chars().any(char::is_control)
        && path.split('/').all(|part| {
            !blank(part) && !matches!(part, "." | "..") && !part.eq_ignore_ascii_case(".git")
        })
}

impl Intent {
    /// Interpret exact proposal text using the scheduler's canonical rules.
    pub fn from_proposal(text: &str) -> Result<Self, String> {
        let value = if text.trim_start().starts_with('{') {
            serde_json::from_str::<Intent>(text).map_err(|_| "invalid structured proposal")?
        } else {
            Intent {
                outcome: text.into(),
                constraints: "Stay within the approved proposal.".into(),
                criteria: BTreeSet::from([
                    "Verify every requirement in the approved outcome.".into()
                ]),
                artifact: None,
            }
        };
        value.validate()?;
        Ok(value)
    }

    pub fn validate(&self) -> Result<(), String> {
        if blank(&self.outcome)
            || self.criteria.is_empty()
            || self.criteria.iter().any(|s| blank(s))
        {
            return Err("missing outcome or acceptance criteria".into());
        }
        Ok(())
    }
}

impl Policy {
    /// One narrowly defined local runner upgrade. No role defaults change.
    pub fn with_task_routing(&self) -> Result<Self, String> {
        let mut next = self.clone();
        let local = next
            .runners
            .get_mut("local")
            .ok_or("missing local runner")?;
        require(
            local.models == BTreeSet::from([Model::Luna, Model::Sol])
                && local.efforts == BTreeSet::from(["medium".into(), "max".into()]),
            "unexpected prior routing policy",
        )?;
        local.models.insert(Model::Astra);
        local
            .efforts
            .extend(["low".into(), "high".into(), "xhigh".into()]);
        next.validate()?;
        Ok(next)
    }
    pub(super) fn before_task_routing(&self) -> Result<Self, String> {
        let mut prior = self.clone();
        let local = prior
            .runners
            .get_mut("local")
            .ok_or("missing local runner")?;
        local.models.remove(&Model::Astra);
        local.efforts = BTreeSet::from(["medium".into(), "max".into()]);
        require(
            prior.with_task_routing()? == *self,
            "unexpected target routing policy",
        )?;
        Ok(prior)
    }

    pub fn validate(&self) -> Result<(), String> {
        // Zero run capacity is a deliberate pause, not a zero aging interval.
        if !identifier(&self.project)
            || self.aging == 0
            || self.release_count == 0
            || self.idle == 0
        {
            return Err("invalid project, aging interval, release count or idle interval".into());
        }
        if self.paths.iter().any(|s| !valid_path(s))
            || self.resources.iter().any(|s| blank(s))
            || self.checks.is_empty()
            || self.checks.iter().any(|s| blank(s))
        {
            return Err("invalid policy path, resource or mandatory checks".into());
        }
        for (name, runner) in &self.runners {
            if !identifier(name)
                || runner.models.is_empty()
                || runner.efforts.is_empty()
                || runner.efforts.iter().any(|s| blank(s))
            {
                return Err(format!("invalid runner: {name}"));
            }
        }
        if self.planner.kind != Kind::Planning
            || !self.planner.deps.is_empty()
            || self.planner.contract.is_some()
        {
            return Err("expected independent planner".into());
        }
        self.planner.validate(self)
    }
}

impl Spec {
    pub(super) fn validate(&self, p: &Policy) -> Result<(), String> {
        let key = &self.key;
        if key.len() > 128
            || !identifier(key)
            || blank(&self.objective)
            || blank(&self.evidence)
            || blank(&self.rationale)
        {
            return Err(format!(
                "invalid task key, objective, evidence or rationale: {key}"
            ));
        }
        match (&self.kind, &self.review) {
            (Kind::Review, Some(subject)) if self.deps.contains(subject) => {}
            (Kind::Review, _) | (_, Some(_)) => {
                return Err(format!(
                    "{key}: review requires an explicit subject dependency"
                ))
            }
            _ => {}
        }
        if self.runners.is_empty()
            || self.runners.iter().collect::<BTreeSet<_>>().len() != self.runners.len()
        {
            return Err(format!("{key}: missing or duplicate runner"));
        }
        for name in &self.runners {
            if !p
                .runners
                .get(name)
                .is_some_and(|r| r.models.contains(&self.model) && r.efforts.contains(&self.effort))
            {
                return Err(format!(
                    "{key}: unauthorized runner, model or effort on {name}"
                ));
            }
        }
        if let Some(resource) = self.resources.difference(&p.resources).next() {
            return Err(format!("{key}: unauthorized resource {resource}"));
        }
        if self.kind == Kind::Code && self.paths.is_empty() {
            return Err(format!("{key}: code needs approved paths"));
        }
        for path in &self.paths {
            if !valid_path(path)
                || !p
                    .paths
                    .iter()
                    .any(|root| std::path::Path::new(path).starts_with(root))
            {
                return Err(format!("{key}: unauthorized path {path}"));
            }
        }
        Ok(())
    }
}

impl Plan {
    pub fn validate(&self, p: &Policy, intent: &Intent) -> Result<String, String> {
        p.validate()?;
        intent.validate()?;
        if self.project != p.project || self.digest != hash(intent) {
            return Err("project or intent digest mismatch".into());
        }
        if intent.artifact.is_some()
            && !matches!(self.tasks.as_slice(),[task] if task.kind==Kind::Check && task.paths.is_empty())
        {
            return Err("artifact delivery requires one Check without repository writes".into());
        }
        if self.tasks.is_empty() {
            return Err("empty plan".into());
        }
        if self.tasks.iter().any(|task| task.contract.is_some()) {
            self.validate_contracts(intent)?;
        }
        let mut graph = BTreeMap::new();
        let mut covered = BTreeSet::new();
        for task in &self.tasks {
            let key = &task.key;
            if task.kind == Kind::Planning
                || key == &p.planner.key
                || graph.insert(key, task).is_some()
            {
                return Err(format!("reserved or duplicate task: {key}"));
            }
            task.validate(p)?;
            if !task.criteria.is_subset(&intent.criteria) {
                return Err(format!("{key}: unknown criterion"));
            }
            covered.extend(task.criteria.iter().cloned());
        }
        if let Some(missing) = intent.criteria.difference(&covered).next() {
            return Err(format!("missing evidence: {missing}"));
        }
        check_dependencies(&graph)?;
        Ok(hash(&(&self.project, &self.digest, graph)))
    }
}

// Iterative Kahn traversal avoids stack exhaustion on untrusted deep plans.
pub(super) fn check_dependencies(graph: &BTreeMap<&String, &Spec>) -> Result<(), String> {
    let mut dependents: BTreeMap<_, Vec<_>> = BTreeMap::new();
    let mut counts = BTreeMap::new();
    let mut ready = Vec::new();
    for (&key, task) in graph {
        for dep in &task.deps {
            if dep == key || !graph.contains_key(dep) {
                return Err(format!("{key}: self or unknown dependency {dep}"));
            }
            dependents.entry(dep).or_default().push(key);
        }
        if task.deps.is_empty() {
            ready.push(key);
        } else {
            counts.insert(key, task.deps.len());
        }
    }
    while let Some(key) = ready.pop() {
        for child in dependents.remove(key).unwrap_or_default() {
            let count = counts.get_mut(child).expect("child has an incoming edge");
            *count -= 1;
            if *count == 0 {
                ready.push(child);
                counts.remove(child);
            }
        }
    }
    if !counts.is_empty() {
        return Err(format!("dependency cycle blocks {:?}", counts.keys()));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::*;

    fn validate(plan: &Plan) -> Result<String, String> {
        plan.validate(&policy(), &intent())
    }

    #[test]
    fn task_keys_fit_foreman_resolution_commands() {
        let mut graph = plan();
        graph.tasks[0].key = "a".repeat(128);
        assert!(validate(&graph).is_ok());
        graph.tasks[0].key.push('b');
        assert!(validate(&graph).is_err());
        let mut p = policy();
        p.planner.key = "p".repeat(129);
        assert!(p.validate().is_err());
    }

    #[test]
    fn graph_digest_tracks_content_and_ignores_storage_order() {
        let mut graph = plan();
        graph.tasks.push(Spec {
            key: "b".into(),
            deps: BTreeSet::from(["a".into()]),
            review: Some("a".into()),
            kind: Kind::Review,
            ..spec()
        });
        let digest = validate(&graph).unwrap();
        assert_eq!(digest.len(), 64);
        graph.tasks.reverse();
        assert_eq!(validate(&graph).unwrap(), digest);
        graph.tasks[0].objective.push('!');
        assert_ne!(validate(&graph).unwrap(), digest);
        graph.tasks[0].deps.clear();
        assert!(validate(&graph).unwrap_err().contains("review"));
    }

    #[test]
    fn every_three_node_graph_matches_independent_cycle_oracle() {
        let keys = ["a", "b", "c"];
        for mask in 0..512 {
            let edge = |i: usize, j: usize| mask & (1 << (i * 3 + j)) != 0;
            let mut graph = plan();
            graph.tasks = keys
                .iter()
                .enumerate()
                .map(|(i, k)| Spec {
                    key: k.to_string(),
                    deps: (0..3)
                        .filter(|&j| edge(i, j))
                        .map(|j| keys[j].to_string())
                        .collect(),
                    ..spec()
                })
                .collect();
            let cyclic = (0..3).any(|i| {
                edge(i, i)
                    || (0..3).any(|j| {
                        edge(i, j) && (edge(j, i) || (0..3).any(|k| edge(j, k) && edge(k, i)))
                    })
            });
            assert_eq!(validate(&graph).is_ok(), !cyclic, "mask {mask}");
        }
    }

    #[test]
    fn rejects_partial_graphs_and_invalid_assignments() {
        let changes: &[fn(&mut Plan)] = &[
            |p| p.tasks.clear(),
            |p| p.project.clear(),
            |p| p.digest.clear(),
            |p| p.tasks.push(spec()),
            |p| p.tasks[0].key = "plan".into(),
            |p| p.tasks[0].kind = Kind::Planning,
            |p| p.tasks[0].key.clear(),
            |p| p.tasks[0].rationale.clear(),
            |p| p.tasks[0].criteria.clear(),
            |p| p.tasks[0].criteria = BTreeSet::from(["other".into()]),
            |p| p.tasks[0].deps = BTreeSet::from(["unknown".into()]),
            |p| p.tasks[0].runners.clear(),
            |p| p.tasks[0].runners.push("local".into()),
            |p| p.tasks[0].runners.push("cloud".into()),
            |p| p.tasks[0].effort = "unsupported".into(),
            |p| p.tasks[0].resources = BTreeSet::from(["signing".into()]),
            |p| p.tasks[0].paths.clear(),
        ];
        for (i, change) in changes.iter().enumerate() {
            let mut p = plan();
            change(&mut p);
            assert!(validate(&p).is_err(), "change {i}");
        }
    }

    #[test]
    fn path_allowlist_respects_component_boundaries() {
        for path in [
            "src2",
            "src/../private",
            "src/.Git/config",
            "src//other",
            "src/./dir",
            "src/dir\\file",
            "/src",
            "src/*:file",
        ] {
            let mut p = plan();
            p.tasks[0].paths = BTreeSet::from([path.into()]);
            assert!(validate(&p).is_err(), "{path}");
        }
        let mut p = plan();
        p.tasks[0].paths = BTreeSet::from(["src/file.rs".into()]);
        validate(&p).unwrap();
    }

    #[test]
    fn policy_binds_planner_and_assignment_capabilities() {
        let changes: &[fn(&mut Policy)] = &[
            |p| p.aging = 0,
            |p| p.checks.clear(),
            |p| p.paths = BTreeSet::from(["..".into()]),
            |p| p.planner.kind = Kind::Code,
            |p| p.runners.get_mut("local").unwrap().efforts.clear(),
            |p| p.runners.get_mut("local").unwrap().models = BTreeSet::from([Model::Sol]),
        ];
        for change in changes {
            let mut p = policy();
            change(&mut p);
            assert!(plan().validate(&p, &intent()).is_err());
        }
        let mut invalid = intent();
        invalid.criteria.clear();
        assert!(invalid.validate().is_err());
    }
}
