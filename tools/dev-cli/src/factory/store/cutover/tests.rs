use super::*;
use crate::factory::fixtures::*;
use serde_json::json;

fn policy() -> Policy {
    let mut p = crate::factory::fixtures::policy();
    p.checks = github::CHECKS.map(str::to_owned).into_iter().collect();
    p
}
fn proof() -> github::cutover::Proof {
    github::cutover::Proof {
        baseline: github::cutover::BASELINE.into(),
        main: github::cutover::BASELINE.into(),
        main_tree: "c".repeat(40),
        integration: "a".repeat(40),
        integration_tree: "d".repeat(40),
        protection_digest: "e".repeat(64),
    }
}
fn manifest() -> Agents {
    Agents::load(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml")).unwrap()
}
fn accepts(branch: &str, direct: bool, change: impl Fn(&mut serde_json::Value)) -> bool {
    github::protection::cutover_digest(|path| {
        let mut response = github::fixture_protection(path)?;
        if path.contains(branch) && path.ends_with("/required_pull_request_reviews") == direct {
            change(&mut response);
        }
        Some(response)
    })
    .is_some()
}
#[test]
fn exact_classic_protection() {
    assert!(github::protection::cutover_digest(github::fixture_protection).is_some());
    for branch in ["main", "integration"] {
        assert_eq!(
            accepts(branch, false, |p| p["required_status_checks"]["strict"] =
                json!(false)),
            branch == "integration"
        );
    }
    for (pointer, bad) in [
        ("/url", json!("wrong")),
        ("/required_status_checks/strict", json!(null)),
        ("/required_status_checks/strict", json!("false")),
        ("/required_status_checks/checks/0/app_id", json!(42)),
        ("/required_status_checks/checks/1/context", json!("unknown")),
        ("/required_status_checks/contexts/0", json!("extra")),
        ("/allow_force_pushes/enabled", json!(true)),
        ("/allow_deletions/enabled", json!(null)),
        ("/enforce_admins/enabled", json!(false)),
        ("/lock_branch/enabled", json!(true)),
    ] {
        for branch in ["main", "integration"] {
            assert!(
                !accepts(branch, false, |p| *p.pointer_mut(pointer).unwrap() =
                    bad.clone()),
                "{pointer}"
            );
        }
    }
}
#[test]
fn pin_only_migration_preserves_approved_work() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("db");
    let agents = manifest();
    let config = Cutover {
        workspace: root.path(),
        agents: &agents,
        rates: None,
        merge: false,
    };
    let (old, new) = config.pins().unwrap();
    assert_ne!(old, new);
    let mut db = Store::open(&path, policy()).unwrap();
    db.service_init(&old).unwrap();
    assert_eq!(
        db.service_init(&new).unwrap_err(),
        "service configuration digest mismatch"
    );
    let open = |a| {
        crate::factory::service::Service::open(&path, policy(), a, root.path(), None, false)
            .err()
            .unwrap()
    };
    assert_eq!(
        open(agents.clone()),
        "service configuration digest mismatch"
    );
    let mut stale = agents.clone();
    stale.base = "main".into();
    assert_eq!(open(stale), "BradOS issue delivery requires integration");
    let mut agreement = agree(1);
    agreement.at = 1;
    db.enqueue(&agreement).unwrap();
    let refs = || Ok(proof());
    let check = |apply: Option<&str>| config.run(&path, policy(), apply, refs);
    assert!(check(None).is_err());
    db.consume().unwrap();
    assert!(check(None).is_err());
    let send = |db: &mut Store, actor, command| {
        let s = db.snapshot().unwrap();
        db.apply(&Envelope {
            actor,
            command,
            source: "test".into(),
            id: s.version.to_string(),
            expected: Some(s.version),
            schema: 1,
            at: 1,
        })
        .unwrap();
    };
    send(
        &mut db,
        Actor::Provider,
        Command::Observe {
            run: 1,
            report: Report::Blocked("owner".into()),
        },
    );
    send(
        &mut db,
        Actor::Dot,
        Command::Hold {
            issue: 1,
            reason: "cutover".into(),
        },
    );
    let before = db.snapshot().unwrap();
    let lock = crate::factory::service::executor_lock(&path).unwrap();
    assert!(check(None).is_err());
    drop(lock);
    let plan = check(None).unwrap();
    db.service_init(&old).unwrap();
    assert!(check(Some("stale")).is_err());
    assert!(config
        .run(&path, policy(), Some(&plan.approval), || Ok(
            github::cutover::Proof {
                main_tree: "b".repeat(40),
                ..proof()
            }
        ))
        .is_err());
    let wrong = Cutover {
        merge: true,
        rates: None,
        ..config
    };
    assert!(wrong.run(&path, policy(), None, refs).is_err());
    for changed in [
        github::cutover::Proof {
            main: "1".repeat(40),
            ..proof()
        },
        github::cutover::Proof {
            integration: "2".repeat(40),
            ..proof()
        },
        github::cutover::Proof {
            integration_tree: "3".repeat(40),
            ..proof()
        },
        github::cutover::Proof {
            protection_digest: "4".repeat(64),
            ..proof()
        },
    ] {
        assert!(config
            .run(
                &path,
                policy(),
                Some(&plan.approval),
                || Ok(changed.clone())
            )
            .is_err());
        let mut readings = [proof(), changed].into_iter();
        let raced = config.run(&path, policy(), Some(&plan.approval), || {
            Ok(readings.next().unwrap())
        });
        assert!(raced.is_err());
        db.service_init(&old).unwrap();
        assert_eq!(db.snapshot().unwrap(), before);
    }
    let receipt = check(Some(&plan.approval)).unwrap();
    assert!(receipt.applied);
    assert_eq!(receipt.new, new);
    assert!(check(Some(&plan.approval)).unwrap().applied);
    assert!(db.service_init(&old).is_err());
    db.service_init(&new).unwrap();
    assert_eq!(before, db.snapshot().unwrap());
    db.verify_replay().unwrap();
}

