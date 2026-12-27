//! Project a host-authorized post-merge QA workflow onto new assignments.
//! The assignment packet describes the gate but cannot authorize it.
use super::*;

#[path = "async_migration.rs"]
mod migration;
use migration::migrated;
#[cfg(test)]
use migration::migration_key;

const CODE: &str = include_str!("../../../../../factory/prompts/async-code.md");
const PLAN: &str = include_str!("../../../../../factory/prompts/async-planner.md");

const SUBMITTED: &str = "`submitted` means every assigned criterion has evidence.";
const NATIVE_CHECKS: &[&str] = &[
    "required before merge: native qa",
    "bradoscore",
    "bradostests",
    "swiftpm",
    "swift test",
    "xctest",
    "xcuitest",
    "xcodebuild",
    "xcode build",
    "build-for-testing",
    "native build",
    "native compil",
    "watchos",
    "watch simulator",
    "paired watch",
    "watch pairing",
    "paired device",
    "physical device",
    "dot: mac_qa",
];
const BEFORE_MERGE: &[&str] = &[
    "pre-merge",
    "premerge",
    "pre merge",
    "before merge",
    "before merging",
    "before integration",
    "before publishing",
    "before publication",
    "before submission",
    "before committing",
    "before commit",
    "prior to merge",
    "prior to publication",
    "prior to integration",
    "before opening the pr",
    "before requesting merge",
    "do not merge until",
    "merge only after",
    "merge requires",
    "publish only after",
    "publish only with",
    "publish after",
    "publication requires",
    "publication only with",
];

fn first_planner(s: &Snapshot, run: u64, policy: &Policy, profile: Option<&str>) -> Option<u64> {
    let r = s.runs.get(&run)?;
    let i = s.issues.get(&r.issue)?;
    let spec = &i.tasks.get(&r.key)?.spec;
    if s.project != "brados-live"
        || policy.project != s.project
        || i.policy_digest != hash(policy)
        || i.intent.artifact.is_some()
        || s.paused.contains(&r.issue)
        || s.recovering.contains(&run)
        || r.parent.is_some()
        || r.quarantine.is_some()
        || r.session.is_some()
        || r.started.is_some()
        || r.stopped.is_some()
        || r.phase != RunPhase::Launching
        || i.revision != r.revision
    {
        return None;
    }
    match (spec.kind, profile) {
        (Kind::Planning, Some("read"))
            if r.key == policy.planner.key
                && i.revision == 0
                && i.phase == Phase::Planning
                && i.graph.is_none() =>
        {
            Some(run)
        }
        (Kind::Code, Some("code"))
            if i.revision == 1
                && i.graph.is_some()
                && i.pr.is_none()
                && post_merge_qa_eligible(s, run, true) =>
        {
            let mut planners = s.runs.range(..run).filter_map(|(&id, candidate)| {
                (candidate.issue == r.issue
                    && candidate.key == policy.planner.key
                    && candidate.revision == 0
                    && candidate.parent.is_none()
                    && candidate.quarantine.is_none()
                    && candidate.session.is_some()
                    && candidate.stopped.is_some()
                    && matches!(&candidate.phase, RunPhase::Stopped(outcome) if outcome == "plan"))
                .then_some(id)
            });
            let planner = planners.next()?;
            planners.next().is_none().then_some(planner)
        }
        _ => None,
    }
}

fn enrolled(
    private: &Path,
    policy: &Policy,
    planner: u64,
    at: u64,
    certified_release: impl FnOnce(&Path) -> bool,
    broker_ready: impl FnOnce() -> bool,
) -> bool {
    let Ok(Some(coordinator)) =
        async_qa::journal::read::<async_qa::Coordinator>(&private.join("candidate-qa"))
    else {
        return false;
    };
    coordinator.consumer_ready(policy, planner, at)
        && certified_release(&private.join("tag-release.json"))
        && broker_ready()
}

/// Both the coordinator and the qualified VM/release installation must be
/// available. Missing operator evidence leaves the previous QA route intact.
pub(in crate::factory::service) fn live_post_merge_qa(
    s: &Snapshot,
    run: u64,
    policy: &Policy,
    profile: Option<&str>,
) -> bool {
    let Ok(at) = now() else { return false };
    let private = Path::new(identity::ROOT).join("private");
    // A reviewed transition changes only the activation boundary for this
    // launch. All consumer, release and VM readiness checks still apply.
    let planner = if profile == Some("code") && migrated(s, run, policy, &private) {
        run
    } else if let Some(id) = first_planner(s, run, policy, profile) {
        id
    } else {
        return false;
    };
    enrolled(
        &private,
        policy,
        planner,
        at,
        |path| promotion::certified_main_enabled(path, github::BRADOS),
        || {
            private
                .join("vm/receipts")
                .symlink_metadata()
                .is_ok_and(|m| m.is_dir())
                && infra::Needs::Vm.restored()
        },
    )
}

