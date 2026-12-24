//! Resume a previously authorized verification after a host-confirmed loss
//! of VM time. The PR contains later work. No adoption, write or approval.
use super::*;
#[cfg(test)]
#[path = "verification_tests.rs"]
mod tests;

const MARK: &str = "Resume merged verification ";
const REVIEW: &str = "Your assignment is verification only. The owner already requested verification of a merged change with a later PR head. Keep the approved scope and all prior restrictions. Use your previous private checkpoint and review the actual changes between the recorded source and the merged PR, including later integration changes. Verify the scenario against the specified protected integration tree in a new disposable guest with current checks. Repair the private test harness yourself, check actual screen state, and retain exact observations and logs. Use the read-only guest instructions. Do not edit the product, publish a task branch or commit, open another PR, or claim credit for a different head. If private verification is unfinished, continue with a precise checkpoint. If verification succeeds, report the evidence and outstanding review of the later PR head in the owner handoff. Never report an unmade publication.";

#[derive(Clone, Debug, PartialEq)]
pub(in crate::factory::service) struct Verification {
    head: String,
    integration: String,
    merge: String,
}

// The marker can only reduce authority. A private continuation must retain it.
pub(in crate::factory::service) fn assignment(s: &Snapshot, run: u64) -> Option<Verification> {
    let r = s.runs.get(&run)?;
    let mut n = run;
    loop {
        let prev = s.runs.get(&n)?.parent.filter(|p| *p < n)?;
        let old = s.runs.get(&prev)?;
        if old.issue != r.issue || old.key != r.key || old.revision != r.revision {
            return None;
        }
        if matches!(&old.phase, RunPhase::Stopped(v) if v == "Continue") {
            n = prev;
            continue;
        }
        let header = s.feedback.get(&prev)?.lines().next()?.strip_prefix(MARK)?;
        let (head, rest) = header.split_once(' ')?;
        let (integration, merge) = rest.split_once(' ')?;
        return [head, integration, merge]
            .into_iter()
            .all(github::valid_sha)
            .then(|| Verification {
                head: head.into(),
                integration: integration.into(),
                merge: merge.into(),
            });
    }
}

pub(in crate::factory::service) fn restrict(packet: &mut Value, v: &Verification) {
    packet.as_object_mut().unwrap().remove("publication");
    packet["task"]["paths"] = json!([]);
    packet["allowed_paths"] = json!([]);
    packet["recheck"] =
        json!({"pr_head":v.head,"integration":v.integration,"merge":v.merge,"instructions":REVIEW});
    packet["local_vm"] = json!(
        include_str!("../../../../../../factory/prompts/native-check.md")
            .replace("assigned head", "recheck.integration source")
            .replace(
                "using the Check result schema",
                "using the verification handoff instructions"
            )
    );
}