#[test]
fn missing_protection_never_claims_a_launch_or_accepts_drift() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = Store::open(&dir.path().join("db"), policy()).unwrap();
    assert!(db.guarded_claim(|| panic!("no launch")).unwrap().is_none());
    db.apply(&agree(1)).unwrap();
    assert!(db.guarded_claim(|| false).unwrap().is_none());
    // Without the service schema the evidence write fails. Roll back sent too.
    assert!(db.guarded_claim(|| true).is_err());
    assert!(db.sent().unwrap().is_empty());
    db.service_init("fixture").unwrap();
    assert!(db.sent().unwrap().is_empty());
    assert!(matches!(
        db.guarded_claim(|| true).unwrap(),
        Some((_, Effect::Launch { .. }))
    ));
}

#[test]
fn awaiting_input_and_submitted_check_stay_intact() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("db");
    let agents = manifest();
    let config = Cutover {
        workspace: root.path(),
        agents: &agents,
        rates: None,
        merge: false,
    };
    let mut db = Store::open(&path, policy()).unwrap();
    db.service_init(&config.pins().unwrap().0).unwrap();
    db.apply(&agree(1)).unwrap();
    db.apply(&agree(2)).unwrap();
    for command in [
        Command::Observe {
            run: 1,
            report: Report::Started {
                session: "fixture".into(),
                model: Model::Sol,
            },
        },
        Command::Attention {
            run: 1,
            waiting: true,
        },
        Command::Observe {
            run: 2,
            report: Report::Plan(plan()),
        },
        Command::Observe {
            run: 3,
            report: Report::Submitted,
        },
    ] {
        let s = db.snapshot().unwrap();
        db.apply(&Envelope {
            command,
            id: s.version.to_string(),
            source: "fixture".into(),
            actor: Actor::Provider,
            at: 0,
            schema: 1,
            expected: Some(s.version),
        })
        .unwrap();
    }
    let before = db.snapshot().unwrap();
    assert!(before.attention.contains(&1));
    assert!(before
        .pending
        .values()
        .any(|e| matches!(e, Effect::Check { run: 3, .. })));
    assert!(config
        .run(&path, policy(), Some("refuse"), || panic!(
            "no provider calls"
        ))
        .is_err());
    assert_eq!(db.snapshot().unwrap(), before);
    // A hold on the stopped sibling issue retires the observation only.
    // Lifting it must ask again. The unrelated live turn keeps ownership.
    let old_key = before
        .pending
        .iter()
        .find(|(_, e)| matches!(e, Effect::Check { run: 3, .. }))
        .unwrap()
        .0;
    let mut control = |command| {
        let s = db.snapshot().unwrap();
        db.apply(&Envelope {
            command,
            actor: Actor::Dot,
            source: "fixture".into(),
            id: s.version.to_string(),
            at: 0,
            expected: Some(s.version),
            schema: 1,
        })
        .unwrap()
        .state
    };
    let held = control(Command::Hold {
        issue: 2,
        reason: "cutover".into(),
    });
    assert!(!held.pending.contains_key(old_key));
    assert_eq!(held.issues[&2].tasks["a"].status, Status::Checking(3));
    assert_eq!(held.runs, before.runs);
    assert_eq!(held.attention, before.attention);
    let resumed = control(Command::Resolve {
        issue: 2,
        key: None,
        reason: "repeat observation".into(),
    });
    assert!(resumed.pending.iter().any(|(key, e)| key != old_key
        && matches!(e,Effect::Check{run:3,parent} if parent==&before.issues[&2].head)));
    db.verify_replay().unwrap();
}

