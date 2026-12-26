//! Reviewers judge behavior. The host binds that judgment to the exact
//! dependency, revision, previous review and measured work before requeueing.
use super::*;
use codex::Binding;
use serde_json::{json, Value};

// Admission ceiling, not a dollar estimate. Count cached inputs and reasoning
// exactly once. A running turn is never interrupted at this boundary.
pub(super) const RECHECK: &str = "Independent recheck of legacy review ";
pub(super) const TOKEN_LIMIT: u64 = 150_000_000;

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReviewedFinding {
    pub task: String,
    pub reason: String,
    pub defect: String,
    pub previous: u64,
    pub retest: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Decision {
    Ordinary,
    Progress,
    Stop(&'static str),
}

struct Prior {
    review: u64,
    writer: u64,
    defect: String,
    reason: String,
}

impl Snapshot {
    // Record the structured finding on the stopped reviewer. The writer's
    // feedback remains human-readable and can change on operator resolution.
    fn prior_findings(&self, run: u64, task: &str) -> Vec<Prior> {
        let current = &self.runs[&run];
        self.runs
            .range(..run)
            .filter_map(|(&id, r)| {
                if r.issue != current.issue
                    || r.revision != current.revision
                    || r.stopped.is_none()
                    || !matches!(
                        self.issues[&r.issue].tasks.get(&r.key)?.spec.kind,
                        Kind::Check | Kind::Review
                    )
                    || !matches!(&r.phase,RunPhase::Stopped(why) if why=="Finding")
                {
                    return None;
                }
                let writer = *r.deps.get(task)?;
                // A legacy report under reassessment describes this same
                // publication. Keep it in the journal and reviewer feedback,
                // separate from the earlier candidate to retest.
                if self
                    .feedback
                    .get(&id)
                    .is_some_and(|v| v.starts_with(RECHECK))
                {
                    return None;
                }
                if let Some(f) = self
                    .feedback
                    .get(&id)
                    .and_then(|v| serde_json::from_str::<ReviewedFinding>(v).ok())
                {
                    return (f.task == task).then_some(Prior {
                        review: id,
                        writer,
                        defect: f.defect,
                        reason: f.reason,
                    });
                }
                // A legacy observation proves that review occurred, never that a
                // subsequent fix worked. Include its original reproduction if available.
                let prefix = format!("Finding from {}: ", r.key);
                let reason = self
                    .feedback
                    .get(&writer)
                    .and_then(|v| v.lines().find_map(|line| line.strip_prefix(&prefix)));
                if reason.is_none() && r.deps.len() != 1 {
                    return None;
                }
                Some(Prior {
                    review: id,
                    writer,
                    defect: String::new(),
                    reason: reason.unwrap_or_default().into(),
                })
            })
            .collect()
    }

    // A resumed legacy inspector may have retained the old instruction to
    // leave observations empty. Complete only that exact empty result, never
    // a typed stop, a new candidate or a second missing report.
    fn incomplete_recheck(&self, id: u64, task: &str, writer: u64) -> Option<u64> {
        let review = &self.runs[&id];
        let n = review.parent?;
        let prior = self.runs.get(&n)?;
        let note: ReviewedFinding = serde_json::from_str(self.feedback.get(&id)?).ok()?;
        let binding = |r: &Run| Binding::restore(r.session.as_deref()?).ok();
        let (a, b) = (binding(prior)?, binding(review)?);
        (note.task == task
            && note.defect.is_empty()
            && note.previous == 0
            && note.retest.is_empty()
            && self.feedback.get(&writer)?
                == &format!("Finding from {}: {}", review.key, note.reason)
            && writer < n
            && n < id
            && prior.issue == review.issue
            && prior.revision == review.revision
            && prior.key == review.key
            && prior.deps == review.deps
            && prior.quarantine.is_none()
            && prior.stopped.is_some()
            && matches!(&prior.phase,RunPhase::Stopped(v) if v=="Finding")
            && self.assigned_sources.get(&n) == self.assigned_sources.get(&id)
            && a.run() == n
            && a.thread() == b.thread()
            && a.turn() != b.turn()
            && self.feedback.get(&n)?.starts_with(RECHECK))
        .then_some(n)
    }

    pub(super) fn legacy_review_eligible(
        &self,
        id: u64,
        writer: u64,
        task: &str,
        complete: bool,
    ) -> bool {
        let history = self.prior_findings(id, task);
        let (Some(first), Some(last)) = (history.first(), history.last()) else {
            return false;
        };
        let review = &self.runs[&id];
        let parent = if complete {
            let Some(n) = self.incomplete_recheck(id, task, writer) else {
                return false;
            };
            Some(n)
        } else {
            if self.feedback.contains_key(&id) {
                return false;
            }
            None
        };
        self.runs.range(..id).all(|(n, r)| {
            Some(*n) == parent
                || r.issue != review.issue
                || r.revision != review.revision
                || r.key != review.key
                || !matches!(&r.phase, RunPhase::Stopped(v) if v == "Finding")
                || !self.feedback.contains_key(n)
        }) && last.writer < writer
            && !last.reason.is_empty()
            && self
                .assigned_sources
                .get(&last.review)
                .is_some_and(|h| self.assigned_sources.get(&id) != Some(h))
            && self
                .proofs
                .get(&last.writer)
                .zip(self.proofs.get(&writer))
                .is_some_and(|(a, b)| a.tree.is_some() && a.tree != b.tree)
            && self.repair_budget_stop(id, task, first.review).is_none()
    }

    pub(super) fn review_history(&self, run: u64, task: &str) -> Value {
        let history = self.prior_findings(run, task);
        json!({
            "previous":history.last().map(|v| v.review).unwrap_or(0),
            "findings":history.iter().map(|v|json!({"review":v.review,"writer":v.writer,
                "defect":v.defect,"reason":v.reason,"head":self.assigned_sources.get(&v.review)})).collect::<Vec<_>>()
        })
    }

    fn repair_tokens(&self, run: u64, task: &str, first: u64) -> Option<u64> {
        let current = &self.runs[&run];
        let issue = &self.issues[&current.issue];
        let mut ids = BTreeSet::new();
        for (&id, r) in self.runs.range(first..=run) {
            if r.issue != current.issue || r.revision != current.revision || r.started.is_none() {
                continue;
            }
            let inspection = r.deps.contains_key(task)
                && matches!(
                    issue.tasks.get(&r.key)?.spec.kind,
                    Kind::Check | Kind::Review
                );
            if r.key == task || inspection {
                ids.insert(id);
            }
        }
        if ids.is_empty() || (current.started.is_some() && !ids.contains(&run)) {
            return None;
        }
        let mut seen = BTreeSet::new();
        for sample in self.usage.samples().filter(|s| ids.contains(&s.run)) {
            let binding = Binding::restore(self.runs[&sample.run].session.as_deref()?).ok()?;
            if !seen.insert(sample.run)
                || sample.source != "codex"
                || sample.session != binding.thread()
                || binding.run() != sample.run
                || !sample.included_cached
                || !sample.included_reasoning
                || sample.codex.as_ref().is_none_or(|t| t.id != binding.turn())
                || sample.counters.input? == 0
                || sample.counters.output? == 0
            {
                return None;
            }
        }
        let totals = self.usage.totals(ids).ok()?;
        totals.input?.checked_add(totals.output?)
    }

    // Check the same budget at the last safe point before a new turn,
    // including continuations, retries and subsequent independent checks.
    // Already-running turns keep their claim. Historical jobs have no typed
    // finding until a verifier reports through the new protocol.
    pub(super) fn repair_launch_stop(&self, id: u64) -> Option<&'static str> {
        let r = self.runs.get(&id)?;
        let i = &self.issues[&r.issue];
        let t = &i.tasks[&r.key];
        if r.started.is_some() || t.spec.contract.is_none() {
            return None;
        }
        let keys = match t.spec.kind {
            Kind::Code => BTreeSet::from([r.key.clone()]),
            Kind::Check | Kind::Review => self.repair_targets(id),
            _ => return None,
        };
        for key in keys {
            let history = self.prior_findings(id, &key);
            if let Some(first) = history.first().filter(|_| {
                history.iter().any(|f| !f.defect.is_empty())
                    || self.runs.range(..id).any(|(n, v)| {
                        v.issue == r.issue
                            && v.revision == r.revision
                            && v.deps.contains_key(&key)
                            && self
                                .feedback
                                .get(n)
                                .is_some_and(|note| note.starts_with(RECHECK))
                    })
            }) {
                if let Some(stop) = self.repair_budget_stop(id, &key, first.review) {
                    return Some(stop);
                }
            }
        }
        None
    }

    fn repair_budget_stop(&self, id: u64, key: &str, first: u64) -> Option<&'static str> {
        match self.repair_tokens(id, key, first) {
            None => Some("repair usage unavailable"),
            Some(n) if n >= TOKEN_LIMIT => Some("repair token budget reached"),
            _ => None,
        }
    }

    pub(super) fn assess_finding(&self, id: u64, f: &ReviewedFinding) -> Decision {
        use Decision::*;
        let r = &self.runs[&id];
        let i = &self.issues[&r.issue];
        let spec = &i.tasks[&r.key].spec;
        let Some(&writer) = r.deps.get(&f.task) else {
            return Stop("unowned target");
        };
        let bound = |n| {
            self.runs
                .get(&n)
                .filter(|v| {
                    v.started.is_some() && v.quarantine.is_none() && !self.recovering.contains(&n)
                })
                .and_then(|v| Binding::restore(v.session.as_deref()?).ok())
                .filter(|b| b.run() == n)
        };
        if !(spec.kind == Kind::Check
            || (spec.kind == Kind::Review && spec.review.as_deref() == Some(&f.task)))
            || i.phase != Phase::Active
            || i.pr.is_some()
            || i.intent.artifact.is_some()
            || self.assigned_sources.get(&id) != Some(&i.head)
            || self.checked_proof(writer).is_none()
            || !bound(id)
                .zip(bound(writer))
                .is_some_and(|(a, b)| a.thread() != b.thread())
        {
            return Stop("unverified review ownership");
        }
        let history = self.prior_findings(id, &f.task);
        let first = history.first().map_or(id, |v| v.review);
        if let Some(stop) = self.repair_budget_stop(id, &f.task, first) {
            return Stop(stop);
        }
        if f.defect.len() > 96
            || !f.defect.bytes().any(|b| b.is_ascii_lowercase())
            || !f
                .defect
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        {
            return Stop("missing stable defect identity");
        }
        if history
            .iter()
            .any(|v| v.defect == f.defect || v.reason.trim().eq_ignore_ascii_case(f.reason.trim()))
        {
            return Stop("repeated defect");
        }
        let Some(last) = history.last() else {
            return if f.previous == 0 && f.retest.is_empty() {
                Ordinary
            } else {
                Stop("stale review reference")
            };
        };
        if last.review != f.previous
            || last.reason.is_empty()
            || !responsibility::safe_note(&f.retest)
            || f.retest.trim().eq_ignore_ascii_case("n/a")
            || f.retest.trim() == f.reason.trim()
            || last.writer >= writer
            || self
                .assigned_sources
                .get(&last.review)
                .is_none_or(|h| h == &i.head)
            || self
                .proofs
                .get(&last.writer)
                .is_none_or(|p| p.tree == self.proofs[&writer].tree)
        {
            return Stop("previous fix unverified");
        }
        Progress
    }
}
