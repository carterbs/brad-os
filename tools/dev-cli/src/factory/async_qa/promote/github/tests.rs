use super::*;
use serde_json::json;

fn sha(c: char) -> String {
    c.to_string().repeat(40)
}

fn ref_value(branch: &str, commit: char) -> Value {
    json!({"ref":format!("refs/heads/{branch}"), "object":{"type":"commit","sha":sha(commit)}})
}

fn checks(head: &str) -> Value {
    json!({"total_count":CHECKS.len(), "check_runs":CHECKS.map(|name| json!({
        "name":name, "app":{"id":15368}, "head_sha":head,
        "status":"completed", "conclusion":"success"
    }))})
}

#[test]
fn only_complete_exact_commit_check_runs_from_the_trusted_app_pass() {
    let head = sha('2');
    for variant in [
        None,
        Some("wrong-sha"),
        Some("partial"),
        Some("failure"),
        Some("duplicates"),
        Some("app"),
    ] {
        let mut rows = checks(&head);
        match variant {
            Some("wrong-sha") => rows["check_runs"][0]["head_sha"] = json!(sha('5')),
            Some("partial") => rows["total_count"] = json!(100),
            Some("failure") => rows["check_runs"][0]["conclusion"] = json!("failure"),
            Some("app") => rows["check_runs"][0]["app"]["id"] = json!(11),
            Some("duplicates") => {
                let duplicate = rows["check_runs"][0].clone();
                rows["check_runs"].as_array_mut().unwrap().push(duplicate);
                rows["total_count"] = json!(CHECKS.len() + 1);
            }
            _ => {}
        }
        let mut github = Github {
            get: |path: &str| {
                assert!(path.ends_with(&format!(
                    "commits/{head}/check-runs?filter=latest&per_page=100"
                )));
                Some(rows.clone())
            },
            local: None,
        };
        let result = github.checks_passed(&head);
        match variant {
            None => assert!(result.unwrap()),
            Some("partial") => assert!(result.is_err()),
            _ => assert!(!result.unwrap()),
        }
        assert!(github.checks_passed("not a SHA").is_err());
    }
}

#[test]
fn observations_bound_absence_refs_prs_ancestry_and_main_protection() {
    let branch = format!("factory/release-{}", "a".repeat(64));
    let mut github = Github {
        get: |path: &str| {
            let path = path.strip_prefix(&format!("repos/{BRADOS}/")).unwrap();
            match path {
                "git/ref/heads/main" => Some(ref_value("main", '1')),
                "git/ref/heads/integration" => Some(ref_value("integration", '2')),
                p if p == format!("git/matching-refs/heads/{branch}") => {
                    Some(json!([ref_value(&branch, '2')]))
                }
                p if p.starts_with("git/matching-refs/") => Some(json!([])),
                p if p == format!("git/commits/{}", sha('2')) => Some(json!({
                    "sha":sha('2'), "tree":{"sha":sha('3')}, "parents":[{"sha":sha('1')}]
                })),
                p if p == format!("compare/{}...{}", sha('1'), sha('2')) => Some(json!({
                    "status":"ahead", "merge_base_commit":{"sha":sha('1')}
                })),
                p if p.starts_with("compare/") => Some(json!({"status":"diverged"})),
                p if p
                    == format!(
                        "pulls?state=all&head=carterbs%3A{}&per_page=100",
                        branch.replace('/', "%2F")
                    ) =>
                {
                    Some(json!([{"number":3}]))
                }
                p if p.starts_with("pulls?") => Some(json!([])),
                "pulls/3" => Some(json!({
                    "number":3, "state":"open", "merged":false, "draft":false, "mergeable":true, "mergeable_state":"clean",
                    "head":{"sha":sha('2'),"ref":branch,"repo":{"full_name":BRADOS}},
                    "base":{"sha":sha('1'),"ref":"main","repo":{"full_name":BRADOS}}
                })),
                p => github::fixture_protection(&format!("repos/{BRADOS}/{p}")),
            }
        },
        local: None,
    };
    assert_eq!(github.protection().unwrap().len(), 64);
    assert_eq!(github.tip("main").unwrap(), Some(sha('1')));
    assert_eq!(github.tip("integration").unwrap(), Some(sha('2')));
    assert_eq!(github.tip(&branch).unwrap(), Some(sha('2')));
    let empty = format!("factory/release-{}", "b".repeat(64));
    assert_eq!(github.tip(&empty).unwrap(), None);
    assert_eq!(github.pull(&empty).unwrap(), None);
    assert!(github.tip("../main").is_err());
    assert!(github.pull("main").is_err());
    assert_eq!(
        github.commit(&sha('2')).unwrap(),
        Commit {
            tree: sha('3'),
            parents: vec![sha('1')]
        }
    );
    assert!(github.commit(&sha('3')).is_err());
    assert!(github.commit("bad").is_err());
    assert!(github.contains(&sha('1'), &sha('2')).unwrap());
    assert!(github.contains(&sha('1'), &sha('1')).unwrap());
    assert!(!github.contains(&sha('2'), &sha('1')).unwrap());
    assert!(github.contains("bad", &sha('1')).is_err());
    assert_eq!(
        github.pull(&branch).unwrap(),
        Some(Pull {
            number: 3,
            base: sha('1'),
            head: sha('2'),
            state: PullState::Open { clean: true },
        })
    );
}

