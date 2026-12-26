use dev_cli::factory::{
    async_qa::{
        backlog::Baseline,
        journal,
        pipeline::{Consumer, Next},
        promote::{
            self, Action as PromotionAction, Progress, Pull, PullState, Remote, RemoteWriter,
        },
        Coordinator,
    },
    promotion::MainQaClearance,
    store::Store,
    *,
};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::{Path, PathBuf},
    process::{Command as Process, Output},
};

#[path = "../src/factory/fixtures.rs"]
mod fixtures;

fn git(repo: &Path, args: &[&str]) -> String {
    let out = Process::new("git")
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_AUTHOR_DATE", "2020-01-02T00:00:00Z")
        .env("GIT_COMMITTER_DATE", "2020-01-02T00:00:00Z")
        .current_dir(repo)
        .args(args)
        .output()
        .unwrap();
    assert!(out.status.success(), "Git fixture: {:?}", out.stderr);
    String::from_utf8(out.stdout).unwrap().trim().to_owned()
}

fn commit(repo: &Path, name: &str) -> String {
    fs::write(repo.join(name), name).unwrap();
    git(repo, &["add", "--", name]);
    git(repo, &["commit", "-qm", name]);
    git(repo, &["rev-parse", "HEAD"])
}

struct Lab {
    _dir: tempfile::TempDir,
    repo: PathBuf,
    journal: PathBuf,
    policy: PathBuf,
    state: PathBuf,
    baseline: String,
}

impl Lab {
    fn new(policy_value: &Policy) -> (Self, Store) {
        let dir = tempfile::Builder::new()
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in(Path::new("/tmp").canonicalize().unwrap())
            .unwrap();
        let root = dir.path().canonicalize().unwrap();
        let repo = root.join("repo");
        fs::create_dir(&repo).unwrap();
        git(&repo, &["init", "-qb", "integration"]);
        for (key, value) in [
            ("user.name", "QA Fixture"),
            ("user.email", "fixture@example.invalid"),
            ("core.hooksPath", "/dev/null"),
            ("commit.gpgsign", "false"),
        ] {
            git(&repo, &["config", key, value]);
        }
        let baseline = commit(&repo, "baseline");
        git(&repo, &["branch", "main", &baseline]);
        let (policy, journal, state) = (
            root.join("policy.json"),
            root.join("factory.db"),
            root.join("candidate-qa"),
        );
        fs::DirBuilder::new().mode(0o700).create(&state).unwrap();
        fs::write(&policy, serde_json::to_vec(policy_value).unwrap()).unwrap();
        let store = Store::open(&journal, policy_value.clone()).unwrap();
        let lab = Self {
            _dir: dir,
            repo,
            journal,
            policy,
            state,
            baseline,
        };
        (lab, store)
    }

    fn shadow(&self, baseline: &str, tip: &str, maintenance: &[&str]) -> Output {
        Process::new(env!("CARGO_BIN_EXE_factory-candidate"))
            .arg("shadow")
            .arg(&self.state)
            .arg(&self.repo)
            .arg(&self.journal)
            .arg(&self.policy)
            .args([baseline, tip])
            .args(maintenance)
            .output()
            .unwrap()
    }

    fn status(&self) -> Value {
        let mut status = ok(Process::new(env!("CARGO_BIN_EXE_factory-candidate"))
            .arg("status")
            .arg(&self.state)
            .output()
            .unwrap());
        status
            .as_object_mut()
            .unwrap()
            .remove("oldest_pending_age_seconds");
        status
    }
}

