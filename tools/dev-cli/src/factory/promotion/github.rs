use super::{
    CheckObservation, GateEvidence, GitHubProvider, Preview, Protection, PullRequest,
    RequiredCheck, ReviewObservation, SyncPullRequest, WriteOutcome,
};
use serde_json::{json, Value};
use std::{
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

const REPOSITORY: &str = "carterbs/brad-os";
const HOST: &str = "github.com";

trait Transport {
    fn get(&mut self, path: &str) -> Result<Value, String>;
    fn write(&mut self, args: &[&str], need_stdout: bool) -> WriteOutcome<String>;
}

struct GhTransport;

impl Transport for GhTransport {
    fn get(&mut self, path: &str) -> Result<Value, String> {
        let deadline = Instant::now() + Duration::from_secs(45);
        super::super::github::get(path, deadline).ok_or("GitHub evidence is unavailable".into())
    }

    fn write(&mut self, args: &[&str], need_stdout: bool) -> WriteOutcome<String> {
        command_write("gh", args, need_stdout, Duration::from_secs(90))
    }
}

fn sha(value: &Value) -> Result<String, String> {
    let text = value
        .as_str()
        .ok_or("GitHub returned an incomplete commit identity")?;
    if text.len() != 40
        || !text
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    {
        return Err("GitHub returned an invalid commit identity".into());
    }
    Ok(text.to_owned())
}

fn text<'a>(value: &'a Value, pointer: &str) -> Result<&'a str, String> {
    value
        .pointer(pointer)
        .and_then(Value::as_str)
        .ok_or_else(|| format!("GitHub evidence is missing {pointer}"))
}

fn pull_request(value: &Value) -> Result<PullRequest, String> {
    let number = value["number"]
        .as_u64()
        .filter(|number| *number > 0)
        .ok_or("GitHub returned an invalid PR number")?;
    let merge_sha = match value["merge_commit_sha"].as_str() {
        Some(value) if !value.is_empty() => Some(sha(&value.into())?),
        _ => None,
    };
    Ok(PullRequest {
        number,
        state: text(value, "/state")?.to_owned(),
        merged: value["merged"]
            .as_bool()
            .ok_or("GitHub omitted PR merge status")?,
        draft: value["draft"]
            .as_bool()
            .ok_or("GitHub omitted PR draft status")?,
        head_ref: text(value, "/head/ref")?.to_owned(),
        head_sha: sha(&value["head"]["sha"])?,
        head_repository: text(value, "/head/repo/full_name")?.to_owned(),
        base_ref: text(value, "/base/ref")?.to_owned(),
        base_sha: sha(&value["base"]["sha"])?,
        base_repository: text(value, "/base/repo/full_name")?.to_owned(),
        author: text(value, "/user/login")?.to_owned(),
        merge_sha,
    })
}

fn command_write(
    program: &str,
    args: &[&str],
    need_stdout: bool,
    timeout: Duration,
) -> WriteOutcome<String> {
    let mut command = Command::new(program);
    command
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null());
    if program == "gh" {
        command.env("GH_HOST", HOST).env("GH_PROMPT_DISABLED", "1");
    }
    if need_stdout {
        command.stdout(Stdio::piped());
    } else {
        command.stdout(Stdio::null());
    }
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(_) => return WriteOutcome::NotSent,
    };
    let deadline = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => {
                let output = child.wait_with_output().ok();
                let stdout = output
                    .and_then(|value| String::from_utf8(value.stdout).ok())
                    .unwrap_or_default();
                return WriteOutcome::Accepted(stdout);
            }
            Ok(Some(_)) => return WriteOutcome::Uncertain,
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(50)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return WriteOutcome::Uncertain;
            }
        }
    }
}

