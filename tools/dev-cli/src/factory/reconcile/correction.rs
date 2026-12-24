//! Owner-reviewed correction for a duplicate app directory in a test path.
//! This preserves the original intent and every assignment. Only a confirmed
//! host receipt changes the graph, and the writer still needs fresh QA.
use super::*;

pub(in crate::factory) const OLD: &str = "ios/BradOS/BradOS/BradOSTests/Views";
pub(in crate::factory) const NEW: &str = "ios/BradOS/BradOSTests/Views";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Correction {
    pub owner_decision: String,
    pub previous_graph: String,
    pub published_parent: String,
    pub published_tree: String,
    pub submitted: Submitted,
}

impl Recheck {
    pub(in crate::factory) fn parent<'a>(&'a self, r: &'a Request) -> &'a str {
        self.correction
            .as_ref()
            .map_or(&r.head, |c| &c.published_parent)
    }
}
impl Correction {
    fn publication(&self, a: &Recheck) -> Adoption {
        Adoption {
            task: a.task.clone(),
            run: a.run,
            tested_tree: self.published_tree.clone(),
            submitted: Some(self.submitted.clone()),
        }
    }
    pub(super) fn validate(&self, r: &Request, a: &Recheck, s: &Snapshot) -> Result<(), String> {
        let i = &s.issues[&r.issue];
        let publication = self.publication(a);
        let paths = &i.tasks[&a.task].spec.paths;
        require(
            nonempty(&self.owner_decision)
                && (!s.consumed(&self.owner_decision)
                    || s.reconciliations
                        .get(&r.id)
                        .is_some_and(|c| c.request == *r && c.observed_base.is_none()))
                && i.graph.as_ref() == Some(&self.previous_graph)
                && paths.contains(OLD)
                && !paths.contains(NEW)
                && publication.publisher() == a.published_run
                && valid_hex(&self.published_parent, 40)
                && valid_hex(&self.published_tree, 40)
                && self.published_parent != r.base
                && self.published_parent != a.published
                && a.retained != r.head
                && a.retained != r.base
                && a.retained != r.candidate
                && !s.runs.iter().any(|(id, run)| {
                    run.issue == r.issue
                        && (s.attention.contains(id)
                            || s.recovering.contains(id)
                            || (*id > a.run && run.key == a.task))
                }),
            "invalid owner scope correction",
        )?;
        // Authenticate the original failed publication separately from the new merge.
        self.submitted.validate(
            &Request {
                candidate: a.published.clone(),
                base: self.published_parent.clone(),
                tree: self.published_tree.clone(),
                ..r.clone()
            },
            &publication,
            s,
        )
    }
    pub(in crate::factory) fn check_launches(
        &self,
        tx: &rusqlite::Connection,
        s: &Snapshot,
        r: &Request,
        a: &Recheck,
    ) -> Result<(), String> {
        self.publication(a).check_launches(tx, s, r)?;
        let question: String = tx
            .query_row(
                "SELECT question FROM service_questions WHERE run=?",
                [a.run],
                |row| row.get(0),
            )
            .map_err(|_| "missing retained evidence")?;
        require(
            question.starts_with(&format!("CONTINUE {} {} /", a.published, a.retained_tree)),
            "wrong retained evidence",
        )
    }
    pub(super) fn plan(
        &self,
        r: &Request,
        a: &Recheck,
        i: &Issue,
        p: &Policy,
    ) -> Result<Plan, String> {
        let mut plan = Plan {
            project: r.project.clone(),
            digest: r.intent.clone(),
            tasks: i.tasks.values().map(|t| t.spec.clone()).collect(),
        };
        let task = plan
            .tasks
            .iter_mut()
            .find(|t| t.key == a.task)
            .ok_or("missing writer")?;
        require(
            task.paths.remove(OLD) && task.paths.insert(NEW.into()),
            "unexpected test scope",
        )?;
        plan.validate(p, &i.intent)?;
        Ok(plan)
    }
}
