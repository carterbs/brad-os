//! Independent checks at the SQLite commit and dispatch boundaries. Do not
//! call the scheduling algorithm here. A rejected request is not an incident.
use super::*;
use rusqlite::Transaction;

mod checks;
#[cfg(test)]
mod tests;

pub(super) const MIGRATION: &str = "
CREATE TABLE incident(singleton INTEGER PRIMARY KEY CHECK(singleton=1),
    cause INTEGER NOT NULL REFERENCES inbox(seq), diagnostic TEXT NOT NULL);
PRAGMA user_version=2;";

/// Privileged local evidence. Only the concise event may leave the service.
#[derive(Debug, Serialize, Deserialize)]
pub struct Incident {
    pub reason: String,
    pub policy: Policy,
    /// Exact JSON text, retained even if it cannot be decoded.
    pub snapshot: Option<String>,
    pub input: Option<Envelope>,
    pub proposed: Option<Transition>,
    pub claims: Vec<(String, u32)>,
    pub outbox: Vec<(String, String, bool)>,
}

impl Incident {
    /// Re-run the independent checks against the recorded data. An error
    /// matching reason reproduces the fault. No provider or disk access.
    pub fn replay(&self) -> Result<(), String> {
        let raw = self
            .snapshot
            .as_deref()
            .ok_or_else(|| error(rusqlite::Error::QueryReturnedNoRows))?;
        let old: Snapshot = serde_json::from_str(raw).map_err(error)?;
        let claims: BTreeSet<_> = self.claims.iter().cloned().collect();
        require(
            claims == old.claims().into_iter().collect(),
            "claim index disagrees with snapshot",
        )?;
        for (key, json, _) in &self.outbox {
            require(
                old.pending.get(key) == Some(&serde_json::from_str(json).map_err(error)?),
                "stale effect",
            )?;
        }
        require(
            self.outbox.len() == old.pending.len(),
            "missing pending effect",
        )?;
        checks::snapshot(&old, &self.policy)?;
        if let Some(next) = &self.proposed {
            checks::transition(
                &old,
                &next.state,
                &self.policy,
                self.input.as_ref().ok_or("missing input")?,
            )?;
        }
        Ok(())
    }
}

impl Store {
    pub fn incident(&self) -> Result<Option<Incident>, String> {
        let json: Option<String> = self
            .conn
            .query_row("SELECT diagnostic FROM incident", [], |r| r.get(0))
            .optional()
            .map_err(error)?;
        json.map(|raw| serde_json::from_str(&raw).map_err(error))
            .transpose()
    }
}

pub(super) fn quarantined(conn: &Connection) -> Result<bool, String> {
    conn.query_row("SELECT EXISTS(SELECT 1 FROM incident)", [], |r| r.get(0))
        .map_err(error)
}

fn quarantine<T>(
    tx: Transaction,
    p: &Policy,
    input: Option<&Envelope>,
    proposed: Option<&Transition>,
    reason: String,
) -> Result<T, String> {
    let snapshot: Option<String> = tx
        .query_row("SELECT snapshot FROM project WHERE singleton=1", [], |r| {
            r.get(0)
        })
        .optional()
        .map_err(error)?;
    let (version, now) = snapshot
        .as_deref()
        .and_then(|s| serde_json::from_str::<Snapshot>(s).ok())
        .map_or((0, 0), |s| (s.version, s.now));
    let claims = tx
        .prepare("SELECT task,slot FROM claims ORDER BY task")
        .map_err(error)?
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .map_err(error)?
        .collect::<rusqlite::Result<_>>()
        .map_err(error)?;
    let outbox = tx
        .prepare("SELECT key,effect,sent FROM outbox WHERE retired=0 ORDER BY key")
        .map_err(error)?
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .map_err(error)?
        .collect::<rusqlite::Result<_>>()
        .map_err(error)?;
    let evidence = Incident {
        reason,
        policy: p.clone(),
        snapshot,
        input: input.cloned(),
        proposed: proposed.cloned(),
        claims,
        outbox,
    };
    let summary = "Dot: factory invariant violation, dispatch quarantined";
    // A synthetic journal entry gives this event a durable cause without
    // committing the offending request or advancing the scheduler revision.
    tx.execute(
        "INSERT INTO inbox(source,id,request,observed,response)
        SELECT '', coalesce(max(id),'') || '#', 'null','null',? FROM inbox WHERE source=''",
        [serde_json::to_string(&Result::<Transition, _>::Err(summary)).map_err(error)?],
    )
    .map_err(error)?;
    let cause = tx.last_insert_rowid();
    tx.execute(
        "INSERT INTO incident VALUES(1,?,?)",
        params![cause, serde_json::to_string(&evidence).map_err(error)?],
    )
    .map_err(error)?;
    tx.execute(
        "INSERT INTO events(cause,revision,at,summary) VALUES(?,?,?,?)",
        params![
            cause,
            version.min(i64::MAX as u64),
            now.min(i64::MAX as u64),
            summary
        ],
    )
    .map_err(error)?;
    tx.commit().map_err(error)?;
    Err(summary.into())
}

pub(super) fn before<'a>(
    tx: Transaction<'a>,
    p: &Policy,
    input: Option<&Envelope>,
) -> Result<(Transaction<'a>, Snapshot), String> {
    require(!quarantined(&tx)?, "dispatch quarantined")?;
    let checked = verified(&tx).and_then(|s| {
        checks::snapshot(&s, p)?;
        Ok(s)
    });
    match checked {
        Ok(s) => Ok((tx, s)),
        Err(reason) => quarantine(tx, p, input, None, reason),
    }
}

pub(super) fn after<'a>(
    tx: Transaction<'a>,
    p: &Policy,
    old: &Snapshot,
    input: &Envelope,
    proposed: &Transition,
) -> Result<Transaction<'a>, String> {
    match checks::transition(old, &proposed.state, p, input) {
        Ok(()) => Ok(tx),
        Err(reason) => quarantine(tx, p, Some(input), Some(proposed), reason),
    }
}
