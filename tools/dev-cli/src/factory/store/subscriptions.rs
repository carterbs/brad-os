//! Local delivery queue. A subscription ID references transport configuration
//! and signing material held outside SQLite. Only an authenticated adapter
//! may acknowledge delivery. Acknowledgement means receipt, not human review.
use super::*;

pub(super) const SCHEMA: &str = "
CREATE TABLE subscriptions(
    id TEXT NOT NULL PRIMARY KEY, prefix TEXT NOT NULL, expires INTEGER NOT NULL,
    cursor INTEGER NOT NULL DEFAULT 0);
CREATE TABLE deliveries(
    subscription TEXT NOT NULL REFERENCES subscriptions(id),
    seq INTEGER NOT NULL REFERENCES events(seq),
    attempts INTEGER NOT NULL DEFAULT 1, retry_at INTEGER NOT NULL,
    PRIMARY KEY(subscription,seq));";

impl Store {
    /// Renewals retain the committed cursor. A different filter needs a new ID.
    pub fn subscribe(&mut self, id: &str, prefix: &str, expires: u64) -> Result<(), String> {
        if id.trim().is_empty() {
            return Err("missing subscription ID".into());
        }
        let changed = self
            .conn
            .execute(
                "INSERT INTO subscriptions(id,prefix,expires) VALUES(?,?,?)
             ON CONFLICT(id) DO UPDATE SET expires=excluded.expires WHERE prefix=excluded.prefix",
                params![id, prefix, expires],
            )
            .map_err(error)?;
        if changed == 0 {
            return Err("subscription filter conflict".into());
        }
        Ok(())
    }

    pub fn unsubscribe(&mut self, id: &str) -> Result<(), String> {
        self.conn
            .execute("UPDATE subscriptions SET expires=0 WHERE id=?", [id])
            .map_err(error)?;
        Ok(())
    }

    /// Reserve the earliest matching event before I/O. An expired retry delay
    /// permits redelivery with the same (project, subscription, sequence) key.
    pub fn next_delivery(&mut self, id: &str, now: u64) -> Result<Option<Event>, String> {
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        let event = tx
            .query_row(
                "SELECT seq,revision,at,summary FROM events,subscriptions
             WHERE id=? AND expires>? AND seq>cursor AND instr(summary,prefix)=1
             ORDER BY seq LIMIT 1",
                params![id, now],
                |r| {
                    Ok(Event {
                        sequence: r.get(0)?,
                        revision: r.get(1)?,
                        at: r.get(2)?,
                        summary: r.get(3)?,
                    })
                },
            )
            .optional()
            .map_err(error)?;
        let Some(event) = event else { return Ok(None) };
        let previous: Option<(u64, u64)> = tx
            .query_row(
                "SELECT attempts,retry_at FROM deliveries WHERE subscription=? AND seq=?",
                params![id, event.sequence],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(error)?;
        let (attempts, retry_at) = previous.unwrap_or_default();
        if retry_at > now {
            return Ok(None);
        }
        let next = now
            .checked_add((30u64 << attempts.min(7)).min(3600))
            .ok_or("retry deadline overflow")?;
        tx.execute(
            "INSERT INTO deliveries(subscription,seq,retry_at) VALUES(?,?,?)
             ON CONFLICT(subscription,seq) DO UPDATE SET attempts=attempts+1,retry_at=excluded.retry_at",
            params![id,event.sequence,next]).map_err(error)?;
        tx.commit().map_err(error)?;
        Ok(Some(event))
    }

    /// Only previously reserved events can advance the cursor. Since no later
    /// event can be reserved until then, concurrent acknowledgements cannot skip gaps.
    pub fn acknowledge(&mut self, id: &str, sequence: u64) -> Result<(), String> {
        let matched = self
            .conn
            .execute(
                "UPDATE subscriptions SET cursor=max(cursor,?1) WHERE id=?2 AND EXISTS
             (SELECT 1 FROM deliveries WHERE subscription=?2 AND seq=?1)",
                params![sequence, id],
            )
            .map_err(error)?;
        if matched == 0 {
            return Err("unknown delivery".into());
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::{agree, policy};

    #[test]
    fn outage_expiry_restart_and_late_ack_preserve_order() {
        let dir = tempfile::tempdir().unwrap();
        let open = || Store::open(&dir.path().join("queue"), policy()).unwrap();
        let mut db = open();
        db.apply(&agree(1)).unwrap();
        db.apply(&agree(2)).unwrap();
        db.subscribe("dot", "issue ", 45).unwrap();
        assert!(db.subscribe("dot", "other", 60).is_err());
        let events: Vec<_> = db
            .events(0, 100)
            .unwrap()
            .into_iter()
            .filter(|e| e.summary.starts_with("issue "))
            .collect();
        let first = &events[0];
        let second = &events[1];
        assert_eq!(db.next_delivery("dot", 0).unwrap().as_ref(), Some(first));
        drop(db);
        let mut db = open();
        assert!(db.acknowledge("dot", second.sequence).is_err());
        assert!(db.next_delivery("dot", 29).unwrap().is_none());
        assert_eq!(db.next_delivery("dot", 30).unwrap().as_ref(), Some(first));
        assert!(db.next_delivery("dot", 90).unwrap().is_none());
        db.subscribe("dot", "issue ", 200).unwrap();
        assert!(db.next_delivery("dot", 89).unwrap().is_none());
        assert_eq!(db.next_delivery("dot", 90).unwrap().as_ref(), Some(first));
        db.acknowledge("dot", first.sequence).unwrap();
        db.unsubscribe("dot").unwrap();
        assert!(db.next_delivery("dot", 91).unwrap().is_none());
        db.subscribe("dot", "issue ", 200).unwrap();
        assert_eq!(db.next_delivery("dot", 91).unwrap().as_ref(), Some(second));
        db.acknowledge("dot", second.sequence).unwrap();
        db.acknowledge("dot", first.sequence).unwrap();
        assert!(db.next_delivery("dot", 150).unwrap().is_none());
    }
}
