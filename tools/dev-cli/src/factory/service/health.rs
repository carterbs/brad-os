//! Operational evidence, separate from scheduler inputs. No fault here can
//! release a claim, acknowledge a turn or repeat a claimed remote mutation.
use super::*;
use rusqlite::{params, Connection, OptionalExtension};
use std::sync::mpsc;

// A completed pass, never a notification or a successful reconnect,
// resets the timer. The live launchd job restarts this process. The
// independent provider retains the turns; recovery uses their durable IDs.
fn expired(rx: mpsc::Receiver<()>, timeout: Duration) -> bool {
    loop {
        match rx.recv_timeout(timeout) {
            Ok(()) => continue,
            Err(mpsc::RecvTimeoutError::Timeout) => return true,
            Err(mpsc::RecvTimeoutError::Disconnected) => return false,
        }
    }
}
// Independent supervisor paths only append. They never replace the
// executor snapshot or require the scheduler's writer lock.
pub(super) fn external(scope: &str, fault: Fault) {
    let path = Path::new(identity::ROOT).join("state/project.health.sqlite");
    let result = Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE)
        .and_then(|db| {
            db.busy_timeout(Duration::from_secs(2))?;
            db.execute(
                "INSERT INTO history(at,scope,fault,strikes) VALUES(unixepoch(),?,?,1)",
                params![scope, format!("{fault:?}")],
            )
        });
    if result.is_err() {
        eprintln!("health journal unavailable for {scope} {fault:?}");
    }
}
pub(super) fn watchdog() -> mpsc::Sender<()> {
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        if expired(rx, Duration::from_secs(300)) {
            external("watchdog", Fault::Stalled);
            eprintln!("factory executor stalled for 300s; exiting for launchd reconciliation");
            std::process::exit(75);
        }
    });
    tx
}

const PROBE: u64 = 30;
const HEARTBEAT: u64 = 5;
const STALE: u64 = 120;
// This is a warning, never a deadline for killing a productive worker.
const NO_COMPLETION: u64 = 30 * 60;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) enum Fault {
    HistoryLimit,
    RequestLimit,
    EventBytes,
    EventCount,
    Timeout,
    Transport,
    Rejected,
    InvalidResponse,
    Unconfirmed,
    Unbound,
    Protection,
    Merge,
    Github,
    GithubLimit,
    GithubTimeout,
    GithubAuthentication,
    GithubForbidden,
    GithubNotFoundOrHidden,
    GithubSourceMissing,
    GithubRateLimited,
    GithubUnavailable,
    GithubUnknown,
    Stalled,
    NoCompletion,
    ExecutorError,
    RefreshFailed,
}
impl Fault {
    pub(super) fn github(error: &str) -> Self {
        match error {
            github::GH_LIMIT => Self::GithubLimit,
            github::GH_TIMEOUT => Self::GithubTimeout,
            github::GH_AUTH => Self::GithubAuthentication,
            github::GH_DENIED => Self::GithubForbidden,
            github::GH_HIDDEN => Self::GithubNotFoundOrHidden,
            github::GH_MISSING => Self::GithubSourceMissing,
            github::GH_RATE => Self::GithubRateLimited,
            github::GH_DOWN => Self::GithubUnavailable,
            _ => Self::GithubUnknown,
        }
    }
    pub(super) fn classify(message: &str) -> Self {
        use super::codex::socket::*;
        match message {
            HISTORY_LIMIT => Self::HistoryLimit,
            REQUEST_LIMIT => Self::RequestLimit,
            EVENT_BYTES => Self::EventBytes,
            EVENT_COUNT => Self::EventCount,
            RESPONSE_TIMEOUT => Self::Timeout,
            RPC_REJECTED => Self::Rejected,
            TRANSPORT => Self::Transport,
            _ => Self::InvalidResponse,
        }
    }
}

// The same transition is checked against every TLC case in verify_factory.
// Counts saturate at escalation. Limit violations cannot be cured by an
// immediate identical retry. Other faults get two ordinary retries.
#[doc(hidden)]
pub fn recovery_step(prior: u8, success: bool, limit: bool, shared: bool) -> (u8, bool, bool) {
    let strikes = if success {
        0
    } else if limit {
        3
    } else {
        (prior + 1).min(3)
    };
    (strikes, strikes == 3, shared && strikes == 3)
}

