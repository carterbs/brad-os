use super::*;
use crate::factory::{
    fixtures::policy,
    github::tests::{attach_proof, check, sha},
    *,
};
use serde_json::json;

fn sample(publish: bool) -> Snapshot {
    let mut s = check();
    attach_proof(&mut s);
    if publish {
        let key = s.pending.keys().next().unwrap().clone();
        s.receive(
            &policy(),
            key,
            Receipt::Verified {
                candidate: Some(sha('b')),
            },
        )
        .unwrap();
    }
    s
}

fn file(path: &str) -> Value {
    json!({"filename":path, "status":"modified","sha":sha('e')})
}
fn comparison(status: &str, root: char, path: &str) -> Value {
    json!({"status":status,"merge_base_commit":{"sha":sha(root)},"files":[file(path)]})
}

fn fixture(path: &str, fault: &str) -> Option<Value> {
    if let Some(mut result) = fixture_protection(path) {
        if path.ends_with("/integration/protection") {
            result["required_status_checks"]["strict"] = json!(fault == "strict");
            if fault == "unprotected" {
                result["allow_force_pushes"]["enabled"] = json!(true)
            }
        }
        return Some(result);
    }
    let path = path.strip_prefix("repos/carterbs/brad-os/")?;
    if let Some(name) = path.strip_prefix("git/ref/heads/") {
        let head = match name {
            "factory/task-1-2" => {
                if fault == "moved-task" {
                    'f'
                } else {
                    'b'
                }
            }
            "factory/issue-1" => {
                if fault == "moved-issue" {
                    'd'
                } else {
                    'b'
                }
            }
            INTEGRATION => {
                if matches!(fault, "advanced" | "strict" | "foreign" | "prior-fork") {
                    'f'
                } else {
                    'd'
                }
            }
            _ => return None,
        };
        return Some(
            json!({"ref":format!("refs/heads/{name}"),"object":{"type":"commit","sha":sha(head)}}),
        );
    }
    if path == format!("git/commits/{}", sha('b')) {
        let parents = match fault {
            "reversed" => vec!['d', 'a'],
            "octopus" => vec!['a', 'd', 'f'],
            "same" => vec!['a', 'a'],
            _ => vec!['a', 'd'],
        };
        let mut message = format!("QA-Tree: {}\nQA-Tests: suite passed\nQA-Review: reviewed\nQA-UI: verified\nQA-Resolution: checked old and new UI behaviors\nQA-Log: {}",sha('c'),"a".repeat(64));
        match fault {
            "log" => message.push('!'),
            "resolution" => message.push_str("\nQA-Resolution: second value"),
            "ui" => message = message.replace("QA-UI: verified", "QA-UI: N/A"),
            _ => {}
        }
        return Some(
            json!({"sha":sha('b'), "tree":{"sha":sha(if fault=="untested"{'d'}else{'c'})},
            "parents":parents.into_iter().map(|c|json!({"sha":sha(c)})).collect::<Vec<_>>(),"message":message}),
        );
    }
    let compare = |a, b| path == format!("compare/{}...{}", sha(a), sha(b));
    if compare('d', 'f') {
        return Some(comparison(
            if fault == "foreign" {
                "diverged"
            } else {
                "ahead"
            },
            'd',
            "unrelated",
        ));
    }
    if compare('f', 'a') {
        let root = if fault == "prior-fork" { '8' } else { '9' };
        return Some(comparison("diverged", root, "src/app.rs"));
    }
    if compare('a', 'b') {
        let root = if fault == "not-ff" { '8' } else { 'a' };
        return Some(comparison("ahead", root, "src/app.rs"));
    }
    if compare('d', 'a') {
        return Some(comparison("diverged", '9', "src/app.rs"));
    }
    if compare('a', 'd') {
        return Some(comparison("diverged", '9', "src/app.rs"));
    }
    if compare('d', 'b') {
        let mut diff = comparison("ahead", 'd', "src/app.rs");
        match fault {
            "partial" => diff["files"] = json!(vec![file("src/app.rs"); 300]),
            "rename" => diff["files"][0]["previous_filename"] = json!("unapproved"),
            "scope" => diff["files"][0]["filename"] = json!("other/path"),
            "dotdot" => diff["files"][0]["filename"] = json!("src/../other"),
            "hidden" => return None,
            "root" => diff["merge_base_commit"]["sha"] = json!(sha('1')),
            _ => {}
        }
        return Some(diff);
    }
    None
}

