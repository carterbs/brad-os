//! Read-only GitHub.com observations for the polling host. Nothing here creates
//! a branch, approves a change or requests a merge. Missing or ambiguous remote
//! evidence never establishes failure or absence.
use super::{Effect, Kind, Phase, Policy, Receipt, Snapshot, Status};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    io::Read,
    process::{Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

pub(super) const BRADOS: &str = "carterbs/brad-os";
pub(super) const INTEGRATION: &str = "integration";
pub(super) const CHECKS: [&str; 5] = [
    "Factory safety (TLC and Rust)",
    "Validate (typecheck + lint + test + architecture)",
    "Cloud Run tooling contracts",
    "Production Cloud Run container",
    "Credential-free Firestore integration",
];

mod candidate;
mod resubmission;
mod retained;
pub(super) use resubmission::{prior_submission, verified_submission};
pub(super) use retained::resolution_target;
pub(super) mod cutover;
mod history;
pub(in crate::factory) mod stale;
pub use stale::refresh_gate;
mod repair;
pub(super) use repair::carry_refs;
pub(super) mod verified;

pub(super) fn supported_checks(checks: &BTreeSet<String>) -> bool {
    !checks.is_empty() && checks.iter().all(|name| CHECKS.contains(&name.as_str()))
}

fn baseline(p: &Value) -> bool {
    let required = &p["required_status_checks"];
    required["strict"].is_boolean()
        && p["enforce_admins"]["enabled"] == true
        && p["allow_force_pushes"]["enabled"] == false
        && p["allow_deletions"]["enabled"] == false
        && required["checks"].as_array().is_some_and(|rows| {
            rows.len() == CHECKS.len()
                && CHECKS.iter().all(|name| {
                    let mut matching = rows.iter().filter(|row| row["context"] == *name);
                    matching.next().is_some_and(|row| row["app_id"] == 15368)
                        && matching.next().is_none()
                })
        })
}
pub mod inclusion;
pub(super) mod protection;
#[cfg(test)]
mod protection_fixture;
pub mod tracked;
#[cfg(test)]
pub(super) fn fixture_protection(path: &str) -> Option<Value> {
    protection_fixture::response(
        path,
        &CHECKS.map(|name| serde_json::json!({"context":name,"app_id":15368})),
    )
}

// A review can authorize only the already-published tree. Re-read both
// refs, never trust a commit id from the operator's guidance.
pub(super) fn reviewed_candidate(
    s: &Snapshot,
    run: u64,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<()> {
    let id = s.runs.get(&run)?.issue;
    let head = &s.issues.get(&id)?.head;
    let task = format!("factory/task-{id}-{run}");
    protection::integration(&mut fetch)?;
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch: &mut fetch,
    };
    let candidate = api.tip(&task)?;
    if &candidate != head || api.tip(&format!("factory/issue-{id}"))? != candidate {
        return None;
    }
    let commit = api.read(&format!("git/commits/{candidate}"))?;
    qa_record(&commit)?;
    let [parent] = commit["parents"].as_array()?.as_slice() else {
        return None;
    };
    (commit["sha"] == candidate
        && parent["sha"] == *s.assigned_sources.get(&run)?
        && commit["tree"]["sha"] == *s.proofs.get(&run)?.tree.as_ref()?
        && api.tip(&task)? == candidate
        && pr_needed(id, head, None, fetch) == Some(true))
    .then_some(())
}

pub(super) fn integration_ready(policy: &Policy) -> bool {
    let deadline = Instant::now() + Duration::from_secs(15);
    supported_checks(&policy.checks)
        && protection::integration(|path| get(path, deadline)).is_some()
}

/// A poll has one wall-clock budget across all requests. API failures, missing
/// refs, partial pages and timeouts leave the operation pending. Never persist
/// raw responses or stderr (which can contain private repository data).
pub fn poll(
    repo: &str,
    base: &str,
    policy: &Policy,
    state: &Snapshot,
    effect: &Effect,
) -> Result<Option<Receipt>, String> {
    let deadline = Instant::now() + Duration::from_secs(45);
    let result = poll_with(repo, base, policy, state, effect, |path| {
        checked_get(path, deadline)
    })?;
    if let (Effect::Check { run, parent }, Some(Receipt::Verified { candidate })) =
        (effect, &result)
    {
        if !super::vm::proof::verified(state, *run, candidate.as_deref().unwrap_or(parent))? {
            return Ok(Some(Receipt::Failed(
                "missing or mismatched host VM evidence for exact tree".into(),
            )));
        }
    }
    repair::require_host_proof(state, effect, result, super::vm::proof::verified_required)
}

fn poll_with(
    repo: &str,
    base: &str,
    policy: &Policy,
    state: &Snapshot,
    effect: &Effect,
    mut get: impl FnMut(&str) -> Result<Value, &'static str>,
) -> Result<Option<Receipt>, String> {
    let Effect::Check { run, parent } = effect else {
        let mut failure = None;
        let receipt = inspect(repo, base, policy, state, effect, |path| {
            get(path).map_err(|e| failure = Some(e)).ok()
        })?;
        return match (receipt, failure) {
            (None, Some(e)) => Err(e.into()),
            (value, _) => Ok(value),
        };
    };
    let mut fault = None;
    let mut missing = Vec::new();
    let mut source_seen = false;
    let mut issue_seen = false;
    let mut issue_missing = false;
    let receipt = inspect(repo, base, policy, state, effect, |path| {
        // Only an ambiguous task-ref miss may enter the existing predecessor
        // lookup. Never accept fallback evidence after an auth or transport error.
        if fault.is_some() {
            return None;
        }
        match get(path) {
            Ok(v) => {
                source_seen |= path.contains("/git/ref/heads/factory/task-");
                issue_seen |= path.contains("/git/ref/heads/factory/issue-");
                Some(v)
            }
            Err(GH_HIDDEN) if path.contains("/git/ref/heads/factory/task-") => {
                missing.push(path.to_owned());
                None
            }
            Err(GH_HIDDEN)
                if source_seen && !issue_seen && path.contains("/git/ref/heads/factory/issue-") =>
            {
                issue_missing = true;
                None
            }
            Err(e) => {
                fault = Some(e);
                None
            }
        }
    })?;
    if let Some(e) = fault {
        return Err(e.into());
    }
    if receipt.is_none() && (issue_missing || (!source_seen && !missing.is_empty())) {
        let r = &state.runs[run];
        if state.issues[&r.issue].tasks[&r.key].spec.contract.is_some() {
            return candidate::missing(repo, base, state, *run, parent, issue_missing, get);
        }
        if issue_missing {
            return Err(GH_HIDDEN.into());
        }
        // A 404 alone cannot distinguish an unpublished ref from denied access.
        // Require positive visibility of the exact issue head and an explicit
        // empty matching-ref result for every failed source lookup.
        let issue = state.runs[run].issue;
        let name = format!("factory/issue-{issue}");
        let control = get(&format!("repos/{repo}/git/ref/heads/{name}"))?;
        if control["ref"] != format!("refs/heads/{name}")
            || control["object"]["type"] != "commit"
            || control["object"]["sha"] != *parent
            || !valid_sha(parent)
        {
            return Err(GH_HIDDEN.into());
        }
        for path in missing {
            if !get(&path.replace("/git/ref/", "/git/matching-refs/"))?
                .as_array()
                .is_some_and(Vec::is_empty)
            {
                return Err(GH_HIDDEN.into());
            }
        }
        return Err(GH_MISSING.into());
    }
    if receipt.is_none() && state.pending.values().any(|e| e == effect) {
        return Err("inconclusive GitHub check".into());
    }
    Ok(receipt)
}

pub(super) const GH_AUTH: &str = "GitHub authentication rejected";
pub(super) const GH_DENIED: &str = "GitHub forbidden";
pub(super) const GH_HIDDEN: &str = "GitHub not found or inaccessible";
pub(super) const GH_MISSING: &str = "GitHub source ref absent";
pub(super) const GH_RATE: &str = "GitHub rate limited";
pub(super) const GH_DOWN: &str = "GitHub unavailable";
pub(super) fn get(path: &str, deadline: Instant) -> Option<Value> {
    checked_get(path, deadline).ok()
}
pub(super) const GH_TIMEOUT: &str = "GitHub read timeout";
pub(super) const GH_LIMIT: &str = "GitHub response exceeds 4 MiB";
fn checked_get(path: &str, deadline: Instant) -> Result<Value, &'static str> {
    #[cfg(test)]
    if super::service::batch::enabled() {
        return super::service::batch::fetch(path);
    }
    if Instant::now() >= deadline {
        return Err(GH_TIMEOUT);
    }
    const MAX: u64 = 4 * 1024 * 1024;
    let mut child = Command::new("gh")
        .args([
            "api",
            "--hostname",
            "github.com",
            "--method",
            "GET",
            path,
            "--include",
        ])
        .env("GH_PROMPT_DISABLED", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "GitHub CLI unavailable")?;
    let stdout = child.stdout.take().ok_or("GitHub pipe unavailable")?;
    let (tx, rx) = mpsc::sync_channel(1);
    thread::spawn(move || {
        let mut bytes = Vec::new();
        let read = stdout.take(MAX + 1).read_to_end(&mut bytes);
        let _ = tx.send(if bytes.len() as u64 > MAX {
            Err(GH_LIMIT)
        } else {
            read.map(|_| bytes).map_err(|_| "GitHub pipe read failed")
        });
    });
    let result = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status.success(),
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(25)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(GH_TIMEOUT);
            }
        }
    };
    let bytes = rx
        .recv_timeout(deadline.saturating_duration_since(Instant::now()))
        .map_err(|_| GH_TIMEOUT)??;
    decode(result, &bytes)
}

fn decode(success: bool, bytes: &[u8]) -> Result<Value, &'static str> {
    let mut body = bytes;
    if bytes.starts_with(b"HTTP/") {
        let end = bytes
            .windows(4)
            .position(|v| v == b"\r\n\r\n")
            .ok_or("invalid GitHub headers")?;
        let headers = std::str::from_utf8(&bytes[..end]).map_err(|_| "invalid GitHub headers")?;
        let status = headers
            .split_whitespace()
            .nth(1)
            .and_then(|v| v.parse::<u16>().ok());
        let limited = headers.lines().any(|l| {
            l.split_once(':').is_some_and(|(k, v)| {
                k.eq_ignore_ascii_case("retry-after")
                    || (k.eq_ignore_ascii_case("x-ratelimit-remaining") && v.trim() == "0")
            })
        });
        body = &bytes[end + 4..];
        match status {
            Some(200..=299) => (),
            Some(401) => return Err(GH_AUTH),
            Some(429) => return Err(GH_RATE),
            Some(403) if limited => return Err(GH_RATE),
            Some(403) => return Err(GH_DENIED),
            Some(404) => return Err(GH_HIDDEN),
            Some(408) => return Err(GH_TIMEOUT),
            Some(500..=599) => return Err(GH_DOWN),
            _ => return Err("unexpected GitHub status"),
        }
    }
    if !success {
        return Err("GitHub request failed");
    }
    serde_json::from_slice(body).map_err(|_| "invalid GitHub response")
}

fn valid_component(s: &str) -> bool {
    !s.is_empty()
        && !s.contains("..")
        && s != "."
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_' | b'.'))
}
pub(super) fn valid_sha(s: &str) -> bool {
    s.len() == 40
        && s.bytes()
            .all(|c| c.is_ascii_digit() || matches!(c, b'a'..=b'f'))
}
fn oid(v: &Value) -> Option<&str> {
    v.as_str().filter(|s| valid_sha(s))
}

fn target(repo: &str, base: &str) -> Result<(), String> {
    if repo.eq_ignore_ascii_case(BRADOS) && (repo != BRADOS || base != INTEGRATION) {
        return Err("BradOS issue base must be integration".into());
    }
    if repo.split('/').count() != 2
        || !repo.split('/').all(valid_component)
        || !base.split('/').all(valid_component)
    {
        return Err("expected owner/repository and a branch name".into());
    }
    Ok(())
}

/// Recheck the original decision against a fresh provider view before the
/// optional executor's one permitted send. The poller itself remains read-only.
pub(super) fn revalidate(
    repo: &str,
    base: &str,
    policy: &Policy,
    state: &Snapshot,
    effect: &Effect,
    fetch: impl FnMut(&str) -> Option<Value>,
) -> Result<(), String> {
    target(repo, base)?;
    policy.validate()?;
    let Effect::Merge {
        issue,
        head,
        base: expected,
        pr,
    } = effect
    else {
        return Err("expected a merge operation".into());
    };
    let i = state.issues.get(issue).ok_or("unknown merge issue")?;
    if state.project != policy.project
        || state.paused.contains(issue)
        || !state.recovering.is_empty()
        || !state.pending.values().any(|e| e == effect)
        || i.phase != Phase::Merging
        || i.pr.as_ref() != Some(pr)
        || !pr
            .parse::<u64>()
            .is_ok_and(|n| n > 0 && n.to_string() == *pr)
        || i.digest != super::hash(&i.intent)
        || !valid_sha(expected)
    {
        return Err("merge authority changed".into());
    }
    let mut api = Api { repo, base, fetch };
    match api.gate_using(
        policy,
        state,
        *issue,
        head,
        Some(expected),
        stale::confirmed,
    ) {
        Some(Receipt::Evidence {
            acceptance,
            protected: true,
            ..
        }) if i.intent.criteria.is_subset(&acceptance) => Ok(()),
        _ => Err("merge evidence unavailable or changed".into()),
    }
}

fn inspect(
    repo: &str,
    base: &str,
    policy: &Policy,
    state: &Snapshot,
    effect: &Effect,
    fetch: impl FnMut(&str) -> Option<Value>,
) -> Result<Option<Receipt>, String> {
    target(repo, base)?;
    if !state.pending.values().any(|e| e == effect) {
        return Ok(None);
    }
    Ok(Api { repo, base, fetch }.observe(policy, state, effect))
}

