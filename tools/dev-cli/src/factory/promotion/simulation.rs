//! Disposable end-to-end proof for the live promotion command's orchestration.
//! Every Git ref, provider and state file is temporary; no network is used.

use super::*;
use crate::factory::{Kind, Model, Policy, Runner, Spec};
use serde::Serialize;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
    process::Command,
};

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub struct SimulationEvidence {
    pub reviewed_main_sha: String,
    pub reviewed_integration_sha: String,
    pub verified_sync_pr: u64,
    pub sync_merge_sha: String,
    pub integration_only_commits: Vec<String>,
    pub changed_paths: Vec<String>,
    pub affected_checks: Vec<String>,
    pub failed_check_blocked_merge: bool,
    pub failed_check_blocked_upload: bool,
    pub stale_review_blocked_merge: bool,
    pub source_drift_forced_new_review: bool,
    pub candidate_qa_passed: bool,
    pub uncertain_upload_absence_blocked: bool,
    pub uncertain_group_assignment_blocked: bool,
    pub observed_merge_sha: String,
    pub build_identity: String,
    pub tester_access_receipt: String,
    pub external_write_attempts: WriteCounts,
}

struct GitFixture {
    _directory: tempfile::TempDir,
    root: PathBuf,
    main_sha: String,
    sync_sha: String,
    integration_sha: String,
}

fn git(root: &Path, args: &[&str]) -> Result<String, String> {
    let output = Command::new("git")
        .current_dir(root)
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .output()
        .map_err(|_| "Git is required for the disposable promotion run".to_owned())?;
    if !output.status.success() {
        return Err("temporary Git promotion scenario failed".into());
    }
    String::from_utf8(output.stdout)
        .map(|value| value.trim().to_owned())
        .map_err(|_| "temporary Git returned invalid output".into())
}

fn commit(root: &Path, path: &str, body: &str, message: &str) -> Result<String, String> {
    fs::write(root.join(path), body)
        .map_err(|_| "could not write disposable Git fixture".to_owned())?;
    git(root, &["add", path])?;
    git(
        root,
        &[
            "-c",
            "user.name=BradOS Promotion Fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "commit",
            "-m",
            message,
        ],
    )?;
    git(root, &["rev-parse", "HEAD"])
}

fn fixture() -> Result<GitFixture, String> {
    let directory =
        tempfile::tempdir().map_err(|_| "could not create disposable promotion directory")?;
    let root = directory.path().join("repo");
    let bare = directory.path().join("remote.git");
    fs::create_dir(&root).map_err(|_| "could not create temporary Git repository")?;
    let output = Command::new("git")
        .args([
            "init",
            "--bare",
            "-q",
            bare.to_str().ok_or("invalid test path")?,
        ])
        .output()
        .map_err(|_| "could not create temporary Git remote")?;
    if !output.status.success() {
        return Err("could not create temporary Git remote".into());
    }
    git(&root, &["init", "-q", "-b", "main"])?;
    git(&root, &["config", "user.name", "Factory Fixture"])?;
    git(&root, &["config", "user.email", "fixture@example.invalid"])?;
    git(
        &root,
        &[
            "remote",
            "add",
            "origin",
            "https://github.com/carterbs/brad-os.git",
        ],
    )?;
    git(
        &root,
        &[
            "config",
            &format!("url.file://{}.insteadOf", bare.display()),
            "https://github.com/carterbs/brad-os.git",
        ],
    )?;
    git(
        &root,
        &[
            "-c",
            "user.name=BradOS Promotion Fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "commit",
            "--allow-empty",
            "-m",
            "baseline",
        ],
    )?;
    git(&root, &["checkout", "-q", "-b", "integration"])?;
    commit(
        &root,
        "before-sync.txt",
        "integration",
        "integration-only before sync",
    )?;
    git(&root, &["checkout", "-q", "main"])?;
    let main_sha = commit(&root, "main-source.txt", "main", "main source revision")?;
    git(&root, &["checkout", "-q", "integration"])?;
    git(
        &root,
        &[
            "merge",
            "--no-ff",
            "-q",
            "main",
            "-m",
            "verified main to integration sync",
        ],
    )?;
    let sync_sha = git(&root, &["rev-parse", "HEAD"])?;
    commit(
        &root,
        "feature.txt",
        "integration feature",
        "integration feature",
    )?;
    let integration_sha = git(&root, &["rev-parse", "HEAD"])?;
    git(&root, &["push", "-q", "origin", "main", "integration"])?;
    Ok(GitFixture {
        _directory: directory,
        root,
        main_sha,
        sync_sha,
        integration_sha,
    })
}

struct MockGitHub {
    sync: SyncPullRequest,
    protection: Protection,
    pr: Option<PullRequest>,
    extra_prs: Vec<PullRequest>,
    gate_check: String,
    review_sha: String,
    create_mode: &'static str,
    create_attempts: u32,
    merge_mode: &'static str,
    merge_attempts: u32,
    root: PathBuf,
}

impl MockGitHub {
    fn new(fixture: &GitFixture) -> Self {
        Self {
            sync: SyncPullRequest {
                number: 17,
                state: "closed".into(),
                merged: true,
                head_ref: "main".into(),
                head_sha: fixture.main_sha.clone(),
                head_repository: "carterbs/brad-os".into(),
                base_ref: "integration".into(),
                base_repository: "carterbs/brad-os".into(),
                merge_sha: fixture.sync_sha.clone(),
            },
            protection: Protection {
                strict: true,
                enforce_admins: true,
                dismiss_stale_reviews: true,
                required_approvals: 1,
                checks: vec![RequiredCheck {
                    name: "Validate (typecheck + lint + test + architecture)".into(),
                    app_id: 15368,
                }],
            },
            pr: None,
            extra_prs: Vec::new(),
            gate_check: "success".into(),
            review_sha: fixture.integration_sha.clone(),
            create_mode: "uncertain",
            create_attempts: 0,
            merge_mode: "uncertain",
            merge_attempts: 0,
            root: fixture.root.clone(),
        }
    }

    fn set_head(&mut self, head: &str) {
        if let Some(pr) = &mut self.pr {
            pr.head_sha = head.into();
        }
    }

    fn gate_for(&self, pr: &PullRequest, head: &str) -> GateEvidence {
        GateEvidence {
            pr_number: pr.number,
            head_sha: head.into(),
            base_sha: pr.base_sha.clone(),
            mergeable: true,
            checks: self
                .protection
                .checks
                .iter()
                .map(|required| CheckObservation {
                    name: required.name.clone(),
                    app_id: required.app_id,
                    head_sha: head.into(),
                    status: "completed".into(),
                    conclusion: Some(self.gate_check.clone()),
                })
                .collect(),
            reviews: vec![ReviewObservation {
                author: "independent-reviewer".into(),
                state: "APPROVED".into(),
                commit_sha: self.review_sha.clone(),
                submitted_at: "2026-12-19T12:00:00Z".into(),
            }],
        }
    }
}

impl GitHubProvider for MockGitHub {
    fn sync_pull_request(&mut self, number: u64) -> Result<SyncPullRequest, String> {
        (number == self.sync.number)
            .then(|| self.sync.clone())
            .ok_or("unknown mock sync PR".into())
    }

    fn protection(&mut self, branch: &str) -> Result<Protection, String> {
        (branch == "main")
            .then(|| self.protection.clone())
            .ok_or("unknown mock protected branch".into())
    }

    fn list_promotion_prs(&mut self) -> Result<Vec<PullRequest>, String> {
        let mut prs = self.pr.iter().cloned().collect::<Vec<_>>();
        prs.extend(self.extra_prs.iter().cloned());
        Ok(prs)
    }

    fn create_promotion_pr(&mut self, preview: &Preview) -> WriteOutcome<PullRequest> {
        self.create_attempts += 1;
        if self.create_mode == "not-sent" {
            return WriteOutcome::NotSent;
        }
        let mut pr = PullRequest {
            number: 23,
            state: "open".into(),
            merged: false,
            draft: false,
            head_ref: preview.branch(),
            head_sha: preview.integration_sha.clone(),
            head_repository: "carterbs/brad-os".into(),
            base_ref: "main".into(),
            base_sha: preview.main_sha.clone(),
            base_repository: "carterbs/brad-os".into(),
            author: "promotion-bot".into(),
            merge_sha: None,
        };
        if self.create_mode == "bad-head" {
            pr.head_sha = "f".repeat(40);
        }
        self.pr = Some(pr.clone());
        if self.create_mode == "accepted" || self.create_mode == "bad-head" {
            WriteOutcome::Accepted(pr)
        } else {
            WriteOutcome::Uncertain
        }
    }

    fn promotion_pr(&mut self, number: u64) -> Result<PullRequest, String> {
        self.pr
            .iter()
            .chain(&self.extra_prs)
            .find(|pr| pr.number == number)
            .cloned()
            .ok_or("mock promotion PR is unavailable".into())
    }

    fn gates(&mut self, pr: &PullRequest, head_sha: &str) -> Result<GateEvidence, String> {
        Ok(self.gate_for(pr, head_sha))
    }

    fn request_merge(&mut self, pr: &PullRequest, expected_head: &str) -> WriteOutcome<()> {
        self.merge_attempts += 1;
        if self.merge_mode == "not-sent" || pr.head_sha != expected_head {
            return WriteOutcome::NotSent;
        }
        if git(&self.root, &["checkout", "-q", "main"]).is_err()
            || git(
                &self.root,
                &[
                    "merge",
                    "--no-ff",
                    "-q",
                    expected_head,
                    "-m",
                    "protected promotion merge",
                ],
            )
            .is_err()
            || git(&self.root, &["push", "-q", "origin", "main"]).is_err()
        {
            return WriteOutcome::Uncertain;
        }
        let merge_sha = match git(&self.root, &["rev-parse", "HEAD"]) {
            Ok(sha) => sha,
            Err(_) => return WriteOutcome::Uncertain,
        };
        if let Some(pr) = &mut self.pr {
            pr.state = "closed".into();
            pr.merged = true;
            pr.merge_sha = Some(merge_sha);
        }
        if self.merge_mode == "accepted" {
            WriteOutcome::Accepted(())
        } else {
            WriteOutcome::Uncertain
        }
    }
}

