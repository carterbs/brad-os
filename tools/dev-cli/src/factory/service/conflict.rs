//! A proposal has no authority to update the issue. Only the host can
//! publish it after checking the exact approved task and both histories.
use super::*;
use crate::factory::reconcile::Resolution;
const PREFIX: &str = "Conflict proposal v1\n";

// Both a dirty PR gate and a stopped worker's recovery must use the
// same durable marker. The reconciler independently rechecks both refs.
pub(in crate::factory) fn feedback(x: &Resolution) -> String {
    format!(
        "{PREFIX}{}",
        serde_json::to_string(x).expect("serializable conflict target")
    )
}

// A recovery reader owns only the assessment. It cannot be the writer whose
// ref or unpublished work is being examined, even on a second assessment.
pub(in crate::factory) fn assessed(s: &Snapshot, r: &Run) -> Option<u64> {
    if !continuation::reviewing(s, r) {
        return None;
    }
    let n = continuation::original(s, r)?;
    ancestor(s, r, n).then_some(n)
}

pub(in crate::factory) fn target(s: &Snapshot, r: &Run) -> Option<Resolution> {
    let v = s.feedback.get(&r.parent?)?.strip_prefix(PREFIX)?;
    let x: Resolution = serde_json::from_str(v).ok()?;
    (github::valid_sha(&x.tip)
        && github::valid_sha(&x.base)
        && x.tip != x.base
        && x.verification_method
            .as_ref()
            .is_none_or(|v| !v.trim().is_empty() && v.len() <= 2048))
    .then_some(x)
}

pub(super) const LOST: &str = "Factory simulator lease lost before publication";

// Only retry a previously bound proposal when the host confirmed the
// interruption and the task is still waiting on that exact attempt.
// The caller checks absence of the stopped task ref and current ownership.
pub(in crate::factory) fn interrupted(s: &Snapshot, i: &Issue, r: &Run) -> Option<Resolution> {
    if !matches!(&i.tasks.get(&r.key)?.status, Status::Blocked(cause)
        if cause==LOST || cause==observe::LOST_ANSWER)
    {
        return None;
    }
    target(s, r)
}

// Only the host can see that a bound live turn no longer has a broker.
// A failed app test, old base or worker claim alone cannot authorize a retry.
pub(super) fn lost_report(q: &str, base: &str, has_lease: bool) -> bool {
    if has_lease {
        return false;
    }
    // An assignment launched before the upgrade has no structured loss
    // signal. Require both the transport symptom and explicit nonpublication.
    let lower = q.to_ascii_lowercase();
    let disconnected = lower.contains("vm")
        && lower.contains("connection refused")
        && lower.contains("no ref was pushed")
        && ![
            "safety",
            "permission",
            "owner",
            "uncertain",
            "failed",
            "hold",
            "out of scope",
        ]
        .iter()
        .any(|m| lower.contains(m));
    q == format!("VM_LOST {base}")
        || notes(q, "VM_LOST ", base).is_some()
        || (!q.starts_with("VM_LOST") && disconnected)
}

#[test]
fn lease_loss_requires_host_confirmation_and_the_assigned_base() {
    let base = "a".repeat(40);
    let q = format!("VM_LOST {base}");
    assert!(lost_report(&q, &base, false));
    assert!(lost_report(
        &format!("{q} NOTES check dismissal"),
        &base,
        false
    ));
    assert!(!lost_report(&q, &base, true));
    assert!(!lost_report(&q, &"b".repeat(40), false));
    let observed = "The assigned VM became unavailable: a fresh run returned an empty reply, and the next returned connection refused. The combined candidate is preserved; npm run validate and all 480 BradOSCore tests passed, but required exact-tree simulator and hosted BradOSTests evidence is incomplete. No ref was pushed. A fresh VM lease is needed to finish QA before publication.";
    assert!(lost_report(observed, &base, false));
    assert!(!lost_report(observed, &base, true));
    assert!(!lost_report(
        &format!("{observed} Tests failed"),
        &base,
        false
    ));
    assert!(!lost_report("VM connection refused", &base, false));
    for bad in [
        "VM unavailable",
        "VM_LOST",
        "permission denied",
        "tests failed",
        "Provider safety flag",
    ] {
        assert!(!lost_report(bad, &base, false));
    }
}

// Prior text is untrusted context. It never enters the target, publication
// request or evidence. A new worker still verifies the entire combined tree.
fn notes<'a>(question: &'a str, prefix: &str, base: &str) -> Option<&'a str> {
    let note = question
        .strip_prefix(prefix)?
        .strip_prefix(base)?
        .strip_prefix(" NOTES ")?;
    (!note.trim().is_empty() && note.len() <= 2048 && !note.chars().any(char::is_control))
        .then_some(note)
}

