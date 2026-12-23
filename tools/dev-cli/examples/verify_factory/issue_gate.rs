//! Replay TLC issue dispositions from a real agreement. Only external receipts
//! are supplied here. The reducer produces every phase, key and effect.
use dev_cli::factory::*;
use std::{
    collections::{BTreeMap, BTreeSet},
    error::Error,
    fs,
    path::Path,
};

#[allow(dead_code)]
#[path = "../../src/factory/fixtures.rs"]
mod fixtures;

fn apply(s: &mut Snapshot, command: Command) -> Result<(), String> {
    let input = Envelope {
        source: "gate".into(),
        id: s.version.to_string(),
        actor: Actor::Provider,
        expected: Some(s.version),
        command,
        ..fixtures::agree(1)
    };
    *s = decide(s, &input, &fixtures::policy())?.state;
    Ok(())
}

fn key(s: &Snapshot) -> Result<String, String> {
    if s.pending.len() != 1 {
        return Err(format!("expected one pending effect: {:?}", s.pending));
    }
    Ok(s.pending.keys().next().unwrap().clone())
}

fn receipt(s: &mut Snapshot, result: Receipt) -> Result<(), String> {
    let key = key(s)?;
    apply(s, Command::Receipt { key, result })
}

fn trace(
    s: &mut Snapshot,
    case: &str,
    [base, ci, accept, protected, current]: [bool; 5],
) -> Result<(), String> {
    use Receipt::*;
    let mut plan = fixtures::plan();
    if case == "VerifyOnly" {
        plan.tasks[0].kind = Kind::Check;
    }
    apply(
        s,
        Command::Observe {
            run: 1,
            report: Report::Plan(plan),
        },
    )?;
    apply(
        s,
        Command::Observe {
            run: 2,
            report: Report::Submitted,
        },
    )?;
    match case {
        "VerifyOnly" => return receipt(s, Verified { candidate: None }),
        "CheckFailed" => return receipt(s, Failed("failed".into())),
        _ => {}
    }
    receipt(
        s,
        Verified {
            candidate: Some("head".into()),
        },
    )?;
    receipt(s, Published("head".into()))?;
    if case == "ClosedAtPr" {
        return receipt(s, PrClosed);
    }
    receipt(s, PullRequest("7".into()))?;
    match case {
        "ClosedAtGate" => return receipt(s, PrClosed),
        "GateFailed" => return receipt(s, Failed("failed".into())),
        _ => {}
    }
    let evidence = Evidence {
        base: if base { "main".into() } else { String::new() },
        checks: if ci {
            fixtures::policy().checks
        } else {
            BTreeSet::new()
        },
        acceptance: if accept {
            fixtures::intent().criteria
        } else {
            BTreeSet::new()
        },
        protected,
        verified_tasks: BTreeMap::from([("a".into(), if current { 2 } else { 1 })]),
    };
    receipt(s, evidence)?;
    let operation = key(s)?;
    if !matches!(&s.pending[&operation],Effect::Merge{issue:1,head,base,pr}
        if head=="head" && base=="main" && pr=="7")
    {
        return Err("missing guarded merge".into());
    }
    match case {
        "Evidence" => Ok(()),
        "ClosedAtMerge" => receipt(s, PrClosed),
        "StaleBase" => receipt(s, BaseChanged),
        "MergeUnknown" => {
            receipt(s, Unknown)?;
            if key(s)? != operation {
                return Err("reissued ambiguous merge".into());
            }
            Ok(())
        }
        "NoInclusion" => receipt(s, Merged(String::new())),
        "Included" => receipt(s, Merged("inclusion".into())),
        "LateMerge" => {
            receipt(s, BaseChanged)?;
            apply(
                s,
                Command::Receipt {
                    key: operation,
                    result: Merged("late".into()),
                },
            )
        }
        _ => Err(format!("invalid scenario {case}")),
    }
}

fn compare(case: &str, flags: [bool; 5], expected: &str) -> Result<(), String> {
    let mut s = decide(
        &Snapshot::default(),
        &fixtures::agree(1),
        &fixtures::policy(),
    )?
    .state;
    let result = trace(&mut s, case, flags);
    let issue = &s.issues[&1];
    let pending = s.pending.values().collect::<Vec<_>>();
    let actual = match (result, &issue.phase, pending.as_slice()) {
        (Ok(()), Phase::Verified, [])
            if issue.pr.is_none() && issue.tasks["a"].status == Status::Satisfied(2) =>
        {
            "Verified"
        }
        (Ok(()), Phase::Blocked(_), []) => "Blocked",
        (Ok(()), Phase::Active, [Effect::Launch { run: 3, spec, .. }])
            if spec.key == "a"
                && s.runs[&3].parent == Some(2)
                && issue.tasks["a"].repairs == 1
                && issue.tasks["a"].retries == 0
                && s.feedback.contains_key(&2) =>
        {
            "Repair"
        }
        (Ok(()), Phase::Candidate, [Effect::Gate { issue: 1, head }])
            if head == "head"
                && issue.tasks["a"].status == Status::Satisfied(2)
                && s.runs.len() == 2 =>
        {
            "Recheck"
        }
        (Ok(()), Phase::Merging, [Effect::Merge { .. }]) => "Merging",
        (Ok(()), Phase::Merged(sha), []) if sha == "inclusion" => {
            // The ledger must accept exactly this inclusion as a history edge.
            apply(
                &mut s,
                Command::Release(ReleaseInput::Baseline("main".into())),
            )?;
            apply(
                &mut s,
                Command::Release(ReleaseInput::Commit {
                    parent: "main".into(),
                    sha: "inclusion".into(),
                    change: MainChange::Issue(1),
                }),
            )?;
            "Merged"
        }
        (Err(reason), Phase::Candidate, [Effect::Gate { .. }])
            if matches!(
                reason.as_str(),
                "missing current evidence or enforcement" | "obsolete receipt"
            ) =>
        {
            "Reject"
        }
        (Err(reason), Phase::Merging, [Effect::Merge { .. }]) if reason == "missing inclusion" => {
            "Reject"
        }
        other => return Err(format!("unexpected disposition {other:?}")),
    };
    if actual != expected {
        return Err(format!("expected {expected}, got {actual}"));
    }
    Ok(())
}

pub fn verify(path: &Path) -> Result<(), Box<dyn Error>> {
    let mut seen = BTreeSet::new();
    for line in fs::read_to_string(path)?.lines() {
        let Some(vector) = line.strip_prefix("decision = <<") else {
            continue;
        };
        let body = vector
            .strip_suffix(">>")
            .ok_or("invalid issue gate tuple")?;
        let (case, b, c, a, p, r, expected): (String, u8, u8, u8, u8, u8, String) =
            serde_json::from_str(&format!("[{body}]"))?;
        let flags = [b, c, a, p, r];
        if flags.iter().any(|&bit| bit > 1) || !seen.insert((case.clone(), flags)) {
            return Err(format!("invalid or repeated {line}").into());
        }
        compare(&case, flags.map(|bit| bit == 1), &expected)
            .map_err(|err| format!("{line}: {err}"))?;
    }
    if seen.len() != 43 {
        return Err(format!("incomplete issue gate comparison: {}", seen.len()).into());
    }
    println!("All 43 issue gate decisions matched production transitions");
    Ok(())
}
