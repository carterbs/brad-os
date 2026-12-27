//! The trusted required QA context is issued on GitHub's test merge object.
//! If main or the PR head changes, the required result is absent from the
//! replacement test merge and from the source head.
use super::{github, oid, valid_sha, Commit, Github, Pull, PullState, Remote, BRADOS};
use crate::factory::{
    async_qa::promote::{Action, PairGate, RemoteWriter, Target},
    hash,
};
use serde_json::{json, Value};
use std::{path::Path, time::Instant};

mod transport;

use github::protection::CANDIDATE_CHECK as CHECK;
const MAIN_PROTECTION: &str = "branches/main/protection";
type Read<'a> = Box<dyn FnMut(&str) -> Option<Value> + 'a>;
type Write<'a> = Box<dyn FnMut(Mutation) -> Result<(), String> + 'a>;

#[derive(Debug, PartialEq, Eq)]
enum Mutation {
    Publish {
        head: String,
        branch: String,
    },
    Api {
        method: &'static str,
        path: String,
        body: Value,
    },
}

pub struct GithubWriter<'a> {
    read: Github<'a, Read<'a>>,
    write: Write<'a>,
    app_id: u64,
    slug: String,
}

impl<'a> GithubWriter<'a> {
    pub fn open(
        repo: &'a Path,
        credentials: &'a Path,
        app_id: u64,
        slug: &str,
        deadline: Instant,
    ) -> Result<Self, String> {
        transport::validate(repo, credentials, app_id, slug, deadline)?;
        Ok(Self {
            read: Github {
                get: Box::new(move |path| transport::get(credentials, path, transport::run)),
                local: Some(repo),
            },
            write: Box::new(move |request| {
                transport::send(repo, credentials, request, transport::run)
            }),
            app_id,
            slug: slug.into(),
        })
    }

    pub fn provider_ready(&mut self) -> Result<(), String> {
        self.protection().map(|_| ())
    }

    fn current(&mut self, target: &Target, branch: &str, pull: &Pull) -> Result<(), String> {
        if self.tip("main")?.as_deref() != Some(&target.predecessor)
            || self.tip(branch)?.as_deref() != Some(&target.head)
            || self.pull(branch)?.as_ref() != Some(pull)
        {
            return Err("protected base, candidate or pull request changed".into());
        }
        Ok(())
    }

    fn observe_pair(
        &mut self,
        target: &Target,
        pull: &Pull,
        evidence: Option<&str>,
    ) -> Result<PairGate, String> {
        let branch = target.branch()?;
        if pull.head != target.head
            || pull.base != target.predecessor
            || !matches!(pull.state, PullState::Open { .. })
        {
            return Err("pull request no longer matches the tested candidate pair".into());
        }
        let pr = self.read.read(&format!("pulls/{}", pull.number))?;
        if pr["number"] != pull.number
            || pr["head"]["sha"] != target.head
            || pr["base"]["sha"] != target.predecessor
            || pr["base"]["ref"] != "main"
            || pr["head"]["ref"] != branch
            || pr["state"] != "open"
            || pr["base"]["repo"]["full_name"] != BRADOS
            || pr["head"]["repo"]["full_name"] != BRADOS
            || pr["draft"] != false
            || pr["merged"] != false
        {
            return Err("promotion PR head, base or repository changed".into());
        }
        if pr["mergeable"] != true || pr["merge_commit_sha"].is_null() {
            return Ok(PairGate::Await);
        }
        let merge = oid(&pr["merge_commit_sha"])?;
        if merge == target.head
            || merge == target.predecessor
            || self.commit(&merge)?
                != (Commit {
                    tree: target.tree.clone(),
                    parents: vec![target.predecessor.clone(), target.head.clone()],
                })
        {
            return Err("GitHub test merge differs from the certified commit pair or tree".into());
        }
        let review = (self.read.get)(&format!("review:{}", pull.number))
            .ok_or("GitHub approval decision unavailable")?;
        if review["number"] != pull.number
            || review["headRefOid"] != target.head
            || review["baseRefOid"] != target.predecessor
            || review["isDraft"] != false
        {
            return Err("approval decision does not match the tested commit pair".into());
        }
        match review["reviewDecision"].as_str() {
            Some("APPROVED") => (),
            Some("REVIEW_REQUIRED" | "CHANGES_REQUESTED") => return Ok(PairGate::Await),
            _ => return Err("unrecognized GitHub approval decision".into()),
        }
        let connection = &review["latestOpinionatedReviews"];
        let reviews = connection["nodes"]
            .as_array()
            .ok_or("current GitHub reviews unavailable")?;
        if connection["totalCount"].as_u64() != Some(reviews.len() as u64) {
            return Err("current GitHub review listing is incomplete".into());
        }
        if !reviews.iter().any(|review| {
            review["state"] == "APPROVED"
                && review["commit"]["oid"] == target.head
                && review["authorCanPushToRepository"] == true
        }) {
            return Ok(PairGate::Await);
        }
        // GitHub can fall back to head checks. Never accept a check or
        // commit status with the required QA name on that source commit.
        let head_checks = self.qa_checks(&target.head)?;
        if !head_checks.is_empty()
            || self.has_qa_status(&target.head)?
            || self.has_qa_status(&merge)?
        {
            return Err(
                "factory QA context must only be issued on the test merge as a check run".into(),
            );
        }
        let merge_checks = self.qa_checks(&merge)?;
        let external = evidence.map(|digest| hash(&(target, &merge, digest)));
        match merge_checks.as_slice() {
            [] => Ok(PairGate::Publish(merge)),
            [run]
                if run["app"]["id"] == self.app_id
                    && run["app"]["slug"] == self.slug
                    && run["head_sha"] == merge
                    && run["external_id"].as_str().is_some_and(|id| {
                        digest(id) && external.as_ref().is_none_or(|expected| id == expected)
                    }) =>
            {
                if run["status"] == "completed" && run["conclusion"] == "success" {
                    Ok(PairGate::Passed)
                } else {
                    Ok(PairGate::Await)
                }
            }
            _ => Err("factory QA test merge check is stale or ambiguous".into()),
        }
    }

