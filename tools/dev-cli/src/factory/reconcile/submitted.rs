//! A held issue may restore a submitted publisher only across its immediate,
//! blocked successor. Foreman prose never authorizes a replacement base.
use super::*;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Submitted {
    run: u64,
    revision: u64,
    // Original VM source.txt receipts, covered by the host's evidence digest.
    sources: Vec<String>,
}

impl Adoption {
    pub(in crate::factory) fn publisher(&self) -> u64 {
        self.submitted.as_ref().map_or(self.run, |s| s.run)
    }

    pub(in crate::factory) fn parent<'a>(&self, r: &'a Request) -> &'a str {
        if self.submitted.is_some() {
            &r.base
        } else {
            &r.head
        }
    }

    // Under the same immediate transaction as the adoption. Bind each launch
    // to the actual journal entry that created it, not a later feedback string.
    pub(in crate::factory) fn check_launches(
        &self,
        tx: &rusqlite::Connection,
        s: &Snapshot,
        r: &Request,
    ) -> Result<(), String> {
        let published = self.publisher();
        let prior = s
            .runs
            .get(&published)
            .and_then(|v| v.parent)
            .ok_or("missing private assignment")?;
        for (id, source) in [
            (prior, "worker-recovery"),
            (published, "foreman-mcp"),
            (self.run, "factory-service"),
        ] {
            store::service::retry_launch(tx, s, id, &r.head)?;
            let raw: String = tx
                .query_row(
                    "SELECT request FROM outbox JOIN inbox ON cause=seq
                     WHERE launch=? AND source=?",
                    [id.to_string(), source.to_owned()],
                    |row| row.get(0),
                )
                .map_err(|_| "missing recovery provenance")?;
            let input: Envelope = serde_json::from_str(&raw).map_err(|_| "invalid launch cause")?;
            let valid = match input.command {
                Command::RecoverTask {
                    issue,
                    key,
                    run,
                    action: Recovery::Guide { .. },
                } => {
                    id != self.run
                        && input.actor == Actor::Dot
                        && issue == r.issue
                        && key == self.task
                        && Some(run) == s.runs[&id].parent
                }
                Command::Receipt {
                    key,
                    result: Receipt::Failed(reason),
                } if id == self.run && input.actor == Actor::Provider => {
                    let effect = Effect::Check {
                        run: published,
                        parent: r.head.clone(),
                    };
                    let sent: bool = tx
                        .query_row(
                            "SELECT EXISTS(SELECT 1 FROM outbox WHERE key=?
                             AND sent=1 AND retired=1 AND effect=?)",
                            [key, serde_json::to_string(&effect).unwrap()],
                            |row| row.get(0),
                        )
                        .map_err(|_| "unknown check")?;
                    sent && s.feedback.get(&published) == Some(&reason)
                }
                _ => false,
            };
            require(valid, "wrong recovery cause")?;
        }
        Ok(())
    }
}

impl Submitted {
    pub(super) fn validate(&self, r: &Request, a: &Adoption, s: &Snapshot) -> Result<(), String> {
        let i = &s.issues[&r.issue];
        let task = &i.tasks[&a.task];
        let submitted = s.runs.get(&self.run).ok_or("unknown publisher")?;
        let prior = submitted
            .parent
            .and_then(|id| s.runs.get(&id))
            .ok_or("missing prior assignment")?;
        let failure = github::intermediate_parent(&r.candidate, &r.base, &r.head);
        require(
            self.revision == i.revision
                && r.head != r.base
                && a.tested_tree == r.tree
                && task.spec.rationale == github::WORKER_QA
                && task.spec.deps.is_empty()
                && i.tasks
                    .values()
                    .filter(|t| t.spec.kind == Kind::Code)
                    .count()
                    == 1
                && s.runs[&a.run].parent == Some(self.run)
                && self.run < a.run
                && submitted.phase == RunPhase::Stopped("Submitted".into())
                && prior.phase == RunPhase::Stopped("blocked".into())
                && [submitted, prior].iter().all(|v| {
                    v.issue == r.issue
                        && v.key == a.task
                        && v.revision == i.revision
                        && v.started.is_some()
                        && v.session.is_some()
                        && v.stopped.is_some()
                        && v.quarantine.is_none()
                })
                && service::backlog::base(s, prior.parent) == Some(r.base.as_str())
                && service::backlog::base(s, submitted.parent).is_none()
                && s.feedback.get(&self.run) == Some(&failure)
                && !self.sources.is_empty()
                && self.sources.iter().all(|source| {
                    let mut lines = source.lines();
                    lines.next() == Some(r.tree.as_str())
                        && (0..2).all(|_| lines.next().is_some_and(|v| valid_hex(v, 64)))
                        && lines.next().is_none()
                }),
            "unverified submitted publication",
        )
    }
}
