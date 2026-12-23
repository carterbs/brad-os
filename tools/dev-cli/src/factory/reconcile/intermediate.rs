//! Recover one submitted publication behind a failed Check, a stopped writer
//! and its read-only assessment. None of their test results are transferable.
use super::*;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Intermediate {
    pub parent: String,
    pub integration: String,
    pub stopped: [u64; 3],
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub continuation: Option<Continuation>,
}

/// One unpublished conflict attempt followed by one verification-only stop.
/// Both are provenance for a fresh proposal, never credit for the new tree.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Continuation {
    pub proposal: u64,
    pub verification: u64,
    pub base: String,
    pub tree: String,
}

impl Continuation {
    fn matches(&self, s: &Snapshot, r: &Run, reader: u64, x: &Resolution) -> bool {
        let Some(original) = s.runs.get(&self.proposal) else {
            return false;
        };
        let Some(check) = s.runs.get(&self.verification) else {
            return false;
        };
        let Some(old) = service::conflict::target(s, original) else {
            return false;
        };
        let Some(mut chain) = x.intermediate.clone() else {
            return false;
        };
        chain.continuation = None;
        self.proposal > reader
            && self.verification > self.proposal
            && r.parent == Some(self.verification)
            && check.parent == Some(self.proposal)
            && original.parent == Some(reader)
            && [original, check].iter().all(|attempt| {
                attempt.started.is_some() && attempt.session.is_some() && attempt.deps.is_empty()
            })
            && old.intermediate.as_ref() == Some(&chain)
            && old.prior == x.prior
            && old.tip == x.tip
            && old.base == self.base
            && old.base != x.base
            && old.verification_method.is_some()
            && valid_hex(&self.tree, 40)
            && service::conflict::target(s, check).is_none()
            && s.feedback
                .get(&self.proposal)
                .is_some_and(|guide| guide.contains(&self.tree))
    }
}

impl Intermediate {
    pub(super) fn valid(&self, s: &Snapshot, run: u64, x: &Resolution) -> bool {
        let Some(publisher) = x.prior else {
            return false;
        };
        let Some(r) = s.runs.get(&run) else {
            return false;
        };
        let Some(i) = s.issues.get(&r.issue) else {
            return false;
        };
        let [failed, writer, reader] = self.stopped;
        s.strict_priority
            && i.pr.is_none()
            && i.phase == Phase::Active
            && x.verification_method.is_some()
            && i.tasks.get(&r.key).is_some_and(|t| {
                t.last == Some(run) && t.spec.kind == Kind::Code && t.spec.deps.is_empty()
            })
            && i.tasks.iter().all(|(k, t)| {
                k == &r.key || (t.spec.kind != Kind::Code && t.status == Status::Waiting)
            })
            && r.deps.is_empty()
            && r.revision == i.revision
            && match &self.continuation {
                None => r.parent == Some(reader),
                Some(c) => {
                    c.verification < run
                        && c.matches(s, r, reader, x)
                        && i.tasks.values().all(|t| t.spec.contract.is_none())
                        && !s.reconciliations.values().any(|claim| {
                            claim.request.issue == r.issue
                                && claim
                                    .request
                                    .resolution
                                    .as_ref()
                                    .is_some_and(|a| a.run == c.proposal || a.run == c.verification)
                        })
                }
            }
            && run > reader
            && valid_hex(&self.parent, 40)
            && valid_hex(&self.integration, 40)
            && x.tip != i.head
            && x.tip != x.base
            && self.integration != i.head
            && s.feedback.get(&publisher)
                == Some(&github::intermediate_parent(&x.tip, &self.parent, &i.head))
            && reader > writer
            && writer > failed
            && service::conflict::ancestor(s, r, failed)
            && s.runs[&reader].parent == Some(writer)
            && s.runs
                .get(&writer)
                .is_some_and(|w| w.parent == Some(failed))
            && s.runs[&failed].parent == Some(publisher)
            && publisher < failed
            && service::conflict::assessed(s, &s.runs[&reader]) == Some(writer)
            && s.runs.get(&publisher).is_some_and(|p| {
                p.issue == r.issue
                    && p.key == r.key
                    && p.revision == r.revision
                    && p.phase == RunPhase::Stopped("Submitted".into())
                    && p.stopped.is_some()
                    && p.quarantine.is_none()
                    && !s.attention.contains(&publisher)
                    && !s.recovering.contains(&publisher)
            })
            && [publisher, failed, writer, reader]
                .iter()
                .all(|n| s.runs[n].started.is_some() && s.runs[n].session.is_some())
    }

