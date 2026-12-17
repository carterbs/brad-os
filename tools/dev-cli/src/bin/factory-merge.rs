use serde_json::Value;
use std::process::Command;

const REPO: &str = "carterbs/brad-os";
const JOBS: [&str; 4] = [
    "Validate (typecheck + lint + test + architecture)",
    "Cloud Run tooling contracts",
    "Production Cloud Run container",
    "Credential-free Firestore integration",
];

fn gh(args: &[&str]) -> Result<String, String> {
    let output = Command::new("gh")
        .args(args)
        .output()
        .map_err(|e| e.to_string())?;
    if !output.status.success() {
        return Err(String::from_utf8_lossy(&output.stderr).into_owned());
    }
    String::from_utf8(output.stdout).map_err(|e| e.to_string())
}

fn eligible(pr: &Value, issue: u64, head: &str) -> Result<(), String> {
    let branch = format!("factory/issue-{issue}");
    if pr["state"] != "OPEN"
        || pr["isDraft"] != false
        || pr["baseRefName"] != "integration"
        || pr["headRefName"] != branch
        || pr["isCrossRepository"] != false
        || pr["headRefOid"] != head
        || pr["mergeStateStatus"] != "CLEAN"
    {
        return Err("PR is not a current, clean, same-repository factory PR".into());
    }
    Ok(())
}

fn checks(jobs: &Value) -> Result<(), String> {
    let jobs = jobs["jobs"].as_array().ok_or("missing jobs")?;
    for name in JOBS {
        let matches: Vec<_> = jobs.iter().filter(|job| job["name"] == name).collect();
        if matches.len() != 1
            || matches[0]["status"] != "completed"
            || matches[0]["conclusion"] != "success"
        {
            return Err(format!("required CI job missing or unsuccessful: {name}"));
        }
    }
    Ok(())
}

fn number(value: &str) -> Result<u64, String> {
    value
        .parse::<u64>()
        .ok()
        .filter(|n| *n > 0 && n.to_string() == value)
        .ok_or_else(|| "expected positive decimal number".into())
}

fn run(args: &[String]) -> Result<String, String> {
    run_with(args, &mut gh)
}

fn run_with(
    args: &[String],
    call: &mut impl FnMut(&[&str]) -> Result<String, String>,
) -> Result<String, String> {
    let json = |args: &[&str],
                call: &mut dyn FnMut(&[&str]) -> Result<String, String>|
     -> Result<Value, String> {
        serde_json::from_str(&call(args)?).map_err(|e| e.to_string())
    };
    if args.len() != 6 || args[0] != "--pr" || args[2] != "--issue" || args[4] != "--head" {
        return Err("usage: factory-merge --pr N --issue N --head SHA".into());
    }
    let pr_num = number(&args[1])?;
    let issue = number(&args[3])?;
    let head = &args[5];
    if head.len() != 40
        || !head
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    {
        return Err("expected lowercase full head SHA".into());
    }
    let pr_id = pr_num.to_string();
    let pr = json(&["pr", "view", &pr_id, "--repo", REPO, "--json",
        "state,isDraft,baseRefName,headRefName,isCrossRepository,headRefOid,mergeStateStatus,body,baseRefOid"], call)?;
    eligible(&pr, issue, head)?;
    let reference = format!("Refs #{issue}");
    if !pr["body"]
        .as_str()
        .is_some_and(|body| body.lines().any(|line| line == reference))
    {
        return Err("PR must contain the exact issue reference line".into());
    }
    let base = pr["baseRefOid"]
        .as_str()
        .filter(|s| s.len() == 40 && s.bytes().all(|b| b.is_ascii_hexdigit()))
        .ok_or("missing base SHA")?;
    let endpoint = format!("repos/{REPO}/compare/{base}...{head}");
    let comparison = json(&["api", &endpoint], call)?;
    if comparison["status"] != "ahead" && comparison["status"] != "identical" {
        return Err("PR head does not include current integration base".into());
    }
    let issue_id = issue.to_string();
    let issue_info = json(
        &[
            "issue",
            "view",
            &issue_id,
            "--repo",
            REPO,
            "--json",
            "state,labels",
        ],
        call,
    )?;
    let labels = issue_info["labels"]
        .as_array()
        .ok_or("missing issue labels")?;
    if issue_info["state"] != "OPEN"
        || !labels.iter().any(|l| l["name"] == "factory:work")
        || !labels.iter().any(|l| l["name"] == "factory:review")
        || labels.iter().any(|l| l["name"] == "factory:blocked")
    {
        return Err("issue is not open factory work awaiting review".into());
    }
    let endpoint =
        format!("repos/{REPO}/actions/runs?head_sha={head}&event=pull_request&per_page=100");
    let runs = json(&["api", &endpoint], call)?;
    let runs = runs["workflow_runs"]
        .as_array()
        .ok_or("missing workflow runs")?;
    let run = runs
        .iter()
        .filter(|r| {
            r["path"] == ".github/workflows/ci.yml"
                && r["head_sha"] == head.as_str()
                && r["pull_requests"]
                    .as_array()
                    .is_some_and(|prs| prs.iter().any(|p| p["number"] == pr_num))
        })
        .max_by_key(|r| (r["id"].as_u64(), r["run_attempt"].as_u64()))
        .ok_or("no matching pull request CI run")?;
    if run["status"] != "completed" || run["conclusion"] != "success" {
        return Err("CI workflow is not successful".into());
    }
    let id = run["id"].as_u64().ok_or("missing run id")?;
    let attempt = run["run_attempt"].as_u64().ok_or("missing run attempt")?;
    let endpoint = format!("repos/{REPO}/actions/runs/{id}/attempts/{attempt}/jobs?per_page=100");
    checks(&json(&["api", &endpoint], call)?)?;
    call(&[
        "pr",
        "merge",
        &pr_id,
        "--repo",
        REPO,
        "--squash",
        "--match-head-commit",
        head,
    ])?;
    let merged = json(
        &[
            "pr",
            "view",
            &pr_id,
            "--repo",
            REPO,
            "--json",
            "state,mergeCommit",
        ],
        call,
    )?;
    if merged["state"] != "MERGED" {
        return Err("merge not confirmed; inspect PR before retrying".into());
    }
    merged["mergeCommit"]["oid"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| "merge SHA unavailable; inspect PR".into())
}

