//! Typed inputs and outputs in the immutable plan digest. A contract names
//! a producer. Only the host can attach a matching, delivered receipt.
use super::*;

#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd, Serialize, Deserialize)]
pub enum OutputKind {
    Change,
    Evidence,
    Artifact,
    Integration,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd, Serialize, Deserialize)]
pub enum Destination {
    Verified,
    Integration,
}

#[derive(Clone, Debug, Eq, PartialEq, Ord, PartialOrd, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ExternalInput {
    pub issue: u64,
    pub revision: u64,
    pub task: String,
    pub output: OutputKind,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TaskContract {
    pub inputs: BTreeSet<ExternalInput>,
    pub output: OutputKind,
    pub delivery: Destination,
}

impl TaskContract {
    pub(super) fn for_job(
        kind: Kind,
        intent: &Intent,
        code: bool,
        inputs: BTreeSet<ExternalInput>,
    ) -> Self {
        let output = match kind {
            Kind::Planning => unreachable!("bootstrap planner cannot deliver a task"),
            Kind::Code => OutputKind::Change,
            Kind::Check if intent.artifact.is_some() => OutputKind::Artifact,
            Kind::Check | Kind::Review => OutputKind::Evidence,
            Kind::Integration => OutputKind::Integration,
        };
        Self {
            inputs,
            output,
            delivery: if code {
                Destination::Integration
            } else {
                Destination::Verified
            },
        }
    }
}

