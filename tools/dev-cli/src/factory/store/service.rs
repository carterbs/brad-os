//! Durable mailbox for authenticated service inputs and session receipts.
//! The journal remains authoritative for application order and deduplication.
//! The host must initialize the service before starting its executors.
use super::*;

const RETRY_CONFLICT: &str = "retry launch head or binding mismatch";

pub(in crate::factory) fn retry_launch(
    conn: &Connection,
    state: &Snapshot,
    run: u64,
    head: &str,
) -> Result<(), String> {
    // Preflight may finish before Started. An independently persisted
    // provider binding contradicts a never-started snapshot.
    let row:Option<(String,Option<String>)>=conn.query_row(
        "SELECT o.effect,b.session FROM outbox o LEFT JOIN service_bindings b ON b.operation=o.key
         WHERE o.sent=1 AND o.retired=1 AND o.launch=?",
        [run.to_string()],|row|Ok((row.get(0)?,row.get(1)?))
    ).optional().map_err(error)?;
    let (effect, saved) = row.ok_or(RETRY_CONFLICT)?;
    let attempt = state.runs.get(&run).ok_or(RETRY_CONFLICT)?;
    let matches_session = match (saved.as_deref(), attempt.session.as_deref()) {
        (None, None) => attempt.started.is_none(),
        (Some(a), Some(b)) => codex::Binding::restore(a)
            .is_ok_and(|binding| binding.run() == run && Ok(binding) == codex::Binding::restore(b)),
        _ => false,
    };
    require(
        matches_session
            && matches!(serde_json::from_str(&effect).map_err(error)?,
        Effect::Launch{run:id,head:h,..} if id==run && h==head),
        RETRY_CONFLICT,
    )
}

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS artifact_stage(run INTEGER PRIMARY KEY, path TEXT NOT NULL, dev INTEGER NOT NULL, inode INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS artifact_records(run INTEGER PRIMARY KEY, record TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS service_reports(
 run INTEGER PRIMARY KEY, head TEXT NOT NULL, report TEXT NOT NULL, recovered_after INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS service_questions(
    run INTEGER PRIMARY KEY, question TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS service_config(
    singleton INTEGER PRIMARY KEY CHECK(singleton=1),
    digest TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS service_ingress(
    seq INTEGER PRIMARY KEY,
    source TEXT NOT NULL,
    id TEXT NOT NULL,
    request TEXT NOT NULL,
    consumed INTEGER NOT NULL DEFAULT 0 CHECK(consumed IN (0,1)),
    rejection TEXT,
    UNIQUE(source,id));
CREATE INDEX IF NOT EXISTS service_pending ON service_ingress(seq) WHERE consumed=0;
CREATE TABLE IF NOT EXISTS service_merge(
 operation TEXT PRIMARY KEY NOT NULL REFERENCES outbox(key),
 effect TEXT NOT NULL, stage TEXT NOT NULL CHECK(stage IN ('claimed','armed','sealed')));
CREATE TABLE IF NOT EXISTS service_launch(
 operation TEXT PRIMARY KEY NOT NULL REFERENCES outbox(key),
 tag TEXT NOT NULL UNIQUE, prompt TEXT NOT NULL, thread TEXT,
 sealed INTEGER NOT NULL DEFAULT 0 CHECK(sealed=0 OR (sealed=1 AND thread IS NULL)));
CREATE TABLE IF NOT EXISTS service_bindings(
    operation TEXT PRIMARY KEY NOT NULL REFERENCES outbox(key),
    session TEXT NOT NULL);
CREATE UNIQUE INDEX IF NOT EXISTS service_turn ON service_bindings(
    json_extract(session,'$.thread'),json_extract(session,'$.turn'))
    WHERE json_valid(session);";

fn managed(effect: &Effect) -> bool {
    !matches!(effect, Effect::Release(_))
}

impl Store {
    pub(in crate::factory) fn save_report(
        &self,
        n: u64,
        head: &str,
        report: &str,
        recovered: bool,
    ) -> Result<(), String> {
        require(
            !report.trim().is_empty() && report.len() <= 4096 && self.assigned_head(n)? == head,
            "invalid report binding",
        )?;
        let cutoff = if recovered {
            self.snapshot()?
                .runs
                .keys()
                .next_back()
                .copied()
                .unwrap_or(0)
        } else {
            0
        };
        self.conn
            .execute(
                "INSERT INTO service_reports SELECT ?,?,?,?
                WHERE NOT EXISTS(SELECT 1 FROM project
                    WHERE json_extract(snapshot,'$.runs.'||?1||'.phase.Stopped')='owner-abandoned')
                ON CONFLICT(run) DO NOTHING",
                params![n, head, report, cutoff],
            )
            .map_err(error)?;
        let (h, v, _) = self.report_for(n)?.ok_or("missing report")?;
        require(h == head && v == report, "conflicting report")
    }
    pub(in crate::factory) fn report_for(
        &self,
        n: u64,
    ) -> Result<Option<(String, String, u64)>, String> {
        self.conn
            .query_row(
                "SELECT head,report,recovered_after FROM service_reports WHERE run=?",
                [n],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .map_err(error)
    }

    /// Only a bounded worker question belongs here. Keep this text out of
    /// reducer inputs, events, snapshots and transport diagnostics.
    pub fn record_question(&mut self, run: u64, question: &str) -> Result<(), String> {
        const INVALID: &str = "invalid worker question";
        const UNBOUND: &str = "no matching live worker turn";
        const UNAVAILABLE: &str = "question storage unavailable";
        require(!question.chars().any(char::is_control), INVALID)?;
        let question = question.trim();
        require(
            (1..=codex::BLOCKER_BYTES).contains(&question.len()),
            INVALID,
        )?;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| UNAVAILABLE)?;
        let (tx, state) = guard::before(tx, &self.policy, None).map_err(|_| UNAVAILABLE)?;
        let attempt = state.runs.get(&run).ok_or(UNBOUND)?;
        require(
            matches!(
                attempt.phase,
                RunPhase::Running | RunPhase::Unknown | RunPhase::Escalated
            ) && attempt.stopped.is_none()
                && attempt.quarantine.is_none(),
            UNBOUND,
        )?;
        let binding = codex::Binding::restore(attempt.session.as_deref().ok_or(UNBOUND)?)
            .map_err(|_| UNBOUND)?;
        let saved: String = tx
            .query_row(
                "SELECT b.session FROM service_bindings b JOIN outbox o ON b.operation=o.key
             WHERE o.sent=1 AND o.launch=?",
                [run.to_string()],
                |r| r.get(0),
            )
            .map_err(|_| UNBOUND)?;
        require(
            binding.run() == run
                && codex::Binding::restore(&saved).map_err(|_| UNBOUND)? == binding,
            UNBOUND,
        )?;
        tx.execute(
            "INSERT INTO service_questions(run,question) VALUES(?,?) ON CONFLICT(run) DO NOTHING",
            params![run, question],
        )
        .map_err(|_| UNAVAILABLE)?;
        let same: bool = tx
            .query_row(
                "SELECT question=? FROM service_questions WHERE run=?",
                params![question, run],
                |r| r.get(0),
            )
            .map_err(|_| UNAVAILABLE)?;
        require(same, "conflicting worker question")?;
        tx.commit().map_err(|_| UNAVAILABLE.into())
    }

    /// Privileged foreman lookup. The caller authenticates the reader.
    pub fn question(&self, run: u64) -> Result<Option<String>, String> {
        const UNAVAILABLE: &str = "question storage unavailable";
        let exists:bool=self.conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='service_questions')",
            [],|r|r.get(0)
        ).map_err(|_|UNAVAILABLE)?;
        if !exists {
            return Ok(None);
        }
        self.conn
            .query_row(
                "SELECT question FROM service_questions WHERE run=?",
                [run],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| UNAVAILABLE.into())
    }

    /// Latest committed event sequence, including any quarantine notice.
    pub fn event_head(&self) -> Result<u64, String> {
        self.conn
            .query_row("SELECT coalesce(max(seq),0) FROM events", [], |row| {
                row.get(0)
            })
            .map_err(|_| "event head unavailable".into())
    }

    /// Pin the trusted executor configuration separately from the reducer
    /// policy. Restarting with different executor settings requires migration.
    pub fn service_init(&mut self, config_digest: &str) -> Result<(), String> {
        require(
            nonempty(config_digest),
            "missing service configuration digest",
        )?;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        tx.execute_batch(SCHEMA).map_err(error)?;
        tx.execute(
            "INSERT INTO service_config VALUES(1,?) ON CONFLICT(singleton) DO NOTHING",
            [config_digest],
        )
        .map_err(error)?;
        let pinned: String = tx
            .query_row(
                "SELECT digest FROM service_config WHERE singleton=1",
                [],
                |row| row.get(0),
            )
            .map_err(error)?;
        require(
            pinned == config_digest,
            "service configuration digest mismatch",
        )?;
        tx.commit().map_err(error)
    }

    pub fn check_retry_launch(&self, state: &Snapshot, run: u64, head: &str) -> Result<(), String> {
        retry_launch(&self.conn, state, run, head)
    }

    /// A successful return acknowledges durable receipt only. Authenticate
    /// the source and actor before handing an envelope to this method.
    pub fn enqueue(&mut self, input: &Envelope) -> Result<(), String> {
        require(
            nonempty(&input.source) && nonempty(&input.id),
            "missing input identity",
        )?;
        require(
            !matches!(
                input.command,
                Command::ProjectConflict(_)
                    | Command::RecoverTask {
                        action: Recovery::ReviewOnce(_)
                            | Recovery::RecheckFinding(_)
                            | Recovery::CompleteFinding(_),
                        ..
                    }
                    | Command::RetireUnbound(_)
                    | Command::Restart { .. }
                    | Command::CancelObserved { .. }
                    | Command::WithdrawMerge { .. }
            ),
            "internal command",
        )?;
        let body = serde_json::to_string(input).map_err(error)?;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        // A local CLI may queue the first command before the supervisor
        // starts. It may create the mailbox but never selects the digest.
        tx.execute_batch(SCHEMA).map_err(error)?;
        let conflict: bool = tx
            .query_row(
                "SELECT EXISTS(
               SELECT 1 FROM service_ingress WHERE source=?1 AND id=?2 AND request<>?3
               UNION ALL SELECT 1 FROM inbox WHERE source=?1 AND id=?2 AND request<>?3)",
                params![input.source, input.id, body],
                |r| r.get(0),
            )
            .map_err(error)?;
        require(!conflict, "conflicting input identity")?;
        tx.execute(
            "INSERT INTO service_ingress(source,id,request) VALUES(?,?,?)
                    ON CONFLICT(source,id) DO NOTHING",
            params![input.source, input.id, body],
        )
        .map_err(error)?;
        tx.commit().map_err(error)
    }

    /// Only expose mailbox submissions. The journal can commit before a
    /// consumer acknowledges the entry, so read both in one snapshot.
    pub fn mailbox_status(
        &self,
        source: &str,
        id: &str,
    ) -> Result<Option<(Envelope, String)>, String> {
        const UNAVAILABLE: &str = "mailbox status unavailable";
        let exists:bool = self.conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='service_ingress')",
            [], |row|row.get(0)
        ).map_err(|_|UNAVAILABLE)?;
        if !exists {
            return Ok(None);
        }
        // Project the result tag only. Never return a stored rejection reason
        // or the full transition, which includes unrelated project state.
        let row: Option<(String, String)> = self
            .conn
            .query_row(
                "SELECT q.request, CASE
                WHEN q.rejection IS NOT NULL OR q.request<>i.request THEN 'rejected'
                WHEN i.seq IS NULL AND q.consumed=0 THEN 'queued'
                WHEN json_type(i.response,'$.Err')='text' THEN 'rejected'
                WHEN json_type(i.response,'$.Ok')='object' THEN 'applied'
             END
             FROM service_ingress q LEFT JOIN inbox i USING(source,id)
             WHERE q.source=? AND q.id=?",
                params![source, id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(|_| UNAVAILABLE)?;
        let Some((raw, status)) = row else {
            return Ok(None);
        };
        let input: Envelope = serde_json::from_str(&raw).map_err(|_| UNAVAILABLE)?;
        require(input.source == source && input.id == id, UNAVAILABLE)?;
        Ok(Some((input, status)))
    }

    pub(in crate::factory) fn ingress_count(&self) -> Result<u64, String> {
        self.conn
            .query_row(
                "SELECT count(*) FROM service_ingress WHERE consumed=0",
                [],
                |r| r.get(0),
            )
            .map_err(error)
    }

    /// Multiple consumers may observe the same head. None can advance beyond
    /// it until apply has committed. A crash between apply and the acknowledgement
    /// simply replays the stored response. Only one consumer reports progress.
    pub fn consume(&mut self) -> Result<bool, String> {
        loop {
            let head: Option<(i64, String)> = self
                .conn
                .query_row(
                    "SELECT seq,request FROM service_ingress WHERE consumed=0 ORDER BY seq LIMIT 1",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()
                .map_err(error)?;
            let Some((seq, body)) = head else {
                return Ok(false);
            };
            let input: Envelope = serde_json::from_str(&body).map_err(error)?;
            let rejection = match self.apply(&input) {
                Ok(_) => None,
                // A late binding is a permanent refusal for this request.
                // Keep the rejection in the mailbox, outside reducer replay.
                Err(reason)
                    if reason == RETRY_CONFLICT
                        && matches!(
                            input.command,
                            Command::RecoverTask {
                                action: Recovery::RetryOnce { .. },
                                ..
                            }
                        ) =>
                {
                    Some(reason)
                }
                Err(reason) => {
                    // Store::apply journals domain rejections, including stale
                    // revisions. Clock jumps, quarantine and storage failures
                    // must leave the head intact for recovery.
                    let response = serde_json::to_string(&Result::<Transition, _>::Err(&reason))
                        .map_err(error)?;
                    let recorded: bool = self
                        .conn
                        .query_row(
                            "SELECT EXISTS(SELECT 1 FROM inbox WHERE source=? AND id=?
                         AND (request<>? OR response=?))",
                            params![input.source, input.id, body, response],
                            |r| r.get(0),
                        )
                        .map_err(error)?;
                    if !recorded {
                        return Err(reason);
                    }
                    Some(reason)
                }
            };
            let changed = self
                .conn
                .execute(
                    "UPDATE service_ingress SET consumed=1,rejection=?
                WHERE seq=? AND consumed=0",
                    params![rejection, seq],
                )
                .map_err(error)?;
            if changed == 0 {
                continue;
            }
            if let Some(reason) = rejection {
                return Err(format!("rejected input: {reason}"));
            }
            return Ok(true);
        }
    }

    /// Distribution has its own executor and credentials.
    pub fn service_claim(&mut self) -> Result<Option<(String, Effect)>, String> {
        self.claim_matching(managed)
    }

    // Probe before the send linearization point, without holding a transaction
    // over GitHub I/O. Continue cancellations and observations during an outage.
    pub(in crate::factory) fn guarded_claim(
        &mut self,
        protected: impl FnOnce() -> bool,
    ) -> Result<Option<(String, Effect)>, String> {
        let waiting: bool = self
            .conn
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM outbox
             WHERE sent=0 AND retired=0 AND launch IS NOT NULL)",
                [],
                |r| r.get(0),
            )
            .map_err(error)?;
        let allow = waiting && protected();
        self.claim_matching_with(
            |e| managed(e) && (allow || !matches!(e, Effect::Launch { .. })),
            Self::record_worker_claim,
        )
    }

    /// Read the immutable assignment even after the launch has retired.
    pub fn assigned_head(&self, run: u64) -> Result<String, String> {
        let raw: String = self
            .conn
            .query_row(
                "SELECT effect FROM outbox WHERE sent=1 AND launch=?",
                [run.to_string()],
                |r| r.get(0),
            )
            .map_err(error)?;
        match serde_json::from_str(&raw).map_err(error)? {
            Effect::Launch { run: id, head, .. } if id == run => Ok(head),
            _ => Err("inconsistent launch record".into()),
        }
    }

    /// Reconcile these operations by key. Never dispatch a second time.
    pub fn service_outstanding(&self) -> Result<Vec<(String, Effect)>, String> {
        Ok(self
            .sent()?
            .into_iter()
            .filter(|(_, e)| managed(e))
            .collect())
    }

    /// An acknowledgement can race cancellation or recovery. Retain the
    /// original binding even after the launch effect has been retired.
    pub fn bind(&mut self, key: &str, session: &str) -> Result<(), String> {
        require(nonempty(session), "missing session")?;
        let changed = self
            .conn
            .execute(
                "INSERT INTO service_bindings(operation,session)
            SELECT key,? FROM outbox WHERE key=? AND sent=1 AND launch IS NOT NULL
            AND NOT EXISTS(SELECT 1 FROM project
                WHERE json_extract(snapshot,'$.runs.'||outbox.launch||'.phase.Stopped')='owner-abandoned')
            AND NOT EXISTS(SELECT 1 FROM service_launch l WHERE l.operation=outbox.key
                AND (l.thread IS NULL OR l.thread=?3 OR l.thread IS NOT json_extract(?1,'$.thread')
                     OR launch IS NOT CAST(json_extract(?1,'$.run') AS TEXT)))
            ON CONFLICT(operation) DO UPDATE SET session=excluded.session
            WHERE service_bindings.session=excluded.session",
                params![session, key, Self::HOST_PR],
            )
            .map_err(error)?;
        require(
            changed == 1,
            "unknown launch or conflicting session binding",
        )
    }

    pub fn binding(&self, key: &str) -> Result<Option<String>, String> {
        self.conn
            .query_row(
                "SELECT session FROM service_bindings WHERE operation=?",
                [key],
                |r| r.get(0),
            )
            .optional()
            .map_err(error)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::{agree, policy};
    use std::sync::{Arc, Barrier};
    use tempfile::tempdir;

    fn open(path: &Path) -> Store {
        let mut db = Store::open(path, policy()).unwrap();
        db.service_init("digest").unwrap();
        db
    }

    fn start_turn(db: &mut Store, run: u64, thread: &str) {
        let binding = codex::Binding::new(run, thread.into(), "turn".into()).unwrap();
        db.apply(&Envelope {
            actor: Actor::Provider,
            id: format!("start-{run}"),
            command: Command::Observe {
                run,
                report: binding.started(Model::Sol),
            },
            ..agree(1)
        })
        .unwrap();
    }

    #[test]
    fn private_question_is_bounded_immutable_and_persistent() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("db");
        let mut db = Store::open(&path, policy()).unwrap();
        assert_eq!(db.question(1).unwrap(), None);
        db.service_init("digest").unwrap();
        db.apply(&agree(1)).unwrap();
        let (key, _) = db.service_claim().unwrap().unwrap();
        let binding = codex::Binding::new(1, "worker".into(), "turn".into()).unwrap();
        db.bind(&key, &serde_json::to_string(&binding).unwrap())
            .unwrap();
        assert!(db.record_question(1, "Too early?").is_err());
        start_turn(&mut db, 1, "worker");
        let head = db.event_head().unwrap();
        let snapshot = db.snapshot().unwrap();
        for invalid in [
            "",
            "  ",
            "\nprivate",
            "private\u{85}",
            "a\0b",
            &"é".repeat(65537),
        ] {
            assert!(db.record_question(1, invalid).is_err());
        }
        assert_eq!(db.question(1).unwrap(), None);
        let text = "é".repeat(65536);
        db.record_question(1, &format!("  {text}  ")).unwrap();
        db.record_question(1, &text).unwrap();
        assert!(db.record_question(1, "Replacement?").is_err());
        assert_eq!(db.event_head().unwrap(), head);
        assert_eq!(db.snapshot().unwrap(), snapshot);
        drop(db);
        let mut db = open(&path);
        assert_eq!(db.question(1).unwrap(), Some(text));
        assert_eq!(db.question(2).unwrap(), None);
        db.apply(&Envelope {
            actor: Actor::Provider,
            command: Command::Observe {
                run: 1,
                report: Report::Cancelled,
            },
            ..agree(2)
        })
        .unwrap();
        assert!(db.record_question(1, "Late?").is_err());
        db.verify_replay().unwrap();
    }

    #[test]
    fn unknown_run_requires_an_exact_saved_binding() {
        let dir = tempdir().unwrap();
        let mut db = open(&dir.path().join("db"));
        for id in 1..=2 {
            db.apply(&agree(id)).unwrap();
            let (key, _) = db.service_claim().unwrap().unwrap();
            start_turn(&mut db, id.into(), &format!("worker-{id}"));
            assert!(db.record_question(id.into(), "Unbound?").is_err());
            let binding = codex::Binding::new(
                id.into(),
                format!("worker-{id}"),
                if id == 1 { "turn" } else { "other" }.into(),
            )
            .unwrap();
            db.bind(&key, &serde_json::to_string(&binding).unwrap())
                .unwrap();
        }
        db.restart(&Envelope {
            actor: Actor::Provider,
            command: Command::Recover,
            ..agree(3)
        })
        .unwrap();
        assert_eq!(db.snapshot().unwrap().runs[&1].phase, RunPhase::Unknown);
        db.record_question(1, "A?").unwrap();
        assert!(db.record_question(2, "B?").is_err());
        assert!(db.record_question(99, "C?").is_err());
        assert!(db.question(2).unwrap().is_none());
        db.conn.execute("DELETE FROM claims", []).unwrap();
        assert!(db.record_question(1, "A?").is_err());
        assert!(db.incident().unwrap().is_some());
    }

    #[test]
    fn event_head_includes_the_durable_quarantine_notice() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("db");
        let mut db = Store::open(&path, policy()).unwrap();
        assert_eq!(db.event_head().unwrap(), 0);
        db.apply(&agree(1)).unwrap();
        let before = db.event_head().unwrap();
        assert_eq!(db.events(0, 100).unwrap().last().unwrap().sequence, before);
        db.conn.execute("DELETE FROM claims", []).unwrap();
        assert!(db.claim().is_err());
        assert!(db.incident().unwrap().is_some());
        drop(db);
        let db = Store::open_existing(&path, policy()).unwrap();
        let notices = db.events(before, 100).unwrap();
        assert_eq!(notices.len(), 1);
        assert!(notices[0].summary.contains("dispatch quarantined"));
        assert_eq!(notices[0].sequence, before + 1);
        assert_eq!(db.event_head().unwrap(), notices[0].sequence);
    }

    #[test]
    fn mailbox_status_is_scoped_and_survives_unacknowledged_commits() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("db");
        let mut db = Store::open(&path, policy()).unwrap();
        let first = agree(1);
        let mut stale = agree(2);
        stale.expected = Some(0);
        let status = |db: &Store, e: &Envelope| db.mailbox_status(&e.source, &e.id).unwrap();
        assert_eq!(status(&db, &first), None);
        db.enqueue(&first).unwrap();
        db.enqueue(&stale).unwrap();
        assert_eq!(status(&db, &first), Some((first.clone(), "queued".into())));
        assert_eq!(db.mailbox_status("other", &first.id).unwrap(), None);
        db.apply(&first).unwrap();
        db.apply(&stale).unwrap_err();
        drop(db);
        let mut db = open(&path);
        for acknowledged in [false, true] {
            if acknowledged {
                db.consume().unwrap();
                db.consume().unwrap_err();
            }
            assert_eq!(status(&db, &first), Some((first.clone(), "applied".into())));
            assert_eq!(
                status(&db, &stale),
                Some((stale.clone(), "rejected".into()))
            );
        }
        db.conn
            .execute_batch("UPDATE service_ingress SET request='sensitive malformed data'")
            .unwrap();
        assert_eq!(
            db.mailbox_status(&first.source, &first.id).unwrap_err(),
            "mailbox status unavailable"
        );
    }

    #[test]
    fn local_mailbox_accepts_commands_before_first_executor_start() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("db");
        let mut cli = Store::open(&path, policy()).unwrap();
        cli.enqueue(&agree(1)).unwrap();
        assert!(cli.snapshot().unwrap().issues.is_empty());
        drop(cli);
        let mut db = open(&path);
        assert!(db.consume().unwrap());
        assert!(!db.consume().unwrap());
        assert_eq!(db.snapshot().unwrap().version, 1);
    }

    #[test]
    fn consumes_in_receipt_order_and_reopens_after_interrupted_ack() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("db");
        let mut db = open(&path);
        assert!(db.service_init("").is_err());
        assert!(db.service_init("another").is_err());
        let first = agree(9);
        let mut stale = agree(2);
        stale.expected = Some(0);
        db.enqueue(&first).unwrap();
        db.enqueue(&stale).unwrap();
        db.enqueue(&first).unwrap();
        db.enqueue(&agree(1)).unwrap();
        let mut conflicting = first.clone();
        conflicting.at = 10;
        assert!(db.enqueue(&conflicting).is_err());
        db.conn
            .execute_batch(
                "CREATE TEMP TRIGGER interrupt BEFORE UPDATE ON service_ingress
             BEGIN SELECT RAISE(ABORT,'simulated crash after apply'); END;",
            )
            .unwrap();
        assert!(db.consume().is_err());
        assert_eq!(db.snapshot().unwrap().runs[&1].issue, 9);
        drop(db);
        let mut db = open(&path);
        assert!(db.consume().unwrap());
        assert_eq!(db.snapshot().unwrap().version, 1);
        assert_eq!(db.consume().unwrap_err(), "rejected input: stale version");
        db.enqueue(&stale).unwrap();
        assert!(db.consume().unwrap());
        assert!(!db.consume().unwrap());
        let state = db.snapshot().unwrap();
        assert_eq!(state.version, 2);
        assert_eq!(state.runs[&2].issue, 1);
        assert!(db.enqueue(&conflicting).is_err());
        db.verify_replay().unwrap();
    }

    #[test]
    fn clock_jump_is_deferred_until_explicit_reconciliation() {
        let dir = tempdir().unwrap();
        let mut db = open(&dir.path().join("db"));
        db.apply(&agree(1)).unwrap();
        let mut later = agree(2);
        later.at = 3601;
        db.enqueue(&later).unwrap();
        assert_eq!(db.consume().unwrap_err(), "clock jump requires Recover");
        assert_eq!(db.snapshot().unwrap().version, 1);
        let recovery = Envelope {
            actor: Actor::Provider,
            command: Command::Recover,
            id: "restart".into(),
            ..later.clone()
        };
        db.restart(&recovery).unwrap();
        assert!(db.consume().unwrap());
        assert!(!db.consume().unwrap());
        assert_eq!(db.snapshot().unwrap().version, 3);
    }

    #[test]
    fn racing_consumers_apply_and_claim_once() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("db");
        let gate = Arc::new(Barrier::new(2));
        let consumers = [open(&path), open(&path)].map(|mut db| {
            let gate = gate.clone();
            std::thread::spawn(move || {
                gate.wait();
                db.enqueue(&agree(1)).unwrap();
                let consumed = db.consume().unwrap();
                let claim = db.service_claim().unwrap();
                (consumed, claim)
            })
        });
        let results = consumers.map(|c| c.join().unwrap());
        assert_eq!(results.iter().filter(|(ok, _)| *ok).count(), 1);
        let claims: Vec<_> = results.into_iter().filter_map(|(_, claim)| claim).collect();
        assert_eq!(claims.len(), 1);
        let mut db = open(&path);
        assert_eq!(db.service_outstanding().unwrap(), claims);
        assert!(db.service_claim().unwrap().is_none());
        assert_eq!(db.snapshot().unwrap().version, 1);
    }

    #[test]
    fn one_provider_turn_cannot_be_assigned_to_multiple_launches() {
        let dir = tempdir().unwrap();
        let mut db = open(&dir.path().join("db"));
        db.apply(&agree(1)).unwrap();
        db.apply(&agree(2)).unwrap();
        let (first, _) = db.service_claim().unwrap().unwrap();
        let (second, _) = db.service_claim().unwrap().unwrap();
        let binding = |run, turn: &str| {
            serde_json::json!({"run":run,"thread":"session","turn":turn}).to_string()
        };
        db.bind(&first, &binding(1, "turn")).unwrap();
        db.bind(&first, &binding(1, "turn")).unwrap();
        assert!(db.bind(&second, &binding(2, "turn")).is_err());
        assert_eq!(db.binding(&second).unwrap(), None);
        db.bind(&second, &binding(2, "resumed")).unwrap();
    }

    #[test]
    fn binding_survives_launch_retirement_and_cannot_be_reassigned() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("db");
        let mut db = open(&path);
        let state = db.apply(&agree(1)).unwrap().state;
        let key = state.pending.keys().next().unwrap();
        assert!(db.bind(key, "thread/turn").is_err());
        db.service_claim().unwrap().unwrap();
        assert!(db.binding(key).unwrap().is_none());
        assert!(db.bind(key, " ").is_err());
        db.bind(key, "thread/turn").unwrap();
        let head = db.assigned_head(1).unwrap();
        assert!(db.save_report(1, "wrong", "summary", true).is_err());
        db.save_report(1, &head, "summary", true).unwrap();
        db.save_report(1, &head, "summary", false).unwrap();
        assert!(db.save_report(1, &head, "other", true).is_err());
        assert_eq!(db.report_for(1).unwrap(), Some((head, "summary".into(), 1)));
        let cancel = Envelope {
            command: Command::Cancel(1),
            expected: Some(1),
            ..agree(2)
        };
        db.apply(&cancel).unwrap();
        assert!(db.service_outstanding().unwrap().is_empty());
        let (control, _) = db.service_claim().unwrap().unwrap();
        assert!(db.bind(&control, "thread/turn").is_err());
        drop(db);
        let mut db = open(&path);
        db.bind(key, "thread/turn").unwrap();
        assert!(db.bind(key, "other").is_err());
        assert_eq!(db.binding(key).unwrap().as_deref(), Some("thread/turn"));
        assert!(!managed(&Effect::Release(ReleaseEffect {
            sha: "test".into(),
            attempt: 1,
            action: ReleaseAction::MacQa
        })));
    }
}

