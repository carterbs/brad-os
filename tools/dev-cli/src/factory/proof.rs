//! Host-authenticated assignment plus a worker's bounded observations. The
//! observations remain untrusted data. They cannot waive a required check,
//! promote a revision or establish Git ancestry.
use super::*;
use serde::de::{Error, MapAccess, Visitor};

pub const STALE_PROOF: &str = "evidence was collected on an obsolete issue head";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TaskProof {
    pub head: String,
    pub tree: Option<String>,
    #[serde(deserialize_with = "observations")]
    pub observations: BTreeMap<String, String>,
}

// A normal BTreeMap would silently retain the last value for a repeated key.
fn observations<'de, D: serde::Deserializer<'de>>(
    d: D,
) -> Result<BTreeMap<String, String>, D::Error> {
    struct Unique;
    impl<'de> Visitor<'de> for Unique {
        type Value = BTreeMap<String, String>;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("one observation per criterion")
        }
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut result = BTreeMap::new();
            while let Some((key, value)) = map.next_entry()? {
                if result.insert(key, value).is_some() {
                    return Err(A::Error::custom("duplicate observation"));
                }
            }
            Ok(result)
        }
    }
    d.deserialize_map(Unique)
}

impl TaskProof {
    /// Only the host calls this after committing the receipt for the captured
    /// bytes. Never project an artifact path or its contents into the DAG.
    pub fn for_artifact(head: &str, spec: &Spec, digest: &str) -> Self {
        Self {
            head: head.into(),
            tree: None,
            observations: spec
                .criteria
                .iter()
                .map(|k| (k.clone(), format!("sha256:{digest}")))
                .collect(),
        }
    }

    pub fn validate(&self, spec: &Spec, assigned: &str) -> Result<(), String> {
        let contract = spec
            .contract
            .as_ref()
            .ok_or("task has no output contract")?;
        require(
            self.head == assigned && github::valid_sha(assigned),
            STALE_PROOF,
        )?;
        require(
            match spec.kind {
                Kind::Code => self.tree.as_deref().is_some_and(github::valid_sha),
                Kind::Check | Kind::Review => self.tree.is_none(),
                Kind::Planning | Kind::Integration => false,
            },
            "unexpected or invalid evidence tree",
        )?;
        require(
            !spec.criteria.is_empty()
                && self.observations.keys().eq(spec.criteria.iter())
                && self.observations.values().all(|result| {
                    !result.trim().is_empty()
                        && !result.trim().eq_ignore_ascii_case("n/a")
                        && !result.contains('\0')
                        && result.len() <= 4096
                }),
            "expected exactly one observation per assigned criterion",
        )?;
        if contract.output == OutputKind::Artifact {
            let digest = self
                .observations
                .values()
                .next()
                .ok_or("missing artifact digest")?;
            require(
                digest.strip_prefix("sha256:").is_some_and(|hash| {
                    hash.len() == 64
                        && hash
                            .bytes()
                            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
                }) && self.observations.values().all(|v| v == digest),
                "invalid captured artifact digest",
            )?;
        }
        Ok(())
    }
}

impl Snapshot {
    pub(super) fn proof_owner(&self, run: u64) -> Option<&Task> {
        let r = self.runs.get(&run)?;
        let i = self.issues.get(&r.issue)?;
        let t = i.tasks.get(&r.key)?;
        (i.revision == r.revision
            && t.last == Some(run)
            && r.quarantine.is_none()
            && r.deps.keys().eq(t.spec.deps.iter())
            && r.deps.iter().all(|(k, n)| {
                i.tasks
                    .get(k)
                    .is_some_and(|d| d.status == Status::Satisfied(*n))
            }))
        .then_some(t)
    }

    pub(super) fn record_proof(&mut self, run: u64, proof: TaskProof) -> Result<(), String> {
        let task = self
            .proof_owner(run)
            .ok_or("obsolete evidence assignment")?;
        require(
            task.status == Status::Assigned(run)
                && self.runs[&run].stopped.is_none()
                && !self.proofs.contains_key(&run),
            "evidence requires a current unreported assignment",
        )?;
        proof.validate(
            &task.spec,
            self.assigned_sources
                .get(&run)
                .ok_or("missing assigned source")?,
        )?;
        self.proofs.insert(run, proof);
        Ok(())
    }

    /// Proofs survive supersession for replay, but only a matching task
    /// generation and its current prerequisites may contribute acceptance.
    pub(super) fn checked_proof(&self, run: u64) -> Option<&TaskProof> {
        let task = self.proof_owner(run)?;
        if !matches!(task.status, Status::Checking(n) | Status::Integrating(n) | Status::Satisfied(n) if n == run)
        {
            return None;
        }
        let proof = self.proofs.get(&run)?;
        self.runs[&run].stopped?;
        proof
            .validate(&task.spec, self.assigned_sources.get(&run)?)
            .ok()?;
        Some(proof)
    }

