//! Read-only summary suitable for operator dashboards.

use super::backlog::{Backlog, BATCH_WAIT_SECONDS};
use serde_json::{json, Value};

/// The active candidate owns its prefix. Pending counts describe only the
/// observed commits queued behind that prefix.
pub fn summary(backlog: &Backlog, now: u64) -> Value {
    let pending = backlog.queued();
    let features = pending.iter().flat_map(|commit| &commit.obligations);
    let oldest = features.clone().map(|item| item.merged_at).min();
    let candidate = backlog.active().map(|candidate| {
        json!({
            "head": candidate.head,
            "tree": candidate.tree,
            "source": candidate.source(),
            "revision": candidate.revision,
            "commits": candidate.commits.len(),
            "issues": candidate.obligations().map(|item| item.issue).collect::<Vec<_>>(),
            "missing_carries": candidate.missing_carries().count(),
        })
    });

    json!({
        "observed_tip": backlog.integration_tip(),
        "integration_base": backlog.integration_base(),
        "main_predecessor": backlog.main(),
        "pending_commits": pending.len(),
        "pending_features": features.count(),
        "oldest_pending_at": oldest,
        "oldest_pending_age_seconds": oldest.map(|time| now.saturating_sub(time)),
        "batch_deadline_at": oldest.map(|time| time.saturating_add(BATCH_WAIT_SECONDS)),
        "candidate": candidate,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::{
        async_qa::backlog::{Baseline, Commit, Obligation, MAX_FEATURES},
        hash, Intent,
    };
    use std::collections::BTreeSet;

    fn oid(n: u64) -> String {
        format!("{n:040x}")
    }

    fn feature(n: u64, merged_at: u64) -> Commit {
        let intent = Intent {
            artifact: None,
            outcome: "private expected behavior".into(),
            constraints: "private boundary".into(),
            criteria: BTreeSet::from(["private acceptance criterion".into()]),
        };
        Commit {
            oid: oid(n),
            first_parent: oid(n - 1),
            tree: oid(n + 100),
            obligations: vec![Obligation {
                issue: n,
                intent_digest: hash(&intent),
                intent,
                paths: BTreeSet::from(["src/private.swift".into()]),
                implementation_head: oid(n + 200),
                merged_at,
            }],
        }
    }

    #[test]
    fn separates_active_prefix_and_redacts_feature_details() {
        let mut backlog = Backlog::from_baseline(Baseline {
            head: oid(1),
            main: oid(1),
            tree: oid(101),
            evidence_digest: "a".repeat(64),
        })
        .unwrap();
        let initial = summary(&backlog, 10);
        assert_eq!(initial["observed_tip"], oid(1));
        assert_eq!(initial["pending_commits"], 0);
        assert_eq!(initial["pending_features"], 0);
        assert!(initial["oldest_pending_at"].is_null());
        assert!(initial["batch_deadline_at"].is_null());
        assert!(initial["candidate"].is_null());

        backlog
            .ingest(
                &(2..=MAX_FEATURES as u64 + 1)
                    .map(|n| feature(n, 100 + n))
                    .collect::<Vec<_>>(),
            )
            .unwrap();
        let first = summary(&backlog, 110);
        assert_eq!(first["pending_commits"], MAX_FEATURES);
        assert_eq!(first["pending_features"], MAX_FEATURES);
        assert_eq!(first["oldest_pending_age_seconds"], 8);
        assert_eq!(first["batch_deadline_at"], 102 + BATCH_WAIT_SECONDS);

        backlog.plan(110).unwrap().unwrap();
        let followup = MAX_FEATURES as u64 + 2;
        backlog.ingest(&[feature(followup, 115)]).unwrap();
        let active = summary(&backlog, 130);
        assert_eq!(active["observed_tip"], oid(followup));
        assert_eq!(active["integration_base"], oid(1));
        assert_eq!(active["main_predecessor"], oid(1));
        assert_eq!(active["pending_commits"], 1);
        assert_eq!(active["pending_features"], 1);
        assert_eq!(active["oldest_pending_at"], 115);
        assert_eq!(active["oldest_pending_age_seconds"], 15);
        assert_eq!(active["batch_deadline_at"], 115 + BATCH_WAIT_SECONDS);
        assert_eq!(active["candidate"]["head"], oid(followup - 1));
        assert_eq!(active["candidate"]["tree"], oid(followup + 99));
        assert_eq!(active["candidate"]["revision"], 1);
        assert_eq!(active["candidate"]["issues"], json!([2, 3, 4, 5, 6]));
        assert!(!active.to_string().contains("private"));
        assert!(!active.to_string().contains(&"a".repeat(64)));
    }
}
