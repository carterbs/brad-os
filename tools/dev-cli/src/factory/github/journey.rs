//! A worker may rehearse a public tree on an immutable QA ref before publishing
//! the task commit. Its final message can change, its tested tree and parent cannot.
use super::*;

pub(crate) const VERSION: &str = "Worker QA v2";

fn field<'a>(message: &'a str, key: &str) -> Option<&'a str> {
    let mut values = message.lines().filter_map(|line| line.strip_prefix(key));
    let value = values.next()?.trim();
    (values.next().is_none() && !value.is_empty()).then_some(value)
}

fn number(raw: &str) -> Option<u64> {
    let n = raw.parse::<u64>().ok()?;
    (n > 0 && raw == n.to_string()).then_some(n)
}

/// None means the authoritative observation is unavailable. Retry the read only.
pub(super) fn verify(
    commit: &Value,
    issue: u64,
    assignment: u64,
    mut read: impl FnMut(&str) -> Option<Value>,
) -> Option<bool> {
    let message = commit["message"].as_str()?;
    let ui = field(message, "QA-UI: ")?;
    if let Some(reason) = ui.strip_prefix("N/A - ") {
        return Some(
            !reason.trim().is_empty() && !message.lines().any(|l| l.starts_with("QA-Run:")),
        );
    }
    let Some((id, attempt)) = field(message, "QA-Run: ")
        .and_then(|s| s.split_once('/'))
        .and_then(|(a, b)| Some((number(a)?, number(b)?)))
    else {
        return Some(false);
    };
    let run = read(&format!("actions/runs/{id}"))?;
    let Some(head) = oid(&run["head_sha"]) else {
        return Some(false);
    };
    let prefix = format!("factory/qa-{issue}-{assignment}-");
    if run["id"] != id
        || run["run_attempt"] != attempt
        || run["event"] != "push"
        || run["repository"]["full_name"] != BRADOS
        || run["head_repository"]["full_name"] != BRADOS
        || run["path"] != ".github/workflows/factory-ui.yml"
        || run["status"] != "completed"
        || run["conclusion"] != "success"
        || run["head_branch"]
            .as_str()
            .and_then(|s| s.strip_prefix(&prefix))
            .and_then(number)
            .is_none()
    {
        return Some(false);
    }
    let preview = read(&format!("git/commits/{head}"))?;
    let tree = oid(&commit["tree"]["sha"])?;
    let parent = oid(&commit["parents"][0]["sha"])?;
    if preview["sha"] != head
        || preview["tree"]["sha"] != tree
        || preview["parents"].as_array().map(Vec::len) != Some(1)
        || preview["parents"][0]["sha"] != parent
    {
        return Some(false);
    }
    let artifacts = read(&format!("actions/runs/{id}/artifacts?per_page=100"))?;
    let expected = format!("synthetic-ui-{head}-{attempt}");
    Some(artifacts["artifacts"].as_array()?.iter().any(|a| {
        a["name"] == expected
            && a["expired"] == false
            && a["size_in_bytes"].as_u64().is_some_and(|size| size > 0)
            && a["workflow_run"]["id"] == id
            && a["workflow_run"]["head_sha"] == head
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn only_the_tested_tree_from_this_assignment_and_attempt_counts() {
        let sha = "b".repeat(40);
        let mut task = json!({"tree":{"sha":"a".repeat(40)},"parents":[{"sha":"c".repeat(40)}]});
        let mut preview = task.clone();
        preview["sha"] = json!(sha);
        let run = json!({"id":72,"run_attempt":2,"head_sha":sha,"head_branch":"factory/qa-42-9-1",
            "repository":{"full_name":BRADOS},"head_repository":{"full_name":BRADOS},
            "event":"push","path":".github/workflows/factory-ui.yml","status":"completed","conclusion":"success"});
        let artifacts = json!({"artifacts":[{"name":format!("synthetic-ui-{sha}-2"),"expired":false,"size_in_bytes":500,
            "workflow_run":{"id":72,"head_sha":sha}}]});
        for (line, ok) in [
            ("N/A - docs", true),
            ("N/A - docs\nQA-Run: 72/2", false),
            ("shown", false),
            ("shown\nQA-Run: 0/2", false),
            ("shown\nQA-Run: 72/1/2", false),
            ("shown\nQA-Run: 72/2\nQA-Run: 72/2", false),
        ] {
            task["message"] = json!(format!("QA-UI: {line}"));
            assert_eq!(verify(&task, 42, 9, |_| panic!()), Some(ok));
        }
        task["message"] = json!("QA-UI: Today observed\nQA-Run: 72/2");
        assert_eq!(verify(&task, 42, 9, |_| None), None);
        for key in [
            "",
            "/0/id",
            "/0/head_sha",
            "/0/head_branch",
            "/0/run_attempt",
            "/0/event",
            "/0/repository/full_name",
            "/0/head_repository/full_name",
            "/0/path",
            "/0/status",
            "/0/conclusion",
            "/1/sha",
            "/1/tree/sha",
            "/1/parents/0/sha",
            "/1/parents",
            "/2/artifacts/0/name",
            "/2/artifacts/0/expired",
            "/2/artifacts/0/size_in_bytes",
            "/2/artifacts/0/workflow_run/id",
            "/2/artifacts/0/workflow_run/head_sha",
        ] {
            let mut replies = json!([run, preview, artifacts]);
            if !key.is_empty() {
                *replies.pointer_mut(key).unwrap() = Value::Null
            }
            assert_eq!(
                verify(&task, 42, 9, |path| Some(
                    replies[match path {
                        "actions/runs/72" => 0,
                        "actions/runs/72/artifacts?per_page=100" => 2,
                        _ if path == format!("git/commits/{sha}") => 1,
                        _ => panic!("unexpected read"),
                    }]
                    .clone()
                )),
                Some(key.is_empty()),
                "{key}"
            );
        }
    }
}