pub(super) const WORKER_QA: &str = "Worker QA v1";

// This exact diagnostic is part of the durable recovery protocol.
pub(super) fn intermediate_parent(sha: &str, actual: &str, parent: &str) -> String {
    format!("Published {sha} on intermediate parent {actual}, expected {parent}. Preserve both refs. Reconcile the intervening history before publishing again.")
}

fn qa_record(commit: &Value) -> Option<()> {
    let tree = oid(&commit["tree"]["sha"])?;
    let message = commit["message"].as_str()?;
    for key in ["QA-Tree: ", "QA-Tests: ", "QA-Review: ", "QA-UI: "] {
        let mut values = message.lines().filter_map(|line| line.strip_prefix(key));
        let value = values.next()?.trim();
        if values.next().is_some()
            || value.is_empty()
            || (key == "QA-Tree: " && value != tree)
            || value == "N/A"
        {
            return None;
        }
    }
    Some(())
}

pub(super) fn current_base(head: &str, fetch: impl FnMut(&str) -> Option<Value>) -> Option<bool> {
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch,
    };
    let tip = api.tip(INTEGRATION)?;
    match api.relation(&tip, head)? {
        "ahead" => Some(true),
        // GitHub determines actual conflicts on the PR. A branch that
        // diverged from a newer tip needs no synthetic merge commit.
        "diverged" => {
            let protection = api.read("branches/integration/protection")?;
            Some(!protection["required_status_checks"]["strict"].as_bool()?)
        }
        _ => None,
    }
}

/// Some(true) permits a single create. Any ambiguous history fences the claim.
pub(super) fn pr_needed(
    issue: u64,
    head: &str,
    known: Option<&str>,
    fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<bool> {
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch,
    };
    if api.tip(&format!("factory/issue-{issue}"))? != head {
        return None;
    }
    let list = api.read(&format!(
        "pulls?state=all&head=carterbs%3Afactory%2Fissue-{issue}&per_page=2"
    ))?;
    match api.current_rows(issue, head, list)?.as_slice() {
        [] if known.is_none() => Some(true),
        [row] => {
            let id = row["number"].as_u64()?.to_string();
            if known.is_some_and(|k| k != id) {
                return None;
            }
            let pr = api.pr(issue, head, Some(&id))?;
            (pr["state"] == "open" && pr["merged"] == false).then_some(false)
        }
        _ => None,
    }
}

// A recovery reader cannot authorize a write. Re-read the original
// task ref and registered issue/PR before allowing any continuation.
pub(super) fn resume_base(
    id: u64,
    i: &super::Issue,
    prior: u64,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<String> {
    if recovery_refs(id, i, prior, false, &mut fetch) {
        Some(i.head.clone())
    } else if i.pr.is_none() {
        private_base(id, &i.head, fetch)
    } else {
        None
    }
}

pub(super) fn recovery_refs(
    id: u64,
    i: &super::Issue,
    prior: u64,
    published: bool,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> bool {
    let branch = format!("factory/task-{id}-{prior}");
    let Some(refs) = fetch(&format!("repos/{BRADOS}/git/matching-refs/heads/{branch}")) else {
        return false;
    };
    let Some(rows) = refs.as_array() else {
        return false;
    };
    let matches = rows
        .iter()
        .filter(|row| row["ref"] == format!("refs/heads/{branch}"))
        .collect::<Vec<_>>();
    if published {
        let [row] = matches.as_slice() else {
            return false;
        };
        let Some(sha) = oid(&row["object"]["sha"]) else {
            return false;
        };
        let mut api = Api {
            repo: BRADOS,
            base: INTEGRATION,
            fetch: &mut fetch,
        };
        row["object"]["type"] == "commit"
            && api.parents(sha) == Some(vec![i.head.clone()])
            && api
                .read(&format!("git/commits/{sha}"))
                .is_some_and(|v| v["sha"] == sha && qa_record(&v).is_some())
            && pr_needed(id, sha, i.pr.as_deref(), fetch) == Some(i.pr.is_none())
    } else {
        rows.is_empty()
            && pr_needed(id, &i.head, i.pr.as_deref(), &mut fetch) == Some(i.pr.is_none())
    }
}

struct Api<'a, F> {
    repo: &'a str,
    base: &'a str,
    fetch: F,
}
impl<F: FnMut(&str) -> Option<Value>> Api<'_, F> {
    fn read(&mut self, path: &str) -> Option<Value> {
        (self.fetch)(&format!("repos/{}/{path}", self.repo))
    }
    fn tip(&mut self, name: &str) -> Option<String> {
        let reference = self.read(&format!("git/ref/heads/{name}"))?;
        if reference["ref"] != format!("refs/heads/{name}")
            || reference["object"]["type"] != "commit"
        {
            return None;
        }
        Some(oid(&reference["object"]["sha"])?.into())
    }
    fn parents(&mut self, sha: &str) -> Option<Vec<String>> {
        if !valid_sha(sha) {
            return None;
        }
        let commit = self.read(&format!("git/commits/{sha}"))?;
        if commit["sha"] != sha {
            return None;
        }
        commit["parents"]
            .as_array()?
            .iter()
            .map(|v| Some(oid(&v["sha"])?.into()))
            .collect()
    }
    fn relation(&mut self, from: &str, to: &str) -> Option<&'static str> {
        if !valid_sha(from) || !valid_sha(to) {
            return None;
        }
        if from == to {
            return Some("identical");
        }
        let comparison = self.read(&format!("compare/{from}...{to}"))?;
        match comparison["status"].as_str()? {
            "ahead" if comparison["merge_base_commit"]["sha"] == from => Some("ahead"),
            "behind" if comparison["merge_base_commit"]["sha"] == to => Some("behind"),
            "diverged" if oid(&comparison["merge_base_commit"]["sha"]).is_some() => {
                Some("diverged")
            }
            _ => None,
        }
    }
    fn contains(&mut self, tip: &str, commit: &str) -> bool {
        matches!(self.relation(commit, tip), Some("ahead" | "identical"))
    }
    // A resolved proposal retains the exact second parent that the worker
    // tested. Only the protected base may move forward. The PR gate still
    // checks the resulting issue tip, mergeability and each required check.
    fn proposal_base(&mut self, required: &Value, assigned: &str, current: &str) -> bool {
        assigned == current || (required["strict"] == false && self.contains(current, assigned))
    }
    fn pr(&mut self, issue: u64, head: &str, known: Option<&str>) -> Option<Value> {
        let number = if let Some(id) = known {
            id.parse::<u64>().ok()?
        } else {
            let owner = self.repo.split_once('/')?.0;
            let list = self.read(&format!(
                "pulls?state=all&head={owner}%3Afactory%2Fissue-{issue}&per_page=2"
            ))?;
            let rows = self.current_rows(issue, head, list)?;
            let [row] = rows.as_slice() else {
                return None;
            };
            row["number"].as_u64()?
        };
        let pr = self.tracked_pr(issue, number)?;
        (pr["head"]["sha"] == head && valid_sha(head)).then_some(pr)
    }

    fn tracked_pr(&mut self, issue: u64, number: u64) -> Option<Value> {
        let branch = format!("factory/issue-{issue}");
        let pr = self.read(&format!("pulls/{number}"))?;
        (number != 0
            && pr["number"] == number
            && pr["head"]["repo"]["full_name"] == self.repo
            && pr["head"]["ref"] == branch
            && pr["base"]["repo"]["full_name"] == self.repo
            && pr["base"]["ref"] == self.base)
            .then_some(pr)
    }

    // Only classic protection with an explicit GitHub App for each
    // required check is supported. A similarly named untrusted check cannot
    // stand in for the protected context. Ambiguous pagination fails closed.
    fn checks(
        &mut self,
        head: &str,
        policy_checks: &BTreeSet<String>,
        requires_non_strict: Option<&str>,
    ) -> Option<Result<BTreeSet<String>, String>> {
        let branch = self.base.replace('/', "%2F");
        let protection = if self.repo == BRADOS {
            if self.base != INTEGRATION {
                return None;
            }
            protection::integration(&mut self.fetch)?
        } else {
            self.read(&format!("branches/{branch}/protection"))?
        };
        let required = &protection["required_status_checks"];
        let strict = required["strict"].as_bool()?;
        if (!strict && (self.repo != BRADOS || self.base != INTEGRATION))
            || protection["enforce_admins"]["enabled"] != true
        {
            return None;
        }
        if let Some(base) = requires_non_strict.filter(|_| strict) {
            return Some(Err(format!(
                "issue branch needs update against base {base}"
            )));
        }
        let results = self.read(&format!(
            "commits/{head}/check-runs?filter=latest&per_page=100"
        ))?;
        let checks = results["check_runs"].as_array()?;
        if results["total_count"].as_u64()? != checks.len() as u64 {
            return None;
        }
        let mut names = BTreeSet::new();
        for req in required["checks"].as_array()? {
            let name = req["context"].as_str()?;
            let app = req["app_id"].as_u64()?;
            let mut matching = checks
                .iter()
                .filter(|r| r["name"] == name && r["app"]["id"] == app);
            let run = matching.next()?;
            if app == 0
                || matching.next().is_some()
                || run["head_sha"] != head
                || run["status"] != "completed"
            {
                return None;
            }
            match run["conclusion"].as_str()? {
                "success" => {}
                "failure" | "timed_out" | "action_required" => {
                    return Some(Err(format!("required check failed: {name} on {head}")))
                }
                _ => return None,
            }
            names.insert(name.to_owned());
        }
        (!policy_checks.is_empty() && policy_checks.is_subset(&names)).then_some(Ok(names))
    }

    fn gate(
        &mut self,
        policy: &Policy,
        state: &Snapshot,
        issue: u64,
        head: &str,
    ) -> Option<Receipt> {
        self.gate_using(policy, state, issue, head, None, stale::confirmed)
    }
    fn gate_using(
        &mut self,
        policy: &Policy,
        state: &Snapshot,
        issue: u64,
        head: &str,
        claimed_base: Option<&str>,
        confirm: impl FnOnce(&str, &str, &BTreeSet<String>) -> bool,
    ) -> Option<Receipt> {
        let i = state.issues.get(&issue)?;
        if i.head != head || i.policy_digest != super::hash(policy) {
            return None;
        }
        let pr = self.pr(issue, head, Some(i.pr.as_deref()?))?;
        if pr["state"] == "closed" && pr["merged"] == false {
            return Some(Receipt::PrClosed);
        }
        let reported = oid(&pr["base"]["sha"])?;
        if pr["state"] != "open"
            || pr["draft"] != false
            || pr["merged"] != false
            || self.tip(&format!("factory/issue-{issue}"))? != head
        {
            return None;
        }
        // GitHub can report the base at the last PR comparison. Read the
        // authoritative ref, prove any advance, and re-read it after checks.
        let base = self.tip(self.base)?;
        let integration = self.repo == BRADOS && self.base == INTEGRATION;
        if reported != base && (!integration || !self.contains(&base, reported)) {
            return None;
        }
        let diverged = match self.relation(&base, head)? {
            "diverged" => Some(base.as_str()),
            "ahead" => None,
            "behind" => {
                return Some(Receipt::Failed(format!(
                    "issue branch needs update against base {base}"
                )))
            }
            _ => return None,
        };
        // GitHub cannot schedule pull_request checks on an unmergeable
        // candidate. Report a confirmed conflict even if no checks exist.
        if diverged.is_some() && integration {
            if pr["mergeable_state"] == "dirty" && pr["mergeable"] == false {
                let history = self.read(&format!("compare/{base}...{head}"))?;
                if reported != base {
                    // A stale PR flag is only a hint. Require an independently
                    // reconstructed conflict on the current immutable pair.
                    let owner = conflict_scope(i, &history).ok()?;
                    if !gate_conflict(policy, state, issue, i, &base, &history)
                        .starts_with("Conflict proposal v1\n")
                    {
                        return None;
                    }
                    if i.phase != Phase::Candidate
                        || owner.spec.contract.is_some()
                        || state.paused.contains(&issue)
                        || !state.recovering.is_empty()
                        || protection::integration(&mut self.fetch).is_none()
                        || !confirm(head, &base, &owner.spec.paths)
                    {
                        return None;
                    }
                    let fresh = self.pr(issue, head, Some(i.pr.as_deref()?))?;
                    if fresh["state"] != "open"
                        || fresh["draft"] != false
                        || fresh["merged"] != false
                        || fresh["mergeable"] != false
                        || fresh["mergeable_state"] != "dirty"
                        || !self.contains(&base, oid(&fresh["base"]["sha"])?)
                    {
                        return None;
                    }
                }
                let reason = gate_conflict(policy, state, issue, i, &base, &history);
                return (self.tip(self.base)? == base
                    && self.tip(&format!("factory/issue-{issue}"))? == head)
                    .then_some(Receipt::Failed(reason));
            }
            if pr["mergeable"] != true || super::service::recovery_route("clean_advance") != "gate"
            {
                return None;
            }
        }
        // A merge claim pins the original protected base. If it advanced
        // since the gate, require GitHub's clean result on this exact pair,
        // non-strict integration protection and a verified fast-forward.
        let advanced = claimed_base.filter(|expected| *expected != base);
        if let Some(expected) = advanced {
            if !integration
                || pr["mergeable"] != true
                || (expected != reported && !self.contains(&base, expected))
            {
                return None;
            }
            // When PR.base lags, bind the clean result to GitHub's test
            // merge. Older merge trees cannot authorize this send.
            if reported != base
                && self.parents(oid(&pr["merge_commit_sha"])?)? != [base.as_str(), head]
            {
                return None;
            }
        }
        let checks = self.checks(
            head,
            &policy.checks,
            diverged.or(advanced.map(|_| base.as_str())),
        )?;
        if (advanced.is_some() && self.tip(&format!("factory/issue-{issue}"))? != head)
            || self.tip(self.base)? != base
        {
            return None;
        }
        let checks = match checks {
            Err(reason) => return Some(Receipt::Failed(reason)),
            Ok(checks) if pr["mergeable_state"] == "clean" => checks,
            _ => return None,
        };
        let mut verified_tasks = BTreeMap::new();
        for (k, t) in &i.tasks {
            let Status::Satisfied(run) = t.status else {
                return None;
            };
            verified_tasks.insert(k.clone(), run);
        }
        let Some(acceptance) = state.accepted_criteria(issue) else {
            return Some(Receipt::Failed(
                "incomplete or obsolete task evidence".into(),
            ));
        };
        Some(Receipt::Evidence {
            base: base.into(),
            checks,
            acceptance,
            protected: true,
            verified_tasks,
        })
    }
    fn observe(&mut self, policy: &Policy, state: &Snapshot, effect: &Effect) -> Option<Receipt> {
        match effect {
            Effect::Check { run, parent } => {
                let r = state.runs.get(run)?;
                let issue = state.issues.get(&r.issue)?;
                let task = issue.tasks.get(&r.key)?;
                if task.status != Status::Checking(*run)
                    || r.stopped.is_none()
                    || r.revision != issue.revision
                {
                    return None;
                }
                // The reducer consumes a stale check by scheduling a fresh check
                // without ever accepting the obsolete result.
                if parent != &issue.head {
                    return Some(Receipt::Failed("obsolete check parent".into()));
                }
                if task.spec.contract.is_some() && task.spec.kind != Kind::Integration {
                    if state.writing(r.issue) {
                        return None;
                    }
                    if task.spec.kind == Kind::Code {
                        return self.candidate(policy, state, *run, parent, None);
                    }
                    if state.checked_proof(*run).is_none_or(|p| &p.head != parent) {
                        return Some(Receipt::Failed(super::STALE_PROOF.into()));
                    }
                }
                let candidate = match task.spec.kind {
                    Kind::Code => {
                        let branch = format!("factory/task-{}-{run}", r.issue);
                        let sha = self.tip(&branch).or_else(|| {
                            // A resumed worker can verify a commit already published by its
                            // stopped predecessor. Require explicit absence and matching refs.
                            if state.recheck_parent(r.parent)
                                || super::service::backlog::base(state, r.parent).is_some()
                            {
                                return None;
                            }
                            let prior = r.parent?;
                            let old = state.runs.get(&prior)?;
                            if old.issue != r.issue
                                || old.key != r.key
                                || old.revision != r.revision
                                || old.stopped.is_none()
                                || old.quarantine.is_some()
                                || self
                                    .read(&format!("git/matching-refs/heads/{branch}"))?
                                    .as_array()?
                                    .iter()
                                    .any(|v| v["ref"] == format!("refs/heads/{branch}"))
                            {
                                return None;
                            }
                            let original =
                                self.tip(&format!("factory/task-{}-{prior}", r.issue))?;
                            (self.tip(&format!("factory/issue-{}", r.issue))? == original)
                                .then_some(original)
                        })?;
                        if (task.spec.rationale == WORKER_QA
                            || task.spec.evidence.contains("DOT: MAC_QA")
                            || super::service::refill::required(state, r.parent)
                            || state.recheck_parent(r.parent)
                            || r.parent
                                .and_then(|n| state.feedback.get(&n))
                                .is_some_and(|f| {
                                    f.starts_with("Fresh VM retry of required check failed: ")
                                }))
                            && state.project == "brados-live"
                        {
                            let commit = self.read(&format!("git/commits/{sha}"))?;
                            if commit["sha"] != sha {
                                return None;
                            }
                            if qa_record(&commit).is_none() {
                                return Some(Receipt::Failed(
                                    "missing worker QA evidence for published tree".into(),
                                ));
                            }
                        }
                        let parents = self.parents(&sha)?;
                        let [actual] = parents.as_slice() else {
                            return None;
                        };
                        if (parent != actual
                            || super::service::backlog::base(state, r.parent).is_some())
                            && !self.first_publication(state, *run, parent, actual, &sha)
                        {
                            // A prior worker's publication might not have been
                            // observed yet. Wait until the local tip catches up.
                            return match self.relation(actual, parent)? {
                                "ahead" | "diverged" => Some(Receipt::Failed(
                                    "stale task parent; rebuild on current issue head".into(),
                                )),
                                // Both writes are observable. A stopped writer whose parent
                                // skipped journal history cannot be fixed by polling the
                                // same task ref. Re-enter bounded repair without adopting it.
                                "behind"
                                    if self.tip(&format!("factory/issue-{}", r.issue)).as_ref()
                                        == Some(&sha)
                                        && !issue.tasks.values().any(|other| {
                                            matches!(other.status,
                                        Status::Checking(n) | Status::Integrating(n) if n != *run)
                                        }) =>
                                {
                                    Some(Receipt::Failed(intermediate_parent(&sha, actual, parent)))
                                }
                                _ => None,
                            };
                        }
                        Some(sha)
                    }
                    Kind::Integration => {
                        let pr = self.pr(r.issue, parent, issue.pr.as_deref())?;
                        if pr["state"] == "closed" && pr["merged"] == false {
                            return Some(Receipt::Failed("reopen the existing PR".into()));
                        }
                        if pr["state"] != "open" || pr["merged"] != false {
                            return None;
                        }
                        None
                    }
                    Kind::Check | Kind::Review => None,
                    Kind::Planning => return None,
                };
                Some(Receipt::Verified { candidate })
            }
            Effect::Publish {
                run,
                parent,
                candidate,
            } => {
                let r = state.runs.get(run)?;
                let issue = state.issues.get(&r.issue)?;
                if issue.tasks.get(&r.key)?.status != Status::Integrating(*run) {
                    return None;
                }
                if issue.tasks.get(&r.key)?.spec.contract.is_some() {
                    return self.candidate(policy, state, *run, parent, Some(candidate));
                }
                let parents = self.parents(candidate)?;
                let [actual] = parents.as_slice() else {
                    return None;
                };
                if (actual != parent || super::service::backlog::base(state, r.parent).is_some())
                    && !self.first_publication(state, *run, parent, actual, candidate)
                {
                    return None;
                }
                let tip = self.tip(&format!("factory/issue-{}", r.issue))?;
                if &tip == parent {
                    return None;
                }
                match self.relation(candidate, &tip)? {
                    "ahead" | "identical" if &issue.head == parent => {
                        self.publication(policy, state, *run, candidate)
                    }
                    "diverged" if self.contains(&tip, parent) => Some(Receipt::LostRace),
                    _ => None,
                }
            }
            Effect::Pr { issue, head } => {
                let pr = self.pr(*issue, head, None)?;
                if pr["state"] == "closed" && pr["merged"] == false {
                    return Some(Receipt::PrClosed);
                }
                (pr["state"] == "open" && pr["merged"] == false)
                    .then(|| Receipt::PullRequest(pr["number"].to_string()))
            }
            Effect::Gate { issue, head } if state.issues.get(issue)?.phase == Phase::Candidate => {
                self.gate(policy, state, *issue, head)
            }
            Effect::Merge {
                issue,
                head,
                base,
                pr,
            } => {
                let record = self.pr(*issue, head, Some(pr))?;
                if record["state"] == "closed" && record["merged"] == false {
                    return Some(Receipt::PrClosed);
                }
                if record["merged"] == false && record["state"] == "open" {
                    let reported = oid(&record["base"]["sha"])?;
                    let current = self.tip(self.base)?;
                    return (&current != base
                        && (current == reported
                            || (self.repo == BRADOS
                                && self.base == INTEGRATION
                                && self.contains(&current, reported)
                                && self.contains(&current, base))))
                    .then_some(Receipt::BaseChanged);
                }
                if record["merged"] != true || record["state"] != "closed" {
                    return None;
                }
                let sha = oid(&record["merge_commit_sha"])?;
                let parents = self.parents(sha)?;
                match parents.as_slice() {
                    [first] if first == base => {}
                    [first, second]
                        if second == head
                            && (first == base
                                || (self.repo == BRADOS
                                    && self.base == INTEGRATION
                                    && self.contains(first, base))) => {}
                    _ => return None,
                }
                let main = self.tip(self.base)?;
                self.contains(&main, sha)
                    .then(|| Receipt::Merged(sha.into()))
            }
            _ => None,
        }
    }
}