    fn qa_checks(&mut self, commit: &str) -> Result<Vec<Value>, String> {
        let reply = self.read.read(&format!(
            "commits/{commit}/check-runs?filter=all&per_page=100"
        ))?;
        Ok(complete_rows(reply, "check_runs")?
            .into_iter()
            .filter(|check| {
                check["name"]
                    .as_str()
                    .is_some_and(|name| name.eq_ignore_ascii_case(CHECK))
            })
            .collect())
    }

    fn has_qa_status(&mut self, commit: &str) -> Result<bool, String> {
        let reply = self
            .read
            .read(&format!("commits/{commit}/status?per_page=100"))?;
        Ok(complete_rows(reply, "statuses")?.iter().any(|row| {
            row["context"]
                .as_str()
                .is_some_and(|context| context.eq_ignore_ascii_case(CHECK))
        }))
    }

    fn request(&mut self, method: &'static str, path: String, body: Value) -> Result<(), String> {
        (self.write)(Mutation::Api {
            method,
            path: format!("repos/{BRADOS}/{path}"),
            body,
        })
    }
}

fn digest(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
}

fn complete_rows(value: Value, field: &str) -> Result<Vec<Value>, String> {
    let rows = value[field]
        .as_array()
        .ok_or("invalid GitHub check or status result")?;
    if value["total_count"].as_u64() != Some(rows.len() as u64) {
        return Err("incomplete GitHub check or status result".into());
    }
    Ok(rows.clone())
}