// Project the existing immutable decision journal directly. Reading history
// must still work if the executor is down or its health file is unavailable.
impl Store {
    pub fn failure_page(
        &self,
        after: Option<u64>,
        limit: u32,
    ) -> Result<serde_json::Value, String> {
        if !(1..=100).contains(&limit) || after.is_some_and(|n| n > i64::MAX as u64) {
            return Err("invalid page".into());
        }
        let mut stmt=self.conn.prepare(r#"
        WITH outcomes AS (
          SELECT seq,json_extract(observed,'$.at') AS at,
            coalesce(json_extract(observed,'$.command.Observe.run'),
                     json_extract(observed,'$.command.RecoverTask.run')) AS run,
            CASE WHEN substr(response,1,6)<>'{"Err"' THEN json_extract(observed,'$.command.Receipt.key') END AS effect,
            CASE
              WHEN substr(response,1,6)='{"Err"' THEN 'Rejected'
              WHEN json_type(observed,'$.command.Observe.report.Blocked') IS NOT NULL THEN 'WorkerBlocked'
              WHEN json_extract(observed,'$.command.Observe.report') IN ('Transient','Unknown','Escalate','Cancelled')
                THEN json_extract(observed,'$.command.Observe.report')
              WHEN json_type(observed,'$.command.Receipt.result.Failed') IS NOT NULL THEN 'ReceiptFailed'
              WHEN json_extract(observed,'$.command.Receipt.result') IN ('PrClosed','LostRace','BaseChanged','Unknown','Absent')
                THEN json_extract(observed,'$.command.Receipt.result')
              WHEN json_extract(observed,'$.command.RecoverTask.action.Guide.rationale') LIKE 'Mac QA fail %' THEN 'QaFailed'
            END AS kind
          FROM inbox WHERE seq>?1)
        SELECT seq,at,run,effect,kind FROM outcomes WHERE kind IS NOT NULL
        ORDER BY CASE WHEN ?2 THEN -seq ELSE seq END LIMIT ?3"#).map_err(error)?;
        let mut rows = stmt
            .query_map(params![after.unwrap_or(0), after.is_none(), limit], |r| {
                Ok(
                    serde_json::json!({"sequence":r.get::<_,u64>(0)?,"at":r.get::<_,u64>(1)?,
                "run":r.get::<_,Option<u64>>(2)?,"effect":r.get::<_,Option<String>>(3)?,
                "kind":r.get::<_,String>(4)?}),
                )
            })
            .map_err(error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(error)?;
        if after.is_none() {
            rows.reverse();
        }
        let cursor = rows
            .last()
            .and_then(|r| r["sequence"].as_u64())
            .or(after)
            .unwrap_or(0);
        Ok(serde_json::json!({"records":rows,"next_after":cursor}))
    }
}