pub(super) fn choose(
    s: &Snapshot,
    p: &Policy,
    at: u64,
    mut denied: impl FnMut(u64, &str) -> bool,
    mut read: impl FnMut(&str) -> Option<Value>,
) -> Option<Envelope> {
    if !s.recovering.is_empty() {
        return None;
    }
    for (&issue, i) in &s.issues {
        let Some(pr) = i.pr.as_deref() else { continue };
        if i.phase != Phase::Active
            || i.intent.artifact.is_some()
            || !settled(s, issue)
            || !i.tasks.values().all(|t| {
                t.spec.kind == Kind::Code
                    || (t.spec.kind == Kind::Integration && t.status == Status::Waiting)
            })
            || i.tasks
                .values()
                .filter(|t| t.spec.kind == Kind::Code)
                .count()
                != 1
        {
            continue;
        }
        for (key, t) in &i.tasks {
            let (Some(run), Status::Blocked(why)) = (t.last, &t.status) else {
                continue;
            };
            if why != "Codex reported a blocker"
                || t.spec.kind != Kind::Code
                || t.spec.contract.is_none()
                || t.repairs != 0
                || t.retries != 0
                || s.proofs.contains_key(&run)
                || s.assigned_sources.get(&run) != Some(&i.head)
                || s.confirm_blocked(issue, key, run).is_err()
                || s.runs.iter().any(|(n, r)| {
                    r.issue == issue
                        && r.revision == i.revision
                        && r.key == *key
                        && s.feedback.get(n).is_some_and(|f| f.starts_with(MARK))
                })
            {
                continue;
            }
            let Some(parent) = s.runs.get(&run)?.parent.filter(|id| *id < run) else {
                continue;
            };
            let prev = s.runs.get(&parent)?;
            if prev.issue != issue
                || prev.revision != i.revision
                || prev.key != *key
                || !matches!(&prev.phase, RunPhase::Stopped(v) if v=="blocked")
            {
                continue;
            }
            let Some(note) = s.feedback.get(&parent) else {
                continue;
            };
            let mut view = s.clone();
            view.get(issue).ok()?.tasks.get_mut(key)?.status = Status::Waiting;
            if !view.fits_recovery(p, issue, &t.spec) || !denied(run, why) {
                continue;
            }
            let observed = github::tracked::verification(issue, &i.head, pr, run, &mut read)?;
            // Continuation is only for the exact pair named in the original
            // operator instruction. Never select an object from that prose.
            let words = |want: &str| {
                note.split(|c: char| !c.is_ascii_alphanumeric())
                    .any(|v| v == want)
            };
            if !words(&observed.merge) || !words(&observed.pr_head) {
                continue;
            }
            let rationale = format!(
                "{MARK}{} {} {}\n{REVIEW}",
                observed.pr_head, observed.integration, observed.merge
            );
            return Some(Envelope {
                source: "worker-verification".into(),
                id: format!("verify-{run}-{}", s.version),
                at,
                schema: 1,
                actor: Actor::Dot,
                expected: Some(s.version),
                command: Command::RecoverTask {
                    issue,
                    key: key.clone(),
                    run,
                    action: Recovery::Guide {
                        rationale,
                        options: None,
                    },
                },
            });
        }
    }
    None
}

// Accept evidence, never infer publication. A changed PR head still needs
// its independent inclusion review before any change to the delivery ledger.
pub(in crate::factory::service) fn review(
    state: &Snapshot,
    run: u64,
    answer: &Report,
    verify: impl FnOnce(&str, &str) -> bool,
) -> Option<(Report, Option<String>)> {
    let Report::Proven(proof) = answer else {
        return None;
    };
    let v = assignment(state, run)?;
    let Some(tree) = proof
        .tree
        .as_deref()
        .filter(|tree| verify(&v.integration, tree))
    else {
        return Some((Report::Continue("No matching host receipt for the tested integration tree. Preserve the private checkpoint and reverify.".into()),None));
    };
    let observations = serde_json::to_string(&proof.observations).ok()?;
    let note = format!("Verified merged work at {} tree {}. Review the later PR head {} merged as {} against recorded {} before inclusion. Worker observations {}",v.integration,tree,v.head,v.merge,proof.head,observations);
    Some((
        Report::Blocked("Merged verification awaiting inclusion review".into()),
        Some(note),
    ))
}

pub(in crate::factory::service) fn receipt(
    pool: &Path,
    state: &Snapshot,
    run: u64,
    commit: &str,
    tree: &str,
) -> bool {
    match_receipt(
        pool,
        run,
        commit,
        tree,
        |path| github::get(path, Instant::now() + Duration::from_secs(12)),
        || vm::proof::verified(state, run, commit) == Ok(true),
    )
}
fn match_receipt(
    pool: &Path,
    run: u64,
    commit: &str,
    tree: &str,
    read: impl FnOnce(&str) -> Option<Value>,
    verified: impl FnOnce() -> bool,
) -> bool {
    if !pool
        .join("receipts")
        .join(run.to_string())
        .join("latest")
        .is_file()
    {
        return false;
    }
    let Some(value) = read(&format!("repos/{}/git/commits/{commit}", github::BRADOS)) else {
        return false;
    };
    value["sha"] == commit && value["tree"]["sha"] == tree && verified()
}