fn previous_observations(
    s: &Snapshot,
    r: &Run,
    x: &Resolution,
    question: impl FnOnce(u64) -> Option<String>,
) -> Option<String> {
    let n = r.parent.filter(|n| ancestor(s, r, *n))?;
    let old = target(s, &s.runs[&n])?;
    if old.tip != x.tip || old.prior != x.prior {
        return None;
    }
    let prefix = if old.base == x.base {
        "VM_LOST "
    } else {
        "INTEGRATION_MOVED "
    };
    notes(&question(n)?, prefix, &old.base).map(str::to_owned)
}

pub(in crate::factory) fn configure(
    s: &Snapshot,
    r: &Run,
    prompt: &mut Value,
    x: &Resolution,
    question: impl FnOnce(u64) -> Option<String>,
) {
    let i = &s.issues[&r.issue];
    prompt["feedback"] = json!(include_str!("../../../../../factory/prompts/conflict.md"));
    prompt["conflict"] = json!({"issue_tip":x.tip,"integration":x.base,"downstream_requirements":i.tasks.values().filter(|t|t.spec.kind!=Kind::Code).map(|t|&t.spec).collect::<Vec<_>>()});
    if let Some(method) = &x.verification_method {
        prompt["conflict"]["verification_method"] = json!(method);
    }
    if let Some(note) = previous_observations(s, r, x, question) {
        prompt["conflict"]["previous_observations"] = json!(note);
    }
    if let Some((parent, original)) = r
        .parent
        .and_then(|id| Some((id, assessed(s, s.runs.get(&id)?)?)))
    {
        prompt["conflict"]["assessment_run"] = json!(parent);
        prompt["conflict"]["stopped_worker_run"] = json!(original);
    }
    prompt["allowed_paths"] = json!(i.tasks[&r.key].spec.paths);
    prompt.as_object_mut().unwrap().remove("scope");
    prompt.as_object_mut().unwrap().remove("repair");
}

