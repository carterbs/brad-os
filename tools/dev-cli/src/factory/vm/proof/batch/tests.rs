use super::*;
use crate::factory::{
    async_qa::evidence::product_scope,
    vm::batch::{Scenario, ScenarioReply},
};

fn fixtures() -> (BatchPlan, BatchReply) {
    let mut plan = BatchPlan {
        brados_core: false,
        scenarios: Vec::new(),
    };
    let mut reply = BatchReply {
        scenarios: Vec::new(),
    };
    let failure = product_scope(22, "history opens");
    for (issue, scope) in [(11, None), (22, Some(failure.as_str())), (33, None)] {
        let (swift, data) = super::super::tests::scripted_phone_fixture(scope);
        let mut evidence: Evidence = serde_json::from_slice(&data).unwrap();
        if issue == 33 {
            evidence.passed = false;
            evidence.log = "journey result Err(simulator setup interrupted)".into();
            evidence.captures = [0, 0];
            evidence.images.clear();
            evidence.bundles.clear();
        }
        plan.scenarios.push(Scenario {
            issue,
            selectors: vec!["HistoryTests/testOpensHistory".into()],
            swift: String::from_utf8(swift).unwrap(),
        });
        reply.scenarios.push(ScenarioReply { issue, evidence });
    }
    (plan, reply)
}

struct Repo {
    directory: tempfile::TempDir,
    commit: String,
    tree: String,
    archive: Vec<u8>,
}

impl Repo {
    fn fixture() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let git = |args: &[&str]| {
            bounded_git(
                directory.path(),
                args,
                0,
                Instant::now() + Duration::from_secs(3),
                MAX_SOURCE as u64,
            )
            .unwrap()
        };
        git(&["init", "--template="]);
        for path in &archive_args("", true)[5..] {
            let file = directory.path().join(path);
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            fs::write(file, "fixture").unwrap();
        }
        git(&["add", "."]);
        git(&[
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "commit",
            "-m",
            "fixture",
        ]);
        let text = |args: &[&str]| String::from_utf8(git(args)).unwrap().trim().to_owned();
        let commit = text(&["rev-parse", "HEAD"]);
        let tree = text(&["write-tree"]);
        let archive = git(&archive_args(&tree, true));
        Self {
            directory,
            commit,
            tree,
            archive,
        }
    }

    fn remote(&self) -> &str {
        self.directory.path().to_str().unwrap()
    }
}

#[test]
fn exact_batch_readback_partitions_pass_defect_and_infrastructure() {
    let root = tempfile::tempdir().unwrap();
    let repo = Repo::fixture();
    let run = supervisor::candidate::broker_id(1).unwrap();
    fs::create_dir_all(path(root.path(), run)).unwrap();
    let (plan, reply) = fixtures();
    let read = |session: &str, tree: &str| {
        candidate_batch(root.path(), run, session, &repo.commit, tree, repo.remote())
    };
    let record = |archive: &[u8], plan: &BatchPlan, reply: &BatchReply| {
        record_batch(root.path(), run, "worker", &repo.tree, archive, plan, reply)
    };
    assert!(read("worker", &repo.tree).unwrap().is_none());
    record(&repo.archive, &plan, &reply).unwrap();
    let sealed = read("worker", &repo.tree).unwrap().unwrap();
    assert_eq!(sealed.manifest_digest, plan.digest());
    assert_eq!(sealed.cases.len(), 3);
    let result = |issue, position: usize| {
        sealed.cases[&issue]
            .digests
            .contains(&hex(reply.scenarios[position].evidence.log.as_bytes()))
    };
    assert!(result(11, 0) && !result(11, 1));
    assert!(result(22, 1) && !result(22, 0));
    assert!(sealed.cases[&11].product_failures.is_empty());
    assert_eq!(
        sealed.cases[&22].product_failures,
        BTreeSet::from([product_scope(22, "history opens")])
    );
    assert_eq!(sealed.cases[&33], CandidateArtifacts::default());
    assert!(read("replacement", &repo.tree).is_err());
    assert!(read("worker", &"d".repeat(40)).is_err());
    assert!(read("", &repo.tree).is_err());

    record(b"wrong source bytes", &plan, &reply).unwrap();
    assert!(read("worker", &repo.tree).is_err());
    begin(root.path(), run).unwrap();
    let (_, mut changed) = fixtures();
    changed.scenarios.swap(0, 1);
    assert!(record(&repo.archive, &plan, &changed).is_err());
    changed.scenarios.swap(0, 1);
    changed.scenarios.pop();
    assert!(record(&repo.archive, &plan, &changed).is_err());
    assert!(read("worker", &repo.tree).unwrap().is_none());
}

#[test]
fn incomplete_individual_bundle_cannot_lend_evidence_to_other_scenarios() {
    let (plan, mut reply) = fixtures();
    let swift = &plan.scenarios[0].swift;
    let evidence = &mut reply.scenarios[0].evidence;
    assert!(!case_artifacts(swift, evidence).unwrap().digests.is_empty());
    evidence.core = Some("unverified core logs".into());
    assert_eq!(
        case_artifacts(swift, evidence).unwrap(),
        CandidateArtifacts::default()
    );
    evidence.core = None;
    evidence.images.clear();
    assert_eq!(
        case_artifacts(swift, evidence).unwrap(),
        CandidateArtifacts::default()
    );
}

#[test]
fn required_core_is_one_shared_exact_archive_gate() {
    let root = tempfile::tempdir().unwrap();
    let repo = Repo::fixture();
    let run = supervisor::candidate::broker_id(1).unwrap();
    fs::create_dir_all(path(root.path(), run)).unwrap();
    let (mut plan, mut reply) = fixtures();
    plan.brados_core = true;
    let record = |reply: &BatchReply| {
        record_batch(
            root.path(),
            run,
            "worker",
            &repo.tree,
            &repo.archive,
            &plan,
            reply,
        )
    };
    assert!(record(&reply).is_err());
    reply.scenarios[0].evidence.core =
        Some("✔ Test run with 1 test in 1 suite passed after 0.1 seconds.".into());
    record(&reply).unwrap();
    let proof = candidate_batch(
        root.path(),
        run,
        "worker",
        &repo.commit,
        &repo.tree,
        repo.remote(),
    )
    .unwrap()
    .unwrap();
    assert!(!proof.cases[&11].digests.is_empty());
    assert!(!proof.cases[&22].product_failures.is_empty());
    assert!(proof.cases[&33].digests.is_empty());
}