#[test]
fn ambiguous_empty_cross_repository_and_stale_results_fail_closed() {
    let branch = format!("factory/release-{}", "a".repeat(64));
    for mode in [
        "offline",
        "wrong",
        "ambiguous",
        "merged",
        "closed",
        "unknown",
    ] {
        let mut github = Github {
            get: |path: &str| match (
                mode,
                path.split(&format!("repos/{BRADOS}/")).last().unwrap(),
            ) {
                ("offline", _) => None,
                (_, "git/ref/heads/main") => Some(ref_value("integration", '1')),
                (_, p) if p.starts_with("git/commits/") => Some(json!({"sha":sha('4')})),
                (_, p) if p.starts_with("compare/") => {
                    Some(json!({"status":"ahead","merge_base_commit":{"sha":sha('4')}}))
                }
                ("ambiguous", p) if p.starts_with("git/matching-refs/") => {
                    Some(json!([ref_value(&branch, '1'), ref_value(&branch, '2')]))
                }
                (_, p) if p.starts_with("git/matching-refs/") => {
                    Some(json!([ref_value("main", '1')]))
                }
                ("ambiguous", p) if p.starts_with("pulls?") => {
                    Some(json!([{"number":3},{"number":4}]))
                }
                (_, p) if p.starts_with("pulls?") => Some(json!([{"number":3}])),
                ("unknown", "pulls/3") => Some(json!({
                    "number":3, "state":"unknown", "merged":false,
                    "head":{"ref":branch,"repo":{"full_name":BRADOS}},
                    "base":{"ref":"main","repo":{"full_name":BRADOS}},
                })),
                (_, "pulls/3") => Some(json!({
                    "number":3,"state":"closed","merged":mode=="merged","merge_commit_sha":sha('4'),
                    "head":{"sha":sha('2'),"ref":branch,"repo":{"full_name":if mode=="wrong" {"other/brad-os"} else {BRADOS}}},
                    "base":{"sha":sha('1'),"ref":"main","repo":{"full_name":BRADOS}}
                })),
                _ => None,
            },
            local: None,
        };
        assert!(github.tip(&branch).is_err());
        assert!(github.tip("main").is_err());
        assert!(github.commit(&sha('1')).is_err());
        assert!(github.contains(&sha('1'), &sha('2')).is_err());
        match mode {
            "merged" => assert_eq!(
                github.pull(&branch).unwrap().unwrap().state,
                PullState::Merged(sha('4'))
            ),
            "closed" => assert_eq!(
                github.pull(&branch).unwrap().unwrap().state,
                PullState::Closed
            ),
            _ => assert!(github.pull(&branch).is_err()),
        }
    }
}

#[test]
fn an_expired_read_budget_stays_offline_and_uses_only_immutable_local_objects() {
    use crate::factory::async_qa::promote::fixture::LocalRemote;
    use std::time::Duration;
    let mut fixture = LocalRemote::new();
    let main = fixture.tip("main").unwrap().unwrap();
    let (head, tree) = fixture.add_integration("known local candidate");
    let expired = Instant::now() - Duration::from_secs(1);
    let mut github = Github::until(expired, Some(fixture.path()));
    assert!(github.tip("main").unwrap_err().contains("unavailable"));
    assert_eq!(
        github.commit(&head).unwrap(),
        Commit {
            tree,
            parents: vec![main.clone()]
        }
    );
    assert!(github.contains(&main, &head).unwrap());
    assert!(Github::until(expired, None)
        .commit(&head)
        .unwrap_err()
        .contains("unavailable"));
}