pub(in crate::factory) fn choose(
    p: &Policy,
    s: &Snapshot,
    at: u64,
    vm: bool,
    mut remote: impl FnMut(u64, &Issue, &Run) -> Option<Resolution>,
) -> Option<Envelope> {
    if !s.recovering.is_empty() || !s.strict_priority {
        return None;
    }
    let mut eligible = vec![];
    for (&id, i) in &s.issues {
        // Historical handoffs are understood only on their original graphs.
        if i.tasks.values().any(|t|t.spec.contract.is_some()){continue;}

        if i.phase != Phase::Active
            || i.intent.artifact.is_some()
            || decisions::pending(i)
            || s.paused.contains(&id)
            || s.runs.iter().any(|(n, r)| {
                r.issue == id
                    && (r.stopped.is_none() || r.quarantine.is_some() || s.attention.contains(n))
            })
            || s.reconciliations
                .values()
                .any(|c| c.request.issue == id && c.observed_base.is_none())
            || s.pending.values().any(|e| match e {
                Effect::Launch { issue, .. }
                | Effect::Pr { issue, .. }
                | Effect::Gate { issue, .. }
                | Effect::Merge { issue, .. } => *issue == id,
                Effect::Check { run, .. }
                | Effect::Publish { run, .. }
                | Effect::Observe { run }
                | Effect::Cancel { run }
                | Effect::Checkpoint { run, .. } => s.runs.get(run).is_none_or(|r| r.issue == id),
                Effect::Release(_) => false,
            })
        {
            continue;
        }
        let mut codes = i.tasks.iter().filter(|(_, t)| t.spec.kind == Kind::Code);
        let Some((key, code)) = codes.next() else {
            continue;
        };
        if codes.next().is_some()
            || !code.spec.deps.is_empty()
            || code.spec.paths.is_empty()
            || !s.fits_recovery(p, id, &code.spec)
        {
            continue;
        }
        let Some(last) = code.last else { continue };
        // The PR gate charged one repair when it issued the proposal.
        // Permit its bounded restart only, never reopen ordinary CI failures.
        if code.repairs != 0 && target(s, &s.runs[&last]).is_none() {
            continue;
        }
        if !vm && !tooling_checks(i, &s.runs[&last]) {
            continue;
        }
        let attempts: Vec<_> = s
            .runs
            .values()
            .filter(|r| r.issue == id && r.revision == i.revision)
            .filter_map(|r| target(s, r).map(|x| x.base))
            .collect();
        // At most one extra assignment for infrastructure loss. Never loop
        // a second time on the same base, even after another restart.
        let interrupted =
            matches!(&code.status, Status::Blocked(cause) if cause == observe::LOST_ANSWER);
        let lost =
            interrupted || (vm && matches!(&code.status, Status::Blocked(cause) if cause == LOST));
        if attempts.len() >= 3 + usize::from(lost)
            || (lost && attempts.iter().collect::<BTreeSet<_>>().len() != attempts.len())
        {
            continue;
        }
        for (k, t) in &i.tasks {
            let Some(n) = t.last else { continue };
            let assessed = attempts.is_empty()
                && matches!(&t.status,Status::Blocked(reason) if reason=="Recovery assessment needs attention")
                && continuation::reviewing(s, &s.runs[&n]);
            let retry = k == key
                && target(s, &s.runs[&n]).is_some()
                && !s
                    .reconciliations
                    .contains_key(&format!("resolution-{id}-{n}"));
            if !(assessed || retry)
                || s.confirm_blocked(id, k, n).is_err()
                || (key != k
                    && !(t.spec.kind == Kind::Integration
                        && t.spec.deps.contains(key)
                        && matches!(code.status, Status::Satisfied(_))))
                || i.tasks.iter().any(|(name, x)| {
                    name != k
                        && name != key
                        && !matches!(x.status, Status::Waiting)
                        && !(key != k
                            && matches!(x.status, Status::Satisfied(_))
                            && x.spec.deps.contains(key))
                })
            {
                continue;
            }
            eligible.push((
                s.runs[&n].parent.unwrap_or(n),
                n,
                id,
                key,
                last,
                lost,
                interrupted,
            ));
        }
    }
    eligible.sort();
    for (_, n, id, key, last, lost, interrupted) in eligible {
        let i = &s.issues[&id];
        let Some(mut x) = remote(id, i, &s.runs[&n]) else {
            continue;
        };
        if let Some(old) = target(s, &s.runs[&n]) {
            // A confirmed interrupted turn can cross a restart and a base
            // advance together. The host checked the old task ref is absent.
            if (!interrupted && (old.base == x.base) != lost)
                || old.tip != x.tip
                || old.prior != x.prior
            {
                continue;
            }
            // Carry the agreed verification method through conflict repairs.
            x.verification_method = old.verification_method;
        }
        let reason = feedback(&x);
        let (actor, command) = if last == n {
            (
                Actor::Dot,
                Command::RecoverTask {
                    issue: id,
                    key: key.clone(),
                    run: n,
                    action: Recovery::Guide {
                        rationale: reason,
                        options: None,
                    },
                },
            )
        } else {
            (
                Actor::Provider,
                Command::Feedback {
                    issue: id,
                    key: key.clone(),
                    reason,
                },
            )
        };
        return Some(Envelope {
            source: "conflict-recovery".into(),
            id: format!("{n}-{}", s.version),
            expected: Some(s.version),
            at,
            actor,
            schema: 1,
            command,
        });
    }
    None
}

pub(in crate::factory) fn ancestor(s: &Snapshot, r: &Run, n: u64) -> bool {
    let mut prev = r.parent;
    while let Some(id) = prev {
        let Some(a) = s.runs.get(&id) else {
            return false;
        };
        if a.issue != r.issue
            || a.key != r.key
            || a.revision != r.revision
            || a.stopped.is_none()
            || a.quarantine.is_some()
            || s.attention.contains(&id)
            || s.recovering.contains(&id)
            || !matches!(&a.phase,RunPhase::Stopped(x) if x=="blocked")
        {
            return false;
        }
        if id == n {
            return true;
        }
        prev = a.parent.filter(|v| *v < id);
    }
    false
}

/// A worker report is only a hint. The selector independently verifies both
/// shared refs, scope, prior ownership and a changed integration commit.
pub(in crate::factory) fn eligible_report(s: &Snapshot, r: &Run, q: &str) -> bool {
    let Some(old) = target(s, r) else {
        return q
            .strip_prefix("Assessment requires review: ")
            .is_some_and(|reason| {
                !reason.trim().is_empty()
                    && decision_kind(reason).is_none()
                    && !reason.starts_with("Provider safety flag")
            });
    };
    if notes(q, "INTEGRATION_MOVED ", &old.base).is_some() {
        return true;
    }
    let parts = q.split_ascii_whitespace().collect::<Vec<_>>();
    match parts.as_slice() {
        ["INTEGRATION_MOVED", base] => *base == old.base,
        ["RESOLUTION", base, tree, log, commit] => {
            *base == old.base
                && github::valid_sha(tree)
                && github::valid_sha(commit)
                && log.len() == 64
                && log.bytes().all(|b| b.is_ascii_hexdigit())
        }
        _ => false,
    }
}