#[test]
fn paired_review_policy_and_capabilities() {
    let stricter = |p: &mut serde_json::Value| p["required_approving_review_count"] = json!(2);
    assert!(!accepts("main", true, stricter));
    for branch in ["main", "integration", "branches/"] {
        for (key, value) in [
            ("required_approving_review_count", json!(0)),
            ("required_approving_review_count", json!("1")),
            ("require_last_push_approval", json!(true)),
            ("dismiss_stale_reviews", json!(true)),
            ("require_code_owner_reviews", json!(true)),
            ("bypass_pull_request_allowances", json!({})),
            ("url", json!("wrong")),
        ] {
            assert!(!accepts(branch, true, |v| v[key] = value.clone()));
        }
        assert!(!accepts(branch, true, |v| *v = json!(null)));
        assert!(!accepts(branch, true, |v| {
            v.as_object_mut()
                .unwrap()
                .remove("require_code_owner_reviews");
        }));
        assert!(!accepts(branch, false, |v| {
            v.as_object_mut().unwrap().remove("required_signatures");
        }));
        assert!(!accepts(branch, false, |v| v
            ["required_pull_request_reviews"] =
            json!(null)));
        assert!(!accepts(branch, false, |v| v
            ["required_pull_request_reviews"] =
            json!({"required_approving_review_count":2})));
        for direct in [false, true] {
            assert!(github::protection::cutover_digest(|path| {
                if path.contains(branch)
                    && path.ends_with("/required_pull_request_reviews") == direct
                {
                    None
                } else {
                    github::fixture_protection(path)
                }
            })
            .is_none());
        }
    }
    assert!(!github::supported_checks(
        &crate::factory::fixtures::policy().checks
    ));
    assert!(!github::supported_checks(&Default::default()));
}

#[test]
fn only_proven_descendants() {
    use github::cutover::{checked_base, BASELINE};
    let ahead = "a".repeat(40);
    let newer = "b".repeat(40);
    let verify = |main: &str, integration: &str, status: &str, base_ok: bool, tree_ok: bool| {
        checked_base(|path| {
            if let Some(response) = github::fixture_protection(path) {
                return Some(response);
            }
            let path = path.strip_prefix("repos/carterbs/brad-os/")?;
            for (branch, sha) in [("main", main), ("integration", integration)] {
                if path == format!("git/ref/heads/{branch}") {
                    return Some(
                        json!({"ref":format!("refs/heads/{branch}"),"object":{"sha":sha,"type":"commit"}}),
                    );
                }
                if path == format!("git/commits/{sha}") {
                    return Some(
                        json!({"sha":if tree_ok {sha}else{"bad"},"tree":{"sha":"c".repeat(40)}}),
                    );
                }
            }
            if path == format!("compare/{BASELINE}...{main}") && base_ok {
                return Some(json!({"status":"ahead","merge_base_commit":{"sha":BASELINE}}));
            }
            if path == format!("compare/{main}...{integration}") {
                return Some(json!({"status":status,"merge_base_commit":{"sha":main}}));
            }
            None
        })
    };
    assert!(verify(BASELINE, BASELINE, "", true, true).is_some());
    assert!(verify(&newer, &ahead, "ahead", true, true).is_some());
    assert!(verify(&newer, &ahead, "ahead", false, true).is_none());
    assert!(verify(BASELINE, &ahead, "diverged", true, true).is_none());
    assert!(verify(BASELINE, &ahead, "behind", true, true).is_none());
    assert!(verify(BASELINE, &ahead, "ahead", true, false).is_none());
}

#[test]
fn same_base_prompt_rotation_is_rejected() {
    use crate::factory::agents::Role;

    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("db");
    let original = manifest();
    let mut revised = original.clone();
    revised.roles.get_mut(&Role::Integrator).unwrap().prompt =
        "Use the approved configured base.".into();
    revised.digest = hash(&(
        &revised.repo,
        &revised.base,
        &revised.endpoint,
        &revised.roles,
    ));

    let old = Cutover {
        workspace: root.path(),
        agents: &original,
        rates: None,
        merge: false,
    };
    let old_pin = old.pins().unwrap().1;
    let new = Cutover {
        agents: &revised,
        ..old
    };
    let (assumed_old, new_pin) = new.pins().unwrap();
    assert_ne!(old_pin, assumed_old);
    assert_ne!(old_pin, new_pin);
    let identity = crate::factory::service::identity::check_pin(
        crate::factory::service::identity::ENDPOINT,
        &format!("{}/repo", crate::factory::service::identity::ROOT),
        &assumed_old,
    );
    assert_eq!(identity.unwrap_err(), "live deployment pin mismatch");
    eprintln!("reserved deployment identity: live deployment pin mismatch");

    let mut db = Store::open(&path, policy()).unwrap();
    db.service_init(&old_pin).unwrap();
    let before = db.snapshot().unwrap();
    for approval in [None, Some("synthetic-approval")] {
        let err = new
            .run(&path, policy(), approval, || Ok(proof()))
            .err()
            .unwrap();
        assert_eq!(err, "service configuration digest mismatch");
        eprintln!("same-base cutover: {err}");
    }
    db.require_pin(&old_pin).unwrap();
    assert_eq!(
        db.require_pin(&new_pin).unwrap_err(),
        "service pin mismatch"
    );
    assert_eq!(db.snapshot().unwrap(), before);
    db.verify_replay().unwrap();
}

