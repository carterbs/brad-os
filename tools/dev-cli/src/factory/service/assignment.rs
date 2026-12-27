//! A single contract-based worker assignment. Keep the installed role profile
//! pinned and preserve every deployment-specific restriction. Only exact copies
//! of superseded, repository-owned workflow text are replaced.
use super::*;

#[path = "async_contract.rs"]
mod async_contract;
pub(super) use async_contract::{forward_defects, live_post_merge_qa, post_merge_qa};

const WORKER: &str = include_str!("../../../../../factory/prompts/worker.md");
const INSPECTOR: &str = include_str!("../../../../../factory/prompts/inspector.md");
const ASSIGNMENT: &str = include_str!("../../../../../factory/prompts/assignment.md");

pub(super) fn prepare(s: &Snapshot, run: u64, prompt: &mut Value, instructions: &mut String) {
    let attempt = &s.runs[&run];
    let issue = &s.issues[&attempt.issue];
    let spec = &issue.tasks[&attempt.key].spec;
    if spec.contract.is_none()
        || issue.intent.artifact.is_some()
        || !matches!(spec.kind, Kind::Code | Kind::Check | Kind::Review)
    {
        return;
    }
    let code = spec.kind == Kind::Code;
    let previous = if spec.kind == Kind::Review {
        INSPECTOR
    } else {
        WORKER
    };
    let (role, update) = previous.split_once("## Local factory update").unwrap();
    *instructions = instructions
        .replace(previous.trim(), "")
        .replace(role.trim(), "")
        .replace(update.trim(), "")
        .replace(decisions::GUIDANCE, "")
        .replace("at most 131072 UTF-8 bytes", "under 2048 UTF-8 bytes")
        .replace("Stop after verifying both assigned branch tips. Report submitted to allow the separate integrator to open the PR.", "The host handles PRs.");
    let (common, roles) = ASSIGNMENT.split_once("## Code").unwrap();
    let (writer, reader) = roles.split_once("## Verification").unwrap();
    instructions.push_str("\n\n");
    instructions.push_str(common);
    instructions.push_str(if code { writer } else { reader });

    // Identity and previous-generation feedback come from the journal.
    // result::assignment attaches the immutable internal and external proofs.
    let fields = prompt.as_object_mut().expect("assignment packet");
    for obsolete in [
        "mac_qa",
        "repair",
        "recheck",
        "delivery_target",
        "conflict",
        "publication",
    ] {
        fields.remove(obsolete);
    }
    if !code {
        fields.remove("scope");
    }
    prompt["issue_head"] = json!(issue.head);
    prompt["pr"] = json!(issue.pr);
    prompt["prior_run"] = json!(attempt.parent);
    prompt["feedback"] = json!(attempt.parent.and_then(|n| s.feedback.get(&n)));
    prompt["allowed_paths"] = if code { json!(spec.paths) } else { json!([]) };
    if code {
        prompt["publication"] = json!({
            "task_ref":format!("factory/task-{}-{run}",attempt.issue),
            "issue_ref":format!("factory/issue-{}",attempt.issue),
        });
    }
    if let Some(vm) = prompt["local_vm"].as_str() {
        let guidance = vm.lines()
            .filter(|line| !line.starts_with("Only for Code before first publication,") && !line.starts_with("DOT: WAIT_FOR "))
            .collect::<Vec<_>>().join("\n")
            .replace("For this Code turn use the factory-vm command below for simulator verification.",
                "You decide if this change needs simulator testing. Keep all explicitly required QA. If no UI test applies, explain why in QA-UI with N/A followed by your reason. If required or chosen, follow the factory-vm instructions below. A lease is not a requirement to run a guest.")
            .replace("Report the exact assigned head, tested tree, observations, unrun cases and private evidence references using the Check result schema.",
                "Keep the tested tree, unrun cases and private evidence references in HANDOFF.md. Submit observations with the assigned head and an empty tree.")
            .replace("Report blocked with the run number, git write-tree, completed checks and missing checks.",
                "Record the tree, completed checks and outstanding checks in HANDOFF.md and return continue for private work.")
            .replace("Block with a concrete reproduction if a required observation is missing or a defect is found.",
                "Report a reproducible defect using finding if a direct Code task owns it.");
        prompt["local_vm"] = json!(guidance);
    }
    if let Some(tools) = prompt["local_tools"].as_str() {
        prompt["local_tools"] = json!(tools.replace("If TLC is missing before editing or publishing, return blocked with reason DOT: MISSING_TOOL TLC unpublished.",
            "Preserve private work and identify any missing tooling in the continuation reason."));
    }
}

