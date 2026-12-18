//! Breadth-first differential exploration of the production delivery reducer.
use dev_cli::factory::*;
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    path::Path,
};

#[path = "../../src/factory/fixtures.rs"]
mod fixtures;
#[path = "delivery/graph.rs"]
mod graph;
type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

#[derive(Clone, Default, Debug, Eq, Ord, PartialEq, PartialOrd)]
struct State {
    agreed: Vec<u64>,
    refs: [Vec<u64>; 2], // patch, parent pairs
    evidence: [u64; 4],  // head, base pairs
    main: Vec<u64>,      // issue, reviewed head, reviewed base triples
    confirmed: u64,
    frozen: u64,
    tested: Vec<u64>,
    uploaded: Vec<u64>,
    access: Vec<u64>,
    notices: Vec<u64>,
}

#[derive(Clone, Default)]
struct Driver {
    s: Snapshot,
    // Last accepted gate per issue, including stale receipts, and callbacks
    // witnessed on the output stream. These are not retained in Snapshot.
    evidence: [u64; 4],
    notices: Vec<u64>,
}

fn index(s: &str) -> Result<u64> {
    Ok(s.strip_prefix('m').ok_or("unexpected main hash")?.parse()?)
}

impl Driver {
    fn apply(&mut self, command: Command) -> Result<()> {
        let actor = match &command {
            Command::Agree { .. } | Command::Release(ReleaseInput::Demand) => Actor::Dot,
            _ => Actor::Provider,
        };
        let input = Envelope {
            actor,
            source: "delivery".into(),
            id: self.s.version.to_string(),
            expected: Some(self.s.version),
            at: 0,
            schema: 1,
            command,
        };
        let result = decide(&self.s, &input, &fixtures::policy())?;
        for event in result.events {
            if let Some(body) = event.strip_prefix("release.available ") {
                let (sha, build) = body.split_once(' ').ok_or("missing build")?;
                if build != sha {
                    return Err("availability for different build".into());
                }
                self.notices.push(index(sha)?);
            }
        }
        self.s = result.state;
        Ok(())
    }
    fn effect(&self, find: impl Fn(&Effect) -> bool) -> Result<(String, Effect)> {
        self.s
            .pending
            .iter()
            .find(|(_, e)| find(e))
            .map(|(k, e)| (k.clone(), e.clone()))
            .ok_or("missing expected effect".into())
    }
    fn op(&self) -> Option<ReleaseEffect> {
        self.s.pending.values().find_map(|e| match e {
            Effect::Release(op) => Some(op.clone()),
            _ => None,
        })
    }
    fn project(&self) -> Result<State> {
        let mut state = State {
            evidence: self.evidence,
            notices: self.notices.clone(),
            ..Default::default()
        };
        let mut main = BTreeMap::new();
        for (&id, i) in &self.s.issues {
            state.agreed.push(id);
            let slot = id as usize - 1;
            for (parent, patch) in i
                .head
                .strip_prefix("main")
                .ok_or("bad issue head")?
                .chars()
                .enumerate()
            {
                state.refs[slot].extend([
                    u64::from(patch.to_digit(10).ok_or("bad patch")?),
                    parent as u64,
                ]);
            }
            if let Phase::Merged(sha) = &i.phase {
                if main.insert(index(sha)?, id).is_some() {
                    return Err("duplicate inclusion".into());
                }
            }
        }
        for (position, id) in main {
            if position != 1 + state.main.len() as u64 / 3 {
                return Err("non-contiguous main".into());
            }
            let j = 2 * (id as usize - 1);
            state
                .main
                .extend([id, self.evidence[j], self.evidence[j + 1]]);
        }
        let ledger = &self.s.ledger;
        let view = serde_json::to_value(ledger)?;
        state.confirmed = index(view["tip"].as_str().ok_or("missing baseline")?)?;
        let mut cursor = 0;
        for b in ledger.archive.iter().chain(&ledger.active) {
            let pos = index(&b.sha)?;
            if pos <= cursor
                || pos > state.confirmed
                || b.issues
                    != state
                        .main
                        .as_chunks::<3>()
                        .0
                        .iter()
                        .take(pos as usize)
                        .skip(cursor as usize)
                        .map(|t| t[0])
                        .collect::<Vec<_>>()
            {
                return Err("incorrect frozen membership".into());
            }
            if b.qa.is_some() {
                if b.build.as_ref() != Some(&b.sha) {
                    return Err("wrong build for candidate".into());
                }
                state.tested.push(pos);
            }
            if b.access.is_some() {
                state.access.push(pos);
                state.uploaded.push(pos);
                cursor = pos;
            } else {
                state.frozen = pos;
                let op = self.op().ok_or("missing release operation")?;
                if op.sha != b.sha {
                    return Err("operation changed frozen SHA".into());
                }
                match op.action {
                    ReleaseAction::PollGroup(id) if id == b.sha => state.uploaded.push(pos),
                    ReleaseAction::Upload(id) if id == b.sha && b.qa.is_some() => {}
                    ReleaseAction::MacQa if b.qa.is_none() => {}
                    _ => return Err("unexpected release operation".into()),
                }
            }
        }
        if ledger.boundary != Some(format!("m{cursor}"))
            || self.op().is_some() != (state.frozen > 0)
        {
            return Err("boundary or effect mismatch".into());
        }
        Ok(state)
    }
    fn reject(&self, c: Command) -> Result<()> {
        let input = Envelope {
            actor: Actor::Provider,
            source: "probe".into(),
            id: "negative".into(),
            at: 0,
            schema: 1,
            expected: Some(self.s.version),
            command: c.clone(),
        };
        if decide(&self.s, &input, &fixtures::policy()).is_ok() {
            return Err(format!("invalid input accepted: {c:?}").into());
        }
        Ok(())
    }
    fn receipt(&mut self, key: String, result: Receipt) -> Result<()> {
        let cmd = Command::Receipt { key, result };
        self.apply(cmd.clone())?;
        self.reject(cmd)
    }
    fn agree(&mut self, id: u64) -> Result<()> {
        let cmd = fixtures::agree(id as u32).command;
        self.reject(cmd.clone())?;
        self.apply(cmd)?;
        if self.s.issues[&id].phase == Phase::Planning {
            let run = self.s.issues[&id].tasks["plan"]
                .last
                .ok_or("planner missing")?;
            self.apply(Command::Observe {
                run,
                report: Report::Plan(fixtures::plan()),
            })?;
        }
        Ok(())
    }
    fn reopen(&mut self, id: u64) -> Result<()> {
        if self.s.issues[&id].phase == Phase::Merging {
            let (key, _) = self.effect(|e| matches!(e,Effect::Merge{issue,..} if *issue==id))?;
            self.receipt(key, Receipt::BaseChanged)?;
        }
        Ok(())
    }
    fn publish(&mut self, id: u64, patch: u64) -> Result<()> {
        self.reopen(id)?;
        if self.s.issues[&id].phase == Phase::Candidate {
            self.apply(Command::Feedback {
                issue: id,
                key: "a".into(),
                reason: "new patch".into(),
            })?;
        }
        let run = self.s.issues[&id].tasks["a"].last.ok_or("no worker")?;
        let old = self.s.issues[&id].head.clone();
        let candidate = format!("{old}{patch}");
        self.apply(Command::Observe {
            run,
            report: Report::Submitted,
        })?;
        let (check, _) =
            self.effect(|e| matches!(e,Effect::Check{run:r,parent} if *r==run&&parent==&old))?;
        self.receipt(
            check,
            Receipt::Verified {
                candidate: Some(candidate.clone()),
            },
        )?;
        let (key,_)=self.effect(|e|matches!(e,Effect::Publish{run:r,parent,candidate:c} if *r==run&&parent==&old&&c==&candidate))?;
        self.reject(Command::Receipt {
            key: key.clone(),
            result: Receipt::Published(old),
        })?;
        self.receipt(key, Receipt::Published(candidate))?;
        if self.s.issues[&id].pr.is_none() {
            let (key, _) = self.effect(|e| matches!(e,Effect::Pr{issue,..} if *issue==id))?;
            self.receipt(key, Receipt::PullRequest(format!("pr{id}")))?;
        }
        Ok(())
    }
    fn review(&mut self, id: u64, base: u64) -> Result<()> {
        self.reopen(id)?;
        let (key, _) = self.effect(|e| matches!(e,Effect::Gate{issue,..} if *issue==id))?;
        let run = self.s.issues[&id].tasks["a"].last.ok_or("no checked run")?;
        let evidence = |r, protected| Command::Receipt {
            key: key.clone(),
            result: Receipt::Evidence {
                base: format!("m{base}"),
                checks: fixtures::policy().checks,
                acceptance: fixtures::intent().criteria,
                protected,
                verified_tasks: BTreeMap::from([("a".into(), r)]),
            },
        };
        self.reject(evidence(0, true))?;
        self.reject(evidence(run, false))?;
        self.apply(evidence(run, true))?;
        let (_, effect) = self.effect(|e| matches!(e,Effect::Merge{issue,..} if *issue==id))?;
        if let Effect::Merge { head, base, pr, .. } = effect {
            if head != self.s.issues[&id].head || pr != format!("pr{id}") {
                return Err("stale PR or head".into());
            }
            let j = 2 * (id as usize - 1);
            self.evidence[j] = head.strip_prefix("main").ok_or("bad revision")?.len() as u64;
            self.evidence[j + 1] = index(&base)?;
        }
        Ok(())
    }
    fn merge(&mut self, id: u64, tip: u64) -> Result<()> {
        let (key, e) = self.effect(|e| matches!(e,Effect::Merge{issue,..} if *issue==id))?;
        // The authoritative provider atomically checks current base.
        if matches!(e,Effect::Merge{base,..} if base==format!("m{tip}")) {
            self.receipt(key, Receipt::Merged(format!("m{}", tip + 1)))
        } else {
            self.receipt(key, Receipt::BaseChanged)
        }
    }
    fn next(&self, state: &State) -> Result<Vec<(String, String, Self)>> {
        let mut result = Vec::new();
        let mut attempt = |name: &str, label: String, d: Self| -> Result<()> {
            // Stutters are allowed in every TLC state.
            if &d.project()? != state {
                result.push((name.into(), label, d));
            }
            Ok(())
        };
        let tip = state.main.len() as u64 / 3;
        for id in 1..=2 {
            let mut d = self.clone();
            d.agree(id)?;
            attempt("Agree", format!("Agree({id})"), d)?;
            let Some(i) = self.s.issues.get(&id) else {
                continue;
            };
            if let Phase::Merged(_) = i.phase {
                continue;
            }
            if self
                .s
                .pending
                .values()
                .any(|e| matches!(e,Effect::Merge{issue,..} if *issue==id))
            {
                let mut d = self.clone();
                d.merge(id, tip)?;
                attempt("Merge", format!("Merge({id})"), d)?;
            }
            if i.pr.is_some() {
                let mut d = self.clone();
                d.review(id, tip)?;
                attempt("Review", format!("Review({id})"), d)?;
            }
            for patch in 1..=2 {
                if !i.head.contains(&patch.to_string()) {
                    let mut d = self.clone();
                    d.publish(id, patch)?;
                    attempt("Publish", format!("Publish({id},{patch})"), d)?;
                }
            }
        }
        if state.confirmed < tip {
            let pos = state.confirmed as usize;
            let change = MainChange::Issue(state.main[3 * pos]);
            let commit = |parent: String| {
                Command::Release(ReleaseInput::Commit {
                    parent,
                    sha: format!("m{}", pos + 1),
                    change: change.clone(),
                })
            };
            self.reject(commit("wrong".into()))?;
            let mut d = self.clone();
            d.apply(commit(format!("m{pos}")))?;
            attempt("Confirm", "Confirm".into(), d)?;
        }
        let mut d = self.clone();
        d.apply(Command::Release(ReleaseInput::Demand))?;
        attempt("Freeze", "Demand".into(), d)?;
        if let Some(op) = self.op() {
            let receipt =
                |operation, status| Command::Release(ReleaseInput::Receipt { operation, status });
            let (name, status) = match &op.action {
                ReleaseAction::MacQa => (
                    "PassQA",
                    ReleaseStatus::Verified {
                        build: op.sha.clone(),
                        report: "passed".into(),
                    },
                ),
                ReleaseAction::Upload(_) => ("Upload", ReleaseStatus::Processing),
                ReleaseAction::PollGroup(_) => (
                    "TesterAccess",
                    ReleaseStatus::TesterAccess("receipt".into()),
                ),
                _ => return Err("unexpected reconciliation".into()),
            };
            if name != "TesterAccess" {
                self.reject(receipt(
                    op.clone(),
                    ReleaseStatus::TesterAccess("premature".into()),
                ))?;
            }
            self.reject(receipt(
                ReleaseEffect {
                    attempt: 0,
                    ..op.clone()
                },
                status.clone(),
            ))?;
            let mut d = self.clone();
            let cmd = receipt(op, status);
            d.apply(cmd.clone())?;
            d.reject(cmd)?;
            attempt(name, name.into(), d)?;
        }
        Ok(result)
    }
}