pub(super) fn reconciliation_refs(
    r: &super::reconcile::Request,
    checks: &BTreeSet<String>,
    fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<(String, String)> {
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch,
    };
    let protection = protection::integration(&mut api.fetch)?;
    let required = &protection["required_status_checks"];
    let contexts = required["checks"]
        .as_array()?
        .iter()
        .map(|v| (v["app_id"].as_u64()? > 0).then_some(v["context"].as_str()?.to_owned()))
        .collect::<Option<BTreeSet<_>>>()?;
    if r.delivery_ref != super::reconcile::DELIVERY_REF
        || checks.is_empty()
        || !checks.is_subset(&contexts)
    {
        return None;
    }
    if let Some(a) = &r.resolution {
        proposal_refs(r, a, &mut api)?;
    }
    let head = api.tip(&format!("factory/issue-{}", r.issue))?;
    let base = api.tip(INTEGRATION)?;
    if r.resolution.is_some() && !api.proposal_base(required, &r.base, &base) {
        return None;
    }
    let list = api.read(&format!(
        "pulls?state=all&head=carterbs%3Afactory%2Fissue-{}&per_page=2",
        r.issue
    ))?;
    let rows = if r.resolution.is_some() || r.pr.is_some() {
        api.current_rows(r.issue, &head, list)?
    } else {
        list.as_array()?.clone()
    };
    match (rows.as_slice(), r.pr.as_deref()) {
        ([], None) => {}
        ([row], Some(id)) if row["number"].as_u64()?.to_string() == id => {
            let pr = api.pr(r.issue, &head, Some(id))?;
            // A behind PR can report the base it was last compared against.
            // Only the protected ref authorizes the refresh. The PR snapshot
            // must still be on that ref's history. Gate checks stay strict.
            let reported = oid(&pr["base"]["sha"])?;
            if pr["state"] != "open"
                || pr["merged"] != false
                || (reported != base
                    && (api.relation(reported, &base)? != "ahead" || api.tip(INTEGRATION)? != base))
            {
                return None;
            }
        }
        _ => return None,
    }
    if let Some(a) = &r.revision_carry {
        let branch = format!("factory/task-{}-{}", r.issue, a.run);
        if r.pr.is_none()
            || api.tip(&format!("factory/task-{}-{}", r.issue, a.published_run))? != a.published
            || !api
                .read(&format!("git/matching-refs/heads/{branch}"))?
                .as_array()?
                .is_empty()
            || api.parents(&a.published)? != [r.head.as_str()]
        {
            return None;
        }
    }
    if let Some(a) = &r.recheck {
        if api.tip(&format!("factory/task-{}-{}", r.issue, a.published_run))? != a.published
            || api.parents(&a.published)? != [a.parent(r)]
        {
            return None;
        }
        if let Some(review) = &a.published_conflict {
            let commit = api.read(&format!("git/commits/{}", a.published))?;
            if commit["sha"] != a.published
                || commit["tree"]["sha"] != review.published_tree
                || (head != r.candidate && base != r.base)
                || commit["message"].as_str().is_none()
                || qa_record(&commit).is_some()
            {
                return None;
            }
        } else {
            // Require a positive empty response, not an ambiguous failed lookup.
            let branch = format!("factory/task-{}-{}", r.issue, a.run);
            if !api
                .read(&format!("git/matching-refs/heads/{branch}"))?
                .as_array()?
                .is_empty()
            {
                return None;
            }
        }
        if let Some(c) = &a.correction {
            let commit = api.read(&format!("git/commits/{}", a.published))?;
            if commit["sha"] != a.published
                || commit["tree"]["sha"] != c.published_tree
                || base != r.base
            {
                return None;
            }
            qa_record(&commit)?;
        }
    }
    if let Some(a) = &r.adoption {
        if r.pr.is_some()
            || head != r.candidate
            || base != r.base
            || api.tip(&format!("factory/task-{}-{}", r.issue, a.publisher()))? != head
            || (a.submitted.is_some()
                && !api
                    .read(&format!(
                        "git/matching-refs/heads/factory/task-{}-{}",
                        r.issue, a.run
                    ))?
                    .as_array()?
                    .is_empty())
        {
            return None;
        }
    }
    if head == r.candidate {
        let commit = api.read(&format!("git/commits/{head}"))?;
        if commit["sha"] != head
            || commit["tree"]["sha"] != r.tree
            || api.parents(&head)?
                != if let Some(a) = &r.adoption {
                    if a.submitted.is_some() {
                        qa_record(&commit)?;
                    }
                    vec![a.parent(r)]
                } else {
                    vec![r.publication_parent(), r.base.as_str()]
                }
        {
            return None;
        }
    }
    Some((head, base))
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use crate::factory::{fixtures::*, *};
    use serde_json::json;

    pub(in crate::factory) fn sha(c: char) -> String {
        c.to_string().repeat(40)
    }
    fn step(state: &Snapshot, command: crate::factory::Command) -> Snapshot {
        decide(
            state,
            &Envelope {
                command,
                actor: Actor::Provider,
                ..agree(1)
            },
            &policy(),
        )
        .unwrap()
        .state
    }
    pub(in crate::factory) fn check() -> Snapshot {
        let mut input = agree(1);
        if let crate::factory::Command::Agree { head, .. } = &mut input.command {
            *head = sha('a')
        }
        let s = decide(&Snapshot::default(), &input, &policy())
            .unwrap()
            .state;
        let s = step(
            &s,
            crate::factory::Command::Observe {
                run: 1,
                report: Report::Plan(plan()),
            },
        );
        step(
            &s,
            crate::factory::Command::Observe {
                run: 2,
                report: Report::Submitted,
            },
        )
    }
    fn only(s: &Snapshot) -> &Effect {
        assert_eq!(s.pending.len(), 1);
        s.pending.values().next().unwrap()
    }
    pub(in crate::factory) fn api(path: &str) -> Option<Value> {
        let path = path.strip_prefix("repos/org/name/").unwrap();
        Some(match path {
            "git/ref/heads/factory/task-1-2" => {
                json!({"ref":"refs/heads/factory/task-1-2","object":{"type":"commit","sha":sha('b')}})
            }
            "git/ref/heads/factory/issue-1" => {
                json!({"ref":"refs/heads/factory/issue-1","object":{"type":"commit","sha":sha('b')}})
            }
            "git/ref/heads/main" => {
                json!({"ref":"refs/heads/main","object":{"type":"commit","sha":sha('a')}})
            }
            "pulls/7" => {
                json!({"number":7,"state":"open","draft":false,"merged":false,"mergeable_state":"clean",
                "head":{"sha":sha('b'),"ref":"factory/issue-1","repo":{"full_name":"org/name"}},
                "base":{"sha":sha('a'),"ref":"main","repo":{"full_name":"org/name"}}})
            }
            "branches/main/protection" => {
                json!({"enforce_admins":{"enabled":true},"required_status_checks":{"strict":true,"checks":[{"context":"ci","app_id":123}]}})
            }
            p if p.starts_with("pulls?") => json!([{"number":7}]),
            p if p == format!("git/commits/{}", sha('b')) => {
                json!({"sha":sha('b'),"parents":[{"sha":sha('a')}]})
            }
            p if p.starts_with(&format!("commits/{}/check-runs?", sha('b'))) => {
                json!({"total_count":1,"check_runs":[{"name":"ci","app":{"id":123},"head_sha":sha('b'),"status":"completed","conclusion":"success"}]})
            }
            p if p == format!("compare/{}...{}", sha('a'), sha('b')) => {
                json!({"status":"ahead","merge_base_commit":{"sha":sha('a')}})
            }
            _ => return None,
        })
    }
    fn observe(s: &Snapshot, f: impl FnMut(&str) -> Option<Value>) -> Option<Receipt> {
        inspect("org/name", "main", &policy(), s, only(s), f).unwrap()
    }

    pub(in crate::factory) fn attach_proof(s: &mut Snapshot) {
        let spec = &mut s
            .issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("a")
            .unwrap()
            .spec;
        spec.contract = Some(TaskContract {
            inputs: BTreeSet::new(),
            output: OutputKind::Change,
            delivery: Destination::Integration,
        });
        s.assigned_sources.insert(2, sha('a'));
        s.proofs.insert(
            2,
            TaskProof {
                head: sha('a'),
                tree: Some(sha('c')),
                observations: BTreeMap::from([(
                    "inclusive".into(),
                    "Verified both endpoints".into(),
                )]),
            },
        );
    }

    #[test]
    fn contracted_candidate_requires_both_git_tree_and_native_proof() {
        let mut s = check();
        attach_proof(&mut s);
        let candidate = |tree: char| {
            move |path: &str| {
                if path.ends_with(&format!("commits/{}?per_page=100", sha('b'))) {
                    return Some(
                        json!({"sha":sha('b'),"files":[{"filename":"src/app.rs","status":"modified"}]}),
                    );
                }
                let mut value = api(path)?;
                if path.contains("git/commits/") {
                    value["tree"] = json!({"sha":sha(tree)});
                }
                Some(value)
            }
        };
        assert!(matches!(
            observe(&s, candidate('c')),
            Some(Receipt::Verified { .. })
        ));
        assert!(matches!(
            observe(&s, candidate('d')),
            Some(Receipt::Failed(_))
        ));
        let mut native = s.clone();
        native
            .issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("a")
            .unwrap()
            .spec
            .rationale = WORKER_QA.into();
        assert!(matches!(
            observe(&native, candidate('c')),
            Some(Receipt::Failed(_))
        ));
        s.proofs.clear();
        assert!(matches!(
            observe(&s, candidate('c')),
            Some(Receipt::Failed(_))
        ));
    }

    #[test]
    fn stale_reader_receipt_rechecks_instead_of_spinning() {
        let mut s = check();
        attach_proof(&mut s);
        s.issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("a")
            .unwrap()
            .spec
            .kind = Kind::Check;
        s.proofs.get_mut(&2).unwrap().tree = None;
        assert_eq!(
            observe(&s, api),
            Some(Receipt::Verified { candidate: None })
        );
        s.proofs.get_mut(&2).unwrap().head = sha('c');
        s.assigned_sources.insert(2, sha('c'));
        assert_eq!(observe(&s, api), Some(Receipt::Failed(STALE_PROOF.into())));
    }

    #[test]
    fn gate_uses_observed_criteria_and_rejects_incomplete_receipts() {
        let mut s = gate();
        attach_proof(&mut s);
        assert!(
            matches!(observe(&s, api), Some(Receipt::Evidence{ acceptance, .. })
            if acceptance == intent().criteria)
        );
        s.proofs.get_mut(&2).unwrap().observations.clear();
        assert!(matches!(observe(&s, api), Some(Receipt::Failed(_))));
    }
    #[test]
    fn check_faults_are_sanitized_and_absence_needs_independent_evidence() {
        for (status, expected) in [
            ("401", GH_AUTH),
            ("403", GH_DENIED),
            ("403\r\nX-RateLimit-Remaining: 0", GH_RATE),
            ("404", GH_HIDDEN),
            ("408", GH_TIMEOUT),
            ("429", GH_RATE),
            ("503", GH_DOWN),
            ("302", "unexpected GitHub status"),
        ] {
            assert_eq!(
                decode(
                    false,
                    format!("HTTP/2.0 {status}\r\n\r\nprivate").as_bytes()
                ),
                Err(expected)
            );
        }
        assert_eq!(decode(true, b"HTTP/2.0 200 OK\r\n\r\n[]"), Ok(json!([])));
        assert!(decode(false, b"private").is_err());
        let s = check();
        let poll = |control: Result<Value, &'static str>, matches: Result<Value, &'static str>| {
            poll_with("org/name", "main", &policy(), &s, only(&s), |path| {
                if path.contains("issue-") {
                    control.clone()
                } else if path.contains("matching-refs") {
                    matches.clone()
                } else {
                    Err(GH_HIDDEN)
                }
            })
        };
        let visible = Ok(
            json!({"ref":"refs/heads/factory/issue-1","object":{"type":"commit","sha":sha('a')}}),
        );
        assert_eq!(poll(visible.clone(), Ok(json!([]))), Err(GH_MISSING.into()));
        assert_eq!(
            poll(visible.clone(), Ok(json!([{}]))),
            Err(GH_HIDDEN.into())
        );
        assert_eq!(poll(visible.clone(), Err(GH_DENIED)), Err(GH_DENIED.into()));
        assert_eq!(poll(Ok(json!({})), Ok(json!([]))), Err(GH_HIDDEN.into()));
        assert_eq!(poll(Err(GH_HIDDEN), Ok(json!([]))), Err(GH_HIDDEN.into()));
        assert_eq!(
            poll_with("org/name", "main", &policy(), &s, only(&s), |p| api(p)
                .ok_or(GH_DOWN)),
            Ok(Some(Receipt::Verified {
                candidate: Some(sha('b'))
            }))
        );
        let mut stale = s.clone();
        stale.pending.clear();
        assert_eq!(
            poll_with(
                "org/name",
                "main",
                &policy(),
                &stale,
                only(&s),
                |_| panic!()
            ),
            Ok(None)
        );
    }
    #[test]
    fn published_on_intermediate_parent_cannot_poll_forever() {
        let s = check();
        let read = |path: &str, matching: bool| {
            if path.ends_with(&format!("git/commits/{}", sha('b'))) {
                Some(json!({"sha":sha('b'),"parents":[{"sha":sha('c')}]}))
            } else if path.ends_with(&format!("compare/{}...{}", sha('c'), sha('a'))) {
                Some(json!({"status":"behind","merge_base_commit":{"sha":sha('a')}}))
            } else if !matching && path.contains("factory/issue-") {
                None
            } else {
                api(path)
            }
        };
        assert_eq!(observe(&s, |p| read(p, false)), None);
        assert!(
            matches!(observe(&s,|p|read(p,true)), Some(Receipt::Failed(message)) if message.contains("intermediate"))
        );
    }
    #[test]
    fn historical_handoff_needs_real_tree_evidence_at_publication() {
        let mut s = check();
        s.project = "brados-live".into();
        let key = s.runs[&2].key.clone();
        s.issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut(&key)
            .unwrap()
            .spec
            .evidence = "return DOT: MAC_QA with the exact tree".into();
        assert!(
            matches!(observe(&s,api),Some(Receipt::Failed(reason)) if reason.contains("worker QA"))
        );
    }
    #[test]
    fn live_code_checks_task_tree_before_accepting_candidate() {
        let mut s = check();
        s.project = "brados-live".into();
        let key = s.runs[&2].key.clone();
        s.issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut(&key)
            .unwrap()
            .spec
            .rationale = WORKER_QA.into();
        for (actual, tree) in [('b', 'c'), ('a', 'c'), ('b', 'd')] {
            let receipt = observe(&s, |path| {
                let mut v = api(path)?;
                if path.contains("git/commits/") {
                    v["sha"] = json!(sha(actual));
                    v["tree"] = json!({"sha":sha(tree)});
                    v["message"] = json!(format!(
                        "QA-Tree: {}\nQA-Tests: passed\nQA-Review: reviewed\nQA-UI: observed",
                        sha('c')
                    ));
                }
                Some(v)
            });
            if actual != 'b' {
                assert_eq!(receipt, None);
            } else if tree != 'c' {
                assert!(matches!(receipt, Some(Receipt::Failed(_))));
            } else {
                assert_eq!(
                    receipt,
                    Some(Receipt::Verified {
                        candidate: Some(sha('b'))
                    })
                );
            }
        }
    }

    #[test]
    fn resumed_submission_requires_matching_prior_and_issue_refs() {
        let mut s = check();
        let mut old = s.runs[&2].clone();
        old.phase = super::super::RunPhase::Stopped("blocked".into());
        s.runs.insert(1, old);
        s.runs.get_mut(&2).unwrap().parent = Some(1);
        let fixture = |path: &str| match path {
            "repos/org/name/git/ref/heads/factory/task-1-2" => None,
            "repos/org/name/git/matching-refs/heads/factory/task-1-2" => Some(json!([])),
            "repos/org/name/git/ref/heads/factory/task-1-1" => Some(
                json!({"ref":"refs/heads/factory/task-1-1","object":{"type":"commit","sha":sha('b')}}),
            ),
            _ => api(path),
        };
        assert_eq!(
            observe(&s, fixture),
            Some(Receipt::Verified {
                candidate: Some(sha('b'))
            })
        );
        assert_eq!(
            observe(&s, |p| if p.contains("issue-1") {
                None
            } else {
                fixture(p)
            }),
            None
        );
        s.runs.get_mut(&1).unwrap().revision += 1;
        assert_eq!(observe(&s, fixture), None);
    }
    fn advance(s: &Snapshot, result: Receipt) -> Snapshot {
        step(
            s,
            crate::factory::Command::Receipt {
                key: s.pending.keys().next().unwrap().clone(),
                result,
            },
        )
    }
    fn gate() -> Snapshot {
        let mut s = check();
        for expected in [
            Receipt::Verified {
                candidate: Some(sha('b')),
            },
            Receipt::Published(sha('b')),
            Receipt::PullRequest("7".into()),
        ] {
            assert_eq!(observe(&s, api), Some(expected.clone()));
            s = advance(&s, expected);
        }
        s
    }
    #[test]
    fn checks_and_protection_are_bound_to_expected_commits_and_app() {
        let s = gate();
        assert!(matches!(observe(&s, api), Some(Receipt::Evidence { .. })));
        for (field, bad) in [
            ("/required_status_checks/strict", json!(false)),
            ("/enforce_admins/enabled", json!(false)),
            ("/check_runs/0/head_sha", json!(sha('c'))),
            ("/check_runs/0/app/id", json!(55)),
            ("/total_count", json!(101)),
            ("/head/repo/full_name", json!("fork/name")),
            ("/head/sha", json!(sha('d'))),
            ("/base/sha", json!(sha('d'))),
            ("/draft", json!(true)),
        ] {
            assert!(
                observe(&s, |p| {
                    let mut v = api(p)?;
                    if let Some(slot) = v.pointer_mut(field) {
                        *slot = bad.clone();
                    }
                    Some(v)
                })
                .is_none(),
                "{field}"
            );
        }
    }
    fn merged(path: &str) -> Option<Value> {
        if path.ends_with("/pulls/7") {
            let mut pr = api(path)?;
            pr["merged"] = json!(true);
            pr["state"] = json!("closed");
            pr["merge_commit_sha"] = json!(sha('c'));
            Some(pr)
        } else if path.ends_with("git/ref/heads/main") {
            let mut branch = api(path)?;
            branch["object"]["sha"] = json!(sha('c'));
            Some(branch)
        } else if path.ends_with(&format!("git/commits/{}", sha('c'))) {
            Some(json!({"sha":sha('c'),"parents":[{"sha":sha('a')},{"sha":sha('b')}]}))
        } else {
            api(path)
        }
    }
    pub(in crate::factory) fn merging() -> Snapshot {
        let state = gate();
        advance(&state, observe(&state, api).unwrap())
    }

    #[test]
    fn merge_needs_matching_pr_parents_and_main_inclusion() {
        let s = gate();
        let s = advance(&s, observe(&s, api).unwrap());
        assert!(observe(&s, api).is_none());
        assert!(observe(&s, |p| if p.ends_with("/heads/main") {
            api(p)
        } else {
            merged(p)
        })
        .is_none());
        assert!(observe(&s, |p| {
            let mut v = merged(p)?;
            if v.get("parents").is_some() {
                v["parents"][0]["sha"] = json!(sha('e'));
            }
            Some(v)
        })
        .is_none());
        let receipt = observe(&s, merged).unwrap();
        assert_eq!(
            advance(&s, receipt).issues[&1].phase,
            Phase::Merged(sha('c'))
        );
    }
    #[test]
    fn missing_refs_wrong_parent_and_multiple_prs_never_advance() {
        let s = check();
        assert_eq!(observe(&s, |_| None), None);
        assert_eq!(
            observe(&s, |p| {
                let mut v = api(p)?;
                if v.get("parents").is_some() {
                    v["parents"][0]["sha"] = json!(sha('d'));
                }
                Some(v)
            }),
            None
        );
        let s = advance(&s, observe(&s, api).unwrap());
        let s = advance(&s, observe(&s, api).unwrap());
        assert!(observe(&s, |_| Some(json!([{"number":7},{"number":8}]))).is_none());
        for (repo, base) in [
            ("org/name?query", "main"),
            ("org/name", "../other"),
            ("org", "main"),
        ] {
            assert!(inspect(repo, base, &policy(), &s, only(&s), |_| panic!(
                "unexpected call"
            ))
            .is_err());
        }
    }

    #[test]
    fn explicit_failures_require_exact_pr_and_check_identity() {
        let s = gate();
        let closed = |p: &str| {
            let mut v = api(p)?;
            if p.ends_with("pulls/7") {
                v["state"] = json!("closed");
            }
            Some(v)
        };
        assert_eq!(observe(&s, closed), Some(Receipt::PrClosed));
        let failure = |p: &str| {
            let mut v = api(p)?;
            if p.ends_with("pulls/7") {
                v["mergeable_state"] = json!("blocked");
            }
            if v.get("check_runs").is_some() {
                v["check_runs"][0]["conclusion"] = json!("failure");
            }
            Some(v)
        };
        assert!(
            matches!(observe(&s,failure), Some(Receipt::Failed(reason)) if reason.contains("ci"))
        );
        assert!(observe(&s, |p| {
            let mut v = failure(p)?;
            if v.get("check_runs").is_some() {
                v["check_runs"][0]["head_sha"] = json!(sha('f'));
            }
            Some(v)
        })
        .is_none());
        assert!(matches!(observe(&s,|p|{
            if p.contains("/compare/"){return Some(json!({"status":"diverged","merge_base_commit":{"sha":sha('f')}}))}
            api(p)
        }),Some(Receipt::Failed(reason)) if reason.contains("base")));
        let merging = advance(&s, observe(&s, api).unwrap());
        assert_eq!(observe(&merging, closed), Some(Receipt::PrClosed));
        assert_eq!(
            observe(&merging, |p| {
                let mut v = api(p)?;
                if p.ends_with("pulls/7") {
                    v["base"]["sha"] = json!(sha('f'));
                }
                if p.ends_with("heads/main") {
                    v["object"]["sha"] = json!(sha('f'));
                }
                Some(v)
            }),
            Some(Receipt::BaseChanged)
        );
    }

    #[test]
    fn issue_tip_can_advance_past_a_publication_before_poll() {
        let s = check();
        let publishing = advance(&s, observe(&s, api).unwrap());
        for (status, expected) in [
            ("ahead", Some(Receipt::Published(sha('b')))),
            ("diverged", Some(Receipt::LostRace)),
            ("unknown", None),
        ] {
            assert_eq!(
                observe(&publishing, |p| {
                    if p.ends_with("heads/factory/issue-1"){
                    let mut v=api(p)?;
                    v["object"]["sha"]=json!(sha('c'));
                    Some(v)
                }else if p.ends_with(&format!("compare/{}...{}",sha('b'),sha('c'))){
                    Some(json!({"status":status,"merge_base_commit":{"sha":if status=="ahead"{sha('b')}else{sha('a')}}}))
                }else if p.ends_with(&format!("compare/{}...{}",sha('a'),sha('c'))){
                    Some(json!({"status":"ahead","merge_base_commit":{"sha":sha('a')}}))
                }else{None}
                .or_else(||api(p))
                }),
                expected
            );
        }
    }

    #[test]
    fn noncode_is_evidence_only_and_integration_needs_exact_pr() {
        for kind in [Kind::Check, Kind::Review, Kind::Integration] {
            let mut s = check();
            s.issues
                .get_mut(&1)
                .unwrap()
                .tasks
                .get_mut("a")
                .unwrap()
                .spec
                .kind = kind;
            if kind == Kind::Integration {
                assert_eq!(observe(&s, api), None);
                assert_eq!(
                    observe(&s, |p| {
                        let mut v = api(p)?;
                        if p.ends_with("pulls/7") {
                            v["head"]["sha"] = json!(sha('a'));
                        }
                        Some(v)
                    }),
                    Some(Receipt::Verified { candidate: None })
                );
            } else {
                assert_eq!(
                    poll("org/name", "main", &policy(), &s, only(&s)).unwrap(),
                    Some(Receipt::Verified { candidate: None })
                );
            }
        }
    }
}

