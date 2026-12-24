//! Bounded, bidirectional transition checks against TLC's exported Queue graph.
//! See formal/factory/queue-refinement.md for the refinement map and restrictions.
use dev_cli::factory::*;
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque},
    error::Error,
    path::Path,
};
#[path = "../../src/factory/fixtures.rs"]
mod fixtures;
#[path = "queue/graph.rs"]
mod graph;
use graph::{Graph, View};

const TASKS: [&str; 3] = ["A", "B", "C"];
fn issue(i: usize) -> u64 {
    if i == 2 { 2 } else { 1 }
}

#[derive(Clone, Default)]
struct World {
    state: Snapshot,
    offline: bool,
    sent: BTreeSet<u64>,
    remote: [Option<&'static str>; 3],
}

impl World {
    fn apply(
        &mut self,
        p: &Policy,
        actor: Actor,
        command: Command,
        delay: u64,
    ) -> Result<(), String> {
        let version = self.state.version;
        let input = Envelope {
            source: "verify".into(),
            id: version.to_string(),
            actor,
            expected: Some(version),
            schema: 1,
            at: self.state.now + delay,
            command,
        };
        self.state = decide(&self.state, &input, p)?.state;
        Ok(())
    }
    fn report(&mut self, p: &Policy, run: u64, report: Report) -> Result<(), String> {
        self.apply(p, Actor::Provider, Command::Observe { run, report }, 0)
    }
    fn project(&self) -> Result<View, String> {
        let mut v = View {
            offline: self.offline,
            approval: ["Absent"; 2],
            phase: ["Waiting"; 3],
            provider: ["None"; 3],
            ..View::default()
        };
        for (&id, item) in &self.state.issues {
            v.approval[id as usize - 1] = match item.phase {
                Phase::Planning => "Agreed",
                Phase::Active | Phase::Candidate | Phase::Verified => "Planned",
                Phase::Cancelling | Phase::Cancelled => "Cancelled",
                _ => return Err(format!("unexpected issue phase {:?}", item.phase)),
            };
        }
        for (i, key) in TASKS.into_iter().enumerate() {
            let Some(task) = self
                .state
                .issues
                .get(&issue(i))
                .and_then(|x| x.tasks.get(key))
            else {
                continue;
            };
            if matches!(task.status, Status::Satisfied(_)) {
                v.phase[i] = "Done";
            }
            for (&id, r) in self.state.runs.iter().filter(|(_, r)| r.key == key) {
                v.generation[i] += 1;
                if i == 1 {
                    let Some(&dep) = r.deps.get("A") else {
                        return Err("missing dispatch dependency".into());
                    };
                    if !matches!(self.state.issues[&1].tasks["A"].status,Status::Satisfied(a) if a==dep)
                    {
                        return Err("wrong evidence generation".into());
                    }
                    v.prerequisite = self
                        .state
                        .runs
                        .range(..=dep)
                        .filter(|(_, x)| x.key == "A")
                        .count();
                }
                if r.stopped.is_some() {
                    continue;
                }
                if v.slot[i] != 0 || task.status != Status::Assigned(id) {
                    return Err("conflicting live claim".into());
                }
                v.slot[i] = r.slot + 1;
                v.phase[i] = if !self.sent.contains(&id) {
                    "Pending"
                } else if r.started.is_some() {
                    "Confirmed"
                } else {
                    "Sent"
                };
                v.provider[i] = self.remote[i].unwrap_or("None");
            }
        }
        Ok(v)
    }
    fn launchable(&self, run: u64) -> bool {
        !self.sent.contains(&run)
            && self
                .state
                .pending
                .values()
                .any(|e| matches!(e,Effect::Launch{run:r,..} if *r==run))
    }
    fn unsent(&self) -> BTreeSet<u64> {
        self.state
            .runs
            .iter()
            .filter(|(id, r)| r.stopped.is_none() && !self.sent.contains(id))
            .map(|(&id, _)| id)
            .collect()
    }

