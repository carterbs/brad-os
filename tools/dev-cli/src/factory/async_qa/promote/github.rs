//! Fixed-repository authenticated observations. GitHub's merge endpoint only
//! fences the head. A conditional writer for main requires a separately proven
//! base fence, so this adapter exposes observations only.
use super::{git, Commit, Pull, PullState, Remote};
use crate::factory::github::{self, valid_sha, BRADOS, CHECKS};
use serde_json::Value;
use std::{path::Path, time::Instant};

pub struct Github<'a, F> {
    get: F,
    local: Option<&'a Path>,
}

impl<'a> Github<'a, fn(&str) -> Option<Value>> {
    pub fn until(
        deadline: Instant,
        local: Option<&'a Path>,
    ) -> Github<'a, impl FnMut(&str) -> Option<Value>> {
        Github {
            get: move |path: &str| github::get(path, deadline),
            local,
        }
    }
}

impl<F: FnMut(&str) -> Option<Value>> Github<'_, F> {
    fn read(&mut self, path: &str) -> Result<Value, String> {
        (self.get)(&format!("repos/{BRADOS}/{path}"))
            .ok_or_else(|| "promotion observation unavailable".into())
    }
}

fn oid(value: &Value) -> Result<String, String> {
    value
        .as_str()
        .filter(|sha| valid_sha(sha))
        .map(str::to_owned)
        .ok_or_else(|| "invalid promotion object identity".into())
}

fn branch_path(branch: &str) -> Result<String, String> {
    if matches!(branch, "main" | "integration") {
        return Ok(branch.to_owned());
    }
    if branch.strip_prefix("factory/release-").is_some_and(|id| {
        id.len() == 64
            && id
                .bytes()
                .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
    }) {
        return Ok(branch.replace('/', "%2F"));
    }
    Err("invalid factory release branch".into())
}

impl<F: FnMut(&str) -> Option<Value>> Remote for Github<'_, F> {
    fn protection(&mut self) -> Result<String, String> {
        github::protection::cutover_digest(&mut self.get)
            .ok_or_else(|| "protected promotion policy changed".into())
    }

    fn tip(&mut self, branch: &str) -> Result<Option<String>, String> {
        let name = branch_path(branch)?;
        if matches!(branch, "main" | "integration") {
            return read_ref(&self.read(&format!("git/ref/heads/{name}"))?, branch).map(Some);
        }
        let rows = self.read(&format!("git/matching-refs/heads/{branch}"))?;
        match rows
            .as_array()
            .ok_or("invalid candidate ref listing")?
            .as_slice()
        {
            [] => Ok(None),
            [row] => read_ref(row, branch).map(Some),
            _ => Err("ambiguous candidate ref listing".into()),
        }
    }

    fn commit(&mut self, head: &str) -> Result<Commit, String> {
        if !valid_sha(head) {
            return Err("invalid candidate identity".into());
        }
        let v = match self.read(&format!("git/commits/{head}")) {
            Ok(v) => v,
            Err(error) => {
                return self
                    .local
                    .map_or(Err(error), |repo| git::object(repo, head))
            }
        };
        if v["sha"] != head {
            return Err("GitHub did not return the pinned candidate".into());
        }
        let parents = v["parents"]
            .as_array()
            .ok_or("invalid commit parents")?
            .iter()
            .map(|p| oid(&p["sha"]))
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Commit {
            tree: oid(&v["tree"]["sha"])?,
            parents,
        })
    }

    fn contains(&mut self, ancestor: &str, head: &str) -> Result<bool, String> {
        if !valid_sha(ancestor) || !valid_sha(head) {
            return Err("invalid promotion ancestry input".into());
        }
        if ancestor == head {
            return Ok(true);
        }
        let compare = match self.read(&format!("compare/{ancestor}...{head}")) {
            Ok(v) => v,
            Err(error) => {
                return self
                    .local
                    .map_or(Err(error), |repo| git::contains(repo, ancestor, head))
            }
        };
        match compare["status"].as_str() {
            Some("ahead") if compare["merge_base_commit"]["sha"] == ancestor => Ok(true),
            Some("behind" | "diverged") => Ok(false),
            _ => Err("ambiguous promotion ancestry".into()),
        }
    }

    fn pull(&mut self, branch: &str) -> Result<Option<Pull>, String> {
        let branch_path = branch_path(branch)?;
        if branch == "main" || branch == "integration" {
            return Err("expected factory release branch".into());
        }
        let rows = self.read(&format!(
            "pulls?state=all&head=carterbs%3A{branch_path}&per_page=100"
        ))?;
        let number = match rows
            .as_array()
            .ok_or("invalid promotion PR listing")?
            .as_slice()
        {
            [] => return Ok(None),
            [row] => row["number"]
                .as_u64()
                .filter(|n| *n > 0)
                .ok_or("invalid promotion PR number")?,
            _ => return Err("ambiguous promotion pull request".into()),
        };
        let v = self.read(&format!("pulls/{number}"))?;
        if v["number"] != number
            || v["base"]["ref"] != "main"
            || v["head"]["ref"] != branch
            || v["base"]["repo"]["full_name"] != BRADOS
            || v["head"]["repo"]["full_name"] != BRADOS
        {
            return Err("unexpected promotion pull request binding".into());
        }
        let state = match (v["state"].as_str(), v["merged"].as_bool()) {
            (Some("open"), Some(false)) => PullState::Open {
                clean: v["draft"] == false
                    && v["mergeable"] == true
                    && v["mergeable_state"] == "clean",
            },
            (Some("closed"), Some(false)) => PullState::Closed,
            (Some("closed"), Some(true)) => PullState::Merged(oid(&v["merge_commit_sha"])?),
            _ => return Err("unknown promotion pull request state".into()),
        };
        Ok(Some(Pull {
            number,
            base: oid(&v["base"]["sha"])?,
            head: oid(&v["head"]["sha"])?,
            state,
        }))
    }

    fn checks_passed(&mut self, head: &str) -> Result<bool, String> {
        if !valid_sha(head) {
            return Err("invalid CI candidate identity".into());
        }
        let v = self.read(&format!(
            "commits/{head}/check-runs?filter=latest&per_page=100"
        ))?;
        let rows = v["check_runs"]
            .as_array()
            .ok_or("invalid required check response")?;
        if v["total_count"].as_u64() != Some(rows.len() as u64) {
            return Err("required check response is incomplete".into());
        }
        Ok(CHECKS.iter().all(|name| {
            let mut matches = rows
                .iter()
                .filter(|r| r["name"] == *name && r["app"]["id"] == 15368);
            matches.next().is_some_and(|run| {
                run["head_sha"] == head
                    && run["status"] == "completed"
                    && run["conclusion"] == "success"
            }) && matches.next().is_none()
        }))
    }
}

fn read_ref(row: &Value, branch: &str) -> Result<String, String> {
    if row["ref"] != format!("refs/heads/{branch}") || row["object"]["type"] != "commit" {
        return Err("unexpected candidate ref".into());
    }
    oid(&row["object"]["sha"])
}

#[cfg(test)]
mod tests;
