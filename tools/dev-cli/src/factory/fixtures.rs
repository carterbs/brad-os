use super::*;

pub fn spec() -> Spec {
    Spec {
        contract: None,
        key: "a".into(),
        kind: Kind::Code,
        objective: "Add filter".into(),
        evidence: "Date boundary tests".into(),
        deps: BTreeSet::new(),
        resources: BTreeSet::new(),
        model: Model::Luna,
        effort: "medium".into(),
        rationale: "Focused feature".into(),
        runners: vec!["local".into()],
        paths: BTreeSet::from(["src".into()]),
        criteria: BTreeSet::from(["inclusive".into()]),
        review: None,
    }
}

pub fn policy() -> Policy {
    Policy {
        project: "demo".into(),
        limit: 5,
        aging: 60,
        runners: BTreeMap::from([(
            "local".into(),
            Runner {
                limit: 5,
                models: BTreeSet::from([Model::Luna, Model::Sol, Model::Astra]),
                efforts: BTreeSet::from(["medium".into()]),
                resume: true,
            },
        )]),
        paths: BTreeSet::from(["src".into()]),
        resources: BTreeSet::from(["simulator".into()]),
        planner: Spec {
            key: "plan".into(),
            kind: Kind::Planning,
            model: Model::Sol,
            criteria: BTreeSet::new(),
            objective: "Plan the issue".into(),
            evidence: "Validated graph".into(),
            rationale: "Cross-component planning".into(),
            ..spec()
        },
        release_count: 2,
        idle: 30,
        checks: BTreeSet::from(["ci".into()]),
        repair_limit: 2,
    }
}

pub fn intent() -> Intent {
    Intent {
        artifact: None,
        outcome: "Filter history by date".into(),
        constraints: "Local only".into(),
        criteria: spec().criteria,
    }
}

pub fn agree(id: u32) -> Envelope {
    let intent = intent();
    Envelope {
        source: "dot".into(),
        id: format!("agree-{id}"),
        actor: Actor::Dot,
        expected: None,
        at: 0,
        schema: 1,
        command: Command::Agree {
            routing: Default::default(),
            issue: id.into(),
            digest: hash(&intent),
            intent,
            decision: format!("decision-{id}"),
            priority: 1,
            head: "main".into(),
            proposal: None,
        },
    }
}

pub fn plan() -> Plan {
    Plan {
        project: policy().project,
        digest: hash(&intent()),
        tasks: vec![spec()],
    }
}