/// A busy or unavailable consumer never stalls unrelated coding cycles.
/// Keep the unresolved defect in its durable ledger until mailbox readback.
pub(in crate::factory::service) fn forward_defects(
    db: &mut Store,
    state: &Snapshot,
    policy: &Policy,
) -> Result<(), String> {
    let private = Path::new(identity::ROOT).join("private");
    if !promotion::certified_main_enabled(&private.join("tag-release.json"), github::BRADOS) {
        return Ok(());
    }
    if let Some(qa) =
        async_qa::journal::read::<async_qa::Coordinator>(&private.join("candidate-qa"))?
    {
        if qa.allows_deferred(policy, u64::MAX) {
            qa.submit_proposals(db, state)?;
        }
    }
    Ok(())
}

fn pre_merge_native(requirement: &str) -> bool {
    let text = requirement.to_ascii_lowercase();
    NATIVE_CHECKS.iter().any(|name| text.contains(name))
        || (BEFORE_MERGE.iter().any(|stage| text.contains(stage))
            && (native_requirement(&text)
                || text
                    .split(|c: char| !c.is_ascii_alphanumeric())
                    .any(|word| matches!(word, "qa" | "acceptance" | "screen" | "visual"))))
}

/// The caller supplies the trusted cutover decision for this plan. Historic
/// assignments and exceptional recovery must continue to use their old route.
pub(in crate::factory::service) fn post_merge_qa_eligible(
    s: &Snapshot,
    run: u64,
    enabled: bool,
) -> bool {
    if !enabled || s.project != "brados-live" || s.recovering.contains(&run) {
        return false;
    }
    let Some(r) = s.runs.get(&run) else {
        return false;
    };
    let i = &s.issues[&r.issue];
    let spec = &i.tasks[&r.key].spec;
    i.phase == Phase::Active
        && !s.paused.contains(&r.issue)
        && r.revision == i.revision
        && i.intent.artifact.is_none()
        && spec.kind == Kind::Code
        && matches!(
            spec.contract,
            Some(TaskContract {
                output: OutputKind::Change,
                delivery: Destination::Integration,
                ..
            })
        )
        && !s.recheck_parent(r.parent)
        && !resolution::dedicated_verification(s, run)
        && ![
            &i.intent.outcome,
            &i.intent.constraints,
            &spec.objective,
            &spec.evidence,
        ]
        .into_iter()
        .chain(&i.intent.criteria)
        .chain(&spec.criteria)
        .any(|requirement| pre_merge_native(requirement))
}

pub(in crate::factory::service) fn post_merge_qa(
    s: &Snapshot,
    run: u64,
    defer_code: bool,
    plan_post_merge: bool,
    prompt: &mut Value,
    instructions: &mut String,
) {
    let Some(r) = s.runs.get(&run) else { return };
    let i = &s.issues[&r.issue];
    let kind = i.tasks[&r.key].spec.kind;
    let guidance = match kind {
        Kind::Code if post_merge_qa_eligible(s, run, defer_code) => {
            let fields = prompt.as_object_mut().expect("assignment packet");
            for key in [
                "scope",
                "mac_qa",
                "local_vm",
                "watch_qa",
                "journey_preflight",
            ] {
                fields.remove(key);
            }
            *instructions = instructions.replace(SUBMITTED, "`submitted` means every criterion has a concrete development observation. Report any required independent acceptance observation still pending.");
            CODE
        }
        Kind::Planning
            if plan_post_merge && s.project == "brados-live" && i.intent.artifact.is_none() =>
        {
            PLAN
        }
        _ => return,
    };
    prompt["post_merge_qa"] = json!({"stage":"release_candidate","scope":"routine_interactive_ui"});
    instructions.push_str("\n\n");
    instructions.push_str(guidance);
}

#[cfg(test)]
mod tests {
    mod migration_tests {
        include!("async_migration_tests.rs");
    }
    use super::*;
    use crate::factory::fixtures::{agree, policy};

