//! One project per database. The snapshot is a materialized view of the ordered
//! inbox. Retain responses (including rejections) for exact retries. Only active
//! claims and sendable effects are indexed separately.
use super::*;
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use std::{path::Path, time::Duration};

#[cfg(test)]
mod reviewed_repair;
mod artifacts;
mod launch;
pub use artifacts::artifact_visible;
pub mod cutover;
mod epochs;
mod guard;
pub mod service;
mod subscriptions;
mod throughput;
pub use throughput::simulator_metrics;
pub use guard::Incident;

const SCHEMA: &str = "
CREATE TABLE project(singleton INTEGER PRIMARY KEY CHECK(singleton=1),
    policy TEXT NOT NULL, snapshot TEXT NOT NULL);
CREATE TABLE inbox(seq INTEGER PRIMARY KEY, source TEXT NOT NULL, id TEXT NOT NULL,
    request TEXT NOT NULL, observed TEXT NOT NULL, response TEXT NOT NULL, UNIQUE(source,id));
CREATE TABLE events(seq INTEGER PRIMARY KEY, cause INTEGER NOT NULL REFERENCES inbox(seq),
    revision INTEGER NOT NULL, at INTEGER NOT NULL, summary TEXT NOT NULL);
CREATE TABLE claims(task TEXT PRIMARY KEY NOT NULL, slot INTEGER NOT NULL UNIQUE);
CREATE TABLE outbox(key TEXT PRIMARY KEY NOT NULL, cause INTEGER NOT NULL REFERENCES inbox(seq),
    effect TEXT NOT NULL, launch TEXT UNIQUE, sent INTEGER NOT NULL DEFAULT 0, retired INTEGER NOT NULL DEFAULT 0);
CREATE INDEX active ON outbox(sent,cause,key) WHERE retired=0;
PRAGMA user_version=1;";

#[derive(Debug, Clone, Eq, PartialEq, serde::Serialize)]
pub struct Event {
    pub sequence: u64,
    pub revision: u64,
    pub at: u64,
    pub summary: String,
}

pub struct Store {
    conn: Connection,
    policy: Policy,
}

impl Store {
    pub fn next_actions(&self, s: &Snapshot) -> Vec<NextAction> {
        s.next_actions(&self.policy)
    }
    pub(super) fn check_carried(&self, s:&Snapshot, run:u64, x:&reconcile::Resolution) -> Result<(),String> {
        reconcile::carried::authenticate(&self.conn,s,run,x,false)
    }

    pub(super) fn check_intermediate(
        &self,
        state: &Snapshot,
        run: u64,
        x: &reconcile::Resolution,
    ) -> Result<(), String> {
        if let Some(chain) = &x.intermediate {
            chain.authenticate(&self.conn, state, run, x, false)?;
        }
        Ok(())
    }
}

fn check_pin(conn: &Connection, expected: &str) -> Result<(), String> {
    let matches: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM service_config WHERE singleton=1 AND digest=?)",
            [expected],
            |row| row.get(0),
        )
        .map_err(error)?;
    require(matches, "service pin mismatch")
}
fn error(e: impl std::fmt::Display) -> String {
    e.to_string()
}

fn read(conn: &Connection) -> Result<Snapshot, String> {
    let bytes: String = conn
        .query_row("SELECT snapshot FROM project WHERE singleton=1", [], |r| {
            r.get(0)
        })
        .map_err(error)?;
    serde_json::from_str(&bytes).map_err(error)
}

/// Check the indexes against the authoritative snapshot in the same transaction.
/// A missing claim or effect must never look like spare capacity on restart.
fn verified(conn: &Connection) -> Result<Snapshot, String> {
    let state = read(conn)?;
    let mut claims = conn
        .prepare("SELECT task,slot FROM claims")
        .map_err(error)?;
    let rows = claims
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .map_err(error)?;
    let indexed = rows
        .collect::<rusqlite::Result<BTreeSet<(String, u32)>>>()
        .map_err(error)?;
    if indexed != state.claims().into_iter().collect() {
        return Err("claim index disagrees with snapshot".into());
    }
    let mut stmt = conn
        .prepare("SELECT key,effect FROM outbox WHERE retired=0")
        .map_err(error)?;
    let rows = stmt
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
        .map_err(error)?;
    let mut count = 0;
    for row in rows {
        let (key, json) = row.map_err(error)?;
        if state.pending.get(&key) != Some(&serde_json::from_str(&json).map_err(error)?) {
            return Err("stale effect".into());
        }
        count += 1;
    }
    if count != state.pending.len() {
        return Err("missing pending effect".into());
    }
    Ok(state)
}

fn sent(conn: &Connection, key: &str) -> Result<bool, String> {
    conn.query_row(
        "SELECT sent FROM outbox WHERE key=? AND retired=0",
        [key],
        |r| r.get(0),
    )
    .map_err(error)
}

fn sendable(state: &Snapshot, effect: &Effect) -> bool {
    let issue = match effect {
        Effect::Observe { .. } | Effect::Cancel { .. } => return true,
        _ if !state.recovering.is_empty() => return false,
        Effect::Launch { issue, .. }
        | Effect::Gate { issue, .. }
        | Effect::Pr { issue, .. }
        | Effect::Merge { issue, .. } => issue,
        Effect::Check { run, .. } | Effect::Publish { run, .. } => {
            let Some(r) = state.runs.get(run) else {
                return false;
            };
            &r.issue
        }
        Effect::Release(_) => return true,
    };
    !state.paused.contains(issue)
        && state.issues.get(issue).is_some_and(|i| {
            !matches!(
                i.phase,
                Phase::Cancelling | Phase::Cancelled | Phase::Merged(_) | Phase::Blocked(_)
            )
        })
}

impl Store {
    pub fn open(path: &Path, policy: Policy) -> Result<Self, String> {
        Self::connect(path, policy, true)
    }

    pub fn open_existing(path: &Path, policy: Policy) -> Result<Self, String> {
        Self::connect(path, policy, false)
    }