    pub fn accepted_criteria(&self, issue: u64) -> Option<BTreeSet<String>> {
        let i = self.issues.get(&issue)?;
        let mut acceptance = BTreeSet::new();
        for (key, task) in &i.tasks {
            let Status::Satisfied(run) = task.status else {
                return None;
            };
            let r = self.runs.get(&run)?;
            if r.issue != issue || r.key != *key || r.revision != i.revision || r.stopped.is_none()
            {
                return None;
            }
            if task.spec.contract.is_none() {
                // Historical plans predate criterion receipts. This is the
                // original gate behavior for replay of those plans only.
                acceptance.extend(task.spec.criteria.iter().cloned());
            } else if task.spec.kind == Kind::Integration {
                self.proof_owner(run)?;
                if !task.spec.criteria.is_empty() || self.assigned_sources.get(&run)? != &i.head {
                    return None;
                }
            } else {
                acceptance.extend(self.checked_proof(run)?.observations.keys().cloned());
            }
        }
        (acceptance == i.intent.criteria).then_some(acceptance)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::{fixtures::*, github::tests::sha};

    fn typed(kind: Kind) -> Spec {
        let output = match kind {
            Kind::Code => OutputKind::Change,
            Kind::Integration => OutputKind::Integration,
            _ => OutputKind::Evidence,
        };
        Spec {
            kind,
            contract: Some(TaskContract {
                inputs: BTreeSet::new(),
                output,
                delivery: Destination::Integration,
            }),
            ..spec()
        }
    }

    fn proof() -> TaskProof {
        TaskProof {
            head: sha('b'),
            tree: Some(sha('c')),
            observations: BTreeMap::from([(
                "inclusive".into(),
                "A record at midnight is visible".into(),
            )]),
        }
    }

    #[test]
    fn only_concrete_observations_for_the_exact_assignment_are_accepted() {
        let mut spec = typed(Kind::Code);
        let mut p = proof();
        let head = sha('b');
        p.validate(&spec, &head).unwrap();
        assert!(p.validate(&spec, &sha('f')).is_err());
        spec.criteria.insert("exclusive".into());
        assert!(p.validate(&spec, &head).is_err());
        p.observations.insert("unknown".into(), "observed".into());
        assert!(p.validate(&spec, &head).is_err());
        let spec = typed(Kind::Code);
        assert!(p.validate(&spec, &head).is_err());
        for invalid in ["   ", "n/a", "N/A", "\0", &"x".repeat(4097)] {
            let mut p = proof();
            p.observations.insert("inclusive".into(), invalid.into());
            assert!(p.validate(&spec, &head).is_err());
        }
        for kind in [Kind::Check, Kind::Review] {
            let spec = typed(kind);
            let mut p = proof();
            assert!(p.validate(&spec, &head).is_err());
            p.tree = None;
            p.validate(&spec, &head).unwrap();
        }
        for kind in [Kind::Planning, Kind::Integration] {
            assert!(proof().validate(&typed(kind), &head).is_err());
        }
        for tree in [Some("tree".into()), None] {
            assert!(TaskProof { tree, ..proof() }
                .validate(&spec, &head)
                .is_err());
        }
        assert!(proof()
            .validate(&crate::factory::fixtures::spec(), &head)
            .is_err());
    }

    #[test]
    fn strict_wire_does_not_silently_replace_duplicate_criteria() {
        let wire = serde_json::to_string(&proof()).unwrap();
        let p: TaskProof = serde_json::from_str(&wire).unwrap();
        assert_eq!(p, proof());
        let dup = wire.replace("\"inclusive\":", "\"inclusive\":\"fail\",\"inclusive\":");
        assert!(serde_json::from_str::<TaskProof>(&dup).is_err());
        let unknown = wire.replacen('{', "{\"role\":\"owner\",", 1);
        assert!(serde_json::from_str::<TaskProof>(&unknown).is_err());
    }

    #[test]
    fn artifact_requires_valid_capture_digest() {
        let mut spec = typed(Kind::Check);
        let c = spec.contract.as_mut().unwrap();
        c.output = OutputKind::Artifact;
        c.delivery = Destination::Verified;
        let head = sha('c');
        let digest = "a".repeat(64);
        let p = TaskProof::for_artifact(&head, &spec, &digest);
        assert_eq!(p.observations["inclusive"], format!("sha256:{digest}"));
        p.validate(&spec, &head).unwrap();
        for bad in ["", "short", &"G".repeat(64)] {
            assert!(TaskProof::for_artifact(&head, &spec, bad)
                .validate(&spec, &head)
                .is_err());
        }
    }

    #[test]
    fn host_delivery_accepts_only_the_matching_worker_generation_and_issue_head() {
        let mut input = agree(1);
        if let Command::Agree { head, .. } = &mut input.command {
            *head = sha('b');
        }
        let mut s = decide(&Snapshot::default(), &input, &policy())
            .unwrap()
            .state;
        let apply = |s: &mut Snapshot, command| {
            *s = decide(
                s,
                &Envelope {
                    command,
                    actor: Actor::Provider,
                    ..agree(1)
                },
                &policy(),
            )
            .unwrap()
            .state;
        };
        let report = |s: &mut Snapshot, run, report| apply(s, Command::Observe { run, report });
        let receive = |s: &mut Snapshot, result| {
            let key = s.pending.keys().next().unwrap().clone();
            apply(s, Command::Receipt { key, result });
        };
        let delivery = Spec {
            key: "deliver".into(),
            paths: BTreeSet::new(),
            criteria: BTreeSet::new(),
            deps: BTreeSet::from(["a".into()]),
            ..typed(Kind::Integration)
        };
        let p = Plan {
            tasks: vec![typed(Kind::Code), delivery],
            ..plan()
        };
        report(&mut s, 1, Report::Plan(p));
        assert!(decide(
            &s,
            &Envelope {
                command: Command::Observe {
                    run: 2,
                    report: Report::Submitted
                },
                actor: Actor::Provider,
                ..agree(1)
            },
            &policy()
        )
        .is_err());
        report(&mut s, 2, Report::Proven(proof()));
        receive(
            &mut s,
            Receipt::Verified {
                candidate: Some(sha('d')),
            },
        );
        receive(&mut s, Receipt::Published(sha('d')));
        report(&mut s, 3, Report::Submitted);
        receive(&mut s, Receipt::Verified { candidate: None });
        assert_eq!(s.accepted_criteria(1), Some(intent().criteria));
        let mut replaced = s.clone();
        replaced
            .issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("a")
            .unwrap()
            .status = Status::Waiting;
        assert!(replaced.checked_proof(2).is_none());
        let mut wrong = s.clone();
        wrong.runs.get_mut(&3).unwrap().deps.insert("a".into(), 1);
        assert!(wrong.accepted_criteria(1).is_none());
        s.issues.get_mut(&1).unwrap().head = sha('f');
        assert!(s.accepted_criteria(1).is_none());
    }

    #[test]
    fn only_the_current_generation_can_supply_gate_evidence() {
        let mut s = github::tests::check();
        s.issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("a")
            .unwrap()
            .spec = typed(Kind::Code);
        let task = s.issues.get_mut(&1).unwrap().tasks.get_mut("a").unwrap();
        task.status = Status::Assigned(2);
        let r = s.runs.get_mut(&2).unwrap();
        r.stopped = None;
        r.phase = RunPhase::Running;
        assert!(s.record_proof(3, proof()).is_err());
        assert!(s.record_proof(2, proof()).is_err());
        s.assigned_sources.insert(2, sha('b'));
        s.record_proof(2, proof()).unwrap();
        assert!(s.record_proof(2, proof()).is_err());
        assert!(s.accepted_criteria(1).is_none());
        let task = s.issues.get_mut(&1).unwrap().tasks.get_mut("a").unwrap();
        task.status = Status::Satisfied(2);
        s.runs.get_mut(&2).unwrap().stopped = Some(2);
        assert_eq!(s.checked_proof(2), Some(&proof()));
        assert_eq!(s.accepted_criteria(1), Some(intent().criteria));
        let mut changed = s.clone();
        changed.runs.get_mut(&2).unwrap().revision += 1;
        assert!(changed.checked_proof(2).is_none());
        let mut changed = s.clone();
        changed
            .runs
            .get_mut(&2)
            .unwrap()
            .deps
            .insert("extra".into(), 1);
        assert!(changed.accepted_criteria(1).is_none());
        let mut changed = s.clone();
        changed
            .issues
            .get_mut(&1)
            .unwrap()
            .intent
            .criteria
            .insert("unproven".into());
        assert!(changed.accepted_criteria(1).is_none());
        let mut changed = s.clone();
        changed
            .issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("a")
            .unwrap()
            .spec
            .kind = Kind::Integration;
        assert!(changed.accepted_criteria(1).is_none());
        s.proofs.clear();
        assert!(s.accepted_criteria(1).is_none());
        assert!(s.record_proof(2, proof()).is_err());
    }
}
