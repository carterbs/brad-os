use super::*;
use crate::factory::promotion::MainQaClearance;
use std::os::unix::fs::{symlink, PermissionsExt};

struct Certified {
    _dir: tempfile::TempDir,
    config: Config,
    remote: String,
    record: MainQaClearance,
    previous: String,
}

impl Certified {
    fn new() -> Self {
        let (dir, mut c, remote) = repository();
        let previous = git(&c.root, &["rev-parse", "HEAD"]);
        let feature = advance(&c, &remote);
        let clearance = dir.path().join("certified");
        fs::create_dir(&clearance).unwrap();
        fs::set_permissions(&clearance, fs::Permissions::from_mode(0o700)).unwrap();
        c.certified_main = Some(clearance.canonicalize().unwrap());
        git(&c.root, &["checkout", "-qb", "main", &previous]);
        git(&c.root, &["merge", "--no-ff", "-m", "promote", &feature]);
        git(&c.root, &["push", &remote, "main"]);
        let record = MainQaClearance {
            repository: c.repository.clone(),
            commit: git(&c.root, &["rev-parse", "HEAD"]),
            tree: git(&c.root, &["rev-parse", "HEAD^{tree}"]),
            candidate: feature,
            evidence_digest: "a".repeat(64),
        };
        Self {
            _dir: dir,
            config: c,
            remote,
            record,
            previous,
        }
    }

    fn record_path(&self) -> PathBuf {
        self.config
            .certified_main
            .as_ref()
            .unwrap()
            .join(format!("{}.json", self.record.commit))
    }

    fn store(&self) {
        save(
            self.config.certified_main.as_ref().unwrap(),
            &self.record_path(),
            &self.record,
        )
        .unwrap();
    }

    fn no_tags(&self) {
        assert!(git(&self.config.root, &["ls-remote", "--tags", &self.remote]).is_empty());
    }

    fn tick(
        &self,
        execute: bool,
        send: impl FnOnce(&str, &Source, Option<&str>) -> Result<Receipt, String>,
    ) -> Result<Value, String> {
        cycle(
            &self.config,
            &self.remote,
            execute,
            || Ok(observed(std::slice::from_ref(&self.record.candidate), true)),
            |sha| {
                assert_eq!(sha, &self.record.commit);
                Ok(true)
            },
            send,
        )
    }
}

#[test]
fn exact_certified_main_counts_merges_behind_the_promotion_parent() {
    let f = Certified::new();
    assert!(f.tick(true, never).unwrap_err().contains("clearance"));
    f.no_tags();
    f.store();
    let history = merge_history(&f.config, &f.remote, &f.previous, &f.record.commit).unwrap();
    assert!(history.lines().any(|sha| sha == f.record.candidate));
    let plan = f.tick(false, never).unwrap();
    assert_eq!(plan["main"], f.record.commit);
    assert_eq!(plan["issues"], 1);
    assert_eq!(plan["state"], "ready");
    f.no_tags();
    let r = f.tick(true, |tag, source, clearance| {
        let mut apple = super::super::super::tests::Apple::default();
        deliver(
            &f.config,
            tag,
            &mut apple,
            || {
                super::super::authorized_source(
                    &f.config,
                    &f.remote,
                    tag,
                    Some((source, clearance)),
                )
            },
            |sha| {
                assert_eq!(sha, f.record.commit);
                Ok(())
            },
            |_, _| {
                let ipa = f.config.directory.join("fake.ipa");
                fs::write(&ipa, b"fake export").unwrap();
                Ok(ipa)
            },
            || Err("timeout".into()),
        )
    });
    assert_eq!(r.unwrap()["state"], "delivered");
    let tag = tag_name(&f.record.commit);
    assert_eq!(
        read(&receipt_path(&f.config, &tag))
            .unwrap()
            .unwrap()
            .acceptance_qa,
        hash(&f.record)
    );
}

#[test]
fn corrupt_untrusted_or_mismatched_clearance_cannot_publish() {
    let mut f = Certified::new();
    let tree = f.record.tree.clone();
    f.record.tree = "b".repeat(40);
    f.store();
    assert!(f.tick(true, never).is_err());
    f.record.tree = tree;
    f.record.evidence_digest = "bad".into();
    f.store();
    assert!(f.tick(true, never).is_err());
    f.record.evidence_digest = "a".repeat(64);
    f.record.repository = "another/project".into();
    f.store();
    assert!(f.tick(true, never).is_err());
    f.record.repository = f.config.repository.clone();
    f.record.candidate = "c".repeat(40);
    f.store();
    assert!(f.tick(true, never).is_err());
    f.record.candidate = git(
        &f.config.root,
        &["commit-tree", &f.record.tree, "-m", "unrelated root"],
    );
    f.store();
    assert!(f
        .tick(true, never)
        .unwrap_err()
        .contains("promoted candidate"));
    fs::write(f.record_path(), vec![b'0'; 4097]).unwrap();
    assert!(f.tick(true, never).unwrap_err().contains("oversized"));
    fs::write(f.record_path(), b"{invalid}").unwrap();
    assert!(f.tick(true, never).is_err());
    f.store();
    fs::set_permissions(f.record_path(), fs::Permissions::from_mode(0o644)).unwrap();
    assert!(f.tick(true, never).is_err());
    let path = f.record_path();
    let target = path.with_extension("other");
    fs::rename(&path, &target).unwrap();
    symlink(&target, &path).unwrap();
    assert!(f.tick(true, never).is_err());
    f.no_tags();
}

