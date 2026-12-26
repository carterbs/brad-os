use super::*;
use crate::factory::async_qa::evidence::{Evidence, Observation, TrustedProof};
use std::{collections::BTreeSet, path::Path, process::Command};

fn sha(c: char) -> String {
    c.to_string().repeat(40)
}
fn target() -> Target {
    Target {
        candidate_id: "a".repeat(64),
        predecessor: sha('1'),
        head: sha('2'),
        tree: sha('3'),
    }
}

struct Origin {
    main: Option<String>,
    integration: Option<String>,
    candidate: Option<String>,
    pull: Option<Pull>,
    checks: bool,
    strict: bool,
    related: bool,
    tree: String,
    merged_tree: String,
    merged_parents: Vec<String>,
    sent: Vec<Action>,
    advance_after_checks: bool,
    response_lost: bool,
}
impl Origin {
    fn new() -> Self {
        Self {
            main: Some(sha('1')),
            integration: Some(sha('5')),
            candidate: None,
            pull: None,
            checks: true,
            strict: true,
            related: true,
            tree: sha('3'),
            merged_tree: sha('3'),
            merged_parents: vec![sha('1'), sha('2')],
            sent: Vec::new(),
            advance_after_checks: false,
            response_lost: false,
        }
    }
    fn open(&mut self) {
        self.candidate = Some(sha('2'));
        self.pull = Some(Pull {
            number: 3,
            base: sha('1'),
            head: sha('2'),
            state: PullState::Open { clean: true },
        });
    }
    fn merge(&mut self) {
        self.open();
        self.main = Some(sha('4'));
        self.pull.as_mut().unwrap().state = PullState::Merged(sha('4'));
    }
}
impl Remote for Origin {
    fn protection(&mut self) -> Result<String, String> {
        self.strict
            .then(|| "8".repeat(64))
            .ok_or("main needs strict protection".into())
    }
    fn tip(&mut self, branch: &str) -> Result<Option<String>, String> {
        Ok(match branch {
            "main" => self.main.clone(),
            "integration" => self.integration.clone(),
            _ => self.candidate.clone(),
        })
    }
    fn commit(&mut self, head: &str) -> Result<Commit, String> {
        let (tree, parents) = if head == sha('2') {
            (self.tree.clone(), vec![sha('1')])
        } else {
            (self.merged_tree.clone(), self.merged_parents.clone())
        };
        Ok(Commit { tree, parents })
    }
    fn contains(&mut self, _: &str, _: &str) -> Result<bool, String> {
        Ok(self.related)
    }
    fn pull(&mut self, _: &str) -> Result<Option<Pull>, String> {
        Ok(self.pull.clone())
    }
    fn checks_passed(&mut self, _: &str) -> Result<bool, String> {
        if self.advance_after_checks {
            self.main = Some(sha('6'));
        }
        Ok(self.checks)
    }
}
impl RemoteWriter for Origin {
    fn send(&mut self, action: &Action) -> Result<(), String> {
        self.sent.push(action.clone());
        match action {
            Action::PublishRef(target) => self.candidate = Some(target.head.clone()),
            Action::OpenPull(_) => self.open(),
            Action::AuthorizeMerge { .. } => return Err("unsupported provider merge check".into()),
            Action::MergePull { .. } => self.merge(),
        }
        if self.response_lost {
            Err("lost reply".into())
        } else {
            Ok(())
        }
    }
}

fn evidence(target: &Target) -> Evidence {
    Evidence {
        commit: target.head.clone(),
        tree: target.tree.clone(),
        qa_run: 5,
        observations: [(
            9,
            [(
                "saves".into(),
                Observation::Passed {
                    observation: "saved after relaunch".into(),
                    artifacts: ["c".repeat(64)].into(),
                },
            )]
            .into(),
        )]
        .into(),
    }
}
fn verify(report: &Evidence, checks: bool) -> VerifiedEvidence<'_> {
    report
        .verify(
            &report.commit,
            &report.tree,
            5,
            &[(9, BTreeSet::from(["saves".into()]))].into(),
            &TrustedProof {
                commit: report.commit.clone(),
                tree: report.tree.clone(),
                qa_run: 5,
                checks_passed: checks,
                artifacts: ["c".repeat(64)].into(),
                product_failures: BTreeSet::new(),
                batch: None,
            },
        )
        .unwrap()
}
fn effect(progress: Progress) -> Action {
    match progress {
        Progress::Action(action) => action,
        _ => panic!("expected a promotion action"),
    }
}

