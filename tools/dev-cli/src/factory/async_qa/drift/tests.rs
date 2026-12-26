use super::*;
use crate::factory::{
    async_qa::tests::{evidence, feature, private},
    fixtures,
};
use promote::{fixture::LocalRemote, Progress};
use std::{
    io::Write,
    process::{Command, Stdio},
};

fn git(repo: &Path, args: &[&str], input: &str) -> String {
    let mut command = Command::new("/usr/bin/git")
        .current_dir(repo)
        .env_clear()
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .args([
            "-c",
            "user.name=QA",
            "-c",
            "user.email=qa@example.invalid",
            "-c",
            "commit.gpgSign=false",
        ])
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    command
        .stdin
        .take()
        .unwrap()
        .write_all(input.as_bytes())
        .unwrap();
    let output = command.wait_with_output().unwrap();
    assert!(output.status.success(), "{args:?}");
    String::from_utf8(output.stdout).unwrap().trim().to_owned()
}

fn move_main(remote: &mut LocalRemote, conflict: bool) -> String {
    let old = remote.tip("main").unwrap().unwrap();
    let repo = remote.path();
    let file = if conflict {
        "release.txt"
    } else {
        "main-only.txt"
    };
    let blob = git(
        repo,
        &["hash-object", "-w", "--stdin"],
        "protected correction",
    );
    let existing = if conflict {
        String::new()
    } else {
        git(repo, &["ls-tree", &old], "")
    };
    let entries = format!("{existing}\n100644 blob {blob}\t{file}\n");
    let tree = git(repo, &["mktree"], entries.trim_start());
    let changed = git(
        repo,
        &["commit-tree", &tree, "-p", &old],
        "protected main advance",
    );
    git(repo, &["update-ref", "refs/heads/main", &changed, &old], "");
    changed
}

fn fixture(remote: &mut LocalRemote) -> (Coordinator, Policy, Commit, Commit) {
    let main = remote.tip("main").unwrap().unwrap();
    let base_tree = remote.commit(&main).unwrap().tree;
    let baseline = Baseline {
        head: main.clone(),
        main: main.clone(),
        tree: base_tree.clone(),
        evidence_digest: "a".repeat(64),
    };
    let mut qa = Coordinator::new(baseline).unwrap();
    let mut policy = fixtures::policy();
    policy.project = "brados-live".into();
    qa.enroll(
        &policy,
        1,
        &MainQaClearance {
            repository: "carterbs/brad-os".into(),
            commit: main.clone(),
            tree: base_tree,
            candidate: main.clone(),
            evidence_digest: "a".repeat(64),
        },
    )
    .unwrap();
    let (oid, tree) = remote.add_integration("frozen feature");
    let first = Commit {
        oid: oid.clone(),
        first_parent: main,
        tree,
        ..feature(2)
    };
    let (next, tree) = remote.add_integration("later feature");
    let later = Commit {
        oid: next,
        first_parent: oid,
        tree,
        ..feature(3)
    };
    (qa, policy, first, later)
}

fn saved(dir: &Path, qa: Coordinator) {
    journal::transact(dir, |_: Option<Coordinator>| Ok((qa, ()))).unwrap();
}

fn loaded(dir: &Path) -> Coordinator {
    journal::read(dir).unwrap().unwrap()
}

