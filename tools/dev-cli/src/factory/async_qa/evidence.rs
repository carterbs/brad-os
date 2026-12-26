//! Check an independent QA report against the active assignment and artifacts
//! collected by the host. The report cannot carry its own CI or artifact trust.
use crate::factory::{github::valid_sha, hash, vm::proof::BatchArtifacts};
use serde::{
    de::{Error, MapAccess, Visitor},
    Deserialize, Deserializer, Serialize,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt,
    marker::PhantomData,
};

pub mod host;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Evidence {
    pub commit: String,
    pub tree: String,
    pub qa_run: u64,
    #[serde(deserialize_with = "unique_observations")]
    pub observations: BTreeMap<u64, BTreeMap<String, Observation>>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case", deny_unknown_fields)]
pub enum Observation {
    Passed {
        observation: String,
        artifacts: BTreeSet<String>,
    },
    Failed {
        defect: Defect,
        artifacts: BTreeSet<String>,
    },
    Inconclusive {
        reason: String,
    },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Defect {
    pub summary: String,
    pub expected: String,
    pub observed: String,
    pub reproduction: Vec<String>,
}

/// Populate from authenticated host observations about the active independent
/// QA run. Artifact identities are SHA-256 digests of host-collected bytes
/// from that run. This type deliberately has no worker JSON representation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrustedProof {
    pub(super) commit: String,
    pub(super) tree: String,
    pub(super) qa_run: u64,
    pub(super) checks_passed: bool,
    pub(super) artifacts: BTreeSet<String>,
    /// Failed assertions from the qualified scripted receipt, bound to criteria.
    pub(super) product_failures: BTreeSet<String>,
    pub(super) batch: Option<BatchArtifacts>,
}

impl TrustedProof {
    pub(in crate::factory) fn warm_manifest_digest(&self) -> Option<&str> {
        self.batch
            .as_ref()
            .map(|batch| batch.manifest_digest.as_str())
    }

    pub(in crate::factory) fn artifacts_for_issue(&self, issue: u64) -> Option<&BTreeSet<String>> {
        match &self.batch {
            Some(batch) => batch.cases.get(&issue).map(|case| &case.digests),
            None => Some(&self.artifacts),
        }
    }

    pub(in crate::factory) fn product_failures_for_issue(
        &self,
        issue: u64,
    ) -> Option<&BTreeSet<String>> {
        match &self.batch {
            Some(batch) => batch.cases.get(&issue).map(|case| &case.product_failures),
            None => Some(&self.product_failures),
        }
    }

    /// Missing or inconclusive results have no verified artifacts.
    pub(in crate::factory) fn passed_for_issue(&self, issue: u64) -> Option<bool> {
        if self.artifacts_for_issue(issue)?.is_empty() {
            return None;
        }
        Some(self.product_failures_for_issue(issue)?.is_empty())
    }
}

#[derive(Debug)]
pub struct VerifiedEvidence<'a> {
    report: &'a Evidence,
    checks_passed: bool,
    batch_receipt: Option<String>,
}

impl VerifiedEvidence<'_> {
    pub fn commit(&self) -> &str {
        &self.report.commit
    }

    pub fn tree(&self) -> &str {
        &self.report.tree
    }

    pub fn qa_run(&self) -> u64 {
        self.report.qa_run
    }

    pub fn passed(&self) -> bool {
        self.checks_passed
            && self
                .report
                .observations
                .values()
                .flat_map(BTreeMap::values)
                .all(Observation::passed)
    }

    pub fn criterion_passed(&self, issue: u64, criterion: &str) -> bool {
        self.report
            .observations
            .get(&issue)
            .and_then(|results| results.get(criterion))
            .is_some_and(Observation::passed)
    }

    pub fn defects(&self) -> impl Iterator<Item = (u64, &str, &Defect, &BTreeSet<String>)> + '_ {
        self.report
            .observations
            .iter()
            .flat_map(|(&issue, results)| {
                results.iter().filter_map(move |(criterion, observation)| {
                    if let Observation::Failed { defect, artifacts } = observation {
                        Some((issue, criterion.as_str(), defect, artifacts))
                    } else {
                        None
                    }
                })
            })
    }

    pub fn digest(&self) -> String {
        if let Some(batch_receipt) = &self.batch_receipt {
            hash(&(
                "factory_candidate_qa_v2",
                self.report,
                self.checks_passed,
                batch_receipt,
            ))
        } else {
            hash(&("factory_candidate_qa_v1", self.report, self.checks_passed))
        }
    }
}

/// Stable identifier for the explicit failure marker in an approved journey.
pub fn product_scope(issue: u64, criterion: &str) -> String {
    hash(&(issue, criterion))
}

