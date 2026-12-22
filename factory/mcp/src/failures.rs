use dev_cli::factory::{service::health, store::Store};
use serde::Deserialize;
use serde_json::{json, Value};
use std::path::Path;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Page {
    after: Option<u64>,
    scheduler_after: Option<u64>,
    limit: Option<u32>,
}
pub fn status(path: &Path, after: Option<u64>, limit: u32) -> Value {
    health::inspect(path, after, limit).unwrap_or_else(|_| {
        json!({
            "attention":true,"unavailable":true,"kind":"HealthJournalUnavailable",
            "records":[],"active":{},"next_after":after.unwrap_or(0)
        })
    })
}
pub fn list(path: &Path, db: &Store, args: Value) -> Result<Value, String> {
    let page: Page = serde_json::from_value(args).map_err(|_| "invalid arguments")?;
    let limit = page.limit.unwrap_or(20);
    if !(1..=100).contains(&limit)
        || [page.after, page.scheduler_after]
            .into_iter()
            .flatten()
            .any(|n| n > i64::MAX as u64)
    {
        return Err("invalid page".into());
    }
    let mut runtime = status(path, page.after, limit);
    let mut scheduler = db
        .failure_page(page.scheduler_after, limit)
        .unwrap_or_else(|_|json!({"attention":true,"unavailable":true,
            "kind":"SchedulerJournalUnavailable","records":[],"next_after":page.scheduler_after.unwrap_or(0)}));
    if let Ok(s) = db.snapshot() {
        for source in [&mut runtime, &mut scheduler] {
            if let Some(rows) = source["records"].as_array_mut() {
                for row in rows {
                    if let Some(r) = row["run"].as_u64().and_then(|n| s.runs.get(&n)) {
                        row["issue"] = json!(r.issue);
                        row["task"] = json!(r.key);
                    }
                }
            }
        }
    }
    Ok(json!({"executor":runtime,"scheduler":scheduler}))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn missing_telemetry_is_visible_and_does_not_hide_scheduler_records() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("factory.db");
        let db = Store::open(
            &path,
            serde_json::from_str(include_str!(
                "../../../tools/dev-cli/factory-policy.example.json"
            ))
            .unwrap(),
        )
        .unwrap();
        let result = list(&path, &db, json!({})).unwrap();
        assert_eq!(result["executor"]["attention"], true);
        assert_eq!(result["scheduler"]["records"], json!([]));
        assert_eq!(result["executor"]["records"], json!([]));
        assert!(!path.with_extension("health.sqlite").exists());
        for arg in [
            json!({"after":-1}),
            json!({"limit":101}),
            json!({"limit":0}),
            json!({"path":"wrong"}),
        ] {
            assert!(list(&path, &db, arg).is_err());
        }
        assert_eq!(
            crate::tools::failures()["annotations"]["readOnlyHint"],
            true
        );
    }
}

/// Only the live recovery view may join operational health to current claims.
/// A historical alarm never grants scheduler authority.
pub fn check_blockers(db: &Store, result: &mut Value) -> Result<(), String> {
    use dev_cli::factory::{Effect, Kind, Status};
    let state = db.snapshot()?;
    if result["version"] != state.version {
        return Err("factory changed during blocker read; refresh".into());
    }
    for (key, effect) in db.service_outstanding()? {
        let Effect::Check { run, parent } = &effect else {
            continue;
        };
        let alarm = &result["executor"]["active"][format!("poll/{key}")];
        if alarm["isolated"] != true || state.pending.get(&key) != Some(&effect) {
            continue;
        }
        let Some(r) = state.runs.get(run) else {
            continue;
        };
        let Some(i) = state.issues.get(&r.issue) else {
            continue;
        };
        let Some(t) = i.tasks.get(&r.key) else {
            continue;
        };
        if &i.head != parent
            || r.revision != i.revision
            || r.stopped.is_none()
            || t.status != Status::Checking(*run)
        {
            continue;
        }
        let fault = alarm["fault"].as_str().unwrap_or("GithubUnknown");
        let action=match fault{
            "GithubSourceMissing"=>"Hold. Compare retained publication evidence with protected integration before any owner decision. Do not recreate refs.",
            "GithubAuthentication"|"GithubForbidden"=>"Hold. Verify the factory read profile and repository installation access.",
            "GithubNotFoundOrHidden"=>"Hold. Verify repository visibility and exact source independently. A 404 does not establish absence.",
            "GithubTimeout"|"GithubRateLimited"|"GithubUnavailable"=>"Preserve the claim. Await the next automatic read-only probe.",
            _=>"Hold. Reconcile provider evidence before any write."
        };
        let row = json!({"kind":"CheckPoll","issue":r.issue,"task":r.key,"run":run,"head":parent,"operation":key,
            "ref":(t.spec.kind==Kind::Code).then(||format!("refs/heads/factory/task-{}-{run}",r.issue)),
            "predecessor_run":r.parent,"fault":fault,"since":alarm["since"],"last_probe":alarm["at"],"action":action});
        result["blockers"]
            .as_array_mut()
            .ok_or("invalid blockers")?
            .push(row);
    }
    Ok(())
}
