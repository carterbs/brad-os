//! Minimal provider activity projection. Provider identities and item contents
//! are used only while validating a fact and are never stored here.
use super::*;
use crate::factory::codex::Binding;
use rusqlite::{OptionalExtension, TransactionBehavior};

pub(super) const MIGRATION: &str = "
CREATE TABLE worker_activity(
    run INTEGER PRIMARY KEY NOT NULL CHECK(run > 0),
    turn_started_at_ms INTEGER,
    start_source INTEGER NOT NULL CHECK(start_source IN (0,1,2)),
    last_activity_at_ms INTEGER,
    tool_state_at_ms INTEGER,
    tool_running INTEGER CHECK(tool_running IN (0,1)),
    covered INTEGER NOT NULL CHECK(covered IN (0,1)),
    CHECK(turn_started_at_ms IS NULL OR turn_started_at_ms >= 0),
    CHECK(last_activity_at_ms IS NULL OR last_activity_at_ms >= 0),
    CHECK(tool_state_at_ms IS NULL OR tool_state_at_ms >= 0)
);
PRAGMA user_version=3;";

fn normalized_sql(sql: &str) -> String {
    sql.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_ascii_uppercase()
}

/// Apply the new projection to old databases, while accepting an exact current
/// table in a database whose legacy scheduler version was deliberately reset.
/// Any other preexisting table is treated as corruption instead of adopted.
pub(super) fn migrate(conn: &Connection) -> Result<(), String> {
    let exists: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='worker_activity')",
            [],
            |row| row.get(0),
        )
        .map_err(error)?;
    if exists {
        verify_schema(conn)?;
        conn.execute_batch("PRAGMA user_version=3;")
            .map_err(error)?;
    } else {
        conn.execute_batch(MIGRATION).map_err(error)?;
    }
    verify_schema(conn)
}

pub(super) fn verify_schema(conn: &Connection) -> Result<(), String> {
    let actual: String = conn
        .query_row(
            "SELECT sql FROM sqlite_schema WHERE type='table' AND name='worker_activity'",
            [],
            |row| row.get(0),
        )
        .map_err(error)?;
    let expected = MIGRATION
        .split(';')
        .next()
        .ok_or("invalid worker activity migration")?;
    require(
        normalized_sql(&actual) == normalized_sql(expected),
        "worker activity schema mismatch",
    )
}

pub const QUIET_AFTER_MS: u64 = 5 * 60 * 1000;
pub const STALLED_AFTER_MS: u64 = 10 * 60 * 1000;

#[derive(Debug, Clone, Eq, PartialEq, serde::Serialize)]
pub struct Activity {
    pub turn_started_at_ms: Option<u64>,
    pub last_activity_at_ms: Option<u64>,
    pub tool_running: Option<bool>,
    pub covered: bool,
}

#[derive(Debug, Clone, Copy, Eq, PartialEq)]
pub enum ActivityProgress {
    Productive,
    Quiet,
    Stalled,
    Unknown,
}

impl Activity {
    pub fn progress(&self, now_ms: u64) -> ActivityProgress {
        if !self.covered {
            return ActivityProgress::Unknown;
        }
        let Some(since) = self.last_activity_at_ms.or(self.turn_started_at_ms) else {
            return ActivityProgress::Unknown;
        };
        if now_ms < since {
            return ActivityProgress::Unknown;
        }
        let elapsed = now_ms - since;
        if elapsed >= STALLED_AFTER_MS {
            ActivityProgress::Stalled
        } else if elapsed >= QUIET_AFTER_MS {
            ActivityProgress::Quiet
        } else {
            ActivityProgress::Productive
        }
    }
}

#[derive(Debug, Clone, Copy, Eq, PartialEq)]
pub enum ActivityKind {
    ToolStarted,
    ToolCompleted,
    ToolCompletedWithOtherRunning,
    TurnCompleted,
}

#[derive(Debug, Clone, Eq, PartialEq)]
pub struct ActivityReading {
    pub turn_started_at_ms: Option<u64>,
    pub last_activity_at_ms: Option<u64>,
    pub tool_state_at_ms: Option<u64>,
    pub tool_running: Option<bool>,
}

fn timestamp(value: Option<i64>) -> Result<Option<u64>, String> {
    value.map(|v| u64::try_from(v).map_err(error)).transpose()
}

