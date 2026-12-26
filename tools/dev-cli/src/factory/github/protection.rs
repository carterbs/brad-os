//! Classic branch protection may omit reviews even when an approval is required.
//! Read the authoritative subresource on each branch using the same authenticated GET.
use super::*;

pub(in crate::factory) const CANDIDATE_CHECK: &str = "Factory candidate QA";

// Compare the historical checks as a complete set. Only main can add
// the exact, app-pinned candidate context. Preserve its original rule
// in the observed digest so changing the app invalidates qualification.
fn checked_status(protection: &Value, branch: &str) -> Option<Value> {
    let mut normalized = protection.clone();
    if branch == "main" {
        let required = normalized.get_mut("required_status_checks")?;
        let checks = required.get_mut("checks")?.as_array_mut()?;
        let rows: Vec<_> = checks
            .iter()
            .enumerate()
            .filter(|(_, row)| row["context"] == CANDIDATE_CHECK)
            .collect();
        match rows.as_slice() {
            [] => {}
            [(index, row)]
                if row["app_id"]
                    .as_u64()
                    .is_some_and(|id| id > 0 && id != 15368) =>
            {
                checks.remove(*index);
                let contexts = required.get_mut("contexts")?.as_array_mut()?;
                if contexts
                    .iter()
                    .filter(|name| **name == CANDIDATE_CHECK)
                    .count()
                    != 1
                {
                    return None;
                }
                contexts.retain(|name| *name != CANDIDATE_CHECK);
            }
            _ => return None,
        }
    }
    baseline(&normalized).then_some(normalized)
}

fn branch(fetch: &mut impl FnMut(&str) -> Option<Value>, name: &str) -> Option<(Value, Value)> {
    let path = format!("repos/{BRADOS}/branches/{name}/protection");
    let url = format!("https://api.github.com/{path}");
    let protection = fetch(&path)?;
    let normalized = checked_status(&protection, name)?;
    let required = &normalized["required_status_checks"];
    let contexts = required["contexts"].as_array()?;
    if protection["url"] != url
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

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn added(path: &str, branch: &str, app_id: Value) -> Option<Value> {
        let mut value = fixture_protection(path)?;
        if path == format!("repos/{BRADOS}/branches/{branch}/protection") {
            value["required_status_checks"]["checks"]
                .as_array_mut()?
                .push(json!({
                    "context": CANDIDATE_CHECK, "app_id":app_id,
                }));
            value["required_status_checks"]["contexts"]
                .as_array_mut()?
                .push(json!(CANDIDATE_CHECK));
        }
        Some(value)
    }

    #[test]
    fn main_candidate_context_keeps_integration_checks_and_changes_reviewed_digest() {
        let baseline = cutover_digest(fixture_protection).unwrap();
        let for_main = |path: &str| added(path, "main", json!(626286));
        assert_eq!(integration(for_main), integration(fixture_protection));
        assert_ne!(cutover_digest(for_main).unwrap(), baseline);
        let second_app = |path: &str| added(path, "main", json!(626287));
        assert_ne!(cutover_digest(for_main), cutover_digest(second_app));
        assert!(integration(|p| added(p, "integration", json!(626286))).is_none());
        for unpinned in [Value::Null, json!(0), json!(15368)] {
            assert!(integration(|p| added(p, "main", unpinned.clone())).is_none());
        }
    }

    #[test]
    fn existing_integration_merge_preflight_accepts_main_only_candidate_context() {
        let mut state = super::super::tests::merging();
        let mut policy = crate::factory::fixtures::policy();
        policy.checks = CHECKS.map(str::to_owned).into_iter().collect();
        // The shared synthetic fixture used its original one-check policy.
        state.issues.get_mut(&1).unwrap().policy_digest = crate::factory::hash(&policy);
        let action = state.pending.values().next().unwrap();
        let response = |path: &str| {
            if path.contains("/branches/") {
                added(path, "main", json!(626286))
            } else {
                super::super::integration_delivery::fixture(path, INTEGRATION, false)
            }
        };
        revalidate(BRADOS, INTEGRATION, &policy, &state, action, response).unwrap();
    }

    #[test]
    fn additional_main_context_preserves_strict_reviewed_base_and_exact_names() {
        let fixture = |path: &str, mode| {
            let mut value = added(path, "main", json!(626286))?;
            match mode {
                "missing status" if path.ends_with("/main/protection") => {
                    value["required_status_checks"]["contexts"]
                        .as_array_mut()?
                        .pop()?;
                }
                "no approval"
                    if path.contains("/main/")
                        && path.ends_with("required_pull_request_reviews") =>
                {
                    value["required_approving_review_count"] = json!(0);
                }
                "admin bypass" if path.ends_with("/main/protection") => {
                    value["enforce_admins"]["enabled"] = json!(false);
                }
                "loose" if path.ends_with("/main/protection") => {
                    value["required_status_checks"]["strict"] = json!(false);
                }
                _ => {}
            }
            Some(value)
        };
        for mode in ["missing status", "no approval", "admin bypass", "loose"] {
            assert!(
                cutover_digest(|path| fixture(path, mode)).is_none(),
                "{mode}"
            );
        }
    }
}