#[test]
fn exact_prompt_rotation_and_rollback() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("db");
    let backup = root.path().join("rollback");
    let mut prior = manifest();
    prior
        .roles
        .get_mut(&crate::factory::agents::Role::Integrator)
        .unwrap()
        .prompt
        .push_str(identity::PRIOR_PR_TEXT);
    prior.digest = hash(&(&prior.repo, &prior.base, &prior.endpoint, &prior.roles));
    let mut revised =
        identity::rewrite_prompt(&prior, identity::PRIOR_PR_TEXT, identity::CURRENT_PR_TEXT)
            .unwrap();
    let config = Cutover {
        workspace: root.path(),
        agents: &revised,
        rates: None,
        merge: false,
    };
    let old = Cutover {
        agents: &prior,
        rates: None,
        ..config
    }
    .integration_pin()
    .unwrap();
    let new = config.integration_pin().unwrap();
    let mut db = Store::open(&path, policy()).unwrap();
    db.service_init(&old).unwrap();
    let before = db.snapshot().unwrap();
    db.backup(&backup).unwrap();
    let rotate =
        |approval| config.rotate(&path, policy(), &prior, &backup, approval, || Ok(proof()));
    let rehearsal = rotate(None).unwrap();
    assert!(!rehearsal.applied);
    assert_eq!(rehearsal.old, old);
    assert_eq!(rehearsal.new, new);
    assert!(rehearsal.rollback_sha256.is_some());
    db.require_pin(&old).unwrap();

    assert_eq!(
        rotate(Some("unapproved")).err().unwrap(),
        "stale migration approval"
    );
    let mut attempts = 0;
    assert_eq!(
        config
            .rotate(
                &path,
                policy(),
                &prior,
                &backup,
                Some(&rehearsal.approval),
                || {
                    attempts += 1;
                    let mut p = proof();
                    if attempts > 1 {
                        p.protection_digest = "drift".into();
                    }
                    Ok(p)
                }
            )
            .err()
            .unwrap(),
        "cutover evidence changed"
    );
    db.require_pin(&old).unwrap();
    let copy = Store::open(&backup, policy()).unwrap();
    copy.conn
        .execute(
            "INSERT INTO service_questions VALUES (1,'different rollback content')",
            [],
        )
        .unwrap();
    drop(copy);
    assert_eq!(
        rotate(Some(&rehearsal.approval)).err().unwrap(),
        "rollback copy differs from source"
    );
    let alias = root.path().join("hardlink");
    std::fs::hard_link(&backup, &alias).unwrap();
    assert_eq!(rotate(None).err().unwrap(), "invalid rollback file");
    std::fs::remove_file(&alias).unwrap();
    std::fs::remove_file(&backup).unwrap();
    db.backup(&backup).unwrap();
    let rehearsal = rotate(None).unwrap();
    assert!(rotate(Some(&rehearsal.approval)).unwrap().applied);
    db.require_pin(&new).unwrap();
    assert!(db.require_pin(&old).is_err());
    assert_eq!(db.snapshot().unwrap(), before);
    db.verify_replay().unwrap();
    assert!(rotate(Some(&rehearsal.approval)).is_err());
    drop(db);

    let restored = root.path().join("restored");
    std::fs::copy(&backup, &restored).unwrap();
    let restored = Store::open(&restored, policy()).unwrap();
    restored.require_pin(&old).unwrap();
    assert_eq!(restored.snapshot().unwrap(), before);
    restored.verify_replay().unwrap();

    revised
        .roles
        .get_mut(&crate::factory::agents::Role::Planner)
        .unwrap()
        .prompt
        .push_str(" forbidden change ");
    revised.digest = hash(&(
        &revised.repo,
        &revised.base,
        &revised.endpoint,
        &revised.roles,
    ));
    let drift = Cutover {
        workspace: root.path(),
        agents: &revised,
        rates: None,
        merge: false,
    };
    assert_eq!(
        drift
            .rotate(&path, policy(), &prior, &backup, None, || Ok(proof()))
            .err()
            .unwrap(),
        "unapproved deployment change"
    );
}