fn stored(conn: &Connection, run: u64) -> Result<Option<Activity>, String> {
    let row: Option<(Option<i64>, Option<i64>, Option<i64>, Option<i64>, i64)> = conn
        .query_row(
            "SELECT turn_started_at_ms,last_activity_at_ms,tool_state_at_ms,tool_running,covered
             FROM worker_activity WHERE run=?",
            [i64::try_from(run).map_err(error)?],
            |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                ))
            },
        )
        .optional()
        .map_err(error)?;
    row.map(|(started, last, _state, running, covered)| {
        Ok(Activity {
            turn_started_at_ms: timestamp(started)?,
            last_activity_at_ms: timestamp(last)?,
            tool_running: if covered == 1 {
                running.map(|value| value == 1)
            } else {
                None
            },
            covered: covered == 1,
        })
    })
    .transpose()
}

fn verify_binding(conn: &Connection, binding: &Binding) -> Result<(), String> {
    let state = super::verified(conn)?;
    let run = state
        .runs
        .get(&binding.run())
        .ok_or("unknown worker activity run")?;
    require(run.stopped.is_none(), "worker activity run is terminal")?;
    let saved = run
        .session
        .as_deref()
        .ok_or("worker activity binding unavailable")?;
    require(
        Binding::restore(saved)? == *binding,
        "worker activity binding mismatch",
    )?;
    let durable: String = conn
        .query_row(
            "SELECT b.session FROM service_bindings b JOIN outbox o ON b.operation=o.key
             WHERE o.sent=1 AND o.launch=?",
            [binding.run().to_string()],
            |row| row.get(0),
        )
        .map_err(|_| "worker activity binding unavailable")?;
    require(
        Binding::restore(&durable)? == *binding,
        "worker activity binding mismatch",
    )
}

fn milliseconds(value: u64) -> Result<i64, String> {
    i64::try_from(value).map_err(error)
}

impl Store {
    /// Read the scheduler snapshot and the activity projection from one SQLite
    /// snapshot so a foreman never sees mismatched run generations.
    pub fn activity_view(&self) -> Result<(Snapshot, BTreeMap<u64, Activity>), String> {
        let tx = self.conn.unchecked_transaction().map_err(error)?;
        let state = super::read(&tx)?;
        let mut rows = tx
            .prepare("SELECT run FROM worker_activity ORDER BY run")
            .map_err(error)?;
        let ids = rows
            .query_map([], |row| row.get::<_, i64>(0))
            .map_err(error)?
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(error)?;
        drop(rows);
        let mut activities = BTreeMap::new();
        for id in ids {
            let run = u64::try_from(id).map_err(error)?;
            if let Some(activity) = stored(&tx, run)? {
                activities.insert(run, activity);
            }
        }
        tx.commit().map_err(error)?;
        Ok((state, activities))
    }

