//! One lease and one source archive for the reviewed journeys in a candidate.
//! Guest outputs are useful only after the broker receipt is independently verified.
use super::*;
use crate::factory::{
    async_qa::{evidence::TrustedProof, worker::CriterionReceipt},
    vm::batch::{BatchPlan, Scenario},
};
use std::collections::BTreeMap;

/// A separately reviewed journey for one factory issue. Selectors identify
/// its test cases within its own target, even if another journey uses that name.
pub struct ReviewedScenario<'a> {
    pub issue: u64,
    pub selectors: Vec<String>,
    pub swift: &'a [u8],
}

pub(in crate::factory) fn batch_plan(
    scenarios: &[ReviewedScenario<'_>],
    brados_core: bool,
) -> Result<BatchPlan, String> {
    let plan = BatchPlan {
        brados_core,
        scenarios: scenarios
            .iter()
            .map(|scenario| {
                Ok(Scenario {
                    issue: scenario.issue,
                    selectors: scenario.selectors.clone(),
                    swift: std::str::from_utf8(scenario.swift)
                        .map_err(|_| "reviewed QA journey is not UTF-8")?
                        .to_owned(),
                })
            })
            .collect::<Result<Vec<_>, &str>>()?,
    };
    plan.validate().map_err(|err| err.to_string())?;
    Ok(plan)
}

pub(in crate::factory) struct WarmJourney<'a> {
    pub deployment: &'a Path,
    pub evidence_root: &'a Path,
    pub plan: BatchPlan,
}

pub(in crate::factory) struct WarmRun {
    root: PathBuf,
    commit: String,
    tree: String,
    qa_run: u64,
    plan: BatchPlan,
}

impl Running<Lease, Binding> {
    pub(in crate::factory) fn run_warm(
        &self,
        journey: WarmJourney<'_>,
        enrollment: &candidate::Enrollment,
        socket: &mut Socket,
    ) -> Result<WarmRun, String> {
        journey.plan.validate().map_err(|err| err.to_string())?;
        let (executable, pool) = self.scriptable(journey.deployment, enrollment, socket)?;
        self.prepared.warm(
            journey.evidence_root,
            &executable,
            journey.plan,
            self._registration.credential(),
            || {
                candidate::status(&pool, enrollment, &self.turn)
                    .map_err(|_| "candidate QA no longer owns its broker lease".into())
            },
        )
    }
}

impl Prepared {
    fn warm(
        &self,
        evidence_root: &Path,
        executable: &Path,
        plan: BatchPlan,
        credential: &str,
        check_owner: impl Fn() -> Result<(), String>,
    ) -> Result<WarmRun, String> {
        if !plan.scenarios.iter().map(|scenario| scenario.issue).eq(self
            .batch
            .features
            .iter()
            .map(|feature| feature.issue))
        {
            return Err("warm journeys do not match assigned features in order".into());
        }
        let (run, evidence) = self.scripted_directory(evidence_root)?;
        let pin = Pin::open(run.path())?;
        let manifest = run.path().join("Batch.json");
        let document = serde_json::to_vec(&plan).map_err(|_| "could not encode warm QA batch")?;
        fs::write(&manifest, document).map_err(|_| "cannot save reviewed QA batch")?;
        let proof = run.path().join("proof");
        let mut client = self.vm_command(executable, run.path(), credential)?;
        client.arg("--candidate-batch").args([&manifest, &proof]);
        check_owner()?;
        // A reported product failure can leave other independently recorded
        // successes in this batch. Only the receipt collector classifies those.
        let _outcome = client.status().map_err(|_| "factory-vm failed to start")?;
        check_owner()?;
        self.verify()?;
        evidence.check()?;
        pin.check()?;
        Ok(WarmRun {
            root: run.keep(),
            commit: self.batch.commit.clone(),
            tree: self.batch.tree.clone(),
            qa_run: self.batch.run,
            plan,
        })
    }
}

pub(in crate::factory) fn read_warm_receipts(
    run: &WarmRun,
    bindings: &BTreeMap<u64, BTreeMap<String, Vec<String>>>,
    proof: &TrustedProof,
) -> Result<BTreeMap<u64, BTreeMap<String, CriterionReceipt>>, String> {
    if (run.commit.as_str(), run.tree.as_str(), run.qa_run)
        != (proof.commit.as_str(), proof.tree.as_str(), proof.qa_run)
    {
        return Err("warm candidate receipt has a different run or source".into());
    }
    let Some(manifest) = proof.warm_manifest_digest() else {
        if proof.artifacts.is_empty() && proof.product_failures.is_empty() {
            // No qualifying scenario was recorded. Keep every criterion
            // inconclusive. Diagnostic files cannot make up the difference.
            return Ok(BTreeMap::new());
        }
        return Err("missing authenticated warm candidate manifest".into());
    };
    if manifest != run.plan.digest() {
        return Err("authenticated warm candidate manifest changed".into());
    }
    let root = Pin::open(&run.root)?;
    let mut result = BTreeMap::new();
    for scenario in &run.plan.scenarios {
        let issue = scenario.issue;
        let Some(supports_pass) = proof.passed_for_issue(issue) else {
            continue;
        };
        let digests = proof
            .artifacts_for_issue(issue)
            .ok_or("missing warm scenario artifact set")?;
        let failures = proof
            .product_failures_for_issue(issue)
            .ok_or("missing warm scenario result")?;
        let cases = bindings
            .get(&issue)
            .ok_or("missing warm scenario criterion bindings")?;
        let output = run.root.join("proof").join(issue.to_string());
        if output.canonicalize().ok().as_ref() != Some(&output) || !output.is_dir() {
            return Err("warm scenario output directory unavailable".into());
        }
        proof_source(&output, &run.tree, scenario.swift.as_bytes())?;
        let mapped = receipts::criterion_receipts(&output, issue, cases, supports_pass, failures)?;
        if mapped
            .values()
            .any(|value| !value.artifacts.is_subset(digests))
        {
            return Err("warm scenario artifacts do not match its authenticated receipt".into());
        }
        if !mapped.is_empty() {
            result.insert(issue, mapped);
        }
    }
    root.check()?;
    Ok(result)
}
