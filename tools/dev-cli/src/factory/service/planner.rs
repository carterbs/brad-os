//! The model proposes work, never a runnable identity or an authority.
use super::*;

pub(super) fn schema() -> Value {
    let list = json!({"type":"array","items":{"type":"string"}});
    let mut schema = codex::output_schema();
    schema["required"] = json!(["outcome", "reason", "tasks"]);
    schema["properties"]["tasks"] = json!({"type":"array","items":{
    "type":"object","additionalProperties":false,
    "required":["key","kind","objective","evidence","deps","paths","criteria","review"],
    "properties":{"key":{"type":"string"},"kind":{"type":"string","enum":["Code","Check","Review","Integration"]},
    "objective":{"type":"string"},"evidence":{"type":"string"},"deps":list,"paths":list,"criteria":list,
    "review":{"type":["string","null"]}}
    }});
    schema
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Proposal {
    outcome: String,
    reason: String,
    tasks: Vec<Job>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Job {
    key: String,
    kind: Kind,
    objective: String,
    evidence: String,
    deps: BTreeSet<String>,
    paths: BTreeSet<String>,
    criteria: BTreeSet<String>,
    review: Option<String>,
}

pub(super) fn resolve(text: &str, agents: &Agents, issue: &Issue, policy: &Policy) -> Report {
    if !text.trim_start().starts_with('{') {
        return Report::Unknown;
    }
    let Ok(proposal) = serde_json::from_str::<Proposal>(text) else {
        return Report::Unknown;
    };
    let result = json!({"outcome":proposal.outcome,"reason":proposal.reason});
    match codex::snapshot::answer(&result.to_string()) {
        Signal::Submitted => {}
        Signal::Blocked(_) if proposal.tasks.is_empty() => {
            return Report::Blocked("Planner requires intervention".into())
        }
        _ => return Report::Unknown,
    }
    let jobs = proposal.tasks;
    if issue.intent.artifact.is_some()
        && !matches!(jobs.as_slice(),[j] if j.kind==Kind::Check && j.paths.is_empty() && j.criteria==issue.intent.criteria)
    {
        return Report::Blocked(
            "artifact plan requires one read-only Check covering all criteria".into(),
        );
    }
    let code = jobs.iter().any(|j| j.kind == Kind::Code);
    let mut integration = jobs.iter().filter(|j| j.kind == Kind::Integration);
    let keys = jobs
        .iter()
        .filter(|j| j.kind != Kind::Integration)
        .map(|j| j.key.clone())
        .collect::<BTreeSet<_>>();
    if jobs.len() > 128
        || jobs.iter().any(|j| j.kind == Kind::Planning)
        || match integration.next() {
            Some(last) => !code || last.deps != keys || integration.next().is_some(),
            None => code,
        }
    {
        return Report::Blocked("Invalid plan size or integration dependencies".into());
    }
    let tasks = jobs
        .into_iter()
        .map(|j| {
            let role = Role::for_kind(j.kind);
            let live_code = j.kind == Kind::Code && policy.project == "brados-live";
            let instructions = |text: String| {
                if live_code {
                    qa_route::route(&text)
                } else {
                    text
                }
            };
            let agent = &agents.roles[&role];
            Spec {
                key: j.key,
                kind: j.kind,
                objective: instructions(j.objective),
                evidence: instructions(j.evidence),
                deps: j.deps,
                resources: BTreeSet::new(),
                model: agent.tier,
                effort: agent.effort.clone(),
                rationale: if live_code {
                    super::super::github::WORKER_QA.into()
                } else {
                    format!("Configured {role:?}")
                },
                runners: vec!["local".into()],
                paths: j.paths,
                criteria: j.criteria.into_iter().map(instructions).collect(),
                review: j.review,
            }
        })
        .collect();
    Report::Plan(Plan {
        project: policy.project.clone(),
        digest: issue.digest.clone(),
        tasks,
    })
}

pub(super) fn evidence_schema() -> Value {
    let mut schema = codex::output_schema();
    schema["required"] = json!(["outcome", "reason", "head", "evidence"]);
    schema["properties"]["head"] =
        json!({"type":"string","description":"Copy the exact assigned head."});
    schema["properties"]["evidence"] = json!({"type":"string","description":"For submission report a concrete result, without sensitive details. Empty if blocked."});
    schema
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Evidence {
    outcome: String,
    reason: String,
    head: String,
    evidence: String,
}

pub(super) fn evidence(text: &str, head: &str) -> Signal {
    if let Ok(e) = serde_json::from_str::<Evidence>(text) {
        if text.trim_start().starts_with('{')
            && e.head == head
            && e.evidence.len() <= 4096
            && (if e.outcome == "submitted" {
                !e.evidence.trim().is_empty()
            } else {
                e.evidence.is_empty()
            })
        {
            return codex::snapshot::answer(
                &json!({"outcome":e.outcome,"reason":e.reason}).to_string(),
            );
        }
    }
    Signal::Uncertain("invalid or obsolete assignment evidence")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::{agents::Agent, fixtures};

    fn job(key: &str, kind: &str, deps: &[&str]) -> Value {
        json!({"key":key,"kind":kind,"deps":deps,"paths":["src"],"criteria":["inclusive"],
            "objective":"Filter by date","evidence":"Date boundary tests","review":null})
    }

    fn proposal(tasks: Vec<Value>) -> Value {
        json!({"outcome":"submitted","reason":"","tasks":tasks})
    }

    fn read(text: &str) -> Report {
        read_as(text, None)
    }
    fn read_as(text: &str, format: Option<ArtifactFormat>) -> Report {
        read_project(text, format, fixtures::policy())
    }
    fn read_project(text: &str, format: Option<ArtifactFormat>, policy: Policy) -> Report {
        let roles = [
            (Role::Worker, Model::Luna),
            (Role::Inspector, Model::Sol),
            (Role::Integrator, Model::Astra),
        ]
        .into_iter()
        .map(|(role, tier)| {
            (
                role,
                Agent {
                    model: "configured".into(),
                    tier,
                    effort: "medium".into(),
                    prompt: "Test".into(),
                },
            )
        })
        .collect();
        let agents = Agents {
            roles,
            repo: "org/repo".into(),
            base: "main".into(),
            endpoint: String::new(),
            digest: "pinned".into(),
        };
        let state = decide(&Snapshot::default(), &fixtures::agree(1), &policy)
            .unwrap()
            .state;
        let mut issue = state.issues[&1].clone();
        issue.intent.artifact = format;
        issue.digest = hash(&issue.intent);
        resolve(text, &agents, &issue, &policy)
    }

    #[test]
    fn live_code_plans_store_vm_routing_without_altering_reviews() {
        let mut policy = fixtures::policy();
        policy.project = "brados-live".into();
        let mut code = job("app", "Code", &[]);
        let original="Preserve the candidate and return DOT: MAC_QA with its tree. Ask the foreman to open Profile.";
        code["evidence"] = json!(original);
        let mut inspect = job("audit", "Review", &["app"]);
        inspect["review"] = json!("app");
        inspect["evidence"] = json!(original);
        let text = proposal(vec![
            code,
            inspect,
            job("ship", "Integration", &["app", "audit"]),
        ])
        .to_string();
        let Report::Plan(plan) = read_project(&text, None, policy) else {
            panic!("missing plan")
        };
        assert_eq!(plan.tasks[0].rationale, github::WORKER_QA);
        assert!(plan.tasks[0].evidence.contains("assigned VM, open Profile"));
        assert!(!plan.tasks[0].evidence.contains("MAC_QA"));
        assert_eq!(plan.tasks[1].evidence, original);
        let Report::Plan(old) = read(&text) else {
            panic!("missing original")
        };
        assert_eq!(old.tasks[0].evidence, original);
    }

    #[test]
    fn artifact_planner_rejects_repository_work() {
        let mut check = job("mockup", "Check", &[]);
        let parse = |j| read_as(&proposal(vec![j]).to_string(), Some(ArtifactFormat::Html));
        assert!(matches!(parse(check.clone()), Report::Blocked(_)));
        check["paths"] = json!([]);
        assert!(matches!(parse(check.clone()), Report::Plan(_)));
        check["kind"] = json!("Code");
        assert!(matches!(parse(check), Report::Blocked(_)));
    }
    #[test]
    fn trusted_roles_and_agreement_bind_the_resolved_plan() {
        let mut review = job("inspect", "Review", &["implement"]);
        review["review"] = json!("implement");
        let tasks = vec![
            job("implement", "Code", &[]),
            review,
            job("ship", "Integration", &["implement", "inspect"]),
        ];
        let Report::Plan(plan) = read(&proposal(tasks).to_string()) else {
            panic!("expected a complete proposal")
        };
        plan.validate(&fixtures::policy(), &fixtures::intent())
            .unwrap();
        assert_eq!(
            plan.tasks.iter().map(|t| t.model).collect::<Vec<_>>(),
            [Model::Luna, Model::Sol, Model::Astra]
        );
        assert!(plan
            .tasks
            .iter()
            .all(|t| t.runners == ["local"] && t.effort == "medium"));
        assert_eq!(plan.tasks[1].review.as_deref(), Some("implement"));
        let mut policy = fixtures::policy();
        policy
            .runners
            .get_mut("local")
            .unwrap()
            .models
            .remove(&Model::Astra);
        assert!(plan.validate(&policy, &fixtures::intent()).is_err());
        assert!(matches!(
            read(&proposal(vec![job("test", "Check", &[])]).to_string()),
            Report::Plan(_)
        ));
    }

    #[test]
    fn malformed_or_privileged_model_output_cannot_assign_work() {
        for text in [
            "{",
            r#"["submitted","",[]]"#,
            r#"{"outcome":"blocked","reason":"","tasks":[]}"#,
        ] {
            assert_eq!(read(text), Report::Unknown);
        }
        assert!(matches!(
            read(r#"{"outcome":"blocked","reason":"needs context","tasks":[]}"#),
            Report::Blocked(_)
        ));
        for field in ["model", "runner", "effort", "role", "session"] {
            let mut task = job("test", "Check", &[]);
            task[field] = json!("override");
            assert_eq!(read(&proposal(vec![task]).to_string()), Report::Unknown);
        }
        let mut mixed = proposal(vec![job("test", "Check", &[])]);
        mixed["outcome"] = json!("blocked");
        mixed["reason"] = json!("needs context");
        assert_eq!(read(&mixed.to_string()), Report::Unknown);
    }

    #[test]
    fn code_requires_exactly_one_integration_covering_every_other_key() {
        let code = job("code", "Code", &[]);
        let integration = job("ship", "Integration", &["code"]);
        for tasks in [
            vec![code.clone()],
            vec![integration.clone()],
            vec![
                code.clone(),
                job("check", "Check", &[]),
                integration.clone(),
            ],
            vec![code, integration, job("ship2", "Integration", &["code"])],
            vec![job("again", "Planning", &[])],
            vec![job("test", "Check", &[]); 129],
        ] {
            assert!(matches!(
                read(&proposal(tasks).to_string()),
                Report::Blocked(_)
            ));
        }
    }

    #[test]
    fn evidence_requires_current_head_and_consistent_outcome() {
        let mut answer =
            json!({"outcome":"submitted","reason":"","head":"tip","evidence":"é".repeat(2048)});
        assert_eq!(evidence(&answer.to_string(), "tip"), Signal::Submitted);
        assert!(matches!(
            evidence(&answer.to_string(), "new"),
            Signal::Uncertain(_)
        ));
        for invalid in [" ".into(), "é".repeat(2049)] {
            answer["evidence"] = json!(invalid);
            assert!(matches!(
                evidence(&answer.to_string(), "tip"),
                Signal::Uncertain(_)
            ));
        }
        answer =
            json!({"outcome":"blocked","reason":"missing prerequisite","head":"tip","evidence":""});
        assert!(matches!(
            evidence(&answer.to_string(), "tip"),
            Signal::Blocked(_)
        ));
        answer["evidence"] = json!("passed");
        let contradictory = answer.to_string();
        for invalid in [
            "{",
            r#"["submitted","","tip","passed"]"#,
            &contradictory,
            r#"{"outcome":"submitted","head":"tip","reason":"","evidence":"passed","approved":true}"#,
        ] {
            assert!(matches!(evidence(invalid, "tip"), Signal::Uncertain(_)));
        }
    }
}
