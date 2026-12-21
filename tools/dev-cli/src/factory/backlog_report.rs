//! Operator diagnostics only. Never echo worker text or authorize retries.
use super::*;
use serde_json::{json, Value};

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn question_categories_are_advisory_and_redacted() {
        for (q, kind) in [
            ("Provider safety flag stopped", "Review"),
            ("please extend scope", "Scope"),
            ("outside the assigned paths", "Scope"),
            ("MAC_QA merge conflict", "Conflict"),
            ("requires guarded reconciliation", "Reconciliation"),
            ("BASE_REFRESH abc", "Refresh"),
            ("missing tla2tools.jar", "Tooling"),
            ("factory-vm endpoint refused connections", "VM"),
            ("MAC_QA retained", "QA"),
            ("missing evidence", "Evidence"),
            ("opaque reason", "Review"),
        ] {
            assert_eq!(classify(q).0, kind);
        }
    }
    #[test]
    fn snapshot_report_does_not_discard_claims_or_publish_private_details() {
        let mut s = decide(
            &Snapshot::default(),
            &fixtures::agree(1),
            &fixtures::policy(),
        )
        .unwrap()
        .state;
        let t = s.issues.get_mut(&1).unwrap().tasks.get_mut("plan").unwrap();
        t.status = Status::Blocked("sensitive".into());
        let rows = |s: &Snapshot| report(s, |_| Ok(Some("MAC_QA sensitive".into()))).unwrap();
        let output = rows(&s);
        assert_eq!(output["tasks"][0]["category"], "QA");
        assert!(!output.to_string().contains("sensitive"));
        for (status, category) in [
            (Status::Checking(1), "Check"),
            (Status::Integrating(1), "Publication"),
            (Status::Assigned(1), "Running"),
            (Status::Ready { since: 0, seq: 1 }, "Ready"),
            (Status::Backoff(1), "Backoff"),
        ] {
            s.issues
                .get_mut(&1)
                .unwrap()
                .tasks
                .get_mut("plan")
                .unwrap()
                .status = status;
            assert_eq!(rows(&s)["tasks"][0]["category"], category);
        }
        s.issues.get_mut(&1).unwrap().phase = Phase::Candidate;
        assert_eq!(rows(&s)["tasks"][0]["category"], "Delivery");
        s.paused.insert(1);
        assert_eq!(rows(&s)["tasks"][0]["category"], "Hold");
        s.issues.get_mut(&1).unwrap().phase = Phase::Merged("done".into());
        assert_eq!(rows(&s)["tasks"], json!([]));
    }
}

fn classify(q: &str) -> (&'static str, &'static str) {
    let q = q.to_ascii_lowercase();
    if q.starts_with("base_refresh ") {
        (
            "Refresh",
            "Check the refresh receipt and validation digest before retrying.",
        )
    } else if q.contains("extend scope") || q.contains("outside the assigned paths") {
        (
            "Scope",
            "Obtain a revised scope decision before expanding the edit set.",
        )
    } else if q.contains("merge conflict") || q.contains("content conflict") {
        (
            "Conflict",
            "Reconcile the conflicting edits and repeat QA on the result.",
        )
    } else if q.contains("guarded reconciliation") {
        (
            "Reconciliation",
            "Verify published refs and pending effects before reconciling.",
        )
    } else if q.contains("tla2tools.jar") {
        (
            "Tooling",
            "Verify the pinned TLC artifact in the worker environment.",
        )
    } else if q.contains("factory-vm") && q.contains("refused connections") {
        (
            "VM",
            "Verify the exclusive VM channel and previous publication before retrying.",
        )
    } else if q.starts_with("mac_qa ") {
        (
            "QA",
            "Verify ownership, available automatic attempts and exact-tree VM evidence.",
        )
    } else if q.contains("evidence") && !q.contains("safety flag") {
        (
            "Evidence",
            "Inspect missing evidence and repeat the original acceptance checks.",
        )
    } else {
        (
            "Review",
            "Review the original blocker and scope before retrying.",
        )
    }
}

/// These categories are hints from local history, never remote evidence.
pub fn report(
    s: &Snapshot,
    mut question: impl FnMut(u64) -> Result<Option<String>, String>,
) -> Result<Value, String> {
    let mut rows = vec![];
    for (&id, i) in &s.issues {
        if matches!(
            i.phase,
            Phase::Merged(_) | Phase::Cancelled | Phase::Verified
        ) {
            continue;
        }
        if !s.paused.contains(&id) && matches!(i.phase, Phase::Candidate | Phase::Merging) {
            rows.push(json!({"issue":id,"category":"Delivery", "pr":i.pr,"next":"Observe protected CI and the merge receipt."}));
            continue;
        }
        for (key, t) in &i.tasks {
            let (category, next) = if s.paused.contains(&id) {
                (
                    "Hold",
                    "Preserve the hold until its owner or reconciliation releases it.",
                )
            } else {
                match &t.status {
                    Status::Blocked(reason) => {
                        let q = match t.last {
                            Some(n) => question(n)?,
                            None => None,
                        };
                        classify(q.as_deref().unwrap_or(reason))
                    }
                    Status::Checking(_) => ("Check", "Verify the task ref, expected parent and evidence. Do not duplicate the claim."),
                    Status::Integrating(_) => ("Publication", "Confirm the existing publication before any new write."),
                    Status::Assigned(_) => ("Running", "Observe the assigned worker and its existing lease."),
                    Status::Ready{..} => ("Ready", "Check runner capacity and protection status."),
                    Status::Backoff(_) => ("Backoff", "Wait for the scheduled retry."),
                    Status::Waiting | Status::Satisfied(_) => continue,
                }
            };
            rows.push(json!({"issue":id,"task":key,"run":t.last,"kind":t.spec.kind,"category":category,"next":next,"repairs":t.repairs,"retries":t.retries}));
        }
    }
    Ok(json!({"version":s.version,"tasks":rows}))
}
