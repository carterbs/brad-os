use super::*;
use dev_cli::factory::{Kind, Recovery, Status};
fn native(q: &str) -> bool {
    let q = q.to_ascii_lowercase();
    [
        "mac_qa",
        "coresimulator",
        "swiftpm",
        "xcodebuild",
        "xcresult",
        "simulator walkthrough",
        "simulator verification",
    ]
    .iter()
    .any(|w| q.contains(w))
}
pub fn queue(db: &Store, args: Value) -> Result<Value, String> {
    end(args)?;
    let s = db.snapshot()?;
    let mut rows = vec![];
    for (id, i) in &s.issues {
        if !matches!(i.phase, dev_cli::factory::Phase::Active) {
            continue;
        }
        for (key, t) in &i.tasks {
            let Some(run) = t.last else { continue };
            if !matches!(t.status, Status::Blocked(_)) {
                continue;
            }
            let Some(q) = db.question(run)? else { continue };
            if !native(&q) {
                continue;
            }
            let assigned = db.assigned_head(run).ok();
            let reportable = assigned.as_deref().is_some_and(|h| sha(h) && h == i.head)
                && s.stopped_recovery(*id, key, run) == Some("guidance")
                && db.incident()?.is_none();
            rows.push(json!({"issue":id,"revision":i.revision,"task":key,"run":run,"assigned_head":assigned,"current_head":i.head,"reportable":reportable,"paused":s.paused.contains(id),"kind":t.spec.kind,"objective":t.spec.objective,"checks":t.spec.evidence,"question":q}));
        }
    }
    Ok(json!({"version":s.version,"project":s.project,"requests":rows}))
}
fn sha(v: &str) -> bool {
    v.len() == 40
        && v.bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        && v.bytes().any(|b| b != b'0')
}
pub fn submit(db: &mut Store, name: &str, mut args: Value) -> Result<Value, String> {
    let id = string(&mut args, "request_id", true)?;
    let version = number(&mut args, "expected_version")?;
    let issue = number(&mut args, "issue")?;
    let key = string(&mut args, "task", true)?;
    let run = number(&mut args, "run")?;
    let head = string(&mut args, "assigned_head", true)?;
    let evidence = string(&mut args, "evidence", false)?;
    if !sha(&head) {
        return Err(INVALID.into());
    }
    let cmd = if name == "report_qa" {
        let tested = string(&mut args, "tested", true)?;
        let verdict = string(&mut args, "verdict", true)?;
        if !sha(&tested) || !matches!(verdict.as_str(), "pass" | "fail") {
            return Err(INVALID.into());
        }
        let rationale=format!("Mac QA {verdict} on {tested} for assigned head {head}. Verify identical content and scenario coverage before reuse. Repair failures before submitting. {evidence}");
        Command::RecoverTask {
            issue,
            key: key.clone(),
            run,
            action: Recovery::Guide {
                rationale,
                options: None,
            },
        }
    } else {
        let target = string(&mut args, "target", true)?;
        Command::Feedback {
            issue,
            key: target,
            reason: format!("Findings from {key} run {run} on {head}. {evidence}"),
        }
    };
    end(args)?;
    if db.mailbox_status(SOURCE, &id)?.is_none() {
        let s = db.snapshot()?;
        if db.incident()?.is_some() || s.version != version {
            return Err("refresh factory status".into());
        }
        let i = s.issues.get(&issue).ok_or(INVALID)?;
        if i.head != head || db.assigned_head(run).as_deref() != Ok(head.as_str()) {
            return Err("assigned head changed".into());
        }
        let probe = Recovery::Guide {
            rationale: "repair".into(),
            options: None,
        };
        s.recovery_command(issue, &key, run, &probe)?;
        match &cmd {
            Command::RecoverTask { action, .. } => {
                if !native(&db.question(run)?.unwrap_or_default()) {
                    return Err("no Mac QA request".into());
                }
                s.recovery_command(issue, &key, run, action)?;
            }
            Command::Feedback {
                key: target,
                reason,
                ..
            } => {
                let t = i.tasks.get(target).ok_or(INVALID)?;
                let mut deps = i.tasks[&key].spec.deps.clone();
                loop {
                    let n = deps.len();
                    for k in deps.clone() {
                        deps.extend(i.tasks[&k].spec.deps.iter().cloned());
                    }
                    if n == deps.len() {
                        break;
                    }
                }
                if reason.len() > 4096
                    || !deps.contains(target)
                    || t.spec.kind != Kind::Code
                    || !matches!(t.status, Status::Satisfied(_))
                    || s.runs
                        .values()
                        .any(|r| r.issue == issue && r.stopped.is_none())
                {
                    return Err("requires idle issue and satisfied upstream code".into());
                }
            }
            _ => unreachable!(),
        }
    }
    enqueue(db, id, version, cmd)
}
#[test]
fn classify() {
    assert!(native("CoreSimulator unavailable"));
    assert!(native("MAC_QA"));
    assert!(!native("branch moved"));
    assert!(!sha("abc"));
    assert!(sha(&"a".repeat(40)));
}