// A newly supported guest suite can unblock a previously stopped proposal.
// This hint never authorizes publication. A new worker must verify both sides
// from scratch, and the old task branch must be independently absent.
fn missing_suite(spec: &Spec, q: &str) -> bool {
    let lower = q.to_ascii_lowercase();
    spec.kind == Kind::Code
        && spec.evidence.contains("BradOSTests")
        && q.contains("BradOSTests")
        && (lower.contains("unrun")
            || lower.contains("unavailable")
            || lower.contains("not supported"))
        && (lower.contains("factory-vm") || lower.contains("supplied vm"))
        && ![
            "safety flag",
            "unclear intent",
            "owner decision",
            "permission denied",
            "test failed",
            "tests failed",
            "out of scope",
        ]
        .iter()
        .any(|w| lower.contains(w))
}

pub(super) fn retry_suite(
    vm_ready: bool,
    proposal: bool,
    spec: &Spec,
    q: &str,
    id: u64,
    n: u64,
    fetch: impl FnOnce(&str) -> Option<Value>,
) -> Option<()> {
    if !vm_ready || !proposal || !missing_suite(spec, q) {
        return None;
    }
    unpublished(id, n, fetch)
}

pub(in crate::factory) fn unpublished(
    id: u64,
    n: u64,
    fetch: impl FnOnce(&str) -> Option<Value>,
) -> Option<()> {
    let refs = fetch(&format!(
        "repos/{}/git/matching-refs/heads/factory/task-{id}-{n}",
        github::BRADOS
    ))?;
    refs.as_array()?.is_empty().then_some(())
}

#[test]
fn guest_capability_does_not_retry_a_failed_suite_or_a_hold() {
    let mut spec = fixtures::spec();
    let hint = "The supplied VM has no BradOSTests invocation. Hosted tests remain unrun.";
    assert!(!missing_suite(&spec, hint));
    spec.evidence = "Run BradOSTests".into();
    assert!(missing_suite(&spec, hint));
    for (vm, proposal) in [(false, true), (true, false)] {
        assert_eq!(
            retry_suite(vm, proposal, &spec, hint, 1, 3, |_| panic!()),
            None
        );
    }
    for bad in [None, Some(json!({})), Some(json!([{"ref":"occupied"}]))] {
        assert_eq!(retry_suite(true, true, &spec, hint, 1, 3, |_| bad), None);
    }
    assert_eq!(
        retry_suite(true, true, &spec, hint, 1, 3, |p| {
            assert!(p.ends_with("matching-refs/heads/factory/task-1-3"));
            Some(json!([]))
        }),
        Some(())
    );
    assert!(!missing_suite(&spec, "BradOSTests failed in factory-vm"));
    assert!(!missing_suite(
        &spec,
        &format!("{hint} Provider safety flag")
    ));
    assert!(!missing_suite(
        &spec,
        "BradOSTests unavailable for a product decision"
    ));
}

#[test]
fn reader_is_distinct_from_the_bound_stopped_implementor() {
    use crate::factory::fixtures::*;
    let p = policy();
    let mut state = decide(&Snapshot::default(), &agree(1), &p).unwrap().state;
    state = decide(
        &state,
        &Envelope {
            actor: Actor::Provider,
            command: Command::Observe {
                run: 1,
                report: Report::Plan(plan()),
            },
            ..agree(1)
        },
        &p,
    )
    .unwrap()
    .state;
    let writer = state.runs.get_mut(&2).unwrap();
    writer.phase = RunPhase::Stopped("blocked".into());
    writer.stopped = Some(2);
    let mut reader = writer.clone();
    reader.parent = Some(2);
    state.runs.insert(3, reader.clone());
    state
        .feedback
        .insert(2, "Read-only recovery assessment v1".into());
    assert_eq!(assessed(&state, &reader), Some(2));
    assert!(eligible_report(
        &state,
        &reader,
        "Assessment requires review: Run 3 reports assigned while 2 is stopped"
    ));
    for reason in [
        "INTENT_CONFLICT: incompatible transitions",
        "PREREQUISITE: new scope",
    ] {
        assert!(!eligible_report(
            &state,
            &reader,
            &format!("Assessment requires review: {reason}")
        ));
    }
    let mut recovery = reader.clone();
    recovery.parent = Some(3);
    let x = Resolution {
        tip: "a".repeat(40),
        base: "b".repeat(40),
        prior: None,
        intermediate: None,
        verification_method: None,
    };
    state.feedback.insert(3, feedback(&x));
    let mut prompt = json!({});
    configure(&state, &recovery, &mut prompt, &x, |_| None);
    assert_eq!(prompt["conflict"]["stopped_worker_run"], 2);
    assert_eq!(prompt["conflict"]["assessment_run"], 3);
    state.runs.get_mut(&2).unwrap().quarantine = Some("changed identity".into());
    assert_eq!(assessed(&state, &reader), None);
}
