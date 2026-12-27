use super::*;
use crate::factory::async_qa::{
    evidence::{Evidence, Observation, TrustedProof},
    promote::{execute, plan, Progress},
};
use std::{cell::RefCell, rc::Rc};

const APP: u64 = 12345;
const SLUG: &str = "qa-app";

fn sha(c: char) -> String {
    c.to_string().repeat(40)
}

struct Provider {
    target: Target,
    main: String,
    test_merge: String,
    published: bool,
    opened: bool,
    approved: bool,
    stale_approval: bool,
    ordinary_ci: bool,
    main_ci: bool,
    required_context: bool,
    auto_merge: bool,
    strict: bool,
    wrong_app: bool,
    forged_head_check: bool,
    forged_head_status: bool,
    bad_test_tree: bool,
    merged: bool,
    race: bool,
    check: Option<Value>,
    writes: Vec<Mutation>,
}

impl Provider {
    fn new() -> Self {
        Self {
            target: Target {
                candidate_id: "f".repeat(64),
                predecessor: sha('a'),
                head: sha('b'),
                tree: sha('c'),
            },
            main: sha('a'),
            test_merge: sha('d'),
            published: false,
            opened: false,
            approved: true,
            stale_approval: false,
            ordinary_ci: true,
            main_ci: false,
            required_context: true,
            auto_merge: false,
            strict: true,
            wrong_app: false,
            forged_head_check: false,
            forged_head_status: false,
            bad_test_tree: false,
            merged: false,
            race: false,
            check: None,
            writes: Vec::new(),
        }
    }

    fn read(&self, path: &str) -> Option<Value> {
        let branch = self.target.branch().unwrap();
        if path == "review:4" {
            return Some(json!({
                "number":4,"headRefOid":self.target.head,"baseRefOid":self.main, "isDraft":false,
                "reviewDecision":if self.approved { "APPROVED" } else { "REVIEW_REQUIRED" },
                "latestOpinionatedReviews":{"totalCount":1,"nodes":[{
                    "state":"APPROVED", "authorCanPushToRepository":true,
                    "commit":{"oid":if self.stale_approval { &self.target.predecessor } else { &self.target.head }},
                }]},
            }));
        }
        let prefix = format!("repos/{BRADOS}");
        if path == prefix {
            return Some(json!({
                "full_name":BRADOS,"archived":false,"allow_merge_commit":true,
                "allow_rebase_merge":false,"allow_squash_merge":false,"allow_auto_merge":self.auto_merge,
            }));
        }
        let endpoint = path.strip_prefix(&format!("{prefix}/"))?;
        let result = match endpoint {
            MAIN_PROTECTION => {
                let mut protection = github::fixture_protection(path)?;
                protection["required_status_checks"]["strict"] = json!(self.strict);
                if self.required_context {
                    protection["required_status_checks"]["checks"]
                        .as_array_mut()?
                        .push(json!({
                            "context": CHECK, "app_id":if self.wrong_app { APP + 1 } else { APP }
                        }));
                    protection["required_status_checks"]["contexts"]
                        .as_array_mut()?
                        .push(json!(CHECK));
                }
                protection
            }
            "git/ref/heads/main" => {
                json!({"ref":"refs/heads/main","object":{"type":"commit","sha":self.main}})
            }
            p if p.starts_with("git/matching-refs/") => {
                if self.published {
                    json!([{"ref":format!("refs/heads/{branch}"),"object":{"type":"commit","sha":self.target.head}}])
                } else {
                    json!([])
                }
            }
            p if p == format!("git/commits/{}", self.target.head) => json!({
                "sha":self.target.head,"tree":{"sha":self.target.tree},"parents":[{"sha":self.target.predecessor}],
            }),
            p if p == format!("git/commits/{}", self.test_merge)
                || p == format!("git/commits/{}", sha('e')) =>
            {
                let commit = p.rsplit('/').next()?;
                json!({"sha":commit,"tree":{"sha":if self.bad_test_tree { sha('9') } else { self.target.tree.clone() }},
                    "parents":[{"sha":self.target.predecessor},{"sha":self.target.head}]})
            }
            p if p.starts_with("compare/") => {
                json!({"status":"ahead","merge_base_commit":{"sha":self.target.predecessor}})
            }
            p if p.starts_with("pulls?") => {
                if self.opened {
                    json!([{"number":4}])
                } else {
                    json!([])
                }
            }
            "pulls/4" => json!({
                "number":4, "state":if self.merged {"closed"} else {"open"}, "merged":self.merged,
                "draft":false,"mergeable":true,"mergeable_state":if self.approved && self.check.is_some() { "clean" } else { "blocked" },
                "base":{"repo":{"full_name":BRADOS},"sha":self.main,"ref":"main"},
                "head":{"repo":{"full_name":BRADOS},"sha":self.target.head,"ref":branch},
                "merge_commit_sha": if self.merged { sha('e') } else { self.test_merge.clone() },
            }),
            p if p.contains("/check-runs?filter=all") => {
                let rows = if p.contains(&self.test_merge) {
                    self.check.clone().into_iter().collect::<Vec<_>>()
                } else if self.forged_head_check {
                    vec![json!({"name":CHECK})]
                } else {
                    Vec::new()
                };
                json!({"total_count":rows.len(),"check_runs":rows})
            }
            p if p.ends_with("/status?per_page=100") => {
                let rows = if p.contains(&self.target.head) && self.forged_head_status {
                    json!([{"context":CHECK}])
                } else {
                    json!([])
                };
                json!({"total_count":rows.as_array()?.len(),"statuses":rows})
            }
            p if p.contains("/check-runs?") => {
                let commit = p.split('/').nth(1)?;
                let ready = if commit == self.target.head {
                    self.ordinary_ci
                } else {
                    self.main_ci
                };
                let rows = if ready {
                    super::super::CHECKS.map(|name| json!({
                        "name":name,"head_sha":commit,"status":"completed","conclusion":"success","app":{"id":15368}
                    })).to_vec()
                } else {
                    Vec::new()
                };
                json!({"total_count":rows.len(),"check_runs":rows})
            }
            _ => return github::fixture_protection(path),
        };
        Some(result)
    }