fn ok(output: Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

fn observe(db: &mut Store, command: Command) {
    let snapshot = db.snapshot().unwrap();
    db.apply(&Envelope {
        source: "candidate-test".into(),
        id: snapshot.version.to_string(),
        actor: Actor::Provider,
        expected: Some(snapshot.version),
        at: snapshot.now + 1,
        schema: 1,
        command,
    })
    .unwrap();
}

fn merged(lab: &Lab, db: &mut Store, policy: &Policy, issue: u32) -> String {
    let base = git(&lab.repo, &["rev-parse", "HEAD"]);
    let branch = format!("feature-{issue}");
    git(&lab.repo, &["checkout", "-qb", &branch]);
    let head = commit(&lab.repo, &branch);
    git(&lab.repo, &["checkout", "-q", "integration"]);
    git(&lab.repo, &["merge", "--no-ff", "-qm", &branch, &head]);
    let merge = git(&lab.repo, &["rev-parse", "HEAD"]);

    let mut agreement = fixtures::agree(issue);
    agreement.at = db.snapshot().unwrap().now + 1;
    if let Command::Agree { head, .. } = &mut agreement.command {
        *head = base.clone();
    }
    db.apply(&agreement).unwrap();

    let plan = Plan {
        project: policy.project.clone(),
        ..fixtures::plan()
    };
    let mut code_run = 0;
    for report in [Report::Plan(plan), Report::Submitted] {
        let (_, Effect::Launch { run, .. }) = db.claim().unwrap().unwrap() else {
            panic!("expected a planning or coding assignment");
        };
        code_run = run;
        observe(db, Command::Observe { run, report });
    }
    for result in [
        Receipt::Verified {
            candidate: Some(head.clone()),
        },
        Receipt::Published(head),
        Receipt::PullRequest(issue.to_string()),
        Receipt::Evidence {
            base,
            checks: policy.checks.clone(),
            acceptance: fixtures::intent().criteria,
            protected: true,
            verified_tasks: BTreeMap::from([("a".into(), code_run)]),
        },
        Receipt::Merged(merge.clone()),
    ] {
        let (key, _) = db.claim().unwrap().unwrap();
        observe(db, Command::Receipt { key, result });
    }
    assert_eq!(
        db.snapshot().unwrap().issues[&u64::from(issue)].phase,
        Phase::Merged(merge.clone())
    );
    merge
}

#[test]
fn shadow_reloads_verified_history_without_skipping_unknown_or_queued_features() {
    let policy = fixtures::policy();
    let (lab, mut db) = Lab::new(&policy);
    let baseline = &lab.baseline;

    ok(lab.shadow(baseline, baseline, &[]));
    let initial = lab.status();
    assert_eq!(initial["baseline"], *baseline);
    assert_eq!(initial["observed_tip"], *baseline);
    assert!(initial["candidate"].is_null());
    let maintenance = commit(&lab.repo, "maintenance");
    assert!(!lab.shadow(baseline, &maintenance, &[]).status.success());
    assert_eq!(lab.status(), initial);

    ok(lab.shadow(baseline, &maintenance, &[&maintenance]));
    let waiting = lab.status();
    assert_eq!(waiting["observed_tip"], maintenance);
    assert_eq!(waiting["pending_commits"], 1);
    assert_eq!(waiting["pending_features"], 0);
    assert!(waiting["candidate"].is_null());

    let merges: Vec<_> = (1..=6)
        .map(|id| merged(&lab, &mut db, &policy, id))
        .collect();
    db.verify_replay().unwrap();
    let journal = db.snapshot().unwrap();

    let tip = &merges[5];
    ok(lab.shadow(baseline, tip, &[]));
    let status = lab.status();
    assert_eq!(status["observed_tip"], *tip);
    assert_eq!(status["candidate"]["head"], merges[4]);
    assert_eq!(status["candidate"]["issues"], json!([1, 2, 3, 4, 5]));
    assert_eq!(status["pending_features"], 1);
    assert_eq!(db.snapshot().unwrap(), journal);

    ok(lab.shadow(baseline, tip, &[]));
    assert_eq!(lab.status(), status);
    let next = merged(&lab, &mut db, &policy, 7);
    ok(lab.shadow(baseline, &next, &[]));
    let after = lab.status();
    assert_eq!(after["observed_tip"], next);
    assert_eq!(after["candidate"], status["candidate"]);
    assert_eq!(after["pending_features"], 2);
    assert!(!lab.shadow(&maintenance, &next, &[]).status.success());
    assert_eq!(lab.status(), after);
    assert_eq!(git(&lab.repo, &["rev-parse", "main"]), *baseline);
}

/// Use the local Git repository as the protected remote. PR metadata and
/// check results model the hosted service that is absent in this fixture.
struct RemoteFixture<'a> {
    repository: &'a Path,
    pulls: BTreeMap<String, Pull>,
    green: BTreeSet<String>,
    sends: Vec<PromotionAction>,
    lose_first_publish_reply: bool,
}