    // Match actual causes, not text copied into a later recovery guide.
    pub(in crate::factory) fn authenticate(
        &self,
        tx: &rusqlite::Connection,
        s: &Snapshot,
        run: u64,
        x: &Resolution,
        retired: bool,
    ) -> Result<(), String> {
        require(self.valid(s, run, x), "invalid submitted conflict lineage")?;
        let r = &s.runs[&run];
        let head = &s.issues[&r.issue].head;
        let publisher = x.prior.unwrap();
        let [failed, writer, reader] = self.stopped;
        let mut launches = vec![
            (publisher, "foreman-mcp"),
            (failed, "factory-service"),
            (writer, "foreman-mcp"),
            (reader, "worker-recovery"),
            (run, "foreman-mcp"),
        ];
        if let Some(c) = &self.continuation {
            for id in [c.proposal, c.verification] {
                let question: String = tx
                    .query_row(
                        "SELECT question FROM service_questions WHERE run=?",
                        [id],
                        |row| row.get(0),
                    )
                    .map_err(|_| "missing retained conflict report")?;
                require(
                    question.starts_with("PREREQUISITE: ")
                        && question
                            .split(|ch: char| !ch.is_ascii_hexdigit())
                            .any(|v| v == c.tree),
                    "wrong retained conflict tree",
                )?;
                launches.push((id, "foreman-mcp"));
            }
        }
        for (id, source) in launches {
            if retired || id != run {
                store::service::retry_launch(tx, s, id, head)?;
            }
            let raw: String = tx
                .query_row(
                    "SELECT observed FROM outbox JOIN inbox ON cause=seq
                 WHERE launch=? AND source=?",
                    [id.to_string(), source.to_owned()],
                    |row| row.get(0),
                )
                .map_err(|_| "missing submitted launch")?;
            let input: Envelope =
                serde_json::from_str(&raw).map_err(|_| "invalid submitted launch")?;
            let valid = match input.command {
                Command::RecoverTask {
                    issue,
                    key,
                    run: parent,
                    action: Recovery::Guide { rationale, options },
                } => {
                    let retained = self
                        .continuation
                        .as_ref()
                        .is_some_and(|c| id == c.proposal || id == c.verification);
                    id != failed
                        && (!retained
                            || (options.is_none() && s.feedback.get(&parent) == Some(&rationale)))
                        && input.actor == Actor::Dot
                        && issue == r.issue
                        && key == r.key
                        && Some(parent) == s.runs[&id].parent
                        && (id != run
                            || (options.is_none() && rationale == service::conflict::feedback(x)))
                }
                Command::Receipt {
                    key,
                    result: Receipt::Failed(reason),
                } if id == failed && input.actor == Actor::Provider => {
                    let check = Effect::Check {
                        run: publisher,
                        parent: head.clone(),
                    };
                    let sent: bool = tx
                        .query_row(
                            "SELECT EXISTS(SELECT 1 FROM outbox
                         WHERE key=? AND sent=1 AND retired=1 AND effect=?)",
                            [key, serde_json::to_string(&check).unwrap()],
                            |row| row.get(0),
                        )
                        .map_err(|_| "missing check")?;
                    sent && s.feedback.get(&publisher) == Some(&reason)
                }
                _ => false,
            };
            require(valid, "wrong submitted conflict cause")?;
        }
        Ok(())
    }
}
