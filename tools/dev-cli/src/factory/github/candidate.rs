//! Typed Code workers publish a candidate under their own operation. Check
//! and Publish both verify the same remote objects before advancing the DAG.
use super::*;
use crate::factory::{Issue, Task};
use std::path::Path;
#[cfg(test)]
mod tests;

fn files(diff: &Value) -> Option<&[Value]> {
    let files = diff["files"].as_array()?;
    (files.len() < 300).then_some(files)
}

pub(super) fn valid_path(path: &str) -> bool {
    !path.contains(['\\', ':'])
        && !path.chars().any(char::is_control)
        && path
            .split('/')
            .all(|v| !v.is_empty() && !matches!(v, "." | "..") && !v.eq_ignore_ascii_case(".git"))
}
fn within(task: &Task, path: &str) -> bool {
    valid_path(path)
        && task
            .spec
            .paths
            .iter()
            .any(|root| Path::new(path).starts_with(root))
}

fn names(f: &Value) -> Option<(&str, Option<&str>)> {
    let path = f["filename"].as_str()?;
    let previous = if f["status"] == "renamed" || f.get("previous_filename").is_some() {
        Some(f["previous_filename"].as_str()?)
    } else {
        None
    };
    Some((path, previous))
}

// The second parent is the protected baseline. Never use a merge commit's
// first-parent diff as the worker's authority to overwrite unrelated code.
fn preserved(
    i: &Issue,
    owner: &Task,
    old: &Value,
    new: &Value,
    incoming: &Value,
    first_parent: &Value,
) -> bool {
    let unchanged = |diff: &Value, original: bool| {
        let mut independent = BTreeMap::new();
        let mut seen = BTreeSet::new();
        for f in files(diff)? {
            let (path, previous) = names(f)?;
            if !seen.insert(path) {
                return None;
            }
            let owns = |t: &Task| within(t, path) && previous.is_none_or(|v| within(t, v));
            if owns(owner) {
                continue;
            }
            // A pre-migration writer could include the generated workspace
            // lock despite having scope only for the package. It may take the
            // protected lock verbatim. Any change or rename in the final
            // delta must still have its own owner. Never drop sibling work.
            if original
                && path == "Cargo.lock"
                && previous.is_none()
                && f["status"] == "modified"
                && within(owner, "factory/mcp/Cargo.toml")
                && i.tasks
                    .values()
                    .filter(|t| t.spec.kind == Kind::Code)
                    .count()
                    == 1
                && !files(new)?.iter().any(|edit| {
                    edit["filename"] == "Cargo.lock" || edit["previous_filename"] == "Cargo.lock"
                })
            {
                continue;
            }
            if !i.tasks.values().any(|t| {
                t.spec.kind == Kind::Code
                    && matches!(t.status, Status::Satisfied(_))
                    && t.spec.key != owner.spec.key
                    && owns(t)
            }) {
                return None;
            }
            let touched = |p: &str| p == path || previous == Some(p);
            // Matching blob IDs alone do not rule out file-mode changes.
            // Sibling files must also be untouched relative to the first parent.
            for edit in files(incoming)?.iter().chain(files(first_parent)?) {
                let (new, old) = names(edit)?;
                if touched(new) || old.is_some_and(touched) {
                    return None;
                }
            }
            independent.insert(
                path.to_owned(),
                (
                    previous.map(str::to_owned),
                    oid(&f["sha"])?.to_owned(),
                    f["status"].as_str()?.to_owned(),
                ),
            );
        }
        Some(independent)
    };
    let (Some(before), Some(after)) = (unchanged(old, true), unchanged(new, false)) else {
        return false;
    };
    before == after && files(new).is_some_and(|rows| rows.len() > after.len())
}

fn resolution_evidence(commit: &Value) -> Option<()> {
    qa_record(commit)?;
    let message = commit["message"].as_str()?;
    let trailer = |prefix: &str| {
        let mut values = message.lines().filter_map(|line| line.strip_prefix(prefix));
        let value = values.next()?;
        values.next().is_none().then_some(value)
    };
    let log = trailer("QA-Log: ")?;
    (log.len() == 64
        && log
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        && trailer("QA-Resolution: ")?.trim().len() >= 24)
        .then_some(())
}