impl Remote for GithubWriter<'_> {
    fn protection(&mut self) -> Result<String, String> {
        let repo =
            (self.read.get)(&format!("repos/{BRADOS}")).ok_or("repository settings unavailable")?;
        if repo["full_name"] != BRADOS
            || repo["archived"] != false
            || repo["allow_merge_commit"] != true
            || repo["allow_rebase_merge"] != false
            || repo["allow_squash_merge"] != false
            || repo["allow_auto_merge"] != false
        {
            return Err(
                "protected promotion requires merge commits and disabled auto-merge".into(),
            );
        }
        let protection = self.read.read(MAIN_PROTECTION)?;
        let checks = protection["required_status_checks"]["checks"]
            .as_array()
            .ok_or("required check policy unavailable")?;
        let mut matching = checks.iter().filter(|row| row["context"] == CHECK);
        let qa_policy = matching
            .next()
            .ok_or("main does not require the factory test merge check")?;
        if qa_policy["app_id"] != self.app_id || matching.next().is_some() {
            return Err(
                "required factory test merge check is not bound to the dedicated GitHub App".into(),
            );
        }
        let path = format!("repos/{BRADOS}/{MAIN_PROTECTION}");
        let existing = github::protection::cutover_digest(|p| {
            if p == path {
                Some(protection.clone())
            } else {
                (self.read.get)(p)
            }
        })
        .ok_or(
            "protected main must retain strict checks, PR approval and administrator enforcement",
        )?;
        Ok(hash(&(existing, qa_policy, self.app_id, &self.slug)))
    }

    fn tip(&mut self, branch: &str) -> Result<Option<String>, String> {
        self.read.tip(branch)
    }
    fn commit(&mut self, sha: &str) -> Result<Commit, String> {
        self.read.commit(sha)
    }
    fn contains(&mut self, ancestor: &str, head: &str) -> Result<bool, String> {
        self.read.contains(ancestor, head)
    }
    fn pull(&mut self, branch: &str) -> Result<Option<Pull>, String> {
        self.read.pull(branch)
    }
    fn checks_passed(&mut self, head: &str) -> Result<bool, String> {
        self.read.checks_passed(head)
    }

    fn merge_pair(
        &mut self,
        target: &Target,
        pull: &Pull,
        evidence: &str,
    ) -> Result<PairGate, String> {
        if !digest(evidence) {
            return Err("invalid independently verified QA receipt digest".into());
        }
        self.observe_pair(target, pull, Some(evidence))
    }
}

impl RemoteWriter for GithubWriter<'_> {
    fn send(&mut self, action: &Action) -> Result<(), String> {
        let target = match action {
            Action::PublishRef(target)
            | Action::OpenPull(target)
            | Action::AuthorizeMerge { target, .. }
            | Action::MergePull { target, .. } => target,
        };
        let branch = target.branch()?;
        let policy = self.protection()?;
        if self.tip("main")?.as_deref() != Some(&target.predecessor)
            || self.commit(&target.head)?.tree != target.tree
            || !self.contains(&target.predecessor, &target.head)?
        {
            return Err("protected main or candidate changed before GitHub write".into());
        }
        match action {
            Action::PublishRef(_) => {
                if self.tip(&branch)?.is_some() || self.pull(&branch)?.is_some() {
                    return Err("candidate branch or PR already exists".into());
                }
                (self.write)(Mutation::Publish {
                    head: target.head.clone(),
                    branch,
                })
            }
            Action::OpenPull(_) => {
                if self.tip(&branch)?.as_deref() != Some(&target.head)
                    || self.pull(&branch)?.is_some()
                {
                    return Err("candidate branch or PR changed before publication".into());
                }
                self.request(
                    "POST",
                    "pulls".into(),
                    json!({
                        "base": "main",
                        "head": branch,
                        "title": format!("BradOS release candidate {}", target.candidate_id),
                        "maintainer_can_modify": false,
                    }),
                )
            }
            Action::AuthorizeMerge {
                number,
                protection,
                test_merge,
                evidence_digest,
                ..
            } => {
                let pull = self.pull(&branch)?.ok_or("candidate PR missing")?;
                if *protection != policy
                    || pull.number != *number
                    || !digest(evidence_digest)
                    || !self.checks_passed(&target.head)?
                    || self.observe_pair(target, &pull, Some(evidence_digest))?
                        != PairGate::Publish(test_merge.clone())
                    || !valid_sha(test_merge)
                    || test_merge == &target.head
                    || test_merge == &target.predecessor
                {
                    return Err("protected test merge check preconditions changed".into());
                }
                self.current(target, &branch, &pull)?;
                self.request(
                    "POST",
                    "check-runs".into(),
                    json!({
                        "name": CHECK,
                        "head_sha": test_merge,
                        "external_id": hash(&(target, test_merge, evidence_digest)),
                        "status": "completed",
                        "conclusion": "success",
                    }),
                )
            }
            Action::MergePull {
                number, protection, ..
            } => {
                let pull = self.pull(&branch)?.ok_or("candidate PR missing")?;
                if *protection != policy
                    || pull.number != *number
                    || pull.state != (PullState::Open { clean: true })
                    || !self.checks_passed(&target.head)?
                    || self.observe_pair(target, &pull, None)? != PairGate::Passed
                {
                    return Err("required CI, independent review or test merge QA changed".into());
                }
                self.current(target, &branch, &pull)?;
                self.request(
                    "PUT",
                    format!("pulls/{number}/merge"),
                    json!({
                        "sha": target.head, "merge_method": "merge"
                    }),
                )
            }
        }
    }
}

#[cfg(test)]
mod tests;