/// Apply after all packet rewrites and before recording a launch.
pub(super) fn simulator(
    profile: Option<&str>,
    leased: bool,
    registered: bool,
    prompt: &mut Value,
    instructions: &mut String,
) -> bool {
    if profile != Some("code") || !leased {
        return true;
    }
    if !registered {
        return false;
    }
    instructions.push_str(concat!(
        "\nUse the assigned simulator MCP for interactive iPhone QA. For required or chosen iPhone UI testing, stage synthetic-only changes in checkpoint.job/worktree linked to checkpoint.job/source on your assigned branch. ",
        "Call simulator_start. Queueing and building can take several minutes. Keep polling simulator_inspect on that session while simulator_status says starting, even if the first frame is unavailable. Respect checkpoint, revocation, expiry and budget stops immediately. ",
        "Explore on the same guest. Match the screenshot to the current accessibility rows, prefer simulator_tap_id on a unique match and use simulator_tap_at on the latest frame for a visual fallback. Inspect after each action. Use simulator_reset for another clean scenario on that build. ",
        "Call simulator_stop before editing or running final QA. If simulator_start returns an approval rejection, report simulator_start_unavailable as an infrastructure blocker. If MCP is otherwise unavailable, report the blocker. Never substitute CLI exploration. Run any standalone native checks before the final factory-vm journey because each new guest request invalidates prior journey proof. MCP observations cannot replace required screenshots, Core, hosted, Watch or other exact-tree checks."
    ));
    if let Some(vm) = prompt["local_vm"].as_str() {
        prompt["local_vm"] = json!(vm.replace("For this Code turn use the factory-vm command below for simulator verification.", "Use the factory-vm command below only for final verification.").replace("If required or chosen, follow the factory-vm instructions below.", "Use simulator MCP for interactive testing and the factory-vm instructions below only for final verification."));
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::{agree, policy};

    #[test]
    fn leased_code_requires_mcp_and_preserves_final_evidence() {
        let mut packet =
            json!({"local_vm":include_str!("../../../../../factory/prompts/local-vm.md")});
        let original = packet.clone();
        let mut instructions = String::new();
        for (profile, leased, allowed) in [
            ("code", true, false),
            ("read", true, true),
            ("code", false, true),
        ] {
            assert_eq!(
                simulator(Some(profile), leased, false, &mut packet, &mut instructions),
                allowed
            );
            assert_eq!(packet, original);
            assert!(instructions.is_empty());
        }
        assert!(simulator(
            Some("code"),
            true,
            true,
            &mut packet,
            &mut instructions
        ));
        assert!(instructions.contains("simulator_inspect"));
        assert!(instructions.contains("while simulator_status says starting"));
        assert!(instructions.contains("simulator_reset"));
        assert!(instructions.contains("simulator_tap_at"));
        assert!(instructions.contains("checkpoint"));
        assert!(instructions.contains("Never substitute CLI exploration"));
        assert!(instructions.contains("exact-tree checks"));
        let vm = packet["local_vm"].as_str().unwrap();
        assert!(vm.contains("only for final verification"));
        assert!(vm.contains("Journey.swift"));
    }

    #[test]
    fn contracted_code_keeps_qa_discretion_and_checkpoint_after_mcp_registration() {
        let s = state(Kind::Code);
        let mut packet = json!({
            "head": "1".repeat(40),
            "checkpoint": {"job": "/private/job"},
            "local_vm": include_str!("../../../../../factory/prompts/local-vm.md")
        });
        let mut instructions = WORKER.to_owned();
        prepare(&s, 1, &mut packet, &mut instructions);
        let before = packet.clone();
        assert!(simulator(
            Some("code"),
            true,
            true,
            &mut packet,
            &mut instructions
        ));
        let guide = packet["local_vm"].as_str().unwrap();
        assert!(guide.contains("You decide if this change needs simulator testing"));
        assert!(guide.contains("Use simulator MCP for interactive testing"));
        assert!(!guide.contains("If required or chosen, follow the factory-vm instructions"));
        assert!(guide.contains("BradOSTests"));
        assert!(guide.contains("source.txt"));
        assert!(instructions.contains("simulator_tap_id"));
        assert!(instructions.contains("simulator_stop"));
        assert!(instructions.contains("HANDOFF.md"));
        assert_eq!(packet["checkpoint"], before["checkpoint"]);
        assert_eq!(packet["publication"], before["publication"]);
    }

    fn state(kind: Kind) -> Snapshot {
        let mut state = decide(&Snapshot::default(), &agree(4), &policy())
            .unwrap()
            .state;
        let issue = state.issues.get_mut(&4).unwrap();
        let task = issue.tasks.get_mut("plan").unwrap();
        task.spec.kind = kind;
        task.spec.contract = Some(TaskContract {
            inputs: BTreeSet::new(),
            output: if kind == Kind::Code {
                OutputKind::Change
            } else {
                OutputKind::Evidence
            },
            delivery: Destination::Integration,
        });
        task.spec.paths = BTreeSet::from(["src/feature".into()]);
        task.spec.criteria = BTreeSet::from(["works".into()]);
        issue.head = "1".repeat(40);
        issue.pr = Some("14".into());
        state.assigned_sources.insert(1, "1".repeat(40));
        state
    }

    #[test]
    fn code_preserves_live_isolation_and_replaces_procedural_recovery() {
        let mut s = state(Kind::Code);
        let mut run = s.runs[&1].clone();
        run.parent = Some(1);
        s.runs.insert(2, run);
        s.assigned_sources.insert(2, "2".repeat(40));
        s.feedback
            .insert(1, "test failed on the merged base".into());
        let mut p = json!({
            "allowed_paths":["src"],"head":"2".repeat(40),"base":"integration",
            "mac_qa":"old","repair":"Host handles base refresh.","recheck":"old",
            "checkpoint":{"job":"/private/job","prior":[{"run":1}]},
            "local_vm":include_str!("../../../../../factory/prompts/local-vm.md"),
            "watch_qa":"pair separately","journey_preflight":"check selectors",
            "scope":qa_repair::GUIDANCE,"repair_targets":["sibling"],
            "task":{"criteria":["works"]},"external_inputs":[{"run":7}],
            "dependency_outputs":[{"run":3,"proof":"verified"}]
        });
        let (generic, _) = WORKER.split_once("## Local factory update").unwrap();
        let mut instructions = format!(
            "Private network restriction.\n{generic}## Live deployment\nUse git clone --no-local --no-checkout. Never change credentials.\n{}{}{}",
            live_guidance(Role::Worker), checkpoint::INSTRUCTIONS, decisions::GUIDANCE);
        prepare(&s, 2, &mut p, &mut instructions);
        assert_eq!(p["allowed_paths"], json!(["src/feature"]));
        assert_eq!(p["head"], "2".repeat(40));
        assert_eq!(p["issue_head"], "1".repeat(40));
        assert_eq!(p["pr"], "14");
        assert_eq!(p["base"], "integration");
        assert_eq!(p["prior_run"], 1);
        assert_eq!(p["feedback"], "test failed on the merged base");
        assert_eq!(p["publication"]["task_ref"], "factory/task-4-2");
        assert_eq!(p["publication"]["issue_ref"], "factory/issue-4");
        assert_eq!(p["repair_targets"], json!(["sibling"]));
        assert_eq!(p["dependency_outputs"][0]["proof"], "verified");
        assert_eq!(p["external_inputs"][0]["run"], 7);
        assert_eq!(p["checkpoint"]["prior"][0]["run"], 1);
        assert_eq!(p["scope"], qa_repair::GUIDANCE);
        assert_eq!(p["watch_qa"], "pair separately");
        assert_eq!(p["journey_preflight"], "check selectors");
        for key in ["mac_qa", "repair", "recheck"] {
            assert!(p.get(key).is_none());
        }
        let vm = p["local_vm"].as_str().unwrap();
        for keep in [
            "factory-vm",
            "30 minutes",
            "source.txt",
            "BradOSTests",
            "disposable Mac",
        ] {
            assert!(vm.contains(keep), "{keep}");
        }
        assert!(vm.contains("You decide if this change needs simulator testing"));
        assert!(!vm.contains("WAIT_FOR") && !vm.contains("Report blocked"));
        for keep in [
            "Private network restriction",
            "git clone --no-local",
            "Never change credentials",
            "login=false",
            "HANDOFF.md",
            "recovery.patch",
            "continue",
            "finding",
            "QA-Resolution",
            "QA-Log",
            "BRAD_FACTORY_BRANCH",
            "protected integration",
            "current verified issue tip",
            "only to a single-parent candidate",
            "Never force",
        ] {
            assert!(instructions.contains(keep), "{keep}");
        }
        for obsolete in [
            "sole parent",
            "Do not merge integration",
            "WAIT_FOR",
            "DOT: CONTINUE",
            "follow these steps",
        ] {
            assert!(!instructions.contains(obsolete), "{obsolete}");
        }
    }

    #[test]
    fn clean_advance_keeps_the_tested_candidate_in_writer_and_recovery_instructions() {
        use crate::factory::github::tests::sha;
        for repair in [false, true] {
            let mut s = state(Kind::Code);
            let mut p = json!({"task":{"kind":"Code"},"base":"integration"});
            let run = if repair {
                let mut next = s.runs[&1].clone();
                next.parent = Some(1);
                s.runs.insert(2, next);
                s.runs.get_mut(&1).unwrap().phase = RunPhase::Stopped("blocked".into());
                s.feedback.insert(
                    1,
                    format!(
                        "Worker resolution {} {}\n{}",
                        sha('1'),
                        sha('2'),
                        "Re-run every required check on the combined tree."
                    ),
                );
                2
            } else {
                1
            };
            resolution::attach(&s, run, &mut p);
            let mut text = WORKER.to_owned();
            prepare(&s, run, &mut p, &mut text);
            if repair {
                assert_eq!(p["worker_resolution"]["integration"], sha('2'));
                assert_eq!(p["feedback"], s.feedback[&1]);
            }
            assert!(!text.contains("refresh it and verify the new combined tree"));
            assert!(
                text.contains("keep the tested tree, its original parents and passing evidence")
            );
            assert!(text.contains("Do not rebase, merge the newer tip, repeat validation"));
            assert!(text.contains("If a sibling advanced the issue"));
            assert!(text.contains("A changed tree requires renewed verification"));
            assert!(text.contains("GitHub checks mergeability"));
            assert!(text.contains("You decide which additional tests are necessary"));
            assert!(text.contains("Do not create an empty commit"));
            assert!(text.contains("escalate to the foreman"));
        }
    }

    #[test]
    fn next_verifier_receives_previous_finding_only_for_the_assigned_dependency() {
        for kind in [Kind::Check, Kind::Review] {
            let mut s = state(kind);
            let mut writer = s.issues[&4].tasks["plan"].clone();
            writer.spec.kind = Kind::Code;
            writer.spec.key = "a".into();
            writer.status = Status::Satisfied(3);
            s.issues
                .get_mut(&4)
                .unwrap()
                .tasks
                .insert("a".into(), writer);
            let mut prior = s.runs[&1].clone();
            prior.phase = RunPhase::Stopped("Finding".into());
            prior.stopped = Some(1);
            prior.deps.insert("a".into(), 1);
            s.runs.insert(2, prior);
            s.assigned_sources.insert(2, "b".repeat(40));
            s.feedback
                .insert(1, "Finding from plan: previous regression".into());
            let mut current = s.runs[&1].clone();
            current.deps.insert("a".into(), 3);
            current.parent = Some(2);
            s.runs.insert(4, current);
            assert!(result::fresh_verifier(&s, 4));
            assert!(!result::fresh_verifier(&s, 1));
            let mut p = json!({"task":{}});
            result::assignment(&s, 4, &mut p);
            prepare(&s, 4, &mut p, &mut String::new());
            assert_eq!(p["repair_targets"], json!(["a"]));
            assert_eq!(p["finding_format"]["a"]["defect"], "defect");
            assert_eq!(p["finding_format"]["a"]["verified_prior_fix"], "fixed:2");
            assert_eq!(
                p["repair_history"],
                json!({"a":{
                    "previous":2,"findings":[{"review":2,"writer":1,"head":"b".repeat(40),
                        "reason":"previous regression","defect":""}]
                }})
            );
            assert_eq!(p["allowed_paths"], json!([]));
            s.paused.insert(4);
            result::assignment(&s, 4, &mut p);
            assert_eq!(p["repair_history"], json!({}));
        }
    }

    #[test]
    fn read_only_task_has_no_publication_guidance_or_writable_scope() {
        for kind in [Kind::Check, Kind::Review] {
            let mut p = json!({"allowed_paths":["src"],"task":{},"scope":"write","publication":"old",
                "local_vm":include_str!("../../../../../factory/prompts/native-check.md")});
            let profile = if kind == Kind::Check {
                WORKER
            } else {
                INSPECTOR
            };
            let mut instructions = format!(
                "{}\n\n{profile}",
                include_str!("../../../../../factory/prompts/unattended.md")
            );
            prepare(&state(kind), 1, &mut p, &mut instructions);
            assert_eq!(p["allowed_paths"], json!([]));
            assert!(p.get("publication").is_none() && p.get("scope").is_none());
            assert!(instructions.contains("under 2048 UTF-8 bytes"));
            assert!(instructions.contains("read-only"));
            assert!(instructions
                .contains("Never restart verification just to follow a newer integration tip"));
            assert!(instructions.contains("finding"));
            assert!(!instructions.contains("BRAD_FACTORY_BRANCH"));
            assert!(!instructions.contains("in `evidence`"));
            let vm = p["local_vm"].as_str().unwrap();
            assert!(vm.contains("Never edit tracked files") && vm.contains("continue"));
            assert!(!vm.contains("Report blocked"));
            assert!(vm.contains("empty tree"));
            assert!(!vm.contains("Check result schema"));
        }
    }

    #[test]
    fn compatibility_and_non_worker_packets_are_unchanged() {
        let mut old = state(Kind::Code);
        old.issues
            .get_mut(&4)
            .unwrap()
            .tasks
            .get_mut("plan")
            .unwrap()
            .spec
            .contract = None;
        let mut artifact = state(Kind::Check);
        artifact.issues.get_mut(&4).unwrap().intent.artifact = Some(ArtifactFormat::Pdf);
        for s in [
            old,
            artifact,
            state(Kind::Planning),
            state(Kind::Integration),
        ] {
            let original = json!({"mac_qa":"old"});
            let mut p = original.clone();
            let mut instructions = WORKER.to_string();
            prepare(&s, 1, &mut p, &mut instructions);
            assert_eq!(p, original);
            assert_eq!(instructions, WORKER);
        }
    }

    #[test]
    fn tools_retain_runtime_paths_and_never_require_native_screenshots() {
        let mut p = json!({"task":{"paths":["src"]}});
        route_tools(&mut p);
        let mut instructions = WORKER.to_string();
        prepare(&state(Kind::Code), 1, &mut p, &mut instructions);
        pinned::attach(&mut p, true, Kind::Code, || (true, true));
        assert!(p["pinned_tools"]
            .as_str()
            .unwrap()
            .contains("JAVA_TOOL_OPTIONS"));
        assert!(!p["local_tools"]
            .as_str()
            .unwrap()
            .contains("DOT: MISSING_TOOL"));
        assert!(p["verification"]
            .as_str()
            .unwrap()
            .contains("Do not launch the app"));
        assert!(p.get("local_vm").is_none());
        assert!(!instructions.contains("Do not merge integration"));
    }
}
