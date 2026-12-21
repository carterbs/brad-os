//! Host-reviewed first publications made on a later protected base.
use super::*;
use crate::factory::Issue;

use sha2::{Digest, Sha256};
pub(in crate::factory) fn reviewed(
    i: &Issue,
    issue: u64,
    head: &str,
    tree: &str,
    location: impl Fn(u64) -> PathBuf,
) -> Result<(), String> {
    for t in i.tasks.values().filter(|t| t.spec.kind == Kind::Code) {
        if let Status::Satisfied(run) = t.status {
            let path = location(run);
            if path.try_exists().map_err(|e| e.to_string())?
                && !Verified::read(&path).is_some_and(|v| v.matches_merge(issue, run, head, tree))
            {
                return Err("refresh differs from reviewed publication".into());
            }
        }
    }
    Ok(())
}
use std::path::{Path, PathBuf};
#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(in crate::factory) struct Verified {
    issue: u64,
    run: u64,
    head: String,
    parent: String,
    candidate: String,
    after_issue: u64,
    base_tree: String,
    tested_tree: String,
    until: u64,
    log_digest: String,
}

pub(in crate::factory) fn path(run: u64) -> PathBuf {
    Path::new(crate::factory::service::identity::ROOT)
        .join("private/verified-publications")
        .join(format!("{run}.json"))
}

impl Verified {
    pub(in crate::factory) fn read(path: &Path) -> Option<Self> {
        let metadata = path.symlink_metadata().ok()?;
        if !metadata.is_file() || metadata.len() > 8192 {
            return None;
        }
        let v: Self = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
        let log = path.with_extension("log");
        let m = log.symlink_metadata().ok()?;
        (m.is_file()
            && (1..=1048576).contains(&m.len())
            && v.log_digest == format!("{:x}", Sha256::digest(std::fs::read(log).ok()?))
            && [
                &v.head,
                &v.parent,
                &v.candidate,
                &v.base_tree,
                &v.tested_tree,
            ]
            .iter()
            .all(|v| valid_sha(v)))
        .then_some(v)
    }
    pub(in crate::factory) fn matches_merge(
        &self,
        issue: u64,
        run: u64,
        head: &str,
        tree: &str,
    ) -> bool {
        self.issue == issue && self.run == run && self.candidate == head && self.tested_tree == tree
    }
    pub(super) fn admit<F: FnMut(&str) -> Option<Value>>(
        &self,
        api: &mut Api<'_, F>,
        s: &Snapshot,
        run: u64,
        actual: &str,
        candidate: &str,
        now: u64,
    ) -> bool {
        let Some(Phase::Merged(tip)) = s.issues.get(&self.after_issue).map(|i| &i.phase) else {
            return false;
        };
        let r = &s.runs[&run];
        now < self.until
            && self.issue == r.issue
            && self.run == run
            && self.head == s.issues[&r.issue].head
            && self.parent == actual
            && self.candidate == candidate
            && s.issues[&r.issue].tasks[&r.key].last == Some(run)
            && !s.attention.contains(&run)
            && api.tip(INTEGRATION).as_ref() == Some(tip)
            && api
                .read(&format!("git/commits/{tip}"))
                .is_some_and(|v| v["sha"] == *tip && v["tree"]["sha"] == self.base_tree)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn admission_requires_reviewed_tree_and_predecessor_delivery() {
        let mut s = super::super::tests::check();
        let a = "a".repeat(40);
        let b = "b".repeat(40);
        let c = "c".repeat(40);
        let d = "d".repeat(40);
        let e = "e".repeat(40);
        let mut previous = s.issues[&1].clone();
        previous.phase = Phase::Merged(d.clone());
        s.issues.insert(9, previous);
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("2.json");
        let log = path.with_extension("log");
        std::fs::write(&log, "proof").unwrap();
        let record = json!({"issue":1,"run":2,"head":a,"parent":c,"candidate":b,"after_issue":9,"base_tree":e,"tested_tree":a,"until":50,"log_digest":format!("{:x}", Sha256::digest(b"proof"))});
        std::fs::write(&path, record.to_string()).unwrap();
        let v = Verified::read(&path).unwrap();
        let mut api = Api {
            repo: BRADOS,
            base: INTEGRATION,
            fetch: |p: &str| {
                if p.ends_with("/git/ref/heads/integration") {
                    Some(json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":d}}))
                } else if p.ends_with(&format!("/git/commits/{d}")) {
                    Some(json!({"sha":d,"tree":{"sha":e}}))
                } else {
                    None
                }
            },
        };
        assert!(v.admit(&mut api, &s, 2, &c, &b, 49));
        assert!(!v.admit(&mut api, &s, 2, &c, &b, 50));
        assert!(!v.admit(&mut api, &s, 2, &c, &e, 49));
        assert!(!v.admit(&mut api, &s, 2, &a, &b, 49));
        assert!(v.matches_merge(1, 2, &b, &a));
        assert!(!v.matches_merge(1, 2, &b, &c));
        s.issues.get_mut(&9).unwrap().phase = Phase::Active;
        assert!(!v.admit(&mut api, &s, 2, &c, &b, 49));
        let i = s.issues.get_mut(&1).unwrap();
        i.tasks
            .values_mut()
            .find(|t| t.spec.kind == Kind::Code)
            .unwrap()
            .status = Status::Satisfied(2);
        assert!(reviewed(i, 1, &b, &a, |_| path.clone()).is_ok());
        assert!(reviewed(i, 1, &b, &c, |_| path.clone()).is_err());
        std::fs::write(log, "modified").unwrap();
        assert!(reviewed(i, 1, &b, &a, |_| path.clone()).is_err());
        std::fs::write(&path, "{}").unwrap();
        assert!(Verified::read(&path).is_none());
    }
}