#[test]
fn publication_and_promotion_recover_from_ambiguous_sends() {
    let target = target();
    let mut remote = Origin::new();
    remote.response_lost = true;
    let mut journal = Vec::new();
    for expected in [
        Action::PublishRef(target.clone()),
        Action::OpenPull(target.clone()),
    ] {
        let action = effect(plan(&target, None, &mut remote).unwrap());
        assert_eq!(action, expected);
        assert!(execute(&target, None, &action, &mut remote, |a| {
            journal.push(a.clone());
            Ok(())
        })
        .unwrap_err()
        .contains("uncertain"));
        assert!(execute(&target, None, &action, &mut remote, |_| panic!(
            "obsolete action armed"
        ))
        .is_err());
    }
    assert!(matches!(
        plan(&target, None, &mut remote).unwrap(),
        Progress::AwaitQa
    ));
    let report = evidence(&target);
    let proof = verify(&report, true);
    let action = effect(plan(&target, Some(&proof), &mut remote).unwrap());
    assert!(matches!(action, Action::MergePull { number: 3, .. }));
    assert!(
        execute(&target, Some(&proof), &action, &mut remote, |_| Err(
            "disk unavailable".into()
        ))
        .is_err()
    );
    assert_eq!(remote.sent.len(), 2);
    assert!(execute(&target, Some(&proof), &action, &mut remote, |a| {
        journal.push(a.clone());
        Ok(())
    })
    .unwrap_err()
    .contains("uncertain"));
    assert!(plan(&target, None, &mut remote)
        .unwrap_err()
        .contains("matching QA evidence"));
    // A server may delete the head branch automatically after merging. The
    // two ordered parents and exact main tree provide durable readback.
    remote.candidate = None;
    remote.checks = false;
    assert!(matches!(
        plan(&target, Some(&proof), &mut remote).unwrap(),
        Progress::AwaitChecks
    ));
    remote.checks = true;
    let Progress::Promoted(receipt) = plan(&target, Some(&proof), &mut remote).unwrap() else {
        panic!("expected confirmation");
    };
    assert_eq!(receipt.evidence_digest, proof.digest());
    assert_eq!(receipt.head, sha('4'));
    assert_eq!(
        receipt.parents,
        [target.predecessor.clone(), target.head.clone()]
    );
    assert_eq!(remote.sent, journal);
    assert!(
        execute(&target, Some(&proof), &action, &mut remote, |_| panic!(
            "merge resubmitted"
        ))
        .is_err()
    );
}

#[test]
fn main_drift_tree_changes_and_missing_checks_hold_promotion() {
    let target = target();
    let report = evidence(&target);
    let proof = verify(&report, true);
    let mut remote = Origin::new();
    remote.open();
    assert!(matches!(
        plan(&target, Some(&verify(&report, false)), &mut remote).unwrap(),
        Progress::AwaitQa
    ));
    remote.checks = false;
    assert!(matches!(
        plan(&target, Some(&proof), &mut remote).unwrap(),
        Progress::AwaitChecks
    ));
    remote.checks = true;
    remote.advance_after_checks = true;
    assert!(plan(&target, Some(&proof), &mut remote)
        .unwrap_err()
        .contains("inputs changed"));
    assert!(plan(&target, Some(&proof), &mut remote)
        .unwrap_err()
        .contains("advanced"));
    remote.merge();
    remote.merged_tree = sha('9');
    assert!(plan(&target, Some(&proof), &mut remote)
        .unwrap_err()
        .contains("merge parents"));
    remote.merged_tree = target.tree.clone();
    remote.merged_parents.swap(0, 1);
    assert!(plan(&target, Some(&proof), &mut remote)
        .unwrap_err()
        .contains("merge parents"));
    remote.main = Some(sha('7'));
    assert!(plan(&target, Some(&proof), &mut remote)
        .unwrap_err()
        .contains("current protected main"));
    remote.candidate = Some(sha('a'));
    assert!(plan(&target, Some(&proof), &mut remote)
        .unwrap_err()
        .contains("tree or ancestry"));
    remote.open();
    remote.tree = sha('9');
    assert!(plan(&target, Some(&proof), &mut remote)
        .unwrap_err()
        .contains("tree or ancestry"));
    remote.tree = target.tree.clone();
    remote.related = false;
    assert!(plan(&target, Some(&proof), &mut remote)
        .unwrap_err()
        .contains("tree or ancestry"));
}