#[test]
fn protected_drift_keeps_the_prefix_and_restarts_evidence_and_promotion() {
    let state = private();
    let dir = state.path();
    let mut remote = LocalRemote::new();
    let repo = remote.path().to_owned();
    let (mut qa, policy, first, later) = fixture(&mut remote);
    saved(dir, qa);
    assert!(Coordinator::requalify(dir, &repo, &mut remote)
        .unwrap()
        .is_none());
    qa = loaded(dir);
    qa.enqueue(&[first.clone()], 700).unwrap();
    qa.record_poll(&policy, 700).unwrap();
    let (old, run) = qa.claim().unwrap();
    qa.enqueue(std::slice::from_ref(&later), 700).unwrap();
    let (old_report, old_trust) = evidence(&old, run);
    qa.finish(&old_report, &old_trust, |_, _| Ok(true)).unwrap();
    assert!(qa.cleared());
    saved(dir, qa);
    assert!(Coordinator::requalify(dir, &repo, &mut remote)
        .unwrap()
        .is_none());

    let moved = move_main(&mut remote, false);
    assert!(Coordinator::requalify(dir, &repo, &mut remote)
        .unwrap_err()
        .contains("unverified"));
    let mut held = loaded(dir);
    assert_eq!(held.drift_fence, Some(old.id()));
    assert_eq!(held.candidate().unwrap(), &old);
    assert!(!held.cleared());
    assert!(!held.consumer_ready(&policy, 1, 701));
    assert!(held.record_poll(&policy, 701).is_err());
    assert!(held.claim().is_err());
    assert!(Coordinator::advance(dir, &mut remote, Some(&old_trust)).is_err());

    remote.mark_green(&moved);
    let id = Coordinator::requalify(dir, &repo, &mut remote)
        .unwrap()
        .unwrap();
    qa = loaded(dir);
    let revised = qa.candidate().unwrap().clone();
    assert_eq!(id, revised.id());
    assert_ne!(revised.id(), old.id());
    assert_eq!(revised.revision, old.revision + 1);
    assert_eq!(revised.commits, [first]);
    assert_eq!(qa.queue.queued(), &[later.clone()]);
    assert_eq!(qa.queue.integration_base(), old.base);
    assert_eq!(qa.queue.main(), moved);
    assert!(qa.drift_fence.is_none());
    assert!(qa.clearance.is_none());
    assert_eq!(qa.reports[&run].1, old_report);
    assert_eq!(
        git(
            &repo,
            &["show", &format!("{}:release.txt", revised.head)],
            ""
        ),
        "frozen feature"
    );
    assert_eq!(
        git(
            &repo,
            &["show", &format!("{}:main-only.txt", revised.head)],
            ""
        ),
        "protected correction"
    );
    let (claimed, run2) = qa.claim().unwrap();
    assert_eq!(claimed, revised);
    assert_eq!(run2, run + 1);
    assert!(qa.finish(&old_report, &old_trust, |_, _| Ok(true)).is_err());
    let (report, trust) = evidence(&revised, run2);
    qa.finish(&report, &trust, |_, _| Ok(true)).unwrap();
    saved(dir, qa);
    remote.mark_green(&revised.head);
    for _ in 0..3 {
        assert!(matches!(
            Coordinator::advance(dir, &mut remote, Some(&trust)).unwrap(),
            Progress::Action(_)
        ));
    }
    let promoted = remote.tip("main").unwrap().unwrap();
    remote.mark_green(&promoted);
    assert!(matches!(
        Coordinator::advance(dir, &mut remote, Some(&trust)).unwrap(),
        Progress::Promoted(_)
    ));
    qa = loaded(dir);
    qa.enqueue(&[], 702).unwrap();
    let next = qa.pin(&repo).unwrap();
    assert_eq!(next.commits, [later]);
    assert_eq!(
        git(
            &repo,
            &["show", &format!("{}:main-only.txt", next.head)],
            ""
        ),
        "protected correction"
    );
    assert_eq!(
        git(&repo, &["show", &format!("{}:release.txt", next.head)], ""),
        "later feature"
    );
}

#[test]
fn uncertain_old_promotion_and_merge_conflicts_retain_fences() {
    for armed in ["authorize", "publish", ""] {
        let state = private();
        let dir = state.path();
        let mut remote = LocalRemote::new();
        let repo = remote.path().to_owned();
        let (mut qa, policy, first, _) = fixture(&mut remote);
        qa.enqueue(&[first], 700).unwrap();
        qa.record_poll(&policy, 700).unwrap();
        let old = qa.candidate().unwrap().clone();
        let target = qa.target().unwrap();
        if armed == "authorize" {
            qa.arm(
                &target,
                &Action::AuthorizeMerge {
                    target: target.clone(),
                    number: 1,
                    protection: "c".repeat(64),
                    test_merge: old.head.clone(),
                    evidence_digest: "d".repeat(64),
                },
            )
            .unwrap();
        } else if armed == "publish" {
            qa.arm(&target, &Action::PublishRef(target.clone()))
                .unwrap();
        }
        let sent = qa.sent.clone();
        saved(dir, qa);
        let moved = move_main(&mut remote, armed.is_empty());
        remote.mark_green(&moved);
        let error = Coordinator::requalify(dir, &repo, &mut remote).unwrap_err();
        assert!(
            error.contains(if armed.is_empty() {
                "conflict"
            } else {
                "uncertain"
            }),
            "{error}"
        );
        let mut held = loaded(dir);
        assert_eq!(held.sent, sent);
        assert_eq!(held.candidate().unwrap(), &old);
        assert_eq!(held.queue.main(), old.main);
        assert_eq!(held.drift_fence, Some(old.id()));
        assert!(held.claim().is_err());
        assert!(held.pin(&repo).is_err());
        assert!(held
            .arm(&target, &Action::PublishRef(target.clone()))
            .is_err());
        assert!(!held.consumer_ready(&policy, 1, 701));
        assert!(Coordinator::advance(dir, &mut remote, None).is_err());
    }
}

#[test]
fn requalification_cannot_retire_a_claim() {
    let state = private();
    let dir = state.path();
    let mut remote = LocalRemote::new();
    let repo = remote.path().to_owned();
    let (mut qa, _, first, _) = fixture(&mut remote);
    qa.enqueue(&[first], 700).unwrap();
    let (old, run) = qa.claim().unwrap();
    saved(dir, qa);
    let moved = move_main(&mut remote, false);
    remote.mark_green(&moved);
    let lock = journal::dispatcher(dir).unwrap();
    assert!(Coordinator::requalify(dir, &repo, &mut remote).is_err());
    drop(lock);
    assert!(Coordinator::requalify(dir, &repo, &mut remote)
        .unwrap_err()
        .contains("confirmed stopped"));
    let mut held = loaded(dir);
    assert_eq!(held.active_run, Some(run));
    assert_eq!(held.drift_fence, Some(old.id()));
    let (report, trust) = evidence(&old, run);
    assert!(held.finish(&report, &trust, |_, _| Ok(true)).is_err());
    held.retire(run).unwrap();
    saved(dir, held);
    assert!(Coordinator::requalify(dir, &repo, &mut remote)
        .unwrap()
        .is_some());
}