    /// Bind the initial quiet window to an authenticated successful turn/start.
    /// A provider timestamp supersedes the local receipt-time fallback.
    pub fn start_activity(
        &mut self,
        binding: &Binding,
        started_at_ms: u64,
        provider_time: bool,
    ) -> Result<(), String> {
        let run = i64::try_from(binding.run()).map_err(error)?;
        let started = milliseconds(started_at_ms)?;
        let source = if provider_time { 2_i64 } else { 1_i64 };
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        verify_binding(&tx, binding)?;
        let existing: Option<(Option<i64>, i64)> = tx
            .query_row(
                "SELECT turn_started_at_ms,start_source FROM worker_activity WHERE run=?",
                [run],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(error)?;
        match existing {
            None => {
                tx.execute(
                    "INSERT INTO worker_activity
                     (run,turn_started_at_ms,start_source,last_activity_at_ms,
                      tool_state_at_ms,tool_running,covered) VALUES(?,?,?,NULL,NULL,0,1)",
                    rusqlite::params![run, started, source],
                )
                .map_err(error)?;
            }
            Some((saved, saved_source)) if saved == Some(started) => {
                tx.execute(
                    "UPDATE worker_activity SET start_source=max(start_source,?),covered=1,
                     tool_running=coalesce(tool_running,0) WHERE run=?",
                    rusqlite::params![source, run],
                )
                .map_err(error)?;
            }
            Some((saved, saved_source)) if saved.is_none() || source > saved_source => {
                tx.execute(
                    "UPDATE worker_activity SET turn_started_at_ms=?,start_source=?,covered=1,
                     tool_running=coalesce(tool_running,0) WHERE run=?",
                    rusqlite::params![started, source, run],
                )
                .map_err(error)?;
            }
            Some((_, 2)) if source == 2 => {
                tx.execute(
                    "UPDATE worker_activity SET covered=0,tool_running=NULL WHERE run=?",
                    [run],
                )
                .map_err(error)?;
            }
            Some(_) => {}
        }
        tx.commit().map_err(error)
    }

    /// A replayed turn/started notification supplies the provider's anchor but
    /// cannot by itself repair subscription coverage after a reconnect.
    pub fn observe_turn_start(
        &mut self,
        binding: &Binding,
        started_at_ms: u64,
    ) -> Result<(), String> {
        let run = i64::try_from(binding.run()).map_err(error)?;
        let started = milliseconds(started_at_ms)?;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        verify_binding(&tx, binding)?;
        let existing: Option<(Option<i64>, i64)> = tx
            .query_row(
                "SELECT turn_started_at_ms,start_source FROM worker_activity WHERE run=?",
                [run],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(error)?;
        match existing {
            None => {
                tx.execute(
                    "INSERT INTO worker_activity
                     (run,turn_started_at_ms,start_source,last_activity_at_ms,
                      tool_state_at_ms,tool_running,covered) VALUES(?,?,2,NULL,NULL,NULL,0)",
                    rusqlite::params![run, started],
                )
                .map_err(error)?;
            }
            Some((saved, 2)) if saved == Some(started) => {}
            Some((saved, source)) if saved.is_none() || source < 2 => {
                tx.execute(
                    "UPDATE worker_activity SET turn_started_at_ms=?,start_source=2 WHERE run=?",
                    rusqlite::params![started, run],
                )
                .map_err(error)?;
            }
            Some((_, 2)) => {
                tx.execute(
                    "UPDATE worker_activity SET covered=0,tool_running=NULL WHERE run=?",
                    [run],
                )
                .map_err(error)?;
            }
            Some(_) => {}
        }
        tx.commit().map_err(error)
    }

    /// Record one timestamped provider fact. Timestamps make duplicate and
    /// delayed events idempotent. A tool completion alone cannot prove that
    /// every overlapping tool has stopped; full history supplies that aggregate.
    pub fn observe_activity(
        &mut self,
        binding: &Binding,
        at_ms: u64,
        kind: ActivityKind,
    ) -> Result<(), String> {
        let run = i64::try_from(binding.run()).map_err(error)?;
        let at = milliseconds(at_ms)?;
        let running = match kind {
            ActivityKind::ToolStarted => Some(true),
            ActivityKind::ToolCompleted => None,
            ActivityKind::ToolCompletedWithOtherRunning => Some(true),
            ActivityKind::TurnCompleted => Some(false),
        }
        .map(i64::from);
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        verify_binding(&tx, binding)?;
        let existing: Option<(Option<i64>, Option<i64>, Option<i64>, Option<i64>, i64)> = tx
            .query_row(
                "SELECT turn_started_at_ms,last_activity_at_ms,tool_state_at_ms,tool_running,covered
                 FROM worker_activity WHERE run=?",
                [run],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?)),
            )
            .optional()
            .map_err(error)?;
        let (started, last, tool_state, old_running, covered) =
            existing.unwrap_or((None, None, None, None, 0));
        let contradictory_tie = tool_state == Some(at) && old_running != running;
        let (next_state_at, next_running, next_covered) = match tool_state {
            None => (Some(at), running, covered),
            Some(previous) if at > previous => (Some(at), running, covered),
            Some(previous) if at == previous => {
                if old_running == running {
                    (Some(previous), old_running, covered)
                } else {
                    (Some(previous), None, 0)
                }
            }
            Some(previous) => (Some(previous), old_running, covered),
        };
        let baseline = match (started, last) {
            (Some(started), Some(last)) => Some(started.max(last)),
            (started, last) => started.or(last),
        };
        let next_covered =
            if !contradictory_tie && next_covered == 0 && baseline.is_some_and(|seen| at > seen) {
                1
            } else {
                next_covered
            };
        let next_last = last.map_or(at, |previous| previous.max(at));
        tx.execute(
            "INSERT INTO worker_activity
             (run,turn_started_at_ms,start_source,last_activity_at_ms,
              tool_state_at_ms,tool_running,covered) VALUES(?, ?, 0, ?, ?, ?, ?)
             ON CONFLICT(run) DO UPDATE SET
               last_activity_at_ms=excluded.last_activity_at_ms,
               tool_state_at_ms=excluded.tool_state_at_ms,
               tool_running=excluded.tool_running,
               covered=excluded.covered",
            rusqlite::params![
                run,
                started,
                next_last,
                next_state_at,
                next_running,
                next_covered
            ],
        )
        .map_err(error)?;
        tx.commit().map_err(error)
    }

