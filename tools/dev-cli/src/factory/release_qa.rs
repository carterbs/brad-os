//! Private pre-promotion evidence. This never advances the distribution ledger.
use super::*;
use serde_json::{json, Value};

#[derive(Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Candidate {
    pub main: String,
    pub integration: String,
    pub history: Vec<String>,
    pub intents: BTreeMap<u64, (String, Intent)>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct IntegrationResult {
    pub candidate: String,
    pub log_sha256: String,
    pub passed: bool,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Evidence {
    pub candidate: String,
    pub integration_tests: IntegrationResult,
    pub exploratory_ui: String,
    pub observations: BTreeMap<u64, BTreeMap<String, String>>,
    pub failures: Vec<String>,
}

fn sha(s: &str) -> bool {
    s.len() == 40
        && s.bytes()
            .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
}

impl Candidate {
    pub fn freeze(
        state: &Snapshot,
        main: &str,
        integration: &str,
        history: Vec<String>,
    ) -> Result<Self, String> {
        let commits: BTreeSet<_> = history.iter().collect();
        if !sha(main)
            || !sha(integration)
            || history.last().map(String::as_str) != Some(integration)
            || history.iter().any(|s| !sha(s) || s == main)
            || commits.len() != history.len()
        {
            return Err("invalid first-parent history".into());
        }
        let mut intents = BTreeMap::new();
        let mut included = BTreeSet::new();
        for (&id, issue) in &state.issues {
            if let Phase::Merged(commit) = &issue.phase {
                if commits.contains(commit) {
                    if !included.insert(commit)
                        || hash(&issue.intent) != issue.digest
                        || issue.intent.criteria.is_empty()
                    {
                        return Err("ambiguous merge or intent".into());
                    }
                    intents.insert(id, (commit.clone(), issue.intent.clone()));
                }
            }
        }
        if intents.is_empty() {
            return Err("empty release".into());
        }
        Ok(Self {
            main: main.into(),
            integration: integration.into(),
            history,
            intents,
        })
    }

    pub fn verify(&self, proof: &Evidence) -> Result<(), String> {
        if proof.candidate != hash(self)
            || !proof.failures.is_empty()
            || !proof.integration_tests.passed
            || proof.integration_tests.candidate != proof.candidate
            || proof.integration_tests.log_sha256.len() != 64
            || !proof
                .integration_tests
                .log_sha256
                .bytes()
                .all(|c| c.is_ascii_hexdigit())
            || proof.exploratory_ui.trim().is_empty()
            || proof.observations.len() != self.intents.len()
            || self.intents.iter().any(|(id, (_, intent))| {
                proof.observations.get(id).is_none_or(|results| {
                    results.len() != intent.criteria.len()
                        || intent.criteria.iter().any(|criterion| {
                            results.get(criterion).is_none_or(|r| r.trim().is_empty())
                        })
                })
            })
        {
            return Err("hold promotion: stale, failed or incomplete QA".into());
        }
        Ok(())
    }
}

pub fn metrics(s: &Snapshot) -> Value {
    let runs = s.runs.values();
    let tasks = s.issues.values().flat_map(|i| i.tasks.values());
    json!({"version":s.version,"as_of":s.now,"runs":runs.len(),
        "active":runs.clone().filter(|r|r.stopped.is_none()).count(),
        "queue_seconds":runs.clone().map(|r|u128::from(r.waited)).sum::<u128>(),
        "blocked_runs":runs.clone().filter(|r|matches!(&r.phase,RunPhase::Stopped(reason) if reason=="blocked")).count(),
        "repairs_current_graphs":tasks.clone().map(|t|u64::from(t.repairs)).sum::<u64>(),
        "retries_current_graphs":tasks.map(|t|u64::from(t.retries)).sum::<u64>(),
        "issues_merged":s.issues.values().filter(|i|matches!(i.phase,Phase::Merged(_))).count(),
        "failed_archived_batches":s.ledger.archive.iter().filter(|b|b.failure.is_some()).count()})
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn freeze_tracks_intent_and_rejects_stale_or_partial_proof() {
        let mut s = decide(
            &Snapshot::default(),
            &fixtures::agree(1),
            &fixtures::policy(),
        )
        .unwrap()
        .state;
        let a = "a".repeat(40);
        let b = "b".repeat(40);
        let c = "c".repeat(40);
        let freeze = |s: &Snapshot| Candidate::freeze(s, &a, &b, vec![b.clone()]);
        assert!(freeze(&s).is_err());
        s.issues.get_mut(&1).unwrap().phase = Phase::Merged(b.clone());
        let f = freeze(&s).unwrap();
        assert_eq!(metrics(&s)["issues_merged"], 1);
        let mut e = Evidence {
            candidate: hash(&f),
            integration_tests: IntegrationResult {
                candidate: hash(&f),
                log_sha256: "a".repeat(64),
                passed: true,
            },
            exploratory_ui: "screens".into(),
            observations: BTreeMap::from([(
                1,
                BTreeMap::from([("inclusive".into(), "both endpoints visible".into())]),
            )]),
            failures: vec![],
        };
        assert!(f.verify(&e).is_ok());
        e.integration_tests.passed = false;
        assert!(f.verify(&e).is_err());
        e.integration_tests.passed = true;
        let next = Candidate::freeze(&s, &a, &c, vec![b.clone(), c.clone()]).unwrap();
        assert!(next.verify(&e).is_err());
        e.failures.push("regression".into());
        assert!(f.verify(&e).is_err());
        e.failures.clear();
        e.observations.clear();
        assert!(f.verify(&e).is_err());
        for h in [
            vec![],
            vec![a.clone(), b.clone()],
            vec![b.clone(), b.clone()],
            vec![c],
            vec!["bad".into(), b.clone()],
        ] {
            assert!(Candidate::freeze(&s, &a, &b, h).is_err());
        }
        s.issues.get_mut(&1).unwrap().intent.outcome.clear();
        assert!(freeze(&s).is_err());
    }
}