#[test]
fn routine_poll_requalifies_an_unapproved_open_candidate() {
    check_routine_poll(true);
}
#[test]
fn routine_poll_requalifies_after_a_confirmed_ref_publication() {
    check_routine_poll(false);
}

fn check_routine_poll(opened: bool) {
    let state = private();
    let dir = state.path();
    let mut remote = LocalRemote::new();
    let repo = remote.path().to_owned();
    let (mut qa, policy, first, later) = fixture(&mut remote);
    qa.enqueue(&[first], 700).unwrap();
    qa.enqueue(std::slice::from_ref(&later), 700).unwrap();
    let old = qa.target().unwrap();
    saved(dir, qa);
    let actions = [
        Action::PublishRef(old.clone()),
        Action::OpenPull(old.clone()),
    ];
    for action in &actions[..if opened { 2 } else { 1 }] {
        let progress = Coordinator::advance(dir, &mut remote, None).unwrap();
        assert!(matches!(progress, Progress::Action(actual) if &actual == action));
    }
    let moved = move_main(&mut remote, false);
    remote.mark_green(&moved);
    let consumer = pipeline::Consumer {
        directory: dir,
        repository: &repo,
        database: &dir.join("unused.db"),
        policy: &policy,
        maintenance: &BTreeSet::new(),
        receipts: &dir.join("unused-receipts"),
    };
    let next = consumer
        .step(&mut remote, &later.oid, &Snapshot::default(), 701, |_| {
            panic!("the obsolete proof must never be loaded")
        })
        .unwrap();
    assert!(matches!(
        next,
        pipeline::Next::Promotion(Progress::Action(Action::PublishRef(ref target)))
            if target.predecessor == moved && target != &old
    ));
    let revised = loaded(dir);
    assert_eq!(revised.queue.main(), moved);
    assert_eq!(revised.sent.len(), if opened { 3 } else { 2 });
    assert_eq!(
        remote.tip(&old.branch().unwrap()).unwrap(),
        Some(old.head.clone())
    );
    assert_eq!(remote.tip("main").unwrap(), Some(moved));
    assert!(promote::plan(&old, None, &mut remote).is_err());
}

struct RacingRemote {
    inner: LocalRemote,
    moved_again: String,
    reads: usize,
}

impl Remote for RacingRemote {
    fn protection(&mut self) -> Result<String, String> {
        self.inner.protection()
    }
    fn tip(&mut self, branch: &str) -> Result<Option<String>, String> {
        if branch == "main" {
            self.reads += 1;
            if self.reads == 4 {
                git(
                    self.inner.path(),
                    &["update-ref", "refs/heads/main", &self.moved_again],
                    "",
                );
                self.inner.mark_green(&self.moved_again);
            }
        }
        self.inner.tip(branch)
    }
    fn commit(&mut self, head: &str) -> Result<promote::Commit, String> {
        self.inner.commit(head)
    }
    fn contains(&mut self, ancestor: &str, head: &str) -> Result<bool, String> {
        self.inner.contains(ancestor, head)
    }
    fn pull(&mut self, branch: &str) -> Result<Option<promote::Pull>, String> {
        self.inner.pull(branch)
    }
    fn checks_passed(&mut self, head: &str) -> Result<bool, String> {
        self.inner.checks_passed(head)
    }
}

#[test]
fn second_main_advance_fences_the_preflight_and_preserves_the_candidate() {
    let state = private();
    let dir = state.path();
    let mut remote = LocalRemote::new();
    let repo = remote.path().to_owned();
    let (mut qa, _, first, _) = fixture(&mut remote);
    qa.enqueue(&[first], 700).unwrap();
    let old = qa.candidate().unwrap().clone();
    saved(dir, qa);
    let moved = move_main(&mut remote, false);
    remote.mark_green(&moved);
    let tree = remote.commit(&moved).unwrap().tree;
    let moved_again = git(
        &repo,
        &["commit-tree", &tree, "-p", &moved],
        "second main advance",
    );
    let mut remote = RacingRemote {
        inner: remote,
        moved_again: moved_again.clone(),
        reads: 0,
    };
    assert!(Coordinator::requalify(dir, &repo, &mut remote)
        .unwrap_err()
        .contains("changed during requalification"));
    let rejected = loaded(dir);
    assert_eq!(rejected.candidate().unwrap(), &old);
    assert_eq!(rejected.drift_fence, Some(old.id()));
    Coordinator::requalify(dir, &repo, &mut remote)
        .unwrap()
        .unwrap();
    assert_eq!(loaded(dir).candidate().unwrap().main, moved_again);
}