#[test]
fn rejects_stale_worker_evidence_untrusted_pr_identity_and_policy_downgrade() {
    let target = target();
    let mut remote = Origin::new();
    remote.open();
    let mut report = evidence(&target);
    report.tree = sha('a');
    assert!(plan(&target, Some(&verify(&report, true)), &mut remote)
        .unwrap_err()
        .contains("another candidate"));
    remote.strict = false;
    assert!(plan(&target, None, &mut remote)
        .unwrap_err()
        .contains("strict protection"));
    remote.strict = true;
    remote.main = None;
    assert!(plan(&target, None, &mut remote)
        .unwrap_err()
        .contains("main is unavailable"));
    remote.main = Some(target.predecessor.clone());
    remote.pull.as_mut().unwrap().base = sha('f');
    assert!(plan(&target, None, &mut remote)
        .unwrap_err()
        .contains("changed base"));
    remote.pull.as_mut().unwrap().number = 0;
    assert!(plan(&target, None, &mut remote)
        .unwrap_err()
        .contains("pinned candidate"));
    let mut invalid = target.clone();
    invalid.candidate_id = "other".into();
    assert!(plan(&invalid, None, &mut remote).is_err());
}

#[test]
fn fix_must_reach_protected_integration_with_ancestry() {
    let mut remote = Origin::new();
    assert_eq!(
        verify_fix_integration(&sha('1'), &sha('2'), &mut remote).unwrap(),
        sha('5')
    );
    assert!(verify_fix_integration(&sha('1'), &sha('1'), &mut remote).is_err());
    remote.integration = None;
    assert!(verify_fix_integration(&sha('1'), &sha('2'), &mut remote).is_err());
    remote.integration = Some(sha('5'));
    remote.related = false;
    assert!(verify_fix_integration(&sha('1'), &sha('2'), &mut remote).is_err());
}

fn git_cmd(repo: &Path, args: &[&str]) -> String {
    let output = Command::new("git")
        .current_dir(repo)
        .args([
            "-c",
            "user.name=QA",
            "-c",
            "user.email=qa@example.invalid",
            "-c",
            "commit.gpgsign=false",
        ])
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}: {}",
        args.join(" "),
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap().trim().to_owned()
}

fn make_commit(repo: &Path, text: &str) -> String {
    std::fs::write(repo.join("release.txt"), text).unwrap();
    git_cmd(repo, &["add", "release.txt"]);
    git_cmd(repo, &["commit", "-m", text]);
    git_cmd(repo, &["rev-parse", "HEAD"])
}