#[derive(Clone, Serialize, Deserialize)]
struct Incident {
    fault: Fault,
    since: u64,
    at: u64,
    strikes: u8,
    isolated: bool,
    pause: bool,
}
#[derive(Default, Clone, Serialize, Deserialize)]
struct Status {
    heartbeat: u64,
    last_completion: Option<u64>,
    busy_since: Option<u64>,
    #[serde(default)]
    waiting_since: BTreeMap<u64, u64>,
    #[serde(default)]
    confirmed: usize,
    #[serde(default)]
    delivery_since: Option<u64>,
    cursor: Option<u64>,
    issues: BTreeMap<String, Incident>,
}
pub(super) struct Monitor {
    db: Connection,
    state: Status,
}
fn err(e: impl std::fmt::Display) -> String {
    format!("factory health journal: {e}")
}
impl Monitor {
    pub(super) fn open(path: &Path) -> Result<Self, String> {
        let db = Connection::open(path.with_extension("health.sqlite")).map_err(err)?;
        db.busy_timeout(Duration::from_secs(2)).map_err(err)?;
        db.execute_batch("CREATE TABLE IF NOT EXISTS health(id INTEGER PRIMARY KEY, data TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS history(seq INTEGER PRIMARY KEY, at INTEGER NOT NULL, scope TEXT NOT NULL, fault TEXT NOT NULL, strikes INTEGER NOT NULL);").map_err(err)?;
        let raw: Option<String> = db
            .query_row("SELECT data FROM health WHERE id=1", [], |r| r.get(0))
            .optional()
            .map_err(err)?;
        let state = raw
            .map(|s| serde_json::from_str(&s))
            .transpose()
            .map_err(err)?
            .unwrap_or_default();
        Ok(Self { db, state })
    }
    fn save(&mut self, event: Option<(u64, &str, &str, u8)>) -> Result<(), String> {
        let tx = self.db.transaction().map_err(err)?;
        if let Some((at, scope, fault, count)) = event {
            tx.execute(
                "INSERT INTO history(at,scope,fault,strikes) VALUES(?,?,?,?)",
                params![at, scope, fault, count],
            )
            .map_err(err)?;
        }
        tx.execute(
            "INSERT OR REPLACE INTO health VALUES(1,?)",
            [serde_json::to_string(&self.state).map_err(err)?],
        )
        .map_err(err)?;
        tx.commit().map_err(err)
    }
    pub(super) fn cursor(&self) -> Option<u64> {
        self.state.cursor
    }
    pub(super) fn rotate(&mut self, run: u64) {
        self.state.cursor = Some(run);
    }
    pub(super) fn due(&self, key: &str, at: u64) -> bool {
        self.state
            .issues
            .get(key)
            .is_none_or(|i| !i.isolated || at < i.at || at - i.at >= PROBE)
    }
    // Persist the probe deadline across restarts. A check never pauses peers.
    pub(super) fn check_due(&self, key: &str, at: u64) -> bool {
        self.state.issues.get(key).is_none_or(|i| {
            let wait = match i.strikes {
                0 | 1 => 30,
                2 => 90,
                _ => 600,
            };
            at < i.at || at - i.at >= wait
        })
    }
    pub(super) fn admit(&self, at: u64) -> bool {
        !self
            .state
            .issues
            .iter()
            .any(|(k, i)| i.pause && !self.due(k, at))
    }
    pub(super) fn fail(&mut self, key: &str, fault: Fault, at: u64) -> Result<(), String> {
        let old = self.state.issues.get(key);
        let limit = matches!(
            fault,
            Fault::HistoryLimit
                | Fault::GithubLimit
                | Fault::RequestLimit
                | Fault::EventBytes
                | Fault::EventCount
                | Fault::Unbound
                | Fault::Stalled
                | Fault::NoCompletion
        );
        let shared = matches!(key, "provider" | "notifications" | "launch" | "protection");
        let (strikes, isolated, pause) =
            recovery_step(old.map_or(0, |i| i.strikes), false, limit, shared);
        let repeated = ((key.starts_with("poll/") && key.ends_with("/check"))
            || fault == Fault::Unbound)
            && old.is_some_and(|i| i.isolated && i.fault == fault);
        let since = old.map_or(at, |i| i.since);
        self.state.issues.insert(
            key.to_string(),
            Incident {
                fault,
                since,
                at,
                strikes,
                isolated,
                pause,
            },
        );
        self.save((!repeated).then_some((at, key, &format!("{fault:?}"), strikes)))
    }
    pub(super) fn clear(&mut self, key: &str, at: u64) -> Result<(), String> {
        if self.state.issues.remove(key).is_some() {
            self.save(Some((at, key, "Recovered", 0)))?;
        }
        Ok(())
    }
    // Unlike a run stop, only a confirmed merge advances delivery.
    fn delivery(&mut self, s: &Snapshot, at: u64) -> Result<(), String> {
        let mut confirmed = 0;
        let mut active = BTreeSet::new();
        for (&id, i) in &s.issues {
            if matches!(i.phase, Phase::Merged(_)) {
                confirmed += 1;
            } else if !s.paused.contains(&id)
                && matches!(
                    i.phase,
                    Phase::Active | Phase::Verified | Phase::Candidate | Phase::Merging
                )
            {
                active.insert(id);
                self.state.waiting_since.entry(id).or_insert(at);
            }
        }
        self.state.waiting_since.retain(|id, _| active.contains(id));
        if active.is_empty() || confirmed > self.state.confirmed {
            self.state.delivery_since = None;
        }
        self.state.confirmed = confirmed;
        let mut warnings = BTreeSet::new();
        if !active.is_empty()
            && at.saturating_sub(*self.state.delivery_since.get_or_insert(at)) >= NO_COMPLETION
        {
            warnings.insert("delivery".to_string());
        }
        for (id, since) in &self.state.waiting_since {
            if at.saturating_sub(*since) >= NO_COMPLETION {
                warnings.insert(format!("delivery/{id}"));
            }
        }
        for key in self
            .state
            .issues
            .keys()
            .filter(|k| k.as_str() == "delivery" || k.starts_with("delivery/"))
            .cloned()
            .collect::<Vec<_>>()
        {
            if !warnings.contains(&key) {
                self.clear(&key, at)?;
            }
        }
        for key in warnings {
            if !self.state.issues.contains_key(&key) {
                self.fail(&key, Fault::NoCompletion, at)?;
            }
        }
        Ok(())
    }
    pub(super) fn beat(&mut self, s: &Snapshot, at: u64) -> Result<(), String> {
        let last = self.state.heartbeat;
        if last != 0 && at >= last && at - last < HEARTBEAT {
            return Ok(());
        }
        if last != 0 && at.saturating_sub(last) >= STALE {
            self.fail("executor", Fault::Stalled, at)?;
        } else {
            self.clear("executor", at)?;
        }
        if backlog::starved(s) {
            if !self.state.issues.contains_key("backlog") {
                self.fail("backlog", Fault::NoCompletion, at)?;
            }
        } else {
            self.clear("backlog", at)?;
        }
        self.delivery(s, at)?;
        let completed = s.runs.values().filter_map(|r| r.stopped).max();
        let busy = s.runs.values().any(|r| r.stopped.is_none())
            || !s.pending.is_empty()
            || s.issues.iter().any(|(id, i)| {
                !s.paused.contains(id)
                    && i.tasks
                        .values()
                        .any(|t| matches!(t.status, StatusTask::Ready { .. }))
            });
        if !busy || completed != self.state.last_completion {
            self.state.busy_since = None;
        }
        self.state.last_completion = completed;
        if busy && at.saturating_sub(*self.state.busy_since.get_or_insert(at)) >= NO_COMPLETION {
            if !self.state.issues.contains_key("throughput") {
                self.fail("throughput", Fault::NoCompletion, at)?;
            }
        } else {
            self.clear("throughput", at)?;
        }
        for key in self.state.issues.keys().cloned().collect::<Vec<_>>() {
            if let Some(id) = key.strip_prefix("run/").and_then(|v| v.parse::<u64>().ok()) {
                if s.runs.get(&id).is_none_or(|r| r.stopped.is_some()) {
                    self.clear(&key, at)?;
                }
            }
            if let Some(id) = key
                .strip_prefix("github/")
                .or_else(|| key.strip_prefix("poll/"))
            {
                if !s.pending.contains_key(id) {
                    self.clear(&key, at)?;
                }
            }
        }
        self.state.heartbeat = at;
        self.save(None)
    }
}
use crate::factory::Status as StatusTask;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::codex::socket::*;
    #[test]
    fn foreman_can_page_every_failure_after_recovery_and_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("factory.db");
        let mut m = Monitor::open(&path).unwrap();
        let at = now().unwrap();
        m.beat(&Snapshot::default(), at).unwrap();
        m.fail("run/91", Fault::HistoryLimit, at).unwrap();
        assert_eq!(
            inspect(&path, None, 5).unwrap()["active"]["run/91"]["fault"],
            "HistoryLimit"
        );
        drop(m);
        let mut m = Monitor::open(&path).unwrap();
        m.fail("run/91", Fault::Timeout, at).unwrap();
        m.clear("run/91", at).unwrap();
        drop(m);
        for (i, name) in ["HistoryLimit", "Timeout", "Recovered"].iter().enumerate() {
            let page = inspect(&path, Some(i as u64), 1).unwrap();
            assert_eq!(page["records"][0]["kind"], *name);
            assert_eq!(page["next_after"], i + 1);
            assert_eq!(page["records"][0]["run"], 91);
            assert_eq!(page["active"], json!({}));
        }
        assert_eq!(
            inspect(&path, None, 1).unwrap()["records"][0]["kind"],
            "Recovered"
        );
        assert_eq!(inspect(&path, Some(3), 10).unwrap()["records"], json!([]));
    }
    #[test]
    fn busy_peers_and_stopped_runs_cannot_erase_delivery_age() {
        use crate::factory::fixtures::*;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("project.db");
        let mut m = Monitor::open(&path).unwrap();
        let mut s = decide(&Snapshot::default(), &agree(1), &policy())
            .unwrap()
            .state;
        s.issues.get_mut(&1).unwrap().phase = Phase::Active;
        s.issues.insert(2, s.issues[&1].clone());
        m.beat(&s, 10).unwrap();
        drop(m);
        let mut m = Monitor::open(&path).unwrap();
        s.runs.get_mut(&1).unwrap().stopped = Some(1809);
        m.beat(&s, 1810).unwrap();
        assert!(m.state.issues.contains_key("delivery"));
        s.issues.get_mut(&2).unwrap().phase = Phase::Merged("sha".into());
        m.beat(&s, 1820).unwrap();
        assert!(!m.state.issues.contains_key("delivery"));
        assert!(m.state.issues.contains_key("delivery/1"));
        assert!(!m.state.issues.contains_key("delivery/2"));
        s.paused.insert(1);
        m.beat(&s, 1830).unwrap();
        assert!(m.state.delivery_since.is_none());
        assert!(!m.state.issues.contains_key("delivery/1"));
    }
    #[test]
    fn watchdog_distinguishes_a_hung_pass_from_shutdown() {
        let (tx, rx) = mpsc::channel();
        tx.send(()).unwrap();
        assert!(expired(rx, Duration::from_millis(2)));
        let (tx, rx) = mpsc::channel();
        drop(tx);
        assert!(!expired(rx, Duration::from_secs(1)));
    }
    #[test]
    fn unbound_probes_keep_deadlines_without_flooding_history() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("project.db");
        for at in [10, 40, 70] {
            let mut m = Monitor::open(&path).unwrap();
            m.fail("run/1", Fault::Unbound, at).unwrap();
            assert!(!m.due("run/1", at + 29));
        }
        let mut m = Monitor::open(&path).unwrap();
        m.fail("run/2", Fault::Unbound, 70).unwrap();
        m.clear("run/1", 80).unwrap();
        m.fail("run/1", Fault::Unbound, 90).unwrap();
        assert_eq!(
            m.db.query_row("SELECT count(*) FROM history", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            4
        );
    }
    #[test]
    fn every_transport_failure_is_classified_and_persisted() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("project.db");
        for (msg, fault) in [
            (HISTORY_LIMIT, Fault::HistoryLimit),
            (REQUEST_LIMIT, Fault::RequestLimit),
            (EVENT_COUNT, Fault::EventCount),
            (EVENT_BYTES, Fault::EventBytes),
            (RESPONSE_TIMEOUT, Fault::Timeout),
            (TRANSPORT, Fault::Transport),
            (RPC_REJECTED, Fault::Rejected),
            ("other", Fault::InvalidResponse),
        ] {
            let mut m = Monitor::open(&path).unwrap();
            m.rotate(91);
            m.fail("run/91", Fault::classify(msg), 10).unwrap();
            drop(m);
            let mut m = Monitor::open(&path).unwrap();
            assert_eq!(m.cursor(), Some(91));
            assert_eq!(m.state.issues["run/91"].fault, fault);
            assert!(m.admit(11) && m.due("run/92", 11));
            m.clear("run/91", 20).unwrap();
        }
        let m = Monitor::open(&path).unwrap();
        assert_eq!(
            m.db.query_row("SELECT count(*) FROM history", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            16
        );
    }
    #[test]
    fn outage_pauses_admission_across_restart_then_allows_a_probe() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("project.db");
        let mut m = Monitor::open(&path).unwrap();
        for at in 1..=3 {
            m.fail("provider", Fault::Timeout, at).unwrap();
        }
        drop(m);
        let mut m = Monitor::open(&path).unwrap();
        assert!(!m.admit(32) && !m.due("provider", 32));
        assert!(m.due("provider", 33));
        m.clear("provider", 33).unwrap();
        assert!(m.admit(33));
        m.fail("notifications", Fault::EventCount, 34).unwrap();
        assert!(!m.admit(35));
        assert!(m.due("run/1", 35));
    }
    #[test]
    fn idle_is_not_a_stall_and_a_heartbeat_is_not_throughput() {
        let dir = tempfile::tempdir().unwrap();
        let mut m = Monitor::open(&dir.path().join("project.db")).unwrap();
        let mut s = Snapshot::default();
        m.beat(&s, 10).unwrap();
        m.beat(&s, 130).unwrap();
        assert_eq!(m.state.issues["executor"].fault, Fault::Stalled);
        s.pending.insert("test".into(), Effect::Observe { run: 1 });
        for n in 0..=30 {
            m.beat(&s, 140 + n * 60).unwrap();
        }
        assert_eq!(m.state.issues["throughput"].fault, Fault::NoCompletion);
        s.pending.clear();
        m.beat(&s, 1950).unwrap();
        assert!(m.state.issues.is_empty());
    }
}