#[cfg(test)]
#[test]
fn brados_delivery_requires_integration_even_for_matching_tips() {
    assert!(target(BRADOS, "main").is_err());
    assert!(target("CarterBS/brad-os", "main").is_err());
    assert!(target(BRADOS, "integration").is_ok());
}

#[cfg(test)]
pub(super) mod integration_delivery {
    use super::tests::{api, sha};
    use super::*;
    use crate::factory::{fixtures::*, *};
    use serde_json::json;

    #[test]
    fn evidence_and_refresh_are_bound_to_git_objects() {
        let mut commit = json!({"tree":{"sha":sha('b')},"message":format!("QA-Tree: {}\nQA-Tests: 4 passed\nQA-Review: fixed race\nQA-UI: observed save",sha('b'))});
        assert!(qa_record(&commit).is_some());
        commit["tree"]["sha"] = json!(sha('a'));
        assert!(qa_record(&commit).is_none());
        commit["message"] = json!(format!(
            "QA-Tree: {}\nQA-Tests: passed\nQA-Tests: failed",
            sha('a')
        ));
        assert!(qa_record(&commit).is_none());
        for (relation, expected) in [
            ("ahead", Some(true)),
            ("diverged", Some(false)),
            ("behind", None),
        ] {
            assert_eq!(
                current_base(&sha('b'), |p| if p.contains("compare/") {
                    Some(json!({"status":relation,"merge_base_commit":{"sha":sha('a')}}))
                } else {
                    fixture(p, INTEGRATION, false)
                }),
                expected
            );
        }
    }