struct MockQa {
    ipa: PathBuf,
}

impl CandidateQa for MockQa {
    fn run_candidate(&mut self, _root: &Path, preview: &Preview) -> Result<QaEvidence, String> {
        Ok(QaEvidence {
            source_sha: preview.integration_sha.clone(),
            base_sha: preview.main_sha.clone(),
            report: "mocked Mac simulator QA passed for exact candidate".into(),
            passed: true,
        })
    }
}

impl ReleaseMac for MockQa {
    fn build_and_qa(
        &mut self,
        _root: &Path,
        source_sha: &str,
        version: &str,
        build_number: &str,
        _config: &qa::MacBuildConfig,
    ) -> Result<qa::BuiltRelease, String> {
        fs::write(&self.ipa, b"mocked ipa bound to the frozen SHA")
            .map_err(|_| "could not create disposable mock IPA")?;
        Ok(qa::BuiltRelease {
            source_sha: source_sha.into(),
            version: version.into(),
            build_number: build_number.into(),
            ipa_path: self.ipa.clone(),
            qa_report: "mocked post-merge Mac simulator QA passed".into(),
        })
    }
}

#[derive(Default)]
struct MockTestFlight {
    destination_attempts: u32,
    destination_unavailable: bool,
    upload_attempts: u32,
    group_attempts: u32,
    exists: bool,
    group_assigned: bool,
    hide_upload_once: bool,
    hide_group_once: bool,
    group_confirmation_missing: bool,
}

impl TestFlightProvider for MockTestFlight {
    fn next_build_number(&mut self, _version: &str) -> Result<String, String> {
        Ok("42".into())
    }

    fn verify_internal_destination(&mut self, group: &str) -> Result<(), String> {
        self.destination_attempts += 1;
        if self.destination_unavailable || group != "BradOS Internal" {
            Err("mock internal TestFlight destination is unavailable".into())
        } else {
            Ok(())
        }
    }

    fn find_build(&mut self, _version: &str, _build_number: &str) -> Result<BuildLookup, String> {
        if !self.exists {
            Ok(BuildLookup::Absent)
        } else if self.hide_upload_once {
            self.hide_upload_once = false;
            Ok(BuildLookup::Absent)
        } else if self.hide_group_once {
            self.hide_group_once = false;
            Ok(BuildLookup::Valid {
                id: "mock-build-42".into(),
                group_assigned: false,
            })
        } else {
            Ok(BuildLookup::Valid {
                id: "mock-build-42".into(),
                group_assigned: self.group_assigned,
            })
        }
    }

    fn upload(&mut self, _ipa_path: &Path, _build_number: &str) -> WriteOutcome<()> {
        self.upload_attempts += 1;
        self.exists = true;
        self.hide_upload_once = true;
        WriteOutcome::Uncertain
    }

    fn confirm_internal_group(
        &mut self,
        _build_id: &str,
        group: &str,
        _prior_assignment: &WriteState,
    ) -> Result<GroupLookup, String> {
        if self.group_confirmation_missing {
            self.group_confirmation_missing = false;
            self.group_assigned = true;
            Ok(GroupLookup::Missing)
        } else if self.group_assigned {
            Ok(GroupLookup::Confirmed(format!(
                "mock-build-42 is available in internal group {group}"
            )))
        } else {
            Ok(GroupLookup::Missing)
        }
    }

    fn assign_internal_group(&mut self, _build_id: &str, _group: &str) -> WriteOutcome<String> {
        self.group_attempts += 1;
        self.group_assigned = true;
        self.hide_group_once = true;
        self.group_confirmation_missing = true;
        WriteOutcome::Uncertain
    }
}

fn policy() -> Policy {
    Policy {
        project: "brados".into(),
        limit: 1,
        aging: 1,
        runners: BTreeMap::<String, Runner>::new(),
        paths: BTreeSet::new(),
        resources: BTreeSet::new(),
        planner: Spec {
            contract: None,
            key: "planner".into(),
            kind: Kind::Planning,
            objective: "plan".into(),
            evidence: "plan evidence".into(),
            deps: BTreeSet::new(),
            resources: BTreeSet::new(),
            model: Model::Luna,
            effort: "low".into(),
            rationale: "synthetic release-only fixture".into(),
            runners: vec!["local".into()],
            paths: BTreeSet::new(),
            criteria: BTreeSet::from(["release".into()]),
            review: None,
        },
        release_count: u32::MAX,
        idle: u64::MAX,
        checks: BTreeSet::from(["ci".into()]),
        repair_limit: 1,
    }
}

pub fn run() -> Result<SimulationEvidence, String> {
    let fixture = fixture()?;
    let state_dir = fixture._directory.path().join("state");
    fs::create_dir(&state_dir).map_err(|_| "could not create disposable state directory")?;
    let state_path = state_dir.join("promotion.json");
    let (mut store, mut maybe_state) = state::StateFile::open(&state_path)?;
    let mut github = MockGitHub::new(&fixture);
    let mut save = |state: &PromotionState| store.save(state);
    let initial_preview =
        persist_preview(&fixture.root, 17, &mut maybe_state, &mut github, &mut save)?;
    let mut state = maybe_state
        .take()
        .ok_or("promotion preview was not persisted")?;
    let create_result = ensure_promotion_pr(&fixture.root, &mut state, &mut github, &mut save);
    if create_result.is_ok() {
        return Err("uncertain PR creation should reconcile by reading the PR list".into());
    }
    let _pr = ensure_promotion_pr(&fixture.root, &mut state, &mut github, &mut save)?;
    if state.writes.promotion_pr_create != 1 || github.create_attempts != 1 {
        return Err("uncertain PR creation was duplicated".into());
    }
    github.gate_check = "failure".into();
    let failed_check_blocked_merge =
        inspect_gates(&fixture.root, &mut state, &mut github, &mut save).is_err();
    if !failed_check_blocked_merge
        || github.merge_attempts != 0
        || state.writes.testflight_upload != 0
    {
        return Err("failed required check did not block the protected promotion".into());
    }
    let mut blocked_qa = MockQa {
        ipa: state_dir.join("blocked.ipa"),
    };
    let mut blocked_testflight = MockTestFlight::default();
    let blocked_build = qa::MacBuildConfig {
        export_options: state_dir.join("mock-export.plist"),
        testflight: testflight::TestFlightConfig {
            bundle_id: "com.bradcarter.brad-os".into(),
            version: "1.0.0".into(),
            initial_build_number: 42,
            internal_group: "BradOS Internal".into(),
            app_id: "app-1".into(),
            group_id: "group-1".into(),
            tester_id: "tester-1".into(),
            key_id: "MOCKKEY".into(),
            issuer_id: "MOCKISSUER".into(),
            private_key_path: state_dir.join("mock-key.p8"),
        },
    };
    let failed_check_blocked_upload = deliver_one(
        &fixture.root,
        &mut state,
        &policy(),
        &mut blocked_qa,
        &mut blocked_testflight,
        &blocked_build,
        "BradOS Internal",
        &mut save,
    )
    .is_err()
        && blocked_testflight.upload_attempts == 0
        && state.merge_sha.is_none();
    if !failed_check_blocked_upload {
        return Err("a candidate without passing required checks reached TestFlight".into());
    }
    github.gate_check = "success".into();
    let mut qa = MockQa {
        ipa: state_dir.join("mock.ipa"),
    };
    run_candidate_qa(&fixture.root, &mut state, &mut github, &mut qa, &mut save)
        .map_err(|error| format!("initial candidate QA: {error}"))?;

    commit(
        &fixture.root,
        "drift.txt",
        "new source",
        "integration source drift",
    )?;
    let changed_integration = git(&fixture.root, &["rev-parse", "HEAD"])?;
    git(&fixture.root, &["push", "-q", "origin", "integration"])?;
    github.review_sha = initial_preview.integration_sha.clone();
    github.set_head(&changed_integration);
    let source_drift_forced_new_review =
        request_promotion_merge(&fixture.root, &mut state, &mut github, &mut save).is_err()
            && state.candidate_qa.is_none()
            && state.preview.integration_sha == changed_integration
            && github.merge_attempts == 0;
    if !source_drift_forced_new_review {
        return Err("source drift did not invalidate prior review and Mac QA".into());
    }
    let stale_review_blocked_merge =
        inspect_gates(&fixture.root, &mut state, &mut github, &mut save).is_err();
    if !stale_review_blocked_merge || github.merge_attempts != 0 {
        return Err("stale review was accepted for the changed candidate".into());
    }
    github.review_sha = state.preview.integration_sha.clone();
    let refreshed = persist_preview(
        &fixture.root,
        17,
        &mut Some(state.clone()),
        &mut github,
        &mut save,
    )?;
    if refreshed.identity() != state.preview.identity() {
        return Err("refreshed preview does not match the reviewed source pair".into());
    }
    run_candidate_qa(&fixture.root, &mut state, &mut github, &mut qa, &mut save)
        .map_err(|error| format!("refreshed candidate QA: {error}"))?;
    state.issues = vec![1, 2];
    let merged = request_promotion_merge(&fixture.root, &mut state, &mut github, &mut save)?
        .ok_or("mock merge was not observed on main")?;
    if github.merge_attempts != 1 || state.merge_sha.as_deref() != Some(merged.as_str()) {
        return Err("merge outcome did not reconcile to the protected main history".into());
    }
    let mut testflight = MockTestFlight::default();
    let build_config = qa::MacBuildConfig {
        export_options: state_dir.join("mock-export.plist"),
        testflight: testflight::TestFlightConfig {
            bundle_id: "com.bradcarter.brad-os".into(),
            version: "1.0.0".into(),
            initial_build_number: 42,
            internal_group: "BradOS Internal".into(),
            app_id: "app-1".into(),
            group_id: "group-1".into(),
            tester_id: "tester-1".into(),
            key_id: "MOCKKEY".into(),
            issuer_id: "MOCKISSUER".into(),
            private_key_path: state_dir.join("mock-key.p8"),
        },
    };
    let mut uncertain_upload_absence_blocked = false;
    let mut uncertain_group_assignment_blocked = false;
    let mut delivered = false;
    for _ in 0..10 {
        match deliver_one(
            &fixture.root,
            &mut state,
            &policy(),
            &mut qa,
            &mut testflight,
            &build_config,
            "BradOS Internal",
            &mut save,
        ) {
            Ok(true) => {
                delivered = true;
                break;
            }
            Ok(false) => {}
            Err(error) if error.contains("uncertain TestFlight upload is not visible yet") => {
                uncertain_upload_absence_blocked = true;
            }
            Err(error)
                if error.contains("uncertain TestFlight group assignment is not observable") =>
            {
                uncertain_group_assignment_blocked = true;
            }
            Err(error) => return Err(error),
        }
    }
    let release = state
        .release
        .as_ref()
        .ok_or("mock release state was not created")?;
    if !delivered
        || !release.delivered
        || testflight.upload_attempts != 1
        || testflight.group_attempts != 1
        || !uncertain_upload_absence_blocked
        || !uncertain_group_assignment_blocked
    {
        return Err(
            "ambiguous upload retry duplicated an external write or delivery failed".into(),
        );
    }
    let receipt = release
        .tester_access_receipt
        .clone()
        .ok_or("mock TestFlight group receipt is missing")?;
    Ok(SimulationEvidence {
        reviewed_main_sha: state.preview.main_sha.clone(),
        reviewed_integration_sha: state.preview.integration_sha.clone(),
        verified_sync_pr: state.sync_pr,
        sync_merge_sha: state.preview.sync_sha.clone(),
        integration_only_commits: state.preview.commits.clone(),
        changed_paths: state.preview.changed_paths.clone(),
        affected_checks: state.preview.affected_checks.clone(),
        failed_check_blocked_merge,
        failed_check_blocked_upload,
        stale_review_blocked_merge,
        source_drift_forced_new_review,
        candidate_qa_passed: state.candidate_qa.as_ref().is_some_and(|qa| qa.passed),
        uncertain_upload_absence_blocked,
        uncertain_group_assignment_blocked,
        observed_merge_sha: merged,
        build_identity: format!(
            "{} ({}) for {}",
            release.build_version,
            release.build_number.as_deref().unwrap_or("?"),
            release.effect.sha
        ),
        tester_access_receipt: receipt,
        external_write_attempts: state.writes.clone(),
    })
}

