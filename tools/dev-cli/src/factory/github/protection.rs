//! Classic branch protection may omit reviews even when an approval is required.
//! Read the authoritative subresource on each branch using the same authenticated GET.
use super::*;

fn branch(fetch: &mut impl FnMut(&str) -> Option<Value>, name: &str) -> Option<(Value, Value)> {
    let path = format!("repos/{BRADOS}/branches/{name}/protection");
    let url = format!("https://api.github.com/{path}");
    let protection = fetch(&path)?;
    let required = &protection["required_status_checks"];
    let contexts = required["contexts"].as_array()?;
    if !baseline(&protection)
        || protection["url"] != url
        || protection["enforce_admins"]["url"] != format!("{url}/enforce_admins")
        || required["url"] != format!("{url}/required_status_checks")
        || required["contexts_url"] != format!("{url}/required_status_checks/contexts")
        || contexts.len() != CHECKS.len()
        || !CHECKS.iter().all(|n| contexts.iter().any(|c| c == n))
        || protection["required_signatures"]["url"] != format!("{url}/required_signatures")
        || ![
            "required_signatures",
            "required_linear_history",
            "block_creations",
            "required_conversation_resolution",
            "lock_branch",
            "allow_fork_syncing",
        ]
        .iter()
        .all(|key| protection[*key]["enabled"] == false)
    {
        return None;
    }
    let mut reviews = fetch(&format!("{path}/required_pull_request_reviews"))?;
    if reviews["url"] != format!("{url}/required_pull_request_reviews")
        || protection
            .get("required_pull_request_reviews")
            .is_some_and(|embedded| embedded != &reviews)
    {
        return None;
    }
    reviews.as_object_mut()?.remove("url")?;
    Some((protection, reviews))
}

// Only the independently reviewed one-approval policy is supported. Extra
// exemptions, missing flags or even a matching downgrade require fresh review.
fn pair(mut fetch: impl FnMut(&str) -> Option<Value>) -> Option<(Value, Value, Value)> {
    let (integration, reviews) = branch(&mut fetch, INTEGRATION)?;
    let (main, main_reviews) = branch(&mut fetch, "main")?;
    if main_reviews != reviews
        || reviews
            != serde_json::json!({
                "required_approving_review_count":1,"dismiss_stale_reviews":false,
                "require_code_owner_reviews":false,"require_last_push_approval":false
            })
    {
        return None;
    }
    Some((main, integration, reviews))
}

// Ordinary delivery uses the freshness setting of its own target branch.
pub(in crate::factory) fn integration(fetch: impl FnMut(&str) -> Option<Value>) -> Option<Value> {
    let (_, integration, _) = pair(fetch)?;
    Some(integration)
}

// Preserve the original cutover requirement and digest of both review policies.
pub(in crate::factory) fn cutover_digest(
    fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<String> {
    let (main, integration, reviews) = pair(fetch)?;
    (main["required_status_checks"]["strict"] == true)
        .then(|| super::super::hash(&(&main, &reviews, &integration, &reviews)))
}
