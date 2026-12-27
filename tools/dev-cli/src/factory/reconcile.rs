//! Host-only, held-issue publication. Claims and receipts are journaled with the snapshot.
pub(super) mod baseline;
pub(super) mod carried;
pub(super) mod correction;
pub(super) mod intermediate;
pub use intermediate::{Continuation, Intermediate};
mod submitted;
#[cfg(test)]
mod submitted_tests;
pub use submitted::Submitted;
use super::*;
use store::Store;
#[cfg(test)]
mod tests;
mod transport;
pub(super) use transport::{projection_preflight,published_preflight};
pub use transport::{host, pre_push};
pub(super) const DELIVERY_REF: &str = "refs/heads/integration";
pub(super) const MISSING_PUBLISHED_QA: &str = "missing worker QA evidence for published tree";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Adoption {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub submitted: Option<Submitted>,
    pub task: String,
    pub run: u64,
    pub tested_tree: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Recheck {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub correction: Option<correction::Correction>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub published_conflict: Option<PublishedConflict>,
    pub task: String,
    pub run: u64,
    pub published_run: u64,
    pub published: String,
    pub retained: String,
    pub retained_tree: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PublishedConflict {
    pub owner_decision: String,
    pub published_tree: String,
    pub conflicts: BTreeSet<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Resolution {
    pub tip: String,
    pub base: String,
    pub prior: Option<u64>,
    // Keep old serialized receipts byte-compatible. This is guidance for
    // fresh tests, never a substitute for the new tree's results.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verification_method: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub intermediate: Option<Intermediate>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Proposal {
    pub log: String,
    pub run: u64,
    pub target: Resolution,
}

/// Host-only exact mechanical recovery of an earlier approved revision.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct VerifiedRevisionProof {
    pub run: u64,
    pub head: String,
    /// Each subsequent journal-confirmed publication or reconciliation:
    /// exact first parent is the preceding head; optional second is integration.
    pub lineage: Vec<(String, Option<String>)>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RevisionCarry {
    pub task: String,
    pub run: u64,
    pub published_run: u64,
    pub published: String,
    pub previous_graph: String,
    pub verified: BTreeMap<String, VerifiedRevisionProof>,
    pub project_blob: String,
    pub previous_revision: u64,
    pub owner_decision: String,
    pub conflicts: BTreeSet<String>,
}

pub(super) const CARRY_CONTRACT: &str = "formal/factory/Contract.tla";
pub(super) const CARRY_PROJECT: &str = "ios/BradOS/BradOS.xcodeproj/project.pbxproj";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub revision_carry: Option<RevisionCarry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolution: Option<Proposal>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recheck: Option<Recheck>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub adoption: Option<Adoption>,
    pub delivery_ref: String,
    pub service_pin: String,
    pub id: String,
    pub project: String,
    pub issue: u64,
    pub version: u64,
    pub intent: String,
    pub pr: Option<String>,
    pub head: String,
    pub base: String,
    pub candidate: String,
    pub tree: String,
    pub evidence: String,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Claim {
    pub request: Request,
    pub observed_base: Option<String>,
}

fn valid_hex(x: &str, n: usize) -> bool {
    x.len() == n
        && x.bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        && !x.bytes().all(|b| b == b'0')
}
impl Snapshot {
    pub(super) fn recheck_parent(&self, parent: Option<u64>) -> bool {
        self.recheck_receipt(parent).is_some()
    }

    pub(super) fn recheck_launch_without_resume(&self, parent: Option<u64>) -> bool {
        // Keep the persisted Launch effect identical when replaying older
        // retries. The executor enforces a fresh turn for the extended lineage.
        self.recheck_receipt_for(parent, false).is_some()
    }

    pub(super) fn recheck_receipt(&self, parent: Option<u64>) -> Option<&Request> {
        self.recheck_receipt_for(parent, true)
    }

    fn recheck_receipt_for(&self, parent: Option<u64>, follow_submitted: bool) -> Option<&Request> {
        // Blocked retries of the same reconciled tree must never resume a
        // dead broker or drop the worker evidence requirement. Walk only the
        // stopped, same-generation lineage back to a confirmed receipt.
        let mut next = parent;
        let mut submitted_tree = None;
        while let Some(id) = next {
            let run = self.runs.get(&id)?;
            let issue = self.issues.get(&run.issue)?;
            if run.stopped.is_none() || run.quarantine.is_some() || run.revision != issue.revision {
                return None;
            }
            if let Some(claim) = self.reconciliations.values().find(|c| {
                let request = &c.request;
                c.observed_base.is_some()
                    && request.issue == run.issue
                    && request.candidate == issue.head
                    && if let Some(recheck) = &request.recheck {
                        recheck.run == id
                            && recheck.task == run.key
                            && submitted_tree.is_none_or(|tree| {
                                recheck.published_conflict.is_some() && tree == request.tree
                            })
                    } else {
                        submitted_tree.is_none()
                            && request
                                .revision_carry
                                .as_ref()
                                .is_some_and(|carry| carry.run == id && carry.task == run.key)
                    }
            }) {
                return Some(&claim.request);
            }
            match &run.phase {
                RunPhase::Stopped(reason) if reason == "blocked" => {}
                RunPhase::Stopped(reason) if follow_submitted && reason == "Submitted" => {
                    // A failed check can leave Submitted in history without
                    // advancing the issue. Follow only its unchanged proof.
                    let proof = self.proofs.get(&id)?;
                    let tree = proof.tree.as_deref()?;
                    if self.assigned_sources.get(&id) != Some(&issue.head)
                        || proof.head != issue.head
                        || submitted_tree.is_some_and(|previous| previous != tree)
                    {
                        return None;
                    }
                    submitted_tree = Some(tree);
                }
                _ => return None,
            }
            next = run.parent.filter(|p| {
                *p < id
                    && self.runs.get(p).is_some_and(|r| {
                        r.issue == run.issue && r.key == run.key && r.revision == run.revision
                    })
            });
        }
        None
    }
}

impl Request {
    pub(super) fn publication_parent(&self) -> &str {
        if let Some(a) = &self.resolution {
            return &a.target.tip;
        }
        if let Some(a) = &self.revision_carry {
            return &a.published;
        }
        self.recheck.as_ref().map_or(&self.head, |a| &a.published)
    }

    pub(super) fn blocked_run(&self) -> Option<u64> {
        self.recheck
            .as_ref()
            .map(|a| a.run)
            .or_else(|| self.adoption.as_ref().map(|a| a.run))
            .or_else(|| self.revision_carry.as_ref().map(|a| a.run))
    }

    fn validate_revision_carry(&self, s: &Snapshot, a: &RevisionCarry) -> Result<(), String> {
        s.confirm_blocked(self.issue, &a.task, a.run)?;
        let issue = &s.issues[&self.issue];
        require(
            self.adoption.is_none()
                && self.resolution.is_none()
                && self.recheck.is_none()
                && s.strict_priority
                && issue.phase == Phase::Active
                && issue.pr.is_some()
                && issue.revision.checked_sub(1) == Some(a.previous_revision)
                && issue.tasks[&a.task].spec.kind == Kind::Code
                && issue.tasks[&a.task].spec.paths == BTreeSet::from([CARRY_CONTRACT.into()])
                && issue
                    .tasks
                    .iter()
                    .all(|(k, t)| k == &a.task || matches!(t.status, Status::Waiting))
                && a.task == "contract-revision"
                && a.run > a.published_run
                && service::conflict::ancestor(s, &s.runs[&a.run], a.published_run)
                && a.published != self.head
                && a.published != self.base
                && a.published != self.candidate
                && valid_hex(&a.published, 40)
                && valid_hex(&a.previous_graph, 64) && valid_hex(&a.project_blob,40)
                && nonempty(&a.owner_decision)
                && !s.issues.values().any(|i| i.decision==a.owner_decision || i.previous_decisions.contains(&a.owner_decision))
                && !a.verified.is_empty() && a.verified.values().all(|v| valid_hex(&v.head,40)
                    && v.lineage.iter().all(|(head,base)| valid_hex(head,40) && base.as_ref().is_none_or(|v|valid_hex(v,40))))
                && !s.reconciliations.values().any(|claim| claim.request.id != self.id
                    && claim.request.revision_carry.as_ref().is_some_and(|c| c.owner_decision == a.owner_decision))
                && a.conflicts == BTreeSet::from([CARRY_CONTRACT.into(), CARRY_PROJECT.into()])
                && !s.recheck_parent(Some(a.run)),
            "invalid retained revision carry",
        )
    }

    fn validate_recheck(&self, s: &Snapshot, a: &Recheck) -> Result<(), String> {
        let issue = &s.issues[&self.issue];
        let task = issue.tasks.get(&a.task).ok_or("unknown writer")?;
        require(
            self.adoption.is_none()
                && self.resolution.is_none()
                && issue.phase == Phase::Active
                && issue.pr.is_none()
                && task.spec.kind == Kind::Code
                && issue
                    .tasks
                    .iter()
                    .all(|(k, t)| k == &a.task || matches!(t.status, Status::Waiting))
                && a.published != self.head
                && a.published != self.base
                && a.published != self.candidate
                && a.retained != a.published
                && [&a.published, &a.retained, &a.retained_tree]
                    .iter()
                    .all(|v| valid_hex(v, 40))
                && !s.recheck_parent(Some(a.run)),
            "invalid retained Code recovery",
        )?;
        if let Some(review) = &a.published_conflict {
            return self.validate_published_conflict(s, a, review);
        }
        s.confirm_blocked(self.issue, &a.task, a.run)?;
        require(a.published_run < a.run, "expected an earlier publication")?;
        if let Some(c) = &a.correction {
            return c.validate(self, a, s);
        }
        let mut n = a.run;
        loop {
            let r = s.runs.get(&n).ok_or("missing publication ancestor")?;
            require(
                r.issue == self.issue
                    && r.revision == issue.revision
                    && r.key == a.task
                    && matches!(&r.phase,RunPhase::Stopped(reason) if reason=="blocked")
                    && r.stopped.is_some()
                    && r.quarantine.is_none()
                    && !s.recovering.contains(&n)
                    && !s.attention.contains(&n),
                "unsettled publication ancestor",
            )?;
            if n == a.published_run {
                return Ok(());
            }
            n = r
                .parent
                .filter(|p| *p < n && *p >= a.published_run)
                .ok_or("not an earlier attempt")?;
        }
    }

    fn validate_published_conflict(
        &self,
        s: &Snapshot,
        a: &Recheck,
        review: &PublishedConflict,
    ) -> Result<(), String> {
        let issue = &s.issues[&self.issue];
        let task = &issue.tasks[&a.task];
        let run = s.runs.get(&a.run).ok_or("unknown publisher")?;
        let proof = s.proofs.get(&a.run).ok_or("missing published proof")?;
        require(
            a.correction.is_none()
                && a.published_run == a.run
                && s.proof_owner(a.run) == Some(task)
                && matches!(&task.status, Status::Blocked(reason) if reason == MISSING_PUBLISHED_QA)
                && run.issue == self.issue
                && run.key == a.task
                && run.revision == issue.revision
                && run.started.is_some()
                && run.stopped.is_some()
                && matches!(&run.phase, RunPhase::Stopped(reason) if reason == "Submitted")
                && run
                    .session
                    .as_deref()
                    .and_then(|v| codex::Binding::restore(v).ok())
                    .is_some_and(|binding| binding.run() == a.run)
                && !s.attention.contains(&a.run)
                && !s.recovering.contains(&a.run)
                && s.assigned_sources.get(&a.run) == Some(&self.head)
                && proof.tree.as_ref() == Some(&review.published_tree)
                && valid_hex(&review.published_tree, 40)
                && nonempty(&review.owner_decision)
                && !s.reconciliations.values().any(|claim| {
                    claim.request.id != self.id
                        && claim.request.recheck.as_ref().is_some_and(|prior| {
                            prior.published_conflict.as_ref().is_some_and(|decision| {
                                decision.owner_decision == review.owner_decision
                                    || (claim.request.issue == self.issue && prior.run == a.run)
                            })
                        })
                })
                && !review.conflicts.is_empty()
                && a.retained != self.candidate
                && a.retained_tree == self.tree,
            "requires the exact stopped publication and approved conflict repair",
        )?;
        proof.validate(&task.spec, &self.head)
    }

    fn envelope(&self, observed_base: Option<String>, s: &Snapshot) -> Envelope {
        let confirmed = observed_base.is_some();
        Envelope {
            actor: Actor::Reconciler,
            source: "host/reconcile".into(),
            id: format!("{}:{confirmed}:{}", self.id, s.version),
            at: s.now,
            schema: 1,
            expected: Some(s.version),
            command: Command::ReconcileIssueHead {
                request: self.clone(),
                observed_base,
            },
        }
    }
    fn validate(&self, s: &Snapshot) -> Result<(), String> {
        let i = s.issues.get(&self.issue).ok_or("unknown issue")?;

        require(
            self.delivery_ref == DELIVERY_REF
                && valid_hex(&self.service_pin, 64)
                && nonempty(&self.id)
                && self.project == s.project
                && i.digest == self.intent
                && i.pr == self.pr
                && i.head == self.head
                && (self.adoption.is_some() || self.head != self.base)
                && self.candidate != self.head
                && self.candidate != self.base
                && [&self.head, &self.base, &self.candidate, &self.tree]
                    .iter()
                    .all(|x| valid_hex(x, 40))
                && valid_hex(&self.evidence, 64),
            "incorrect reconciliation binding",
        )?;
        if let Some(a) = &self.revision_carry {
            self.validate_revision_carry(s, a)?;
        }
        if let Some(a) = &self.resolution {
            let run = s.runs.get(&a.run).ok_or("unknown proposal")?;
            s.confirm_blocked(self.issue, &run.key, a.run)?;
            require(
                self.recheck.is_none()
                    && self.adoption.is_none()
                    && s.strict_priority
                    && i.phase == Phase::Active
                    && i.tasks[&run.key].spec.kind == Kind::Code
                    && ((i.tasks[&run.key].spec.deps.is_empty()
                        && i.tasks.iter().all(|(key, t)| {
                            key == &run.key
                                || (t.spec.kind != Kind::Code && t.status == Status::Waiting)
                        }))
                        || baseline::eligible(s, i, run, &a.target))
                    && service::conflict::target(s, run).as_ref() == Some(&a.target)
                    && valid_hex(&a.log, 64)
                    && a.target.base == self.base
                    && a.target.tip != self.candidate
                    && a.target.prior.is_some() == (self.head != a.target.tip)
                    && match &a.target.intermediate {
                        Some(chain) => chain.valid(s, a.run, &a.target),
                        None => a
                            .target
                            .prior
                            .is_none_or(|n| service::conflict::ancestor(s, run, n)
                                || carried::receipt(s, run, &a.target).is_some()),
                    },
                "invalid conflict proposal",
            )?;
        }
        if let Some(a) = &self.recheck {
            self.validate_recheck(s, a)?;
        }
        if let Some(a) = &self.adoption {
            s.confirm_blocked(self.issue, &a.task, a.run)?;
            if let Some(source) = &a.submitted {
                source.validate(self, a, s)?;
            }
            require(
                i.phase == Phase::Active
                    && i.pr.is_none()
                    && i.tasks[&a.task].spec.kind == Kind::Code
                    && valid_hex(&a.tested_tree, 40)
                    && i.tasks.values().all(|t| {
                        t.spec.kind == Kind::Code || !matches!(t.status, Status::Satisfied(_))
                    })
                    && !s.runs.iter().any(|(id, r)| {
                        r.issue == self.issue
                            && (s.recovering.contains(id)
                                || s.attention.contains(id)
                                || (*id > a.run && r.key == a.task))
                    })
                    && !s.reconciliations.values().any(|c| {
                        c.request.issue == self.issue
                            && (c.observed_base.is_none()
                                || c.request.candidate == self.candidate
                                || c.request
                                    .adoption
                                    .as_ref()
                                    .is_some_and(|prior| prior.run == a.run))
                    }),
                "conflicting publication or ownership",
            )?;
        }
        require(
            s.paused.contains(&self.issue)
                && matches!(i.phase, Phase::Active | Phase::Candidate)
                && i.intent.artifact.is_none()
                && i.tasks
                    .values()
                    .any(|t| t.spec.kind == Kind::Code && t.last.is_some())
                && !i.tasks.values().any(|t| {
                    matches!(
                        t.status,
                        Status::Assigned(_) | Status::Checking(_) | Status::Integrating(_)
                    )
                })
                && !s.runs.values().any(|r| {
                    r.issue == self.issue && (r.stopped.is_none() || r.quarantine.is_some())
                })
                && !s.pending.values().any(|e| match e {
                    Effect::Publish { run, .. }
                    | Effect::Check { run, .. }
                    | Effect::Launch { run, .. }
                    | Effect::Observe { run, .. }
                    | Effect::Cancel { run, .. } => s.runs[run].issue == self.issue,
                    Effect::Merge { issue, .. }
                    | Effect::Gate { issue, .. }
                    | Effect::Pr { issue, .. } => *issue == self.issue,
                    Effect::Release(_) => false,
                }),
            "hold and drain issue first",
        )
    }
}
pub(super) fn transition(
    s: &mut Snapshot,
    p: &Policy,
    input: &Envelope,
    r: &Request,
    observed_base: Option<String>,
) -> Result<(), String> {
    r.validate(s)?;
    require(
        *input
            == r.envelope(
                observed_base.clone(),
                &Snapshot {
                    version: s.version - 1,
                    now: s.now,
                    ..Default::default()
                },
            ),
        "invalid host envelope",
    )?;
    let confirmed = observed_base.is_some();
    if let Some(a) = &r.recheck {
        if a.published_conflict.is_some() {
            require(
                s.issues[&r.issue].tasks[&a.task].repairs >= p.repair_limit,
                "ordinary repair budget remains",
            )?;
        }
        if let Some(c) = &a.correction {
            let i = s.issues.get_mut(&r.issue).unwrap();
            let plan = c.plan(r, a, i, p)?;
            if confirmed {
                require(
                    observed_base.as_ref() == Some(&r.base),
                    "integration moved during scope correction",
                )?;
                i.graph = Some(plan.validate(p, &i.intent)?);
                i.tasks.get_mut(&a.task).unwrap().spec =
                    plan.tasks.into_iter().find(|t| t.key == a.task).unwrap();
            }
        }
    }
    if let Some(a) = &r.adoption {
        require(
            r.version == s.version - 1
                && observed_base.as_ref() == Some(&r.base)
                && !s.reconciliations.contains_key(&r.id),
            "invalid adoption receipt",
        )?;
        s.reconciliations.insert(
            r.id.clone(),
            Claim {
                request: r.clone(),
                observed_base,
            },
        );
        let i = s.get(r.issue)?;
        i.head = r.candidate.clone();
        let task = i.tasks.get_mut(&a.task).unwrap();
        task.last = Some(a.publisher());
        task.status = Status::Satisfied(a.publisher());
        if a.submitted.is_some() {
            s.events.push(format!(
                "issue {} adopted submitted run {} behind blocked run {} task {} evidence {}",
                r.issue, a.publisher(), a.run, a.task, r.evidence
            ));
        } else {
            s.events.push(format!(
                "issue {} adopted blocked run {} task {} evidence {}",
                r.issue, a.run, a.task, r.evidence
            ));
        }
        return Ok(());
    }
    if !confirmed {
        require(
            r.version == s.version - 1
                && !s.reconciliations.contains_key(&r.id)
                && !s
                    .reconciliations
                    .values()
                    .any(|c| c.observed_base.is_none() && c.request.issue == r.issue),
            "stale or duplicate claim",
        )?;
        s.reconciliations.insert(
            r.id.clone(),
            Claim {
                request: r.clone(),
                observed_base: None,
            },
        );
    } else {
        let c = s.reconciliations.get_mut(&r.id).ok_or("missing claim")?;
        require(
            c.observed_base.is_none() && c.request == *r,
            "wrong receipt",
        )?;
        require(
            observed_base.as_deref().is_some_and(|v| valid_hex(v, 40)),
            "missing base observation",
        )?;
        c.observed_base = observed_base;
        let i = s.issues.get_mut(&r.issue).ok_or("unknown issue")?;
        i.head = r.candidate.clone();
        if let Some(a) = &r.resolution {
            let key = &s.runs[&a.run].key;
            i.tasks.get_mut(key).unwrap().status = Status::Satisfied(a.run);
        }
        i.phase = Phase::Active;
        let preserve_baseline = r
            .resolution
            .as_ref()
            .is_some_and(|a| s.runs[&a.run].deps.contains_key(baseline::KEY));
        let mut stale: BTreeSet<_> = i
            .tasks
            .iter()
            .filter(|(key, t)| {
                t.spec.kind != Kind::Code && !(preserve_baseline && key.as_str() == baseline::KEY)
            })
            .map(|(k, _)| k.clone())
            .collect();
        loop {
            let n = stale.len();
            for (k, t) in &i.tasks {
                if !stale.is_disjoint(&t.spec.deps) {
                    stale.insert(k.clone());
                }
            }
            if n == stale.len() {
                break;
            }
        }
        for k in stale {
            let t = i.tasks.get_mut(&k).unwrap();
            if matches!(t.status, Status::Satisfied(_)) {
                t.status = Status::Waiting;
            }
        }
    }
    s.events.push(format!(
        "issue {} reconciliation {} confirmed={confirmed}",
        r.issue, r.id
    ));
    Ok(())
}
pub(super) fn fence(old: &Snapshot, new: &Snapshot) -> Result<(), String> {
    for c in old
        .reconciliations
        .values()
        .filter(|c| c.observed_base.is_none())
    {
        let id = c.request.issue;

        require(
            old.issues.get(&id) == new.issues.get(&id) && new.paused.contains(&id),
            "issue reconciliation pending",
        )?;
    }
    Ok(())
}
trait Remote {
    fn verify(&self, _: &Request) -> Result<(), String> {
        Ok(())
    }
    // For a conflict proposal the adapter must prove that any new base
    // descends from the assigned one under the permitted branch policy.
    fn observe(&self, r: &Request) -> Result<(String, String), String>;
    fn publish(&mut self, r: &Request) -> Result<(), String>;
}
fn execute(db: &mut Store, r: &Request, remote: &mut impl Remote) -> Result<Claim, String> {
    let mut s = db.snapshot()?;
    let claimed = if let Some(c) = s.reconciliations.get(&r.id) {
        require(c.request == *r, "conflicting request")?;
        if c.observed_base.is_some() {
            return Ok(c.clone());
        }
        true
    } else {
        require(r.version == s.version, "stale version")?;
        false
    };
    r.validate(&s)?;
    if let Some(a) = &r.resolution {
        require(
            db.assigned_head(a.run)? == r.head
                && a.target
                    .prior
                    .is_none_or(|n| db.assigned_head(n).is_ok_and(|head| head == r.head)),
            "proposal assignment changed",
        )?;
    }
    let (tip, base) = remote.observe(r)?;
    if let Some(a) = &r.resolution {
        if carried::receipt(&s, &s.runs[&a.run], &a.target).is_some() {
            require(!claimed || tip == r.candidate, "unconfirmed carried QA proposal; do not resend")?;
        }
    }
    if let Some(a) = &r.adoption {
        require(
            !claimed && tip == r.candidate && base == r.base && db.assigned_head(a.run)? == r.head,
            "unexpected publication or assignment",
        )?;
        remote.verify(r)?;
        require(remote.observe(r)? == (tip, base), "publication moved")?;
        let result = db.ingest(&r.envelope(Some(r.base.clone()), &s))?;
        return Ok(result.state.reconciliations[&r.id].clone());
    }
    if let Some(a) = &r.revision_carry {
        require(
            db.assigned_head(a.run)? == r.head && db.assigned_head(a.published_run)? == r.head,
            "revision carry assignment changed",
        )?;
        require(
            !claimed || tip == r.candidate,
            "unconfirmed revision carry publication; do not resend",
        )?;
    }
    if let Some(a) = &r.recheck {
        require(
            db.assigned_head(a.run)? == r.head && db.assigned_head(a.published_run)? == r.head,
            "publication has a different assignment",
        )?;
        require(
            !claimed || tip == r.candidate,
            "unconfirmed retained publication; do not resend",
        )?;
    }
    if tip == r.publication_parent() {
        require(
            base == r.base || r.resolution.is_some(),
            "stale integration",
        )?;
        remote.verify(r)?;
        if !claimed {
            db.ingest(&r.envelope(None, &s))?;
        }
        let (confirmed, current) = remote.observe(r)?;
        require(
            confirmed == r.publication_parent() && (current == r.base || r.resolution.is_some()),
            "remote changed",
        )?;
        remote.publish(r)?;
    } else {
        require(claimed && tip == r.candidate, "unexpected issue ref")?;
    }
    let (tip, current_base) = remote.observe(r)?;
    require(tip == r.candidate, "publication unconfirmed")?;
    s = db.snapshot()?;
    if s.reconciliations[&r.id].observed_base.is_some() {
        return Ok(s.reconciliations[&r.id].clone());
    }
    let result = db.ingest(&r.envelope(Some(current_base), &s))?;
    Ok(result.state.reconciliations[&r.id].clone())
}
