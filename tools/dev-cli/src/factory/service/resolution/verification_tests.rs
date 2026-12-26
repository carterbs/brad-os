use super::*;
use crate::factory::{fixtures::policy, github::tests::sha, service::ownership::tests::stopped};

fn setup() -> Snapshot {
    let mut s = stopped(Kind::Code, true);
    let i = s.get(1).unwrap();
    i.pr = Some("7".into());
    i.tasks.get_mut("a").unwrap().status = Status::Blocked("Codex reported a blocker".into());
    let past = s.runs.get_mut(&2).unwrap();
    past.parent = Some(0);
    let mut prior = past.clone();
    prior.parent = None;
    s.runs.insert(0, prior);
    s.feedback.insert(
        0,
        format!("Verify already landed work at {} on {}", sha('c'), sha('b')),
    );
    s
}

fn read(path: &str) -> Option<Value> {
    if path.ends_with("git/ref/heads/factory/issue-1") {
        return Some(
            json!({"ref":"refs/heads/factory/issue-1","object":{"type":"commit","sha":sha('b')}}),
        );
    }
    if path.contains("/matching-refs/") {
        return Some(json!([]));
    }
    if path.contains("/compare/") {
        return Some(json!({"status":"ahead","merge_base_commit":{"sha":sha('a')}}));
    }
    github::integration_delivery::fixture(path, github::INTEGRATION, true)
}

#[test]
fn interrupted_verification_has_no_publication_authority_and_cannot_loop() {
    let s = setup();
    let cmd = choose(
        &s,
        &policy(),
        11,
        |n, why| n == 2 && why == "Codex reported a blocker",
        read,
    )
    .unwrap();
    let mut next = decide(&s, &cmd, &policy()).unwrap().state;
    assert_eq!(s.issues[&1].head, next.issues[&1].head);
    assert_eq!(s.issues[&1].pr, next.issues[&1].pr);
    let a = assignment(&next, 3).unwrap();
    let mut p = json!({"publication":{"issue_ref":"bad"},"task":{"paths":["anything"]},"allowed_paths":["anything"]});
    restrict(&mut p, &a);
    assert!(p.get("publication").is_none());
    assert_eq!(p["allowed_paths"], json!([]));
    assert_eq!(p["recheck"]["integration"], sha('c'));
    assert_eq!(p["recheck"]["pr_head"], sha('b'));
    assert!(assignment(&next, 2).is_none());
    let model = next.issues[&1].tasks["a"].spec.model;
    next.observe(
        &policy(),
        3,
        Binding::new(3, "new".into(), "turn".into())
            .unwrap()
            .started(model),
    )
    .unwrap();
    next.observe(
        &policy(),
        3,
        Report::Continue("Updated guest scenario".into()),
    )
    .unwrap();
    next.refill(&policy()).unwrap();
    assert_eq!(assignment(&next, 4), Some(a));
    next.observe(
        &policy(),
        4,
        Binding::new(4, "other".into(), "turn".into())
            .unwrap()
            .started(model),
    )
    .unwrap();
    next.observe(
        &policy(),
        4,
        Report::Blocked("Codex reported a blocker".into()),
    )
    .unwrap();
    assert!(choose(&next, &policy(), 17, |_, _| true, |_| panic!()).is_none());
}

