use super::*;
use crate::factory::async_qa::{
    evidence::{Evidence, Observation, TrustedProof},
    promote::{execute, fixture::LocalRemote, plan, Progress},
};

fn test_policy() -> Policy {
    Policy {
        version: 1,
        required_reviews: 1,
        checks: required_checks(),
    }
}

fn store(q: &Local, reference: &str, record: &impl Serialize) {
    let oid = q.prepare_record(record).unwrap();
    q.update(&format!("update {reference} {oid}\n")).unwrap();
}

fn registry(remote: &LocalRemote) -> Local {
    Local {
        repo: remote.path().canonicalize().unwrap(),
    }
}

fn fixture() -> (LocalRemote, Local, Target) {
    let mut fixture = LocalRemote::new();
    let mut private = registry(&fixture);
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(&private.repo, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(Local::open(&private.repo).is_err());
    store(&private, POLICY, &test_policy());
    let predecessor = private.tip("main").unwrap().unwrap();
    let (head, tree) = fixture.add_integration("candidate");
    let target = Target {
        candidate_id: hash(&head),
        predecessor,
        head,
        tree,
    };
    let local = Local::open(&private.repo).unwrap();
    (fixture, local, target)
}

fn approved(local: &Local, target: &Target) {
    // The synthetic reviewer lives exclusively in this disposable test.
    let branch = target.branch().unwrap();
    let (_, mut review) = local.review(&branch).unwrap().unwrap();
    review.approved = true;
    store(local, &pull_ref(&branch).unwrap(), &review);
}

fn green(local: &Local, sha: &str) {
    store(
        local,
        &format!("{CI}/{sha}"),
        &CheckRun {
            commit: sha.into(),
            passed: required_checks(),
        },
    );
}

fn action(status: Progress) -> Action {
    let Progress::Action(action) = status else {
        panic!("expected write action");
    };
    action
}

fn report(target: &Target) -> Evidence {
    Evidence {
        commit: target.head.clone(),
        tree: target.tree.clone(),
        qa_run: 1,
        observations: [(
            1,
            [(
                "criterion".into(),
                Observation::Passed {
                    observation: "regression verified".into(),
                    artifacts: ["c".repeat(64)].into(),
                },
            )]
            .into(),
        )]
        .into(),
    }
}

fn proof(report: &Evidence) -> crate::factory::async_qa::evidence::VerifiedEvidence<'_> {
    report
        .verify(
            &report.commit,
            &report.tree,
            1,
            &[(1, ["criterion".into()].into())].into(),
            &TrustedProof {
                commit: report.commit.clone(),
                tree: report.tree.clone(),
                qa_run: 1,
                checks_passed: true,
                product_failures: Default::default(),
                batch: None,
                artifacts: ["c".repeat(64)].into(),
            },
        )
        .unwrap()
}

fn opened(local: &mut Local, target: &Target) {
    for want in [
        Action::PublishRef(target.clone()),
        Action::OpenPull(target.clone()),
    ] {
        let written = action(plan(target, None, local).unwrap());
        assert_eq!(written, want);
        execute(target, None, &written, local, |_| Ok(())).unwrap();
        assert!(local.send(&written).is_err());
    }
    assert!(matches!(
        plan(target, None, local).unwrap(),
        Progress::AwaitQa
    ));
}

#[test]
fn operator_bare_git_transport_requires_review_candidate_ci_and_main_ci() {
    let (_fixture, mut local, target) = fixture();
    opened(&mut local, &target);
    let report = report(&target);
    let proof = proof(&report);
    let branch = target.branch().unwrap();
    let policy = local.protection().unwrap();
    let number = local.pull(&branch).unwrap().unwrap().number;
    let premature = Action::MergePull {
        target: target.clone(),
        number,
        protection: policy,
    };
    assert!(local.send(&premature).is_err());
    green(&local, &target.head);
    assert!(local.send(&premature).is_err());
    let planned = plan(&target, Some(&proof), &mut local).unwrap();
    assert!(matches!(planned, Progress::AwaitChecks));

    approved(&local, &target);
    let mut incomplete = required_checks();
    incomplete.pop_first();
    store(
        &local,
        &format!("{CI}/{}", target.head),
        &CheckRun {
            commit: target.head.clone(),
            passed: incomplete,
        },
    );
    assert!(local.send(&premature).is_err());
    assert!(matches!(
        plan(&target, Some(&proof), &mut local).unwrap(),
        Progress::AwaitChecks
    ));
    green(&local, &target.head);
    let verified = action(plan(&target, Some(&proof), &mut local).unwrap());
    assert_eq!(verified, premature);
    assert!(execute(&target, None, &verified, &mut local, |_| panic!(
        "no verified QA"
    ))
    .is_err());
    execute(&target, Some(&proof), &verified, &mut local, |_| Ok(())).unwrap();
    assert!(local.send(&verified).is_err());
    // A fresh process can recover the same merged PR and exact refs.
    let mut local = Local::open(&local.repo).unwrap();
    assert!(matches!(
        plan(&target, Some(&proof), &mut local).unwrap(),
        Progress::AwaitChecks
    ));
    let main = local.tip("main").unwrap().unwrap();
    green(&local, &main);
    let Progress::Promoted(result) = plan(&target, Some(&proof), &mut local).unwrap() else {
        panic!("expected certification");
    };
    assert_eq!(result.head, main);
    assert_eq!(result.tree, target.tree);
    assert_eq!(result.parents, [target.predecessor, target.head]);
}