fn parse_review_rows(value: &Value) -> Result<Vec<ReviewObservation>, String> {
    let rows = value
        .as_array()
        .filter(|rows| rows.len() < 100)
        .ok_or("GitHub review pagination is incomplete")?;
    rows.iter()
        .filter(|row| row["state"].as_str() != Some("PENDING"))
        .map(|row| {
            Ok(ReviewObservation {
                author: text(row, "/user/login")?.to_owned(),
                state: text(row, "/state")?.to_owned(),
                commit_sha: sha(&row["commit_id"])?,
                submitted_at: text(row, "/submitted_at")?.to_owned(),
            })
        })
        .collect()
}

fn parse_protection(value: &Value) -> Result<Protection, String> {
    let required = value
        .pointer("/required_status_checks/checks")
        .and_then(Value::as_array)
        .ok_or("main required check identities are unavailable")?;
    let checks = required
        .iter()
        .map(|row| {
            Ok(RequiredCheck {
                name: text(row, "/context")?.to_owned(),
                app_id: row["app_id"]
                    .as_u64()
                    .filter(|id| *id > 0)
                    .ok_or("main required check has no GitHub App identity")?,
            })
        })
        .collect::<Result<Vec<_>, String>>()?;
    let reviews = &value["required_pull_request_reviews"];
    Ok(Protection {
        strict: value.pointer("/required_status_checks/strict") == Some(&Value::Bool(true)),
        enforce_admins: value.pointer("/enforce_admins/enabled") == Some(&Value::Bool(true)),
        dismiss_stale_reviews: reviews["dismiss_stale_reviews"]
            .as_bool()
            .ok_or("missing review policy")?,
        required_approvals: reviews["required_approving_review_count"]
            .as_u64()
            .unwrap_or(0) as u32,
        checks,
    })
}

pub struct LiveGitHub {
    pub(super) branch: String,
    transport: Box<dyn Transport>,
}

impl Default for LiveGitHub {
    fn default() -> Self {
        Self {
            branch: "integration".into(),
            transport: Box::new(GhTransport),
        }
    }
}

impl LiveGitHub {
    #[cfg(test)]
    fn with_transport(transport: impl Transport + 'static) -> Self {
        Self {
            branch: "integration".into(),
            transport: Box::new(transport),
        }
    }

    fn read(&mut self, path: &str) -> Result<Value, String> {
        self.transport.get(path)
    }

    fn current_pr(&mut self, number: u64) -> Result<PullRequest, String> {
        let value = self.read(&format!("repos/{REPOSITORY}/pulls/{number}"))?;
        pull_request(&value)
    }

    fn mergeable(&mut self, number: u64) -> Result<bool, String> {
        let value = self.read(&format!("repos/{REPOSITORY}/pulls/{number}"))?;
        if value["mergeable_state"] == "clean" {
            Ok(true)
        } else if value["mergeable_state"] == "dirty"
            || value["mergeable_state"] == "blocked"
            || value["mergeable"] == false
        {
            Ok(false)
        } else {
            Err("GitHub mergeability is unknown".into())
        }
    }
}

impl GitHubProvider for LiveGitHub {
    fn sync_pull_request(&mut self, number: u64) -> Result<SyncPullRequest, String> {
        if number == 0 {
            return Err("sync PR number must be positive".into());
        }
        let value = self.read(&format!("repos/{REPOSITORY}/pulls/{number}"))?;
        let row = pull_request(&value)?;
        Ok(SyncPullRequest {
            number: row.number,
            state: row.state,
            merged: row.merged,
            head_ref: row.head_ref,
            head_sha: row.head_sha,
            head_repository: row.head_repository,
            base_ref: row.base_ref,
            base_repository: row.base_repository,
            merge_sha: row.merge_sha.ok_or("sync PR has no merge commit SHA")?,
        })
    }

    fn protection(&mut self, branch: &str) -> Result<Protection, String> {
        if branch != "main" {
            return Err("promotion only supports protected main".into());
        }
        let path = format!("repos/{REPOSITORY}/branches/{branch}/protection");
        let mut value = self.read(&path)?;
        if value["required_pull_request_reviews"].is_null() {
            value["required_pull_request_reviews"] =
                self.read(&format!("{path}/required_pull_request_reviews"))?;
        }
        parse_protection(&value)
    }