pub fn verify(root: &Path, jar: &Path) -> Result<()> {
    let graph = graph::load(root, jar)?;
    let mut driver = Driver::default();
    driver.apply(Command::Release(ReleaseInput::Baseline("m0".into())))?;
    let initial = driver.project()?;
    if initial != State::default() {
        return Err("wrong delivery initial state".into());
    }
    let mut seen = BTreeSet::from([initial]);
    let mut queue = VecDeque::from([(driver, Vec::<String>::new())]);
    let mut count = 0;
    while let Some((d, trace)) = queue.pop_front() {
        let state = d.project()?;
        let mut expected = graph
            .get(&state)
            .ok_or("unmapped delivery state")?
            .iter()
            .cloned()
            .collect::<BTreeSet<_>>();
        let successors = d
            .next(&state)
            .map_err(|e| format!("delivery replay {trace:?} from {state:?}: {e}"))?;
        for (name, label, next) in successors {
            let dest = next.project()?;
            let mut path = trace.clone();
            path.push(label);
            if !expected.remove(&(name, dest.clone())) {
                return Err(format!("extra delivery move {path:?} to {dest:?}").into());
            }
            count += 1;
            if seen.insert(dest) {
                queue.push_back((next, path));
            }
        }
        if !expected.is_empty() {
            return Err(format!("missing delivery moves after {trace:?}: {expected:?}").into());
        }
    }
    if (seen.len(), count) != (1584, 2968) {
        return Err(format!(
            "delivery coverage changed: {} states and {count} edges",
            seen.len()
        )
        .into());
    }
    println!(
        "Delivery refinement: {} stable states, {count} observable edges",
        seen.len()
    );
    Ok(())
}