impl<F: FnMut(&str) -> Option<Value>> Api<'_, F> {
    fn verified_merge(&mut self, i: &Issue, owner: &Task, base: &str, sha: &str) -> Option<bool> {
        if self.repo != BRADOS || self.base != INTEGRATION || base == i.head {
            return Some(false);
        }
        let protection = protection::integration(&mut self.fetch)?;
        let tip = self.tip(INTEGRATION)?;
        if base != tip
            && (protection["required_status_checks"]["strict"] != false
                || self.relation(base, &tip)? != "ahead")
        {
            return Some(false);
        }
        let prior = self.read(&format!("compare/{base}...{}", i.head))?;
        let incoming = self.read(&format!("compare/{}...{base}", i.head))?;
        let root = oid(&prior["merge_base_commit"]["sha"])?;
        let valid = matches!(
            (prior["status"].as_str()?, incoming["status"].as_str()?),
            ("diverged", "diverged") | ("behind", "ahead")
        ) && incoming["merge_base_commit"]["sha"] == root
            && root != base
            && (root == i.head) == (prior["status"] == "behind");
        if !valid {
            return Some(false);
        }
        // A side branch merged into today's protected tip can be an
        // ancestor of that tip yet predate the issue's last shared base.
        if base != tip {
            let current = self.read(&format!("compare/{tip}...{}", i.head))?;
            if oid(&current["merge_base_commit"]["sha"])? != root {
                return Some(false);
            }
        }
        let first = self.read(&format!("compare/{}...{sha}", i.head))?;
        let combined = self.read(&format!("compare/{base}...{sha}"))?;
        if first["status"] != "ahead"
            || first["merge_base_commit"]["sha"] != i.head
            || combined["status"] != "ahead"
            || combined["merge_base_commit"]["sha"] != base
            || !preserved(i, owner, &prior, &combined, &incoming, &first)
        {
            return Some(false);
        }
        (self.tip(INTEGRATION)? == tip).then_some(true)
    }

    pub(super) fn candidate(
        &mut self,
        p: &Policy,
        s: &Snapshot,
        run: u64,
        parent: &str,
        expected: Option<&str>,
    ) -> Option<Receipt> {
        let r = s.runs.get(&run)?;
        let i = s.issues.get(&r.issue)?;
        let t = i.tasks.get(&r.key)?;
        if !(i.phase == Phase::Active || (expected.is_some() && i.phase == Phase::Cancelling))
            || i.head != parent
            || (expected.is_none() && s.paused.contains(&r.issue))
            || s.recovering.contains(&run)
            || t.spec.kind != Kind::Code
            || t.status
                != if expected.is_some() {
                    Status::Integrating(run)
                } else {
                    Status::Checking(run)
                }
        {
            return None;
        }
        let fail = |message: &str| Some(Receipt::Failed(message.to_owned()));
        let Some(proof) = s.checked_proof(run) else {
            return fail("missing or invalid task evidence");
        };
        let task_ref = format!("factory/task-{}-{run}", r.issue);
        let issue_ref = format!("factory/issue-{}", r.issue);
        let sha = self.tip(&task_ref)?;
        if expected.is_some_and(|v| sha != v) {
            return None;
        }
        let commit = self.read(&format!("git/commits/{sha}"))?;
        if commit["sha"] != sha {
            return None;
        }
        if proof.tree.as_deref() != oid(&commit["tree"]["sha"]) {
            return fail("tested tree differs from published candidate");
        }
        if (self.repo == BRADOS || t.spec.rationale == WORKER_QA) && qa_record(&commit).is_none() {
            return fail("missing worker QA evidence for published tree");
        }
        let origin = self.origin(s, run, parent, &sha, commit)?;
        let parents = origin.commit["parents"].as_array()?;
        let Some(actual) = parents.first().and_then(|v| oid(&v["sha"])) else {
            return fail("expected a candidate with an issue parent");
        };
        if actual != parent && !origin.retained {
            // A sibling can already have published before its own check
            // was consumed. Only that specific publication can unblock us.
            for sibling in i.tasks.values() {
                if let Status::Checking(peer) | Status::Assigned(peer) = sibling.status {
                    if peer != run
                        && sibling.spec.kind == Kind::Code
                        && self
                            .tip(&format!("factory/task-{}-{peer}", r.issue))
                            .as_deref()
                            == Some(actual)
                    {
                        return None;
                    }
                }
            }
            return fail("rebuild candidate with the current issue head as its first parent");
        }
        if !matches!(self.relation(&proof.head, parent)?, "ahead" | "identical") {
            return fail("issue head diverged from the assigned source");
        }
        let publication = match parents.as_slice() {
            [_] => self.publication(p, s, run, &origin.sha)?,
            [_, second] => {
                if resolution_evidence(&origin.commit).is_none() {
                    return fail("missing combined tree verification or resolution evidence");
                }
                // Compare both histories from the verified first parent. The
                // assigned source and the issue remain unchanged until Publish.
                let mut original = i.clone();
                original.head = actual.into();
                if !self.verified_merge(&original, t, oid(&second["sha"])?, &origin.sha)? {
                    return fail("verify both merge parents and preserve the approved delta against protected integration");
                }
                Receipt::Published(sha.clone())
            }
            _ => return fail("unexpected candidate parent count"),
        };
        if matches!(publication, Receipt::Failed(_)) {
            return Some(publication);
        }
        let issue_tip = self.tip(&issue_ref)?;
        if !origin.refs.is_empty() && issue_tip != sha {
            return fail("resubmitted candidate is no longer the issue tip");
        }
        for (name, original) in &origin.refs {
            if self.tip(name)? != *original {
                return None;
            }
        }
        if issue_tip == parent || issue_tip == actual {
            return fail("task branch exists but issue head did not advance");
        }
        let included = self.relation(&sha, &issue_tip)?;
        if self.tip(&task_ref)? != sha || self.tip(&issue_ref)? != issue_tip {
            return None;
        }
        if !matches!(included, "ahead" | "identical") {
            return (included == "diverged" && self.contains(&issue_tip, parent)).then(|| {
                Receipt::Failed(
                    "another writer advanced the issue head; rebuild and verify on its current tip"
                        .into(),
                )
            });
        }
        Some(if expected.is_some() {
            publication
        } else {
            Receipt::Verified {
                candidate: Some(sha),
            }
        })
    }
}