    #[test]
    fn pr_creation_requires_unique_history_and_current_branch() {
        let read = |p: &str| fixture(p, INTEGRATION, false);
        let empty = |p: &str| {
            if p.contains("pulls?") {
                Some(json!([]))
            } else {
                read(p)
            }
        };
        assert_eq!(pr_needed(1, &sha('b'), None, empty), Some(true));
        assert_eq!(pr_needed(1, &sha('b'), Some("7"), empty), None);
        assert_eq!(pr_needed(1, &sha('b'), Some("7"), read), Some(false));
        assert_eq!(pr_needed(1, &sha('b'), Some("8"), read), None);
        assert_eq!(pr_needed(1, &sha('a'), None, read), None);
        assert_eq!(
            pr_needed(1, &sha('b'), None, |p| fixture(p, "main", false)),
            None
        );
        assert_eq!(
            pr_needed(1, &sha('b'), None, |p| fixture(p, INTEGRATION, true)),
            None
        );
        assert_eq!(
            pr_needed(1, &sha('b'), None, |p| if p.contains("pulls?") {
                Some(json!([{}, {}]))
            } else {
                read(p)
            }),
            None
        );
    }
    pub(in crate::factory) fn fixture(path: &str, base_name: &str, delivered: bool) -> Option<Value> {
        let p = path.strip_prefix("repos/carterbs/brad-os/")?;
        let tip = if delivered { sha('c') } else { sha('a') };
        Some(match p {
            "git/ref/heads/main" => panic!("ordinary delivery queried main"),
            "git/ref/heads/integration" => {
                json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":tip}})
            }
            "pulls/7" => {
                json!({"number":7,"state":if delivered{"closed"}else{"open"},"draft":false,"merged":delivered,"merge_commit_sha":sha('c'),"mergeable_state":"clean",
                "head":{"ref":"factory/issue-1","sha":sha('b'),"repo":{"full_name":BRADOS}},
                "base":{"ref":base_name,"sha":sha('a'),"repo":{"full_name":BRADOS}}})
            }
            p if p.starts_with("branches/") => fixture_protection(path)?,
            p if p.ends_with("check-runs?filter=latest&per_page=100") => {
                json!({"total_count":5,"check_runs":CHECKS.map(|name|json!({"name":name,"head_sha":sha('b'),"status":"completed","conclusion":"success","app":{"id":15368}}))})
            }
            p if p == format!("git/commits/{}", sha('c')) => {
                json!({"sha":sha('c'),"parents":[{"sha":sha('a')},{"sha":sha('b')}]})
            }
            _ => api(&format!("repos/org/name/{p}"))?,
        })
    }

    #[test]
    fn integration_checks_do_not_inherit_main_freshness() {
        for strict in [false, true] {
            let mut api = Api {
                repo: BRADOS,
                base: INTEGRATION,
                fetch: |path: &str| {
                    let mut v = fixture(path, INTEGRATION, false)?;
                    if path.ends_with("/main/protection") {
                        v["required_status_checks"]["strict"] = json!(false);
                    } else if path.ends_with("/integration/protection") {
                        v["required_status_checks"]["strict"] = json!(strict);
                    }
                    Some(v)
                },
            };
            let checks = CHECKS.map(str::to_owned).into();
            assert!(api.checks(&sha('b'), &checks, None).unwrap().is_ok());
            assert_eq!(
                api.checks(&sha('b'), &checks, Some(&sha('d')))
                    .unwrap()
                    .is_err(),
                strict
            );
        }
    }

    #[test]
    fn relaxed_freshness_still_requires_both_protected_branches() {
        for branch in ["main", INTEGRATION] {
            for (field, bad) in [
                ("/required_status_checks/strict", json!("false")),
                ("/required_status_checks/strict", json!(null)),
                ("/required_status_checks/checks", json!([])),
                ("/required_status_checks/checks/0/app_id", json!(42)),
                ("/enforce_admins/enabled", json!(false)),
                ("/required_approving_review_count", json!(0)),
            ] {
                let result = protection::integration(|path| {
                    let mut v = fixture_protection(path)?;
                    if path.ends_with("/protection") {
                        v["required_status_checks"]["strict"] = json!(false);
                    }
                    if path.contains(&format!("/branches/{branch}/")) {
                        if let Some(value) = v.pointer_mut(field) {
                            *value = bad.clone();
                        }
                    }
                    Some(v)
                });
                assert!(result.is_none(), "{branch} {field}");
            }
        }
    }

    #[test]
    fn tracked_review_requires_verified_protected_merge_and_same_or_later_head() {
        for mode in [
            "exact",
            "descendant",
            "rewritten",
            "other",
            "swapped",
            "missing",
            "failed",
            "fork",
            "main",
            "open",
            "unprotected",
            "gone",
            "moved",
        ] {
            let mut reads = 0;
            let recorded = if mode == "exact" { sha('b') } else { sha('e') };
            let result = tracked::verify(1, &recorded, "7", |path| {
                if path.ends_with(&format!("compare/{}...{}", sha('e'), sha('b'))) {
                    return Some(
                        json!({"status": if mode == "rewritten" {"diverged"} else {"ahead"}, "merge_base_commit":{"sha":sha('e')}}),
                    );
                }
                if path.contains("/compare/") {
                    return None;
                }
                let mut v = fixture(path, INTEGRATION, true)?;
                if path.ends_with("pulls/7") {
                    match mode {
                        "fork" => v["head"]["repo"]["full_name"] = json!("fork/brad-os"),
                        "other" => v["number"] = json!(8),
                        "main" => v["base"]["ref"] = json!("main"),
                        "open" => v["state"] = json!("open"),
                        _ => {}
                    }
                } else if path.contains("git/commits/") && mode == "swapped" {
                    v["parents"].as_array_mut()?.reverse();
                } else if path.contains("check-runs?") {
                    if mode == "missing" {
                        v["check_runs"][0]["app"]["id"] = json!(1);
                    }
                    if mode == "failed" {
                        v["check_runs"][0]["conclusion"] = json!("failure");
                    }
                } else if path.ends_with("branches/main/protection") && mode == "unprotected" {
                    return None;
                } else if path.ends_with("git/ref/heads/integration") {
                    reads += 1;
                    if mode == "gone" || (mode == "moved" && reads > 1) {
                        v["object"]["sha"] = json!(sha('d'));
                    }
                }
                Some(v)
            });
            assert_eq!(
                result.map(|r| r.exact_head),
                match mode {
                    "exact" => Some(true),
                    "descendant" => Some(false),
                    _ => None,
                },
                "{mode}"
            );
        }
        for (head, number) in [(sha('b'), "07"), (sha('b'), "0"), ("bad".into(), "7")] {
            assert!(tracked::verify(1, &head, number, |_| panic!()).is_none());
        }
    }

