//! Cross-issue inputs are typed references to a producer's accepted plan.
//! A consuming assignment freezes an immutable receipt before any launch.
//! Subsequent attempts read the receipt even when the producer has moved on.
use super::*;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ResolvedInput {
    pub input: ExternalInput,
    pub head: String,
    pub run: u64,
    pub merge: Option<String>,
    pub proof: Option<TaskProof>,
}

impl Snapshot {
    /// Walk backwards from the consumer. Every issue that still needs its
    /// delivery would introduce a cycle, even through another issue's tasks.
    /// Historical receipts no longer wait for a mutable producer.
    pub(crate) fn available_inputs(&self, id: u64) -> Vec<ExternalInput> {
        let mut dependents = BTreeMap::<u64, Vec<u64>>::new();
        for (&consumer, issue) in &self.issues {
            for task in issue.tasks.values() {
                if task
                    .last
                    .is_some_and(|n| self.consumed_inputs.contains_key(&n))
                {
                    continue;
                }
                if let Some(c) = &task.spec.contract {
                    for edge in &c.inputs {
                        dependents.entry(edge.issue).or_default().push(consumer);
                    }
                }
            }
        }
        let mut excluded = BTreeSet::new();
        let mut pending = vec![id];
        while let Some(consumer) = pending.pop() {
            if excluded.insert(consumer) {
                pending.extend(dependents.remove(&consumer).unwrap_or_default());
            }
        }
        let mut available = Vec::new();
        for (&issue, source) in &self.issues {
            if excluded.contains(&issue)
                || source.graph.is_none()
                || matches!(
                    source.phase,
                    Phase::Cancelled | Phase::Cancelling | Phase::Planning
                )
            {
                continue;
            }
            for (key, task) in &source.tasks {
                if let Some(c) = &task.spec.contract {
                    available.push(ExternalInput {
                        issue,
                        revision: source.revision,
                        task: key.clone(),
                        output: c.output,
                    });
                }
            }
        }
        available
    }

    pub(super) fn validate_inputs(&self, id: u64, plan: &Plan) -> Result<(), String> {
        let mut edges = plan
            .tasks
            .iter()
            .filter_map(|t| t.contract.as_ref())
            .flat_map(|c| &c.inputs)
            .peekable();
        if self.issues.get(&id).is_some_and(|i| i.pr.is_some())
            && plan
                .tasks
                .iter()
                .filter_map(|t| t.contract.as_ref())
                .any(|c| {
                    c.delivery == Destination::Verified
                        || c.inputs.iter().any(|edge| {
                            matches!(edge.output, OutputKind::Change | OutputKind::Integration)
                        })
                })
        {
            return Err("existing PR requires integration delivery on its current source; reconcile the PR before changing its base".into());
        }
        if edges.peek().is_some() {
            let available: BTreeSet<_> = self.available_inputs(id).into_iter().collect();
            if let Some(edge) = edges.find(|e| !available.contains(*e)) {
                return Err(format!(
                    "unknown, stale or cyclic input {}@{} task {}",
                    edge.issue, edge.revision, edge.task
                ));
            }
        }
        Ok(())
    }

    pub(super) fn delivered_input(&self, id: u64, input: &ExternalInput) -> Option<ResolvedInput> {
        let i = self.issues.get(&input.issue)?;
        let task = i.tasks.get(&input.task)?;
        let contract = task.spec.contract.as_ref()?;
        let Status::Satisfied(run) = task.status else {
            return None;
        };
        let r = self.runs.get(&run)?;
        if input.issue == id
            || self.paused.contains(&input.issue)
            || i.graph.is_none()
            || input.revision != i.revision
            || input.output != contract.output
            || task.last != Some(run)
            || r.issue != input.issue
            || r.key != input.task
            || r.revision != input.revision
            || r.stopped.is_none()
            || r.quarantine.is_some()
            || self.attention.contains(&run)
        {
            return None;
        }
        let merge = match (&i.phase, contract.delivery) {
            (Phase::Verified, Destination::Verified) if i.pr.is_none() => None,
            (Phase::Merged(sha), Destination::Integration)
                if i.pr.is_some() && github::valid_sha(sha) =>
            {
                Some(sha.clone())
            }
            _ => return None,
        };
        // Integration is a host operation backed by the protected merge.
        // Private artifact proofs contain only the verified content digest.
        let proof = match input.output {
            OutputKind::Integration => None,
            _ => Some(self.checked_proof(run)?.clone()),
        };
        Some(ResolvedInput {
            input: input.clone(),
            head: i.head.clone(),
            run,
            merge,
            proof,
        })
    }

