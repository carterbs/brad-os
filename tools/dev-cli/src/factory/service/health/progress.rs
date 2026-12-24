//! Observation only. Queue churn, provider traffic, repeated claims and failed
//! turns can all continue indefinitely without an accepted result.
use super::*;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::*;

    fn planning() -> Snapshot {
        let mut request = agree(1);
        request.at = 10;
        decide(&Snapshot::default(), &request, &policy())
            .unwrap()
            .state
    }

    #[test]
    fn verified_evidence_closes_delivery_without_inventing_a_merge() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("project.db");
        let mut m = Monitor::open(&db).unwrap();
        let mut s = planning();
        m.beat(&s, 10).unwrap();
        m.beat(&s, 1810).unwrap();
        assert!(m.state.issues.contains_key("claim/1"));
        s.issues.get_mut(&1).unwrap().phase = Phase::Verified;
        s.runs.get_mut(&1).unwrap().stopped = Some(1811);
        s.pending.clear();
        m.beat(&s, 1820).unwrap();
        drop(m);
        let mut m = Monitor::open(&db).unwrap();
        m.beat(&s, 3650).unwrap();
        m.beat(&s, 3660).unwrap();
        let view = inspect(&db, None, 40).unwrap();
        assert_eq!(view["confirmed_merges"], 0);
        assert_eq!(view["confirmed_verified"], 1);
        assert_eq!(view["active"], json!({}));
        assert_eq!(view["unmerged_since"], json!({}));
        assert_eq!(view["delivery_since"], Value::Null);
        assert_eq!(view["progress"]["claims"], json!({}));
        assert!(view["records"]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| r["scope"] == "claim/1" && r["run"] == 1 && r["kind"] == "Recovered"));
    }

    #[test]
    fn signals_failed_turns_and_repeated_gate_do_not_renew_progress() {
        let mut state = Status::default();
        let mut s = planning();
        state.observe(&s, 10);
        assert_eq!(state.progress.issues[&1].since, 10);
        s.version += 100;
        s.now = 1810;
        s.runs.get_mut(&1).unwrap().stopped = Some(1809);
        s.pending.clear();
        s.feedback.insert(1, "sensitive input".into());
        assert!(state.observe(&s, 1810).contains("throughput"));
        let i = s.issues.get_mut(&1).unwrap();
        i.graph = Some("accepted".into());
        i.phase = Phase::Active;
        assert!(!state.observe(&s, 1820).contains("throughput"));
        s.bound_revision.insert(1, s.issues[&1].revision);
        assert!(!state.observe(&s, 3630).contains("throughput"));
        s.issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("plan")
            .unwrap()
            .status = StatusTask::Satisfied(1);
        assert!(!state.observe(&s, 5440).contains("throughput"));
        s.issues.get_mut(&1).unwrap().pr = Some("86".into());
        assert!(!state.observe(&s, 7250).contains("throughput"));
        s.issues.get_mut(&1).unwrap().phase = Phase::Merging;
        assert!(!state.observe(&s, 9060).contains("throughput"));
        s.issues.get_mut(&1).unwrap().phase = Phase::Candidate;
        state.observe(&s, 9070);
        s.issues.get_mut(&1).unwrap().phase = Phase::Merging;
        assert!(state.observe(&s, 10860).contains("throughput"));
        assert_eq!(state.progress.issues[&1].since, 9060);
    }

    #[test]
    fn isolated_claim_merge_and_input_waits_survive_peer_progress_and_restart() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("project.db");
        let mut m = Monitor::open(&db).unwrap();
        let mut s = planning();
        let mut i = s.issues[&1].clone();
        i.phase = Phase::Merging;
        s.issues.insert(2, i.clone());
        i.phase = Phase::Active;
        let t = i.tasks.get_mut("plan").unwrap();
        t.last = None;
        t.status = StatusTask::Waiting;
        t.spec.contract = Some(TaskContract {
            inputs: BTreeSet::from([ExternalInput {
                issue: 2,
                revision: 1,
                task: "plan".into(),
                output: OutputKind::Change,
            }]),
            output: OutputKind::Evidence,
            delivery: Destination::Verified,
        });
        s.issues.insert(3, i);
        s.runs.get_mut(&1).unwrap().phase = RunPhase::Unknown;
        s.pending.insert(
            "pending".into(),
            Effect::Merge {
                issue: 2,
                head: "sensitive".into(),
                base: "private".into(),
                pr: "2".into(),
            },
        );
        m.beat(&s, 10).unwrap();
        drop(m);
        let mut m = Monitor::open(&db).unwrap();
        let mut peer = s.issues[&1].clone();
        peer.phase = Phase::Merged("sha".into());
        s.issues.insert(4, peer);
        let before = s.clone();
        m.beat(&s, 1810).unwrap();
        assert_eq!(s, before);
        let view = inspect(&db, None, 40).unwrap();
        assert_eq!(view["progress"]["inputs"]["3"]["2"], 10);
        assert_eq!(view["progress"]["merges"]["2"], 10);
        assert_eq!(view["progress"]["claims"]["1"], 10);
        assert!(!view.to_string().contains("sensitive"));
        assert!(!m.state.issues.contains_key("throughput"));
        for key in ["claim/1", "merge/2", "input/3/2"] {
            assert_eq!(m.state.issues[key].fault, Fault::NoCompletion);
        }
        m.beat(&s, 1820).unwrap();
        assert!(m.admit(1820));
        s.paused.insert(3);
        s.pending.remove("pending");
        s.issues.get_mut(&2).unwrap().phase = Phase::Merged("sha".into());
        m.beat(&s, 1830).unwrap();
        assert!(!m.state.issues.contains_key("input/3/2"));
        assert!(!m.state.issues.contains_key("merge/2"));
        assert!(m.state.issues.contains_key("claim/1"));
    }
}