impl Evidence {
    pub fn verify(
        &self,
        commit: &str,
        tree: &str,
        qa_run: u64,
        criteria: &BTreeMap<u64, BTreeSet<String>>,
        trust: &TrustedProof,
    ) -> Result<VerifiedEvidence<'_>, String> {
        let assignment = (commit, tree, qa_run);
        if !valid_sha(commit)
            || !valid_sha(tree)
            || qa_run == 0
            || assignment != (self.commit.as_str(), self.tree.as_str(), self.qa_run)
            || assignment != (trust.commit.as_str(), trust.tree.as_str(), trust.qa_run)
        {
            return Err("QA evidence belongs to a different commit, tree or run".into());
        }
        if criteria.is_empty() || criteria.len() != self.observations.len() {
            return Err("QA evidence must cover every assigned issue".into());
        }
        if trust
            .batch
            .as_ref()
            .is_some_and(|batch| batch.cases.keys().ne(criteria.keys()))
        {
            return Err("candidate batch must contain every assigned issue exactly once".into());
        }
        for (issue, names) in criteria {
            if *issue == 0 || names.is_empty() || !names.iter().all(|name| nonblank(name)) {
                return Err("invalid assigned criteria".into());
            }
            let results = self
                .observations
                .get(issue)
                .ok_or("missing QA observations for an assigned issue")?;
            if results.len() != names.len() {
                return Err("QA evidence must cover exactly the assigned criteria".into());
            }
            for name in names {
                let result = results
                    .get(name)
                    .ok_or("missing QA observation for an assigned criterion")?;
                let artifacts = trust
                    .artifacts_for_issue(*issue)
                    .ok_or("no receipt for assigned issue")?;
                let failures = trust
                    .product_failures_for_issue(*issue)
                    .ok_or("no receipt for assigned issue")?;
                if trust.batch.is_some()
                    && match result {
                        Observation::Passed { .. } => trust.passed_for_issue(*issue) != Some(true),
                        Observation::Failed { .. } => {
                            trust.passed_for_issue(*issue) != Some(false)
                                || !failures.contains(&product_scope(*issue, name))
                        }
                        Observation::Inconclusive { .. } => false,
                    }
                {
                    return Err("QA outcome lacks an exact matching batch case receipt".into());
                }
                if trust.batch.is_none()
                    && !failures.is_empty()
                    && match result {
                        Observation::Passed { .. } => true,
                        Observation::Failed { .. } => {
                            !failures.contains(&product_scope(*issue, name))
                        }
                        Observation::Inconclusive { .. } => false,
                    }
                {
                    return Err("failed scripted evidence only supports its assigned defect".into());
                }
                if !result.verified(artifacts) {
                    return Err("QA observation needs a documented outcome and verified artifacts for pass or defect".into());
                }
            }
        }
        Ok(VerifiedEvidence {
            report: self,
            checks_passed: trust.checks_passed,
            batch_receipt: trust
                .batch
                .as_ref()
                .map(|batch| batch.receipt_digest.clone()),
        })
    }
}

impl Observation {
    fn passed(&self) -> bool {
        matches!(self, Self::Passed { .. })
    }

    fn verified(&self, trusted: &BTreeSet<String>) -> bool {
        let valid_artifacts = |artifacts: &BTreeSet<String>| {
            !artifacts.is_empty()
                && artifacts.iter().all(|digest| {
                    digest.len() == 64
                        && digest
                            .bytes()
                            .all(|byte| byte.is_ascii_digit() || matches!(byte, b'a'..=b'f'))
                        && trusted.contains(digest)
                })
        };
        match self {
            Self::Passed {
                observation,
                artifacts,
            } => {
                nonblank(observation)
                    && !observation.trim().eq_ignore_ascii_case("n/a")
                    && valid_artifacts(artifacts)
            }
            Self::Failed { defect, artifacts } => {
                defect.reproducible() && valid_artifacts(artifacts)
            }
            Self::Inconclusive { reason } => nonblank(reason),
        }
    }
}

impl Defect {
    fn reproducible(&self) -> bool {
        nonblank(&self.summary)
            && nonblank(&self.expected)
            && nonblank(&self.observed)
            && self.expected.trim() != self.observed.trim()
            && !self.reproduction.is_empty()
            && self.reproduction.iter().all(|step| nonblank(step))
    }
}

fn nonblank(value: &str) -> bool {
    !value.trim().is_empty()
}

// Report input must not let a repeated issue or criterion silently replace a
// different observation.
fn unique_observations<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<BTreeMap<u64, BTreeMap<String, Observation>>, D::Error> {
    #[derive(Deserialize)]
    struct Criteria(#[serde(deserialize_with = "unique_map")] BTreeMap<String, Observation>);
    let issues: BTreeMap<u64, Criteria> = unique_map(deserializer)?;
    Ok(issues
        .into_iter()
        .map(|(issue, criteria)| (issue, criteria.0))
        .collect())
}

fn unique_map<'de, D, K, V>(deserializer: D) -> Result<BTreeMap<K, V>, D::Error>
where
    D: Deserializer<'de>,
    K: Ord + Deserialize<'de>,
    V: Deserialize<'de>,
{
    struct Unique<K, V>(PhantomData<(K, V)>);
    impl<'de, K: Ord + Deserialize<'de>, V: Deserialize<'de>> Visitor<'de> for Unique<K, V> {
        type Value = BTreeMap<K, V>;
        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("unique QA observations")
        }
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut result = BTreeMap::new();
            while let Some((key, value)) = map.next_entry()? {
                if result.insert(key, value).is_some() {
                    return Err(A::Error::custom("duplicate QA observation"));
                }
            }
            Ok(result)
        }
    }
    deserializer.deserialize_map(Unique(PhantomData))
}

#[cfg(test)]
mod tests;