#[test]
fn manual_tag_needs_a_certificate_and_membership_in_main() {
    let mut f = Certified::new();
    let tag = "manual-tester";
    let reference = format!("refs/tags/{tag}");
    git(
        &f.config.root,
        &[
            "push",
            &f.remote,
            &format!("{}:{reference}", f.record.commit),
        ],
    );
    assert!(super::super::authorized_source(&f.config, &f.remote, tag, None).is_err());
    f.store();
    let source = super::super::authorized_source(&f.config, &f.remote, tag, None).unwrap();
    assert!(
        super::super::authorized_source(&f.config, &f.remote, tag, Some((&source, None)))
            .unwrap_err()
            .contains("clearance changed")
    );
    git(&f.config.root, &["checkout", "integration"]);
    let old = f.record.commit.clone();
    let unpromoted = advance(&f.config, &f.remote);
    git(
        &f.config.root,
        &["push", &f.remote, &format!("+{unpromoted}:{reference}")],
    );
    f.record.commit = unpromoted.clone();
    f.record.candidate = unpromoted;
    f.store();
    assert!(super::super::authorized_source(&f.config, &f.remote, tag, None).is_err());
    // The original qualified tag remains recoverable if main advances.
    git(&f.config.root, &["checkout", "main"]);
    git(
        &f.config.root,
        &["commit", "--allow-empty", "-m", "later main"],
    );
    git(&f.config.root, &["push", &f.remote, "main"]);
    git(
        &f.config.root,
        &["push", &f.remote, &format!("+{old}:{reference}")],
    );
    assert!(super::super::authorized_source(&f.config, &f.remote, tag, None).is_ok());
}

#[test]
fn automatic_pending_clearance_is_pinned_across_restart() {
    let mut f = Certified::new();
    f.store();
    assert_eq!(
        f.tick(true, |_, _, _| Err("interrupted".into()))
            .unwrap_err(),
        "interrupted"
    );
    let path = f.config.directory.join("automatic.json");
    let persisted = fs::read(&path).unwrap();
    f.record.evidence_digest = "d".repeat(64);
    f.store();
    assert!(f
        .tick(true, never)
        .unwrap_err()
        .contains("clearance changed"));
    assert_eq!(fs::read(&path).unwrap(), persisted);
    let mut legacy: Progress = serde_json::from_slice(&persisted).unwrap();
    legacy.pending.as_mut().unwrap().clearance = None;
    save(&f.config.directory, &path, &legacy).unwrap();
    assert!(f
        .tick(true, never)
        .unwrap_err()
        .contains("clearance changed"));
}

#[test]
fn main_behind_previously_delivered_history_blocks_cutover() {
    let f = Certified::new();
    f.store();
    git(&f.config.root, &["checkout", "integration"]);
    let later = advance(&f.config, &f.remote);
    let path = receipt_path(&f.config, "previous");
    let mut prior = read(&path).unwrap().unwrap();
    prior.source.commit = later;
    save(&f.config.directory, &path, &prior).unwrap();
    assert!(f.tick(true, never).unwrap_err().contains("descends"));
    f.no_tags();
}

#[test]
fn clearance_publication_creates_only_and_preserves_first_record() {
    use crate::factory::promotion::persist_main_qa_clearance;
    let mut f = Certified::new();
    let dir = f.config.certified_main.as_ref().unwrap();
    persist_main_qa_clearance(dir, &f.config.root, &f.record).unwrap();
    let path = f.record_path();
    let before = fs::read(&path).unwrap();
    persist_main_qa_clearance(dir, &f.config.root, &f.record).unwrap();
    f.record.evidence_digest = "b".repeat(64);
    assert!(persist_main_qa_clearance(dir, &f.config.root, &f.record).is_err());
    assert_eq!(fs::read(&path).unwrap(), before);

    let relocated = path.with_extension("previous");
    fs::rename(&path, &relocated).unwrap();
    symlink(&relocated, &path).unwrap();
    assert!(persist_main_qa_clearance(dir, &f.config.root, &f.record).is_err());
    assert!(path.is_symlink());
    assert_eq!(fs::read(&relocated).unwrap(), before);

    f.record.commit = "../escape".into();
    assert!(persist_main_qa_clearance(dir, &f.config.root, &f.record).is_err());
    assert!(persist_main_qa_clearance(&f.config.root, &f.config.root, &f.record).is_err());
}