impl Remote for RemoteFixture<'_> {
    fn protection(&mut self) -> Result<String, String> {
        Ok("fixture protection".into())
    }

    fn tip(&mut self, branch: &str) -> Result<Option<String>, String> {
        let name = format!("refs/heads/{branch}");
        let refs = git(
            self.repository,
            &["for-each-ref", "--format=%(objectname) %(refname)", &name],
        );
        Ok(refs
            .lines()
            .filter_map(|line| line.split_once(' '))
            .find(|(_, path)| *path == name)
            .map(|(oid, _)| oid.into()))
    }

    fn commit(&mut self, head: &str) -> Result<promote::Commit, String> {
        let result = git(self.repository, &["show", "-s", "--format=%T%n%P", head]);
        let mut lines = result.lines();
        Ok(promote::Commit {
            tree: lines.next().unwrap().into(),
            parents: lines
                .next()
                .unwrap_or_default()
                .split_whitespace()
                .map(str::to_owned)
                .collect(),
        })
    }

    fn contains(&mut self, ancestor: &str, head: &str) -> Result<bool, String> {
        Ok(git(self.repository, &["merge-base", ancestor, head]) == ancestor)
    }

    fn pull(&mut self, branch: &str) -> Result<Option<Pull>, String> {
        Ok(self.pulls.get(branch).cloned())
    }

    fn checks_passed(&mut self, head: &str) -> Result<bool, String> {
        Ok(self.green.contains(head))
    }
}

impl RemoteWriter for RemoteFixture<'_> {
    fn send(&mut self, action: &PromotionAction) -> Result<(), String> {
        self.sends.push(action.clone());
        match action {
            PromotionAction::PublishRef(target) => {
                git(
                    self.repository,
                    &[
                        "update-ref",
                        &format!("refs/heads/{}", target.branch()?),
                        &target.head,
                        &"0".repeat(40),
                    ],
                );
                if std::mem::take(&mut self.lose_first_publish_reply) {
                    return Err("fixture lost publication response".into());
                }
            }
            PromotionAction::OpenPull(target) => {
                let pull = Pull {
                    number: 1,
                    base: self.tip("main")?.unwrap(),
                    head: self.tip(&target.branch()?)?.unwrap(),
                    state: PullState::Open { clean: true },
                };
                assert!(self.pulls.insert(target.branch()?, pull).is_none());
            }
            PromotionAction::AuthorizeMerge { .. } | PromotionAction::MergePull { .. } => {
                panic!("cannot authorize a merge before QA")
            }
        }
        Ok(())
    }
}

fn enroll(lab: &Lab, policy: &Policy) {
    let baseline = MainQaClearance {
        repository: "carterbs/brad-os".into(),
        commit: lab.baseline.clone(),
        tree: git(&lab.repo, &["rev-parse", "main^{tree}"]),
        candidate: lab.baseline.clone(),
        evidence_digest: "a".repeat(64),
    };
    let mut state = Coordinator::new(Baseline {
        head: baseline.candidate.clone(),
        main: baseline.commit.clone(),
        tree: baseline.tree.clone(),
        evidence_digest: baseline.evidence_digest.clone(),
    })
    .unwrap();
    state.enroll(policy, 1, &baseline).unwrap();
    journal::transact(&lab.state, |old: Option<Coordinator>| {
        assert!(old.is_none());
        Ok((state, ()))
    })
    .unwrap();
}