#[cfg(test)]
#[path = "repair_tests.rs"]
mod repair_tests;
#[cfg(test)]
#[path = "supersede_tests.rs"]
mod supersede_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::VecDeque;

    struct PreparedRun {
        fixture: GitFixture,
        state: PromotionState,
    }

    #[test]
    fn ten_receipts_freeze_once_at_ten_and_wait_for_real_evidence() {
        use crate::factory::{
            decide, fixtures, release_qa::Candidate, store::Store, Phase, Snapshot,
        };
        use serde_json::json;
        let fixture = fixture().unwrap();
        let root = &fixture.root;
        let dir = fixture._directory.path().join("cycle");
        fs::create_dir(&dir).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let mut policy = fixtures::policy();
        policy.release_count = 10;
        let db = dir.join("test.db");
        let policy_path = dir.join("policy.json");
        fs::write(&policy_path, serde_json::to_vec(&policy).unwrap()).unwrap();
        drop(Store::open(&db, policy.clone()).unwrap());
        let config = dir.join("config.json");
        fs::write(
            &config,
            serde_json::to_vec(
                &json!({"directory":dir,"root":root,"policy":policy_path,"database":db}),
            )
            .unwrap(),
        )
        .unwrap();
        let no_call = |_: String| -> MockGitHub { panic!("no GitHub writes before the threshold") };
        assert_eq!(
            batch::with_provider(&config, true, no_call).unwrap()["eligible"],
            0
        );
        let mut snapshot = Snapshot::default();
        let mut commits = vec![];
        for id in 1..=11 {
            let sha = commit(root, "change", &id.to_string(), "merged issue").unwrap();
            commits.push(sha.clone());
            let mut next = decide(&Snapshot::default(), &fixtures::agree(id), &policy)
                .unwrap()
                .state;
            let mut issue = next.issues.remove(&(id as u64)).unwrap();
            issue.phase = Phase::Merged(sha);
            snapshot.issues.insert(id.into(), issue);
        }
        git(root, &["push", "-q", "origin", "integration"]).unwrap();
        let write = |s: &Snapshot| {
            rusqlite::Connection::open(&db)
                .unwrap()
                .execute(
                    "UPDATE project SET snapshot=?",
                    [serde_json::to_string(s).unwrap()],
                )
                .unwrap();
        };
        write(&snapshot);
        let queue = batch::with_provider(&config, false, no_call).unwrap();
        assert_eq!(queue["eligible"], 11);
        assert_eq!(queue["freeze"], commits[9]);
        let mut provider = MockGitHub::new(&fixture);
        provider.create_mode = "accepted";
        let started = batch::with_provider(&config, true, |branch| {
            assert_eq!(branch, format!("factory/release-{}", commits[9]));
            provider
        })
        .unwrap();
        assert_eq!(started["pr"], 23);
        let active = dir.join("active.json");
        let load =
            || serde_json::from_slice::<PromotionState>(&fs::read(&active).unwrap()).unwrap();
        let first = load();
        let batch_dir = dir.join(first.preview.identity());
        let frozen: Candidate =
            serde_json::from_slice(&fs::read(batch_dir.join("candidate.json")).unwrap()).unwrap();
        assert_eq!(first.issues, (1..=10).collect::<Vec<_>>());
        assert_eq!(frozen.intents.len(), 10);
        assert_eq!(frozen.integration, commits[9]);
        assert!(!frozen.history.contains(&commits[10]));
        let resume = |_: String| {
            let mut g = MockGitHub::new(&fixture);
            g.pr = first.promotion_pr.clone();
            g.review_sha = commits[9].clone();
            g
        };
        use sha2::{Digest, Sha256};
        let log = b"integration success";
        fs::write(batch_dir.join("integration.log"), log).unwrap();
        fs::write(batch_dir.join("receipt.json"),serde_json::to_vec(&json!({"candidate":started["manifest"],"log_sha256":format!("{:x}",Sha256::digest(log)),"passed":true})).unwrap()).unwrap();
        assert!(batch::with_provider(&config, true, resume)
            .unwrap_err()
            .contains("evidence.json"));
        assert_eq!(load().writes.promotion_pr_create, 1);
        let observations: BTreeMap<_, _> = first
            .issues
            .iter()
            .map(|id| (*id, json!({"inclusive":"both dates"})))
            .collect();
        fs::write(batch_dir.join("evidence.json"),serde_json::to_vec(&json!({"candidate":started["manifest"],"observations":observations,"integration_tests":{"candidate":started["manifest"],"log_sha256":format!("{:x}",Sha256::digest(log)),"passed":true},"failures":[],"exploratory_ui":"synthetic proof"})).unwrap()).unwrap();
        fs::write(batch_dir.join("integration.log"), b"changed").unwrap();
        let error = batch::with_provider(&config, true, resume).unwrap_err();
        assert!(error.contains("integration log"), "{error}");
        fs::write(batch_dir.join("integration.log"), log).unwrap();
        let mut ready = first.clone();
        ready.candidate_qa = Some(QaEvidence {
            source_sha: frozen.integration.clone(),
            base_sha: frozen.main.clone(),
            passed: true,
            report: "mock simulator".into(),
        });
        let save = |s: &PromotionState| fs::write(&active, serde_json::to_vec(s).unwrap()).unwrap();
        save(&ready);
        let merged = batch::with_provider(&config, true, resume).unwrap();
        assert!(merged["merge"].is_string());
        assert_eq!(load().writes.promotion_merge, 1);
        assert!(batch::with_provider(&config, true, resume)
            .unwrap_err()
            .contains("signing configuration"));
        let next = batch::with_provider(&config, false, no_call).unwrap();
        assert_eq!(next["issues"], json!([11]));
        let mut done = load();
        initialize_release(&mut done, &policy, &mut |_| Ok(())).unwrap();
        assert_eq!(
            done.release
                .as_ref()
                .unwrap()
                .ledger
                .active
                .as_ref()
                .unwrap()
                .issues
                .len(),
            10
        );
        done.release.as_mut().unwrap().delivered = true;
        save(&done);
        assert_eq!(
            batch::with_provider(&config, true, resume).unwrap()["delivered"],
            true
        );
        assert!(!active.exists());
        snapshot.issues.get_mut(&1).unwrap().phase = Phase::Merged(commits[1].clone());
        write(&snapshot);
        assert!(batch::with_provider(&config, false, no_call)
            .unwrap_err()
            .contains("duplicate"));
        assert!(Store::release_snapshot(&db, &fixtures::policy()).is_err());
    }

    fn prepared_run() -> PreparedRun {
        let fixture = fixture().unwrap();
        let mut github = MockGitHub::new(&fixture);
        let preview = verify_sync(&fixture.root, 17, &mut github).unwrap();
        let mut state = PromotionState::new(preview.clone());
        state.issues = vec![1, 2];
        let pull_request = PullRequest {
            number: 23,
            state: "open".into(),
            merged: false,
            draft: false,
            head_ref: "integration".into(),
            head_sha: preview.integration_sha.clone(),
            head_repository: preview.repository.clone(),
            base_ref: "main".into(),
            base_sha: preview.main_sha.clone(),
            base_repository: preview.repository.clone(),
            author: "promotion-bot".into(),
            merge_sha: None,
        };
        github.pr = Some(pull_request.clone());
        state.promotion_pr = Some(pull_request);
        state.candidate_qa = Some(QaEvidence {
            source_sha: preview.integration_sha.clone(),
            base_sha: preview.main_sha.clone(),
            report: "fixture Mac simulator QA passed".into(),
            passed: true,
        });
        let mut persist = |_value: &PromotionState| Ok(());
        request_promotion_merge(&fixture.root, &mut state, &mut github, &mut persist)
            .unwrap()
            .unwrap();
        PreparedRun { fixture, state }
    }

    fn candidate_run() -> (GitFixture, PromotionState, MockGitHub) {
        let fixture = fixture().unwrap();
        let mut github = MockGitHub::new(&fixture);
        let preview = verify_sync(&fixture.root, 17, &mut github).unwrap();
        let mut state = PromotionState::new(preview.clone());
        let pull_request = pull_request(&preview);
        github.pr = Some(pull_request.clone());
        state.promotion_pr = Some(pull_request);
        state.candidate_qa = Some(QaEvidence {
            source_sha: preview.integration_sha.clone(),
            base_sha: preview.main_sha.clone(),
            report: "fixture Mac simulator QA passed".into(),
            passed: true,
        });
        (fixture, state, github)
    }

    fn build_config(root: &Path) -> qa::MacBuildConfig {
        qa::MacBuildConfig {
            export_options: root.join("ExportOptions.plist"),
            testflight: testflight::TestFlightConfig {
                bundle_id: "com.bradcarter.brad-os".into(),
                version: "1.0.0".into(),
                initial_build_number: 42,
                internal_group: "BradOS Internal".into(),
                app_id: "app-1".into(),
                group_id: "group-1".into(),
                tester_id: "tester-1".into(),
                key_id: "MOCKKEY".into(),
                issuer_id: "MOCKISSUER".into(),
                private_key_path: root.join("AuthKey_MOCKKEY.p8"),
            },
        }
    }

    fn pull_request(preview: &Preview) -> PullRequest {
        PullRequest {
            number: 23,
            state: "open".into(),
            merged: false,
            draft: false,
            head_ref: "integration".into(),
            head_sha: preview.integration_sha.clone(),
            head_repository: preview.repository.clone(),
            base_ref: "main".into(),
            base_sha: preview.main_sha.clone(),
            base_repository: preview.repository.clone(),
            author: "promotion-bot".into(),
            merge_sha: None,
        }
    }

    #[derive(Default)]
    struct ScriptedTestFlight {
        next_number: Option<Result<String, String>>,
        destination: Option<Result<(), String>>,
        lookups: VecDeque<Result<BuildLookup, String>>,
        upload: Option<WriteOutcome<()>>,
        group_lookups: VecDeque<Result<GroupLookup, String>>,
        assignment: Option<WriteOutcome<String>>,
        upload_attempts: u32,
        assignment_attempts: u32,
        destination_attempts: u32,
    }

    struct FailedCandidateQa;

    impl CandidateQa for FailedCandidateQa {
        fn run_candidate(&mut self, _root: &Path, preview: &Preview) -> Result<QaEvidence, String> {
            Ok(QaEvidence {
                source_sha: preview.integration_sha.clone(),
                base_sha: preview.main_sha.clone(),
                report: "mocked simulator failure".into(),
                passed: false,
            })
        }
    }

    struct WrongReleaseMac {
        ipa: PathBuf,
    }

    struct FailedReleaseMac;

    impl ReleaseMac for FailedReleaseMac {
        fn build_and_qa(
            &mut self,
            _root: &Path,
            _source_sha: &str,
            _version: &str,
            _build_number: &str,
            _config: &qa::MacBuildConfig,
        ) -> Result<qa::BuiltRelease, String> {
            Err("mock archive failure".into())
        }
    }

    impl ReleaseMac for WrongReleaseMac {
        fn build_and_qa(
            &mut self,
            _root: &Path,
            source_sha: &str,
            version: &str,
            build_number: &str,
            _config: &qa::MacBuildConfig,
        ) -> Result<qa::BuiltRelease, String> {
            fs::write(&self.ipa, b"mock mismatched IPA")
                .map_err(|_| "could not create mismatched test artifact")?;
            Ok(qa::BuiltRelease {
                source_sha: format!("wrong-{source_sha}"),
                version: version.into(),
                build_number: build_number.into(),
                ipa_path: self.ipa.clone(),
                qa_report: "mock report".into(),
            })
        }
    }

    impl TestFlightProvider for ScriptedTestFlight {
        fn next_build_number(&mut self, _version: &str) -> Result<String, String> {
            self.next_number.take().unwrap_or_else(|| Ok("42".into()))
        }

        fn verify_internal_destination(&mut self, _group: &str) -> Result<(), String> {
            self.destination_attempts += 1;
            self.destination.take().unwrap_or(Ok(()))
        }

        fn find_build(
            &mut self,
            _version: &str,
            _build_number: &str,
        ) -> Result<BuildLookup, String> {
            self.lookups
                .pop_front()
                .unwrap_or_else(|| Ok(BuildLookup::Absent))
        }

        fn upload(&mut self, _ipa_path: &Path, _build_number: &str) -> WriteOutcome<()> {
            self.upload_attempts += 1;
            self.upload.take().unwrap_or(WriteOutcome::NotSent)
        }

        fn confirm_internal_group(
            &mut self,
            _build_id: &str,
            _group: &str,
            _prior_assignment: &WriteState,
        ) -> Result<GroupLookup, String> {
            self.group_lookups
                .pop_front()
                .unwrap_or_else(|| Ok(GroupLookup::Missing))
        }

        fn assign_internal_group(&mut self, _build_id: &str, _group: &str) -> WriteOutcome<String> {
            self.assignment_attempts += 1;
            self.assignment.take().unwrap_or(WriteOutcome::NotSent)
        }
    }

    fn release_at(state: &mut PromotionState, policy: &Policy, action: ReleaseAction) {
        let mut persist = |_value: &PromotionState| Ok(());
        if state.release.is_none() {
            initialize_release(state, policy, &mut persist).unwrap();
        }
        let release = state.release.as_mut().unwrap();
        if action != ReleaseAction::MacQa {
            let upload = receipt(
                release,
                policy,
                ReleaseStatus::Verified {
                    build: "42".into(),
                    report: "post-merge QA passed".into(),
                },
            )
            .unwrap()
            .unwrap();
            release.effect = upload;
            release.build_version = "1.0.0".into();
            release.build_number = Some("42".into());
            release.ipa_path = Some("/tmp/mock-promotion.ipa".into());
        }
        if matches!(action, ReleaseAction::Lookup(_)) {
            let lookup = receipt(release, policy, ReleaseStatus::Unknown)
                .unwrap()
                .unwrap();
            release.effect = lookup;
        } else if matches!(action, ReleaseAction::PollGroup(_)) {
            let poll = receipt(release, policy, ReleaseStatus::Processing)
                .unwrap()
                .unwrap();
            release.effect = poll;
            release.build_id = Some("mock-build-42".into());
            release.upload = WriteState::Confirmed;
        }
    }

    fn deliver(
        run: &mut PreparedRun,
        policy: &Policy,
        mac: &mut impl ReleaseMac,
        provider: &mut impl TestFlightProvider,
        build: &qa::MacBuildConfig,
        group: &str,
    ) -> Result<bool, String> {
        let mut persist = |_value: &PromotionState| Ok(());
        deliver_one(
            &run.fixture.root,
            &mut run.state,
            policy,
            mac,
            provider,
            build,
            group,
            &mut persist,
        )
    }

    #[test]
    fn disposable_run_reconciles_each_ambiguous_write_once() {
        let evidence = run().unwrap();
        assert!(evidence.failed_check_blocked_merge);
        assert!(evidence.failed_check_blocked_upload);
        assert!(evidence.source_drift_forced_new_review);
        assert!(evidence.uncertain_upload_absence_blocked);
        assert!(evidence.uncertain_group_assignment_blocked);
        assert_eq!(evidence.external_write_attempts.promotion_pr_create, 1);
        assert_eq!(evidence.external_write_attempts.promotion_merge, 1);
        assert_eq!(evidence.external_write_attempts.testflight_upload, 1);
        assert_eq!(
            evidence.external_write_attempts.testflight_group_assignment,
            1
        );
    }

    #[test]
    fn release_handoff_requires_a_verified_merge_and_the_configured_internal_group() {
        let mut run = prepared_run();
        let config = build_config(run.fixture._directory.path());
        let mut provider = ScriptedTestFlight::default();
        let verified_merge = run.state.merge_sha.clone().unwrap();
        let mut qa = MockQa {
            ipa: run.fixture._directory.path().join("mock-release.ipa"),
        };

        run.state.merge = WriteState::NotStarted;
        run.state.merge_sha = None;
        assert!(deliver(
            &mut run,
            &policy(),
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("verified inclusion"));
        run.state.merge = WriteState::Confirmed;
        run.state.merge_sha = Some(verified_merge);
        assert!(
            deliver(&mut run, &policy(), &mut qa, &mut provider, &config, "",)
                .unwrap_err()
                .contains("configured existing internal")
        );
    }

    #[test]
    fn mac_qa_freezes_the_testflight_build_identity_and_rejects_invalid_numbers() {
        let mut run = prepared_run();
        let config = build_config(run.fixture._directory.path());
        let policy = policy();
        let mut qa = MockQa {
            ipa: run.fixture._directory.path().join("mock-release.ipa"),
        };
        let mut provider = ScriptedTestFlight::default();
        assert!(!deliver(
            &mut run,
            &policy,
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap());
        assert!(matches!(
            run.state.release.as_ref().unwrap().effect.action,
            ReleaseAction::MacQa
        ));
        assert!(!deliver(
            &mut run,
            &policy,
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap());
        assert!(matches!(
            run.state.release.as_ref().unwrap().effect.action,
            ReleaseAction::Upload(_)
        ));
        assert_eq!(
            run.state.release.as_ref().unwrap().effect.sha,
            run.state.merge_sha.clone().unwrap()
        );

        let mut invalid = prepared_run();
        let mut invalid_provider = ScriptedTestFlight {
            next_number: Some(Ok("0042".into())),
            ..ScriptedTestFlight::default()
        };
        let mut invalid_qa = MockQa {
            ipa: invalid.fixture._directory.path().join("mock-release.ipa"),
        };
        initialize_release(&mut invalid.state, &policy, &mut |_value| Ok(())).unwrap();
        assert!(deliver(
            &mut invalid,
            &policy,
            &mut invalid_qa,
            &mut invalid_provider,
            &config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("invalid build number"));
    }

    #[test]
    fn uncertain_and_failed_uploads_reconcile_without_duplicate_writes() {
        let policy = policy();
        let mut uncertain = prepared_run();
        let config = build_config(uncertain.fixture._directory.path());
        release_at(
            &mut uncertain.state,
            &policy,
            ReleaseAction::Upload("42".into()),
        );
        let mut qa = MockQa {
            ipa: uncertain.fixture._directory.path().join("mock-release.ipa"),
        };
        let mut provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Absent)]),
            upload: Some(WriteOutcome::Uncertain),
            ..ScriptedTestFlight::default()
        };
        assert!(!deliver(
            &mut uncertain,
            &policy,
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap());
        assert_eq!(provider.upload_attempts, 1);
        assert!(matches!(
            uncertain.state.release.as_ref().unwrap().upload,
            WriteState::Pending { .. }
        ));
        let mut absent = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Absent)]),
            ..ScriptedTestFlight::default()
        };
        assert!(deliver(
            &mut uncertain,
            &policy,
            &mut qa,
            &mut absent,
            &config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("not visible yet"));
        assert_eq!(absent.upload_attempts, 0);

        let mut failed = prepared_run();
        let failed_config = build_config(failed.fixture._directory.path());
        release_at(
            &mut failed.state,
            &policy,
            ReleaseAction::Upload("42".into()),
        );
        failed.state.release.as_mut().unwrap().upload = WriteState::Pending {
            operation_id: "upload-pending".into(),
        };
        let mut failed_qa = MockQa {
            ipa: failed.fixture._directory.path().join("mock-release.ipa"),
        };
        let mut failed_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Failed {
                id: "bad-build".into(),
            })]),
            ..ScriptedTestFlight::default()
        };
        assert!(deliver(
            &mut failed,
            &policy,
            &mut failed_qa,
            &mut failed_provider,
            &failed_config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("processing failed"));
    }

    #[test]
    fn processing_lookup_and_group_receipts_advance_the_frozen_release() {
        let policy = policy();
        let mut run = prepared_run();
        let config = build_config(run.fixture._directory.path());
        release_at(&mut run.state, &policy, ReleaseAction::Lookup("42".into()));
        let mut qa = MockQa {
            ipa: run.fixture._directory.path().join("mock-release.ipa"),
        };
        let mut provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Valid {
                id: "mock-build-42".into(),
                group_assigned: false,
            })]),
            ..ScriptedTestFlight::default()
        };
        assert!(!deliver(
            &mut run,
            &policy,
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap());
        assert!(matches!(
            run.state.release.as_ref().unwrap().effect.action,
            ReleaseAction::PollGroup(_)
        ));

        let mut pending = prepared_run();
        let pending_config = build_config(pending.fixture._directory.path());
        release_at(
            &mut pending.state,
            &policy,
            ReleaseAction::PollGroup("42".into()),
        );
        let mut pending_qa = MockQa {
            ipa: pending.fixture._directory.path().join("mock-release.ipa"),
        };
        let mut pending_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Processing {
                id: "pending".into(),
            })]),
            ..ScriptedTestFlight::default()
        };
        assert!(!deliver(
            &mut pending,
            &policy,
            &mut pending_qa,
            &mut pending_provider,
            &pending_config,
            "BradOS Internal",
        )
        .unwrap());

        let mut assigned = prepared_run();
        let assigned_config = build_config(assigned.fixture._directory.path());
        release_at(
            &mut assigned.state,
            &policy,
            ReleaseAction::PollGroup("42".into()),
        );
        let mut assigned_qa = MockQa {
            ipa: assigned.fixture._directory.path().join("mock-release.ipa"),
        };
        let mut assigned_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Valid {
                id: "mock-build-42".into(),
                group_assigned: true,
            })]),
            ..ScriptedTestFlight::default()
        };
        assert!(deliver(
            &mut assigned,
            &policy,
            &mut assigned_qa,
            &mut assigned_provider,
            &assigned_config,
            "BradOS Internal",
        )
        .unwrap());
        assert!(assigned.state.release.as_ref().unwrap().delivered);
    }

    #[test]
    fn group_assignment_pending_and_uncertain_paths_never_resend_the_write() {
        let policy = policy();
        let mut run = prepared_run();
        let config = build_config(run.fixture._directory.path());
        release_at(
            &mut run.state,
            &policy,
            ReleaseAction::PollGroup("42".into()),
        );
        let mut qa = MockQa {
            ipa: run.fixture._directory.path().join("mock-release.ipa"),
        };
        let mut provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Valid {
                id: "mock-build-42".into(),
                group_assigned: false,
            })]),
            group_lookups: VecDeque::from([Ok(GroupLookup::Pending)]),
            ..ScriptedTestFlight::default()
        };
        assert!(!deliver(
            &mut run,
            &policy,
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap());
        assert_eq!(provider.assignment_attempts, 0);

        let mut uncertain = prepared_run();
        let uncertain_config = build_config(uncertain.fixture._directory.path());
        release_at(
            &mut uncertain.state,
            &policy,
            ReleaseAction::PollGroup("42".into()),
        );
        let mut uncertain_qa = MockQa {
            ipa: uncertain.fixture._directory.path().join("mock-release.ipa"),
        };
        let mut uncertain_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Valid {
                id: "mock-build-42".into(),
                group_assigned: false,
            })]),
            group_lookups: VecDeque::from([Ok(GroupLookup::Missing)]),
            assignment: Some(WriteOutcome::Uncertain),
            ..ScriptedTestFlight::default()
        };
        assert!(!deliver(
            &mut uncertain,
            &policy,
            &mut uncertain_qa,
            &mut uncertain_provider,
            &uncertain_config,
            "BradOS Internal",
        )
        .unwrap());
        assert_eq!(uncertain_provider.assignment_attempts, 1);
        let release = uncertain.state.release.as_mut().unwrap();
        release.effect = ReleaseEffect {
            action: ReleaseAction::PollGroup("42".into()),
            ..release.effect.clone()
        };
        let mut delayed = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Valid {
                id: "mock-build-42".into(),
                group_assigned: false,
            })]),
            group_lookups: VecDeque::from([Ok(GroupLookup::Missing)]),
            ..ScriptedTestFlight::default()
        };
        assert!(deliver(
            &mut uncertain,
            &policy,
            &mut uncertain_qa,
            &mut delayed,
            &uncertain_config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("not observable yet"));
        assert_eq!(delayed.assignment_attempts, 0);
    }

    #[test]
    fn upload_acceptance_not_sent_and_existing_builds_have_distinct_reconciliation_paths() {
        let policy = policy();
        let mut accepted = prepared_run();
        let accepted_config = build_config(accepted.fixture._directory.path());
        release_at(
            &mut accepted.state,
            &policy,
            ReleaseAction::Upload("42".into()),
        );
        let mut accepted_qa = MockQa {
            ipa: accepted.fixture._directory.path().join("accepted.ipa"),
        };
        let mut accepted_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Absent)]),
            upload: Some(WriteOutcome::Accepted(())),
            ..ScriptedTestFlight::default()
        };
        assert!(!deliver(
            &mut accepted,
            &policy,
            &mut accepted_qa,
            &mut accepted_provider,
            &accepted_config,
            "BradOS Internal",
        )
        .unwrap());
        assert!(matches!(
            accepted.state.release.as_ref().unwrap().effect.action,
            ReleaseAction::PollGroup(_)
        ));

        let mut unsent = prepared_run();
        let unsent_config = build_config(unsent.fixture._directory.path());
        release_at(
            &mut unsent.state,
            &policy,
            ReleaseAction::Upload("42".into()),
        );
        let mut unsent_qa = MockQa {
            ipa: unsent.fixture._directory.path().join("unsent.ipa"),
        };
        let mut unsent_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Absent)]),
            upload: Some(WriteOutcome::NotSent),
            ..ScriptedTestFlight::default()
        };
        assert!(deliver(
            &mut unsent,
            &policy,
            &mut unsent_qa,
            &mut unsent_provider,
            &unsent_config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("was not sent"));
        assert_eq!(unsent.state.writes.testflight_upload, 0);
        assert_eq!(unsent_provider.upload_attempts, 1);

        for existing in [
            BuildLookup::Processing {
                id: "processing".into(),
            },
            BuildLookup::Valid {
                id: "valid".into(),
                group_assigned: false,
            },
        ] {
            let mut observed = prepared_run();
            let observed_config = build_config(observed.fixture._directory.path());
            release_at(
                &mut observed.state,
                &policy,
                ReleaseAction::Upload("42".into()),
            );
            observed.state.release.as_mut().unwrap().upload = WriteState::Pending {
                operation_id: "pending-upload".into(),
            };
            let mut observed_qa = MockQa {
                ipa: observed.fixture._directory.path().join("observed.ipa"),
            };
            let mut observed_provider = ScriptedTestFlight {
                lookups: VecDeque::from([Ok(existing)]),
                ..ScriptedTestFlight::default()
            };
            assert!(!deliver(
                &mut observed,
                &policy,
                &mut observed_qa,
                &mut observed_provider,
                &observed_config,
                "BradOS Internal",
            )
            .unwrap());
            assert_eq!(
                observed.state.release.as_ref().unwrap().upload,
                WriteState::Confirmed
            );
        }

        let mut premature = prepared_run();
        let premature_config = build_config(premature.fixture._directory.path());
        release_at(
            &mut premature.state,
            &policy,
            ReleaseAction::Upload("42".into()),
        );
        let mut premature_qa = MockQa {
            ipa: premature.fixture._directory.path().join("premature.ipa"),
        };
        let mut premature_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Processing {
                id: "existing".into(),
            })]),
            ..ScriptedTestFlight::default()
        };
        assert!(deliver(
            &mut premature,
            &policy,
            &mut premature_qa,
            &mut premature_provider,
            &premature_config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("without a local upload operation"));
    }

    #[test]
    fn unverified_internal_destination_blocks_upload_before_any_external_write() {
        let policy = policy();
        let mut run = prepared_run();
        let config = build_config(run.fixture._directory.path());
        let ipa = run
            .fixture
            ._directory
            .path()
            .join("blocked-destination.ipa");
        fs::write(&ipa, b"mock IPA").unwrap();
        release_at(&mut run.state, &policy, ReleaseAction::Upload("42".into()));
        run.state.release.as_mut().unwrap().ipa_path = Some(ipa.to_string_lossy().into_owned());
        let mut qa = MockQa { ipa };
        let mut provider = ScriptedTestFlight {
            destination: Some(Err("configured internal group is not visible".into())),
            lookups: VecDeque::from([Ok(BuildLookup::Absent)]),
            ..ScriptedTestFlight::default()
        };

        assert!(deliver(
            &mut run,
            &policy,
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("not visible"));
        assert_eq!(provider.destination_attempts, 1);
        assert_eq!(provider.upload_attempts, 0);
        assert_eq!(provider.lookups.len(), 1);
        assert_eq!(run.state.writes.testflight_upload, 0);
        assert!(matches!(
            run.state.release.as_ref().unwrap().upload,
            WriteState::NotStarted
        ));
    }

    #[test]
    fn lookup_can_authorize_a_retry_or_reconcile_a_failed_build() {
        let policy = policy();
        let mut absent = prepared_run();
        let absent_config = build_config(absent.fixture._directory.path());
        release_at(
            &mut absent.state,
            &policy,
            ReleaseAction::Lookup("42".into()),
        );
        let mut absent_qa = MockQa {
            ipa: absent.fixture._directory.path().join("absent.ipa"),
        };
        let mut absent_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Absent)]),
            ..ScriptedTestFlight::default()
        };
        assert!(!deliver(
            &mut absent,
            &policy,
            &mut absent_qa,
            &mut absent_provider,
            &absent_config,
            "BradOS Internal",
        )
        .unwrap());
        assert!(matches!(
            absent.state.release.as_ref().unwrap().effect.action,
            ReleaseAction::Upload(_)
        ));

        let mut pending = prepared_run();
        let pending_config = build_config(pending.fixture._directory.path());
        release_at(
            &mut pending.state,
            &policy,
            ReleaseAction::Lookup("42".into()),
        );
        pending.state.release.as_mut().unwrap().upload = WriteState::Pending {
            operation_id: "uncertain-upload".into(),
        };
        let mut pending_qa = MockQa {
            ipa: pending.fixture._directory.path().join("pending.ipa"),
        };
        let mut pending_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Absent)]),
            ..ScriptedTestFlight::default()
        };
        assert!(deliver(
            &mut pending,
            &policy,
            &mut pending_qa,
            &mut pending_provider,
            &pending_config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("not visible yet"));

        let mut failed = prepared_run();
        let failed_config = build_config(failed.fixture._directory.path());
        release_at(
            &mut failed.state,
            &policy,
            ReleaseAction::Lookup("42".into()),
        );
        failed.state.release.as_mut().unwrap().upload = WriteState::Pending {
            operation_id: "upload-was-pending".into(),
        };
        let mut failed_qa = MockQa {
            ipa: failed.fixture._directory.path().join("failed-lookup.ipa"),
        };
        let mut failed_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Failed {
                id: "rejected".into(),
            })]),
            ..ScriptedTestFlight::default()
        };
        assert!(deliver(
            &mut failed,
            &policy,
            &mut failed_qa,
            &mut failed_provider,
            &failed_config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("processing failed"));
    }

    #[test]
    fn group_confirmation_and_assignment_outcomes_preserve_the_delivery_gate() {
        let policy = policy();
        let mut confirmed = prepared_run();
        let confirmed_config = build_config(confirmed.fixture._directory.path());
        release_at(
            &mut confirmed.state,
            &policy,
            ReleaseAction::PollGroup("42".into()),
        );
        let mut confirmed_qa = MockQa {
            ipa: confirmed.fixture._directory.path().join("confirmed.ipa"),
        };
        let mut confirmed_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Valid {
                id: "build".into(),
                group_assigned: false,
            })]),
            group_lookups: VecDeque::from([Ok(GroupLookup::Confirmed(
                "build confirmed in internal group".into(),
            ))]),
            ..ScriptedTestFlight::default()
        };
        assert!(deliver(
            &mut confirmed,
            &policy,
            &mut confirmed_qa,
            &mut confirmed_provider,
            &confirmed_config,
            "BradOS Internal",
        )
        .unwrap());

        let mut not_sent = prepared_run();
        let not_sent_config = build_config(not_sent.fixture._directory.path());
        release_at(
            &mut not_sent.state,
            &policy,
            ReleaseAction::PollGroup("42".into()),
        );
        let mut not_sent_qa = MockQa {
            ipa: not_sent.fixture._directory.path().join("not-sent.ipa"),
        };
        let mut not_sent_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Valid {
                id: "build".into(),
                group_assigned: false,
            })]),
            group_lookups: VecDeque::from([Ok(GroupLookup::Missing)]),
            assignment: Some(WriteOutcome::NotSent),
            ..ScriptedTestFlight::default()
        };
        assert!(deliver(
            &mut not_sent,
            &policy,
            &mut not_sent_qa,
            &mut not_sent_provider,
            &not_sent_config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("was not sent"));
        assert_eq!(not_sent.state.writes.testflight_group_assignment, 0);

        let mut accepted = prepared_run();
        let accepted_config = build_config(accepted.fixture._directory.path());
        release_at(
            &mut accepted.state,
            &policy,
            ReleaseAction::PollGroup("42".into()),
        );
        let mut accepted_qa = MockQa {
            ipa: accepted
                .fixture
                ._directory
                .path()
                .join("accepted-group.ipa"),
        };
        let mut accepted_provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Valid {
                id: "build".into(),
                group_assigned: false,
            })]),
            group_lookups: VecDeque::from([
                Ok(GroupLookup::Missing),
                Ok(GroupLookup::Confirmed("build available to testers".into())),
            ]),
            assignment: Some(WriteOutcome::Accepted("provider accepted group".into())),
            ..ScriptedTestFlight::default()
        };
        assert!(deliver(
            &mut accepted,
            &policy,
            &mut accepted_qa,
            &mut accepted_provider,
            &accepted_config,
            "BradOS Internal",
        )
        .unwrap());
        assert_eq!(accepted_provider.assignment_attempts, 1);
    }

    #[test]
    fn release_delivery_rechecks_main_and_the_frozen_build_before_testflight() {
        let policy = policy();
        let mut run = prepared_run();
        let config = build_config(run.fixture._directory.path());
        let mut qa = MockQa {
            ipa: run.fixture._directory.path().join("release.ipa"),
        };
        let mut provider = ScriptedTestFlight::default();
        run.state.merge_sha = Some(run.state.preview.integration_sha.clone());
        assert!(deliver(
            &mut run,
            &policy,
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("no longer verified"));

        let mut run = prepared_run();
        let config = build_config(run.fixture._directory.path());
        let mut qa = MockQa {
            ipa: run.fixture._directory.path().join("already-delivered.ipa"),
        };
        initialize_release(&mut run.state, &policy, &mut |_value| Ok(())).unwrap();
        let release = run.state.release.as_mut().unwrap();
        release.delivered = true;
        assert!(deliver(
            &mut run,
            &policy,
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap());
        assert!(initialize_release(&mut run.state, &policy, &mut |_value| Ok(())).is_err());

        let mut mismatched = prepared_run();
        let config = build_config(mismatched.fixture._directory.path());
        let mut wrong_mac = WrongReleaseMac {
            ipa: mismatched
                .fixture
                ._directory
                .path()
                .join("wrong-identity.ipa"),
        };
        initialize_release(&mut mismatched.state, &policy, &mut |_value| Ok(())).unwrap();
        assert!(deliver(
            &mut mismatched,
            &policy,
            &mut wrong_mac,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("does not match the frozen promotion identity"));
    }

    #[test]
    fn testflight_lookup_processing_and_poll_failures_hold_the_release() {
        let policy = policy();
        let mut lookup_processing = prepared_run();
        let config = build_config(lookup_processing.fixture._directory.path());
        release_at(
            &mut lookup_processing.state,
            &policy,
            ReleaseAction::Lookup("42".into()),
        );
        let mut qa = MockQa {
            ipa: lookup_processing
                .fixture
                ._directory
                .path()
                .join("lookup-processing.ipa"),
        };
        let mut provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Processing {
                id: "processing".into(),
            })]),
            ..ScriptedTestFlight::default()
        };
        assert!(!deliver(
            &mut lookup_processing,
            &policy,
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap());

        for status in [
            BuildLookup::Absent,
            BuildLookup::Failed {
                id: "failed".into(),
            },
        ] {
            let mut poll = prepared_run();
            let poll_config = build_config(poll.fixture._directory.path());
            release_at(
                &mut poll.state,
                &policy,
                ReleaseAction::PollGroup("42".into()),
            );
            let mut poll_qa = MockQa {
                ipa: poll.fixture._directory.path().join("poll-error.ipa"),
            };
            let mut poll_provider = ScriptedTestFlight {
                lookups: VecDeque::from([Ok(status)]),
                ..ScriptedTestFlight::default()
            };
            assert!(deliver(
                &mut poll,
                &policy,
                &mut poll_qa,
                &mut poll_provider,
                &poll_config,
                "BradOS Internal",
            )
            .is_err());
        }
    }

    #[test]
    fn frozen_build_number_is_reused_and_invalid_upload_observations_are_held() {
        let policy = policy();
        let mut resumed = prepared_run();
        let config = build_config(resumed.fixture._directory.path());
        initialize_release(&mut resumed.state, &policy, &mut |_value| Ok(())).unwrap();
        let release = resumed.state.release.as_mut().unwrap();
        release.build_version = "1.0.0".into();
        release.build_number = Some("43".into());
        let mut qa = MockQa {
            ipa: resumed.fixture._directory.path().join("resumed-build.ipa"),
        };
        let mut provider = ScriptedTestFlight::default();
        assert!(!deliver(
            &mut resumed,
            &policy,
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap());
        assert_eq!(
            resumed
                .state
                .release
                .as_ref()
                .unwrap()
                .build_number
                .as_deref(),
            Some("43")
        );
        assert!(provider.next_number.is_none());

        let mut mismatch = prepared_run();
        let mismatch_config = build_config(mismatch.fixture._directory.path());
        initialize_release(&mut mismatch.state, &policy, &mut |_value| Ok(())).unwrap();
        mismatch.state.release.as_mut().unwrap().effect.sha = "f".repeat(40);
        let mut mismatch_qa = MockQa {
            ipa: mismatch.fixture._directory.path().join("mismatch.ipa"),
        };
        assert!(deliver(
            &mut mismatch,
            &policy,
            &mut mismatch_qa,
            &mut provider,
            &mismatch_config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("not bound to the verified merge SHA"));

        let mut archive_failure = prepared_run();
        let archive_config = build_config(archive_failure.fixture._directory.path());
        initialize_release(&mut archive_failure.state, &policy, &mut |_value| Ok(())).unwrap();
        assert!(deliver(
            &mut archive_failure,
            &policy,
            &mut FailedReleaseMac,
            &mut provider,
            &archive_config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("mock archive failure"));

        let mut uncertain_upload = prepared_run();
        let uncertain_config = build_config(uncertain_upload.fixture._directory.path());
        release_at(
            &mut uncertain_upload.state,
            &policy,
            ReleaseAction::Upload("42".into()),
        );
        uncertain_upload.state.release.as_mut().unwrap().upload = WriteState::Pending {
            operation_id: "upload-pending".into(),
        };
        let mut upload_qa = MockQa {
            ipa: uncertain_upload
                .fixture
                ._directory
                .path()
                .join("pending-upload.ipa"),
        };
        let mut absent = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Absent)]),
            ..ScriptedTestFlight::default()
        };
        assert!(deliver(
            &mut uncertain_upload,
            &policy,
            &mut upload_qa,
            &mut absent,
            &uncertain_config,
            "BradOS Internal",
        )
        .unwrap_err()
        .contains("remains absent"));

        for status in [
            BuildLookup::Valid {
                id: "preexisting".into(),
                group_assigned: false,
            },
            BuildLookup::Failed {
                id: "failed".into(),
            },
        ] {
            let mut preexisting = prepared_run();
            let preexisting_config = build_config(preexisting.fixture._directory.path());
            release_at(
                &mut preexisting.state,
                &policy,
                ReleaseAction::Upload("42".into()),
            );
            let mut preexisting_qa = MockQa {
                ipa: preexisting
                    .fixture
                    ._directory
                    .path()
                    .join("preexisting.ipa"),
            };
            let mut preexisting_provider = ScriptedTestFlight {
                lookups: VecDeque::from([Ok(status)]),
                ..ScriptedTestFlight::default()
            };
            assert!(deliver(
                &mut preexisting,
                &policy,
                &mut preexisting_qa,
                &mut preexisting_provider,
                &preexisting_config,
                "BradOS Internal",
            )
            .unwrap_err()
            .contains("without a local upload operation"));
        }
    }

    #[test]
    fn promotion_pr_adoption_creation_and_uncertain_states_are_idempotent() {
        let fixture = fixture().unwrap();
        let mut github = MockGitHub::new(&fixture);
        let preview = verify_sync(&fixture.root, 17, &mut github).unwrap();
        let mut persist = |_value: &PromotionState| Ok(());

        let mut adopted_state = PromotionState::new(preview.clone());
        github.pr = Some(pull_request(&preview));
        let adopted =
            ensure_promotion_pr(&fixture.root, &mut adopted_state, &mut github, &mut persist)
                .unwrap();
        assert_eq!(adopted.number, 23);
        assert_eq!(adopted_state.pr_create, WriteState::Confirmed);
        assert_eq!(adopted_state.writes.promotion_pr_create, 0);

        github.pr = None;
        github.create_mode = "accepted";
        let mut created_state = PromotionState::new(preview.clone());
        ensure_promotion_pr(&fixture.root, &mut created_state, &mut github, &mut persist).unwrap();
        assert_eq!(created_state.pr_create, WriteState::Confirmed);
        assert_eq!(created_state.writes.promotion_pr_create, 1);

        github.pr = None;
        github.create_mode = "not-sent";
        let mut unsent_state = PromotionState::new(preview.clone());
        assert!(
            ensure_promotion_pr(&fixture.root, &mut unsent_state, &mut github, &mut persist,)
                .is_err()
        );
        assert_eq!(unsent_state.pr_create, WriteState::NotStarted);
        assert_eq!(unsent_state.writes.promotion_pr_create, 0);

        let mut pending_state = PromotionState::new(preview.clone());
        pending_state.pr_create = WriteState::Pending {
            operation_id: "pr-pending".into(),
        };
        github.create_mode = "accepted";
        assert!(
            ensure_promotion_pr(&fixture.root, &mut pending_state, &mut github, &mut persist,)
                .is_err()
        );
        assert_eq!(github.create_attempts, 2);
    }

    #[test]
    fn verified_historical_promotion_pr_does_not_block_a_later_candidate() {
        let fixture = fixture().unwrap();
        let mut github = MockGitHub::new(&fixture);

        git(&fixture.root, &["checkout", "-q", "main"]).unwrap();
        git(
            &fixture.root,
            &[
                "merge",
                "--no-ff",
                "-q",
                "integration",
                "-m",
                "verified previous promotion",
            ],
        )
        .unwrap();
        let prior_merge = git(&fixture.root, &["rev-parse", "HEAD"]).unwrap();
        git(&fixture.root, &["push", "-q", "origin", "main"]).unwrap();

        git(&fixture.root, &["checkout", "-q", "integration"]).unwrap();
        git(
            &fixture.root,
            &[
                "merge",
                "--no-ff",
                "-q",
                "main",
                "-m",
                "verified next main-to-integration sync",
            ],
        )
        .unwrap();
        let sync_sha = git(&fixture.root, &["rev-parse", "HEAD"]).unwrap();
        commit(
            &fixture.root,
            "next-feature.txt",
            "next candidate",
            "next integration candidate",
        )
        .unwrap();
        let current_main = git(&fixture.root, &["rev-parse", "main"]).unwrap();
        git(&fixture.root, &["push", "-q", "origin", "integration"]).unwrap();
        github.sync = SyncPullRequest {
            number: 18,
            state: "closed".into(),
            merged: true,
            head_ref: "main".into(),
            head_sha: current_main.clone(),
            head_repository: "carterbs/brad-os".into(),
            base_ref: "integration".into(),
            base_repository: "carterbs/brad-os".into(),
            merge_sha: sync_sha,
        };
        github.pr = Some(PullRequest {
            number: 12,
            state: "closed".into(),
            merged: true,
            draft: false,
            head_ref: "integration".into(),
            head_sha: fixture.integration_sha.clone(),
            head_repository: "carterbs/brad-os".into(),
            base_ref: "main".into(),
            base_sha: fixture.main_sha.clone(),
            base_repository: "carterbs/brad-os".into(),
            author: "promotion-bot".into(),
            merge_sha: Some(prior_merge),
        });
        github.create_mode = "accepted";

        let preview = verify_sync(&fixture.root, 18, &mut github).unwrap();
        let mut state = PromotionState::new(preview.clone());
        let mut persist = |_value: &PromotionState| Ok(());
        let current =
            ensure_promotion_pr(&fixture.root, &mut state, &mut github, &mut persist).unwrap();
        assert_eq!(current.head_sha, preview.integration_sha);
        assert_eq!(current.base_sha, preview.main_sha);
        assert_eq!(current.number, 23);
        assert_eq!(github.create_attempts, 1);
        assert_eq!(state.pr_create, WriteState::Confirmed);
    }

    #[test]
    fn promotion_pr_reconciliation_rejects_duplicates_stale_heads_and_closed_unmerged_prs() {
        let fixture = fixture().unwrap();
        let mut github = MockGitHub::new(&fixture);
        let preview = verify_sync(&fixture.root, 17, &mut github).unwrap();
        let valid = pull_request(&preview);
        let mut persist = |_value: &PromotionState| Ok(());

        github.pr = Some(valid.clone());
        github.extra_prs = vec![valid.clone()];
        let mut duplicates = PromotionState::new(preview.clone());
        assert!(
            ensure_promotion_pr(&fixture.root, &mut duplicates, &mut github, &mut persist)
                .unwrap_err()
                .contains("multiple")
        );

        github.extra_prs.clear();
        let mut stale = valid.clone();
        stale.head_sha = "f".repeat(40);
        github.pr = Some(stale);
        let mut changed = PromotionState::new(preview.clone());
        assert!(
            ensure_promotion_pr(&fixture.root, &mut changed, &mut github, &mut persist)
                .unwrap_err()
                .contains("changed source refs")
        );

        let mut closed = valid.clone();
        closed.state = "closed".into();
        github.pr = Some(closed.clone());
        let mut closed_state = PromotionState::new(preview.clone());
        assert!(
            ensure_promotion_pr(&fixture.root, &mut closed_state, &mut github, &mut persist)
                .unwrap_err()
                .contains("closed")
        );

        closed_state.promotion_pr = Some(valid);
        assert!(
            ensure_promotion_pr(&fixture.root, &mut closed_state, &mut github, &mut persist,)
                .unwrap_err()
                .contains("closed")
        );
    }

    #[test]
    fn saved_open_pr_is_refreshed_and_inspection_rejects_a_changed_source_head() {
        let (fixture, mut state, mut github) = candidate_run();
        let mut persist_count = 0;
        let existing = ensure_promotion_pr(&fixture.root, &mut state, &mut github, &mut |_value| {
            persist_count += 1;
            Ok(())
        })
        .unwrap();
        assert_eq!(existing.state, "open");
        assert_eq!(persist_count, 1);

        github.set_head(&"f".repeat(40));
        let mut persist = |_value: &PromotionState| Ok(());
        assert!(
            inspect_gates(&fixture.root, &mut state, &mut github, &mut persist)
                .unwrap_err()
                .contains("source refs changed")
        );
    }

    #[test]
    fn failed_pr_creation_and_changed_preview_are_persisted_without_blind_retry() {
        let fixture = fixture().unwrap();
        let mut github = MockGitHub::new(&fixture);
        let preview = verify_sync(&fixture.root, 17, &mut github).unwrap();
        let mut state = PromotionState::new(preview.clone());
        let mut persist = |_value: &PromotionState| Ok(());
        github.create_mode = "bad-head";
        assert!(
            ensure_promotion_pr(&fixture.root, &mut state, &mut github, &mut persist)
                .unwrap_err()
                .contains("did not match")
        );
        assert_eq!(state.writes.promotion_pr_create, 1);
        assert!(matches!(state.pr_create, WriteState::Pending { .. }));

        let mut maybe_state = Some(PromotionState::new(preview));
        commit(
            &fixture.root,
            "preview-refresh.txt",
            "updated integration candidate",
            "integration preview refresh",
        )
        .unwrap();
        git(&fixture.root, &["push", "-q", "origin", "integration"]).unwrap();
        let mut persisted = 0;
        let refreshed = persist_preview(
            &fixture.root,
            17,
            &mut maybe_state,
            &mut github,
            &mut |_value| {
                persisted += 1;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(maybe_state.as_ref().unwrap().preview, refreshed);
        assert_eq!(persisted, 1);
    }

    #[test]
    fn gate_refresh_persists_current_pr_and_merge_reconciles_pending_observations() {
        let (fixture, mut state, mut github) = candidate_run();
        let mut observed = github.pr.clone().unwrap();
        observed.author = "updated-promotion-bot".into();
        github.pr = Some(observed.clone());
        let mut persist_count = 0;
        let evidence = inspect_gates(&fixture.root, &mut state, &mut github, &mut |_value| {
            persist_count += 1;
            Ok(())
        })
        .unwrap();
        assert!(evidence.mergeable);
        assert_eq!(persist_count, 1);
        assert_eq!(state.promotion_pr, Some(observed));

        state.merge = WriteState::Pending {
            operation_id: "unknown merge".into(),
        };
        let mut merged = github.pr.clone().unwrap();
        merged.state = "closed".into();
        merged.merged = true;
        merged.merge_sha = Some(fixture.sync_sha.clone());
        github.pr = Some(merged);
        let mut persist = |_value: &PromotionState| Ok(());
        assert!(
            request_promotion_merge(&fixture.root, &mut state, &mut github, &mut persist)
                .unwrap_err()
                .contains("without resending")
        );
        assert_eq!(github.merge_attempts, 0);
    }

    #[test]
    fn pending_merge_rejects_missing_sha_and_unexpected_main_parents() {
        let (fixture, mut state, mut github) = candidate_run();
        state.merge = WriteState::Pending {
            operation_id: "unknown merge".into(),
        };
        let mut merged = github.pr.clone().unwrap();
        merged.state = "closed".into();
        merged.merged = true;
        github.pr = Some(merged.clone());
        let mut persist = |_value: &PromotionState| Ok(());
        assert!(
            request_promotion_merge(&fixture.root, &mut state, &mut github, &mut persist)
                .unwrap_err()
                .contains("no merge commit SHA")
        );

        git(&fixture.root, &["checkout", "-q", "main"]).unwrap();
        let wrong = commit(
            &fixture.root,
            "wrong-main-parent.txt",
            "single parent commit",
            "unexpected main commit",
        )
        .unwrap();
        git(&fixture.root, &["push", "-q", "origin", "main"]).unwrap();
        merged.merge_sha = Some(wrong.clone());
        github.pr = Some(merged);
        assert!(
            request_promotion_merge(&fixture.root, &mut state, &mut github, &mut persist)
                .unwrap_err()
                .contains("unexpected parents")
        );
    }

    #[test]
    fn release_initialization_rejects_an_unverified_sha_and_reuses_a_saved_build_number() {
        let (fixture, mut candidate, _) = candidate_run();
        assert!(initialize_release(&mut candidate, &policy(), &mut |_value| Ok(())).is_err());
        assert!(fixture.root.is_dir());

        let mut run = prepared_run();
        let policy = policy();
        let config = build_config(run.fixture._directory.path());
        initialize_release(&mut run.state, &policy, &mut |_value| Ok(())).unwrap();
        let release = run.state.release.as_mut().unwrap();
        release.build_version = "1.0.0".into();
        release.build_number = Some("43".into());
        let mut qa = MockQa {
            ipa: run.fixture._directory.path().join("saved-number.ipa"),
        };
        let mut provider = ScriptedTestFlight::default();
        assert!(!deliver(
            &mut run,
            &policy,
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap());
        assert_eq!(
            run.state.release.as_ref().unwrap().build_number.as_deref(),
            Some("43")
        );
        assert_eq!(run.state.release.as_ref().unwrap().build_version, "1.0.0");
    }

    #[test]
    fn accepted_group_assignment_waits_for_provider_readback() {
        let policy = policy();
        let mut run = prepared_run();
        let config = build_config(run.fixture._directory.path());
        release_at(
            &mut run.state,
            &policy,
            ReleaseAction::PollGroup("42".into()),
        );
        let mut qa = MockQa {
            ipa: run.fixture._directory.path().join("delayed-group.ipa"),
        };
        let mut provider = ScriptedTestFlight {
            lookups: VecDeque::from([Ok(BuildLookup::Valid {
                id: "build".into(),
                group_assigned: false,
            })]),
            group_lookups: VecDeque::from([Ok(GroupLookup::Missing), Ok(GroupLookup::Pending)]),
            assignment: Some(WriteOutcome::Accepted("request accepted".into())),
            ..ScriptedTestFlight::default()
        };
        assert!(!deliver(
            &mut run,
            &policy,
            &mut qa,
            &mut provider,
            &config,
            "BradOS Internal",
        )
        .unwrap());
        assert_eq!(provider.assignment_attempts, 1);
        assert!(!run.state.release.as_ref().unwrap().delivered);
    }

    #[test]
    fn candidate_qa_must_be_fresh_and_already_confirmed_merge_can_be_reconciled() {
        let (fixture, mut state, mut github) = candidate_run();
        state.candidate_qa = None;
        let mut persist = |_value: &PromotionState| Ok(());
        assert!(
            request_promotion_merge(&fixture.root, &mut state, &mut github, &mut persist)
                .unwrap_err()
                .contains("Mac simulator QA must pass")
        );
        state.candidate_qa = Some(QaEvidence {
            source_sha: "f".repeat(40),
            base_sha: state.preview.main_sha.clone(),
            report: "stale QA".into(),
            passed: true,
        });
        assert!(
            request_promotion_merge(&fixture.root, &mut state, &mut github, &mut persist)
                .unwrap_err()
                .contains("QA is stale")
        );

        let mut merged = prepared_run();
        let mut provider = MockGitHub::new(&merged.fixture);
        provider.pr = merged.state.promotion_pr.clone();
        merged.state.merge = WriteState::Pending {
            operation_id: "unknown merge".into(),
        };
        assert!(request_promotion_merge(
            &merged.fixture.root,
            &mut merged.state,
            &mut provider,
            &mut persist,
        )
        .unwrap()
        .is_some());
        assert_eq!(provider.merge_attempts, 0);
    }

    #[test]
    fn existing_pr_drift_and_missing_review_evidence_hold_before_qa_or_merge() {
        let (fixture, mut state, mut github) = candidate_run();
        github.set_head(&"f".repeat(40));
        let mut persist = |_value: &PromotionState| Ok(());
        assert!(
            ensure_promotion_pr(&fixture.root, &mut state, &mut github, &mut persist,)
                .unwrap_err()
                .contains("drifted")
        );

        github.set_head(&state.preview.integration_sha.clone());
        github.gate_check = "failure".into();
        assert!(inspect_gates(&fixture.root, &mut state, &mut github, &mut persist,).is_err());
        github.gate_check = "success".into();
        github.review_sha = "e".repeat(40);
        assert!(inspect_gates(&fixture.root, &mut state, &mut github, &mut persist,).is_err());
        let mut no_pr = PromotionState::new(state.preview.clone());
        assert!(
            inspect_gates(&fixture.root, &mut no_pr, &mut github, &mut persist,)
                .unwrap_err()
                .contains("promotion PR first")
        );

        github.protection.required_approvals = 0;
        let mut protected = PromotionState::new(state.preview.clone());
        protected.promotion_pr = Some(state.promotion_pr.clone().unwrap());
        assert!(
            ensure_promotion_pr(&fixture.root, &mut protected, &mut github, &mut persist,)
                .unwrap_err()
                .contains("main protection")
        );
    }

    #[test]
    fn sync_and_qa_evidence_must_remain_bound_to_the_reviewed_source_pair() {
        let fixture = fixture().unwrap();
        let mut github = MockGitHub::new(&fixture);
        let original = github.sync.clone();
        github.sync.base_repository = "attacker/fork".into();
        assert!(verify_sync(&fixture.root, 17, &mut github)
            .unwrap_err()
            .contains("completed main-to-integration sync"));
        github.sync = original.clone();
        github.sync.head_sha = "9".repeat(40);
        assert!(verify_sync(&fixture.root, 17, &mut github)
            .unwrap_err()
            .contains("main changed"));

        let (fixture, mut state, mut github) = candidate_run();
        let mut failed_qa = FailedCandidateQa;
        let mut persist = |_value: &PromotionState| Ok(());
        assert!(run_candidate_qa(
            &fixture.root,
            &mut state,
            &mut github,
            &mut failed_qa,
            &mut persist,
        )
        .unwrap_err()
        .contains("QA failed or source refs changed"));
        assert!(state.candidate_qa.is_none());

        let mut other = state.preview.clone();
        other.repository = "other/project".into();
        assert!(state.refresh_preview(other).is_err());
        assert!(!state.refresh_preview(state.preview.clone()).unwrap());
    }

    #[test]
    fn merge_not_sent_resets_its_checkpoint_and_uncertain_merge_is_never_resent() {
        let (fixture, mut state, mut github) = candidate_run();
        github.merge_mode = "not-sent";
        let mut persist = |_value: &PromotionState| Ok(());
        assert!(
            request_promotion_merge(&fixture.root, &mut state, &mut github, &mut persist,)
                .unwrap_err()
                .contains("was not sent")
        );
        assert_eq!(state.merge, WriteState::NotStarted);
        assert_eq!(state.writes.promotion_merge, 0);

        state.merge = WriteState::Pending {
            operation_id: "merge-outcome-unknown".into(),
        };
        github.merge_mode = "accepted";
        assert!(
            request_promotion_merge(&fixture.root, &mut state, &mut github, &mut persist,)
                .unwrap_err()
                .contains("without resending")
        );
        assert_eq!(github.merge_attempts, 1);
    }
}
