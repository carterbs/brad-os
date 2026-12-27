use super::*;
use std::os::unix::fs::PermissionsExt;

const ISSUE: u64 = 4;
const PRIOR: u64 = 7;
const CURRENT: u64 = 9;
const TASK: &str = "implement";

fn launch(retry: bool, revision: u64) -> Snapshot {
    let p = live_policy();
    let mut s = state(Kind::Code);
    s.pending.clear();
    let i = s.issues.get_mut(&ISSUE).unwrap();
    i.policy_digest = hash(&p);
    i.head = "a".repeat(40);
    i.revision = revision;
    i.graph = Some("b".repeat(64));
    let mut task = i.tasks.remove(&p.planner.key).unwrap();
    task.spec.key = TASK.into();
    task.last = Some(CURRENT);
    task.status = Status::Assigned(CURRENT);
    i.tasks.insert(TASK.into(), task);

    let mut planner = s.runs.remove(&1).unwrap();
    let mut launch = planner.clone();
    planner.revision = revision - 1;
    planner.session = Some("planner binding".into());
    planner.phase = RunPhase::Stopped("plan".into());
    planner.started = Some(1);
    planner.stopped = Some(2);
    s.runs.insert(1, planner);
    launch.key = TASK.into();
    launch.revision = revision;
    launch.assigned = 8;
    if retry {
        let mut old = launch.clone();
        old.assigned = 3;
        old.started = Some(4);
        old.stopped = Some(5);
        old.phase = RunPhase::Stopped("blocked".into());
        old.session = Some("confirmed stopped worker".into());
        s.runs.insert(PRIOR, old);
        s.assigned_sources.insert(PRIOR, i.head.clone());
        launch.parent = Some(PRIOR);
    }
    s.assigned_sources.insert(CURRENT, i.head.clone());
    s.runs.insert(CURRENT, launch);
    s.now = 8;
    s
}

fn authorize(private: &Path, s: &Snapshot) {
    let dir = private.join("candidate-migrations");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    let i = &s.issues[&ISSUE];
    let key = migration_key(ISSUE, i, &i.tasks[TASK].spec, s.runs[&CURRENT].parent);
    async_qa::journal::transact(&dir, |_: Option<BTreeSet<String>>| {
        Ok((BTreeSet::from([key]), ()))
    })
    .unwrap();
}

#[test]
fn migration_requires_the_exact_operator_record_and_current_assignment() {
    let root = tempfile::tempdir().unwrap();
    let private = root.path().canonicalize().unwrap();
    let s = launch(true, 1);
    let allowed = |v: &Snapshot| migrated(v, CURRENT, &live_policy(), &private);
    assert!(!allowed(&s));
    authorize(&private, &s);
    assert!(allowed(&s));
    assert!(!migrated(&s, 99, &live_policy(), &private));
    let mut changed_policy = live_policy();
    changed_policy.aging += 1;
    assert!(!migrated(&s, CURRENT, &changed_policy, &private));

    let reject = |change: fn(&mut Snapshot)| {
        let mut other = s.clone();
        change(&mut other);
        assert!(!allowed(&other));
    };
    reject(|v| v.project = "demo".into());
    reject(|v| {
        v.paused.insert(ISSUE);
    });
    reject(|v| {
        v.recovering.insert(CURRENT);
    });
    reject(|v| v.issues.get_mut(&ISSUE).unwrap().pr = Some("268".into()));
    reject(|v| v.issues.get_mut(&ISSUE).unwrap().graph = None);
    reject(|v| v.issues.get_mut(&ISSUE).unwrap().digest = "c".repeat(64));
    reject(|v| {
        v.issues
            .get_mut(&ISSUE)
            .unwrap()
            .tasks
            .get_mut(TASK)
            .unwrap()
            .spec
            .objective
            .push_str(" changed")
    });
    reject(|v| {
        v.issues
            .get_mut(&ISSUE)
            .unwrap()
            .tasks
            .get_mut(TASK)
            .unwrap()
            .last = Some(PRIOR)
    });
    reject(|v| {
        v.issues
            .get_mut(&ISSUE)
            .unwrap()
            .tasks
            .get_mut(TASK)
            .unwrap()
            .status = Status::Waiting
    });
    reject(|v| v.runs.get_mut(&CURRENT).unwrap().phase = RunPhase::Running);
    reject(|v| v.runs.get_mut(&CURRENT).unwrap().session = Some("bound".into()));
    reject(|v| v.runs.get_mut(&CURRENT).unwrap().quarantine = Some("uncertain".into()));
    reject(|v| v.runs.get_mut(&CURRENT).unwrap().parent = None);
    reject(|v| {
        v.assigned_sources.insert(CURRENT, "b".repeat(40));
    });
    reject(|v| {
        v.assigned_sources.remove(&PRIOR);
    });
    reject(|v| v.runs.get_mut(&PRIOR).unwrap().stopped = None);
    reject(|v| v.runs.get_mut(&PRIOR).unwrap().issue += 1);
    reject(|v| v.runs.get_mut(&PRIOR).unwrap().revision += 1);
    reject(|v| v.runs.get_mut(&PRIOR).unwrap().session = None);
    reject(|v| v.runs.get_mut(&PRIOR).unwrap().phase = RunPhase::Stopped("Submitted".into()));
    reject(|v| {
        v.attention.insert(PRIOR);
    });
    reject(|v| {
        v.runs.remove(&1);
    });
    reject(|v| v.runs.get_mut(&1).unwrap().phase = RunPhase::Stopped("blocked".into()));
    std::fs::write(private.join("candidate-migrations/qa.json"), b"corrupt").unwrap();
    assert!(!allowed(&s));
}