// An exact task-ref 404 is never sufficient. For first publication, an
// absent issue ref is acceptable only if we can also observe the base and
// conclusively exclude an existing issue branch.
pub(super) fn missing(
    repo: &str,
    base: &str,
    s: &Snapshot,
    run: u64,
    parent: &str,
    issue_missing: bool,
    mut get: impl FnMut(&str) -> Result<Value, &'static str>,
) -> Result<Option<Receipt>, String> {
    let r = &s.runs[&run];
    let i = &s.issues[&r.issue];
    if !valid_sha(parent) || parent != i.head || s.checked_proof(run).is_none() {
        return Err(GH_HIDDEN.into());
    }
    let refs = format!("repos/{repo}/git");
    let issue = format!("factory/issue-{}", r.issue);
    let matches = |v: &Value, name: &str| {
        v["ref"] == format!("refs/heads/{name}")
            && v["object"]["type"] == "commit"
            && oid(&v["object"]["sha"]).is_some()
    };
    match get(&format!("{refs}/ref/heads/{issue}")) {
        Ok(v) if !issue_missing && matches(&v, &issue) && v["object"]["sha"] == parent => {}
        Err(GH_HIDDEN)
            if i.pr.is_none()
                && !i.tasks.values().any(|t| {
                    t.spec.kind == Kind::Code && matches!(t.status, Status::Satisfied(_))
                }) =>
        {
            if !matches(&get(&format!("{refs}/ref/heads/{base}"))?, base)
                || !get(&format!("{refs}/matching-refs/heads/{issue}"))?
                    .as_array()
                    .is_some_and(Vec::is_empty)
            {
                return Err(GH_HIDDEN.into());
            }
        }
        Err(e) => return Err(e.into()),
        _ => return Err(GH_HIDDEN.into()),
    }
    if issue_missing {
        return Ok(Some(Receipt::Failed(
            "task branch exists but the issue branch was never published".into(),
        )));
    }
    if !get(&format!(
        "{refs}/matching-refs/heads/factory/task-{}-{run}",
        r.issue
    ))?
    .as_array()
    .is_some_and(Vec::is_empty)
    {
        return Err(GH_HIDDEN.into());
    }
    Ok(Some(Receipt::Failed(GH_MISSING.into())))
}

pub(super) fn approved_delta(i: &Issue, history: &Value) -> bool {
    history["status"] == "diverged"
        && oid(&history["merge_base_commit"]["sha"]).is_some()
        && files(history).is_some_and(|rows| {
            !rows.is_empty()
                && rows.iter().all(|f| {
                    names(f).is_some_and(|(path, old)| {
                        i.tasks.values().any(|t| {
                            t.spec.kind == Kind::Code
                                && matches!(t.status, Status::Satisfied(_))
                                && within(t, path)
                                && old.is_none_or(|v| within(t, v))
                        })
                    })
                })
        })
}