#[test]
fn held_unbound_stale_and_unverified_attempts_never_grant_access() {
    for change in [
        |s: &mut Snapshot| {
            s.paused.insert(1);
        },
        |s: &mut Snapshot| {
            s.recovering.insert(2);
        },
        |s: &mut Snapshot| {
            s.feedback.clear();
        },
        |s: &mut Snapshot| {
            s.feedback.insert(0, "New assignment".into());
        },
        |s: &mut Snapshot| {
            s.runs.get_mut(&2).unwrap().quarantine = Some("uncertain".into());
        },
        |s: &mut Snapshot| {
            s.runs.get_mut(&2).unwrap().parent = None;
        },
        |s: &mut Snapshot| {
            s.runs.get_mut(&0).unwrap().revision += 1;
        },
        |s: &mut Snapshot| {
            s.get(1).unwrap().tasks.get_mut("a").unwrap().retries = 1;
        },
        |s: &mut Snapshot| {
            s.capacity = Some((0, Default::default()));
        },
        |s: &mut Snapshot| {
            s.assigned_sources.clear();
        },
        |s: &mut Snapshot| {
            s.attention.insert(2);
        },
    ] {
        let mut s = setup();
        change(&mut s);
        assert!(choose(&s, &policy(), 11, |_, _| true, read).is_none());
    }
    let s = setup();
    assert!(choose(&s, &policy(), 11, |_, _| false, |_| panic!()).is_none());
    for omitted in [
        "pulls/7",
        "matching-refs",
        "check-runs",
        "branches/integration/protection",
        "ref/heads/factory/issue-1",
    ] {
        assert!(choose(
            &s,
            &policy(),
            11,
            |_, _| true,
            |path| if path.contains(omitted) {
                None
            } else {
                read(path)
            }
        )
        .is_none());
    }
    assert!(choose(
        &s,
        &policy(),
        11,
        |_, _| true,
        |path| if path.contains("matching-refs") {
            Some(json!([{}]))
        } else {
            read(path)
        }
    )
    .is_none());
    assert!(choose(&s,&policy(),11,|_,_|true,|path|if path.ends_with("ref/heads/factory/issue-1"){Some(json!({"ref":"refs/heads/factory/issue-1","object":{"type":"commit","sha":sha('e')}}))}else{read(path)}).is_none());
}

#[test]
fn a_recheck_records_verified_observations_but_cannot_publish_or_adopt_a_later_head() {
    let s = setup();
    let cmd = choose(&s, &policy(), 11, |_, _| true, read).unwrap();
    let next = decide(&s, &cmd, &policy()).unwrap().state;
    let evidence = TaskProof {
        head: sha('a'),
        tree: Some(sha('e')),
        observations: BTreeMap::from([("criterion".into(), "exercise and meal checked".into())]),
    };
    let submit = Report::Proven(evidence);
    assert!(review(&s, 2, &submit, |_, _| panic!()).is_none());
    assert!(review(&next, 3, &Report::Continue("work".into()), |_, _| panic!()).is_none());
    let (r, q) = review(&next, 3, &submit, |commit, tree| {
        commit == sha('c') && tree == sha('e')
    })
    .unwrap();
    assert!(matches!(r, Report::Blocked(reason) if reason.contains("inclusion review")));
    let msg = q.unwrap();
    assert!(
        msg.contains(&sha('c'))
            && msg.contains(&sha('e'))
            && msg.contains("exercise and meal checked")
    );
    // Even when the worker gave a well-formed result and a matching tree,
    // no enrollment means no remote lookup, handoff or publication.
    let pool = tempfile::tempdir().unwrap();
    let (r, q) = review(&next, 3, &submit, |commit, tree| {
        receipt(pool.path(), &next, 3, commit, tree)
    })
    .unwrap();
    assert!(matches!(r, Report::Continue(_)) && q.is_none());
    let malformed = Report::Proven(TaskProof {
        head: sha('a'),
        tree: None,
        observations: Default::default(),
    });
    assert!(matches!(
        review(&next, 3, &malformed, |_, _| panic!()),
        Some((Report::Continue(_), None))
    ));
    let mut revised = next.clone();
    revised.runs.get_mut(&2).unwrap().revision += 1;
    assert!(assignment(&revised, 3).is_none());
}

#[test]
fn evidence_needs_matching_enrollment_commit_tree_and_host_receipt() {
    let tmp = tempfile::tempdir().unwrap();
    let check = |body: Option<Value>, verified: bool| {
        match_receipt(
            tmp.path(),
            3,
            &sha('b'),
            &sha('d'),
            |path| {
                assert_eq!(
                    path,
                    format!("repos/carterbs/brad-os/git/commits/{}", sha('b'))
                );
                body
            },
            || verified,
        )
    };
    let expected = Some(json!({"sha":sha('b'),"tree":{"sha":sha('d')}}));
    assert!(!check(expected.clone(), true));
    let dir = tmp.path().join("receipts/3");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("latest"), "fixture").unwrap();
    assert!(!check(None, true));
    assert!(!check(
        Some(json!({"sha":sha('a'),"tree":{"sha":sha('d')}})),
        true
    ));
    assert!(!check(
        Some(json!({"sha":sha('b'),"tree":{"sha":sha('a')}})),
        true
    ));
    assert!(!check(expected.clone(), false));
    assert!(check(expected, true));
}