#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct Progress {
    issues: BTreeMap<u64, Milestones>,
    claims: BTreeMap<u64, u64>,
    merges: BTreeMap<u64, u64>,
    inputs: BTreeMap<u64, BTreeMap<u64, u64>>,
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct Milestones {
    revision: Option<u64>,
    since: u64,
    accepted: BTreeSet<Milestone>,
}

#[derive(Clone, Serialize, Deserialize, PartialOrd, Ord, PartialEq, Eq)]
enum Milestone {
    Plan,
    Source,
    Task(u64),
    Pr,
    Gate,
}

impl Milestones {
    fn update(&mut self, s: &Snapshot, id: u64, i: &Issue, at: u64) -> bool {
        if self.revision != Some(i.revision) {
            *self = Self {
                revision: Some(i.revision),
                since: at,
                ..Default::default()
            };
        }
        let before = self.accepted.len();
        if i.graph.is_some() {
            self.accepted.insert(Milestone::Plan);
        }
        if s.bound_revision.get(&id) == Some(&i.revision) {
            self.accepted.insert(Milestone::Source);
        }
        for t in i.tasks.values() {
            if let StatusTask::Satisfied(n) = t.status {
                self.accepted.insert(Milestone::Task(n));
            }
        }
        if i.pr.is_some() {
            self.accepted.insert(Milestone::Pr);
        }
        if i.phase == Phase::Merging {
            self.accepted.insert(Milestone::Gate);
        }
        let advanced = self.accepted.len() > before;
        if advanced {
            self.since = at;
        }
        advanced
    }
}

impl Status {
    pub(super) fn progress_view(&self) -> Value {
        let issues: BTreeMap<_, _> = self
            .progress
            .issues
            .iter()
            .map(|(id, x)| (*id, x.since))
            .collect();
        json!({"since":self.busy_since,"issues":issues,"claims":self.progress.claims,
            "merges":self.progress.merges,"inputs":self.progress.inputs})
    }

    pub(super) fn observe(&mut self, s: &Snapshot, at: u64) -> BTreeSet<String> {
        let mut advanced = false;
        let mut merged = 0;
        let mut verified = 0;
        let mut pending = BTreeSet::new();
        let mut inputs = BTreeMap::new();
        let mut merges = BTreeSet::new();
        let progress = &mut self.progress;
        for (&id, i) in &s.issues {
            match i.phase {
                Phase::Merged(_) => {
                    merged += 1;
                    continue;
                }
                Phase::Verified => {
                    verified += 1;
                    continue;
                }
                Phase::Cancelled | Phase::Blocked(_) => continue,
                _ if s.paused.contains(&id) => continue,
                _ => {}
            }
            pending.insert(id);
            self.waiting_since.entry(id).or_insert(at);
            advanced |= progress.issues.entry(id).or_default().update(s, id, i, at);
            for t in i.tasks.values() {
                let Some(c) = &t.spec.contract else { continue };
                if c.inputs.is_empty() || t.last.is_some_and(|n| s.consumed_inputs.contains_key(&n))
                {
                    continue;
                }
                for edge in &c.inputs {
                    if s.delivered_input(id, edge).is_none() {
                        let since = progress
                            .inputs
                            .get(&id)
                            .and_then(|prior| prior.get(&edge.issue))
                            .copied()
                            .unwrap_or(at);
                        inputs
                            .entry(id)
                            .or_insert_with(BTreeMap::new)
                            .insert(edge.issue, since);
                    }
                }
            }
        }
        progress.issues.retain(|id, _| pending.contains(id));
        self.waiting_since.retain(|id, _| pending.contains(id));
        progress.inputs = inputs;
        // A claim or pending write remains accountable even while dispatch is paused.
        progress.claims = s
            .runs
            .iter()
            .filter(|(_, r)| r.stopped.is_none())
            .map(|(&n, r)| (n, r.assigned))
            .collect();
        for op in s.pending.values() {
            if let Effect::Merge { issue, .. } = op {
                merges.insert(*issue);
                progress.merges.entry(*issue).or_insert(at);
            }
        }
        progress.merges.retain(|id, _| merges.contains(id));
        let delivered = merged > self.confirmed || verified > self.verified;
        self.confirmed = merged;
        self.verified = verified;
        if pending.is_empty() || delivered {
            self.delivery_since = None;
        }
        if !pending.is_empty() {
            self.delivery_since.get_or_insert(at);
        }
        let busy = !pending.is_empty() || !progress.claims.is_empty() || !s.pending.is_empty();
        if !busy || delivered || advanced {
            self.busy_since = None;
        }
        if busy {
            self.busy_since.get_or_insert(at);
        }

        let mut overdue = BTreeSet::new();
        let mut check = |scope: String, since: u64| {
            if at.saturating_sub(since) >= NO_COMPLETION {
                overdue.insert(scope);
            }
        };
        if let Some(start) = self.delivery_since {
            check("delivery".into(), start);
        }
        if let Some(start) = self.busy_since {
            check("throughput".into(), start);
        }
        for (id, since) in &self.waiting_since {
            check(format!("delivery/{id}"), *since);
        }
        for (n, since) in &progress.claims {
            check(format!("claim/{n}"), *since);
        }
        for (id, since) in &progress.merges {
            check(format!("merge/{id}"), *since);
        }
        for (id, blockers) in &progress.inputs {
            for (producer, since) in blockers {
                check(format!("input/{id}/{producer}"), *since);
            }
        }
        overdue
    }
}
