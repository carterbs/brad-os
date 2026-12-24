//! A previously tracked PR can land while the ledger is blocked. This
//! observation can prompt owner review, never satisfy a task or issue.
use super::*;

#[derive(serde::Serialize)]
pub struct TrackedMerge {
    pub pr: u64,
    pub recorded_head: String,
    pub pr_head: String,
    pub exact_head: bool,
    pub base: String,
    pub merge: String,
    pub integration: String,
}

/// Foreman detail reads only. Use one shared time budget across all GETs.
pub fn inspect(issue: u64, recorded: &str, number: &str) -> Option<TrackedMerge> {
    let deadline = Instant::now() + Duration::from_secs(12);
    verify(issue, recorded, number, |path| get(path, deadline))
}

pub(super) fn verify(
    issue: u64,
    recorded: &str,
    number: &str,
    fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<TrackedMerge> {
    let pr = number.parse::<u64>().ok()?;
    if pr == 0 || pr.to_string() != number || !valid_sha(recorded) {
        return None;
    }
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch,
    };
    let p = api.tracked_pr(issue, pr)?;
    let pr_head = oid(&p["head"]["sha"])?;
    let base = oid(&p["base"]["sha"])?;
    let merge = oid(&p["merge_commit_sha"])?;
    if p["state"] != "closed"
        || p["merged"] != true
        || p["draft"] != false
        || api.parents(merge)? != [base, pr_head]
        || !api.contains(pr_head, recorded)
    {
        return None;
    }
    let integration = api.tip(INTEGRATION)?;
    if !api.contains(&integration, merge) {
        return None;
    }
    api.checks(pr_head, &CHECKS.map(String::from).into(), None)?
        .ok()?;
    (api.tip(INTEGRATION)? == integration).then(|| TrackedMerge {
        pr,
        recorded_head: recorded.into(),
        pr_head: pr_head.into(),
        exact_head: pr_head == recorded,
        base: base.into(),
        merge: merge.into(),
        integration,
    })
}

// Read-only continuation also fences an unexpected issue update or a
// possible publication by the stopped attempt. Never infer absence from 404.
pub(in crate::factory) fn verification(
    issue: u64,
    recorded: &str,
    number: &str,
    run: u64,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<TrackedMerge> {
    let merged = verify(issue, recorded, number, &mut fetch)?;
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch,
    };
    (!merged.exact_head
        && api
            .read(&format!(
                "git/matching-refs/heads/factory/task-{issue}-{run}"
            ))?
            .as_array()?
            .is_empty()
        && api.tip(&format!("factory/issue-{issue}"))? == merged.pr_head
        && api.tip(INTEGRATION)? == merged.integration)
        .then_some(merged)
}