fn main() {
    match run(&std::env::args().skip(1).collect::<Vec<_>>()) {
        Ok(sha) => println!("{sha}"),
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(1);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn fixture() -> Value {
        json!({"state":"OPEN","isDraft":false,"baseRefName":"integration",
            "headRefName":"factory/issue-7","isCrossRepository":false,
            "headRefOid":"a".repeat(40),"mergeStateStatus":"CLEAN"})
    }

    #[test]
    fn gate_rejects_stale_and_blocked() {
        let mut pr = fixture();
        assert!(eligible(&pr, 7, &"a".repeat(40)).is_ok());
        pr["headRefOid"] = json!("b".repeat(40));
        assert!(eligible(&pr, 7, &"a".repeat(40)).is_err());
        pr = fixture();
        pr["mergeStateStatus"] = json!("BLOCKED");
        assert!(eligible(&pr, 7, &"a".repeat(40)).is_err());
        assert!(eligible(&fixture(), 8, &"a".repeat(40)).is_err());
    }

    #[test]
    fn requires_every_successful_job() {
        let mut jobs = json!({"jobs": JOBS.map(|name| json!({"name":name,"status":"completed","conclusion":"success"}))});
        assert!(checks(&jobs).is_ok());
        jobs["jobs"][0]["conclusion"] = json!("failure");
        assert!(checks(&jobs).is_err());
        jobs["jobs"] = json!([]);
        assert!(checks(&jobs).is_err());
        assert!(checks(&Value::Null).is_err());
    }

    #[test]
    fn validates_numbers_and_arguments() {
        assert_eq!(number("7"), Ok(7));
        for bad in ["0", "01", "-1", "a"] {
            assert!(number(bad).is_err());
        }
        assert!(run(&[]).is_err());
        assert!(run(&["--pr", "1", "--issue", "2", "--head", "bad"].map(str::to_owned)).is_err());
    }
    #[test]
    fn mock_github_merge_flow() {
        for scenario in [
            "success",
            "stale",
            "failure",
            "behind",
            "reference",
            "base",
            "blocked",
            "jobs",
            "unconfirmed",
            "sha",
            "invalid",
            "transport",
        ] {
            let head = "a".repeat(40);
            let mut pr = fixture();
            pr["body"] = json!("Refs #7");
            pr["baseRefOid"] = json!("c".repeat(40));
            if scenario == "reference" {
                pr["body"] = json!("Refs #70");
            }
            if scenario == "base" {
                pr["baseRefOid"] = Value::Null;
            }
            if scenario == "stale" {
                pr["headRefOid"] = json!("b".repeat(40));
            }
            let jobs =
                JOBS.map(|name| json!({"name":name,"status":"completed","conclusion":"success"}));
            let mut merged = false;
            let mut mock = |args: &[&str]| -> Result<String, String> {
                if scenario == "transport" {
                    return Err("offline".into());
                }
                if scenario == "invalid" {
                    return Ok("invalid JSON".into());
                }
                let response = match args {
                    ["pr", "view", ..] if merged => {
                        json!({"state":if scenario == "unconfirmed" {"OPEN"} else {"MERGED"},
                            "mergeCommit":{"oid":if scenario == "sha" {Value::Null} else {json!("abc")}}})
                    }
                    ["pr", "view", ..] => pr.clone(),
                    ["issue", "view", ..] => {
                        json!({"state":if scenario == "blocked" {"CLOSED"} else {"OPEN"},"labels":[{"name":"factory:work"},{"name":"factory:review"}]})
                    }
                    ["api", endpoint] if endpoint.contains("compare/") => {
                        json!({"status":if scenario == "behind" {"behind"} else {"ahead"}})
                    }
                    ["api", endpoint] if endpoint.contains("attempts") => {
                        if scenario == "jobs" {
                            json!({"jobs":[]})
                        } else {
                            json!({"jobs":jobs})
                        }
                    }
                    ["api", ..] => {
                        json!({"workflow_runs":[{"id":1,"run_attempt":1,"path":".github/workflows/ci.yml","head_sha":head,"pull_requests":[{"number":3}],"status":"completed","conclusion":if scenario == "failure" {"failure"} else {"success"}}]})
                    }
                    ["pr", "merge", ..] => {
                        assert!(args.contains(&"--match-head-commit"));
                        assert!(args.contains(&head.as_str()));
                        merged = true;
                        Value::Null
                    }
                    _ => panic!("unexpected command"),
                };
                Ok(response.to_string())
            };
            let args = ["--pr", "3", "--issue", "7", "--head", &head].map(str::to_owned);
            let result = run_with(&args, &mut mock);
            assert_eq!(result.is_ok(), scenario == "success");
            assert_eq!(
                merged,
                matches!(scenario, "success" | "unconfirmed" | "sha")
            );
        }
    }
}