#[test]
fn enrolled_consumer_publishes_one_exact_batch_and_awaits_its_ci_across_restart() {
    let policy = Policy {
        project: "brados-live".into(),
        ..fixtures::policy()
    };
    let (lab, mut db) = Lab::new(&policy);
    let receipts = lab.state.parent().unwrap().join("receipts");
    fs::DirBuilder::new().mode(0o700).create(&receipts).unwrap();
    enroll(&lab, &policy);

    let mut remote = RemoteFixture {
        repository: &lab.repo,
        pulls: BTreeMap::new(),
        green: BTreeSet::new(),
        sends: Vec::new(),
        lose_first_publish_reply: true,
    };
    let now = git(&lab.repo, &["show", "-s", "--format=%ct", "main"])
        .parse::<u64>()
        .unwrap()
        + 1;
    let poll = |remote: &mut RemoteFixture<'_>| {
        Consumer {
            directory: &lab.state,
            repository: &lab.repo,
            database: &lab.journal,
            policy: &policy,
            maintenance: &BTreeSet::new(),
            receipts: &receipts,
        }
        .poll(remote, now)
    };
    assert!(matches!(poll(&mut remote).unwrap(), Next::Collecting));

    let merges: Vec<_> = (1..=6)
        .map(|id| merged(&lab, &mut db, &policy, id))
        .collect();
    db.verify_replay().unwrap();
    let snapshot = db.snapshot().unwrap();
    let err = poll(&mut remote)
        .err()
        .expect("lost publication should require readback");
    assert!(err.contains("promotion outcome uncertain"), "{err}");
    let reopened: Coordinator = journal::read(&lab.state).unwrap().unwrap();
    let pinned = reopened.candidate().unwrap();
    assert_eq!(pinned.head, merges[4]);
    assert_eq!(
        pinned.tree,
        git(
            &lab.repo,
            &["rev-parse", &format!("{}^{{tree}}", merges[4])]
        )
    );
    assert_eq!(
        pinned
            .commits
            .iter()
            .map(|commit| commit.oid.as_str())
            .collect::<Vec<_>>(),
        merges[..5].iter().map(String::as_str).collect::<Vec<_>>()
    );
    assert_eq!(
        pinned
            .obligations()
            .map(|obligation| obligation.issue)
            .collect::<Vec<_>>(),
        [1, 2, 3, 4, 5]
    );

    let [PromotionAction::PublishRef(target)] = remote.sends.as_slice() else {
        panic!("a restart must reconcile one published ref");
    };
    let branch = target.branch().unwrap();
    assert_eq!(
        remote.tip(&branch).unwrap().as_deref(),
        Some(pinned.head.as_str())
    );
    assert!(matches!(
        poll(&mut remote).unwrap(),
        Next::Promotion(Progress::Action(PromotionAction::OpenPull(_)))
    ));
    remote.green.insert(merges[5].clone());
    assert!(matches!(
        poll(&mut remote).unwrap(),
        Next::Promotion(Progress::AwaitChecks)
    ));
    remote.green.insert(pinned.head.clone());
    assert!(matches!(poll(&mut remote).unwrap(), Next::Verify(key) if key == pinned.id()));
    assert!(matches!(poll(&mut remote).unwrap(), Next::Verify(key) if key == pinned.id()));
    assert_eq!(remote.sends.len(), 2);
    assert_eq!(db.snapshot().unwrap(), snapshot);

    let run = journal::transact(&lab.state, |old: Option<Coordinator>| {
        let mut current = old.unwrap();
        let (assigned, run) = current.claim()?;
        assert_eq!(&assigned, pinned);
        Ok((current, run))
    })
    .unwrap();
    let later_merge = merged(&lab, &mut db, &policy, 7);
    assert_ne!(pinned.head, later_merge);
    assert!(matches!(poll(&mut remote).unwrap(), Next::Assigned(active) if active == run));
    let again: Coordinator = journal::read(&lab.state).unwrap().unwrap();
    assert_eq!(again.candidate().unwrap(), pinned);
    assert_eq!(remote.sends.len(), 2);
    assert_eq!(remote.tip("main").unwrap().unwrap(), lab.baseline);
    assert_eq!(fs::read_dir(&receipts).unwrap().count(), 0);
}