#[test]
fn git_carrier_reuses_tested_tree_and_pins_previous_main_after_wrapping_merge() {
    let directory = tempfile::tempdir().unwrap();
    let repo = directory.path();
    git_cmd(repo, &["init", "--initial-branch=main"]);
    make_commit(repo, "baseline");
    git_cmd(repo, &["switch", "-c", "integration"]);
    let source = make_commit(repo, "prior certified source");
    git_cmd(repo, &["switch", "main"]);
    git_cmd(repo, &["merge", "--no-ff", "--no-edit", &source]);
    let old_main = git_cmd(repo, &["rev-parse", "HEAD"]);
    git_cmd(repo, &["switch", "integration"]);
    let next = make_commit(repo, "candidate change");
    let tree = git_cmd(repo, &["rev-parse", "HEAD^{tree}"]);
    assert!(!git::contains(repo, &old_main, &next).unwrap());
    let target = Target {
        candidate_id: "a".repeat(64),
        predecessor: old_main.clone(),
        head: next.clone(),
        tree: tree.clone(),
    };
    let first = carrier(repo, &target, &source).unwrap();
    let second = carrier(repo, &target, &source).unwrap();
    assert_eq!(first, second);
    assert_eq!(first.parents, [old_main, next.clone()]);
    assert_eq!(first.tree, tree);
    assert_eq!(git_cmd(repo, &["rev-parse", "HEAD"]), next);
    assert!(git::contains(repo, &target.predecessor, &first.head).unwrap());
    assert!(carrier(
        repo,
        &Target {
            tree: sha('b'),
            ..target.clone()
        },
        &source
    )
    .is_err());
    assert!(carrier(repo, &target, "bad").is_err());
    assert!(git::contains(repo, "bad", &source).is_err());
    assert!(git::object(repo, "bad").is_err());
    assert!(git::object(repo, &sha('9')).is_err());
    assert!(git::contains(repo, &sha('9'), &source).is_err());

    // Promote the next batch as a real merge, then qualify a third batch.
    git_cmd(repo, &["switch", "main"]);
    git_cmd(repo, &["merge", "--no-ff", "--no-edit", &first.head]);
    assert_eq!(git_cmd(repo, &["rev-parse", "HEAD^{tree}"]), tree);
    let second_main = git_cmd(repo, &["rev-parse", "HEAD"]);
    git_cmd(repo, &["switch", "integration"]);
    let third = make_commit(repo, "third candidate");
    let third_tree = git_cmd(repo, &["rev-parse", "HEAD^{tree}"]);
    assert!(!git::contains(repo, &second_main, &third).unwrap());
    let third = carrier(
        repo,
        &Target {
            predecessor: second_main.clone(),
            head: third,
            tree: third_tree.clone(),
            ..target
        },
        &next,
    )
    .unwrap();
    git_cmd(repo, &["switch", "main"]);
    git_cmd(repo, &["merge", "--no-ff", "--no-edit", &third.head]);
    assert_eq!(git_cmd(repo, &["rev-parse", "HEAD^{tree}"]), third_tree);
}