    fn list_promotion_prs(&mut self) -> Result<Vec<PullRequest>, String> {
        let value = self.read(&format!(
            "repos/{REPOSITORY}/pulls?state=all&head=carterbs%3A{}&base=main&per_page=100",
            self.branch.replace("/", "%2F")
        ))?;
        value
            .as_array()
            .filter(|rows| rows.len() < 100)
            .ok_or("GitHub PR pagination is incomplete")?
            .iter()
            .map(|row| {
                let n = row["number"]
                    .as_u64()
                    .filter(|v| *v > 0)
                    .ok_or("missing PR number")?;
                let pr = self.current_pr(n)?;
                if pr.number != n
                    || pr.head_ref != self.branch
                    || pr.base_ref != "main"
                    || pr.head_repository != REPOSITORY
                    || pr.base_repository != REPOSITORY
                {
                    return Err("invalid promotion identity".into());
                }
                Ok(pr)
            })
            .collect()
    }

    fn create_promotion_pr(&mut self, preview: &Preview) -> WriteOutcome<PullRequest> {
        let title = "Promote verified BradOS integration to main";
        let body = format!(
            "Promotion preview: {}\nMain: {}\nIntegration: {}\nVerified main-to-integration sync PR: #{} ({})\n\nThe factory promotion command binds required CI, review and Mac simulator QA to these refs before requesting the protected merge.",
            preview.identity(),
            preview.main_sha,
            preview.integration_sha,
            preview.sync_pr,
            preview.sync_sha,
        );
        let body = if preview.sync_pr == 0 {
            format!("Frozen integration batch through {}.\\n\\nBase {} · candidate {}. Requires protected CI, independent approval and batch QA before internal TestFlight.",preview.sync_sha,preview.main_sha,preview.integration_sha)
        } else {
            body
        };
        let body_arg = body.as_str();
        match self.transport.write(
            &[
                "pr",
                "create",
                "--repo",
                REPOSITORY,
                "--head",
                &preview.branch(),
                "--base",
                "main",
                "--title",
                title,
                "--body",
                body_arg,
            ],
            true,
        ) {
            WriteOutcome::Accepted(output) => {
                let number = output
                    .trim()
                    .trim_end_matches('/')
                    .rsplit('/')
                    .next()
                    .and_then(|part| part.parse::<u64>().ok());
                match number.and_then(|number| self.current_pr(number).ok()) {
                    Some(pr) => WriteOutcome::Accepted(pr),
                    None => WriteOutcome::Uncertain,
                }
            }
            WriteOutcome::NotSent => WriteOutcome::NotSent,
            WriteOutcome::Uncertain => WriteOutcome::Uncertain,
        }
    }

    fn promotion_pr(&mut self, number: u64) -> Result<PullRequest, String> {
        self.current_pr(number)
    }

    fn gates(&mut self, pr: &PullRequest, head_sha: &str) -> Result<GateEvidence, String> {
        let checks = self.read(&format!(
            "repos/{REPOSITORY}/commits/{head_sha}/check-runs?filter=latest&per_page=100"
        ))?;
        let check_runs = checks["check_runs"]
            .as_array()
            .filter(|rows| checks["total_count"].as_u64() == Some(rows.len() as u64))
            .ok_or("GitHub check pagination is incomplete")?;
        let checks = check_runs
            .iter()
            .map(|row| {
                Ok(CheckObservation {
                    name: text(row, "/name")?.to_owned(),
                    app_id: row.pointer("/app/id").and_then(Value::as_u64).unwrap_or(0),
                    head_sha: sha(&row["head_sha"])?,
                    status: text(row, "/status")?.to_owned(),
                    conclusion: row["conclusion"].as_str().map(str::to_owned),
                })
            })
            .collect::<Result<Vec<_>, String>>()?;
        Ok(GateEvidence {
            pr_number: pr.number,
            head_sha: sha(&json!(head_sha))?,
            base_sha: sha(&json!(pr.base_sha))?,
            mergeable: !pr.merged && self.mergeable(pr.number)?,
            checks,
            reviews: parse_review_rows(&self.read(&format!(
                "repos/{REPOSITORY}/pulls/{}/reviews?per_page=100",
                pr.number
            ))?)?,
        })
    }