impl Plan {
    /// The service requires a contract on every proposed job. Older journal
    /// entries can only replay as a whole graph with the original wire shape.
    pub(super) fn validate_contracts(&self, intent: &Intent) -> Result<(), String> {
        let code = self.tasks.iter().any(|t| t.kind == Kind::Code);
        let destination = if code {
            Destination::Integration
        } else {
            Destination::Verified
        };
        let mut delivery = self.tasks.iter().filter(|t| t.kind == Kind::Integration);
        let jobs: BTreeSet<_> = self
            .tasks
            .iter()
            .filter(|t| t.kind != Kind::Integration)
            .map(|t| t.key.clone())
            .collect();
        match delivery.next() {
            Some(last) if code && last.deps == jobs && delivery.next().is_none() => {}
            None if !code => {}
            _ => return Err("expected one Integration covering every job in a code plan".into()),
        }

        let mut revisions = BTreeMap::new();
        let mut outputs = BTreeMap::new();
        for task in &self.tasks {
            let contract = task
                .contract
                .as_ref()
                .ok_or_else(|| format!("{}: missing contract", task.key))?;
            if task.kind == Kind::Planning {
                return Err("bootstrap planner cannot deliver a task".into());
            }
            let output = TaskContract::for_job(task.kind, intent, code, BTreeSet::new()).output;
            if contract.delivery != destination || contract.output != output {
                return Err(format!(
                    "{}: expected {output:?} for {destination:?} delivery",
                    task.key
                ));
            }
            // Host delivery can verify receipts but cannot supply a worker observation.
            if task.criteria.is_empty() != (task.kind == Kind::Integration) {
                return Err(format!(
                    "{}: only Integration must have empty criteria",
                    task.key
                ));
            }
            if matches!(output, OutputKind::Artifact | OutputKind::Integration)
                && !contract.inputs.is_empty()
            {
                return Err(format!(
                    "{}: external inputs require a repository worker",
                    task.key
                ));
            }
            for input in &contract.inputs {
                if input.issue == 0
                    || input.revision == 0
                    || input.task.len() > 128
                    || !plan::identifier(&input.task)
                    || revisions
                        .insert(input.issue, input.revision)
                        .is_some_and(|r| r != input.revision)
                    || outputs
                        .insert((input.issue, &input.task), input.output)
                        .is_some_and(|o| o != input.output)
                {
                    return Err(format!(
                        "{}: invalid or conflicting external input",
                        task.key
                    ));
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::{intent, plan, policy, spec};

    fn change() -> Plan {
        let mut p = plan();
        p.tasks[0].contract = Some(TaskContract {
            inputs: BTreeSet::new(),
            output: OutputKind::Change,
            delivery: Destination::Integration,
        });
        p.tasks.push(Spec {
            key: "deliver".into(),
            kind: Kind::Integration,
            deps: BTreeSet::from(["a".into()]),
            paths: BTreeSet::new(),
            criteria: BTreeSet::new(),
            contract: Some(TaskContract {
                inputs: BTreeSet::new(),
                output: OutputKind::Integration,
                delivery: Destination::Integration,
            }),
            ..spec()
        });
        p
    }

    fn input() -> ExternalInput {
        ExternalInput {
            issue: 22,
            revision: 1,
            task: "producer".into(),
            output: OutputKind::Evidence,
        }
    }

    #[test]
    fn journal_keeps_legacy_wire_shape_but_hashes_new_requirements() {
        let old = serde_json::to_string(&spec()).unwrap();
        assert!(!old.contains("contract"));
        assert_eq!(serde_json::from_str::<Spec>(&old).unwrap(), spec());
        let mut p = change();
        let hash = |p: &Plan| p.validate(&policy(), &intent()).unwrap();
        let initial = hash(&p);
        let c = p.tasks[0].contract.as_mut().unwrap();
        c.inputs.insert(input());
        let first = hash(&p);
        assert_ne!(initial, first);
        let c = p.tasks[0].contract.as_mut().unwrap();
        c.inputs = BTreeSet::from([ExternalInput {
            revision: 2,
            ..input()
        }]);
        assert_ne!(first, hash(&p));
        let json = serde_json::to_string(&p).unwrap();
        assert_eq!(serde_json::from_str::<Plan>(&json).unwrap(), p);
    }

    #[test]
    fn rejects_partial_or_inconsistent_contracts_at_graph_admission() {
        let invalid: &[fn(&mut Plan)] = &[
            |p| p.tasks[0].contract = None,
            |p| p.tasks[1].contract = None,
            |p| p.tasks[0].contract.as_mut().unwrap().delivery = Destination::Verified,
            |p| p.tasks[0].contract.as_mut().unwrap().output = OutputKind::Artifact,
            |p| p.tasks[1].contract.as_mut().unwrap().output = OutputKind::Change,
            |p| p.tasks[1].criteria = intent().criteria,
            |p| p.tasks[0].criteria.clear(),
            |p| p.tasks[1].deps.clear(),
            |p| {
                p.tasks[1].contract.as_mut().unwrap().inputs.insert(input());
            },
            |p| p.tasks.truncate(1),
            |p| {
                p.tasks.push(Spec {
                    key: "again".into(),
                    ..p.tasks[1].clone()
                })
            },
            |p| p.tasks[0].kind = Kind::Planning,
        ];
        for (index, mutate) in invalid.iter().enumerate() {
            let mut p = change();
            mutate(&mut p);
            assert!(p.validate(&policy(), &intent()).is_err(), "case {index}");
        }
        let mut config = policy();
        config.planner.contract = change().tasks[0].contract.clone();
        assert!(config.validate().is_err());
    }

    #[test]
    fn requires_stable_unambiguous_producer_identity() {
        for malformed in [
            ExternalInput {
                issue: 0,
                ..input()
            },
            ExternalInput {
                revision: 0,
                ..input()
            },
            ExternalInput {
                task: "../bad".into(),
                ..input()
            },
            ExternalInput {
                task: "x".repeat(129),
                ..input()
            },
            ExternalInput {
                revision: 2,
                ..input()
            },
            ExternalInput {
                output: OutputKind::Change,
                ..input()
            },
        ] {
            let mut p = change();
            p.tasks[0].contract.as_mut().unwrap().inputs = BTreeSet::from([input(), malformed]);
            assert!(p.validate(&policy(), &intent()).is_err());
        }
    }

    #[test]
    fn private_output_requires_private_intent_and_an_independent_check() {
        let mut p = plan();
        let t = &mut p.tasks[0];
        t.kind = Kind::Check;
        t.paths.clear();
        t.contract = Some(TaskContract {
            inputs: BTreeSet::new(),
            output: OutputKind::Artifact,
            delivery: Destination::Verified,
        });
        assert!(p.validate(&policy(), &intent()).is_err());
        let mut private = intent();
        private.artifact = Some(ArtifactFormat::Pdf);
        p.digest = hash(&private);
        p.validate(&policy(), &private).unwrap();
        p.tasks[0].contract.as_mut().unwrap().inputs.insert(input());
        assert!(p.validate(&policy(), &private).is_err());
    }
}