    // PR.base can lag the protected ref even when GitHub has recomputed
    // mergeability. The issue and its five check results stay on b.
    fn advanced(path: &str, mode: &str) -> Option<Value> {
        let current = sha('d');
        if path.ends_with("/git/ref/heads/integration") {
            return Some(
                json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":current}}),
            );
        }
        if path.ends_with(&format!("compare/{}...{}", sha('a'), current)) {
            return Some(
                json!({"status":if mode=="rewrite" {"diverged"}else{"ahead"},"merge_base_commit":{"sha":sha('a')}}),
            );
        }
        if path.ends_with(&format!("compare/{current}...{}", sha('b'))) {
            return Some(
                json!({"status":"diverged","merge_base_commit":{"sha":sha('a')},
            "files":[{"filename":"src/a.rs","status":"modified"}]}),
            );
        }
        if mode == "dirty" && path.contains("check-runs?") {
            return None;
        }
        let mut v = fixture(path, INTEGRATION, false)?;
        if path.ends_with("branches/integration/protection") {
            v["required_status_checks"]["strict"] = json!(mode == "strict");
        } else if path.ends_with("pulls/7") {
            if mode == "dirty" {
                v["base"]["sha"] = json!(current);
            }
            v["mergeable"] = json!(mode != "dirty");
            if matches!(mode, "blocked" | "dirty" | "unknown") {
                v["mergeable_state"] = json!(mode);
            }
            if mode == "other" {
                v["head"]["sha"] = json!(sha('d'));
            }
        } else if path.contains("check-runs?") && mode == "failed" {
            v["check_runs"][1]["conclusion"] = json!("failure");
        }
        Some(v)
    }

    #[test]
    fn resolution_accepts_only_protected_integration_descendants() {
        let current = sha('d');
        let original = sha('a');
        for (mode, ok) in [("clean", true), ("rewrite", false), ("strict", false)] {
            let mut f = |path: &str| advanced(path, mode);
            let required = protection::integration(&mut f).unwrap();
            let mut api = Api {
                repo: BRADOS,
                base: INTEGRATION,
                fetch: f,
            };
            assert_eq!(
                api.proposal_base(&required["required_status_checks"], &original, &current),
                ok
            );
            assert!(api.proposal_base(&required["required_status_checks"], &original, &original));
        }
    }

    #[test]
    fn open_pr_without_refresh_only_when_protection_allows_it() {
        assert_eq!(
            current_base(&sha('b'), |p| advanced(p, "clean")),
            Some(true)
        );
        assert_eq!(
            current_base(&sha('b'), |p| advanced(p, "strict")),
            Some(false)
        );
        assert_eq!(
            current_base(&sha('b'), |p| if p.contains("protection") {
                None
            } else {
                advanced(p, "clean")
            }),
            None
        );
    }

    #[test]
    fn divergent_integration_pr_and_merge_leave_main_and_testflight_untouched() {
        let p = Policy {
            checks: CHECKS.map(str::to_owned).into_iter().collect(),
            release_count: 1,
            ..policy()
        };
        let mut agreement = agree(1);
        if let crate::factory::Command::Agree { head, .. } = &mut agreement.command {
            *head = sha('a')
        }
        let mut s = decide(&Snapshot::default(), &agreement, &p).unwrap().state;
        let provider = |s: &Snapshot, command| {
            decide(
                s,
                &Envelope {
                    actor: Actor::Provider,
                    command,
                    ..agree(1)
                },
                &p,
            )
            .unwrap()
        };
        use crate::factory::Command::{Observe, Receipt as Apply, Release, Tick};
        s = provider(&s, Release(ReleaseInput::Baseline(sha('f')))).state;
        s = provider(
            &s,
            Observe {
                run: 1,
                report: Report::Plan(plan()),
            },
        )
        .state;
        assert!(s
            .pending
            .values()
            .any(|e| matches!(e,Effect::Launch{head,..} if *head==sha('a'))));
        s = provider(
            &s,
            Observe {
                run: 2,
                report: Report::Submitted,
            },
        )
        .state;
        for n in 0..5 {
            assert_eq!(s.pending.len(), 1);
            let (key, effect) = s.pending.first_key_value().unwrap();
            if n >= 2 {
                assert_eq!(
                    inspect(BRADOS, INTEGRATION, &p, &s, effect, |path| fixture(
                        path,
                        "main",
                        n == 4
                    ))
                    .unwrap(),
                    None
                );
            }
            if n == 3 {
                let poll = |mode| {
                    inspect(BRADOS, INTEGRATION, &p, &s, effect, |path| {
                        advanced(path, mode)
                    })
                    .unwrap()
                };
                assert!(
                    matches!(poll("clean"), Some(Receipt::Evidence {base, ..}) if base==sha('d'))
                );
                for mode in ["other", "unknown", "blocked", "rewrite"] {
                    assert_eq!(poll(mode), None, "{mode}");
                }
                for mode in ["failed", "dirty", "strict"] {
                    assert!(matches!(poll(mode), Some(Receipt::Failed(_))), "{mode}");
                }
                // Apply the actual dirty gate receipt through the reducer and
                // exercise proposal launch on the former Code owner's lineage.
                let mut live = s.clone();
                live.strict_priority = true;
                let dirty = inspect(BRADOS, INTEGRATION, &p, &live, effect, |path| {
                    advanced(path, "dirty")
                })
                .unwrap()
                .unwrap();
                // Stale PR metadata by itself cannot authorize a repair. Only
                // the independently proven current pair may use the same path.
                for fault in [
                    "",
                    "clean",
                    "missing",
                    "changed",
                    "draft",
                    "outside",
                    "held",
                    "unprotected",
                ] {
                    let mut snapshot = live.clone();
                    if fault == "held" {
                        snapshot.paused.insert(1);
                    }
                    let mut tips = 0;
                    let mut prs = 0;
                    let mut api = Api {
                        repo: BRADOS,
                        base: INTEGRATION,
                        fetch: |path: &str| {
                            if fault == "unprotected" && path.ends_with("/protection") {
                                return None;
                            }
                            let mut row = advanced(path, "dirty")?;
                            if path.ends_with("/pulls/7") {
                                prs += 1;
                                row["base"]["sha"] = json!(sha('a'));
                                if prs > 1 && fault == "draft" {
                                    row["draft"] = json!(true);
                                }
                            }
                            if path.ends_with("/git/ref/heads/integration") {
                                tips += 1;
                                if tips > 1 && fault == "changed" {
                                    row["object"]["sha"] = json!(sha('e'));
                                }
                            }
                            if fault == "outside" && row["files"].is_array() {
                                row["files"][0]["filename"] = json!("other");
                            }
                            Some(row)
                        },
                    };
                    let result =
                        api.gate_using(&p, &snapshot, 1, &sha('b'), None, |head, base, paths| {
                            assert_eq!((head, base), (sha('b').as_str(), sha('d').as_str()));
                            assert!(paths.contains("src"));
                            !matches!(fault, "clean" | "missing")
                        });
                    assert_eq!(result, (fault == "").then(|| dirty.clone()), "{fault}");
                }
                let assigned = provider(
                    &live,
                    Apply {
                        key: key.clone(),
                        result: dirty,
                    },
                )
                .state;
                let r = &assigned.runs[&3];
                assert_eq!(r.parent, Some(2));
                let proposal = service::conflict::target(&assigned, r)
                    .expect("dirty gate must issue proposal");
                assert_eq!(proposal.tip, sha('b'));
                assert_eq!(proposal.base, sha('d'));
                let mut prompt = json!({});
                service::conflict::configure(&assigned, r, &mut prompt, &proposal, |_| None);
                assert!(prompt["feedback"]
                    .as_str()
                    .unwrap()
                    .contains("Never push the issue branch"));
                assert_eq!(prompt["allowed_paths"], json!(["src"]));
                assert_eq!(assigned.issues[&1].head, sha('b'));
                assert_eq!(assigned.issues[&1].pr.as_deref(), Some("7"));
                assert!(matches!(
                    assigned.pending.values().next(),
                    Some(Effect::Launch { run: 3, .. })
                ));
                let denied = inspect(BRADOS, INTEGRATION, &p, &live, effect, |path| {
                    let mut result = advanced(path, "dirty")?;
                    if result["status"] == "diverged" {
                        result["files"][0]["filename"] = json!("unapproved/change.rs");
                    }
                    Some(result)
                })
                .unwrap();
                assert!(
                    matches!(denied,Some(Receipt::Failed(ref msg)) if msg.starts_with("Conflict scope review required: "))
                );
                let held = provider(
                    &live,
                    Apply {
                        key: key.clone(),
                        result: denied.unwrap(),
                    },
                )
                .state;
                assert!(matches!(held.issues[&1].phase, Phase::Blocked(_)));
                assert!(held.pending.is_empty());
                assert_eq!(held.runs.len(), live.runs.len());
                let mut multi = live.clone();
                let tasks = &mut multi.issues.get_mut(&1).unwrap().tasks;
                let mut check = tasks["a"].clone();
                check.spec.kind = Kind::Check;
                check.spec.key = "proof".into();
                check.spec.deps.insert("a".into());
                tasks.insert("proof".into(), check);
                let multi_receipt = |snapshot: &Snapshot| {
                    inspect(BRADOS, INTEGRATION, &p, snapshot, effect, |path| {
                        advanced(path, "dirty")
                    })
                    .unwrap()
                    .unwrap()
                };
                assert!(
                    matches!(multi_receipt(&multi),Receipt::Failed(reason) if reason.starts_with("Conflict proposal v1"))
                );
                let other = multi
                    .issues
                    .get_mut(&1)
                    .unwrap()
                    .tasks
                    .get_mut("proof")
                    .unwrap();
                other.spec.deps.clear();
                assert!(
                    matches!(multi_receipt(&multi),Receipt::Failed(reason) if reason.starts_with(service::decisions::SCOPE))
                );
                multi
                    .issues
                    .get_mut(&1)
                    .unwrap()
                    .tasks
                    .get_mut("proof")
                    .unwrap()
                    .spec
                    .kind = Kind::Code;
                assert!(
                    matches!(multi_receipt(&multi),Receipt::Failed(reason) if reason.starts_with(service::decisions::SCOPE))
                );
                let mut exhausted = live.clone();
                exhausted
                    .issues
                    .get_mut(&1)
                    .unwrap()
                    .tasks
                    .get_mut("a")
                    .unwrap()
                    .repairs = p.repair_limit;
                assert!(
                    matches!(multi_receipt(&exhausted),Receipt::Failed(reason) if reason.starts_with(service::decisions::SCOPE) && reason.contains("repair budget"))
                );
                let stale = inspect(BRADOS, INTEGRATION, &p, &live, effect, |path| {
                    let mut result = advanced(path, "dirty")?;
                    if path.ends_with("pulls/7") {
                        result["base"]["sha"] = json!(sha('a'));
                    }
                    Some(result)
                })
                .unwrap();
                assert_eq!(stale, None);
                let moved = provider(
                    &s,
                    Apply {
                        key: key.clone(),
                        result: poll("clean").unwrap(),
                    },
                )
                .state;
                let op = moved.pending.values().next().unwrap();
                assert!(
                    revalidate(BRADOS, INTEGRATION, &p, &moved, op, |path| advanced(
                        path, "clean"
                    ))
                    .is_ok()
                );
                for mode in ["failed", "dirty", "blocked", "rewrite", "other"] {
                    assert!(
                        revalidate(BRADOS, INTEGRATION, &p, &moved, op, |path| advanced(
                            path, mode
                        ))
                        .is_err()
                    );
                }
            }
            if n == 4 {
                for mode in [
                    "clean",
                    "recomputed",
                    "stale",
                    "strict",
                    "dirty",
                    "blocked",
                    "failed",
                    "rewrite",
                    "other",
                    "moved",
                    "gone",
                ] {
                    let mut reads = 0;
                    let result = revalidate(BRADOS, INTEGRATION, &p, &s, effect, |path| {
                        let mut v = advanced(path, mode)?;
                        if path.ends_with("pulls/7") && !matches!(mode, "stale" | "recomputed") {
                            v["base"]["sha"] = json!(sha('d'));
                        }
                        if path.contains("git/commits/") && mode == "recomputed" {
                            v["parents"][0]["sha"] = json!(sha('d'));
                        }
                        if path.ends_with("git/ref/heads/integration") {
                            reads += 1;
                            if reads > 1 && mode == "moved" {
                                v["object"]["sha"] = json!(sha('e'));
                            }
                        }
                        if path.ends_with("git/ref/heads/factory/issue-1") && mode == "gone" {
                            return None;
                        }
                        Some(v)
                    });
                    assert_eq!(
                        result.is_ok(),
                        matches!(mode, "clean" | "recomputed"),
                        "{mode}"
                    );
                }
                for mode in ["clean", "rewrite"] {
                    let receipt = inspect(BRADOS, INTEGRATION, &p, &s, effect, |path| {
                        if path.contains("/compare/") {
                            return advanced(path, mode);
                        }
                        let mut v = fixture(path, INTEGRATION, true)?;
                        if path.contains("git/commits/") {
                            v["parents"][0]["sha"] = json!(sha('d'));
                        }
                        Some(v)
                    })
                    .unwrap();
                    assert_eq!(
                        receipt,
                        (mode == "clean").then(|| Receipt::Merged(sha('c')))
                    );
                }
                revalidate(BRADOS, INTEGRATION, &p, &s, effect, |path| {
                    fixture(path, INTEGRATION, false)
                })
                .unwrap();
                assert!(
                    revalidate(BRADOS, INTEGRATION, &p, &s, effect, |path| fixture(
                        path, "main", false
                    ))
                    .is_err()
                );
            }
            let result = inspect(BRADOS, INTEGRATION, &p, &s, effect, |path| {
                fixture(path, INTEGRATION, n == 4)
            })
            .unwrap()
            .unwrap();
            let t = provider(
                &s,
                Apply {
                    key: key.clone(),
                    result,
                },
            );
            if n == 4 {
                assert_eq!(t.events, ["issue 1 merged"]);
            }
            s = t.state;
        }
        assert_eq!(s.issues[&1].phase, Phase::Merged(sha('c')));
        assert_eq!(s.issues[&1].pr.as_deref(), Some("7"));
        let after = decide(
            &s,
            &Envelope {
                at: p.idle + 1,
                actor: Actor::Provider,
                command: Tick,
                ..agree(1)
            },
            &p,
        )
        .unwrap();
        assert!(after.events.is_empty() && after.state.pending.is_empty());
        let ledger = json!(after.state.ledger);
        assert_eq!(ledger["tip"], sha('f'));
        assert_eq!(ledger["boundary"], sha('f'));
        assert_eq!(ledger["outstanding"], json!([]));
        assert_eq!(ledger["active"], Value::Null);
        assert_eq!(ledger["merged"]["1"], sha('c'));
    }
}