    fn state(kind: Kind) -> Snapshot {
        let mut s = decide(&Snapshot::default(), &agree(4), &policy())
            .unwrap()
            .state;
        s.project = "brados-live".into();
        let issue = s.issues.get_mut(&4).unwrap();
        issue.phase = if kind == Kind::Planning {
            Phase::Planning
        } else {
            Phase::Active
        };
        let spec = &mut issue.tasks.get_mut("plan").unwrap().spec;
        spec.kind = kind;
        spec.contract = (kind != Kind::Planning)
            .then(|| TaskContract::for_job(kind, &issue.intent, true, BTreeSet::new()));
        spec.criteria = issue.intent.criteria.clone();
        s
    }

    fn live_policy() -> Policy {
        let mut p = policy();
        p.project = "brados-live".into();
        p
    }

    #[test]
    fn launch_lineage_uses_the_exact_fresh_plan_for_the_issue() {
        let p = live_policy();
        let mut s = decide(&Snapshot::default(), &agree(4), &p).unwrap().state;
        assert_eq!(first_planner(&s, 1, &p, Some("read")), Some(1));
        assert_eq!(first_planner(&s, 1, &p, Some("code")), None);
        assert!(!live_post_merge_qa(&s, 1, &p, Some("code")));
        assert_eq!(first_planner(&s, 1, &p, None), None);
        let mut changed = p.clone();
        changed.aging += 1;
        assert_eq!(first_planner(&s, 1, &changed, Some("read")), None);

        let mut code = s.runs[&1].clone();
        code.key = "implement".into();
        code.revision = 1;
        let mut planner = s.runs[&1].clone();
        planner.phase = RunPhase::Stopped("plan".into());
        planner.stopped = Some(1);
        planner.session = Some("verified host binding".into());
        let issue = s.issues.get_mut(&4).unwrap();
        issue.phase = Phase::Active;
        issue.revision = 1;
        issue.graph = Some("verified plan digest".into());
        let mut task = issue.tasks.remove(&p.planner.key).unwrap();
        task.spec.key = code.key.clone();
        task.spec.kind = Kind::Code;
        task.spec.contract = Some(TaskContract::for_job(
            Kind::Code,
            &issue.intent,
            true,
            BTreeSet::new(),
        ));
        issue.tasks.insert(code.key.clone(), task);

        s.runs.insert(10, code.clone());
        assert_eq!(first_planner(&s, 10, &p, Some("code")), None);
        s.runs.insert(1, planner.clone());
        assert_eq!(first_planner(&s, 10, &p, Some("code")), Some(1));
        assert_eq!(first_planner(&s, 10, &p, Some("read")), None);

        s.runs.insert(2, planner.clone());
        assert_eq!(first_planner(&s, 10, &p, Some("code")), None);
        s.runs.remove(&2);
        planner.parent = Some(2);
        s.runs.insert(1, planner.clone());
        assert_eq!(first_planner(&s, 10, &p, Some("code")), None);
        planner.parent = None;
        s.runs.insert(1, planner);
        code.parent = Some(9);
        s.runs.insert(10, code.clone());
        assert_eq!(first_planner(&s, 10, &p, Some("code")), None);
        code.parent = None;
        code.session = Some("resumed binding".into());
        s.runs.insert(10, code.clone());
        assert_eq!(first_planner(&s, 10, &p, Some("code")), None);
        code.session = None;
        s.runs.insert(10, code);
        s.issues.get_mut(&4).unwrap().pr = Some("7".into());
        assert_eq!(first_planner(&s, 10, &p, Some("code")), None);
    }

