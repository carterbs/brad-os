//! Compare worker handoffs with production and replay historical gate decisions.
//! TaskRecovery and Delivery separately
//! replay the owner decision and the frozen release ledger.
#[path = "historical_gate.rs"]
mod historical_gate;
use dev_cli::factory::service::{decision_kind, recovery_route};
use historical_gate::*;
use std::{collections::BTreeSet, error::Error, fs, path::Path};

pub(super) fn counterexample(case: &str, log: &str) -> bool {
    let Some((_, last)) = log.rsplit_once("State ") else {
        return false;
    };
    let (invariant, action, field, step) = match case {
        "SilentRedo" => (
            "Recorded",
            "2: <Observe",
            "notice = FALSE",
            "redo_and_notify",
        ),
        "UnsafeScope" => (
            "Authorized",
            "3: <Expand",
            "approval = <<\"Dot\", TRUE, FALSE>>",
            "replan",
        ),
        "StalePromotion" => ("Protected", "4: <Next", "qa = FALSE", "merged"),
        _ => return false,
    };
    log.contains(&format!("Invariant {invariant} is violated."))
        && last.starts_with(action)
        && last.contains(field)
        && last.contains(&format!("step = \"{step}\""))
}

fn hosted([current_head, current_base, strict, ci, review, mergeable]: [bool; 6]) -> bool {
    let preview = Preview {
        repository: "carterbs/brad-os".into(),
        sync_pr: 0,
        sync_sha: "batch".into(),
        main_sha: "base".into(),
        integration_sha: "repair".into(),
        commits: vec!["repair".into()],
        changed_paths: vec![],
        affected_checks: vec![],
    };
    let pr = PullRequest {
        number: 7,
        state: "open".into(),
        merged: false,
        draft: false,
        head_ref: "factory/release-batch".into(),
        head_sha: preview.integration_sha.clone(),
        head_repository: preview.repository.clone(),
        base_ref: "main".into(),
        base_sha: preview.main_sha.clone(),
        base_repository: preview.repository.clone(),
        author: "worker".into(),
        merge_sha: None,
    };
    let protection = Protection {
        strict,
        enforce_admins: true,
        dismiss_stale_reviews: true,
        required_approvals: 1,
        checks: vec![RequiredCheck {
            name: "build".into(),
            app_id: 1,
        }],
    };
    GateEvidence {
        pr_number: pr.number,
        head_sha: if current_head { "repair" } else { "old" }.into(),
        base_sha: if current_base { "base" } else { "old" }.into(),
        mergeable,
        checks: vec![CheckObservation {
            name: "build".into(),
            app_id: 1,
            head_sha: pr.head_sha.clone(),
            status: "completed".into(),
            conclusion: Some(if ci { "success" } else { "failure" }.into()),
        }],
        reviews: vec![ReviewObservation {
            author: "reviewer".into(),
            state: "APPROVED".into(),
            commit_sha: if review { "repair" } else { "old" }.into(),
            submitted_at: "1".into(),
        }],
    }
    .validate(&preview, &pr, &protection)
    .is_ok()
}

fn tuple<'a>(row: &'a str, prefix: &str) -> Result<&'a str, &'static str> {
    let (_, rest) = row.split_once(prefix).ok_or("missing recovery tuple")?;
    Ok(rest.split_once(">>").ok_or("truncated recovery tuple")?.0)
}

pub(super) fn verify(path: &Path) -> Result<(), Box<dyn Error>> {
    let mut routes = BTreeSet::new();
    let mut gates = BTreeSet::new();
    for row in fs::read_to_string(path)?.split("State ").skip(1) {
        let route = tuple(row, "decision = <<")?;
        if route.is_empty() {
            continue;
        }
        let [stage, event, expected]: [String; 3] = serde_json::from_str(&format!("[{route}]"))?;
        let observed = match event.as_str() {
            "missing_prerequisite" => decision_kind("PREREQUISITE: missing import"),
            "incompatible" => decision_kind("INTENT_CONFLICT: incompatible rounding"),
            other => Some(other),
        };
        if observed != Some(event.as_str()) || observed.map(recovery_route) != Some(&expected) {
            return Err(format!("wrong recovery route: {route}").into());
        }
        let guard = tuple(row, "gates = <<")?;
        if stage == "Promotion" && !guard.is_empty() {
            let flags = guard.replace("TRUE", "true").replace("FALSE", "false");
            let [head, base, strict, ci, review, mergeable, pass]: [bool; 7] =
                serde_json::from_str(&format!("[{flags}]"))?;
            let inputs = [head, base, strict, ci, review, mergeable];
            if hosted(inputs) != pass {
                return Err(format!("wrong promotion gate: {guard}").into());
            }
            gates.insert(inputs);
        }
        routes.insert((stage, event));
    }
    if routes.len() != 25 || gates.len() != 64 {
        return Err(format!(
            "incomplete recovery vectors: {} routes, {} gates",
            routes.len(),
            gates.len()
        )
        .into());
    }
    println!("All 25 worker recovery routes and 64 protected promotion checks matched");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mutations_require_the_expected_last_state() {
        for (case, log) in [
            ("SilentRedo", "Invariant Recorded is violated.\nState 2: <Observe\nnotice = FALSE\nstep = \"redo_and_notify\""),
            ("UnsafeScope", "Invariant Authorized is violated.\nState 3: <Expand\napproval = <<\"Dot\", TRUE, FALSE>>\nstep = \"replan\""),
            ("StalePromotion", "Invariant Protected is violated.\nState 4: <Next\nqa = FALSE\nstep = \"merged\""),
        ] {
            assert!(counterexample(case, log));
            assert!(!counterexample(case, &format!("{log}\nState 5: <Next")));
            assert!(!counterexample(case, &log.replace("FALSE", "TRUE")));
            assert!(!counterexample("unknown", log));
        }
        assert!(!counterexample("SilentRedo", ""));
    }

    #[test]
    fn stale_heads_and_checks_are_rejected_individually() {
        assert!(hosted([true; 6]));
        for i in 0..6 {
            let mut inputs = [true; 6];
            inputs[i] = false;
            assert!(!hosted(inputs));
        }
    }

    #[test]
    fn truncated_or_disagreeing_replays_fail() {
        let file = tempfile::NamedTempFile::new().unwrap();
        for row in [
            "",
            "decision = <<",
            "decision = <<>>",
            "decision = <<\"Merge\",\"clean_advance\",\"worker\">>",
            "decision = <<\"Code\",\"missing_prerequisite\",\"ask_foreman\">>\ngates = <<>>",
            "decision = <<\"Merge\",\"incompatible\",\"foreman\">>\ngates = <<>>",
            "decision = <<\"Promotion\",\"promotion_conflict\",\"worker\">>\n\
             gates = <<TRUE, TRUE, TRUE, TRUE, TRUE, TRUE, TRUE>>",
            "decision = <<\"Promotion\",\"promotion_conflict\",\"worker\">>\n\
             gates = <<TRUE, TRUE, TRUE, TRUE, TRUE, TRUE, FALSE>>",
        ] {
            fs::write(file.path(), format!("State 1:\n{row}")).unwrap();
            assert!(verify(file.path()).is_err());
        }
    }
}