// This is the only projection exposed by the foreman adapter. Never expose
// raw network errors, request bodies, tool output or database paths.
pub fn inspect(path: &Path, after: Option<u64>, limit: u32) -> Result<Value, String> {
    if !(1..=100).contains(&limit) || after.is_some_and(|n| n > i64::MAX as u64) {
        return Err("invalid page".into());
    }
    let mut db = Connection::open_with_flags(
        path.with_extension("health.sqlite"),
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
    )
    .map_err(err)?;
    let tx = db.transaction().map_err(err)?;
    let raw: String = tx
        .query_row("SELECT data FROM health WHERE id=1", [], |r| r.get(0))
        .map_err(err)?;
    let s: Status = serde_json::from_str(&raw).map_err(err)?;
    let mut stmt = tx
        .prepare(
            "SELECT seq,at,scope,fault,strikes FROM history WHERE seq>?1
        ORDER BY CASE WHEN ?2 THEN -seq ELSE seq END LIMIT ?3",
        )
        .map_err(err)?;
    let mut rows = stmt
        .query_map(params![after.unwrap_or(0), after.is_none(), limit], |r| {
            let scope: String = r.get(2)?;
            let run = scope
                .strip_prefix("run/")
                .and_then(|v| v.parse::<u64>().ok());
            Ok(
                json!({"sequence":r.get::<_,u64>(0)?,"at":r.get::<_,u64>(1)?,"scope":scope,
            "run":run,"kind":r.get::<_,String>(3)?,"strikes":r.get::<_,u64>(4)?}),
            )
        })
        .map_err(err)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(err)?;
    if after.is_none() {
        rows.reverse();
    }
    let cursor = rows
        .last()
        .and_then(|r| r["sequence"].as_u64())
        .or(after)
        .unwrap_or(0);
    let current = now()?;
    let stale = current < s.heartbeat || current - s.heartbeat >= STALE;
    Ok(
        json!({"heartbeat":s.heartbeat,"stale":stale,"attention":stale||!s.issues.is_empty(),
        "active":s.issues,"unmerged_since":s.waiting_since,"delivery_since":s.delivery_since,"confirmed_merges":s.confirmed,"records":rows,"next_after":cursor}),
    )
}
