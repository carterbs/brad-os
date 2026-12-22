//! Project the journal up to the same revision as the status response. Count
//! explicit operator actions after agreement. External help is not observable.
use super::*;
use serde_json::{json, Value};
use std::io::BufRead;

#[derive(Default)]
struct Job {
    approved: Option<u64>,
    merged: Option<u64>,
    interventions: u64,
    redos: u64,
}

impl Store {
    /// Committed events only. Do not expose worker text or local paths.
    pub fn lost_work_notices(&self, version: u64) -> Result<Value, String> {
        let mut query = self
            .conn
            .prepare(
                "SELECT e.seq,e.at,e.summary FROM events e JOIN inbox i ON e.cause=i.seq
             WHERE e.revision<=? AND i.source='lost-unpublished-redo'
             AND e.summary GLOB 'issue * resolved: *' ORDER BY e.seq DESC LIMIT 20",
            )
            .map_err(error)?;
        let mut rows = query.query([version]).map_err(error)?;
        let mut notices = Vec::new();
        while let Some(row) = rows.next().map_err(error)? {
            let event: u64 = row.get(0).map_err(error)?;
            let at: u64 = row.get(1).map_err(error)?;
            let summary: String = row.get(2).map_err(error)?;
            if let Some(issue) = summary
                .split_whitespace()
                .nth(1)
                .and_then(|s| s.parse::<u64>().ok())
            {
                notices.push(json!({"event":event,"at":at,"issue":issue,"kind":"LostUnpublishedWork","action":"redo_authorized"}));
            }
        }
        Ok(Value::Array(notices))
    }

    pub fn delivery_metrics(&self, version: u64, filter: Option<u64>) -> Result<Value, String> {
        let mut query = self
            .conn
            .prepare(
                "SELECT e.at, i.source, e.summary FROM events e JOIN inbox i ON e.cause=i.seq
             WHERE e.revision<=? AND e.summary GLOB 'issue *' ORDER BY e.seq",
            )
            .map_err(error)?;
        let mut jobs = BTreeMap::<u64, Job>::new();
        let mut rows = query.query([version]).map_err(error)?;
        while let Some(row) = rows.next().map_err(error)? {
            let at: u64 = row.get(0).map_err(error)?;
            let source: String = row.get(1).map_err(error)?;
            let event: String = row.get(2).map_err(error)?;
            let Some((id, name)) = event[6..].split_once(' ') else {
                continue;
            };
            let Ok(id) = id.parse::<u64>() else { continue };
            if filter.is_some_and(|n| n != id) {
                continue;
            }
            let job = jobs.entry(id).or_default();
            if source == "lost-unpublished-redo" && name.starts_with("resolved: ") {
                job.redos += 1;
            } else if name == "agreed" {
                job.approved.get_or_insert(at);
            } else if name == "merged" {
                job.merged.get_or_insert(at);
            } else if job.approved.is_some()
                && job.merged.is_none()
                && !matches!(
                    source.as_str(),
                    "factory-service"
                        | "host/reconcile"
                        | "base-refresh"
                        | "factory-recovery"
                        | "private-recovery"
                        | "conflict-recovery"
                        | "worker-recovery"
                        | "lost-unpublished-redo"
                        | "qa-refill"
                        | "runtime"
                )
            {
                job.interventions += 1;
            }
        }
        let approved = jobs.values().filter(|j| j.approved.is_some());
        let count = approved.clone().count();
        let helped = approved.clone().filter(|j| j.interventions > 0).count();
        let mut durations = approved
            .clone()
            .filter_map(|j| j.merged?.checked_sub(j.approved?))
            .collect::<Vec<_>>();
        durations.sort_unstable();
        let merged = approved.filter(|j| j.merged.is_some());
        Ok(json!({
            "lost_unpublished_redos":jobs.values().map(|j|j.redos).sum::<u64>(),
            "repeat_loss_issues":jobs.values().filter(|j| j.redos>1).count(),
            "agreed":count, "issues_with_operator_events":helped,
            "intervention_rate":(count>0).then(||helped as f64/count as f64),
            "merged":merged.clone().count(),
            "merges_without_recorded_intervention":merged.filter(|j|j.interventions==0).count(),
            "approval_to_merge_seconds_p50":durations.get(durations.len().saturating_sub(1)/2),
            "approval_to_merge_seconds_p95":durations.get((durations.len()*95).div_ceil(100).saturating_sub(1))
        }))
    }
}

