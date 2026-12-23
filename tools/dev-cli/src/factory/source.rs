//! A consumer may have been approved on an older integration commit. Bind the
//! source once, before the first task, after reading every required inclusion.
use super::*;
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn requires_stable_tip_and_inclusion_of_every_dependency() {
        let root = "1".repeat(40);
        let dep = "2".repeat(40);
        let tip = "3".repeat(40);
        let inputs = BTreeSet::from([dep.clone()]);
        let probe = |lost: bool, moved: bool| {
            let mut reads = 0;
            verify_source("repo", "integration", &root, &inputs, |path| {
                if path == "repos/repo/git/ref/heads/integration" {
                    reads += 1;
                    return Some(
                        json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":if moved && reads>1 {&root}else{&tip}}}),
                    );
                }
                let oid = if path.contains(&root) { &root } else { &dep };
                assert_eq!(path, format!("repos/repo/compare/{oid}...{tip}"));
                Some(
                    json!({"status":if lost && oid==&dep {"diverged"}else{"ahead"},"merge_base_commit":{"sha":oid}}),
                )
            })
        };
        assert_eq!(probe(false, false), Some(tip.clone()));
        assert_eq!(probe(true, false), None);
        assert_eq!(probe(false, true), None);
        assert!(verify_source("repo", "main", &root, &inputs, |_| None).is_none());
    }
}

impl Snapshot {
    pub(super) fn needs_source(&self, id: u64) -> bool {
        let i = &self.issues[&id];
        self.bound_revision.get(&id) != Some(&i.revision)
            && i.tasks
                .values()
                .filter_map(|t| t.spec.contract.as_ref())
                .flat_map(|c| &c.inputs)
                .any(|d| matches!(d.output, OutputKind::Change | OutputKind::Integration))
    }

    pub(super) fn ready_to_bind(&self, id: u64) -> Option<BTreeSet<String>> {
        let i = self.issues.get(&id)?;
        if i.phase != Phase::Active
            || self.paused.contains(&id)
            || i.pr.is_some()
            || !self.needs_source(id)
            || i.tasks
                .values()
                .any(|t| t.last.is_some() || t.status != Status::Waiting)
            || self
                .runs
                .values()
                .any(|r| r.issue == id && r.stopped.is_none())
        {
            return None;
        }
        self.external_merges(id).filter(|m| !m.is_empty())
    }
}

pub(super) fn verify_source(
    repo: &str,
    branch: &str,
    head: &str,
    merges: &BTreeSet<String>,
    mut fetch: impl FnMut(&str) -> Option<serde_json::Value>,
) -> Option<String> {
    let path = format!("repos/{repo}/git/ref/heads/{branch}");
    let read = |v: serde_json::Value| {
        let sha = v["object"]["sha"].as_str()?;
        (v["ref"] == format!("refs/heads/{branch}")
            && v["object"]["type"] == "commit"
            && github::valid_sha(sha))
        .then(|| sha.to_owned())
    };
    let base = read(fetch(&path)?)?;
    for commit in merges.iter().map(String::as_str).chain([head]) {
        if commit == base {
            continue;
        }
        if !github::valid_sha(commit) {
            return None;
        }
        let cmp = fetch(&format!("repos/{repo}/compare/{commit}...{base}"))?;
        if cmp["status"] != "ahead" || cmp["merge_base_commit"]["sha"] != commit {
            return None;
        }
    }
    (read(fetch(&path)?)? == base).then_some(base)
}