    fn write(&mut self, mutation: Mutation) -> Result<(), String> {
        match &mutation {
            Mutation::Publish { .. } => self.published = true,
            Mutation::Api { path, body, .. } if path.ends_with("/pulls") => {
                assert_eq!(body["base"], "main");
                self.opened = true;
            }
            Mutation::Api { path, body, .. } if path.ends_with("/check-runs") => {
                assert_eq!(body["head_sha"], self.test_merge);
                assert_ne!(body["head_sha"], self.target.head);
                let mut check = body.clone();
                check["app"] = json!({"id":APP,"slug":SLUG});
                self.check = Some(check);
            }
            Mutation::Api { path, body, .. } if path.ends_with("/merge") => {
                assert_eq!(body["sha"], self.target.head);
                assert_eq!(body["merge_method"], "merge");
                if self.race {
                    // Model GitHub recalculating the required check object
                    // after a base change immediately before acceptance.
                    self.main = sha('7');
                    self.test_merge = sha('8');
                    assert_ne!(self.check.as_ref().unwrap()["head_sha"], self.test_merge);
                    self.writes.push(mutation);
                    return Err("GitHub requires QA on the replacement test merge".into());
                }
                self.main = sha('e');
                self.merged = true;
            }
            Mutation::Api { .. } => panic!("unexpected request"),
        }
        self.writes.push(mutation);
        Ok(())
    }
}

fn writer(state: &Rc<RefCell<Provider>>) -> GithubWriter<'static> {
    let read = Rc::clone(state);
    let write = Rc::clone(state);
    GithubWriter {
        read: Github {
            local: None,
            get: Box::new(move |path| read.borrow().read(path)),
        },
        write: Box::new(move |request| write.borrow_mut().write(request)),
        app_id: APP,
        slug: SLUG.into(),
    }
}

fn evidence(target: &Target) -> Evidence {
    Evidence {
        commit: target.head.clone(),
        tree: target.tree.clone(),
        qa_run: 1,
        observations: [(
            7,
            [(
                "works".into(),
                Observation::Passed {
                    observation: "observed".into(),
                    artifacts: ["5".repeat(64)].into(),
                },
            )]
            .into(),
        )]
        .into(),
    }
}

fn verified(report: &Evidence) -> crate::factory::async_qa::evidence::VerifiedEvidence<'_> {
    report
        .verify(
            &report.commit,
            &report.tree,
            1,
            &[(7, ["works".into()].into())].into(),
            &TrustedProof {
                commit: report.commit.clone(),
                tree: report.tree.clone(),
                qa_run: 1,
                checks_passed: true,
                artifacts: ["5".repeat(64)].into(),
                product_failures: Default::default(),
                batch: None,
            },
        )
        .unwrap()
}

fn action(status: Progress) -> Action {
    let Progress::Action(action) = status else {
        panic!("expected guarded action")
    };
    action
}

fn open(target: &Target, writer: &mut GithubWriter<'_>) {
    for want in [
        Action::PublishRef(target.clone()),
        Action::OpenPull(target.clone()),
    ] {
        let planned = action(plan(target, None, writer).unwrap());
        assert_eq!(planned, want);
        execute(target, None, &planned, writer, |_| Ok(())).unwrap();
        assert!(writer.send(&planned).is_err());
    }
}

