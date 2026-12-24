//! Explicit, local-only integration-to-main promotion and TestFlight delivery.
//!
//! Ordinary issue work targets integration. This workflow uses
//! separate provider adapters, a durable local operation record and exact-SHA
//! evidence before it requests a protected promotion merge.

mod batch;
pub mod cli;
pub mod git;
pub mod github;
pub(in crate::factory) mod locked_mac;
mod package;
pub mod qa;
pub mod simulation;
pub mod state;
pub mod tag;
pub mod testflight;

use crate::factory::{Policy, ReleaseAction, ReleaseEffect, ReleaseInput, ReleaseStatus};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeSet, path::Path};

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct Preview {
    pub repository: String,
    pub sync_pr: u64,
    pub sync_sha: String,
    pub main_sha: String,
    pub integration_sha: String,
    pub commits: Vec<String>,
    pub changed_paths: Vec<String>,
    pub affected_checks: Vec<String>,
}

impl Preview {
    fn branch(&self) -> String {
        if self.sync_pr == 0 {
            format!("factory/release-{}", self.sync_sha)
        } else {
            "integration".into()
        }
    }
    pub fn identity(&self) -> String {
        crate::factory::hash(&(
            &self.repository,
            self.sync_pr,
            &self.sync_sha,
            &self.main_sha,
            &self.integration_sha,
        ))
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct SyncPullRequest {
    pub number: u64,
    pub state: String,
    pub merged: bool,
    pub head_ref: String,
    pub head_sha: String,
    pub head_repository: String,
    pub base_ref: String,
    pub base_repository: String,
    pub merge_sha: String,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct PullRequest {
    pub number: u64,
    pub state: String,
    pub merged: bool,
    pub draft: bool,
    pub head_ref: String,
    pub head_sha: String,
    pub head_repository: String,
    pub base_ref: String,
    pub base_sha: String,
    pub base_repository: String,
    pub author: String,
    pub merge_sha: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct RequiredCheck {
    pub name: String,
    pub app_id: u64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct Protection {
    pub strict: bool,
    pub enforce_admins: bool,
    pub dismiss_stale_reviews: bool,
    pub required_approvals: u32,
    pub checks: Vec<RequiredCheck>,
}

impl Protection {
    pub fn validate(&self) -> Result<(), String> {
        if !self.strict
            || !self.enforce_admins
            // GateEvidence always checks the latest review against the exact head,
            // even on repositories that retain old approvals in GitHub.
            || self.required_approvals == 0
            || self.checks.is_empty()
            || self
                .checks
                .iter()
                .any(|check| check.name.trim().is_empty() || check.app_id == 0)
        {
            return Err(
                "main protection does not enforce strict checks, fresh review and administrators"
                    .into(),
            );
        }
        let names = self
            .checks
            .iter()
            .map(|check| &check.name)
            .collect::<BTreeSet<_>>();
        if names.len() != self.checks.len() {
            return Err("main protection contains duplicate required check names".into());
        }
        Ok(())
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct CheckObservation {
    pub name: String,
    pub app_id: u64,
    pub head_sha: String,
    pub status: String,
    pub conclusion: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ReviewObservation {
    pub author: String,
    pub state: String,
    pub commit_sha: String,
    pub submitted_at: String,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct GateEvidence {
    pub pr_number: u64,
    pub head_sha: String,
    pub base_sha: String,
    pub mergeable: bool,
    pub checks: Vec<CheckObservation>,
    pub reviews: Vec<ReviewObservation>,
}

impl GateEvidence {
    pub fn validate(
        &self,
        preview: &Preview,
        pr: &PullRequest,
        protection: &Protection,
    ) -> Result<(), String> {
        protection.validate()?;
        if self.pr_number != pr.number
            || pr.head_ref != preview.branch()
            || pr.base_ref != "main"
            || pr.head_repository != "carterbs/brad-os"
            || pr.base_repository != "carterbs/brad-os"
            || pr.head_sha != preview.integration_sha
            || pr.base_sha != preview.main_sha
            || self.head_sha != preview.integration_sha
            || self.base_sha != preview.main_sha
            || pr.state != "open"
            || pr.merged
            || pr.draft
            || !self.mergeable
        {
            return Err("promotion PR or gate evidence is stale or unavailable".into());
        }
        for required in &protection.checks {
            let mut matching = self.checks.iter().filter(|check| {
                check.name == required.name
                    && check.app_id == required.app_id
                    && check.head_sha == preview.integration_sha
            });
            let Some(check) = matching.next() else {
                return Err(format!(
                    "required check is missing for current head: {}",
                    required.name
                ));
            };
            if matching.next().is_some() {
                return Err(format!(
                    "required check is ambiguous for current head: {}",
                    required.name
                ));
            }
            if check.status != "completed" || check.conclusion.as_deref() != Some("success") {
                return Err(format!(
                    "required check has not passed for current head: {}",
                    required.name
                ));
            }
        }
        let mut latest = std::collections::BTreeMap::<&str, &ReviewObservation>::new();
        for review in &self.reviews {
            let replace = latest
                .get(review.author.as_str())
                .is_none_or(|current| current.submitted_at <= review.submitted_at);
            if replace {
                latest.insert(review.author.as_str(), review);
            }
        }
        let approvals = latest
            .values()
            .filter(|review| {
                review.author != pr.author
                    && review.state == "APPROVED"
                    && review.commit_sha == preview.integration_sha
            })
            .map(|review| review.author.as_str())
            .collect::<BTreeSet<_>>();
        let needed = protection.required_approvals.max(1) as usize;
        if approvals.len() < needed {
            return Err("an approving review for the current integration head is required".into());
        }
        Ok(())
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct QaEvidence {
    pub source_sha: String,
    pub base_sha: String,
    pub report: String,
    pub passed: bool,
}

#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
pub struct WriteCounts {
    pub promotion_pr_create: u32,
    pub promotion_merge: u32,
    pub testflight_upload: u32,
    pub testflight_group_assignment: u32,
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

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct PromotionState {
    pub schema: u32,
    pub repository: String,
    pub sync_pr: u64,
    pub preview: Preview,
    #[serde(default)]
    pub issues: Vec<u64>,
    pub promotion_pr: Option<PullRequest>,
    #[serde(default)]
    pub dot_marker: Option<String>,
    pub pr_create: WriteState,
    pub candidate_qa: Option<QaEvidence>,
    pub merge: WriteState,
    pub merge_sha: Option<String>,
    pub release: Option<ReleaseProgress>,
    pub writes: WriteCounts,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ReleaseProgress {
    pub ledger: crate::factory::Ledger,
    pub effect: ReleaseEffect,
    pub build_version: String,
    pub build_number: Option<String>,
    pub ipa_path: Option<String>,
    pub build_id: Option<String>,
    pub upload: WriteState,
    pub group_assignment: WriteState,
    pub tester_access_receipt: Option<String>,
    pub qa_report: Option<String>,
    pub delivered: bool,
}

impl PromotionState {
    pub fn new(preview: Preview) -> Self {
        Self {
            schema: 1,
            repository: preview.repository.clone(),
            sync_pr: preview.sync_pr,
            preview,
            issues: Vec::new(),
            promotion_pr: None,
            dot_marker: None,
            pr_create: WriteState::NotStarted,
            candidate_qa: None,
            merge: WriteState::NotStarted,
            merge_sha: None,
            release: None,
            writes: WriteCounts::default(),
        }
    }

    pub fn refresh_preview(&mut self, preview: Preview) -> Result<bool, String> {
        if self.repository != preview.repository || self.sync_pr != preview.sync_pr {
            return Err("promotion state belongs to a different repository or sync PR".into());
        }
        if self.preview.identity() == preview.identity() {
            return Ok(false);
        }
        if !matches!(self.merge, WriteState::NotStarted) {
            return Err(
                "promotion merge has started; reconcile it before changing the candidate".into(),
            );
        }
        self.preview = preview;
        self.issues.clear();
        self.candidate_qa = None;
        self.merge = WriteState::NotStarted;
        Ok(true)
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum WriteOutcome<T> {
    Accepted(T),
    NotSent,
    Uncertain,
}

pub trait GitHubProvider {
    fn sync_pull_request(&mut self, number: u64) -> Result<SyncPullRequest, String>;
    fn protection(&mut self, branch: &str) -> Result<Protection, String>;
    fn list_promotion_prs(&mut self) -> Result<Vec<PullRequest>, String>;
    fn create_promotion_pr(&mut self, preview: &Preview) -> WriteOutcome<PullRequest>;
    fn promotion_pr(&mut self, number: u64) -> Result<PullRequest, String>;
    fn gates(&mut self, pr: &PullRequest, head_sha: &str) -> Result<GateEvidence, String>;
    fn request_merge(&mut self, pr: &PullRequest, expected_head: &str) -> WriteOutcome<()>;
}

pub trait CandidateQa {
    fn run_candidate(&mut self, root: &Path, preview: &Preview) -> Result<QaEvidence, String>;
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

pub fn verify_sync(
    root: &Path,
    sync_pr: u64,
    github: &mut impl GitHubProvider,
) -> Result<Preview, String> {
    git::fetch(root)?;
    let sync = github.sync_pull_request(sync_pr)?;
    if sync.number != sync_pr
        || sync.state != "closed"
        || !sync.merged
        || sync.head_ref != "main"
        || sync.base_ref != "integration"
        || sync.head_repository != "carterbs/brad-os"
        || sync.base_repository != "carterbs/brad-os"
    {
        return Err("a completed main-to-integration sync PR is required".into());
    }
    let preview = git::inspect(root, &sync.merge_sha, sync_pr)?;
    if sync.head_sha != preview.main_sha {
        return Err("main changed after its integration sync; complete a new sync PR".into());
    }
    Ok(preview)
}

pub fn persist_preview(
    root: &Path,
    sync_pr: u64,
    state: &mut Option<PromotionState>,
    github: &mut impl GitHubProvider,
    persist: &mut impl FnMut(&PromotionState) -> Result<(), String>,
) -> Result<Preview, String> {
    let preview = verify_sync(root, sync_pr, github)?;
    match state {
        Some(current) => {
            let changed = current.refresh_preview(preview.clone())?;
            if changed {
                persist(current)?;
            }
        }
        None => {
            let created = PromotionState::new(preview.clone());
            persist(&created)?;
            *state = Some(created);
        }
    }
    Ok(preview)
}

fn refresh_if_stale(
    root: &Path,
    state: &mut PromotionState,
    github: &mut impl GitHubProvider,
    persist: &mut impl FnMut(&PromotionState) -> Result<(), String>,
) -> Result<(), String> {
    let current = if state.sync_pr == 0 {
        git::fetch(root)?;
        batch::check_refs(root, &state.preview)?;
        state.preview.clone()
    } else {
        verify_sync(root, state.sync_pr, github)?
    };
    if current.identity() != state.preview.identity() {
        state.refresh_preview(current)?;
        persist(state)?;
        return Err("source refs changed; review the refreshed preview before continuing".into());
    }
    Ok(())
}

fn valid_promotion_pr(pr: &PullRequest, preview: &Preview) -> bool {
    pr.number > 0
        && pr.head_ref == preview.branch()
        && pr.base_ref == "main"
        && pr.head_repository == "carterbs/brad-os"
        && pr.base_repository == "carterbs/brad-os"
        && pr.head_sha == preview.integration_sha
        && pr.base_sha == preview.main_sha
}

fn current_promotion_prs(
    root: &Path,
    preview: &Preview,
    github: &mut impl GitHubProvider,
) -> Result<Vec<PullRequest>, String> {
    let mut current = Vec::new();
    for pr in github
        .list_promotion_prs()?
        .into_iter()
        .filter(|pr| pr.head_ref == preview.branch() && pr.base_ref == "main")
    {
        if pr.state == "closed" && pr.merged {
            let merge_sha = pr
                .merge_sha
                .as_deref()
                .ok_or("a completed promotion PR has no merge commit SHA")?;
            if !git::contains_commit(root, "main", merge_sha)? {
                return Err("a prior promotion PR merge is not verified on main".into());
            }
            continue;
        }
        if pr.state != "open" || pr.merged {
            return Err("an existing promotion PR is closed without a verified merge".into());
        }
        current.push(pr);
    }
    if current.len() > 1 {
        return Err(
            "multiple integration-to-main PRs exist; reconcile them before promotion".into(),
        );
    }
    Ok(current)
}

pub fn ensure_promotion_pr(
    root: &Path,
    state: &mut PromotionState,
    github: &mut impl GitHubProvider,
    persist: &mut impl FnMut(&PromotionState) -> Result<(), String>,
) -> Result<PullRequest, String> {
    refresh_if_stale(root, state, github, persist)?;
    github.protection("main")?.validate()?;
    let matches = current_promotion_prs(root, &state.preview, github)?;
    if let Some(pr) = &state.promotion_pr {
        let observed = github.promotion_pr(pr.number)?;
        if !valid_promotion_pr(&observed, &state.preview) {
            return Err("the existing promotion PR has drifted; review a fresh preview".into());
        }
        if observed.state != "open"
            || observed.merged
            || matches
                .first()
                .is_none_or(|candidate| candidate.number != observed.number)
        {
            return Err("the existing promotion PR is no longer the unique open candidate".into());
        }
        state.promotion_pr = Some(observed.clone());
        persist(state)?;
        return Ok(observed);
    }
    if let Some(pr) = matches.into_iter().next() {
        if !valid_promotion_pr(&pr, &state.preview) {
            return Err(
                "an existing promotion PR has changed source refs; review a fresh preview".into(),
            );
        }
        if pr.state != "open" && !(pr.state == "closed" && pr.merged) {
            return Err("the existing promotion PR is closed without a verified merge".into());
        }
        state.promotion_pr = Some(pr.clone());
        state.pr_create = WriteState::Confirmed;
        persist(state)?;
        return Ok(pr);
    }
    if let WriteState::Pending { .. } = state.pr_create {
        return Err(
            "promotion PR creation is uncertain; reconcile the PR list before retrying".into(),
        );
    }
    let operation_id = format!("promotion-pr-{}", &state.preview.identity()[..16]);
    state.pr_create = WriteState::Pending { operation_id };
    state.writes.promotion_pr_create += 1;
    persist(state)?;
    match github.create_promotion_pr(&state.preview) {
        WriteOutcome::Accepted(pr) => {
            if !valid_promotion_pr(&pr, &state.preview) || pr.state != "open" || pr.merged {
                return Err("created promotion PR did not match the reviewed source refs".into());
            }
            state.promotion_pr = Some(pr.clone());
            state.pr_create = WriteState::Confirmed;
            persist(state)?;
            Ok(pr)
        }
        WriteOutcome::NotSent => {
            state.pr_create = WriteState::NotStarted;
            state.writes.promotion_pr_create = state.writes.promotion_pr_create.saturating_sub(1);
            persist(state)?;
            Err("promotion PR request was not sent".into())
        }
        WriteOutcome::Uncertain => {
            Err("promotion PR creation is uncertain; reconcile before retrying".into())
        }
    }
}

pub fn inspect_gates(
    root: &Path,
    state: &mut PromotionState,
    github: &mut impl GitHubProvider,
    persist: &mut impl FnMut(&PromotionState) -> Result<(), String>,
) -> Result<GateEvidence, String> {
    refresh_if_stale(root, state, github, persist)?;
    let pr = state
        .promotion_pr
        .as_ref()
        .ok_or("open or reconcile the promotion PR first")?;
    let candidates = current_promotion_prs(root, &state.preview, github)?;
    if candidates.len() != 1 || candidates[0].number != pr.number {
        return Err("the promotion PR is no longer the unique open candidate".into());
    }
    let observed_pr = github.promotion_pr(pr.number)?;
    if !valid_promotion_pr(&observed_pr, &state.preview) {
        return Err("promotion PR source refs changed; review a fresh preview".into());
    }
    if state.promotion_pr.as_ref() != Some(&observed_pr) {
        state.promotion_pr = Some(observed_pr.clone());
        persist(state)?;
    }
    let protection = github.protection("main")?;
    let evidence = github.gates(&observed_pr, &state.preview.integration_sha)?;
    evidence.validate(&state.preview, &observed_pr, &protection)?;
    Ok(evidence)
}

pub fn run_candidate_qa(
    root: &Path,
    state: &mut PromotionState,
    github: &mut impl GitHubProvider,
    qa: &mut impl CandidateQa,
    persist: &mut impl FnMut(&PromotionState) -> Result<(), String>,
) -> Result<QaEvidence, String> {
    inspect_gates(root, state, github, persist)?;
    let evidence = qa.run_candidate(root, &state.preview)?;
    let current = if state.sync_pr == 0 {
        git::fetch(root)?;
        batch::check_refs(root, &state.preview)?;
        state.preview.clone()
    } else {
        verify_sync(root, state.sync_pr, github)?
    };
    if current.identity() != state.preview.identity()
        || evidence.source_sha != state.preview.integration_sha
        || evidence.base_sha != state.preview.main_sha
        || !evidence.passed
    {
        state.candidate_qa = None;
        persist(state)?;
        return Err("Mac simulator QA failed or source refs changed during QA".into());
    }
    state.candidate_qa = Some(evidence.clone());
    persist(state)?;
    Ok(evidence)
}

fn confirm_merge(
    root: &Path,
    state: &mut PromotionState,
    github: &mut impl GitHubProvider,
    persist: &mut impl FnMut(&PromotionState) -> Result<(), String>,
) -> Result<Option<String>, String> {
    let pr = state
        .promotion_pr
        .as_ref()
        .ok_or("promotion PR is missing")?;
    let current = github.promotion_pr(pr.number)?;
    if !current.merged || current.state != "closed" {
        return Ok(None);
    }
    let sha = current
        .merge_sha
        .clone()
        .ok_or("merged promotion PR has no merge commit SHA")?;
    git::fetch(root)?;
    if !git::contains_commit(root, "main", &sha)? {
        return Ok(None);
    }
    let parents = git::commit_parents(root, &sha)?;
    if parents
        != [
            state.preview.main_sha.clone(),
            state.preview.integration_sha.clone(),
        ]
    {
        return Err("observed promotion merge commit has unexpected parents".into());
    }
    state.merge_sha = Some(sha.clone());
    state.merge = WriteState::Confirmed;
    state.promotion_pr = Some(current);
    persist(state)?;
    Ok(Some(sha))
}

pub fn request_promotion_merge(
    root: &Path,
    state: &mut PromotionState,
    github: &mut impl GitHubProvider,
    persist: &mut impl FnMut(&PromotionState) -> Result<(), String>,
) -> Result<Option<String>, String> {
    if !matches!(state.merge, WriteState::NotStarted) {
        if let Some(sha) = confirm_merge(root, state, github, persist)? {
            return Ok(Some(sha));
        }
        return Err(
            "merge outcome is uncertain; reconcile the existing PR without resending".into(),
        );
    }
    refresh_if_stale(root, state, github, persist)?;
    if let Some(sha) = confirm_merge(root, state, github, persist)? {
        return Ok(Some(sha));
    }
    if let WriteState::Pending { .. } = state.merge {
        return Err(
            "merge outcome is uncertain; reconcile the existing PR without resending".into(),
        );
    }
    let evidence = inspect_gates(root, state, github, persist)?;
    let pr = state
        .promotion_pr
        .clone()
        .ok_or("promotion PR is missing")?;
    let protection = github.protection("main")?;
    evidence.validate(&state.preview, &pr, &protection)?;
    let qa = state
        .candidate_qa
        .as_ref()
        .ok_or("Mac simulator QA must pass for the current candidate before merge")?;
    if !qa.passed
        || qa.source_sha != state.preview.integration_sha
        || qa.base_sha != state.preview.main_sha
    {
        return Err("Mac simulator QA is stale; run it again for the current candidate".into());
    }
    let operation_id = format!("promotion-merge-{}", &state.preview.identity()[..16]);
    state.merge = WriteState::Pending { operation_id };
    state.writes.promotion_merge += 1;
    persist(state)?;
    match github.request_merge(&pr, &state.preview.integration_sha) {
        WriteOutcome::Accepted(()) | WriteOutcome::Uncertain => {
            confirm_merge(root, state, github, persist)
        }
        WriteOutcome::NotSent => {
            state.merge = WriteState::NotStarted;
            state.writes.promotion_merge = state.writes.promotion_merge.saturating_sub(1);
            persist(state)?;
            Err("guarded promotion merge was not sent".into())
        }
    }
}

pub fn initialize_release(
    state: &mut PromotionState,
    policy: &Policy,
    persist: &mut impl FnMut(&PromotionState) -> Result<(), String>,
) -> Result<ReleaseEffect, String> {
    let merge_sha = state
        .merge_sha
        .as_ref()
        .ok_or("verified main merge is required")?;
    if state.release.is_some() {
        return Err("release state already exists".into());
    }
    if policy.release_count == 0 {
        return Err("invalid release threshold".into());
    }
    let (ledger, effect) =
        crate::factory::Ledger::promoted(&state.preview.main_sha, merge_sha, &state.issues)?;
    state.release = Some(ReleaseProgress {
        ledger,
        effect: effect.clone(),
        build_version: String::new(),
        build_number: None,
        ipa_path: None,
        build_id: None,
        upload: WriteState::NotStarted,
        group_assignment: WriteState::NotStarted,
        tester_access_receipt: None,
        qa_report: None,
        delivered: false,
    });
    persist(state)?;
    Ok(effect)
}

pub fn deliver_one(
    root: &Path,
    state: &mut PromotionState,
    policy: &Policy,
    mac: &mut impl ReleaseMac,
    testflight: &mut impl TestFlightProvider,
    build: &qa::MacBuildConfig,
    group: &str,
    persist: &mut impl FnMut(&PromotionState) -> Result<(), String>,
) -> Result<bool, String> {
    if state.merge_sha.is_none() || !matches!(state.merge, WriteState::Confirmed) {
        return Err("verified inclusion of the promotion merge on main is required".into());
    }
    let merge_sha = state
        .merge_sha
        .as_deref()
        .ok_or("verified merge SHA is missing")?;
    git::fetch(root)?;
    if !git::contains_commit(root, "main", merge_sha)?
        || git::commit_parents(root, merge_sha)?
            != [
                state.preview.main_sha.clone(),
                state.preview.integration_sha.clone(),
            ]
    {
        return Err("promotion merge is no longer verified on main".into());
    }
    if group.trim().is_empty() || group != build.testflight.internal_group {
        return Err(
            "delivery must target the configured existing internal TestFlight group".into(),
        );
    }
    if state.release.is_none() {
        initialize_release(state, policy, persist)?;
        return Ok(false);
    }
    let mut release = state
        .release
        .clone()
        .ok_or("release state is unavailable")?;
    if release.delivered {
        return Ok(true);
    }
    let action = release.effect.action.clone();
    match action {
        ReleaseAction::MacQa => {
            if release.effect.sha != state.merge_sha.as_deref().unwrap_or_default() {
                return Err("release ledger is not bound to the verified merge SHA".into());
            }
            let number = match &release.build_number {
                Some(number) => number.clone(),
                None => {
                    let number = testflight.next_build_number(&build.testflight.version)?;
                    if number.parse::<u64>().is_err() || number.starts_with('0') {
                        return Err("TestFlight returned an invalid build number".into());
                    }
                    release.build_version = build.testflight.version.clone();
                    release.build_number = Some(number.clone());
                    checkpoint(state, &release, persist)?;
                    number
                }
            };
            let built = mac.build_and_qa(
                root,
                &release.effect.sha,
                &build.testflight.version,
                &number,
                build,
            )?;
            if built.source_sha != release.effect.sha
                || built.version != build.testflight.version
                || built.build_number != number
                || !built.ipa_path.is_file()
            {
                return Err(
                    "trusted Mac build does not match the frozen promotion identity".into(),
                );
            }
            let report = built.qa_report;
            let effect = receipt(
                &mut release,
                policy,
                ReleaseStatus::Verified {
                    build: number.clone(),
                    report: report.clone(),
                },
            )?
            .ok_or("release ledger did not schedule its upload")?;
            release.effect = effect;
            release.ipa_path = Some(built.ipa_path.to_string_lossy().into_owned());
            release.qa_report = Some(report);
            checkpoint(state, &release, persist)?;
            Ok(false)
        }
        ReleaseAction::Upload(number) => {
            testflight.verify_internal_destination(group)?;
            let status = testflight.find_build(&release.build_version, &number)?;
            match status {
                BuildLookup::Absent => {
                    if !matches!(release.upload, WriteState::NotStarted) {
                        return Err("uncertain upload remains absent; reconcile App Store Connect before retrying".into());
                    }
                    let ipa = release
                        .ipa_path
                        .as_ref()
                        .ok_or("frozen IPA path is missing")?;
                    let operation_id =
                        format!("testflight-upload-{}-{number}", &release.effect.sha[..12]);
                    release.upload = WriteState::Pending { operation_id };
                    state.writes.testflight_upload += 1;
                    checkpoint(state, &release, persist)?;
                    match testflight.upload(Path::new(ipa), &number) {
                        WriteOutcome::Accepted(()) => {
                            release.upload = WriteState::Confirmed;
                            let effect = receipt(&mut release, policy, ReleaseStatus::Processing)?
                                .ok_or("release ledger did not schedule TestFlight processing")?;
                            release.effect = effect;
                            checkpoint(state, &release, persist)?;
                            Ok(false)
                        }
                        WriteOutcome::NotSent => {
                            release.upload = WriteState::NotStarted;
                            state.writes.testflight_upload =
                                state.writes.testflight_upload.saturating_sub(1);
                            checkpoint(state, &release, persist)?;
                            Err("TestFlight upload was not sent".into())
                        }
                        WriteOutcome::Uncertain => {
                            let effect = receipt(&mut release, policy, ReleaseStatus::Unknown)?
                                .ok_or("uncertain upload did not produce a lookup")?;
                            release.effect = effect;
                            checkpoint(state, &release, persist)?;
                            Ok(false)
                        }
                    }
                }
                BuildLookup::Processing { id } => {
                    if !matches!(release.upload, WriteState::Pending { .. }) {
                        return Err("matching TestFlight build already exists without a local upload operation".into());
                    }
                    release.build_id = Some(id);
                    let effect = receipt(&mut release, policy, ReleaseStatus::Processing)?
                        .ok_or("release ledger did not schedule TestFlight processing")?;
                    release.effect = effect;
                    release.upload = WriteState::Confirmed;
                    checkpoint(state, &release, persist)?;
                    Ok(false)
                }
                BuildLookup::Valid { id, .. } => {
                    if !matches!(release.upload, WriteState::Pending { .. }) {
                        return Err("matching TestFlight build already exists without a local upload operation".into());
                    }
                    release.build_id = Some(id);
                    let effect = receipt(&mut release, policy, ReleaseStatus::Processing)?
                        .ok_or("release ledger did not schedule TestFlight processing")?;
                    release.effect = effect;
                    release.upload = WriteState::Confirmed;
                    checkpoint(state, &release, persist)?;
                    Ok(false)
                }
                BuildLookup::Failed { id } => {
                    if !matches!(release.upload, WriteState::Pending { .. }) {
                        return Err("matching failed TestFlight build exists without a local upload operation".into());
                    }
                    release.build_id = Some(id);
                    release.upload = WriteState::Confirmed;
                    let _ = receipt(
                        &mut release,
                        policy,
                        ReleaseStatus::Failed(
                            "App Store Connect rejected the uploaded build".into(),
                        ),
                    )?;
                    checkpoint(state, &release, persist)?;
                    Err("TestFlight build processing failed".into())
                }
            }
        }
        ReleaseAction::Lookup(number) => {
            let status = testflight.find_build(&release.build_version, &number)?;
            match status {
                BuildLookup::Absent => {
                    if matches!(release.upload, WriteState::Pending { .. }) {
                        return Err("uncertain TestFlight upload is not visible yet; reconcile before any retry".into());
                    }
                    let effect = receipt(&mut release, policy, ReleaseStatus::Absent)?
                        .ok_or("release ledger did not authorize an upload retry")?;
                    release.effect = effect;
                    release.upload = WriteState::NotStarted;
                    checkpoint(state, &release, persist)?;
                    Ok(false)
                }
                BuildLookup::Processing { id } => {
                    release.build_id = Some(id);
                    let effect = receipt(&mut release, policy, ReleaseStatus::Processing)?
                        .ok_or("release ledger did not schedule TestFlight processing")?;
                    release.effect = effect;
                    release.upload = WriteState::Confirmed;
                    checkpoint(state, &release, persist)?;
                    Ok(false)
                }
                BuildLookup::Valid { id, .. } => {
                    release.build_id = Some(id);
                    let effect = receipt(&mut release, policy, ReleaseStatus::Processing)?
                        .ok_or("release ledger did not schedule TestFlight processing")?;
                    release.effect = effect;
                    release.upload = WriteState::Confirmed;
                    checkpoint(state, &release, persist)?;
                    Ok(false)
                }
                BuildLookup::Failed { id } => {
                    release.build_id = Some(id);
                    release.upload = WriteState::Confirmed;
                    let _ = receipt(
                        &mut release,
                        policy,
                        ReleaseStatus::Failed(
                            "App Store Connect rejected the uploaded build".into(),
                        ),
                    )?;
                    checkpoint(state, &release, persist)?;
                    Err("TestFlight build processing failed".into())
                }
            }
        }
        ReleaseAction::PollGroup(number) => {
            let found = testflight.find_build(&release.build_version, &number)?;
            let (build_id, valid, group_assigned) = match found {
                BuildLookup::Processing { id } => (id, false, false),
                BuildLookup::Valid { id, group_assigned } => (id, true, group_assigned),
                BuildLookup::Failed { id } => {
                    release.build_id = Some(id);
                    let effect = receipt(
                        &mut release,
                        policy,
                        ReleaseStatus::Failed(
                            "App Store Connect rejected the uploaded build".into(),
                        ),
                    )?;
                    if effect.is_some() {
                        return Err("failed build unexpectedly advanced delivery".into());
                    }
                    checkpoint(state, &release, persist)?;
                    return Err("TestFlight build processing failed".into());
                }
                BuildLookup::Absent => {
                    return Err("uploaded TestFlight build is not yet visible".into());
                }
            };
            release.build_id = Some(build_id.clone());
            if !valid {
                let effect = receipt(&mut release, policy, ReleaseStatus::Processing)?
                    .ok_or("release ledger did not schedule another group poll")?;
                release.effect = effect;
                checkpoint(state, &release, persist)?;
                return Ok(false);
            }
            if group_assigned {
                let receipt_text = format!("build {number} is available in internal group {group}");
                if receipt(
                    &mut release,
                    policy,
                    ReleaseStatus::TesterAccess(receipt_text.clone()),
                )?
                .is_some()
                {
                    return Err(
                        "tester access unexpectedly scheduled another release action".into(),
                    );
                }
                release.tester_access_receipt = Some(receipt_text);
                release.delivered = true;
                checkpoint(state, &release, persist)?;
                return Ok(true);
            }
            match testflight.confirm_internal_group(&build_id, group, &release.group_assignment)? {
                GroupLookup::Confirmed(receipt_text) => {
                    if receipt(
                        &mut release,
                        policy,
                        ReleaseStatus::TesterAccess(receipt_text.clone()),
                    )?
                    .is_some()
                    {
                        return Err(
                            "tester access unexpectedly scheduled another release action".into(),
                        );
                    }
                    release.tester_access_receipt = Some(receipt_text);
                    release.delivered = true;
                    checkpoint(state, &release, persist)?;
                    Ok(true)
                }
                GroupLookup::Pending => {
                    let effect = receipt(&mut release, policy, ReleaseStatus::Processing)?
                        .ok_or("release ledger did not schedule another group poll")?;
                    release.effect = effect;
                    checkpoint(state, &release, persist)?;
                    Ok(false)
                }
                GroupLookup::Missing => {
                    if !matches!(release.group_assignment, WriteState::NotStarted) {
                        return Err(
                            "uncertain TestFlight group assignment is not observable yet; reconcile before retrying"
                                .into(),
                        );
                    }
                    let operation_id =
                        format!("testflight-group-{}-{number}", &release.effect.sha[..12]);
                    release.group_assignment = WriteState::Pending { operation_id };
                    state.writes.testflight_group_assignment += 1;
                    checkpoint(state, &release, persist)?;
                    match testflight.assign_internal_group(&build_id, group) {
                        WriteOutcome::Accepted(receipt_text) => {
                            release.group_assignment = WriteState::Confirmed;
                            checkpoint(state, &release, persist)?;
                            let observed = testflight.confirm_internal_group(
                                &build_id,
                                group,
                                &release.group_assignment,
                            )?;
                            if let GroupLookup::Confirmed(receipt_text) = observed {
                                if receipt(
                                    &mut release,
                                    policy,
                                    ReleaseStatus::TesterAccess(receipt_text.clone()),
                                )?
                                .is_some()
                                {
                                    return Err("tester access unexpectedly scheduled another release action".into());
                                }
                                release.tester_access_receipt = Some(receipt_text);
                                release.delivered = true;
                                checkpoint(state, &release, persist)?;
                                Ok(true)
                            } else {
                                let _ = receipt_text;
                                let effect =
                                    receipt(&mut release, policy, ReleaseStatus::Processing)?
                                        .ok_or(
                                            "release ledger did not schedule another group poll",
                                        )?;
                                release.effect = effect;
                                checkpoint(state, &release, persist)?;
                                Ok(false)
                            }
                        }
                        WriteOutcome::NotSent => {
                            release.group_assignment = WriteState::NotStarted;
                            state.writes.testflight_group_assignment =
                                state.writes.testflight_group_assignment.saturating_sub(1);
                            checkpoint(state, &release, persist)?;
                            Err("TestFlight group assignment was not sent".into())
                        }
                        WriteOutcome::Uncertain => {
                            let effect = receipt(&mut release, policy, ReleaseStatus::Processing)?
                                .ok_or("release ledger did not schedule another group poll")?;
                            release.effect = effect;
                            checkpoint(state, &release, persist)?;
                            Ok(false)
                        }
                    }
                }
            }
        }
    }
}

fn checkpoint(
    state: &mut PromotionState,
    release: &ReleaseProgress,
    persist: &mut impl FnMut(&PromotionState) -> Result<(), String>,
) -> Result<(), String> {
    state.release = Some(release.clone());
    persist(state)
}

fn receipt(
    release: &mut ReleaseProgress,
    policy: &Policy,
    status: ReleaseStatus,
) -> Result<Option<ReleaseEffect>, String> {
    let (effect, _) = release.ledger.step(
        10,
        false,
        policy,
        Some(ReleaseInput::Receipt {
            operation: release.effect.clone(),
            status,
        }),
    )?;
    Ok(effect)
}

pub trait ReleaseMac {
    fn build_and_qa(
        &mut self,
        root: &Path,
        source_sha: &str,
        version: &str,
        build_number: &str,
        config: &qa::MacBuildConfig,
    ) -> Result<qa::BuiltRelease, String>;
}

impl ReleaseMac for qa::LocalMacQa {
    fn build_and_qa(
        &mut self,
        root: &Path,
        source_sha: &str,
        version: &str,
        build_number: &str,
        config: &qa::MacBuildConfig,
    ) -> Result<qa::BuiltRelease, String> {
        qa::LocalMacQa::build_and_qa(self, root, source_sha, version, build_number, config)
    }
}

#[cfg(test)]
mod tests;