#[test]
fn mechanically_carries_verified_repairs_and_refuses_conflicts_or_uncertified_trees() {
    use crate::factory::async_qa::backlog::{Candidate, Repair};
    let directory = tempfile::tempdir().unwrap();
    let repo = directory.path();
    git_cmd(repo, &["init", "--initial-branch=main"]);
    let base = make_commit(repo, "old");
    git_cmd(repo, &["branch", "integration"]);
    let repaired = make_commit(repo, "fixed");
    let repaired_tree = git_cmd(repo, &["rev-parse", "HEAD^{tree}"]);
    git_cmd(repo, &["switch", "integration"]);
    std::fs::write(repo.join("new-feature.txt"), "new").unwrap();
    git_cmd(repo, &["add", "new-feature.txt"]);
    git_cmd(repo, &["commit", "-m", "new feature"]);
    let head = git_cmd(repo, &["rev-parse", "HEAD"]);
    let expected_tree = git_cmd(repo, &["rev-parse", "HEAD^{tree}"]);
    let mut candidate = Candidate {
        base: base.clone(),
        main: repaired.clone(),
        head: head.clone(),
        tree: expected_tree.clone(),
        commits: Vec::new(),
        revision: 1,
        repairs: Vec::new(),
        required_carry: vec![Repair {
            issue: 1,
            head: repaired.clone(),
            first_parent: base.clone(),
            tree: repaired_tree,
            defect_digest: "d".repeat(64),
            forward_integration: sha('9'),
        }],
        carrier: None,
        carried: Default::default(),
    };
    let (carried, repairs) = carry_forward(repo, &candidate).unwrap();
    assert_eq!(carried.parents, [repaired.clone(), head.clone()]);
    assert_eq!(repairs, BTreeSet::from(["d".repeat(64)]));
    assert_ne!(carried.tree, expected_tree);
    assert_eq!(
        git_cmd(repo, &["show", &format!("{}:release.txt", carried.head)]),
        "fixed"
    );
    assert_eq!(
        git_cmd(
            repo,
            &["show", &format!("{}:new-feature.txt", carried.head)]
        ),
        "new"
    );
    assert_eq!(git_cmd(repo, &["rev-parse", "HEAD"]), head);
    let pre_repair = Target {
        candidate_id: candidate.id(),
        predecessor: repaired.clone(),
        head: head.clone(),
        tree: expected_tree.clone(),
    };
    assert!(carrier(repo, &pre_repair, &base)
        .unwrap_err()
        .contains("omit previously promoted source"));

    // If a separate integration commit delivers the same fix, the next
    // pinned candidate must preserve the selected tree byte for byte.
    let propagated = make_commit(repo, "fixed");
    let propagated_tree = git_cmd(repo, &["rev-parse", "HEAD^{tree}"]);
    assert!(!git::contains(repo, &repaired, &propagated).unwrap());
    let propagated = Target {
        head: propagated,
        tree: propagated_tree,
        ..pre_repair
    };
    assert_eq!(
        carrier(repo, &propagated, &base).unwrap().tree,
        propagated.tree
    );
    git_cmd(repo, &["switch", "--detach", &head]);

    let mut invalid = candidate.clone();
    invalid.main = base.clone();
    assert!(carry_forward(repo, &invalid)
        .unwrap_err()
        .contains("recorded repair"));
    invalid = candidate.clone();
    invalid.required_carry[0].tree = sha('6');
    assert!(carry_forward(repo, &invalid)
        .unwrap_err()
        .contains("recorded repair"));
    invalid = candidate.clone();
    invalid.required_carry.clear();
    assert!(carry_forward(repo, &invalid)
        .unwrap_err()
        .contains("no previously certified repairs"));
    invalid = candidate.clone();
    invalid.tree = sha('8');
    assert!(carry_forward(repo, &invalid)
        .unwrap_err()
        .contains("certified history"));
    candidate.head = make_commit(repo, "conflicting release contents");
    candidate.tree = git_cmd(repo, &["rev-parse", "HEAD^{tree}"]);
    assert!(carry_forward(repo, &candidate)
        .unwrap_err()
        .contains("conflict"));
}

fn stage_fixture(target: &Target, remote: &mut fixture::LocalRemote, journal: &mut Vec<Action>) {
    for expected in [
        Action::PublishRef(target.clone()),
        Action::OpenPull(target.clone()),
    ] {
        assert_eq!(effect(plan(target, None, remote).unwrap()), expected);
        execute(target, None, &expected, remote, |action| {
            journal.push(action.clone());
            Ok(())
        })
        .unwrap();
    }
    remote.mark_green(&target.head);
}