// Use the slot to pair interleaved records. Host elapsed_ms includes waiting.
// Never ascribe an interrupted or unmatched request to a completed journey.
pub fn simulator_metrics(log: impl BufRead) -> std::io::Result<Value> {
    let mut pending = BTreeMap::new();
    let (mut completed, mut failed, mut queue_ms, mut failed_ms, mut unmatched) =
        (0u64, 0u64, 0u128, 0u128, 0u64);
    for line in log.lines() {
        let line = line?;
        let Some(fields) = line.strip_prefix("VM QA slot=") else {
            continue;
        };
        let Some((slot, fields)) = fields.split_once(' ') else {
            continue;
        };
        let field = |key: &str| {
            fields
                .split_ascii_whitespace()
                .find_map(|item| item.strip_prefix(key))
        };
        if let Some(q) = field("queue_ms=").and_then(|x| x.parse::<u64>().ok()) {
            unmatched += u64::from(pending.insert(slot.to_owned(), q).is_some());
        } else if let (Some(pass), Some(total)) = (
            field("reported_pass=").and_then(|x| x.parse::<bool>().ok()),
            field("elapsed_ms=").and_then(|x| x.parse::<u64>().ok()),
        ) {
            let Some(q) = pending.remove(slot).filter(|&q| q <= total) else {
                unmatched += 1;
                continue;
            };
            completed += 1;
            queue_ms += u128::from(q);
            if !pass {
                failed += 1;
                failed_ms += u128::from(total - q);
            }
        }
    }
    Ok(
        json!({"completed":completed,"failed":failed,"queue_ms":queue_ms,"failed_execution_ms":failed_ms,
         "unpaired_records":unmatched+pending.len() as u64}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn status_counts_only_approved_issues_and_journaled_intervention() {
        let dir = tempfile::tempdir().unwrap();
        let db = Store::open(&dir.path().join("db"), fixtures::policy()).unwrap();
        for (i, (source, event)) in [
            ("foreman-mcp", "issue 1 agreed"),
            ("foreman-mcp", "issue 2 agreed"),
            (
                "worker-recovery",
                "issue 1 resolved: operator-looking context",
            ),
            ("foreman-mcp", "issue 2 held: issue 1 merged"),
            ("foreman-mcp", "issue 2 resolved: ok"),
            ("lost-unpublished-redo", "issue 1 resolved: rebuild"),
            ("lost-unpublished-redo", "issue 1 resolved: rebuild again"),
            ("factory-service", "issue 1 merged"),
            ("factory-service", "issue 2 merged"),
            ("foreman-mcp", "issue 1 resolved: after merge"),
            ("dot", "issue 3 held: no agreement"),
            ("dot", "issue invalid"),
            ("dot", "issue unknown agreed"),
        ]
        .into_iter()
        .enumerate()
        {
            db.conn
                .execute(
                    "INSERT INTO inbox VALUES(?,?,?,'{}','{}','{}')",
                    params![i, source, i],
                )
                .unwrap();
            db.conn
                .execute(
                    "INSERT INTO events VALUES(?,?,?,?,?)",
                    params![i, i, i, i * 10, event],
                )
                .unwrap();
        }
        assert_eq!(db.lost_work_notices(4).unwrap(), json!([]));
        assert_eq!(
            db.lost_work_notices(5).unwrap(),
            json!([{
                "event":5,"at":50,"issue":1,"kind":"LostUnpublishedWork","action":"redo_authorized"
            }])
        );
        assert_eq!(db.lost_work_notices(10).unwrap()[0]["event"], 6);
        let m = db.delivery_metrics(10, None).unwrap();
        assert_eq!(
            m,
            json!({"agreed":2,"issues_with_operator_events":1,"intervention_rate":0.5,
           "merged":2,"merges_without_recorded_intervention":1,"approval_to_merge_seconds_p50":70,"approval_to_merge_seconds_p95":70,
           "lost_unpublished_redos":2,"repeat_loss_issues":1})
        );
        assert_eq!(
            db.delivery_metrics(5, Some(2)).unwrap()["lost_unpublished_redos"],
            0
        );
        assert_eq!(
            db.delivery_metrics(5, Some(1)).unwrap()["lost_unpublished_redos"],
            1
        );
        assert_eq!(
            db.delivery_metrics(5, Some(1)).unwrap()["repeat_loss_issues"],
            0
        );
        assert!(db.delivery_metrics(0, Some(2)).unwrap()["intervention_rate"].is_null());
    }
    #[test]
    fn vm_time_excludes_queue_and_unpaired_runs() {
        let m = simulator_metrics(
            &b"noise
VM QA slot=a queue_ms=25 source=one
VM QA slot=b queue_ms=0
VM QA slot=a reported_pass=false attachments=2 elapsed_ms=100
VM QA slot=b reported_pass=true attachments=1 elapsed_ms=30
VM QA slot=b reported_pass=true elapsed_ms=30
VM QA slot=c queue_ms=10
VM QA slot=c queue_ms=20
VM QA slot=d reported_pass=false elapsed_ms=no
VM QA slot=no-fields
"[..],
        )
        .unwrap();
        assert_eq!(
            m,
            json!({"completed":2,"failed":1,"queue_ms":25,"failed_execution_ms":75,"unpaired_records":3})
        );
    }
}