#[test]
fn first_code_after_recovered_plan_and_revised_retry_require_separate_grants() {
    let root = tempfile::tempdir().unwrap();
    let private = root.path().canonicalize().unwrap();
    let p = live_policy();
    let mut first = launch(false, 1);
    let mut recovered = first.runs[&1].clone();
    first.runs.get_mut(&1).unwrap().phase = RunPhase::Stopped("blocked".into());
    recovered.parent = Some(1);
    recovered.assigned = 3;
    recovered.started = Some(4);
    recovered.stopped = Some(5);
    first.runs.insert(2, recovered);
    authorize(&private, &first);
    assert!(migrated(&first, CURRENT, &p, &private));
    let revised = launch(true, 2);
    assert!(!migrated(&revised, CURRENT, &p, &private));
    authorize(&private, &revised);
    assert!(migrated(&revised, CURRENT, &p, &private));
    assert!(!migrated(&first, CURRENT, &p, &private));
}

#[test]
fn operator_record_never_defers_mandatory_native_checks() {
    let root = tempfile::tempdir().unwrap();
    let private = root.path().canonicalize().unwrap();
    for evidence in [
        "Run BradOSTests",
        "Verify paired Watch",
        "UI required before merge",
    ] {
        let mut s = launch(true, 1);
        s.issues
            .get_mut(&ISSUE)
            .unwrap()
            .tasks
            .get_mut(TASK)
            .unwrap()
            .spec
            .evidence = evidence.into();
        authorize(&private, &s);
        assert!(!migrated(&s, CURRENT, &live_policy(), &private));
    }
}

#[test]
fn dependency_bound_first_launch_waits_for_source_and_consumed_receipts() {
    let root = tempfile::tempdir().unwrap();
    let private = root.path().canonicalize().unwrap();
    let mut s = launch(false, 1);
    let input = ExternalInput {
        issue: 3,
        revision: 1,
        task: "integration".into(),
        output: OutputKind::Integration,
    };
    s.issues
        .get_mut(&ISSUE)
        .unwrap()
        .tasks
        .get_mut(TASK)
        .unwrap()
        .spec
        .contract
        .as_mut()
        .unwrap()
        .inputs
        .insert(input.clone());
    authorize(&private, &s);
    let allowed = |v: &Snapshot| migrated(v, CURRENT, &live_policy(), &private);
    assert!(!allowed(&s));
    let source = "f".repeat(40);
    s.bound_revision.insert(ISSUE, 1);
    s.issues.get_mut(&ISSUE).unwrap().head = source.clone();
    s.assigned_sources.insert(CURRENT, source.clone());
    assert!(!allowed(&s));
    s.consumed_inputs.insert(
        CURRENT,
        vec![ResolvedInput {
            input,
            head: "a".repeat(40),
            run: 5,
            merge: Some(source),
            proof: None,
        }],
    );
    assert!(allowed(&s));
    s.consumed_inputs.get_mut(&CURRENT).unwrap()[0]
        .input
        .revision += 1;
    assert!(!allowed(&s));
}

#[test]
fn cancelled_writer_can_migrate_once_but_a_newer_attempt_fences_it() {
    let root = tempfile::tempdir().unwrap();
    let private = root.path().canonicalize().unwrap();
    let mut s = launch(true, 1);
    s.runs.get_mut(&PRIOR).unwrap().phase = RunPhase::Stopped("Cancelled".into());
    authorize(&private, &s);
    assert!(migrated(&s, CURRENT, &live_policy(), &private));
    s.runs.insert(CURRENT - 1, s.runs[&PRIOR].clone());
    assert!(!migrated(&s, CURRENT, &live_policy(), &private));
}