    fn connect(path: &Path, policy: Policy, create: bool) -> Result<Self, String> {
        policy.validate()?;
        use rusqlite::OpenFlags;
        let mut flags = OpenFlags::SQLITE_OPEN_READ_WRITE;
        if create {
            flags |= OpenFlags::SQLITE_OPEN_CREATE;
        }
        let mut conn = Connection::open_with_flags(path, flags).map_err(error)?;
        conn.busy_timeout(Duration::from_secs(5)).map_err(error)?;
        conn.execute_batch(
            "PRAGMA foreign_keys=ON; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;",
        )
        .map_err(error)?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        let version: u32 = tx
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .map_err(error)?;
        let pinned = serde_json::to_string(&policy).map_err(error)?;
        match version {
            0 if create => {
                if tx
                    .query_row("SELECT EXISTS(SELECT 1 FROM sqlite_schema)", [], |r| {
                        r.get::<_, bool>(0)
                    })
                    .map_err(error)?
                {
                    return Err("unrecognized database".into());
                }
                tx.execute_batch(SCHEMA).map_err(error)?;
                tx.execute_batch(subscriptions::SCHEMA).map_err(error)?;
                tx.execute(
                    "INSERT INTO project VALUES(1,?,?)",
                    params![
                        pinned,
                        serde_json::to_string(&Snapshot::default()).map_err(error)?
                    ],
                )
                .map_err(error)?;
            }
            1 | 2 => {
                if !tx
                    .query_row(
                        "SELECT EXISTS(SELECT 1 FROM project WHERE singleton=1 AND policy=?)",
                        [pinned],
                        |r| r.get::<_, bool>(0),
                    )
                    .map_err(error)?
                {
                    return Err("missing project or incompatible policy".into());
                }
            }
            _ => return Err("unsupported scheduler schema".into()),
        }
        if version < 2 {
            tx.execute_batch(guard::MIGRATION).map_err(error)?;
        }
        let tx = if guard::quarantined(&tx)? {
            tx
        } else {
            guard::before(tx, &policy, None)?.0
        };
        tx.commit().map_err(error)?;
        Ok(Self { conn, policy })
    }

    /// Read one committed view without migrating the worker database or claiming work.
    pub fn release_snapshot(path: &Path, policy: &Policy) -> Result<Snapshot, String> {
        policy.validate()?;
        let mut db = Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
            .map_err(error)?;
        db.busy_timeout(Duration::from_secs(5)).map_err(error)?;
        let tx = db.transaction().map_err(error)?;
        let pinned: String = tx
            .query_row("SELECT policy FROM project WHERE singleton=1", [], |r| {
                r.get(0)
            })
            .map_err(error)?;
        if pinned != serde_json::to_string(policy).map_err(error)? || guard::quarantined(&tx)? {
            return Err("incompatible or quarantined factory".into());
        }
        verified(&tx)
    }

    pub fn snapshot(&self) -> Result<Snapshot, String> {
        read(&self.conn)
    }

    /// One consistent read. Never fetch worker questions, incident diagnostics,
    /// event history or artifact contents for a routine foreman wake.
    pub fn needs_attention(&self) -> Result<bool, String> {
        self.foreman_needs_attention(std::iter::empty())
    }