    fn request_merge(&mut self, pr: &PullRequest, expected_head: &str) -> WriteOutcome<()> {
        match self.transport.write(
            &[
                "pr",
                "merge",
                &pr.number.to_string(),
                "--repo",
                REPOSITORY,
                "--merge",
                "--match-head-commit",
                expected_head,
            ],
            false,
        ) {
            WriteOutcome::Accepted(_) => WriteOutcome::Accepted(()),
            WriteOutcome::NotSent => WriteOutcome::NotSent,
            WriteOutcome::Uncertain => WriteOutcome::Uncertain,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::{cell::RefCell, collections::BTreeMap, rc::Rc};

    fn pr_json() -> Value {
        json!({
            "number": 7,
            "state": "open",
            "merged": false,
            "draft": false,
            "mergeable_state": "clean",
            "head": {"ref": "integration", "sha": "a".repeat(40), "repo": {"full_name":"carterbs/brad-os"}},
            "base": {"ref": "main", "sha": "b".repeat(40), "repo": {"full_name":"carterbs/brad-os"}},
            "user": {"login": "author"},
            "merge_commit_sha": null
        })
    }

    #[derive(Default)]
    struct Script {
        values: BTreeMap<String, Value>,
        writes: Vec<(Vec<String>, bool)>,
        outcomes: Vec<WriteOutcome<String>>,
    }

    #[derive(Clone, Default)]
    struct Scripted(Rc<RefCell<Script>>);

    impl Scripted {
        fn set(&self, path: &str, value: Value) {
            self.0.borrow_mut().values.insert(path.into(), value);
        }

        fn outcome(&self, outcome: WriteOutcome<String>) {
            self.0.borrow_mut().outcomes.push(outcome);
        }
    }

    impl Transport for Scripted {
        fn get(&mut self, path: &str) -> Result<Value, String> {
            self.0
                .borrow()
                .values
                .get(path)
                .cloned()
                .ok_or("mock GitHub evidence is missing".into())
        }

        fn write(&mut self, args: &[&str], need_stdout: bool) -> WriteOutcome<String> {
            let mut script = self.0.borrow_mut();
            script.writes.push((
                args.iter().map(|arg| (*arg).to_owned()).collect(),
                need_stdout,
            ));
            if script.outcomes.is_empty() {
                WriteOutcome::Uncertain
            } else {
                script.outcomes.remove(0)
            }
        }
    }

    fn valid_pr_json(number: u64, head: &str, base: &str) -> Value {
        json!({
            "number": number,
            "state": "open",
            "merged": false,
            "draft": false,
            "mergeable_state": "clean",
            "head": {"ref":"integration", "sha":head, "repo":{"full_name":"carterbs/brad-os"}},
            "base": {"ref":"main", "sha":base, "repo":{"full_name":"carterbs/brad-os"}},
            "user": {"login":"promotion-bot"},
            "merge_commit_sha": null
        })
    }

    fn preview() -> Preview {
        Preview {
            repository: REPOSITORY.into(),
            sync_pr: 17,
            sync_sha: "c".repeat(40),
            main_sha: "b".repeat(40),
            integration_sha: "a".repeat(40),
            commits: vec!["a".repeat(40)],
            changed_paths: vec!["ios/BradOS/project.yml".into()],
            affected_checks: vec!["Mac simulator QA".into()],
        }
    }

    #[test]
    fn parses_pr_and_rejects_incomplete_identities() {
        let parsed = pull_request(&pr_json()).unwrap();
        assert_eq!(parsed.number, 7);
        assert_eq!(parsed.head_ref, "integration");
        assert_eq!(parsed.base_ref, "main");
        let mut invalid = pr_json();
        invalid["head"]["sha"] = json!("bad");
        assert!(pull_request(&invalid).is_err());
        invalid = pr_json();
        invalid["merged"] = Value::Null;
        assert!(pull_request(&invalid).is_err());
    }

    #[test]
    fn pending_reviews_are_ignored_but_submitted_reviews_require_exact_heads() {
        let value = json!([
            {"state":"PENDING", "user":{"login":"reviewer"}, "commit_id":null, "submitted_at":null},
            {"state":"APPROVED", "user":{"login":"reviewer"}, "commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "submitted_at":"2026-12-19T12:00:00Z"}
        ]);
        let reviews = parse_review_rows(&value).unwrap();
        assert_eq!(reviews.len(), 1);
        assert_eq!(reviews[0].state, "APPROVED");
        assert!(parse_review_rows(&json!([{"state":"APPROVED"}])).is_err());
    }

    #[test]
    fn parse_protection_requires_exact_strict_checks_and_review_settings() {
        let value = json!({
            "required_status_checks": {"strict": true, "checks": [{"context":"ci", "app_id": 15368}]},
            "enforce_admins": {"enabled": true},
            "required_pull_request_reviews": {"dismiss_stale_reviews": true, "required_approving_review_count": 1}
        });
        let protection = parse_protection(&value).unwrap();
        assert!(protection.validate().is_ok());
        let mut invalid = protection;
        invalid.enforce_admins = false;
        assert!(invalid.validate().is_err());
        assert!(parse_protection(&json!({})).is_err());
        let mut missing_app = value;
        missing_app["required_status_checks"]["checks"][0]["app_id"] = Value::Null;
        assert!(parse_protection(&missing_app).is_err());
    }

    #[test]
    fn protection_reads_the_live_review_subresource_when_omitted() {
        let script = Scripted::default();
        let url = "repos/carterbs/brad-os/branches/main/protection";
        script.set(url,json!({"required_status_checks":{"strict":true,"checks":[{"context":"ci","app_id":15368}]},"enforce_admins":{"enabled":true}}));
        let mut github = LiveGitHub::with_transport(script.clone());
        assert!(github
            .protection("main")
            .and_then(|p| p.validate())
            .is_err());
        script.set(
            &format!("{url}/required_pull_request_reviews"),
            json!({"dismiss_stale_reviews":false,"required_approving_review_count":1}),
        );
        assert!(github.protection("main").unwrap().validate().is_ok());
    }
    #[test]
    fn provider_reads_current_sync_pr_protection_checks_reviews_and_mergeability() {
        let script = Scripted::default();
        let mut sync = valid_pr_json(17, &"a".repeat(40), &"b".repeat(40));
        sync["state"] = json!("closed");
        sync["merged"] = json!(true);
        sync["head"]["ref"] = json!("main");
        sync["base"]["ref"] = json!("integration");
        sync["merge_commit_sha"] = json!("c".repeat(40));
        script.set("repos/carterbs/brad-os/pulls/17", sync);
        script.set(
            "repos/carterbs/brad-os/branches/main/protection",
            json!({
                "required_status_checks":{"strict":true,"checks":[{"context":"ci","app_id":15368}]},
                "enforce_admins":{"enabled":true},
                "required_pull_request_reviews":{"dismiss_stale_reviews":true,"required_approving_review_count":1}
            }),
        );
        script.set(
            "repos/carterbs/brad-os/pulls?state=all&head=carterbs%3Aintegration&base=main&per_page=100",
            json!([valid_pr_json(23, &"a".repeat(40), &"b".repeat(40))]),
        );
        script.set(
            "repos/carterbs/brad-os/pulls/23",
            valid_pr_json(23, &"a".repeat(40), &"b".repeat(40)),
        );
        script.set(
            "repos/carterbs/brad-os/commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/check-runs?filter=latest&per_page=100",
            json!({"total_count":1,"check_runs":[{"name":"ci","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","status":"completed","conclusion":"success","app":{"id":15368}}]}),
        );
        script.set(
            "repos/carterbs/brad-os/pulls/23/reviews?per_page=100",
            json!([{"state":"APPROVED","user":{"login":"reviewer"},"commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-12-19T12:00:00Z"}]),
        );
        script.outcome(WriteOutcome::Accepted(String::new()));

        let mut github = LiveGitHub::with_transport(script.clone());
        let sync = github.sync_pull_request(17).unwrap();
        assert!(sync.merged);
        assert_eq!(sync.head_repository, REPOSITORY);
        assert!(github.sync_pull_request(0).is_err());
        assert!(github.protection("integration").is_err());
        assert!(github.protection("main").unwrap().validate().is_ok());
        assert_eq!(github.list_promotion_prs().unwrap().len(), 1);
        let pr = github.promotion_pr(23).unwrap();
        let gates = github.gates(&pr, &"a".repeat(40)).unwrap();
        assert!(gates.mergeable);
        assert_eq!(gates.checks[0].app_id, 15368);
        assert_eq!(gates.reviews.len(), 1);
        assert_eq!(
            github.request_merge(&pr, &pr.head_sha),
            WriteOutcome::Accepted(())
        );
        let script = script.0.borrow();
        assert_eq!(script.writes.len(), 1);
        assert_eq!(script.writes[0].0[0..3], ["pr", "merge", "23"]);
        assert!(script.writes[0]
            .0
            .iter()
            .any(|arg| arg == "--match-head-commit"));
    }

    #[test]
    fn pr_creation_reconciles_provider_readback_and_holds_incomplete_pages() {
        let script = Scripted::default();
        let preview = preview();
        script.set(
            "repos/carterbs/brad-os/pulls/23",
            valid_pr_json(23, &preview.integration_sha, &preview.main_sha),
        );
        script.outcome(WriteOutcome::Accepted(
            "https://github.com/carterbs/brad-os/pull/23\n".into(),
        ));
        let mut github = LiveGitHub::with_transport(script.clone());
        assert!(matches!(
            github.create_promotion_pr(&preview),
            WriteOutcome::Accepted(pr) if pr.number == 23
        ));
        let script = script.0.borrow();
        assert_eq!(script.writes.len(), 1);
        assert!(script.writes[0].0.contains(&"--head".into()));
        assert!(script.writes[0]
            .0
            .iter()
            .any(|arg| arg.contains(&preview.identity())));
        drop(script);

        let mut incomplete = LiveGitHub::with_transport(Scripted::default());
        assert!(incomplete.list_promotion_prs().is_err());
        let mut ambiguous = LiveGitHub::with_transport(Scripted::default());
        assert!(ambiguous
            .gates(&valid_pr_json_value(), &"a".repeat(40))
            .is_err());
    }

    fn valid_pr_json_value() -> PullRequest {
        pull_request(&valid_pr_json(23, &"a".repeat(40), &"b".repeat(40))).unwrap()
    }

    #[test]
    fn guarded_process_writes_classify_not_sent_and_uncertain_results() {
        assert_eq!(
            command_write("/not/a/command", &[], false, Duration::from_millis(10)),
            WriteOutcome::NotSent
        );
        assert!(matches!(
            command_write("/usr/bin/false", &[], false, Duration::from_secs(1)),
            WriteOutcome::Uncertain
        ));
        assert!(matches!(
            command_write("/bin/echo", &["promotion-write"], true, Duration::from_secs(1)),
            WriteOutcome::Accepted(output) if output.trim() == "promotion-write"
        ));
        assert!(matches!(
            command_write("/bin/sleep", &["1"], false, Duration::from_millis(5)),
            WriteOutcome::Uncertain
        ));
    }
}
