//! Candidate-only transport for independent journeys over one immutable archive.

use super::*;
use std::collections::BTreeSet;

mod client;

pub(super) use client::run;

const MAGIC: &[u8; 4] = b"QAB1";
const MAX_SCENARIOS: usize = 5;
const MAX_SELECTORS: usize = 128;
const MAX_SELECTOR: usize = 192;
pub(super) const MAX_PLAN: usize =
    MAX_SCENARIOS * (2 * MAX_TEST + MAX_SELECTORS * (MAX_SELECTOR + 3) + 256);
pub(super) const MAX_REQUEST: usize = MAX_PLAN + MAX_SOURCE + 8;
pub(super) const MAX_BATCH_REPLY: usize = MAX_SCENARIOS * MAX_REPLY + 4096;
pub(super) const GUEST_TIMEOUT: u64 = 2520;

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub(in crate::factory) struct BatchPlan {
    #[serde(default)]
    pub brados_core: bool,
    pub scenarios: Vec<Scenario>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub(in crate::factory) struct Scenario {
    pub issue: u64,
    #[serde(default)]
    pub selectors: Vec<String>,
    pub swift: String,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct BatchReply {
    pub scenarios: Vec<ScenarioReply>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct ScenarioReply {
    pub issue: u64,
    pub evidence: Evidence,
}

fn identifier(value: &str) -> bool {
    let mut bytes = value.bytes();
    bytes
        .next()
        .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
        && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn selector(value: &str) -> bool {
    value.len() <= MAX_SELECTOR
        && value
            .split_once('/')
            .is_some_and(|(class, method)| identifier(class) && identifier(method))
}

impl BatchPlan {
    pub(in crate::factory) fn validate(&self) -> io::Result<()> {
        require(
            (1..=MAX_SCENARIOS).contains(&self.scenarios.len()),
            "expected one to five candidate journeys",
        )?;
        let mut issues = BTreeSet::new();
        for scenario in &self.scenarios {
            require(
                scenario.issue != 0
                    && issues.insert(scenario.issue)
                    && (1..=MAX_TEST).contains(&scenario.swift.len())
                    && !scenario.swift.trim().is_empty()
                    && !scenario
                        .swift
                        .chars()
                        .any(|c| c.is_control() && !matches!(c, '\t' | '\n' | '\r'))
                    && scenario.selectors.len() <= MAX_SELECTORS
                    && scenario.selectors.iter().all(|s| selector(s))
                    && scenario.selectors.iter().collect::<BTreeSet<_>>().len()
                        == scenario.selectors.len(),
                "invalid candidate journey ID, Swift source or XCTest selectors",
            )?;
            fixture::read(&scenario.swift)?;
        }
        Ok(())
    }

    pub(in crate::factory) fn digest(&self) -> String {
        crate::factory::hash(self)
    }
}

impl BatchReply {
    pub(super) fn validate(&self, plan: &BatchPlan) -> io::Result<()> {
        plan.validate()?;
        require(
            self.scenarios
                .iter()
                .map(|s| s.issue)
                .eq(plan.scenarios.iter().map(|s| s.issue)),
            "batch results changed journey scope or order",
        )?;
        require(
            self.scenarios
                .iter()
                .filter_map(|s| s.evidence.core.as_ref().map(|core| (core, &s.evidence.log)))
                .all(|(core, log)| core_retry::passed(core, log)),
            "batch returned incomplete Core evidence",
        )?;
        require(
            !plan.brados_core || self.scenarios.iter().any(|s| s.evidence.core.is_some()),
            "batch did not complete requested Core suite",
        )
    }
}

pub(super) fn marked(body: &[u8]) -> bool {
    body.starts_with(MAGIC)
}

pub(super) fn unpack(body: &[u8]) -> io::Result<(BatchPlan, &[u8])> {
    require(marked(body), "missing candidate batch marker")?;
    let length = u32::from_be_bytes(
        body.get(4..8)
            .ok_or(Error::other("missing candidate plan size"))?
            .try_into()
            .unwrap(),
    ) as usize;
    require(
        (1..=MAX_PLAN).contains(&length),
        "invalid candidate plan size",
    )?;
    let (plan, archive) = body
        .get(8..)
        .and_then(|body| body.split_at_checked(length))
        .ok_or(Error::other("truncated candidate batch"))?;
    require(
        (1..=MAX_SOURCE).contains(&archive.len()),
        "invalid batch source archive length",
    )?;
    let plan: BatchPlan = serde_json::from_slice(plan)?;
    plan.validate()?;
    Ok((plan, archive))
}

fn pack(mut out: impl Write, plan: &BatchPlan, archive: &[u8]) -> io::Result<()> {
    plan.validate()?;
    let data = serde_json::to_vec(plan)?;
    require(
        (1..=MAX_PLAN).contains(&data.len()) && (1..=MAX_SOURCE).contains(&archive.len()),
        "oversized candidate batch",
    )?;
    out.write_all(MAGIC)?;
    out.write_all(&(data.len() as u32).to_be_bytes())?;
    out.write_all(&data)?;
    out.write_all(archive)
}

#[cfg(test)]
mod tests;