#[test]
fn atomic_send_fences_all_authority_and_source_refs_at_once() {
    for race in ["main", "candidate", "review", "ci", "policy"] {
        let (_fixture, mut local, target) = fixture();
        opened(&mut local, &target);
        approved(&local, &target);
        green(&local, &target.head);
        let report = report(&target);
        let proof = proof(&report);
        let Action::MergePull {
            number, protection, ..
        } = action(plan(&target, Some(&proof), &mut local).unwrap())
        else {
            panic!("expected merge");
        };
        let other = Local {
            repo: local.repo.clone(),
        };
        let start = local.tip("main").unwrap().unwrap();
        let branch = target.branch().unwrap();
        let result = local.promote(&target, number, &protection, || {
            match race {
                "main" => {
                    other.update(&format!(
                        "update {MAIN} {} {}\n",
                        target.head, target.predecessor
                    ))?;
                }
                "candidate" => {
                    other.update(&format!(
                        "update refs/heads/{branch} {} {}\n",
                        target.predecessor, target.head
                    ))?;
                }
                "review" => {
                    let (_, mut review) = other.review(&branch)?.unwrap();
                    review.approved = false;
                    store(&other, &pull_ref(&branch)?, &review);
                }
                "ci" => {
                    other.update(&format!("delete {CI}/{}\n", target.head))?;
                }
                "policy" => {
                    store(
                        &other,
                        POLICY,
                        &Policy {
                            version: 2,
                            ..test_policy()
                        },
                    );
                }
                _ => unreachable!(),
            }
            Ok(())
        });
        assert!(
            result.unwrap_err().contains("ref transaction rejected"),
            "{race}"
        );
        let current = local.tip("main").unwrap().unwrap();
        assert_eq!(
            current,
            if race == "main" {
                target.head.clone()
            } else {
                start
            }
        );
        assert!(matches!(
            local.pull(&branch).unwrap().unwrap().state,
            PullState::Open { .. }
        ));
    }
}

#[test]
fn qualification_input_rejects_ordinary_repository_and_untrusted_records() {
    let (fixture, mut local, target) = fixture();
    assert!(Local::open(&local.repo.join("missing")).is_err());
    use std::os::unix::fs::PermissionsExt;
    let original = std::fs::metadata(&local.repo).unwrap().permissions();
    std::fs::set_permissions(&local.repo, std::fs::Permissions::from_mode(0o755)).unwrap();
    assert!(Local::open(&local.repo).is_err());
    std::fs::set_permissions(&local.repo, original).unwrap();

    local
        .run(
            &[
                "config",
                "--local",
                "core.hooksPath",
                "/private/tmp/bad-hook",
            ],
            "",
        )
        .unwrap();
    assert!(Local::open(&local.repo).is_err());
    local
        .run(&["config", "--local", "--unset", "core.hooksPath"], "")
        .unwrap();
    local
        .run(
            &["remote", "add", "not-local", "/private/tmp/dummy-origin"],
            "",
        )
        .unwrap();
    assert!(Local::open(&local.repo).unwrap_err().contains("no remotes"));
    local.run(&["remote", "remove", "not-local"], "").unwrap();
    assert!(local.tip("../../main").is_err());
    local
        .run(&["symbolic-ref", "refs/heads/aliased-main", MAIN], "")
        .unwrap();
    assert!(local.reference("refs/heads/aliased-main").is_err());
    assert!(local.checks_passed("invalid").is_err());
    store(
        &local,
        &format!("{CI}/{}", target.head),
        &CheckRun {
            commit: target.predecessor.clone(),
            passed: required_checks(),
        },
    );
    assert!(local.checks_passed(&target.head).is_err());
    store(
        &local,
        POLICY,
        &Policy {
            required_reviews: 0,
            ..test_policy()
        },
    );
    assert!(local.protection().is_err());
    assert!(Local::open(&registry(&fixture).repo).is_err());
}
