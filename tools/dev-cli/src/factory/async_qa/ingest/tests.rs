use super::*;
use crate::factory::{decide, fixtures};
use std::{fs, path::PathBuf};

struct Repo {
    _temp: tempfile::TempDir,
    path: PathBuf,
    previous: String,
}

impl Repo {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().to_owned();
        run_git(&path, &["init", "-q", "-b", "integration"]).unwrap();
        for (key, value) in [
            ("user.name", "Factory QA"),
            ("user.email", "factory-qa@example.invalid"),
            ("commit.gpgsign", "false"),
            ("core.hooksPath", "/dev/null"),
        ] {
            run_git(&path, &["config", key, value]).unwrap();
        }
        let previous =
            git_text(&path, &["rev-parse", "--is-shallow-repository"]).expect("repo readable");
        assert_eq!(previous.trim(), "false");
        let mut repo = Self {
            _temp: temp,
            path,
            previous: String::new(),
        };
        repo.previous = repo.commit("baseline", "baseline");
        repo
    }

    fn git(&self, args: &[&str]) -> String {
        git_text(&self.path, args).unwrap().trim().to_owned()
    }

    fn commit(&self, path: &str, label: &str) -> String {
        fs::write(self.path.join(path), label).unwrap();
        self.git(&["add", "--", path]);
        self.git(&["commit", "-qm", label]);
        self.git(&["rev-parse", "HEAD"])
    }

    fn feature(&self) -> (String, String) {
        self.git(&["checkout", "-qb", "feature"]);
        let head = self.commit("feature with\nnewline", "feature");
        self.git(&["checkout", "-q", "integration"]);
        self.git(&["merge", "--no-ff", "-qm", "merge", &head]);
        (head, self.git(&["rev-parse", "HEAD"]))
    }

    fn read(
        &self,
        snapshot: &Snapshot,
        tip: &str,
        maintenance: &BTreeSet<String>,
    ) -> Result<Vec<Commit>, String> {
        observe_with_snapshot(
            &self.path,
            snapshot,
            &self.previous,
            tip,
            maintenance,
            u64::MAX,
        )
    }
}

fn merged_issue(head: &str, merge: &str) -> Snapshot {
    let mut snapshot = decide(
        &Snapshot::default(),
        &fixtures::agree(1),
        &fixtures::policy(),
    )
    .unwrap()
    .state;
    let issue = snapshot.issues.get_mut(&1).unwrap();
    issue.head = head.into();
    issue.phase = Phase::Merged(merge.into());
    snapshot
}

#[test]
fn exact_history_preserves_maintenance_edges_and_feature_evidence() {
    let repo = Repo::new();
    let maintenance = repo.commit("docs", "documentation");
    let (head, merge) = repo.feature();
    let snapshot = merged_issue(&head, &merge);
    let trailing = repo.commit("more docs", "documentation 2");
    let allow = BTreeSet::from([maintenance.clone(), trailing.clone()]);
    let history = repo.read(&snapshot, &trailing, &allow).unwrap();

    assert_eq!(history.len(), 3);
    assert_eq!(history[0].first_parent, repo.previous);
    assert_eq!(history[0].oid, maintenance);
    assert!(history[0].obligations.is_empty());
    assert_eq!(history[1].first_parent, history[0].oid);
    assert_eq!(history[1].oid, merge);
    assert_eq!(
        history[1].tree,
        repo.git(&["rev-parse", &format!("{merge}^{{tree}}")])
    );
    let obligation = &history[1].obligations[0];
    assert_eq!(obligation.issue, 1);
    assert_eq!(obligation.intent, snapshot.issues[&1].intent);
    assert_eq!(obligation.intent_digest, snapshot.issues[&1].digest);
    assert_eq!(obligation.implementation_head, head);
    assert_eq!(
        obligation.paths,
        BTreeSet::from(["feature with\nnewline".into()])
    );
    assert_eq!(
        obligation.merged_at.to_string(),
        repo.git(&["show", "-s", "--format=%ct", &merge])
    );
    assert_eq!(history[2].first_parent, history[1].oid);
    assert_eq!(history[2].oid, trailing);
    assert!(history[2].obligations.is_empty());
}

#[test]
fn rejects_missing_or_ambiguous_merge_authority() {
    let repo = Repo::new();
    let (head, merge) = repo.feature();
    let mut snapshot = merged_issue(&head, &merge);
    let deny = BTreeSet::new();
    let overlap = BTreeSet::from([merge.clone()]);
    assert!(repo.read(&Snapshot::default(), &merge, &deny).is_err());
    assert!(repo.read(&snapshot, &merge, &overlap).is_err());

    snapshot.issues.insert(2, snapshot.issues[&1].clone());
    assert!(repo.read(&snapshot, &merge, &deny).is_err());
    snapshot.issues.remove(&2);

    snapshot.issues.get_mut(&1).unwrap().head = repo.previous.clone();
    assert!(repo.read(&snapshot, &merge, &deny).is_err());
    snapshot.issues.get_mut(&1).unwrap().head = head.clone();
    snapshot.issues.get_mut(&1).unwrap().intent.criteria.clear();
    assert!(repo.read(&snapshot, &merge, &deny).is_err());

    snapshot.issues.get_mut(&1).unwrap().phase = Phase::Merging;
    snapshot.pending.insert(
        "merge".into(),
        Effect::Merge {
            issue: 1,
            head,
            base: repo.previous.clone(),
            pr: "12".into(),
        },
    );
    assert!(repo.read(&snapshot, &merge, &overlap).is_err());
}

#[test]
fn rejects_side_branch_cursor_unknown_tip_bad_tree_and_future_commit() {
    let repo = Repo::new();
    let (head, merge) = repo.feature();
    let snapshot = merged_issue(&head, &merge);
    let read = |previous: &str, tip: &str, now: u64| {
        observe_with_snapshot(&repo.path, &snapshot, previous, tip, &BTreeSet::new(), now)
    };

    assert!(read(&head, &merge, u64::MAX).is_err());
    assert!(read(&merge, &repo.previous, u64::MAX).is_err());
    assert!(read(&repo.previous, &"c".repeat(40), u64::MAX).is_err());
    assert!(read(&repo.previous, "HEAD", u64::MAX).is_err());
    assert!(read(&repo.previous, &merge, 0).is_err());
    assert!(read(&repo.previous, &repo.previous, u64::MAX)
        .unwrap()
        .is_empty());

    let tree = commit_tree(&repo.path, &merge).unwrap();
    assert!(commit_tree(&repo.path, &tree).is_err());
    assert!(commit_tree(&repo.path, "--help").is_err());
    assert!(repo
        .read(&snapshot, &merge, &BTreeSet::from(["HEAD".into()]))
        .is_err());
}

#[test]
fn store_entrypoint_requires_the_verified_read_only_view() {
    let repo = Repo::new();
    let db = repo.path.join("factory.sqlite");
    let policy = fixtures::policy();
    let store = Store::open(&db, policy.clone()).unwrap();
    let before = store.snapshot().unwrap();
    let tip = repo.commit("docs", "maintenance");
    let allow = BTreeSet::from([tip.clone()]);
    let read = |policy: &Policy| {
        observe(
            &repo.path,
            &db,
            policy,
            &repo.previous,
            &tip,
            &allow,
            u64::MAX,
        )
    };

    assert_eq!(read(&policy).unwrap()[0].oid, tip);
    let mut incompatible = policy.clone();
    incompatible.idle += 1;
    assert!(read(&incompatible).is_err());
    assert_eq!(store.snapshot().unwrap(), before);
}