    /// Restore timestamp and tool-state facts from complete, correlated
    /// history. A history read cannot establish live event coverage after a
    /// reconnect; only a newer authenticated lifecycle observation can.
    pub fn restore_activity(
        &mut self,
        binding: &Binding,
        reading: &ActivityReading,
    ) -> Result<(), String> {
        let run = i64::try_from(binding.run()).map_err(error)?;
        let started = reading.turn_started_at_ms.map(milliseconds).transpose()?;
        let last = reading.last_activity_at_ms.map(milliseconds).transpose()?;
        let state_at = reading.tool_state_at_ms.map(milliseconds).transpose()?;
        let running = reading.tool_running.map(i64::from);
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        verify_binding(&tx, binding)?;
        let existing: Option<(Option<i64>, i64, Option<i64>, Option<i64>, Option<i64>, i64)> = tx
            .query_row(
                "SELECT turn_started_at_ms,start_source,last_activity_at_ms,
                        tool_state_at_ms,tool_running,covered
                 FROM worker_activity WHERE run=?",
                [run],
                |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                        row.get(5)?,
                    ))
                },
            )
            .optional()
            .map_err(error)?;
        let (old_started, old_source, old_last, old_state, old_running, old_covered) =
            existing.unwrap_or((None, 0, None, None, None, 0));
        let (next_state, next_running) = match (state_at, old_state) {
            (Some(next), Some(old)) if old > next => (Some(old), old_running),
            (Some(next), Some(old)) if old == next => (Some(old), running),
            (Some(next), _) => (Some(next), running),
            (None, Some(old)) => (Some(old), old_running),
            (None, None) => (None, running),
        };
        let stale_history = state_at.is_some_and(|next| old_state.is_some_and(|old| old > next));
        let covered = if stale_history { 0 } else { old_covered };
        let next_started = if old_source == 2 {
            old_started
        } else {
            started.or(old_started)
        };
        let next_source = if old_source == 2 || started.is_none() {
            old_source
        } else {
            2
        };
        let next_last = match (last, old_last) {
            (Some(next), Some(old)) => Some(next.max(old)),
            (next, old) => next.or(old),
        };
        tx.execute(
            "INSERT INTO worker_activity
             (run,turn_started_at_ms,start_source,last_activity_at_ms,
              tool_state_at_ms,tool_running,covered) VALUES(?,?,?,?,?,?,?)
             ON CONFLICT(run) DO UPDATE SET
               turn_started_at_ms=excluded.turn_started_at_ms,
               start_source=excluded.start_source,
               last_activity_at_ms=excluded.last_activity_at_ms,
               tool_state_at_ms=excluded.tool_state_at_ms,
               tool_running=excluded.tool_running,
               covered=excluded.covered",
            rusqlite::params![
                run,
                next_started,
                next_source,
                next_last,
                next_state,
                next_running,
                covered
            ],
        )
        .map_err(error)?;
        tx.commit().map_err(error)
    }

    pub fn lose_activity_coverage(&mut self, binding: &Binding) -> Result<(), String> {
        let run = i64::try_from(binding.run()).map_err(error)?;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        verify_binding(&tx, binding)?;
        tx.execute(
            "UPDATE worker_activity SET covered=0,tool_running=NULL WHERE run=?",
            [run],
        )
        .map_err(error)?;
        tx.commit().map_err(error)
    }

    /// A restarted supervisor has no subscription or replay guarantee for any
    /// still-owned turn, so persisted live coverage expires immediately.
    pub fn lose_live_activity_coverage(&mut self) -> Result<(), String> {
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        let state = super::verified(&tx)?;
        for &run in state
            .runs
            .iter()
            .filter(|(_, attempt)| attempt.stopped.is_none())
            .map(|(run, _)| run)
        {
            tx.execute(
                "UPDATE worker_activity SET covered=0,tool_running=NULL WHERE run=?",
                [i64::try_from(run).map_err(error)?],
            )
            .map_err(error)?;
        }
        tx.commit().map_err(error)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::{
        fixtures::{agree, policy},
        Actor, Command, Envelope, Model, Report,
    };
    use serde_json::json;
    use tempfile::tempdir;

    fn start_run(db: &mut Store, issue: u32, thread: &str, turn: &str) -> Binding {
        db.apply(&agree(issue)).unwrap();
        let (key, effect) = db.service_claim().unwrap().unwrap();
        assert!(matches!(effect, Effect::Launch { run, .. } if run == issue as u64));
        let binding = Binding::new(issue as u64, thread.into(), turn.into()).unwrap();
        let session = json!(binding).to_string();
        db.bind(&key, &session).unwrap();
        let state = db.snapshot().unwrap();
        db.apply(&Envelope {
            source: "activity-test".into(),
            id: format!("started-{issue}"),
            expected: Some(state.version),
            actor: Actor::Provider,
            schema: 1,
            at: state.now,
            command: Command::Observe {
                run: issue as u64,
                report: Report::Started {
                    session,
                    model: Model::Sol,
                },
            },
        })
        .unwrap();
        binding
    }

    fn store(path: &std::path::Path) -> Store {
        let mut db = Store::open(path, policy()).unwrap();
        db.service_init("activity-test").unwrap();
        db
    }

    #[test]
    fn duplicate_and_out_of_order_timestamps_survive_reconnect_and_reopen() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("factory.db");
        let binding;
        {
            let mut db = store(&path);
            binding = start_run(&mut db, 1, "private-thread", "private-turn");
            db.start_activity(&binding, 1_000, true).unwrap();
            db.observe_activity(&binding, 2_000, ActivityKind::ToolStarted)
                .unwrap();
            db.observe_activity(&binding, 3_000, ActivityKind::ToolCompleted)
                .unwrap();
            db.observe_activity(&binding, 3_000, ActivityKind::ToolCompleted)
                .unwrap();
            db.observe_activity(&binding, 2_000, ActivityKind::ToolStarted)
                .unwrap();
            let (_, facts) = db.activity_view().unwrap();
            let facts = &facts[&1];
            assert_eq!(facts.last_activity_at_ms, Some(3_000));
            assert_eq!(facts.tool_running, None);
            assert!(facts.covered);
        }

        let mut reopened = store(&path);
        reopened.lose_live_activity_coverage().unwrap();
        let (_, facts) = reopened.activity_view().unwrap();
        assert_eq!(facts[&1].last_activity_at_ms, Some(3_000));
        assert_eq!(facts[&1].tool_running, None);
        assert!(!facts[&1].covered);
        reopened
            .observe_activity(&binding, 2_000, ActivityKind::ToolStarted)
            .unwrap();
        reopened
            .observe_activity(&binding, 3_000, ActivityKind::ToolCompleted)
            .unwrap();
        let (_, facts) = reopened.activity_view().unwrap();
        assert_eq!(facts[&1].last_activity_at_ms, Some(3_000));
        assert_eq!(facts[&1].tool_running, None);
        assert!(!facts[&1].covered);

        reopened
            .restore_activity(
                &binding,
                &ActivityReading {
                    turn_started_at_ms: Some(1_000),
                    last_activity_at_ms: Some(3_000),
                    tool_state_at_ms: Some(3_000),
                    tool_running: Some(false),
                },
            )
            .unwrap();
        let (_, facts) = reopened.activity_view().unwrap();
        assert_eq!(facts[&1].tool_running, None);
        assert!(!facts[&1].covered);
        reopened
            .observe_activity(&binding, 4_000, ActivityKind::ToolStarted)
            .unwrap();
        let (_, facts) = reopened.activity_view().unwrap();
        assert_eq!(facts[&1].last_activity_at_ms, Some(4_000));
        assert_eq!(facts[&1].tool_running, Some(true));
        assert!(facts[&1].covered);
        let safe = serde_json::to_string(&facts).unwrap();
        assert!(!safe.contains("private-thread"));
        assert!(!safe.contains("private-turn"));
        assert!(!safe.contains("private-item"));
    }

    #[test]
    fn reused_thread_and_successor_run_are_isolated_by_turn_binding() {
        let mut db = store(std::path::Path::new(":memory:"));
        let first = start_run(&mut db, 1, "private-thread", "first-turn");
        let second = start_run(&mut db, 2, "private-thread", "second-turn");
        db.start_activity(&first, 10_000, true).unwrap();
        db.observe_activity(&first, 11_000, ActivityKind::ToolStarted)
            .unwrap();
        db.start_activity(&second, 12_000, true).unwrap();
        let (_, facts) = db.activity_view().unwrap();
        assert_eq!(facts[&1].last_activity_at_ms, Some(11_000));
        assert_eq!(facts[&1].tool_running, Some(true));
        assert_eq!(facts[&2].last_activity_at_ms, None);
        assert_eq!(facts[&2].tool_running, Some(false));

        let wrong_generation =
            Binding::new(2, "private-thread".into(), "first-turn".into()).unwrap();
        assert!(db
            .observe_activity(&wrong_generation, 13_000, ActivityKind::ToolCompleted)
            .is_err());
        let (_, facts) = db.activity_view().unwrap();
        assert_eq!(facts[&2].last_activity_at_ms, None);
        assert_eq!(facts[&2].tool_running, Some(false));
    }

    #[test]
    fn provider_turn_start_replay_and_anchor_upgrade_are_idempotent() {
        let mut db = store(std::path::Path::new(":memory:"));
        let binding = start_run(&mut db, 1, "private-thread", "private-turn");

        // A lifecycle notification can arrive before the successful RPC reply.
        db.observe_activity(&binding, 900, ActivityKind::ToolStarted)
            .unwrap();
        db.observe_turn_start(&binding, 1_000).unwrap();
        db.start_activity(&binding, 1_000, true).unwrap();
        db.start_activity(&binding, 1_200, true).unwrap();
        db.start_activity(&binding, 800, false).unwrap();
        let (_, facts) = db.activity_view().unwrap();
        assert_eq!(facts[&1].turn_started_at_ms, Some(1_000));
        assert_eq!(facts[&1].last_activity_at_ms, Some(900));
        assert_eq!(facts[&1].tool_running, None);
        assert!(!facts[&1].covered);

        let restored = ActivityReading {
            turn_started_at_ms: Some(1_000),
            last_activity_at_ms: None,
            tool_state_at_ms: None,
            tool_running: Some(false),
        };
        db.restore_activity(&binding, &restored).unwrap();
        let (_, facts) = db.activity_view().unwrap();
        assert_eq!(facts[&1].last_activity_at_ms, Some(900));
        assert_eq!(facts[&1].tool_running, None);
        assert!(!facts[&1].covered);
        db.observe_activity(&binding, 1_100, ActivityKind::ToolStarted)
            .unwrap();
        let (_, facts) = db.activity_view().unwrap();
        assert_eq!(facts[&1].tool_running, Some(true));
        assert!(facts[&1].covered);
    }

    #[test]
    fn one_overlapping_tool_completion_does_not_claim_all_tools_stopped() {
        let mut db = store(std::path::Path::new(":memory:"));
        let binding = start_run(&mut db, 1, "private-thread", "private-turn");
        db.start_activity(&binding, 1_000_000, true).unwrap();
        db.observe_activity(&binding, 1_000_100, ActivityKind::ToolStarted)
            .unwrap();
        db.observe_activity(&binding, 1_000_200, ActivityKind::ToolStarted)
            .unwrap();
        db.observe_activity(&binding, 1_000_300, ActivityKind::ToolCompleted)
            .unwrap();
        let (_, facts) = db.activity_view().unwrap();
        assert_eq!(facts[&1].last_activity_at_ms, Some(1_000_300));
        assert_eq!(facts[&1].tool_running, None);
        assert!(facts[&1].covered);

        db.restore_activity(
            &binding,
            &ActivityReading {
                turn_started_at_ms: Some(1_000_000),
                last_activity_at_ms: Some(1_000_300),
                tool_state_at_ms: Some(1_000_300),
                tool_running: Some(true),
            },
        )
        .unwrap();
        let (_, facts) = db.activity_view().unwrap();
        assert_eq!(facts[&1].tool_running, Some(true));
    }

    #[test]
    fn history_can_seed_tool_state_and_turn_completion_clears_it() {
        let mut db = store(std::path::Path::new(":memory:"));
        let binding = start_run(&mut db, 1, "private-thread", "private-turn");
        db.observe_turn_start(&binding, 1_000).unwrap();
        db.restore_activity(
            &binding,
            &ActivityReading {
                turn_started_at_ms: Some(1_000),
                last_activity_at_ms: Some(2_000),
                tool_state_at_ms: Some(2_000),
                tool_running: Some(true),
            },
        )
        .unwrap();
        let (_, facts) = db.activity_view().unwrap();
        assert_eq!(facts[&1].last_activity_at_ms, Some(2_000));
        assert!(!facts[&1].covered);

        db.observe_activity(&binding, 3_000, ActivityKind::TurnCompleted)
            .unwrap();
        let (_, facts) = db.activity_view().unwrap();
        assert_eq!(facts[&1].tool_running, Some(false));
        assert!(facts[&1].covered);
    }
}