#[test]
fn successive_certified_main_merges_advance_delivery_and_keep_issue_count_exact() {
    use crate::factory::promotion::persist_main_qa_clearance;
    let mut f = Certified::new();
    let ship = |c: &Config, remote: &str, tag: &str, source: &Source, clearance: Option<&str>| {
        let mut apple = super::super::super::tests::Apple::default();
        deliver(
            c,
            tag,
            &mut apple,
            || super::super::authorized_source(c, remote, tag, Some((source, clearance))),
            |_| Ok(()),
            |_, _| {
                let ipa = c.directory.join("fake.ipa");
                fs::write(&ipa, b"fake export").unwrap();
                Ok(ipa)
            },
            || Err("timeout".into()),
        )
    };
    let dir = f.config.certified_main.as_ref().unwrap();
    persist_main_qa_clearance(dir, &f.config.root, &f.record).unwrap();
    let first = f
        .tick(true, |tag, source, clearance| {
            ship(&f.config, &f.remote, tag, source, clearance)
        })
        .unwrap();
    let first_tag = first["tag"].as_str().unwrap().to_owned();
    let old_main = f.record.commit.clone();
    let first_issue = f.record.candidate.clone();
    git(&f.config.root, &["checkout", "integration"]);
    fs::write(f.config.root.join("second.txt"), "new audited tree").unwrap();
    git(&f.config.root, &["add", "second.txt"]);
    let second_issue = advance(&f.config, &f.remote);
    let second_tree = git(&f.config.root, &["rev-parse", "HEAD^{tree}"]);
    let carrier = git(
        &f.config.root,
        &[
            "commit-tree",
            &second_tree,
            "-p",
            &old_main,
            "-p",
            &second_issue,
            "-m",
            "candidate",
        ],
    );
    git(&f.config.root, &["checkout", "main"]);
    git(
        &f.config.root,
        &["merge", "--no-ff", "-m", "promote second", &carrier],
    );
    git(&f.config.root, &["push", &f.remote, "main"]);
    f.record.candidate = carrier;
    f.record.tree = second_tree;
    f.record.commit = git(&f.config.root, &["rev-parse", "HEAD"]);
    persist_main_qa_clearance(dir, &f.config.root, &f.record).unwrap();

    let tick = |execute| {
        cycle_at(
            &f.config,
            &f.remote,
            execute,
            || Ok(stamp(43_200)),
            || Ok(observed(&[first_issue.clone(), second_issue.clone()], true)),
            |sha| {
                assert_eq!(sha, f.record.commit);
                Ok(true)
            },
            |tag, source, clearance| ship(&f.config, &f.remote, tag, source, clearance),
        )
    };
    let plan = tick(false).unwrap();
    assert_eq!(plan["issues"], 1);
    let second = tick(true).unwrap();
    assert_eq!(second["state"], "delivered");
    assert_ne!(second["tag"], first_tag);
    assert_eq!(
        boundary(&f.config, second["tag"].as_str().unwrap()).unwrap(),
        f.record.commit
    );
}

#[test]
fn clearance_changes_during_rechecks_stop_before_tag_creation() {
    let f = Certified::new();
    f.store();
    let rounds = std::cell::Cell::new(0);
    let mut changed = f.record.clone();
    changed.evidence_digest = "d".repeat(64);
    let result = cycle(
        &f.config,
        &f.remote,
        true,
        || Ok(observed(std::slice::from_ref(&f.record.candidate), true)),
        |_| {
            if rounds.replace(rounds.get() + 1) == 1 {
                save(
                    f.config.certified_main.as_ref().unwrap(),
                    &f.record_path(),
                    &changed,
                )
                .unwrap();
            }
            Ok(true)
        },
        never,
    );
    assert!(result.unwrap_err().contains("before tag publication"));
    f.no_tags();
}

#[test]
fn manual_signing_rechecks_the_pinned_clearance_before_upload() {
    let f = Certified::new();
    f.store();
    let tag = "audit";
    git(
        &f.config.root,
        &[
            "push",
            &f.remote,
            &format!("{}:refs/tags/{tag}", f.record.commit),
        ],
    );
    let mut changed = f.record.clone();
    changed.evidence_digest = "b".repeat(64);
    let mut apple = super::super::super::tests::Apple::default();
    let result = deliver(
        &f.config,
        tag,
        &mut apple,
        || super::super::authorized_source(&f.config, &f.remote, tag, None),
        |_| Ok(()),
        |_, _| {
            save(
                f.config.certified_main.as_ref().unwrap(),
                &f.record_path(),
                &changed,
            )
            .unwrap();
            Ok(f.config.directory.join("fake.ipa"))
        },
        || Err("timeout".into()),
    );
    assert!(result.unwrap_err().contains("changed during delivery"));
    assert_eq!((apple.uploads, apple.assignments), (0, 0));
    // A restart observes the prior pending receipt and refuses to allocate a new build.
    assert!(deliver(
        &f.config,
        tag,
        &mut apple,
        || super::super::authorized_source(&f.config, &f.remote, tag, None),
        |_| Ok(()),
        |_, _| panic!("must not rebuild"),
        || Err("timeout".into()),
    )
    .unwrap_err()
    .contains("changed since delivery began"));
}
