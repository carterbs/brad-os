//! Host-only tag delivery to internal TestFlight.
mod git;
mod host_keys;
pub(in crate::factory) mod locked_mac;
mod package;
mod qa;
mod state;
pub mod tag;
mod testflight;

use serde::{Deserialize, Serialize};
use std::path::Path;
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct RequiredCheck {
    pub name: String,
    pub app_id: u64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WriteState {
    NotStarted,
    Pending { operation_id: String },
    Confirmed,
}

impl Default for WriteState {
    fn default() -> Self {
        Self::NotStarted
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum WriteOutcome<T> {
    Accepted(T),
    NotSent,
    Uncertain,
}

pub trait TestFlightProvider {
    fn next_build_number(&mut self, version: &str) -> Result<String, String>;
    fn verify_internal_destination(&mut self, group: &str) -> Result<(), String>;
    fn find_build(&mut self, version: &str, build_number: &str) -> Result<BuildLookup, String>;
    fn upload(&mut self, ipa_path: &Path, build_number: &str) -> WriteOutcome<()>;
    fn confirm_internal_group(
        &mut self,
        build_id: &str,
        group: &str,
        prior_assignment: &WriteState,
    ) -> Result<GroupLookup, String>;
    fn assign_internal_group(&mut self, build_id: &str, group: &str) -> WriteOutcome<String>;
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum BuildLookup {
    Absent,
    Processing { id: String },
    Valid { id: String, group_assigned: bool },
    Failed { id: String },
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum GroupLookup {
    Pending,
    Confirmed(String),
    Missing,
}