#[cfg(test)]
mod refreshed_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn private_base_requires_positive_absence_and_ancestry() {
        let head = "a".repeat(40);
        let tip = "b".repeat(40);
        for bad in ["", "task", "issue", "compare", "unknown"] {
            let result = private_base(1, &head, |p| {
                if p.contains("matching-refs") {
                    if bad == "unknown" {
                        return None;
                    }
                    return Some(if !bad.is_empty() && p.contains(bad) {
                        json!([{}])
                    } else {
                        json!([])
                    });
                }
                if p.ends_with("/heads/integration") {
                    return Some(
                        json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":tip}}),
                    );
                }
                (bad != "compare")
                    .then(|| json!({"status":"ahead","merge_base_commit":{"sha":head}}))
            });
            assert_eq!(result.is_some(), bad.is_empty(), "{bad}");
        }
    }

    #[test]
    fn refreshed_parent_needs_both_refs_exact_qa_and_integration_lineage() {
        let a = "a".repeat(40);
        let b = "b".repeat(40);
        let c = "c".repeat(40);
        let d = "d".repeat(40);
        for bad in ["", "task", "issue", "qa", "base", "ancestor", "unknown"] {
            let mut api = Api {
                repo: BRADOS,
                base: INTEGRATION,
                fetch: |p: &str| {
                    let path = p.strip_prefix("repos/carterbs/brad-os/")?;
                    if let Some(name) = path.strip_prefix("git/ref/heads/") {
                        let tip = match name {
                            "integration" if bad != "base" => &d,
                            "factory/task-1-2" if bad != "task" => &b,
                            "factory/issue-1" if bad != "issue" => &b,
                            _ => &a,
                        };
                        return Some(
                            json!({"ref":format!("refs/heads/{name}"),"object":{"type":"commit","sha":tip}}),
                        );
                    }
                    if path == format!("git/commits/{b}") && bad != "qa" {
                        return Some(
                            json!({"sha": b,"tree":{"sha":d},"message":format!("QA-Tree: {d}\nQA-Tests: passed\nQA-Review: reviewed\nQA-UI: observed")}),
                        );
                    }
                    if path == format!("compare/{a}...{c}") && bad != "ancestor" {
                        return Some(json!({"status":"ahead","merge_base_commit":{"sha":a}}));
                    }
                    if path == format!("compare/{c}...{d}") && bad != "unknown" {
                        return Some(json!({"status":"ahead","merge_base_commit":{"sha":c}}));
                    }
                    None
                },
            };
            assert_eq!(api.refreshed(1, 2, &a, &c, &b), bad.is_empty(), "{bad}");
            let mut s = super::tests::check();
            s.project = "brados-live".into();
            s.runs.get_mut(&2).unwrap().parent = Some(1);
            assert!(!api.first_publication(&s, 2, &a, &c, &b));
            s.feedback
                .insert(1, format!("Private Code recovery on {c}\nreview"));
            assert_eq!(api.first_publication(&s, 2, &a, &c, &b), bad.is_empty());
            s.paused.insert(1);
            assert!(!api.first_publication(&s, 2, &a, &c, &b));
        }
    }
}

pub(super) fn private_base(
    issue: u64,
    head: &str,
    fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<String> {
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch,
    };
    for name in [format!("issue-{issue}"), format!("task-{issue}-")] {
        if !api
            .read(&format!("git/matching-refs/heads/factory/{name}"))?
            .as_array()?
            .is_empty()
        {
            return None;
        }
    }
    let tip = api.tip(INTEGRATION)?;
    api.contains(&tip, head).then_some(tip)
}

impl<F: FnMut(&str) -> Option<Value>> Api<'_, F> {
    fn first_publication(
        &mut self,
        s: &Snapshot,
        run: u64,
        parent: &str,
        actual: &str,
        candidate: &str,
    ) -> bool {
        let r = &s.runs[&run];
        let i = &s.issues[&r.issue];
        s.project == "brados-live"
            && i.phase == Phase::Active
            && i.pr.is_none()
            && !s.paused.contains(&r.issue)
            && !s.recovering.contains(&run)
            && r.quarantine.is_none()
            && r.stopped.is_some()
            && r.revision == i.revision
            && i.head == parent
            && i.tasks[&r.key].spec.kind == Kind::Code
            && (i.tasks[&r.key].spec.deps.is_empty()
                || (super::service::backlog::base(s, r.parent).is_some()
                    && super::service::tooling_checks(i, r)))
            && i.tasks
                .values()
                .filter(|t| t.spec.kind == Kind::Code)
                .count()
                == 1
            && match super::service::backlog::base(s, r.parent) {
                Some(expected) => expected == actual,
                None => verified::Verified::read(&verified::path(run)).is_some_and(|v| {
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .is_ok_and(|now| v.admit(self, s, run, actual, candidate, now.as_secs()))
                }),
            }
            && self.refreshed(r.issue, run, parent, actual, candidate)
    }
    // Both phases independently prove that the skipped interval is already
    // protected history. Never absorb an arbitrary intermediate issue commit.
    fn refreshed(
        &mut self,
        issue: u64,
        run: u64,
        head: &str,
        actual: &str,
        candidate: &str,
    ) -> bool {
        if self.repo != BRADOS
            || self.base != INTEGRATION
            || self.tip(&format!("factory/task-{issue}-{run}")).as_deref() != Some(candidate)
            || self.tip(&format!("factory/issue-{issue}")).as_deref() != Some(candidate)
            || !self.contains(actual, head)
        {
            return false;
        }
        let Some(tip) = self.tip(INTEGRATION) else {
            return false;
        };
        self.contains(&tip, actual)
            && self
                .read(&format!("git/commits/{candidate}"))
                .is_some_and(|v| v["sha"] == candidate && qa_record(&v).is_some())
    }
}

#[test]
fn repair_requires_open_pr_exact_tip_and_no_stopped_publication() {
    let head = "a".repeat(40);
    for bad in ["", "task", "unknown", "head", "pr"] {
        assert_eq!(
            repair_ready(1, 3, &head, "7", |p| {
                if p.ends_with("/pulls/7") {
                    return Some(
                        serde_json::json!({"number":7,"state":if bad=="pr"{"closed"}else{"open"},"merged":false,"draft":false,
                    "head":{"repo":{"full_name":BRADOS},"ref":"factory/issue-1","sha":head},
                    "base":{"repo":{"full_name":BRADOS},"ref":INTEGRATION}}),
                    );
                }
                if p.ends_with("/git/ref/heads/factory/issue-1") {
                    return Some(
                        serde_json::json!({"ref":"refs/heads/factory/issue-1","object":{"type":"commit","sha":if bad=="head"{"b".repeat(40)}else{head.clone()}}}),
                    );
                }
                assert!(p.ends_with("git/matching-refs/heads/factory/task-1-3"));
                match bad {
                    "task" => Some(serde_json::json!([{}])),
                    "unknown" => None,
                    _ => Some(serde_json::json!([])),
                }
            }),
            bad.is_empty()
        );
    }
}

pub(super) fn repair_ready(
    issue: u64,
    run: u64,
    head: &str,
    pr: &str,
    fetch: impl FnMut(&str) -> Option<Value>,
) -> bool {
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch,
    };
    api.tip(&format!("factory/issue-{issue}")).as_deref() == Some(head)
        && api
            .pr(issue, head, Some(pr))
            .is_some_and(|v| v["state"] == "open" && v["draft"] == false && v["merged"] == false)
        && api
            .read(&format!(
                "git/matching-refs/heads/factory/task-{issue}-{run}"
            ))
            .is_some_and(|v| v.as_array().is_some_and(Vec::is_empty))
}

// Reconciliation independently requires every path in the resulting
// delta and every conflict to belong to one approved, dependency-free
// Code task. Verify the observable issue-side delta before spending a VM.
fn conflict_scope<'a>(
    i: &'a super::Issue,
    history: &Value,
) -> Result<&'a super::Task, &'static str> {
    let mut writers = i.tasks.values().filter(|t| t.spec.kind == Kind::Code);
    let owner = writers.next().ok_or("no approved implementation owner")?;
    if writers.next().is_some() || !owner.spec.deps.is_empty() || owner.spec.paths.is_empty() {
        return Err("the repair requires a single implementation owner with independent scope");
    }
    conflict_files(owner, history)
}

pub(super) fn published_baseline_refs(
    id: u64,
    previous: u64,
    pr: &str,
    owner: &super::Task,
    x: &super::reconcile::Resolution,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<()> {
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch: &mut fetch,
    };
    let row = api.pr(id, &x.tip, Some(pr))?;
    if row["state"] != "open"
        || row["draft"] != false
        || row["merged"] != false
        || !api.contains(&x.base, oid(&row["base"]["sha"])?)
        || api.tip(&format!("factory/task-{id}-{previous}"))? != x.tip
        || api.tip(&format!("factory/issue-{id}"))? != x.tip
    {
        return None;
    }
    let history = api.read(&format!("compare/{}...{}", x.base, x.tip))?;
    conflict_files(owner, &history).ok()?;
    (api.tip(INTEGRATION)? == x.base).then_some(())
}

pub(super) fn baseline_refs(
    id: u64,
    owner: &super::Task,
    x: &super::reconcile::Resolution,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<()> {
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch: &mut fetch,
    };
    if api.tip(INTEGRATION)? != x.base {
        return None;
    }
    let history = api.read(&format!("compare/{}...{}", x.base, x.tip))?;
    conflict_files(owner, &history).ok()?;
    if !pr_needed(id, &x.tip, None, &mut api.fetch)? || api.tip(INTEGRATION)? != x.base {
        return None;
    }
    Some(())
}

fn conflict_files<'a>(
    owner: &'a super::Task,
    history: &Value,
) -> Result<&'a super::Task, &'static str> {
    let files = history["files"]
        .as_array()
        .ok_or("missing issue file comparison")?;
    if history["status"] != "diverged"
        || oid(&history["merge_base_commit"]["sha"]).is_none()
        || files.is_empty()
        || files.len() >= 300
    {
        return Err("incomplete comparison or changed history");
    }
    let allowed = |path: &str| {
        !path.contains(['\\', ':'])
            && !path.chars().any(char::is_control)
            && path.split('/').all(|v| {
                !v.is_empty() && !matches!(v, "." | "..") && !v.eq_ignore_ascii_case(".git")
            })
            && owner
                .spec
                .paths
                .iter()
                .any(|p| std::path::Path::new(path).starts_with(p))
    };
    for f in files {
        if !f["filename"].as_str().is_some_and(allowed)
            || ((f["status"] == "renamed" || f.get("previous_filename").is_some())
                && !f["previous_filename"].as_str().is_some_and(allowed))
        {
            return Err("issue changes extend beyond the implementation task's approved paths");
        }
    }
    Ok(owner)
}

fn gate_conflict(
    policy: &Policy,
    s: &Snapshot,
    id: u64,
    i: &super::Issue,
    base: &str,
    history: &Value,
) -> String {
    let hold = |why: &str| {
        format!(
            "{}issue {id} against integration {base}. {why}",
            super::service::decisions::SCOPE
        )
    };
    if i.tasks.values().all(|t| t.spec.contract.is_some()) {
        if !candidate::approved_delta(i, history) {
            return hold("unverified issue delta or changes outside approved scope");
        }
        return format!(
            "Protected integration {base} conflicts with issue head {}. Preserve both behaviors, resolve in scope and verify the combined tree. Route a finding to the responsible writer if needed.",
            i.head
        );
    }
    let owner = match conflict_scope(i, history) {
        Ok(t) => t,
        Err(e) => return hold(e),
    };
    if owner.repairs >= policy.repair_limit {
        return hold("the implementation task has exhausted its repair budget");
    }
    // Gate failure invalidates the selected task and all descendants.
    // Reconciliation cannot publish with unrelated satisfied nodes left.
    let mut affected = BTreeSet::from([&owner.spec.key]);
    loop {
        let before = affected.len();
        for (key, t) in &i.tasks {
            if t.spec.deps.iter().any(|dep| affected.contains(dep)) {
                affected.insert(key);
            }
        }
        if before == affected.len() {
            break;
        }
    }
    if super::service::recovery_route("conflict") != "worker"
        || !s.strict_priority
        || i.intent.artifact.is_some()
        || affected.len() != i.tasks.len()
        || !matches!(owner.status,Status::Satisfied(n) if owner.last==Some(n)
            && s.runs.get(&n).is_some_and(|r|r.key==owner.spec.key && r.issue==id && r.revision==i.revision
                && r.stopped.is_some() && r.quarantine.is_none() && !s.attention.contains(&n) && !s.recovering.contains(&n)))
    {
        return hold("no current, settled implementation task owns the full repair");
    }
    super::service::conflict::feedback(&super::reconcile::Resolution {
        tip: i.head.clone(),
        base: base.into(),
        prior: None,
        intermediate: None,
        verification_method: None,
    })
}