#[test]
fn checked_and_published_merge_proofs_are_independently_authenticated() {
    for publish in [false, true] {
        let s = sample(publish);
        let effect = s.pending.values().next().unwrap();
        let observe = |fault| {
            inspect(BRADOS, INTEGRATION, &policy(), &s, effect, |p| {
                fixture(p, fault)
            })
            .unwrap()
        };
        let expected = if publish {
            Receipt::Published(sha('b'))
        } else {
            Receipt::Verified {
                candidate: Some(sha('b')),
            }
        };
        for ok in ["", "advanced"] {
            assert_eq!(observe(ok), Some(expected.clone()), "{publish} {ok}");
        }
        for bad in [
            "reversed",
            "octopus",
            "same",
            "unprotected",
            "moved-task",
            "moved-issue",
            "strict",
            "foreign",
            "prior-fork",
            "not-ff",
            "untested",
            "ui",
            "log",
            "resolution",
            "partial",
            "rename",
            "scope",
            "dotdot",
            "root",
            "hidden",
        ] {
            assert!(
                matches!(observe(bad), None | Some(Receipt::Failed(_))),
                "{publish} {bad}"
            );
        }
    }
}

#[test]
fn unrelated_changes_must_survive_unchanged_and_without_overlapping_the_base() {
    let mut s = sample(false);
    let i = s.issues.get_mut(&1).unwrap();
    let mut sibling = i.tasks["a"].clone();
    sibling.spec.key = "sibling".into();
    sibling.status = Status::Satisfied(1);
    sibling.spec.paths = BTreeSet::from(["other".into()]);
    i.tasks.insert("sibling".into(), sibling);
    let owner = &i.tasks["a"];
    let mut old = comparison("diverged", '9', "src/app.rs");
    let mut new = comparison("ahead", 'd', "src/app.rs");
    let mut incoming = comparison("diverged", '9', "src/app.rs");
    let mut first_parent = comparison("ahead", 'a', "src/app.rs");
    let extra = file("other/ok.rs");
    old["files"].as_array_mut().unwrap().push(extra.clone());
    assert!(!preserved(i, owner, &old, &new, &incoming, &first_parent));
    new["files"].as_array_mut().unwrap().push(extra.clone());
    assert!(preserved(i, owner, &old, &new, &incoming, &first_parent));
    new["files"][1]["sha"] = json!(sha('d'));
    assert!(!preserved(i, owner, &old, &new, &incoming, &first_parent));
    new["files"][1] = extra.clone();
    // A chmod alone leaves the blob and status unchanged against the base.
    first_parent["files"]
        .as_array_mut()
        .unwrap()
        .push(extra.clone());
    assert!(!preserved(i, owner, &old, &new, &incoming, &first_parent));
    first_parent["files"].as_array_mut().unwrap().pop();
    incoming["files"].as_array_mut().unwrap().push(extra);
    assert!(!preserved(i, owner, &old, &new, &incoming, &first_parent));
}