#[test]
fn two_batches_advance_real_bare_main_using_exact_tested_trees() {
    let mut remote = fixture::LocalRemote::new();
    let mut journal = Vec::new();
    let mut previous_source = remote.tip("integration").unwrap().unwrap();
    for label in ["first batch", "second batch"] {
        let (head, tree) = remote.add_integration(label);
        let mut target = Target {
            candidate_id: crate::factory::hash(&head),
            predecessor: remote.tip("main").unwrap().unwrap(),
            head: head.clone(),
            tree: tree.clone(),
        };
        if !remote.contains(&target.predecessor, &head).unwrap() {
            let join = carrier(remote.path(), &target, &previous_source).unwrap();
            assert_eq!(join.tree, tree);
            assert_eq!(join.parents, [target.predecessor.clone(), head.clone()]);
            target.head = join.head;
        }
        stage_fixture(&target, &mut remote, &mut journal);
        let report = evidence(&target);
        let proof = verify(&report, true);
        let action = effect(plan(&target, Some(&proof), &mut remote).unwrap());
        execute(&target, Some(&proof), &action, &mut remote, |action| {
            journal.push(action.clone());
            Ok(())
        })
        .unwrap();
        assert!(matches!(
            plan(&target, Some(&proof), &mut remote).unwrap(),
            Progress::AwaitChecks
        ));
        let merged = remote.tip("main").unwrap().unwrap();
        remote.mark_green(&merged);
        let Progress::Promoted(receipt) = plan(&target, Some(&proof), &mut remote).unwrap() else {
            panic!("expected real Git promotion");
        };
        assert_eq!(receipt.head, remote.tip("main").unwrap().unwrap());
        assert_eq!(receipt.parents, [target.predecessor, target.head]);
        assert_eq!(receipt.tree, tree);
        assert_eq!(receipt.evidence_digest, proof.digest());
        assert_eq!(remote.tip("integration").unwrap().unwrap(), head);
        previous_source = head;
    }
    assert_eq!(journal.len(), 6);
}

#[test]
fn atomic_ref_transaction_fences_main_drift_between_preflight_and_write() {
    let mut remote = fixture::LocalRemote::new();
    let (head, tree) = remote.add_integration("candidate");
    let target = Target {
        predecessor: remote.tip("main").unwrap().unwrap(),
        head,
        tree,
        candidate_id: "f".repeat(64),
    };
    let mut journal = Vec::new();
    stage_fixture(&target, &mut remote, &mut journal);
    let report = evidence(&target);
    let proof = verify(&report, true);
    let action = effect(plan(&target, Some(&proof), &mut remote).unwrap());
    remote.move_main_during_next_merge();
    assert!(
        execute(&target, Some(&proof), &action, &mut remote, |action| {
            journal.push(action.clone());
            Ok(())
        })
        .unwrap_err()
        .contains("uncertain")
    );
    let main = remote.tip("main").unwrap().unwrap();
    assert_eq!(
        remote.commit(&main).unwrap().parents,
        [target.predecessor.clone()]
    );
    assert_ne!(remote.commit(&main).unwrap().tree, target.tree);
    assert!(plan(&target, Some(&proof), &mut remote)
        .unwrap_err()
        .contains("protected main advanced"));
    assert_eq!(journal.len(), 3);
}

#[test]
fn main_drift_requires_protected_green_descendant_and_reconciled_prior_authority() {
    let target = target();
    let mut remote = Origin::new();
    assert_eq!(
        observe_drift(&target, &mut remote, false, false).unwrap(),
        None
    );

    remote.main = Some(sha('7'));
    let drift = observe_drift(&target, &mut remote, false, false)
        .unwrap()
        .unwrap();
    assert_eq!(drift.previous_main, target.predecessor);
    assert_eq!(drift.head, sha('7'));
    assert_eq!(drift.candidate_id, target.candidate_id);
    assert!(observe_drift(&target, &mut remote, true, false)
        .unwrap_err()
        .contains("uncertain"));

    remote.open();
    assert!(observe_drift(&target, &mut remote, true, false)
        .unwrap()
        .is_some());
    assert!(observe_drift(&target, &mut remote, true, true)
        .unwrap_err()
        .contains("can still affect"));
    remote.pull.as_mut().unwrap().state = PullState::Closed;
    assert!(observe_drift(&target, &mut remote, true, true)
        .unwrap()
        .is_some());
    remote.checks = false;
    assert!(observe_drift(&target, &mut remote, true, true)
        .unwrap_err()
        .contains("unverified"));
    remote.checks = true;
    remote.advance_after_checks = true;
    assert!(observe_drift(&target, &mut remote, true, true).is_err());

    remote.advance_after_checks = false;
    remote.merge();
    assert!(observe_drift(&target, &mut remote, true, true)
        .unwrap_err()
        .contains("historical promotion receipt"));
}
