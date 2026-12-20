//! Deterministic factory transitions. Use store::Store for durable ingestion.
//! Only trusted adapters may construct provider observations and Dot commands.
//! All deadlines are seconds on the recorded logical clock.
pub mod agents;
pub mod codex;
pub mod github;
pub mod meter;
pub mod runtime;
pub mod service;
pub mod wake;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
mod routing;
pub use routing::*;
mod plan;
pub use plan::*;
mod delivery;
mod queue;
pub use delivery::*;
#[cfg(test)]
mod fixtures;
pub mod store;
#[derive(Default, Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Snapshot {
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub reconciliations: BTreeMap<String, reconcile::Claim>,
    pub capacity: Option<(u32, BTreeMap<String, u32>)>,
    pub usage: Usage,
    pub feedback: BTreeMap<u64, String>,
    pub paused: BTreeSet<u64>,
    pub ordinal: u32,
    pub links: BTreeMap<String, u64>,
    pub recovering: BTreeSet<u64>,
    /// Waiting for a human response still occupies the worker's slot.
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    pub attention: BTreeSet<u64>,
    pub version: u64,
    pub now: u64,
    pub project: String,
    pub issues: BTreeMap<u64, Issue>,
    pub runs: BTreeMap<u64, Run>,
    pub pending: BTreeMap<String, Effect>,
    pub ledger: Ledger,
    pub proposals: BTreeMap<String, String>,
    /// Durable owner rejection decisions, keyed by their stable reference.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub rejections: BTreeMap<String, Rejection>,
    #[serde(skip)]
    events: Vec<String>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rejection {
    pub idea: String,
    pub rationale: String,
    /// UTC calendar date derived from the original durable decision timestamp.
    pub decided_on: String,
    pub proposal: Option<String>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Issue {
    #[serde(default, skip_serializing_if = "Routing::is_empty")]
    pub routing: Routing,
    /// Resolved policy used to interpret the accepted graph.
    pub policy_digest: String,
    pub previous_decisions: BTreeSet<String>,
    pub intent: Intent,
    pub digest: String,
    pub decision: String,
    pub priority: u8,
    pub head: String,
    pub phase: Phase,
    pub tasks: BTreeMap<String, Task>,
    pub revision: u64,
    pub graph: Option<String>,
    pub pr: Option<String>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Phase {
    Planning,
    Active,
    Verified,
    Candidate,
    Merging,
    Merged(String),
    Blocked(String),
    Cancelling,
    Cancelled,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Task {
    pub spec: Spec,
    pub status: Status,
    pub last: Option<u64>,
    pub retries: u32,
    pub repairs: u32,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Status {
    Waiting,
    Ready { since: u64, seq: u64 },
    Assigned(u64),
    Checking(u64),
    Integrating(u64),
    Satisfied(u64),
    Backoff(u64),
    Blocked(String),
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Run {
    pub waited: u64,
    pub quarantine: Option<String>,
    pub issue: u64,
    pub key: String,
    pub runner: String,
    pub slot: u32,
    pub parent: Option<u64>,
    pub session: Option<String>,
    pub model: Model,
    pub resources: BTreeSet<String>,
    pub phase: RunPhase,
    pub assigned: u64,
    pub started: Option<u64>,
    pub stopped: Option<u64>,
    pub revision: u64,
    pub deps: BTreeMap<String, u64>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum RunPhase {
    Launching,
    Running,
    Unknown,
    Escalated,
    Draining,
    Stopped(String),
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Report {
    Started { session: String, model: Model },
    Unknown,
    Escalate,
    Submitted,
    Transient,
    Blocked(String),
    Cancelled,
    Plan(Plan),
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Effect {
    Launch {
        run: u64,
        issue: u64,
        spec: Box<Spec>,
        runner: String,
        head: String,
        resume: Option<String>,
    },
    Observe {
        run: u64,
    },
    Cancel {
        run: u64,
    },
    Check {
        run: u64,
        parent: String,
    },
    Publish {
        run: u64,
        parent: String,
        candidate: String,
    },
    Pr {
        issue: u64,
        head: String,
    },
    Gate {
        issue: u64,
        head: String,
    },
    Merge {
        issue: u64,
        head: String,
        base: String,
        pr: String,
    },
    Release(ReleaseEffect),
}
mod usage;
pub use usage::*;
mod integration;
pub mod reconcile;
mod recovery;
pub use recovery::Recovery;
#[cfg(test)]
mod model;
#[cfg(test)]
mod tests;

#[derive(Copy, Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Actor {
    Reconciler,
    Dot,
    Provider,
    Worker,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Envelope {
    pub source: String,
    pub id: String,
    pub actor: Actor,
    pub expected: Option<u64>,
    pub at: u64,
    pub schema: u32,
    pub command: Command,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Transition {
    pub state: Snapshot,
    pub events: Vec<String>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Command {
    ReconcileIssueHead {
        request: reconcile::Request,
        observed_base: Option<String>,
    },
    Tick,
    Recover,
    Restart {
        unsent: BTreeSet<u64>,
    },
    Propose {
        key: String,
        text: String,
    },
    Reject {
        decision: String,
        proposal: Option<String>,
        idea: String,
        rationale: String,
    },
    SetTaskModel {
        issue: u64,
        key: String,
        route: Route,
    },
    Agree {
        #[serde(default, skip_serializing_if = "Routing::is_empty")]
        routing: Routing,
        issue: u64,
        intent: Intent,
        digest: String,
        decision: String,
        priority: u8,
        head: String,
        proposal: Option<String>,
    },
    Amend {
        issue: u64,
        intent: Intent,
        decision: String,
        digest: String,
    },
    Revise {
        issue: u64,
        plan: Plan,
    },
    Hold {
        issue: u64,
        reason: String,
    },
    RecoverTask {
        issue: u64,
        key: String,
        run: u64,
        action: Recovery,
    },
    Resolve {
        issue: u64,
        key: Option<String>,
        reason: String,
    },
    Cancel(u64),
    CancelObserved {
        issue: u64,
        unsent: BTreeSet<String>,
    },
    Capacity {
        limit: u32,
        runners: BTreeMap<String, u32>,
    },
    Observe {
        run: u64,
        report: Report,
    },
    Attention {
        run: u64,
        waiting: bool,
    },
    Usage(Sample),
    Receipt {
        key: String,
        result: Receipt,
    },
    /// Derived by Store under the writer lock when no merge request has left.
    WithdrawMerge {
        issue: u64,
        operation: String,
        key: String,
        reason: String,
    },
    ContinueArtifact {
        issue: u64,
        run: u64,
        reason: String,
    },
    Feedback {
        issue: u64,
        key: String,
        reason: String,
    },
    Release(ReleaseInput),
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Receipt {
    PrClosed,
    Failed(String),
    Verified {
        candidate: Option<String>,
    },
    Published(String),
    LostRace,
    PullRequest(String),
    Evidence {
        base: String,
        checks: BTreeSet<String>,
        acceptance: BTreeSet<String>,
        protected: bool,
        verified_tasks: BTreeMap<String, u64>,
    },
    BaseChanged,
    Merged(String),
    Unknown,
    Absent,
}
fn require(ok: bool, msg: &str) -> Result<(), String> {
    if ok {
        Ok(())
    } else {
        Err(msg.into())
    }
}
fn nonempty(s: &str) -> bool {
    !s.trim().is_empty()
}
fn valid_reference(s: &str) -> bool {
    (1..=128).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}
fn utc_date(seconds: u64) -> Result<String, String> {
    let days = i64::try_from(seconds / 86_400).map_err(|_| "decision date out of range")?;
    let z = days
        .checked_add(719_468)
        .ok_or("decision date out of range")?;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let mut year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = mp + if mp < 10 { 3 } else { -9 };
    year += if month <= 2 { 1 } else { 0 };
    if !(1..=9999).contains(&year) {
        return Err("decision date out of range".into());
    }
    Ok(format!("{year:04}-{month:02}-{day:02}"))
}

impl Task {
    fn new(spec: Spec) -> Self {
        Self {
            spec,
            status: Status::Waiting,
            last: None,
            retries: 0,
            repairs: 0,
        }
    }
}
impl Snapshot {
    pub fn claims(&self) -> Vec<(String, u32)> {
        self.runs
            .values()
            .filter(|r| r.stopped.is_none())
            .map(|r| (format!("{}/{}", r.issue, r.key), r.slot))
            .collect()
    }
    fn emit(&mut self, e: Effect) {
        let kind = match e {
            Effect::Launch { .. } => "launch",
            Effect::Cancel { .. } => "cancel",
            Effect::Observe { .. } => "observe",
            Effect::Check { .. } => "check",
            Effect::Publish { .. } => "publish",
            Effect::Pr { .. } => "pr",
            Effect::Gate { .. } => "gate",
            Effect::Merge { .. } => "merge",
            Effect::Release(_) => "release",
        };
        let key = format!(
            "{}/{:020}/{:010}/{}",
            self.project, self.version, self.ordinal, kind
        );
        self.ordinal = self.ordinal.saturating_add(1);
        self.pending.insert(key, e);
    }
    fn consumed(&self, decision: &str) -> bool {
        self.issues
            .values()
            .any(|i| i.decision == decision || i.previous_decisions.contains(decision))
    }
    pub fn rejects_idea(&self, idea: &str) -> bool {
        let intent = Intent::from_proposal(idea).ok();
        self.rejections.values().any(|rejection| {
            rejection.idea == idea
                || intent.as_ref().is_some_and(|intent| {
                    Intent::from_proposal(&rejection.idea).is_ok_and(|rejected| rejected == *intent)
                })
        })
    }
    pub fn rejection_conflicts(&self, decision: &str, proposal: Option<&str>) -> bool {
        self.rejections.contains_key(decision)
            || self.issues.values().any(|issue| {
                issue.decision == decision || issue.previous_decisions.contains(decision)
            })
            || proposal.is_some_and(|key| {
                self.rejections
                    .values()
                    .any(|rejection| rejection.proposal.as_deref() == Some(key))
            })
    }
    pub fn rejects_proposal(&self, key: &str, idea: &str) -> bool {
        self.rejections
            .values()
            .any(|rejection| rejection.proposal.as_deref() == Some(key))
            || self.rejects_idea(idea)
    }
    pub fn rejects_decision(
        &self,
        decision: &str,
        proposal: Option<&str>,
        intent: &Intent,
    ) -> bool {
        self.rejections.contains_key(decision)
            || self.rejections.values().any(|rejection| {
                rejection
                    .proposal
                    .as_deref()
                    .is_some_and(|key| proposal == Some(key))
                    || proposal
                        .and_then(|key| self.proposals.get(key))
                        .is_some_and(|text| text == &rejection.idea)
                    || Intent::from_proposal(&rejection.idea).is_ok_and(|old| old == *intent)
            })
    }
    fn get(&mut self, id: u64) -> Result<&mut Issue, String> {
        self.issues
            .get_mut(&id)
            .ok_or_else(|| "unknown issue".into())
    }
    fn accept(&mut self, id: u64, mut plan: Plan, p: &Policy) -> Result<(), String> {
        let i = self.get(id)?;
        let result = i
            .routing
            .route_plan(&mut plan)
            .and_then(|()| plan.validate(p, &i.intent));
        match result {
            Err(reason) => {
                i.phase = Phase::Blocked(reason.clone());
                self.events
                    .push(format!("Dot: issue {id} invalid plan {reason}"));
            }
            Ok(graph) => {
                if i.graph.as_ref() == Some(&graph) {
                    return Ok(());
                }
                i.revision = i.revision.checked_add(1).ok_or("revision overflow")?;
                i.graph = Some(graph);
                i.phase = Phase::Active;
                i.tasks = plan
                    .tasks
                    .into_iter()
                    .map(|s| (s.key.clone(), Task::new(s)))
                    .collect();
                self.events.push(format!("issue {id} plan accepted"));
            }
        }
        Ok(())
    }
    fn reconcile(&mut self, p: &Policy, unsent: &BTreeSet<u64>) -> Result<(), String> {
        let active: Vec<_> = self
            .runs
            .iter()
            .filter(|(_, r)| r.stopped.is_none())
            .map(|(&k, _)| k)
            .collect();
        for run in active {
            if unsent.contains(&run) {
                continue;
            }
            self.recovering.insert(run);
            self.observe(p, run, Report::Unknown)?;
        }
        Ok(())
    }
}

pub fn decide(state: &Snapshot, input: &Envelope, p: &Policy) -> Result<Transition, String> {
    use Command::*;
    p.validate()?;
    require(
        input.schema == 1 && nonempty(&input.id) && nonempty(&input.source),
        "invalid envelope",
    )?;
    require(
        state.version == 0 || state.project == p.project,
        "wrong project",
    )?;
    require(
        input.expected.is_none_or(|v| v == state.version),
        "stale version",
    )?;
    let privileged = match &input.command {
        Propose { .. } => false,
        Amend { .. } | ContinueArtifact { .. } => true,
        Agree { .. }
        | Reject { .. }
        | SetTaskModel { .. }
        | Revise { .. }
        | Hold { .. }
        | RecoverTask { .. }
        | Resolve { .. }
        | Cancel(_)
        | CancelObserved { .. }
        | Capacity { .. } => true,
        Release(r) => r.privileged(),
        _ => false,
    };
    require(
        input.actor != Actor::Reconciler || matches!(input.command, ReconcileIssueHead { .. }),
        "reconciler is scoped",
    )?;
    if !matches!(input.command, Propose { .. }) {
        require(
            input.actor
                == if matches!(input.command, ReconcileIssueHead { .. }) {
                    Actor::Reconciler
                } else if privileged {
                    Actor::Dot
                } else {
                    Actor::Provider
                },
            "unauthorized",
        )?;
    }
    if matches!(input.command, Feedback { .. } | WithdrawMerge { .. })
        || privileged && !matches!(input.command, Agree { .. })
    {
        require(input.expected.is_some(), "expected version required")?;
    }
    if let Reject {
        decision,
        proposal,
        idea,
        rationale,
    } = &input.command
    {
        require(
            valid_reference(decision)
                && proposal.as_ref().is_none_or(|key| valid_reference(key))
                && nonempty(idea)
                && idea.len() <= 4096
                && nonempty(rationale)
                && rationale.len() <= 1024,
            "invalid rejection",
        )?;
        require(
            !state.consumed(decision) && !state.rejections.contains_key(decision),
            "decision reference already used",
        )?;
        let proposed_intent = Intent::from_proposal(idea).ok();
        require(!state.rejects_idea(idea), "idea already rejected")?;
        require(
            !proposed_intent
                .as_ref()
                .is_some_and(|intent| state.issues.values().any(|issue| issue.intent == *intent)),
            "idea is already approved",
        )?;
        if let Some(key) = proposal {
            require(
                !state.links.contains_key(key)
                    && state.proposals.get(key) == Some(idea)
                    && !state
                        .rejections
                        .values()
                        .any(|old| old.proposal.as_deref() == Some(key)),
                "proposal is unavailable or changed",
            )?;
        } else {
            require(
                !state.proposals.values().any(|text| text == idea),
                "existing proposal must be rejected by key",
            )?;
        }
        let mut next = state.clone();
        next.project = p.project.clone();
        next.version = state.version.checked_add(1).ok_or("version overflow")?;
        next.ordinal = 0;
        next.now = state.now.max(input.at);
        next.rejections.insert(
            decision.clone(),
            Rejection {
                idea: idea.clone(),
                rationale: rationale.clone(),
                decided_on: utc_date(input.at)?,
                proposal: proposal.clone(),
            },
        );
        // Rejections are durable facts. They deliberately produce no public
        // event, scheduler refill, outbox effect, or release transition.
        return Ok(Transition {
            state: next,
            events: Vec::new(),
        });
    }
    let mut s = state.clone();
    s.project = p.project.clone();
    s.version = s.version.checked_add(1).ok_or("version overflow")?;
    s.ordinal = 0;
    s.now = s.now.max(input.at);
    if let ReconcileIssueHead {
        request,
        observed_base,
    } = &input.command
    {
        require(input.at == state.now, "host cannot advance clock")?;
        reconcile::transition(&mut s, input, request, observed_base.clone())?;
        let events = std::mem::take(&mut s.events);
        return Ok(Transition { state: s, events });
    }
    if !matches!(input.command, Restart { .. }) && state.version > 0 && s.now - state.now > 3600
        || matches!(input.command, Recover)
    {
        s.reconcile(p, &BTreeSet::new())?;
    }
    let mut release = None;
    match input.command.clone() {
        Tick | Recover => {}
        CancelObserved { issue, unsent } => {
            s.pending.retain(|key, _| !unsent.contains(key));
            s.control(p, Cancel(issue))?;
        }
        Capacity { limit, runners } => {
            require(
                limit <= p.limit
                    && runners
                        .iter()
                        .all(|(k, v)| p.runners.get(k).is_some_and(|r| *v <= r.limit)),
                "capacity above trusted ceiling",
            )?;
            s.capacity = Some((limit, runners));
        }
        Restart { unsent } => s.reconcile(p, &unsent)?,
        Propose { key, text } => {
            require(nonempty(&key) && nonempty(&text), "empty proposal")?;
            require(!s.rejects_proposal(&key, &text), "proposal was rejected")?;
            if !s.proposals.contains_key(&key) {
                s.events.push(format!("proposal {key} submitted"));
            }
            require(
                s.proposals
                    .insert(key, text.clone())
                    .is_none_or(|old| old == text),
                "proposal conflict",
            )?;
        }
        SetTaskModel { issue, key, route } => s.set_task_model(p, issue, key, route)?,
        Agree {
            routing,
            issue,
            intent,
            digest,
            decision,
            priority,
            head,
            proposal,
        } => {
            intent.validate()?;
            routing.validate(p)?;
            require(
                nonempty(&decision) && nonempty(&head) && priority <= 3 && hash(&intent) == digest,
                "invalid agreement",
            )?;
            require(
                !s.rejects_decision(&decision, proposal.as_deref(), &intent),
                "agreement was rejected",
            )?;
            if let Some(k) = proposal {
                require(
                    s.proposals.contains_key(&k)
                        && s.links.insert(k, issue).is_none_or(|v| v == issue),
                    "invalid proposal link",
                )?;
            }
            if let Some(i) = s.issues.get(&issue) {
                require(
                    i.decision == decision && i.digest == digest && i.routing == routing,
                    "issue already exists",
                )?;
            } else {
                require(!s.consumed(&decision), "agreement consumed")?;
                s.issues.insert(
                    issue,
                    Issue {
                        previous_decisions: BTreeSet::new(),
                        policy_digest: hash(p),
                        intent,
                        digest,
                        priority,
                        decision,
                        head,
                        phase: Phase::Planning,
                        tasks: BTreeMap::from([(
                            p.planner.key.clone(),
                            Task::new(routing.planner(p)),
                        )]),
                        routing,
                        revision: 0,
                        graph: None,
                        pr: None,
                    },
                );
                s.events.push(format!("issue {issue} agreed"));
            }
        }
        Observe { run, report } => {
            require(s.runs.contains_key(&run), "unknown run")?;
            s.recovering.remove(&run);
            s.observe(p, run, report)?;
        }
        Attention { run, waiting } => {
            let r = s.runs.get(&run).ok_or("unknown run")?;
            require(
                r.phase == RunPhase::Running
                    && r.stopped.is_none()
                    && r.session.as_deref().is_some_and(nonempty)
                    && s.issues.get(&r.issue).is_some_and(|i| {
                        i.revision == r.revision
                            && i.tasks
                                .get(&r.key)
                                .is_some_and(|t| t.status == Status::Assigned(run))
                    }),
                "attention requires a bound running assignment",
            )?;
            if waiting {
                if s.attention.insert(run) {
                    s.events.push(format!("Dot: run {run} awaiting input"));
                }
            } else {
                s.clear_attention(run);
            }
        }
        Usage(sample) => {
            require(s.runs.contains_key(&sample.run), "unknown run")?;
            s.usage.record(sample)?;
        }
        Receipt { key, result } => s.receive(p, key, result)?,
        WithdrawMerge {
            issue,
            operation,
            key,
            reason,
        } => {
            require(
                matches!(s.pending.remove(&operation),Some(Effect::Merge{issue:id,..}) if issue==id),
                "obsolete merge",
            )?;
            let i = s.get(issue)?;
            require(i.phase == Phase::Merging, "not merging")?;
            i.phase = Phase::Candidate;
            s.repair(p, issue, key, reason)?;
        }
        RecoverTask {
            issue,
            key,
            run,
            action,
        } => {
            let control = s.recovery_command(issue, &key, run, &action)?;
            s.control(p, control)?;
            if let Recovery::Revise { proposal, .. } = action {
                s.links.insert(proposal, issue);
            }
        }
        ContinueArtifact { issue, run, reason } => {
            let attempt = s.runs.get(&run).ok_or("missing artifact run")?;
            let current = s.issues.get(&issue).ok_or("missing issue")?;
            require(
                current.intent.artifact.is_some()
                    && current.phase == Phase::Verified
                    && current.pr.is_none()
                    && !s.paused.contains(&issue)
                    && attempt.issue == issue
                    && attempt.revision == current.revision
                    && current
                        .tasks
                        .get(&attempt.key)
                        .is_some_and(|t| t.status == Status::Satisfied(run) && t.last == Some(run))
                    && reason.len() <= 4096,
                "not a current artifact",
            )?;
            let key = attempt.key.clone();
            s.repair(p, issue, key, reason)?;
        }
        Feedback { issue, key, reason } => s.repair(p, issue, key, reason)?,
        Release(r) => release = Some(r),
        cmd => s.control(p, cmd)?,
    }
    s.advance()?;
    if s.recovering.is_empty() {
        s.refill(p)?;
    }
    reconcile::fence(state, &s)?;
    let idle = s.claims().is_empty()
        && s.issues.values().all(|i| {
            matches!(
                i.phase,
                Phase::Merged(_) | Phase::Verified | Phase::Cancelled | Phase::Blocked(_)
            ) || i.tasks.values().all(|t| {
                matches!(
                    t.status,
                    Status::Blocked(_) | Status::Satisfied(_) | Status::Waiting
                )
            }) && i
                .tasks
                .values()
                .any(|t| matches!(t.status, Status::Blocked(_)))
        });
    let (effect, events) = s.ledger.step(s.now, idle, p, release)?;
    if effect.is_some() || !s.ledger.pending() {
        s.pending.retain(|_, e| !matches!(e, Effect::Release(_)));
    }
    if let Some(e) = effect {
        s.emit(Effect::Release(e));
    }
    s.events.extend(events);
    require(s.ordinal < u32::MAX, "too many effects")?;
    let events = std::mem::take(&mut s.events);
    Ok(Transition { state: s, events })
}

#[cfg(test)]
mod control_tests;
