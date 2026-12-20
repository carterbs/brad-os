//! Sanitized four-response fixture. The aggregate omits the review policy.
use serde_json::{json, Value};
pub fn response(path: &str, checks: &[Value]) -> Option<Value> {
    for branch in ["main", "integration"] {
        let base = format!("repos/carterbs/brad-os/branches/{branch}/protection");
        let url = format!("https://api.github.com/{base}");
        if path == base {
            let contexts: Vec<_> = checks.iter().map(|c| &c["context"]).collect();
            return Some(json!({
                "url":url,
                "required_status_checks":{"url":format!("{url}/required_status_checks"),
                    "contexts_url":format!("{url}/required_status_checks/contexts"),
                    "strict":true,"checks":checks,"contexts":contexts},
                "required_signatures":{"enabled":false,"url":format!("{url}/required_signatures")},
                "enforce_admins":{"enabled":true,"url":format!("{url}/enforce_admins")},
                "allow_force_pushes":{"enabled":false},"allow_deletions":{"enabled":false},
                "required_linear_history":{"enabled":false},"block_creations":{"enabled":false},
                "required_conversation_resolution":{"enabled":false},"lock_branch":{"enabled":false},
                "allow_fork_syncing":{"enabled":false}
            }));
        }
        if path == format!("{base}/required_pull_request_reviews") {
            return Some(json!({"url":format!("{url}/required_pull_request_reviews"),
                "required_approving_review_count":1,"dismiss_stale_reviews":false,
                "require_code_owner_reviews":false,"require_last_push_approval":false}));
        }
    }
    None
}