#[test]
fn absent_refs_trigger_repair_only_after_independent_confirmation() {
    let s = sample(false);
    let e = s.pending.values().next().unwrap();
    for fault in [
        "", "first", "moved", "hidden", "unknown", "auth", "nonempty",
    ] {
        let result = poll_with(BRADOS, INTEGRATION, &policy(), &s, e, |path| {
            if path.contains("/git/matching-refs/heads/factory/task-") {
                return Ok(if fault == "nonempty" {
                    json!([{}])
                } else {
                    json!([])
                });
            }
            if path.contains("/git/matching-refs/heads/factory/issue-") {
                return Ok(if fault == "hidden" {
                    json!([{}])
                } else {
                    json!([])
                });
            }
            if path.ends_with("/git/ref/heads/integration") {
                if fault == "unknown" {
                    return Err(GH_DOWN);
                }
                return Ok(
                    json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":sha('a')}}),
                );
            }
            if path.ends_with("/git/ref/heads/factory/issue-1")
                && !matches!(fault, "first" | "hidden" | "unknown")
            {
                return Ok(
                    json!({"ref":"refs/heads/factory/issue-1","object":{"type":"commit","sha":sha(if fault=="moved"{'b'}else{'a'})}}),
                );
            }
            Err(if fault == "auth" {
                GH_DENIED
            } else {
                GH_HIDDEN
            })
        });
        if matches!(fault, "" | "first") {
            assert_eq!(
                result,
                Ok(Some(Receipt::Failed(GH_MISSING.into()))),
                "{fault}"
            );
        } else {
            assert!(result.is_err(), "{fault} {result:?}");
        }
    }
}

#[test]
fn typed_gate_returns_the_protected_parent_without_legacy_assessment() {
    let mut s = sample(false);
    let i = s.issues.get_mut(&1).unwrap();
    i.tasks.get_mut("a").unwrap().status = Status::Satisfied(2);
    i.tasks
        .get_mut("a")
        .unwrap()
        .spec
        .deps
        .insert("prerequisite".into());
    let i = &s.issues[&1];
    let feedback = |path| {
        gate_conflict(
            &policy(),
            &s,
            1,
            i,
            &sha('d'),
            &comparison("diverged", 'a', path),
        )
    };
    let text = feedback("src/app.rs");
    assert!(text.contains(&sha('d')) && text.contains(&i.head));
    assert!(!text.starts_with(crate::factory::service::decisions::SCOPE));
    assert!(feedback("other/path").starts_with(crate::factory::service::decisions::SCOPE));
}

#[test]
fn typed_one_parent_scope_is_enforced_even_outside_the_live_profile() {
    for publish in [false, true] {
        let s = sample(publish);
        let observe = |file: &str| {
            inspect(BRADOS,INTEGRATION,&policy(),&s,s.pending.values().next().unwrap(),|p|{
                if p.ends_with("?per_page=100") {
                    Some(json!({"sha":sha('b'),"files":[{"filename":file,"status":"modified","patch":"+a","changes":1}]}))
                } else {
                    let mut value=fixture(p,"")?;
                    if p.contains("git/commits/") {value["parents"]=json!([{"sha":sha('a')}]);}
                    Some(value)
                }
            }).unwrap()
        };
        assert!(matches!(
            observe("src/app.rs"),
            Some(Receipt::Verified { .. } | Receipt::Published(_))
        ));
        for bad in ["other/app.rs", "src/../other/app.rs"] {
            assert!(matches!(observe(bad), Some(Receipt::Failed(_))));
        }
    }
}

#[test]
fn concurrent_fast_forward_and_lost_issue_race_have_determinate_outcomes() {
    for publish in [false, true] {
        let s = sample(publish);
        let observe = |relation: &str| {
            inspect(BRADOS,INTEGRATION,&policy(),&s,s.pending.values().next().unwrap(),|p|{
                if p.ends_with("/git/ref/heads/factory/issue-1") {
                    return Some(json!({"ref":"refs/heads/factory/issue-1","object":{"type":"commit","sha":sha('f')}}));
                }
                if p.ends_with(&format!("compare/{}...{}",sha('b'),sha('f'))) {
                    return Some(comparison(relation, if relation=="ahead" {'b'} else {'a'},"src/other.rs"));
                }
                if p.ends_with(&format!("compare/{}...{}",sha('a'),sha('f'))) {
                    return Some(comparison("ahead",'a',"src/other.rs"));
                }
                fixture(p,"")
            }).unwrap()
        };
        assert!(matches!(
            observe("ahead"),
            Some(Receipt::Verified { .. } | Receipt::Published(_))
        ));
        assert!(matches!(observe("diverged"), Some(Receipt::Failed(_))));
        assert_eq!(observe("unknown"), None);
    }
}