// A tip ahead of the journal must be one stopped ancestor's single child.
pub(super) fn conflict_target(
    s: &Snapshot,
    id: u64,
    i: &super::Issue,
    r: &super::Run,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<super::reconcile::Resolution> {
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch: &mut fetch,
    };
    let tip = api.tip(&format!("factory/issue-{id}"))?;
    let current = api.tip(INTEGRATION)?;
    // An interrupted proposal already has authorized parents. Keep them,
    // including for pre-PR proposals, only while protection allows it.
    let retry = super::service::conflict::interrupted(s, i, r);
    let base = if let Some(old) = &retry {
        let protection = api.read("branches/integration/protection")?;
        if old.tip != tip
            || !baseline(&protection)
            || !api.proposal_base(&protection["required_status_checks"], &old.base, &current)
        {
            return None;
        }
        old.base.clone()
    } else {
        current.clone()
    };
    let history = api.read(&format!("compare/{base}...{tip}"))?;
    conflict_scope(i, &history).ok()?;
    if let Some(number) = i.pr.as_deref() {
        let pr = api.pr(id, &tip, Some(number))?;
        if pr["state"] != "open"
            || pr["draft"] != false
            || pr["merged"] != false
            || pr["base"]["sha"] != current
            || pr["mergeable"] != false
            || pr["mergeable_state"] != "dirty"
        {
            return None;
        }
    } else if retry.is_none() {
        return None;
    }
    let prior = if tip == i.head {
        None
    } else {
        if api.parents(&tip)? != [i.head.as_str()] {
            return None;
        }
        let refs = api.read(&format!("git/matching-refs/heads/factory/task-{id}-"))?;
        let prefix = format!("refs/heads/factory/task-{id}-");
        let mut ids = refs
            .as_array()?
            .iter()
            .filter(|row| row["object"]["sha"] == tip && row["object"]["type"] == "commit")
            .filter_map(|row| {
                row["ref"]
                    .as_str()?
                    .strip_prefix(&prefix)?
                    .parse::<u64>()
                    .ok()
            })
            .filter(|n| super::service::conflict::ancestor(s, r, *n));
        let n = ids.next()?;
        if ids.next().is_some()
            || super::service::conflict::assessed(s, r).is_some_and(|writer| writer != n)
        {
            return None;
        }
        Some(n)
    };
    if api.tip(INTEGRATION)? != current
        || retry.as_ref().is_some_and(|old| old.prior != prior)
        || pr_needed(id, &tip, i.pr.as_deref(), fetch)? != i.pr.is_none()
    {
        return None;
    }
    Some(super::reconcile::Resolution {
        tip,
        base,
        prior,
        intermediate: None,
        verification_method: retry.and_then(|old| old.verification_method),
    })
}

fn intermediate_refs(
    api: &mut Api<'_, impl FnMut(&str) -> Option<Value>>,
    id: u64,
    head: &str,
    x: &super::reconcile::Resolution,
) -> Option<()> {
    let chain = x.intermediate.as_ref()?;
    let publisher = x.prior?;
    if api.tip(&format!("factory/task-{id}-{publisher}"))? != x.tip
        || api.parents(&x.tip)? != [chain.parent.as_str()]
        || api.parents(&chain.parent)? != [head, chain.integration.as_str()]
        || api.relation(&chain.integration, &x.base)? != "ahead"
    {
        return None;
    }
    if let Some(c) = &chain.continuation {
        if api.relation(&c.base, &x.base)? != "ahead" {
            return None;
        }
        for n in [c.proposal, c.verification] {
            super::service::conflict::unpublished(id, n, &mut api.fetch)?;
        }
    }
    for n in chain.stopped {
        super::service::conflict::unpublished(id, n, &mut api.fetch)?;
    }
    Some(())
}

pub(super) fn intermediate_preflight(
    s: &super::Snapshot,
    run: u64,
    x: &super::reconcile::Resolution,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<()> {
    let r = s.runs.get(&run)?;
    let i = s.issues.get(&r.issue)?;
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch: &mut fetch,
    };
    intermediate_refs(&mut api, r.issue, &i.head, x)?;
    super::service::conflict::unpublished(r.issue, run, &mut api.fetch)?;
    if api.tip(&format!("factory/issue-{}", r.issue))? != x.tip
        || !baseline(&api.read("branches/integration/protection")?)
    {
        return None;
    }
    baseline_refs(r.issue, &i.tasks[&r.key], x, fetch)
}

fn proposal_refs(
    r: &super::reconcile::Request,
    a: &super::reconcile::Proposal,
    api: &mut Api<'_, impl FnMut(&str) -> Option<Value>>,
) -> Option<()> {
    if a.target.intermediate.is_some() {
        intermediate_refs(api, r.issue, &r.head, &a.target)?;
    } else if let Some(n) = a.target.prior {
        if api.tip(&format!("factory/task-{}-{n}", r.issue))? != a.target.tip
            || api.parents(&a.target.tip)? != [r.head.as_str()]
        {
            return None;
        }
    }
    if api.tip(&format!("factory/task-{}-{}", r.issue, a.run))? != r.candidate
        || api.parents(&r.candidate)? != [a.target.tip.as_str(), r.base.as_str()]
    {
        return None;
    }
    let commit = api.read(&format!("git/commits/{}", r.candidate))?;
    if commit["sha"] != r.candidate || commit["tree"]["sha"] != r.tree {
        return None;
    }
    qa_record(&commit)?;
    let mut logs = commit["message"]
        .as_str()?
        .lines()
        .filter_map(|s| s.strip_prefix("QA-Log: "));
    if logs.next() != Some(a.log.as_str()) || logs.next().is_some() {
        return None;
    }
    let mut notes = commit["message"]
        .as_str()?
        .lines()
        .filter_map(|s| s.strip_prefix("QA-Resolution: "));
    let note = notes.next()?.trim();
    (note.len() >= 24 && notes.next().is_none()).then_some(())
}

#[test]
fn proposal_pins_the_reported_branch_tree_and_both_tests() {
    use crate::factory::{fixtures::*, reconcile::*, *};
    use serde_json::json;
    let mut s = self::tests::check();
    let id = s.runs[&2].issue;
    let head = "a".repeat(40);
    let base = "b".repeat(40);
    let candidate = "c".repeat(40);
    let tree = "d".repeat(40);
    let original = "e".repeat(40);
    let log = "f".repeat(64);
    let old = s.runs.get_mut(&2).unwrap();
    old.phase = RunPhase::Stopped("blocked".into());
    let mut worker = old.clone();
    s.issues.get_mut(&id).unwrap().pr = Some("7".into());
    worker.parent = Some(2);
    for bad in [
        "",
        "same",
        "outside",
        "rename",
        "clean",
        "draft",
        "no-pr",
        "stale-base",
        "stale-tip",
        "unowned",
        "unknown",
        "wrong-tip",
        "missing",
        "parent",
        "tree",
        "qa",
        "log",
        "notes",
        "dup",
        "old",
    ] {
        let ahead = bad != "same";
        s.issues.get_mut(&id).unwrap().head = if ahead {
            original.clone()
        } else {
            head.clone()
        };
        let row = |branch: &str, sha: &str| json!({"ref":format!("refs/heads/{branch}"),"object":{"type":"commit","sha":sha}});
        let read = |path: &str| -> Option<Value> {
            if bad == "unknown" {
                return None;
            }
            if path.contains("/compare/") {
                return Some(
                    json!({"status":"diverged","merge_base_commit":{"sha":original},"files":[{"filename":if bad=="outside"{"unsafe/foo"}else{"src/model.rs"},"status":if bad=="rename"{"renamed"}else{"modified"}}]}),
                );
            }
            if path.contains("/matching-refs/") {
                let r = row(&format!("factory/task-{id}-2"), &head);
                return Some(match bad {
                    "unowned" => json!([]),
                    "dup" => json!([r, r]),
                    _ => json!([r]),
                });
            }
            if let Some((_, branch)) = path.split_once("git/ref/heads/") {
                let val = if branch == INTEGRATION {
                    &base
                } else if branch.ends_with("-3") {
                    if bad == "wrong-tip" {
                        &head
                    } else {
                        &candidate
                    }
                } else if branch.ends_with("-2") && bad == "old" {
                    &original
                } else {
                    &head
                };
                return Some(row(branch, val));
            }
            if path.contains("/pulls?") {
                return Some(if bad == "no-pr" {
                    json!([])
                } else {
                    json!([{"number":7}])
                });
            }
            if path.ends_with("/pulls/7") {
                return Some(
                    json!({"number":7,"state":"open","merged":false,"draft":bad=="draft",
                    "mergeable":bad=="clean","mergeable_state":if bad=="clean"{"clean"}else{"dirty"},
                    "head":{"sha":if bad=="stale-tip"{&original}else{&head},"ref":format!("factory/issue-{id}"),"repo":{"full_name":BRADOS}},
                    "base":{"sha":if bad=="stale-base"{&original}else{&base},"ref":INTEGRATION,"repo":{"full_name":BRADOS}}}),
                );
            }
            if path.ends_with(&format!("/git/commits/{head}")) {
                return Some(json!({"sha":head,"parents":[{"sha":&original}]}));
            }
            if path.ends_with(&format!("/git/commits/{candidate}")) && bad != "missing" {
                let mut message=format!("QA-Tree: {tree}\nQA-Tests: validate\nQA-Review: complete\nQA-UI: verified\nQA-Log: {log}\nQA-Resolution: both feature tests and existing behavior passed");
                if bad == "qa" {
                    message = message.replace("QA-Tests", "none")
                }
                if bad == "log" {
                    message.push_str(&format!("\nQA-Log: {log}"))
                }
                if bad == "notes" {
                    message.push_str("\nQA-Resolution: other")
                }
                return Some(
                    json!({"sha":candidate,"tree":{"sha":if bad=="tree"{&base}else{&tree}},"parents":[{"sha":head},{"sha":if bad=="parent"{&head}else{&base}}],"message":message}),
                );
            }
            None
        };
        let t = conflict_target(&s, id, &s.issues[&id], &worker, read);
        if matches!(
            bad,
            "unknown"
                | "unowned"
                | "outside"
                | "dup"
                | "rename"
                | "clean"
                | "draft"
                | "no-pr"
                | "stale-base"
                | "stale-tip"
        ) {
            assert!(t.is_none(), "{bad}");
            continue;
        }
        let a = Proposal {
            run: 3,
            target: t.unwrap(),
            log: log.clone(),
        };
        let r = Request {
            revision_carry: None,
            resolution: Some(a.clone()),
            recheck: None,
            adoption: None,
            issue: id,
            head: s.issues[&id].head.clone(),
            candidate: candidate.clone(),
            tree: tree.clone(),
            base: base.clone(),
            id: "abc".into(),
            service_pin: log.clone(),
            intent: hash(&intent()),
            pr: None,
            evidence: log.clone(),
            version: 1,
            project: "demo".into(),
            delivery_ref: DELIVERY_REF.into(),
        };
        let mut api = Api {
            repo: BRADOS,
            base: INTEGRATION,
            fetch: read,
        };
        assert_eq!(
            proposal_refs(&r, &a, &mut api).is_some(),
            matches!(bad, "" | "same"),
            "{bad}"
        );
    }
}

#[test]
fn resume_pinned_pre_pr_proposal_only_after_confirmed_interruption() {
    use crate::factory::{reconcile::Resolution, service::conflict};
    use serde_json::json;
    let mut s = self::tests::check();
    let mut worker = s.runs[&2].clone();
    worker.parent = Some(2);
    let id = worker.issue;
    let tip = "a".repeat(40);
    let base = "b".repeat(40);
    let current = "c".repeat(40);
    let target = Resolution {
        tip: tip.clone(),
        base: base.clone(),
        prior: None,
        intermediate: None,
        verification_method: Some("Keep the tested widget journey".into()),
    };
    s.feedback.insert(2, conflict::feedback(&target));
    for mode in [
        "unchanged",
        "advanced",
        "strict",
        "rewritten",
        "held",
        "new",
        "unexpected-pr",
        "changed-tip",
    ] {
        let current = if mode == "unchanged" { &base } else { &current };
        let issue = s.issues.get_mut(&id).unwrap();
        issue.head = tip.clone();
        let task = issue.tasks.get_mut(&worker.key).unwrap();
        task.status = Status::Blocked(
            if mode == "held" {
                "Intent conflict"
            } else {
                "Factory simulator lease lost before publication"
            }
            .into(),
        );
        worker.parent = (mode != "new").then_some(2);
        let result = conflict_target(&s, id, &s.issues[&id], &worker, |path| {
            if let Some((_, branch)) = path.split_once("git/ref/heads/") {
                let sha = if branch == INTEGRATION || mode == "changed-tip" {
                    current
                } else {
                    &tip
                };
                return Some(
                    json!({"ref":format!("refs/heads/{branch}"),"object":{"type":"commit","sha":sha}}),
                );
            }
            if path.ends_with("branches/integration/protection") {
                let mut p = fixture_protection(path)?;
                p["required_status_checks"]["strict"] = json!(mode == "strict");
                return Some(p);
            }
            if path.ends_with(&format!("compare/{base}...{current}")) {
                return Some(
                    json!({"status":if mode=="rewritten"{"diverged"}else{"ahead"},"merge_base_commit":{"sha":base}}),
                );
            }
            if path.ends_with(&format!("compare/{base}...{tip}")) {
                return Some(
                    json!({"status":"diverged","merge_base_commit":{"sha":"d".repeat(40)},"files":[{"filename":"src/widget.swift"}]}),
                );
            }
            if path.contains("/pulls?") {
                return Some(if mode == "unexpected-pr" {
                    json!([{"number":7}])
                } else {
                    json!([])
                });
            }
            None
        });
        assert_eq!(
            result,
            matches!(mode, "unchanged" | "advanced").then(|| target.clone()),
            "{mode}"
        );
    }
}

#[cfg(test)]
pub(super) fn test_publication(
    state: &Snapshot,
    policy: &Policy,
    diff: &Value,
    run: u64,
    sha: &str,
) -> Option<Receipt> {
    Api{repo:BRADOS,base:INTEGRATION,fetch:|path:&str|match path.split_once("git/ref/heads/"){
    Some((_,name))=>Some(serde_json::json!({"ref":format!("refs/heads/{name}"),"object":{"type":"commit","sha":sha}})),
    None=>Some(diff.clone())}}.publication(policy,state,run,sha)
}