    #[test]
    fn operator_journal_certified_release_and_readiness_are_jointly_required() {
        use async_qa::{backlog::Baseline, journal, Coordinator};
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::tempdir().unwrap();
        let private = root.path().canonicalize().unwrap();
        let directory = private.join("candidate-qa");
        let p = live_policy();
        const POLL_TIME: u64 = 1000;
        assert!(!enrolled(
            &private,
            &p,
            7,
            POLL_TIME,
            |_| unreachable!(),
            || unreachable!()
        ));
        std::fs::create_dir(&directory).unwrap();
        std::fs::set_permissions(&directory, std::fs::Permissions::from_mode(0o700)).unwrap();
        assert!(!enrolled(
            &private,
            &p,
            7,
            POLL_TIME,
            |_| unreachable!(),
            || unreachable!()
        ));
        let baseline = Baseline {
            head: "a".repeat(40),
            main: "b".repeat(40),
            tree: "c".repeat(40),
            evidence_digest: "d".repeat(64),
        };
        let clearance = promotion::MainQaClearance {
            repository: github::BRADOS.into(),
            commit: baseline.main.clone(),
            candidate: baseline.head.clone(),
            tree: baseline.tree.clone(),
            evidence_digest: baseline.evidence_digest.clone(),
        };
        journal::transact::<Coordinator, _>(&directory, |_| Ok((Coordinator::new(baseline)?, ())))
            .unwrap();
        assert!(!enrolled(
            &private,
            &p,
            7,
            POLL_TIME,
            |_| unreachable!(),
            || unreachable!()
        ));
        journal::transact::<Coordinator, _>(&directory, |state| {
            let mut coordinator = state.unwrap();
            coordinator.enroll(&p, 7, &clearance)?;
            Ok((coordinator, ()))
        })
        .unwrap();
        assert!(!enrolled(
            &private,
            &p,
            7,
            POLL_TIME,
            |_| unreachable!(),
            || unreachable!()
        ));
        journal::transact::<Coordinator, _>(&directory, |state| {
            let mut coordinator = state.unwrap();
            coordinator.record_poll(&p, POLL_TIME)?;
            Ok((coordinator, ()))
        })
        .unwrap();
        for at in [POLL_TIME - 1, POLL_TIME + 120] {
            assert!(!enrolled(
                &private,
                &p,
                7,
                at,
                |_| unreachable!(),
                || unreachable!()
            ));
        }
        assert!(!enrolled(
            &private,
            &p,
            6,
            POLL_TIME,
            |_| unreachable!(),
            || unreachable!()
        ));
        assert!(enrolled(
            &private,
            &p,
            7,
            POLL_TIME + 119,
            |_| true,
            || true
        ));
        let mut changed = p.clone();
        changed.aging += 1;
        assert!(!enrolled(
            &private,
            &changed,
            7,
            POLL_TIME,
            |_| unreachable!(),
            || unreachable!()
        ));
        assert!(!enrolled(
            &private,
            &p,
            7,
            POLL_TIME,
            |_| false,
            || unreachable!()
        ));
        assert!(!enrolled(&private, &p, 7, POLL_TIME, |_| true, || false));
        assert!(enrolled(
            &private,
            &p,
            7,
            POLL_TIME,
            |release| {
                assert_eq!(release, private.join("tag-release.json"));
                true
            },
            || true
        ));
        std::fs::write(directory.join("qa.json"), b"corrupt").unwrap();
        assert!(!enrolled(
            &private,
            &p,
            7,
            POLL_TIME,
            |_| unreachable!(),
            || unreachable!()
        ));
    }

    #[test]
    fn only_host_selected_code_with_integration_contract_is_eligible() {
        let mut s = state(Kind::Code);
        assert!(post_merge_qa_eligible(&s, 1, true));
        assert!(!post_merge_qa_eligible(&s, 1, false));
        assert!(!post_merge_qa_eligible(&s, 99, true));
        for kind in [Kind::Planning, Kind::Check, Kind::Review, Kind::Integration] {
            assert!(!post_merge_qa_eligible(&state(kind), 1, true));
        }
        s.recovering.insert(1);
        assert!(!post_merge_qa_eligible(&s, 1, true));
        s.recovering.clear();
        s.paused.insert(4);
        assert!(!post_merge_qa_eligible(&s, 1, true));
        s.paused.clear();
        let issue = s.issues.get_mut(&4).unwrap();
        issue.phase = Phase::Candidate;
        assert!(!post_merge_qa_eligible(&s, 1, true));
        let issue = s.issues.get_mut(&4).unwrap();
        issue.phase = Phase::Active;
        issue.intent.artifact = Some(ArtifactFormat::Pdf);
        assert!(!post_merge_qa_eligible(&s, 1, true));
        let issue = s.issues.get_mut(&4).unwrap();
        issue.intent.artifact = None;
        issue
            .tasks
            .get_mut("plan")
            .unwrap()
            .spec
            .contract
            .as_mut()
            .unwrap()
            .delivery = Destination::Verified;
        assert!(!post_merge_qa_eligible(&s, 1, true));
        let issue = s.issues.get_mut(&4).unwrap();
        issue.tasks.get_mut("plan").unwrap().spec.contract = None;
        assert!(!post_merge_qa_eligible(&s, 1, true));
        s.project = "demo".into();
        assert!(!post_merge_qa_eligible(&s, 1, true));
    }