    // Preserve relative ready order, deadlines and recovery barriers. Run
    // numbers are alpha-renamed by (task, generation) in View.
    fn key(&self, v: View) -> (View, [u8; 3], [bool; 3]) {
        let mut order = [0; 3];
        let mut recovering = [false; 3];
        let mut ready = Vec::new();
        for (i, k) in TASKS.iter().enumerate() {
            let t = &self.state.issues[&issue(i)].tasks[*k];
            match t.status {
                Status::Backoff(until) if until > self.state.now => order[i] = 1,
                Status::Ready { seq, .. } => ready.push((seq, i)),
                Status::Assigned(run) => recovering[i] = self.state.recovering.contains(&run),
                _ => {}
            }
        }
        ready.sort();
        for (rank, (_, i)) in ready.into_iter().enumerate() {
            order[i] = rank as u8 + 2;
        }
        (v, order, recovering)
    }
}

fn bootstrap(p: &Policy, g: &Graph) -> Result<World, String> {
    let mut w = World::default();
    if w.project()? != g.init {
        return Err("wrong initial projection".into());
    }
    w.apply(
        p,
        Actor::Dot,
        Command::Capacity {
            limit: 2,
            runners: BTreeMap::from([("worker".into(), 0)]),
        },
        0,
    )?;
    for id in 1..=2 {
        let prev = w.project()?;
        w.apply(p, Actor::Dot, fixtures::agree(id).command, 0)?;
        let agreed = w.project()?;
        if !g.edges[&prev].contains(&agreed) || agreed.approval[id as usize - 1] != "Agreed" {
            return Err("missing agreement".into());
        }
        let mut plan = fixtures::plan();
        plan.tasks = TASKS
            .iter()
            .enumerate()
            .filter(|(i, _)| issue(*i) == u64::from(id))
            .map(|(i, k)| Spec {
                key: k.to_string(),
                kind: Kind::Check,
                runners: vec!["worker".into()],
                deps: if i == 1 {
                    BTreeSet::from(["A".into()])
                } else {
                    BTreeSet::new()
                },
                ..fixtures::spec()
            })
            .collect();
        w.report(p, id.into(), Report::Plan(plan))?;
        let planned = w.project()?;
        if !g.edges[&agreed].contains(&planned) || planned.approval[id as usize - 1] != "Planned" {
            return Err("missing plan".into());
        }
    }
    Ok(w)
}

// One input can admit several runs. Factor out exactly the newly committed
// reservations in run order. Every intermediate arc must exist in TLC.
fn check(g: &Graph, expected: View, old: &World, w: &World) -> Result<View, String> {
    let actual = w.project()?;
    let mut from = expected;
    for (&id, r) in w
        .state
        .runs
        .iter()
        .filter(|(id, _)| !old.state.runs.contains_key(id))
    {
        let i = TASKS
            .iter()
            .position(|k| *k == r.key)
            .ok_or("unknown task")?;
        if !w.launchable(id) {
            return Err("reservation without launch".into());
        }
        let mut to = from;
        to.phase[i] = "Pending";
        to.generation[i] += 1;
        to.slot[i] = r.slot + 1;
        if i == 1 {
            to.prerequisite = actual.prerequisite;
        }
        if !g.edges[&from].contains(&to) {
            return Err(format!("forbidden reservation {from:?} -> {to:?}"));
        }
        from = to;
    }
    if actual != from {
        return Err(format!("expected {from:?}, got {actual:?}"));
    }
    for (i, k) in TASKS.iter().enumerate() {
        let t = &w.state.issues[&issue(i)].tasks[*k];
        let enabled = actual.approval[issue(i) as usize - 1] == "Planned";
        if let Some(run) = t.last {
            if w.launchable(run) != (enabled && actual.phase[i] == "Pending") {
                return Err(format!("unexpected outbox for {k}"));
            }
        }
        if w.state.recovering.is_empty()
            && enabled
            && !matches!(t.status,Status::Backoff(d) if d>w.state.now)
            && g.edges[&actual]
                .iter()
                .any(|s| s.generation[i] > actual.generation[i])
        {
            return Err(format!("omitted eligible reservation {k}"));
        }
    }
    Ok(actual)
}

fn execute(w: &mut World, p: &Policy, v: View, next: View) -> Result<(), String> {
    if next.offline != v.offline {
        w.offline = next.offline;
        if !w.offline {
            w.apply(
                p,
                Actor::Provider,
                Command::Restart { unsent: w.unsent(), execution: None },
                0,
            )?;
        }
        return Ok(());
    }
    if let Some(i) = (0..2).find(|&i| v.approval[i] != next.approval[i]) {
        return w.apply(p, Actor::Dot, Command::Cancel(i as u64 + 1), 0);
    }
    let i = (0..3)
        .find(|&i| v.phase[i] != next.phase[i] || v.provider[i] != next.provider[i])
        .ok_or("unknown TLC arc")?;
    let run = w.state.issues[&issue(i)].tasks[TASKS[i]]
        .last
        .ok_or("missing run")?;
    match (v.phase[i], next.phase[i]) {
        ("Pending", "Sent") => {
            if !w.launchable(run) || !w.sent.insert(run) {
                return Err("missing or duplicate launch".into());
            }
        }
        ("Pending", "Waiting") => w.report(p, run, Report::Cancelled)?,
        ("Sent", "Confirmed") => w.report(
            p,
            run,
            Report::Started {
                session: format!("s{run}"),
                model: Model::Luna,
            },
        )?,
        (_, "Waiting" | "Done") => {
            w.remote[i] = None;
            if next.phase[i] == "Done" {
                w.report(p, run, Report::Submitted)?;
                let key = w
                    .state
                    .pending
                    .iter()
                    .find_map(|(k, e)| {
                        matches!(e,Effect::Check{run:r,..} if *r==run).then_some(k.clone())
                    })
                    .ok_or("missing verification effect")?;
                w.apply(
                    p,
                    Actor::Provider,
                    Command::Receipt {
                        key,
                        result: Receipt::Verified { candidate: None },
                    },
                    0,
                )?;
            } else {
                let report = if v.generation[i] == 1 {
                    Report::Transient
                } else {
                    Report::Blocked("bounded attempts".into())
                };
                w.report(p, run, report)?;
            }
        }
        _ => w.remote[i] = Some(next.provider[i]),
    }
    Ok(())
}

// The environment cannot manufacture a provider observation before send.
// Check input guards independently of the spec-driven positive steps so a
// missing cancellation edge or an erroneously enabled command is detected.
fn guards(g: &Graph, v: View, w: &World, p: &Policy) -> Result<(), String> {
    let out = &g.edges[&v];
    if !out.contains(&v) || !out.iter().any(|s| s.offline != w.offline) {
        return Err("missing stutter or crash/restart edge".into());
    }
    for (&run, r) in &w.state.runs {
        if r.key == "plan" || r.stopped.is_some() {
            continue;
        }
        let i = TASKS
            .iter()
            .position(|&k| k == r.key)
            .ok_or("unexpected active task")?;
        let count = w
            .state
            .pending
            .values()
            .filter(|e| matches!(e,Effect::Launch{run:id,..} if *id==run))
            .count();
        // Independently enumerate the trusted environment's possible observations.
        // A running provider may exit during downtime. Only an online coordinator
        // can record a receipt. Cancellation collapses successful and failed exits.
        let remote = w.remote[i];
        let sent = w.sent.contains(&run);
        let draining = r.phase == RunPhase::Draining;
        let controls = [
            (
                "start",
                sent && remote.is_none(),
                out.iter()
                    .any(|s| s.provider[i] != v.provider[i] && s.provider[i] == "Running"),
            ),
            (
                "exit",
                remote == Some("Running"),
                out.iter()
                    .any(|s| s.provider[i] != v.provider[i] && s.provider[i] == "Exited"),
            ),
            (
                "lookup",
                !w.offline && remote == Some("Running") && r.started.is_none(),
                out.iter()
                    .any(|s| s.phase[i] != v.phase[i] && s.phase[i] == "Confirmed"),
            ),
            (
                "success",
                !w.offline && remote == Some("Exited") && !draining,
                out.iter().any(|s| s.phase[i] == "Done"),
            ),
            (
                "release",
                !w.offline && (remote == Some("Exited") || !sent && draining),
                out.iter().any(|s| s.phase[i] == "Waiting"),
            ),
        ];
        for (action, concrete, spec) in controls {
            if concrete != spec {
                return Err(format!(
                    "{action} enabledness mismatch for {run}: concrete={concrete} TLC={spec}"
                ));
            }
        }
        if count > 1 {
            return Err(format!("duplicated launch for {run}"));
        }
        if !v.offline
            && w.launchable(run)
                != out
                    .iter()
                    .any(|to| v.phase[i] == "Pending" && to.phase[i] == "Sent")
        {
            return Err(format!("send enabledness mismatch for {run}"));
        }
    }
    if v.offline {
        return Ok(());
    }
    for i in 0..2 {
        let can_cancel = out.iter().any(|to| to.approval[i] != v.approval[i]);
        if !can_cancel {
            let mut trial = w.clone();
            if trial
                .apply(p, Actor::Dot, Command::Cancel(i as u64 + 1), 0)
                .is_ok()
            {
                return Err(format!("unexpected cancellation of issue {}", i + 1));
            }
        }
    }
    if w.clone()
        .apply(p, Actor::Worker, Command::Cancel(1), 0)
        .is_ok()
    {
        return Err("worker cancellation accepted".into());
    }
    Ok(())
}

fn explore(g: &Graph, capacity: u32) -> Result<(usize, usize, usize), String> {
    let mut p = fixtures::policy();
    p.runners
        .insert("worker".into(), p.runners["local"].clone());
    let initial = bootstrap(&p, g)?;
    let mut w = initial.clone();
    w.apply(
        &p,
        Actor::Dot,
        Command::Capacity {
            limit: capacity,
            runners: BTreeMap::new(),
        },
        0,
    )?;
    let start = check(g, initial.project()?, &initial, &w)?;
    let mut seen = HashSet::from([w.key(start)]);
    let mut arcs = 0;
    let mut stutters = 0;
    let mut queue = VecDeque::from([(w, start, Vec::<String>::new())]);
    while let Some((w, v, path)) = queue.pop_front() {
        guards(g, v, &w, &p).map_err(|e| format!("capacity={capacity} replay={path:?}: {e}"))?;
        let mut step = |name: String,
                        expected: View,
                        act: &dyn Fn(&mut World) -> Result<(), String>|
         -> Result<(), String> {
            let mut to = w.clone();
            let view = act(&mut to)
                .and_then(|_| check(g, expected, &w, &to))
                .map_err(|e| format!("capacity={capacity} replay={path:?} then {name}: {e}"))?;
            arcs += 1;
            if view == v {
                stutters += 1;
            }
            if seen.insert(to.key(view)) {
                let mut replay = path.clone();
                replay.push(name);
                queue.push_back((to, view, replay));
            }
            Ok(())
        };
        for &next in &g.edges[&v] {
            // Reservations belong to the preceding reducer command. Delayed
            // admissions are checked at deadline or barrier clearance instead.
            if next == v || next.generation != v.generation {
                continue;
            }
            step(format!("{next:?}"), next, &|to| execute(to, &p, v, next))?;
        }
        if v.offline {
            continue;
        }
        step("tick +30".into(), v, &|to| {
            to.apply(&p, Actor::Provider, Command::Tick, 30)
        })?;
        for (&id, r) in &w.state.runs {
            if r.key == "plan" {
                continue;
            }
            if r.stopped.is_some() {
                step(format!("stale stop {id}"), v, &|to| {
                    to.report(&p, id, Report::Transient)
                })?;
            } else if w.sent.contains(&id) {
                step(format!("unknown {id}"), v, &|to| {
                    to.report(&p, id, Report::Unknown)
                })?;
            }
        }
    }
    Ok((seen.len(), arcs, stutters))
}

pub fn verify(root: &Path, jar: &Path) -> Result<String, Box<dyn Error>> {
    let mut summaries = Vec::new();
    for capacity in 0..=2 {
        let graph = graph::load(root, jar, capacity)?;
        let counts = explore(&graph, capacity)?;
        if counts != [(8, 16, 4), (4416, 20869, 10682), (23846, 133932, 59830)][capacity as usize] {
            return Err(format!("Queue{capacity} refinement coverage changed: {counts:?}").into());
        }
        summaries.push(format!(
            "Queue{capacity} refinement: {} states, {} transitions, {} stutters",
            counts.0, counts.1, counts.2
        ));
    }
    Ok(summaries.join("\n"))
}