const PROTECTED_CHECKS: [&str; 5] = [
    "Factory safety (TLC and Rust)",
    "Validate (typecheck + lint + test + architecture)",
    "Cloud Run tooling contracts",
    "Production Cloud Run container",
    "Credential-free Firestore integration",
];

fn fixture_record(repo: &Path, reference: &str, value: Value) {
    let file = tempfile::NamedTempFile::new_in(repo).unwrap();
    serde_json::to_writer(file.as_file(), &value).unwrap();
    let oid = git(repo, &["hash-object", "-w", file.path().to_str().unwrap()]);
    git(repo, &["update-ref", reference, &oid]);
}

fn fetch_lab_heads(lab: &Lab, bare: &Path) {
    git(
        bare,
        &[
            "fetch",
            "--no-tags",
            lab.repo.to_str().unwrap(),
            "refs/heads/main:refs/heads/main",
            "refs/heads/integration:refs/heads/integration",
        ],
    );
}

#[test]
fn qualification_cli_uses_bare_refs_and_refuses_missing_or_mismatched_authority() {
    let policy = Policy {
        project: "brados-live".into(),
        checks: PROTECTED_CHECKS.into_iter().map(str::to_owned).collect(),
        ..fixtures::policy()
    };
    let (lab, mut db) = Lab::new(&policy);
    let root = lab.state.parent().unwrap();
    let bare = root.join("remote.git");
    let receipts = root.join("receipts");
    for directory in [&bare, &receipts, &root.join("vm")] {
        fs::DirBuilder::new().mode(0o700).create(directory).unwrap();
    }
    git(&bare, &["init", "--bare", "-q", "--initial-branch=main"]);
    fetch_lab_heads(&lab, &bare);
    let qualify = |maintenance: &[&str]| {
        Process::new(env!("CARGO_BIN_EXE_factory-candidate"))
            .arg("qualify")
            .arg(root)
            .args(maintenance)
            .output()
            .unwrap()
    };
    let policy_ref = "refs/factory/qualification/policy";
    let configure = |required_reviews: u32| {
        fixture_record(
            &bare,
            policy_ref,
            json!({"version": 1, "required_reviews": required_reviews, "checks": PROTECTED_CHECKS}),
        );
    };
    let refs = || {
        git(
            &bare,
            &[
                "for-each-ref",
                "--format=%(refname) %(objectname)",
                "refs/heads",
            ],
        )
    };
    let initial_refs = refs();
    assert!(!qualify(&[]).status.success());
    configure(0);
    assert!(!qualify(&[]).status.success());
    configure(1);
    assert!(!qualify(&[]).status.success());
    assert_eq!(refs(), initial_refs);

    enroll(&lab, &policy);
    let wrong_policy = Policy {
        idle: policy.idle + 1,
        ..policy.clone()
    };
    fs::write(&lab.policy, serde_json::to_vec(&wrong_policy).unwrap()).unwrap();
    assert!(!qualify(&[]).status.success());
    fs::write(&lab.policy, serde_json::to_vec(&policy).unwrap()).unwrap();
    let before_unknown = ok(qualify(&[]));
    assert_eq!(before_unknown["mode"], "qualification");
    assert_eq!(before_unknown["state"], "collecting");

    let maintenance = commit(&lab.repo, "maintenance-with-empty-factory-journal");
    let empty = db.snapshot().unwrap();
    assert!(empty.issues.is_empty());
    fetch_lab_heads(&lab, &bare);
    let after_git = refs();
    assert!(!qualify(&[]).status.success());
    assert_eq!(refs(), after_git);
    assert_eq!(empty, db.snapshot().unwrap());
    assert_eq!(ok(qualify(&[&maintenance]))["state"], "collecting");

    let feature = merged(&lab, &mut db, &policy, 1);
    db.verify_replay().unwrap();
    let snapshot = db.snapshot().unwrap();
    fetch_lab_heads(&lab, &bare);
    let untrusted_refs = refs();
    configure(0);
    assert!(!qualify(&[]).status.success());
    assert_eq!(refs(), untrusted_refs);

    configure(1);
    let published = ok(qualify(&[]));
    assert_eq!(published["state"], "published");
    assert_eq!(published["observed_tip"], feature);
    assert_eq!(published["candidate"]["head"], feature);
    assert_eq!(published["candidate"]["commits"], 2);
    assert_eq!(published["candidate"]["issues"], json!([1]));
    let recorded: Coordinator = journal::read(&lab.state).unwrap().unwrap();
    let candidate = recorded.candidate().unwrap();
    let branch = format!("factory/release-{}", candidate.id());
    assert_eq!(
        git(&bare, &["rev-parse", &format!("refs/heads/{branch}")]),
        feature
    );
    assert_eq!(ok(qualify(&[]))["state"], "opened");
    assert_eq!(ok(qualify(&[]))["state"], "checks");
    let ci = |head: &str, reported: &str, passed: &[&str]| {
        fixture_record(
            &bare,
            &format!("refs/factory/qualification/ci/{head}"),
            json!({"commit": reported, "passed": passed}),
        );
    };
    ci(&lab.baseline, &lab.baseline, &PROTECTED_CHECKS);
    assert_eq!(ok(qualify(&[]))["state"], "checks");
    ci(&feature, &lab.baseline, &PROTECTED_CHECKS);
    assert!(!qualify(&[]).status.success());
    ci(&feature, &feature, &PROTECTED_CHECKS[..4]);
    assert_eq!(ok(qualify(&[]))["state"], "checks");
    ci(&feature, &feature, &PROTECTED_CHECKS);
    let verify = ok(qualify(&[]));
    assert_eq!(verify["state"], "verify");
    assert_eq!(verify["candidate"], published["candidate"]);
    assert_eq!(ok(qualify(&[]))["state"], "verify");

    let mut local = promote::Local::open(&bare).unwrap();
    let pull = local.pull(&branch).unwrap().unwrap();
    assert_eq!(pull.state, PullState::Open { clean: false });
    let protection = local.protection().unwrap();
    assert!(local
        .send(&PromotionAction::MergePull {
            target: promote::Target {
                candidate_id: candidate.id(),
                predecessor: lab.baseline.clone(),
                head: candidate.head.clone(),
                tree: candidate.tree.clone(),
            },
            number: pull.number,
            protection,
        })
        .is_err());
    assert_eq!(local.tip("main").unwrap().unwrap(), lab.baseline);
    assert_eq!(git(&lab.repo, &["rev-parse", "main"]), lab.baseline);
    assert_eq!(db.snapshot().unwrap(), snapshot);
    assert_eq!(fs::read_dir(&receipts).unwrap().count(), 0);
}

#[test]
fn protected_cli_accepts_no_override_for_the_operator_deployment() {
    for op in ["run-protected", "requalify-protected"] {
        let output = Process::new(env!("CARGO_BIN_EXE_factory-candidate"))
            .args([op, "/tmp/untrusted-candidate"])
            .output()
            .unwrap();
        assert!(!output.status.success());
        assert!(String::from_utf8_lossy(&output.stderr).contains("usage: factory-candidate"));
    }
}