    #[test]
    fn approved_native_requirements_remain_before_merge() {
        for requirement in [
            "Required before merge: native QA",
            "Require a screenshot before merging the PR",
            "Pre-merge simulator verification is required",
            "Complete the acceptance review before committing",
            "Pre-merge QA is required",
            "Do not merge until you capture the workout screenshot",
            "Publish only with passing QA evidence from the simulator",
            "Before publication run the UI journey",
            "Run BradOSTests for the changed view model",
            "Run the native build using the pinned offline kit",
            "Verify native compilation before publication",
            "Run build-for-testing on the test bundle",
            "Run swift test",
            "Keep the XCTest target green",
            "Exercise paired Watch behavior",
            "Use the physical device required by this issue",
        ] {
            let mut s = state(Kind::Code);
            s.issues
                .get_mut(&4)
                .unwrap()
                .tasks
                .get_mut("plan")
                .unwrap()
                .spec
                .evidence = requirement.into();
            assert!(!post_merge_qa_eligible(&s, 1, true), "{requirement}");
        }
        for requirement in [
            "Verify the new workout history screen",
            "Exercise search in the simulator on the release candidate",
            "Keep signed delivery approvals in place",
        ] {
            let mut s = state(Kind::Code);
            s.issues.get_mut(&4).unwrap().intent.constraints = requirement.into();
            assert!(post_merge_qa_eligible(&s, 1, true), "{requirement}");
        }
        let mut s = state(Kind::Code);
        s.issues.get_mut(&4).unwrap().intent.criteria =
            BTreeSet::from(["Before merge run SwiftPM tests".into()]);
        assert!(!post_merge_qa_eligible(&s, 1, true));
    }

    #[test]
    fn code_packet_changes_only_gated_guidance() {
        let s = state(Kind::Code);
        let mut p = json!({"task":{"criteria":["inclusive"],"review":"privacy"},"checkpoint":{"job":"/test"},"publication":{"task_ref":"factory/task-4-1"},"head":"abc","scope":"native repair grant","mac_qa":"old handoff","local_vm":"lease"});
        let mut text = include_str!("../../../../../factory/prompts/assignment.md").to_string();
        let original = p.clone();
        let original_text = text.clone();
        post_merge_qa(&s, 1, false, true, &mut p, &mut text);
        assert_eq!(p, original);
        assert_eq!(text, original_text);
        post_merge_qa(&s, 1, true, true, &mut p, &mut text);
        assert_eq!(p["post_merge_qa"]["stage"], "release_candidate");
        for key in ["task", "head", "checkpoint", "publication"] {
            assert_eq!(p[key], original[key]);
        }
        for key in ["scope", "mac_qa", "local_vm"] {
            assert!(p.get(key).is_none());
        }
        for requirement in [
            "protected CI",
            "npm run validate",
            "QA-Tree",
            "QA-Tests",
            "QA-Review",
            "QA-UI",
            "observations",
            "within allowed_paths",
            "write to a protected branch",
        ] {
            assert!(
                text.to_lowercase().contains(&requirement.to_lowercase()),
                "{requirement}"
            );
        }
        assert!(!text.contains("submitted` means every assigned criterion has evidence"));
        assert!(text.contains("QA-UI: Deferred to independent candidate QA"));
        assert!(text.contains("If no simulator MCP is assigned"));
        assert!(text.contains("simulator_start_unavailable"));
        assert!(text.contains("independent acceptance evidence"));
        assert!(!text.contains("Required before merge: native QA"));
    }

    #[test]
    fn planning_packet_preserves_schema_and_names_exact_opt_out() {
        let mut s = state(Kind::Planning);
        let mut p = json!({"intent":s.issues[&4].intent,"available_inputs":[],"task":{}});
        let original = p.clone();
        let mut text = String::from("Prior planner guidance.");
        post_merge_qa(&s, 1, false, false, &mut p, &mut text);
        assert_eq!(p, original);
        s.issues.get_mut(&4).unwrap().intent.artifact = Some(ArtifactFormat::Pdf);
        post_merge_qa(&s, 1, false, true, &mut p, &mut text);
        assert_eq!(p, original);
        s.issues.get_mut(&4).unwrap().intent.artifact = None;
        post_merge_qa(&s, 1, false, true, &mut p, &mut text);
        assert_eq!(p["post_merge_qa"]["stage"], "release_candidate");
        assert_eq!(p["intent"], original["intent"]);
        assert_eq!(p["available_inputs"], original["available_inputs"]);
        assert!(text.contains("Required before merge: native QA"));
        assert!(text.contains("Prior planner guidance."));
        assert!(text.contains("exact agreement criteria"));
        assert!(!text.contains("QA-UI: Deferred"));
    }
}