#[test]
fn guarded_protected_lifecycle_requires_pr_review_and_normal_and_pair_ci() {
    let state = Rc::new(RefCell::new(Provider::new()));
    let target = state.borrow().target.clone();
    let mut writer = writer(&state);
    writer.provider_ready().unwrap();
    open(&target, &mut writer);
    assert!(matches!(
        plan(&target, None, &mut writer).unwrap(),
        Progress::AwaitQa
    ));
    let report = evidence(&target);
    let proof = verified(&report);
    state.borrow_mut().approved = false;
    assert!(matches!(
        plan(&target, Some(&proof), &mut writer).unwrap(),
        Progress::AwaitChecks
    ));
    state.borrow_mut().approved = true;
    state.borrow_mut().stale_approval = true;
    assert!(matches!(
        plan(&target, Some(&proof), &mut writer).unwrap(),
        Progress::AwaitChecks
    ));
    state.borrow_mut().stale_approval = false;
    state.borrow_mut().ordinary_ci = false;
    assert!(matches!(
        plan(&target, Some(&proof), &mut writer).unwrap(),
        Progress::AwaitChecks
    ));
    state.borrow_mut().ordinary_ci = true;
    let check = action(plan(&target, Some(&proof), &mut writer).unwrap());
    assert!(
        matches!(check, Action::AuthorizeMerge { ref test_merge, .. } if test_merge == &sha('d'))
    );
    let mut wrong = check.clone();
    if let Action::AuthorizeMerge { test_merge, .. } = &mut wrong {
        *test_merge = target.head.clone();
    }
    assert!(writer.send(&wrong).is_err());
    execute(&target, Some(&proof), &check, &mut writer, |_| Ok(())).unwrap();
    assert!(writer.send(&check).is_err());
    let merge = action(plan(&target, Some(&proof), &mut writer).unwrap());
    assert!(matches!(merge, Action::MergePull { number: 4, .. }));
    execute(&target, Some(&proof), &merge, &mut writer, |_| Ok(())).unwrap();
    assert!(matches!(
        plan(&target, Some(&proof), &mut writer).unwrap(),
        Progress::AwaitChecks
    ));
    state.borrow_mut().main_ci = true;
    let Progress::Promoted(receipt) = plan(&target, Some(&proof), &mut writer).unwrap() else {
        panic!("exact main failed independent readback");
    };
    assert_eq!(receipt.head, sha('e'));
    assert_eq!(receipt.tree, target.tree);
    assert_eq!(receipt.parents, [target.predecessor, target.head]);
    assert_eq!(state.borrow().writes.len(), 4);
}

#[test]
fn new_main_at_github_write_invalidates_synthetic_merge_check() {
    let state = Rc::new(RefCell::new(Provider::new()));
    let target = state.borrow().target.clone();
    let mut writer = writer(&state);
    open(&target, &mut writer);
    let report = evidence(&target);
    let proof = verified(&report);
    let check = action(plan(&target, Some(&proof), &mut writer).unwrap());
    execute(&target, Some(&proof), &check, &mut writer, |_| Ok(())).unwrap();
    let merge = action(plan(&target, Some(&proof), &mut writer).unwrap());
    state.borrow_mut().race = true;
    assert!(
        execute(&target, Some(&proof), &merge, &mut writer, |_| Ok(()))
            .unwrap_err()
            .contains("uncertain")
    );
    assert!(!state.borrow().merged);
    assert!(plan(&target, Some(&proof), &mut writer)
        .unwrap_err()
        .contains("main advanced"));
}

#[test]
fn absent_required_context_loose_policy_wrong_app_or_auto_merge_block_writes() {
    for (label, changed) in [
        (
            "missing context",
            (|s: &mut Provider| s.required_context = false) as fn(&mut Provider),
        ),
        ("non-strict", |s| s.strict = false),
        ("wrong app", |s| s.wrong_app = true),
        ("auto-merge", |s| s.auto_merge = true),
    ] {
        let mut fixture = Provider::new();
        changed(&mut fixture);
        let target = fixture.target.clone();
        let state = Rc::new(RefCell::new(fixture));
        let mut writer = writer(&state);
        assert!(writer.provider_ready().is_err(), "{label}");
        assert!(writer.send(&Action::PublishRef(target)).is_err(), "{label}");
        assert!(state.borrow().writes.is_empty());
    }
}

#[test]
fn wrong_tree_and_head_status_fallback_fail_closed() {
    for changed in [
        (|s: &mut Provider| s.bad_test_tree = true) as fn(&mut Provider),
        |s| s.forged_head_status = true,
        |s| s.forged_head_check = true,
    ] {
        let state = Rc::new(RefCell::new(Provider::new()));
        let target = state.borrow().target.clone();
        let mut writer = writer(&state);
        open(&target, &mut writer);
        changed(&mut state.borrow_mut());
        let report = evidence(&target);
        let proof = verified(&report);
        assert!(plan(&target, Some(&proof), &mut writer).is_err());
        assert_eq!(state.borrow().writes.len(), 2);
    }
}