#[test]
fn missing_issue_publication_needs_a_visible_base_and_positive_absence() {
    let s = sample(false);
    let effect = s.pending.values().next().unwrap();
    let poll = |missing: bool| {
        poll_with(BRADOS, INTEGRATION, &policy(), &s, effect, |p| {
            if p.ends_with("git/ref/heads/factory/issue-1") {
                return Err(GH_HIDDEN);
            }
            if p.ends_with("git/matching-refs/heads/factory/issue-1") {
                return Ok(if missing { json!([]) } else { json!([{}]) });
            }
            fixture(p, "").ok_or(GH_DOWN)
        })
    };
    assert!(matches!(poll(true), Ok(Some(Receipt::Failed(_)))));
    assert_eq!(poll(false), Err(GH_HIDDEN.into()));
}

#[test]
fn wait_only_for_the_pending_publication_of_the_actual_parent() {
    let mut s = sample(false);
    let e = s.pending.values().next().unwrap().clone();
    let i = s.issues.get_mut(&1).unwrap();
    let mut sibling = i.tasks["a"].clone();
    sibling.spec.key = "sibling".into();
    sibling.status = Status::Checking(3);
    i.tasks.insert("sibling".into(), sibling);
    let poll = |s: &Snapshot, peer| {
        inspect(BRADOS,INTEGRATION,&policy(),s,&e,|p|{
        if p.ends_with("/git/ref/heads/factory/task-1-3"){
            return Some(json!({"ref":"refs/heads/factory/task-1-3","object":{"type":"commit","sha":sha(peer)}}));
        }
        fixture(p,"reversed")
    }).unwrap()
    };
    assert_eq!(poll(&s, 'd'), None);
    assert!(matches!(poll(&s, 'c'), Some(Receipt::Failed(_))));
    s.runs.insert(3, s.runs[&2].clone());
    s.pending.insert(
        "sibling".into(),
        Effect::Publish {
            run: 3,
            parent: sha('a'),
            candidate: sha('d'),
        },
    );
    assert_eq!(poll(&s, 'c'), None);
}

#[test]
fn hold_and_cancel_can_reconcile_an_already_submitted_publication() {
    let mut s = sample(true);
    let poll = |s: &Snapshot| {
        inspect(
            BRADOS,
            INTEGRATION,
            &policy(),
            s,
            s.pending.values().next().unwrap(),
            |p| fixture(p, ""),
        )
        .unwrap()
    };
    s.paused.insert(1);
    assert_eq!(poll(&s), Some(Receipt::Published(sha('b'))));
    s.issues.get_mut(&1).unwrap().phase = Phase::Cancelling;
    assert_eq!(poll(&s), Some(Receipt::Published(sha('b'))));
}

#[test]
fn cancellation_consumes_a_rejected_in_flight_publication_without_repair() {
    let mut s = sample(true);
    let key = s.pending.keys().next().unwrap().clone();
    s.control(&policy(), crate::factory::Command::Cancel(1))
        .unwrap();
    let rejected = inspect(BRADOS, INTEGRATION, &policy(), &s, &s.pending[&key], |p| {
        fixture(p, "untested")
    })
    .unwrap()
    .unwrap();
    assert!(matches!(rejected, Receipt::Failed(_)));
    s.receive(&policy(), key, rejected).unwrap();
    s.advance().unwrap();
    assert_eq!(s.issues[&1].phase, Phase::Cancelled);
    assert_eq!(s.issues[&1].head, sha('a'));
    assert_eq!(s.issues[&1].tasks["a"].repairs, 0);
    assert!(s.pending.is_empty());
}