    /// Resolve all inputs or none. Never mix generations on a retry.
    pub(crate) fn resolved_inputs(&self, id: u64, spec: &Spec) -> Option<Vec<ResolvedInput>> {
        let Some(contract) = spec.contract.as_ref().filter(|c| !c.inputs.is_empty()) else {
            return Some(Vec::new());
        };
        if let Some(i) = self.issues.get(&id) {
            if let Some(last) = i.tasks.get(&spec.key).and_then(|task| task.last) {
                let r = self.runs.get(&last)?;
                let receipts = self.consumed_inputs.get(&last)?;
                return (r.revision == i.revision
                    && r.issue == id
                    && r.key == spec.key
                    && receipts
                        .iter()
                        .map(|receipt| &receipt.input)
                        .eq(&contract.inputs))
                .then(|| receipts.clone());
            }
        }
        contract
            .inputs
            .iter()
            .map(|input| self.delivered_input(id, input))
            .collect()
    }

    /// Establish the common source before starting the first task. A pending
    /// evidence-only edge does not need a base transition and gates only its task.
    pub(crate) fn external_merges(&self, id: u64) -> Option<BTreeSet<String>> {
        self.issues
            .get(&id)?
            .tasks
            .values()
            .filter_map(|t| t.spec.contract.as_ref())
            .flat_map(|c| &c.inputs)
            .filter(|edge| matches!(edge.output, OutputKind::Change | OutputKind::Integration))
            .map(|edge| self.delivered_input(id, edge)?.merge)
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::{super::fixtures::*, *};

    fn external(issue: u64, output: OutputKind) -> ExternalInput {
        ExternalInput {
            issue,
            revision: 1,
            task: "a".into(),
            output,
        }
    }

    fn consumer(inputs: impl IntoIterator<Item = ExternalInput>) -> Spec {
        Spec {
            kind: Kind::Check,
            paths: BTreeSet::new(),
            contract: Some(TaskContract {
                inputs: inputs.into_iter().collect(),
                output: OutputKind::Evidence,
                delivery: Destination::Verified,
            }),
            ..spec()
        }
    }

    fn provider(s: &mut Snapshot, command: Command) {
        let e = Envelope {
            source: "runtime".into(),
            actor: Actor::Provider,
            command,
            ..agree(1)
        };
        *s = decide(s, &e, &policy()).unwrap().state;
    }

    fn start(s: &mut Snapshot, id: u32, spec: Spec) {
        let mut a = agree(id);
        if let Command::Agree { head, .. } = &mut a.command {
            *head = "a".repeat(40);
        }
        *s = decide(s, &a, &policy()).unwrap().state;
        let run = s.issues[&u64::from(id)].tasks["plan"].last.unwrap();
        let graph = Plan {
            tasks: vec![spec],
            ..plan()
        };
        provider(
            s,
            Command::Observe {
                run,
                report: Report::Plan(graph),
            },
        );
    }

    fn submitted() -> Snapshot {
        let mut s = Snapshot::default();
        start(&mut s, 1, consumer([]));
        start(&mut s, 2, consumer([external(1, OutputKind::Evidence)]));
        assert_eq!(s.issues[&2].tasks["a"].status, Status::Waiting);
        assert_eq!(s.claims().len(), 1);
        provider(
            &mut s,
            Command::Observe {
                run: 2,
                report: Report::Proven(TaskProof {
                    head: "a".repeat(40),
                    tree: None,
                    observations: BTreeMap::from([(
                        "inclusive".into(),
                        "Both endpoints included".into(),
                    )]),
                }),
            },
        );
        assert_eq!(s.issues[&2].tasks["a"].status, Status::Waiting);
        s
    }

    fn delivered() -> Snapshot {
        let mut s = submitted();
        let key = s
            .pending
            .iter()
            .find(|(_, e)| matches!(e, Effect::Check { run: 2, .. }))
            .unwrap()
            .0
            .clone();
        provider(
            &mut s,
            Command::Receipt {
                key,
                result: Receipt::Verified { candidate: None },
            },
        );
        s
    }

    #[test]
    fn held_producer_waits_then_wakes_without_changing_the_graph() {
        let mut s = delivered();
        let cmd = |version, command| Envelope {
            command,
            expected: Some(version),
            ..agree(1)
        };
        s = decide(
            &s,
            &cmd(
                s.version,
                Command::Hold {
                    issue: 1,
                    reason: "review evidence".into(),
                },
            ),
            &policy(),
        )
        .unwrap()
        .state;
        start(&mut s, 3, consumer([external(1, OutputKind::Evidence)]));
        assert_eq!(s.issues[&3].tasks["a"].status, Status::Waiting);
        s = decide(
            &s,
            &cmd(
                s.version,
                Command::Resolve {
                    issue: 1,
                    key: None,
                    reason: "release".into(),
                },
            ),
            &policy(),
        )
        .unwrap()
        .state;
        assert!(matches!(
            s.issues[&3].tasks["a"].status,
            Status::Assigned(_)
        ));
        s.issues.get_mut(&3).unwrap().pr = Some("9".into());
        let mut job = consumer([external(1, OutputKind::Change)]);
        job.contract.as_mut().unwrap().delivery = Destination::Integration;
        assert!(s
            .validate_inputs(
                3,
                &Plan {
                    tasks: vec![job],
                    ..plan()
                }
            )
            .unwrap_err()
            .contains("existing PR"));
    }

    #[test]
    fn verified_receipt_wakes_consumer_and_survives_restart_and_revision() {
        let s = delivered();
        assert_eq!(s.issues[&1].phase, Phase::Verified);
        let spec = s.issues[&2].tasks["a"].spec.clone();
        assert_eq!(s.issues[&2].tasks["a"].status, Status::Assigned(4));
        let receipt = s.resolved_inputs(2, &spec).unwrap();
        assert_eq!(receipt, s.consumed_inputs[&4]);
        assert_eq!(receipt[0].run, 2);
        assert_eq!(receipt[0].head, "a".repeat(40));
        assert_eq!(
            receipt[0].proof.as_ref().unwrap().observations["inclusive"],
            "Both endpoints included"
        );
        let mut s: Snapshot = serde_json::from_slice(&serde_json::to_vec(&s).unwrap()).unwrap();
        s.issues.get_mut(&1).unwrap().revision += 1;
        assert_eq!(s.resolved_inputs(2, &spec), Some(receipt.clone()));
        assert!(s.resolved_inputs(3, &spec).is_none());
        provider(
            &mut s,
            Command::Observe {
                run: 4,
                report: Report::Transient,
            },
        );
        s.now += 60;
        provider(&mut s, Command::Tick);
        assert_eq!(s.consumed_inputs[&5], receipt);
        s.consumed_inputs.get_mut(&5).unwrap()[0].input.issue = 8;
        assert!(s.resolved_inputs(2, &spec).is_none());
    }

    #[test]
    fn reject_missing_legacy_stale_self_and_transitive_cycle_edges() {
        let mut s = submitted();
        let edge = external(1, OutputKind::Evidence);
        assert_eq!(s.available_inputs(2), vec![edge.clone()]);
        let validate = |s: &Snapshot, id, input| {
            s.validate_inputs(
                id,
                &Plan {
                    tasks: vec![consumer([input])],
                    ..plan()
                },
            )
        };
        assert!(validate(&s, 2, edge.clone()).is_ok());
        assert!(validate(&s, 1, edge.clone()).is_err());
        assert!(validate(&s, 3, external(9, OutputKind::Evidence)).is_err());
        assert!(validate(&s, 3, external(1, OutputKind::Artifact)).is_err());
        assert!(validate(
            &s,
            3,
            ExternalInput {
                revision: 2,
                ..edge.clone()
            }
        )
        .is_err());
        assert!(validate(
            &s,
            3,
            ExternalInput {
                task: "b".into(),
                ..edge.clone()
            }
        )
        .is_err());
        start(&mut s, 3, consumer([external(2, OutputKind::Evidence)]));
        assert!(validate(&s, 1, external(3, OutputKind::Evidence)).is_err());
        s.get(1).unwrap().tasks.get_mut("a").unwrap().spec.contract = None;
        assert!(validate(&s, 2, edge).is_err());
        assert_eq!(s.resolved_inputs(1, &spec()), Some(Vec::new()));
    }

    #[test]
    fn new_consumers_cannot_use_held_cancelled_quarantined_or_incomplete_receipts() {
        let s = delivered();
        let spec = consumer([external(1, OutputKind::Evidence)]);
        let closed = |s: &Snapshot| assert!(s.resolved_inputs(3, &spec).is_none());
        for phase in [
            Phase::Active,
            Phase::Cancelled,
            Phase::Cancelling,
            Phase::Planning,
            Phase::Blocked("resolve".into()),
            Phase::Merged("bad".into()),
        ] {
            let mut candidate = s.clone();
            candidate.get(1).unwrap().phase = phase;
            closed(&candidate);
        }
        for corrupt in [
            |s: &mut Snapshot| {
                s.paused.insert(1);
            },
            |s: &mut Snapshot| {
                s.attention.insert(2);
            },
            |s: &mut Snapshot| {
                s.proofs.remove(&2);
            },
            |s: &mut Snapshot| {
                s.runs.get_mut(&2).unwrap().quarantine = Some("missing".into());
            },
            |s: &mut Snapshot| {
                s.runs.get_mut(&2).unwrap().revision = 3;
            },
            |s: &mut Snapshot| {
                s.get(1).unwrap().graph = None;
            },
            |s: &mut Snapshot| {
                s.get(1).unwrap().tasks.get_mut("a").unwrap().last = Some(1);
            },
        ] {
            let mut candidate = s.clone();
            corrupt(&mut candidate);
            closed(&candidate);
        }
    }

    #[test]
    fn merge_requirements_exclude_evidence_and_wait_for_protected_delivery() {
        let mut s = delivered();
        assert_eq!(s.external_merges(2), Some(BTreeSet::new()));
        let input = external(1, OutputKind::Integration);
        let spec = consumer([input.clone(), external(9, OutputKind::Evidence)]);
        let task = s.get(2).unwrap().tasks.get_mut("a").unwrap();
        task.last = None;
        task.spec = spec.clone();
        let source = s.get(1).unwrap();
        let task = source.tasks.get_mut("a").unwrap();
        task.spec.kind = Kind::Integration;
        let contract = task.spec.contract.as_mut().unwrap();
        contract.output = OutputKind::Integration;
        contract.delivery = Destination::Integration;
        source.phase = Phase::Merging;
        assert_eq!(s.external_merges(2), None);
        let sha = "e".repeat(40);
        let source = s.get(1).unwrap();
        source.phase = Phase::Merged(sha.clone());
        source.pr = Some("54".into());
        assert_eq!(s.external_merges(2), Some(BTreeSet::from([sha.clone()])));
        assert!(s.resolved_inputs(2, &spec).is_none());
        let found = s.resolved_inputs(3, &consumer([input])).unwrap();
        assert_eq!(found[0].merge.as_ref(), Some(&sha));
        assert!(found[0].proof.is_none());
    }

    fn apply(db: &mut store::Store, command: Command) -> Snapshot {
        let expected = db.snapshot().unwrap().version;
        db.apply(&Envelope {
            source: "provider".into(),
            actor: Actor::Provider,
            command,
            id: format!("event-{expected}"),
            expected: Some(expected),
            ..agree(1)
        })
        .unwrap()
        .state
    }

    fn observe(db: &mut store::Store, issue: u64, kind: Kind, report: Report) -> u64 {
        let (_, effect) = db.claim().unwrap().unwrap();
        let Effect::Launch {
            run,
            issue: actual,
            spec,
            ..
        } = effect
        else {
            panic!("expected a launch, got {effect:?}");
        };
        assert_eq!((actual, spec.kind), (issue, kind));
        apply(db, Command::Observe { run, report });
        run
    }

    fn receipt(db: &mut store::Store, result: Receipt) -> Snapshot {
        let (key, _) = db.claim().unwrap().unwrap();
        apply(db, Command::Receipt { key, result })
    }

    #[test]
    fn durable_merge_wakes_waiting_consumer_only_after_a_matching_inclusion() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("deps.db");
        let mut db = store::Store::open(&path, policy()).unwrap();
        let head = "a".repeat(40);
        let tip = "b".repeat(40);
        let merge = "c".repeat(40);
        for id in [1, 2] {
            let mut request = agree(id);
            if let Command::Agree { head: h, .. } = &mut request.command {
                *h = head.clone();
            }
            db.apply(&request).unwrap();
        }
        let change = Spec {
            contract: Some(TaskContract {
                inputs: BTreeSet::new(),
                output: OutputKind::Change,
                delivery: Destination::Integration,
            }),
            ..spec()
        };
        let delivery = Spec {
            key: "deliver".into(),
            kind: Kind::Integration,
            paths: BTreeSet::new(),
            deps: BTreeSet::from(["a".into()]),
            criteria: BTreeSet::new(),
            contract: Some(TaskContract {
                inputs: BTreeSet::new(),
                output: OutputKind::Integration,
                delivery: Destination::Integration,
            }),
            ..spec()
        };
        let outputs = [
            external(1, OutputKind::Change),
            ExternalInput {
                task: "deliver".into(),
                ..external(1, OutputKind::Integration)
            },
        ];
        observe(
            &mut db,
            1,
            Kind::Planning,
            Report::Plan(Plan {
                tasks: vec![change, delivery],
                ..plan()
            }),
        );
        observe(
            &mut db,
            2,
            Kind::Planning,
            Report::Plan(Plan {
                tasks: vec![consumer(outputs)],
                ..plan()
            }),
        );
        assert_eq!(db.snapshot().unwrap().claims().len(), 1);

        // Restart with an unsent producer launch and a waiting consumer.
        drop(db);
        let mut db = store::Store::open_existing(&path, policy()).unwrap();
        let resumed = apply(&mut db, Command::Recover);
        assert_eq!(resumed.issues[&2].tasks["a"].status, Status::Waiting);
        assert!(resumed.ready_to_bind(2).is_none());
        let writer = observe(
            &mut db,
            1,
            Kind::Code,
            Report::Proven(TaskProof {
                head: head.clone(),
                tree: Some("d".repeat(40)),
                observations: BTreeMap::from([(
                    "inclusive".into(),
                    "Verified both endpoints".into(),
                )]),
            }),
        );
        receipt(
            &mut db,
            Receipt::Verified {
                candidate: Some(tip.clone()),
            },
        );
        receipt(&mut db, Receipt::Published(tip.clone()));
        let integration = observe(&mut db, 1, Kind::Integration, Report::Submitted);
        receipt(&mut db, Receipt::Verified { candidate: None });
        receipt(&mut db, Receipt::PullRequest("71".into()));
        let merging = receipt(
            &mut db,
            Receipt::Evidence {
                base: head.clone(),
                checks: policy().checks,
                acceptance: intent().criteria,
                protected: true,
                verified_tasks: BTreeMap::from([
                    ("a".into(), writer),
                    ("deliver".into(), integration),
                ]),
            },
        );
        assert!(merging.ready_to_bind(2).is_none());
        let merged = receipt(&mut db, Receipt::Merged(merge.clone()));
        assert!(merged.claims().is_empty());
        let merges = merged.ready_to_bind(2).unwrap();
        assert_eq!(merges, BTreeSet::from([merge.clone()]));
        let base = "e".repeat(40);
        let bind = |merges| Command::BindInputs {
            issue: 2,
            revision: 1,
            head: head.clone(),
            base: base.clone(),
            merges,
        };
        // The delivery receipt cannot be replaced by an arbitrary branch tip.
        assert!(db
            .apply(&Envelope {
                actor: Actor::Provider,
                source: "provider".into(),
                id: "wrong-merge".into(),
                command: bind(BTreeSet::from([tip.clone()])),
                expected: Some(merged.version),
                ..agree(1)
            })
            .is_err());
        assert_eq!(db.snapshot().unwrap(), merged);
        let bound = apply(&mut db, bind(merges));
        let Status::Assigned(run) = bound.issues[&2].tasks["a"].status else {
            panic!("missing dependent assignment")
        };
        assert_eq!(bound.assigned_sources[&run], base);
        let rows = &bound.consumed_inputs[&run];
        assert_eq!(rows.len(), 2);
        assert_eq!((rows[0].run, rows[1].run), (writer, integration));
        assert!(rows
            .iter()
            .all(|r| r.merge.as_ref() == Some(&merge) && r.head == tip));
        assert_eq!(rows[0].proof.as_ref(), bound.proofs.get(&writer));
        assert_eq!(rows[1].proof, None);
        db.verify_replay().unwrap();
        drop(db);
        assert_eq!(
            store::Store::open_existing(&path, policy())
                .unwrap()
                .snapshot()
                .unwrap(),
            bound
        );
    }
}