    fn approval<'a>(
        tx: &'a Connection,
        state: &Snapshot,
        (id, decision, key, intent): (u64, &'a str, Option<&str>, &'a Intent),
        pending_rejections: &[(String, Option<String>, String)],
        has_ingress: bool,
    ) -> (wake::Approval, impl FnOnce() -> Result<bool, String> + 'a) {
        let rejected = state.rejects_decision(decision, key, intent)
            || pending_rejections
                .iter()
                .any(|(reference, proposal, idea)| {
                    reference == decision
                        || key.is_some_and(|key| proposal.as_deref() == Some(key))
                        || Intent::from_proposal(idea).is_ok_and(|old| old == *intent)
                });
        let facts = wake::Approval {
            adopted: state.issues.contains_key(&id),
            consumed: state.consumed(decision),
            rejected,
            proposal: key.map(|k| (state.proposals.contains_key(k), state.links.contains_key(k))),
        };
        let db = tx;
        (facts, move || {
            if !has_ingress {
                return Ok(false);
            }
            db.query_row(
                "SELECT EXISTS(SELECT 1 FROM service_ingress WHERE consumed=0
                 AND json_extract(request,'$.command.Agree.decision')=?
                 AND json_extract(request,'$.command.Agree.issue')=?)",
                params![decision, id],
                |r| r.get(0),
            )
            .map_err(error)
        })
    }

    fn pending_rejections(
        tx: &Connection,
        has_ingress: bool,
    ) -> Result<Vec<(String, Option<String>, String)>, String> {
        if !has_ingress {
            return Ok(Vec::new());
        }
        let mut pending = Vec::new();
        let mut statement = tx
            .prepare("SELECT request FROM service_ingress WHERE consumed=0")
            .map_err(error)?;
        let rows = statement
            .query_map([], |row| row.get::<_, String>(0))
            .map_err(error)?;
        for row in rows {
            let request: Envelope = serde_json::from_str(&row.map_err(error)?).map_err(error)?;
            if let Command::Reject {
                decision,
                proposal,
                idea,
                ..
            } = request.command
            {
                pending.push((decision, proposal, idea));
            }
        }
        Ok(pending)
    }

    fn has_service_ingress(tx: &Connection) -> Result<bool, String> {
        tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='service_ingress')",
            [],
            |row| row.get(0),
        )
        .map_err(error)
    }

    /// Project the same unclaimed decisions that can wake the foreman.
    pub fn pending_decisions<'a>(
        &self,
        version: u64,
        approvals: impl Iterator<Item = (u64, &'a str, Option<&'a str>, &'a Intent)>,
    ) -> Result<BTreeSet<String>, String> {
        let tx = self.conn.unchecked_transaction().map_err(error)?;
        let state = read(&tx)?;
        require(state.version == version, "refresh issue list")?;
        let has_ingress = Self::has_service_ingress(&tx)?;
        let pending_rejections = Self::pending_rejections(&tx, has_ingress)?;
        let mut pending = BTreeSet::new();
        for item in approvals {
            let (approval, queued) =
                Self::approval(&tx, &state, item, &pending_rejections, has_ingress);
            if approval.pending(queued)? {
                pending.insert(item.1.to_owned());
            }
        }
        Ok(pending)
    }

    /// Only the trusted launcher supplies registered agreements. Durable
    /// handoffs and rejected decisions suppress duplicate foreman wake-ups.
    pub fn foreman_needs_attention<'a>(
        &self,
        approvals: impl Iterator<Item = (u64, &'a str, Option<&'a str>, &'a Intent)>,
    ) -> Result<bool, String> {
        let tx = self.conn.unchecked_transaction().map_err(error)?;
        let quarantined = guard::quarantined(&tx)?;
        if quarantined {
            return Ok(true);
        }
        let state = read(&tx)?;
        let has_ingress = Self::has_service_ingress(&tx)?;
        let pending_rejections = Self::pending_rejections(&tx, has_ingress)?;
        let approvals = approvals
            .map(|item| Self::approval(&tx, &state, item, &pending_rejections, has_ingress));
        let issues = state.issues.iter().map(|(id, issue)| {
            let tasks = issue.tasks.values().map(|task| {
                let waiting =
                    matches!(task.status, Status::Assigned(run) if state.attention.contains(&run) || state.runs.get(&run).is_some_and(|r|r.phase==RunPhase::Escalated));
                (&task.status, waiting)
            });
            (&issue.phase, state.paused.contains(id), tasks)
        });
        wake::needs_attention(quarantined, approvals, issues)
    }

    /// Enrich a recovery observation with durable send evidence atomically.
    pub fn restart(&mut self, input: &Envelope) -> Result<Transition, String> {
        require(
            matches!(input.command, Command::Recover),
            "expected Recover",
        )?;
        self.apply(input)
    }

    /// The caller authenticates and binds the actor and source before ingress.
    pub fn apply(&mut self, input: &Envelope) -> Result<Transition, String> {
        require(
            !matches!(input.command, Command::ReconcileIssueHead { .. })
                && input.actor != Actor::Reconciler,
            "reserved host operation",
        )?;
        self.ingest(input)
    }
    pub(super) fn require_pin(&self, expected: &str) -> Result<(), String> {
        check_pin(&self.conn, expected)
    }
    pub(super) fn ingest(&mut self, input: &Envelope) -> Result<Transition, String> {
        self.ingest_with_execution(input, None)
    }

    pub(super) fn ingest_with_execution(
        &mut self,
        input: &Envelope,
        execution: Option<Execution>,
    ) -> Result<Transition, String> {
        let until = std::time::Instant::now() + Duration::from_secs(45);
        self.ingest_reading(input, execution, &mut |path| github::get(path, until))
    }

    fn ingest_reading(
        &mut self,
        input: &Envelope,
        execution: Option<Execution>,
        fetch: &mut dyn FnMut(&str) -> Option<serde_json::Value>,
    ) -> Result<Transition, String> {
        // Avoid networking under the write lock. A committed replay must
        // return the original receipt even if the refs have since advanced.
        if let Command::RecoverTask {
            run,
            action:
                Recovery::ReviewOnce(_) | Recovery::RecheckFinding(_) | Recovery::CompleteFinding(_),
            ..
        } = &input.command
        {
            let seen: bool = self
                .conn
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM inbox WHERE source=? AND id=?)",
                    params![input.source, input.id],
                    |r| r.get(0),
                )
                .map_err(error)?;
            if !seen {
                let state = self.snapshot()?;
                decide(&state, input, &self.policy)?;
                github::reviewed_candidate(&state, *run, fetch)
                    .ok_or("unverified reviewed publication or protection")?;
            }
        }
        if execution.is_some() {
            require(
                input.source == "runtime" && input.actor == Actor::Provider
                    && matches!(input.command, Command::Recover),
                "invalid executor activation",
            )?;
        }
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        let mut retired = None;
        if let Command::ReconcileIssueHead { request, .. } = &input.command {
            check_pin(&tx, &request.service_pin)?;
            if let Some(run) = request.blocked_run() {
                let saved: String = tx.query_row(
                    "SELECT b.session FROM service_bindings b JOIN outbox o ON b.operation=o.key
                     WHERE o.sent=1 AND o.retired=1 AND o.launch=?
                     AND NOT EXISTS(SELECT 1 FROM service_ingress WHERE consumed=0)",
                    [run.to_string()], |r|r.get(0)
                ).map_err(|_|"missing retired binding or pending mailbox")?;
                let binding = codex::Binding::restore(&saved)?;
                require(binding.run() == run, "wrong retired launch")?;
                retired = Some((run, binding));
            }
        }
        let body = serde_json::to_string(input).map_err(error)?;
        let previous: Option<(String, String)> = tx
            .query_row(
                "SELECT request,response FROM inbox WHERE source=? AND id=?",
                params![input.source, input.id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(error)?;
        if let Some((request, response)) = previous {
            if request != body {
                return Err("conflicting input identity".into());
            }
            return serde_json::from_str(&response).map_err(error)?;
        }
        let (tx, old) = guard::before(tx, &self.policy, Some(input))?;
        if let Command::ReconcileIssueHead { request, .. } = &input.command {
            if let Some(a) = &request.resolution {
                if let Some(chain) = &a.target.intermediate {
                    chain.authenticate(&tx, &old, a.run, &a.target, true)?;
                }
                reconcile::carried::authenticate(&tx, &old, a.run, &a.target, true)?;
                reconcile::baseline::provenance(&tx, &old, request, a)?;
            }
            if let Some(a) = request.adoption.as_ref().filter(|a| a.submitted.is_some()) {
                a.check_launches(&tx, &old, request)?;
            }
            if let Some(a) = &request.recheck {
                if let Some(c) = &a.correction {
                    c.check_launches(&tx, &old, request, a)?;
                }
            }
        }
        if let Some((run, binding)) = retired {
            let session = old
                .runs
                .get(&run)
                .and_then(|r| r.session.as_deref())
                .ok_or("missing provider session")?;
            require(
                codex::Binding::restore(session)? == binding,
                "wrong stopped provider binding",
            )?;
        }
        if old.version > 0
            && input.at.saturating_sub(old.now) > 3600
            && !matches!(input.command, Command::Recover)
        {
            return Err("clock jump requires Recover".into());
        }
        if let Command::Observe {
            run,
            report: Report::Submitted | Report::Proven(_),
        } = input.command
        {
            if old
                .runs
                .get(&run)
                .is_some_and(|r| old.issues[&r.issue].intent.artifact.is_some())
            {
                let row: Option<String> = tx
                    .query_row(
                        "SELECT record FROM artifact_records WHERE run=?",
                        [run],
                        |r| r.get(0),
                    )
                    .optional()
                    .map_err(error)?;
                let row = row.ok_or("artifact missing before submission")?;
                if let Command::Observe {
                    report: Report::Proven(proof),
                    ..
                } = &input.command
                {
                    let meta: serde_json::Value = serde_json::from_str(&row).map_err(error)?;
                    let r = &old.runs[&run];
                    let i = &old.issues[&r.issue];
                    let digest = meta["sha256"].as_str().ok_or("missing digest")?;
                    require(
                        *proof == TaskProof::for_artifact(&i.head, &i.tasks[&r.key].spec, digest),
                        "artifact digest does not match capture",
                    )?;
                }
            }
        }
        let mut observed = input.clone();
        match input.command {
            Command::Restart { .. }
            | Command::CancelObserved { .. }
            | Command::WithdrawMerge { .. } => return Err("internal command".into()),
            Command::Feedback {
                issue,
                ref key,
                ref reason,
            } => {
                for (operation, effect) in &old.pending {
                    if matches!(effect,Effect::Merge{issue:id,..} if *id==issue)
                        && !sent(&tx, operation)?
                    {
                        observed.command = Command::WithdrawMerge {
                            issue,
                            operation: operation.clone(),
                            key: key.clone(),
                            reason: reason.clone(),
                        };
                    }
                }
            }
            Command::Cancel(issue) => {
                let mut unsent = BTreeSet::new();
                for (key, effect) in &old.pending {
                    let affected = match effect {
                        Effect::Merge { issue: id, .. } | Effect::Pr { issue: id, .. } => {
                            issue == *id
                        }
                        Effect::Publish { run, .. } => {
                            old.runs.get(run).is_some_and(|r| r.issue == issue)
                        }
                        _ => false,
                    };
                    if affected && !sent(&tx, key)? {
                        unsent.insert(key.clone());
                    }
                }
                observed.command = Command::CancelObserved { issue, unsent };
            }
            Command::Recover => {
                let mut unsent = BTreeSet::new();
                for (key, effect) in &old.pending {
                    if let Effect::Launch { run, .. } = effect {
                        if !sent(&tx, key)? {
                            unsent.insert(*run);
                        }
                    }
                }
                observed.expected.get_or_insert(old.version);
                observed.command = Command::Restart { unsent, execution };
            }
            _ => {}
        }
        let result = decide(&old, &observed, &self.policy);
        if result.is_ok() {
            if let Command::ProjectConflict(a) = &input.command {
                let clear: bool = tx.query_row("SELECT NOT EXISTS(SELECT 1 FROM service_ingress WHERE consumed=0)", [], |r| r.get(0)).map_err(error)?;
                require(clear, "pending mailbox")?;
                let issue = &old.issues[&a.issue];
                let paths = &issue.tasks[&a.key].spec.paths;
                if old.runs[&a.run].deps.is_empty() {
                    reconcile::projection_preflight(a, paths)?;
                } else {
                    let parent = reconcile::published_preflight(Path::new("."), a, paths)?;
                    service::retry_launch(&tx, &old, a.run, &parent)?;
                    reconcile::baseline::published_history(&tx,&old,a)?;
                }
            }
            if let Command::RetireUnbound(a) = &input.command {
                // Serialized with bind, ingress and dispatch under BEGIN IMMEDIATE.
                let valid: bool = tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM outbox o WHERE key=? AND launch=?
                     AND sent=1 AND retired=1 AND json_extract(effect,'$.Launch.head')=?
                     AND json_extract(effect,'$.Launch.issue')=?
                     AND json_extract(effect,'$.Launch.spec.key')=?
                     AND NOT EXISTS(SELECT 1 FROM service_bindings WHERE operation=o.key)
                     AND NOT EXISTS(SELECT 1 FROM service_launch WHERE operation=o.key)
                     AND NOT EXISTS(SELECT 1 FROM service_reports WHERE run=CAST(o.launch AS INTEGER))
                     AND NOT EXISTS(SELECT 1 FROM service_questions WHERE run=CAST(o.launch AS INTEGER))
                     AND NOT EXISTS(SELECT 1 FROM service_ingress WHERE consumed=0))",
                    params![a.operation,a.run.to_string(),a.head,a.issue,a.key], |r|r.get(0)
                ).map_err(error)?;
                require(valid, "requires exact legacy launch without binding or pending ingress")?;
            }
            if let Command::RecoverTask {
                run,
                action:
                    Recovery::ReviewOnce(a) | Recovery::RecheckFinding(a) | Recovery::CompleteFinding(a),
                issue,
                key,
            } = &input.command
            {
                // Enforce the budget against committed receipts as well as the
                // replayable parent note. A new id cannot buy another repair.
                let clear: bool = tx.query_row(
                    "SELECT NOT EXISTS(SELECT 1 FROM service_ingress WHERE consumed=0)
                     AND NOT EXISTS(SELECT 1 FROM inbox WHERE source=?
                       AND json_extract(request,'$.command.RecoverTask.issue')=?
                       AND json_extract(request,'$.command.RecoverTask.key')=?
                       AND coalesce(json_extract(request,'$.command.RecoverTask.action.ReviewOnce.revision'),
                              json_extract(request,'$.command.RecoverTask.action.RecheckFinding.revision'),
                              json_extract(request,'$.command.RecoverTask.action.CompleteFinding.revision'))=?
                       AND json_type(response,'$.Ok')='object')",
                    params![input.source,issue,key,a.revision], |r| r.get(0)
                ).map_err(error)?;
                require(clear, "pending mailbox or prior reviewed repair")?;
                service::retry_launch(&tx, &old, *run, &old.assigned_sources[run])?;
                service::retry_launch(&tx, &old, a.review, &a.head)?;
            }
            if let Command::RecoverTask {
                run,
                action: Recovery::RetryOnce { head, .. },
                ..
            } = &input.command
            {
                service::retry_launch(&tx, &old, *run, head)?;
            }
        }
        let tx = match &result {
            Ok(change) => guard::after(tx, &self.policy, &old, &observed, change)?,
            Err(_) => tx,
        };
        tx.execute(
            "INSERT INTO inbox(source,id,request,observed,response) VALUES(?,?,?,?,?)",
            params![
                input.source,
                input.id,
                body,
                serde_json::to_string(&observed).map_err(error)?,
                serde_json::to_string(&result).map_err(error)?
            ],
        )
        .map_err(error)?;
        let cause = tx.last_insert_rowid();
        if let Ok(change) = &result {
            let next = &change.state;
            tx.execute(
                "UPDATE project SET snapshot=?",
                [serde_json::to_string(next).map_err(error)?],
            )
            .map_err(error)?;
            tx.execute("DELETE FROM claims", []).map_err(error)?;
            for (task, slot) in next.claims() {
                tx.execute("INSERT INTO claims VALUES(?,?)", params![task, slot])
                    .map_err(error)?;
            }
            for summary in &change.events {
                tx.execute(
                    "INSERT INTO events(cause,revision,at,summary) VALUES(?,?,?,?)",
                    params![cause, next.version, input.at, summary],
                )
                .map_err(error)?;
            }
            for key in old
                .pending
                .keys()
                .filter(|k| !next.pending.contains_key(*k))
            {
                tx.execute("UPDATE outbox SET retired=1 WHERE key=?", [key])
                    .map_err(error)?;
            }
            for (key, effect) in &next.pending {
                match old.pending.get(key) {
                    None => {
                        tx.execute(
                            "INSERT INTO outbox(key,cause,effect,launch) VALUES(?,?,?,?)",
                            params![
                                key,
                                cause,
                                serde_json::to_string(effect).map_err(error)?,
                                match effect {
                                    Effect::Launch { run, .. } => Some(run.to_string()),
                                    _ => None,
                                }
                            ],
                        )
                        .map_err(error)?;
                    }
                    Some(prev) if prev != effect => return Err("effect key reused".into()),
                    _ => {}
                }
            }
        }
        tx.commit().map_err(error)?;
        result
    }

    // Only the privileged command that actually caused this launch may
    // select a historical comparison point. Never infer one from worker text.
    pub(super) fn check_published_projection(&self, run: u64, worker: &Run, target: &reconcile::Resolution, pr: &str) -> Result<(), String> {
        reconcile::baseline::published_origin(&self.conn, run, worker, target, pr)
    }

    pub(super) fn projection(&self, run: u64, worker: &Run) -> Result<Option<ProjectConflict>, String> {
        let body: String = self.conn.query_row(
            "SELECT i.observed FROM inbox i JOIN outbox o ON o.cause=i.seq
             WHERE o.launch=? AND o.sent=1 AND o.retired=1",
            [run.to_string()], |r|r.get(0)).map_err(error)?;
        let envelope: Envelope = serde_json::from_str(&body).map_err(error)?;
        Ok(match envelope.command {
            Command::ProjectConflict(a) if envelope.actor == Actor::Dot && a.issue == worker.issue
                && a.key == worker.key && a.revision == worker.revision && worker.parent == Some(a.run) => Some(a),
            _ => None,
        })
    }
    /// Return the original operation key, including after launch retirement.
    /// None proves the launch was never claimed. Missing rows are an error.
    pub fn launch_key(&self, run: u64) -> Result<Option<String>, String> {
        self.conn
            .query_row(
                "SELECT CASE WHEN sent THEN key END FROM outbox WHERE launch=?",
                [run.to_string()],
                |r| r.get(0),
            )
            .map_err(error)
    }

    pub fn claim_runtime(&mut self) -> Result<Option<(String, Effect)>, String> {
        self.claim_matching(|e| {
            matches!(
                e,
                Effect::Launch { .. } | Effect::Observe { .. } | Effect::Cancel { .. }
            )
        })
    }

    /// This is the send linearization point. A crash after commit is ambiguous
    /// even if the transport had not yet seen a byte. Never retry on timeout.
    pub fn claim(&mut self) -> Result<Option<(String, Effect)>, String> {
        self.claim_matching(|_| true)
    }

    fn claim_matching(
        &mut self,
        accept: impl Fn(&Effect) -> bool,
    ) -> Result<Option<(String, Effect)>, String> {
        self.claim_matching_with(accept, |_, _, _, _| Ok(()))
    }

    fn claim_matching_with(
        &mut self,
        accept: impl Fn(&Effect) -> bool,
        record: impl FnOnce(&Connection, &Snapshot, &str, &Effect) -> Result<(), String>,
    ) -> Result<Option<(String, Effect)>, String> {
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        let (tx, state) = guard::before(tx, &self.policy, None)?;
        let selected = {
            let mut stmt = tx
                .prepare("SELECT key FROM outbox WHERE sent=0 AND retired=0 ORDER BY cause,key")
                .map_err(error)?;
            let rows = stmt
                .query_map([], |r| r.get::<_, String>(0))
                .map_err(error)?;
            let mut selected = None;
            for row in rows {
                let key = row.map_err(error)?;
                let effect = &state.pending[&key];
                if accept(effect) && sendable(&state, effect) {
                    selected = Some((key, effect.clone()));
                    break;
                }
            }
            selected
        };
        if let Some((key, effect)) = &selected {
            tx.execute("UPDATE outbox SET sent=1 WHERE key=?", [key])
                .map_err(error)?;
            record(&tx, &state, key, effect)?;
        }
        tx.commit().map_err(error)?;
        Ok(selected)
    }

    /// Query providers by these keys on restart. Never send them again.
    pub fn sent(&self) -> Result<Vec<(String, Effect)>, String> {
        let mut stmt = self
            .conn
            .prepare("SELECT key,effect FROM outbox WHERE sent=1 AND retired=0 ORDER BY cause,key")
            .map_err(error)?;
        let rows = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get::<_, String>(1)?)))
            .map_err(error)?;
        rows.map(|row| {
            let (key, json) = row.map_err(error)?;
            Ok((key, serde_json::from_str(&json).map_err(error)?))
        })
        .collect()
    }

    /// Evidence for a local cancellation receipt. Only retired launches that
    /// never passed claim() can be proven absent without asking the provider.
    pub fn unsent_cancelled(&self) -> Result<Vec<u64>, String> {
        let state = self.snapshot()?;
        let mut stmt = self
            .conn
            .prepare("SELECT effect FROM outbox WHERE sent=0 AND retired=1 ORDER BY cause,key")
            .map_err(error)?;
        let mut runs = Vec::new();
        let rows = stmt
            .query_map([], |r| r.get::<_, String>(0))
            .map_err(error)?;
        for row in rows {
            if let Effect::Launch { run, .. } =
                serde_json::from_str(&row.map_err(error)?).map_err(error)?
            {
                if state
                    .runs
                    .get(&run)
                    .is_some_and(|r| r.phase == RunPhase::Draining)
                {
                    runs.push(run);
                }
            }
        }
        Ok(runs)
    }

    /// Verify a restored database or audit a reducer upgrade offline. No effects
    /// leave this read transaction. Include rejections in replay ordering.
    pub fn verify_replay(&self) -> Result<(), String> {
        self.verify_replay_observing(|_,_,_| {})
    }

    /// Historical path authority comes only from an accepted Code publication
    /// and an exact journal-confirmed carried lineage. An invalidated task
    /// has no authority unless a later confirmed reconciliation carries its
    /// original verified head, or a new verified publication supersedes it.
    pub(super) fn retained_revision(
        &self, id:u64, revision:u64,
    ) -> Result<(super::Issue,BTreeMap<String,reconcile::VerifiedRevisionProof>),String> {
        let mut prior=None;
        let mut proofs:BTreeMap<String,reconcile::VerifiedRevisionProof>=BTreeMap::new();
        let mut invalidated:BTreeSet<String>=BTreeSet::new();
        self.verify_replay_observing(|old,new,input| {
            let Some(issue)=new.issues.get(&id).filter(|i|i.revision==revision) else {return;};
            if let Some(before)=old.issues.get(&id).filter(|i|i.revision==revision) {
                if before.graph!=issue.graph || before.tasks.iter().any(|(k,t)|issue.tasks.get(k).is_none_or(|x|x.spec!=t.spec)) {
                    proofs.clear();invalidated.clear();
                }
                for k in proofs.keys() {
                    if before.tasks.get(k).is_some_and(|t|matches!(t.status,Status::Satisfied(_)))
                        && !issue.tasks.get(k).is_some_and(|t|matches!(t.status,Status::Satisfied(_))) {
                        invalidated.insert(k.clone());
                    }
                }
                if before.head!=issue.head {
                    match &input.command {
                        Command::ReconcileIssueHead {request, observed_base:Some(base)}
                            if request.issue==id && request.head==before.head && request.candidate==issue.head
                                && !base.is_empty() => {
                            for proof in proofs.values_mut() {
                                let proof:&mut reconcile::VerifiedRevisionProof=proof;
                                proof.lineage.push((issue.head.clone(),Some(request.base.clone())));
                            }
                            invalidated.clear();
                        }
                        Command::Receipt {key,result:Receipt::Published(head)}
                            if head==&issue.head => {
                            if let Some(Effect::Publish {run,parent,candidate})=old.pending.get(key) {
                                if let Some(r)=old.runs.get(run).filter(|r|r.issue==id && r.revision==revision) {
                                    if parent==&before.head && candidate==head
                                        && issue.tasks.get(&r.key).is_some_and(|t|t.spec.kind==Kind::Code && t.status==Status::Satisfied(*run)) {
                                        // Another independent Code publication may carry prior
                                        // paths only when its reviewed scope is disjoint.
                                        proofs.retain(|k,proof| {
                                            if *k==r.key || invalidated.contains(k) {return false;}
                                            let Some(t)=issue.tasks.get(k) else{return false;};
                                            let current=&issue.tasks[&r.key];
                                            let disjoint=t.spec.paths.iter().all(|p|current.spec.paths.iter().all(|q| {
                                                let a=std::path::Path::new(p);let b=std::path::Path::new(q);
                                                !a.starts_with(b) && !b.starts_with(a)
                                            }));
                                            if disjoint {
                                                let proof:&mut reconcile::VerifiedRevisionProof=proof;
                                                proof.lineage.push((head.clone(),None));
                                            }
                                            disjoint
                                        });
                                        invalidated.retain(|k|proofs.contains_key(k));
                                        proofs.insert(r.key.clone(),reconcile::VerifiedRevisionProof{run:*run,head:head.clone(),lineage:vec![]});
                                        invalidated.remove(&r.key);
                                    } else {proofs.clear();invalidated.clear();}
                                } else {proofs.clear();invalidated.clear();}
                            } else {proofs.clear();invalidated.clear();}
                        }
                        _=>{proofs.clear();invalidated.clear();}
                    }
                }
            }
            prior=Some(issue.clone());
        })?;
        proofs.retain(|k,_|!invalidated.contains(k));
        prior.map(|i|(i,proofs)).ok_or_else(||"retained revision unavailable".into())
    }

    fn verify_replay_observing(&self, mut observe: impl FnMut(&Snapshot,&Snapshot,&Envelope)) -> Result<(),String> {
        let tx = self.conn.unchecked_transaction().map_err(error)?;
        require(!guard::quarantined(&tx)?, "dispatch quarantined")?;
        let mut state = Snapshot::default();
        // A routing copy has exactly one boundary. Derive the old policy from
        // the trusted target, never from a policy supplied by the database.
        let boundary = epochs::routing_boundary(&tx)?;
        let prior = if boundary.is_some() {
            self.policy.before_task_routing()?
        } else {
            self.policy.clone()
        };
        let mut history = epochs::History::load(&tx, &prior)?;
        let mut upgraded = false;
        let mut stmt = tx
            .prepare("SELECT seq,observed,response FROM inbox ORDER BY seq")
            .map_err(error)?;
        let rows = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, u64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                ))
            })
            .map_err(error)?;
        for row in rows {
            let (seq, request, response) = row.map_err(error)?;
            let input = serde_json::from_str(&request).map_err(error)?;
            let actual = decide(
                &state,
                &input,
                if upgraded {
                    &self.policy
                } else {
                    history.policy()
                },
            );
            if serde_json::to_string(&actual).map_err(error)? != response {
                return Err(format!("replay mismatch at input {seq}"));
            }
            if let Ok(change) = actual {
                observe(&state,&change.state,&input);
                state = change.state;
            }
            history.after(seq, &mut state)?;
            if boundary == Some(seq) {
                require(
                    history.policy() == &prior,
                    "routing before legacy transitions",
                )?;
                epochs::rebind(&mut state, &self.policy);
                upgraded = true;
            }
        }
        history.finish()?;
        require(upgraded == boundary.is_some(), "unreached routing boundary")?;
        if state != verified(&tx)? {
            return Err("snapshot disagrees with replay".into());
        }
        Ok(())
    }

    // Replay-safe timer. Repeated reads and restarts never reset it. Only a
    // confirmed Started report for this generation starts a new interval.
    pub fn ownership_since(&self, run: u64) -> Result<Option<u64>, String> {
        self.conn
            .query_row(
                "SELECT MIN(at) FROM events WHERE summary=?1 AND cause>COALESCE((
            SELECT MAX(seq) FROM inbox WHERE json_extract(observed,'$.command.Observe.run')=?2
            AND json_type(observed,'$.command.Observe.report.Started')='object'
            AND substr(response,1,5)='{\"Ok\"'),0)",
                params![format!("run {run} ownership unknown"), run],
                |row| row.get(0),
            )
            .map_err(error)
    }

    pub fn events(&self, after: u64, limit: u32) -> Result<Vec<Event>, String> {
        let mut stmt = self
            .conn
            .prepare("SELECT seq,revision,at,summary FROM events WHERE seq>? ORDER BY seq LIMIT ?")
            .map_err(error)?;
        let rows = stmt
            .query_map(params![after, limit.min(1000)], |r| {
                Ok(Event {
                    sequence: r.get(0)?,
                    revision: r.get(1)?,
                    at: r.get(2)?,
                    summary: r.get(3)?,
                })
            })
            .map_err(error)?;
        rows.collect::<rusqlite::Result<_>>().map_err(error)
    }

    /// Export a consistent copy including committed WAL frames. Verify and
    /// reconcile separately before restoring to an active service.
    pub fn backup(&self, path: &Path) -> Result<(), String> {
        self.conn
            .execute(
                "VACUUM INTO ?",
                [path.to_str().ok_or("invalid backup path")?],
            )
            .map_err(error)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::{agree, policy};
    fn single_slot() -> Policy {
        Policy {
            limit: 1,
            ..policy()
        }
    }
    use std::sync::{Arc, Barrier};
    use tempfile::tempdir;

    #[test]
    fn attention_ignores_inactive_work_and_propagates_storage_errors() {
        let mut db = Store::open(Path::new(":memory:"), policy()).unwrap();
        assert!(!db.needs_attention().unwrap());
        db.apply(&agree(1)).unwrap();
        let mut s = db.snapshot().unwrap();
        let save = |s: &Snapshot| {
            db.conn
                .execute(
                    "UPDATE project SET snapshot=?",
                    [serde_json::to_string(s).unwrap()],
                )
                .unwrap();
            db.needs_attention().unwrap()
        };
        assert!(!save(&s));
        s.paused.insert(1);
        assert!(save(&s));
        s.paused.clear();
        s.issues.get_mut(&1).unwrap().phase = Phase::Blocked("plan".into());
        assert!(save(&s));
        s.issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("plan")
            .unwrap()
            .status = Status::Blocked("stale".into());
        for phase in [
            Phase::Verified,
            Phase::Merged("sha".into()),
            Phase::Cancelled,
        ] {
            s.issues.get_mut(&1).unwrap().phase = phase;
            assert!(!save(&s));
        }
        db.conn
            .execute("UPDATE project SET snapshot='invalid'", [])
            .unwrap();
        assert!(db.needs_attention().is_err());
    }

    #[test]
    fn independent_connections_race_for_last_slot_and_send() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("state");
        let gate = Arc::new(Barrier::new(2));
        let writers = [1, 2].map(|n| {
            let gate = gate.clone();
            let mut db = Store::open(&path, single_slot()).unwrap();
            std::thread::spawn(move || {
                gate.wait();
                db.apply(&agree(n)).unwrap();
                db.claim().unwrap()
            })
        });
        let results = writers.map(|w| w.join().unwrap());
        assert_eq!(results.iter().flatten().count(), 1);
        let db = Store::open(&path, single_slot()).unwrap();
        let state = db.snapshot().unwrap();
        assert_eq!(state.version, 2);
        assert_eq!(state.claims().len(), 1);
        assert_eq!(db.sent().unwrap().len(), 1);
    }

    #[test]
    fn rollback_and_recovery_at_each_send_boundary() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("db");
        let open = || Store::open(&path, single_slot()).unwrap();
        let mut db = open();
        let first = agree(1);
        db.conn
            .execute_batch(
                "CREATE TEMP TRIGGER fail_insert BEFORE INSERT ON outbox
            BEGIN SELECT RAISE(ABORT,'simulated failure'); END;",
            )
            .unwrap();
        assert!(db.apply(&first).is_err());
        drop(db);
        let mut db = open();
        assert_eq!(db.snapshot().unwrap().version, 0);
        assert!(db.events(0, 20).unwrap().is_empty());
        assert!(db.claim().unwrap().is_none());

        let response = db.apply(&first).unwrap();
        drop(db);
        let mut db = open();
        let effect = db.claim().unwrap().unwrap();
        drop(db);
        let mut db = open();
        assert_eq!(db.sent().unwrap(), vec![effect]);
        assert!(db.claim().unwrap().is_none());
        db.apply(&agree(2)).unwrap();
        assert_eq!(db.apply(&first).unwrap(), response);
        let mut conflict = first;
        conflict.at += 1;
        assert!(db.apply(&conflict).is_err());
        assert_eq!(db.snapshot().unwrap().version, 2);

        let events = db.events(0, 10).unwrap();
        assert!(!events.is_empty());
        assert_eq!(db.events(events[0].sequence, 10).unwrap(), events[1..]);
        assert_eq!(db.events(0, 1).unwrap(), events[..1]);

        let copy = dir.path().join("backup");
        db.backup(&copy).unwrap();
        let restored = Store::open(&copy, single_slot()).unwrap();
        assert_eq!(db.snapshot().unwrap(), restored.snapshot().unwrap());
        assert_eq!(db.sent().unwrap(), restored.sent().unwrap());
        restored.verify_replay().unwrap();
        assert!(restored.unsent_cancelled().unwrap().is_empty());
        restored
            .conn
            .execute_batch("UPDATE inbox SET response='{}'")
            .unwrap();
        assert!(restored.verify_replay().is_err());
    }

    #[test]
    fn amendment_rejects_rejected_material_and_reference_atomically() {
        use crate::factory::{fixtures::intent, Actor, Command, Intent};

        let dir = tempdir().unwrap();
        let path = dir.path().join("rejection-amend.db");
        let mut db = Store::open(&path, policy()).unwrap();
        let mut rejected = intent();
        rejected.outcome = "Rejected scope".into();
        let rejected_text = serde_json::to_string(&rejected).unwrap();
        let rejection = Envelope {
            source: "dot".into(),
            id: "record-rejection".into(),
            expected: Some(0),
            actor: Actor::Dot,
            at: 0,
            schema: 1,
            command: Command::Reject {
                decision: "spent-rejection-ref".into(),
                proposal: None,
                idea: rejected_text.clone(),
                rationale: "Keep the agreed scope".into(),
            },
        };
        db.apply(&rejection).unwrap();
        db.apply(&agree(1)).unwrap();
        let before = db.snapshot().unwrap();
        let amendment = |id: &str, expected, intent: Intent, decision: &str| Envelope {
            source: "dot".into(),
            id: id.into(),
            expected: Some(expected),
            actor: Actor::Dot,
            at: 0,
            schema: 1,
            command: Command::Amend {
                issue: 1,
                digest: hash(&intent),
                intent,
                decision: decision.into(),
            },
        };

        let exact = amendment(
            "amend-rejected-material",
            before.version,
            rejected.clone(),
            "fresh-exact-ref",
        );
        let exact_error = db.apply(&exact).unwrap_err();
        assert_eq!(db.apply(&exact).unwrap_err(), exact_error);
        assert_eq!(db.snapshot().unwrap(), before);

        let mut fresh = intent();
        fresh.outcome = "Freshly approved scope".into();
        let reused = amendment(
            "amend-reused-rejection-ref",
            before.version,
            fresh.clone(),
            "spent-rejection-ref",
        );
        assert!(db.apply(&reused).is_err());
        assert_eq!(db.snapshot().unwrap(), before);

        let stale = amendment(
            "amend-stale-version",
            before.version.saturating_sub(1),
            fresh.clone(),
            "fresh-stale-ref",
        );
        assert!(db.apply(&stale).is_err());
        assert_eq!(db.snapshot().unwrap(), before);
        let mut conflict = stale.clone();
        conflict.command = Command::Amend {
            issue: 1,
            digest: hash(&rejected),
            intent: rejected,
            decision: "different-payload".into(),
        };
        assert!(db
            .apply(&conflict)
            .unwrap_err()
            .contains("conflicting input identity"));
        assert_eq!(db.snapshot().unwrap(), before);

        drop(db);
        let mut db = Store::open_existing(&path, policy()).unwrap();
        assert_eq!(db.snapshot().unwrap(), before);
        assert_eq!(
            db.snapshot().unwrap().rejections["spent-rejection-ref"].idea,
            rejected_text
        );

        let accepted = amendment(
            "amend-fresh-material",
            before.version,
            fresh.clone(),
            "fresh-owner-approval",
        );
        let revised = db.apply(&accepted).unwrap();
        assert_eq!(revised.state.issues[&1].intent, fresh);
        assert_eq!(revised.state.issues[&1].decision, "fresh-owner-approval");
        assert!(revised.state.issues[&1]
            .previous_decisions
            .contains("decision-1"));
        assert_eq!(db.apply(&accepted).unwrap(), revised);
        drop(db);

        let db = Store::open_existing(&path, policy()).unwrap();
        assert_eq!(db.snapshot().unwrap(), revised.state);
        db.verify_replay().unwrap();
    }

    #[test]
    fn fail_closed_on_corrupt_or_incompatible_state() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("db");
        let open = || Store::open(&path, single_slot());
        let mut db = open().unwrap();
        let mut invalid = agree(2);
        invalid.schema = 0;
        let rejection = db.apply(&invalid).unwrap_err();
        assert_eq!(db.apply(&invalid).unwrap_err(), rejection);
        assert!(db.apply(&agree(2)).is_err());
        db.conn
            .execute_batch("UPDATE project SET policy='{}'")
            .unwrap();
        assert!(open().is_err());
        db.conn.execute_batch("PRAGMA user_version=9").unwrap();
        assert!(open().is_err());
        db.conn.execute_batch("PRAGMA user_version=0").unwrap();
        assert!(open().is_err());
    }

    #[test]
    fn cancellation_fences_unsent_launch_and_distinguishes_lost_receipt() {
        for send in [false, true] {
            let dir = tempdir().unwrap();
            let mut db = Store::open(&dir.path().join("db"), single_slot()).unwrap();
            let mut cmd = agree(1);
            let first = db.apply(&cmd).unwrap().state;
            let run = *first.runs.keys().next().unwrap();
            if send {
                db.claim().unwrap().unwrap();
            }
            cmd.id = "cancel".into();
            cmd.command = Command::Cancel(1);
            cmd.expected = Some(first.version);
            db.apply(&cmd).unwrap();
            assert_eq!(
                db.unsent_cancelled().unwrap(),
                if send { vec![] } else { vec![run] }
            );
            assert!(!matches!(
                db.claim().unwrap(),
                Some((_, Effect::Launch { .. }))
            ));
        }
    }

    #[test]
    fn restart_reconciles_only_dispatched_launches() {
        let dir = tempdir().unwrap();
        let mut db = Store::open(&dir.path().join("db"), policy()).unwrap();
        db.apply(&agree(1)).unwrap();
        db.apply(&agree(2)).unwrap();
        let (key, _) = db.claim_runtime().unwrap().unwrap();
        assert_eq!(db.launch_key(1).unwrap(), Some(key));
        assert_eq!(db.launch_key(2).unwrap(), None);
        let cmd = Envelope {
            id: "startup".into(),
            actor: Actor::Provider,
            command: Command::Recover,
            ..agree(3)
        };
        let recovered = db.restart(&cmd).unwrap();
        assert_eq!(recovered.state.recovering, BTreeSet::from([1]));
        assert_eq!(db.restart(&cmd).unwrap(), recovered);
        assert!(matches!(
            db.claim_runtime().unwrap(),
            Some((_, Effect::Observe { run: 1 }))
        ));
        assert!(db.claim_runtime().unwrap().is_none());
        db.verify_replay().unwrap();
    }

    #[test]
    fn rejects_forged_recovery_clock_jumps_and_broken_indexes() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("db");
        assert!(Store::open_existing(&path, policy()).is_err());
        drop(Store::open(&path, policy()).unwrap());
        let mut db = Store::open_existing(&path, policy()).unwrap();
        db.apply(&agree(1)).unwrap();
        let mut cmd = Envelope {
            actor: Actor::Provider,
            command: Command::Restart {
                execution: None,
                unsent: BTreeSet::new(),
            },
            ..agree(2)
        };
        assert!(db.apply(&cmd).is_err());
        cmd.command = Command::Tick;
        cmd.at = 3601;
        assert!(db.apply(&cmd).is_err());
        cmd.command = Command::Recover;
        db.restart(&cmd).unwrap();
        db.conn
            .execute_batch("UPDATE outbox SET retired=1")
            .unwrap();
        assert!(db.claim().is_err());
        db.conn
            .execute_batch("UPDATE outbox SET retired=0,effect='invalid'")
            .unwrap();
        assert!(db.claim().is_err());
        db.conn.execute_batch("DELETE FROM claims").unwrap();
        let mut reopened = Store::open_existing(&path, policy()).unwrap();
        assert!(reopened.incident().unwrap().is_some());
        assert!(reopened.claim().is_err());
    }

    #[test]
    fn cancellation_retracts_only_unsent_writes() {
        for send in [false, true] {
            let dir = tempdir().unwrap();
            let mut db = Store::open(&dir.path().join("db"), policy()).unwrap();
            db.apply(&agree(1)).unwrap();
            for (run, report) in [
                (1, Report::Plan(crate::factory::fixtures::plan())),
                (2, Report::Submitted),
            ] {
                assert!(matches!(
                    db.claim().unwrap(),
                    Some((_, Effect::Launch { .. }))
                ));
                db.apply(&Envelope {
                    actor: Actor::Provider,
                    id: format!("stop-{run}"),
                    command: Command::Observe { run, report },
                    ..agree(1)
                })
                .unwrap();
            }
            let (key, check) = db.claim().unwrap().unwrap();
            assert!(matches!(check, Effect::Check { .. }));
            let result = Receipt::Verified {
                candidate: Some("tested".into()),
            };
            db.apply(&Envelope {
                actor: Actor::Provider,
                id: "verified".into(),
                command: Command::Receipt { key, result },
                ..agree(1)
            })
            .unwrap();
            if send {
                assert!(matches!(
                    db.claim().unwrap(),
                    Some((_, Effect::Publish { .. }))
                ));
            }
            let cancel = Envelope {
                id: "cancel".into(),
                expected: Some(db.snapshot().unwrap().version),
                command: Command::Cancel(1),
                ..agree(1)
            };
            let state = db.apply(&cancel).unwrap().state;
            assert_eq!(
                state.issues[&1].phase,
                if send {
                    Phase::Cancelling
                } else {
                    Phase::Cancelled
                }
            );
            assert_eq!(db.sent().unwrap().len(), usize::from(send));
            assert!(db.claim().unwrap().is_none());
            db.verify_replay().unwrap();
        }
    }

    #[test]
    fn abrupt_exit_preserves_ambiguous_send() {
        const VAR: &str = "BRADOS_FACTORY_CRASH_TEST_CHILD";
        if let Some(path) = std::env::var_os(VAR) {
            let mut db = Store::open(Path::new(&path), single_slot()).unwrap();
            db.apply(&agree(1)).unwrap();
            db.claim().unwrap().unwrap();
            // No Store or Connection destructors, and an unfinished transaction.
            db.conn
                .execute_batch("BEGIN IMMEDIATE; DELETE FROM outbox;")
                .unwrap();
            std::process::exit(77);
        }
        let dir = tempdir().unwrap();
        let path = dir.path().join("db");
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "factory::store::tests::abrupt_exit_preserves_ambiguous_send",
            ])
            .env(VAR, &path)
            .output()
            .unwrap();
        assert_eq!(child.status.code(), Some(77), "{child:?}");
        let mut db = Store::open(&path, single_slot()).unwrap();
        assert_eq!(db.sent().unwrap().len(), 1);
        assert!(db.claim().unwrap().is_none());
        db.verify_replay().unwrap();
    }
}
