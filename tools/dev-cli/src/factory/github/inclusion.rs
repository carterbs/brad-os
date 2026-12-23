//! Host-only GETs for an independent delivery review. Inclusion proves
//! history, never current behavior, acceptance, QA or release authorization.
use super::*;
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Inclusion {
    pub candidate: String,
    pub tree: String,
    pub pr: u64,
    pub pr_head: String,
    pub base: String,
    pub merge: String,
    pub integration: String,
    pub checks: BTreeSet<String>,
}

impl Inclusion {
    pub fn well_formed(&self) -> bool {
        self.pr > 0
            && [
                &self.candidate,
                &self.tree,
                &self.pr_head,
                &self.base,
                &self.merge,
                &self.integration,
            ]
            .iter()
            .all(|s| valid_sha(s))
            && self.checks == CHECKS.map(String::from).into()
            && self.base != self.merge
            && self.pr_head != self.merge
    }
}

pub fn inspect(
    policy: &Policy,
    issue: u64,
    run: u64,
    prior: u64,
    head: &str,
    candidate: &str,
    pr: u64,
) -> Option<Inclusion> {
    let deadline = Instant::now() + Duration::from_secs(45);
    verify(policy, issue, [run, prior], head, candidate, pr, |path| {
        get(path, deadline)
    })
}

fn verify(
    policy: &Policy,
    issue: u64,
    runs: [u64; 2],
    head: &str,
    candidate: &str,
    pr: u64,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<Inclusion> {
    if !valid_sha(candidate)
        || !valid_sha(head)
        || pr == 0
        || !pr_needed(issue, head, None, &mut fetch)?
    {
        return None;
    }
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch,
    };
    let integration = api.tip(INTEGRATION)?;
    let commit = api.read(&format!("git/commits/{candidate}"))?;
    let tree = oid(&commit["tree"]["sha"])?.to_owned();
    if commit["sha"] != candidate
        || commit["parents"].as_array()?.len() != 1
        || commit["parents"][0]["sha"] != head
    {
        return None;
    }
    let p = api.read(&format!("pulls/{pr}"))?;
    let pr_head = oid(&p["head"]["sha"])?.to_owned();
    let base = oid(&p["base"]["sha"])?.to_owned();
    let merge = oid(&p["merge_commit_sha"])?.to_owned();
    if p["number"] != pr
        || p["merged"] != true
        || p["state"] != "closed"
        || p["base"]["ref"] != INTEGRATION
        || p["head"]["repo"]["full_name"] != BRADOS
        || p["base"]["repo"]["full_name"] != BRADOS
        || p["head"]["ref"].as_str()?.starts_with("factory/")
        || api.parents(&merge)? != [base.clone(), pr_head.clone()]
        || !api.contains(&pr_head, candidate)
        || !matches!(api.relation(candidate, &base)?, "behind" | "diverged")
        || !api.contains(&integration, &merge)
    {
        return None;
    }
    let checks = api.checks(&pr_head, &policy.checks, None)?.ok()?;
    for run in runs {
        if !api
            .read(&format!(
                "git/matching-refs/heads/factory/task-{issue}-{run}"
            ))?
            .as_array()?
            .is_empty()
        {
            return None;
        }
    }
    if api.tip(INTEGRATION)? != integration || !pr_needed(issue, head, None, &mut api.fetch)? {
        return None;
    }
    Some(Inclusion {
        candidate: candidate.into(),
        tree,
        pr,
        pr_head,
        base,
        merge,
        integration,
        checks,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::github::tests::sha;
    use serde_json::json;
    #[test]
    fn independent_boundary_requires_positive_complete_evidence() {
        let mut policy = crate::factory::fixtures::policy();
        policy.checks = CHECKS.map(String::from).into();
        let mut paths = BTreeSet::new();
        let fixture = |p: &str| -> Option<Value> {
            if let Some(v) = fixture_protection(p) {
                return Some(v);
            }
            let path = p.strip_prefix("repos/carterbs/brad-os/")?;
            Some(match path {
                n if n.starts_with("pulls?") || n.starts_with("git/matching-refs/") => json!([]),
                n if n.starts_with("git/ref/") => {
                    json!({"ref":format!("refs/{}",&n[8..]),"object":{"type":"commit","sha":if n.ends_with("integration"){sha('f')}else{sha('a')}}})
                }
                "pulls/9" => {
                    json!({"number":9,"merged":true,"state":"closed","base":{"ref":"integration","repo":{"full_name":BRADOS},"sha":sha('c')},"head":{"ref":"codex/independent","repo":{"full_name":BRADOS},"sha":sha('d')},"merge_commit_sha":sha('e')})
                }
                n if n == format!("git/commits/{}", sha('b')) => {
                    json!({"sha":sha('b'),"tree":{"sha":sha('0')},"parents":[{"sha":sha('a')}]})
                }
                n if n == format!("git/commits/{}", sha('e')) => {
                    json!({"sha":sha('e'),"parents":[{"sha":sha('c')},{"sha":sha('d')}]})
                }
                n if n.starts_with("compare/") => {
                    json!({"status":if n.ends_with(&sha('c')){"diverged"}else{"ahead"},"merge_base_commit":{"sha":&n[8..48]}})
                }
                n if n.starts_with("commits/") => {
                    json!({"total_count":5,"check_runs":CHECKS.map(|name|json!({"name":name,"app":{"id":15368},"head_sha":sha('d'),"conclusion":"success","status":"completed"}))})
                }
                _ => panic!("{path}"),
            })
        };
        let check = |f: &mut dyn FnMut(&str) -> Option<Value>| {
            verify(&policy, 1, [3, 2], &sha('a'), &sha('b'), 9, f)
        };
        let proof = check(&mut |p| {
            paths.insert(p.to_owned());
            fixture(p)
        })
        .unwrap();
        assert!(proof.well_formed());
        assert_eq!(proof.tree, sha('0'));
        for path in paths {
            assert!(
                check(&mut |p| if p == path { None } else { fixture(p) }).is_none(),
                "{path}"
            );
        }
        for suffix in [
            "pulls/9",
            "task-1-3",
            "task-1-2",
            "per_page=100",
            "per_page=2",
        ] {
            assert!(
                check(&mut |p| {
                    let mut v = fixture(p)?;
                    if p.ends_with(suffix) {
                        if v.is_array() {
                            v = json!([{}])
                        } else if p.ends_with("pulls/9") {
                            v["merged"] = json!(false)
                        } else {
                            v["check_runs"][0]["conclusion"] = json!("failure")
                        }
                    }
                    Some(v)
                })
                .is_none(),
                "{suffix}"
            );
        }
    }
}
