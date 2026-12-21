use super::*;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::*;
    #[test]
    fn batch_uses_durable_mailbox_and_rechecks_the_snapshot() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("batch.json");
        let mut db = Store::open(&dir.path().join("project.db"), policy()).unwrap();
        db.service_init("test").unwrap();
        let at = now().unwrap();
        let head = "a".repeat(40);
        let candidate = "c".repeat(40);
        let mut agreement = Envelope { at, ..agree(1) };
        if let Command::Agree { head: h, .. } = &mut agreement.command {
            *h = head.clone();
        }
        db.apply(&agreement).unwrap();
        let (key, _) = db.service_claim().unwrap().unwrap();
        let binding = Binding::new(1, "plan".into(), "turn".into()).unwrap();
        db.bind(&key, &serde_json::to_string(&binding).unwrap())
            .unwrap();
        let report = |run, n, report| Envelope {
            at,
            actor: Actor::Provider,
            id: format!("report-{n}"),
            command: Command::Observe { run, report },
            ..agree(1)
        };
        db.apply(&report(1, 1, binding.started(Model::Sol)))
            .unwrap();
        db.apply(&report(1, 2, Report::Plan(plan()))).unwrap();
        let (key, _) = db.service_claim().unwrap().unwrap();
        let binding = Binding::new(2, "code".into(), "turn".into()).unwrap();
        db.bind(&key, &serde_json::to_string(&binding).unwrap())
            .unwrap();
        db.apply(&report(2, 3, binding.started(Model::Luna)))
            .unwrap();
        db.record_question(2, &format!("MAC_QA {candidate}"))
            .unwrap();
        db.apply(&report(2, 4, Report::Blocked("QA".into())))
            .unwrap();
        let s = db.snapshot().unwrap();
        let mut monitor = health::Monitor::open(&dir.path().join("project.db")).unwrap();
        monitor.beat(&s, at).unwrap();
        let item = json!({"issue":1,"run":2,"head":head,"candidate":candidate,"path":"/private/tmp/brados-job.abc/work"});
        let mut batch = json!({"until":at+600,"items":[item],"limit":1});
        for invalid in [Value::Null, json!({"until":at,"items":[item],"limit":1})] {
            std::fs::write(&path, invalid.to_string()).unwrap();
            enqueue(&mut db, &s, at, &path, |_, _| panic!()).unwrap();
        }
        batch["items"][0]["candidate"] = json!("d".repeat(40));
        std::fs::write(&path, batch.to_string()).unwrap();
        enqueue(&mut db, &s, at, &path, |_, _| panic!()).unwrap();
        batch["items"][0] = item;
        std::fs::write(&path, batch.to_string()).unwrap();
        enqueue(&mut db, &s, at, &path, |_, _| None).unwrap();
        assert_eq!(db.ingress_count().unwrap(), 0);
        enqueue(&mut db, &s, at, &path, |i, h| {
            assert_eq!(i, 1);
            assert_eq!(h, head);
            Some("b".repeat(40))
        })
        .unwrap();
        enqueue(&mut db, &s, at, &path, |_, _| panic!()).unwrap();
        assert_eq!(db.ingress_count().unwrap(), 1);
        assert!(db.consume().unwrap());
        let next = db.snapshot().unwrap();
        monitor.beat(&next, at + 10).unwrap();
        assert_eq!(
            base(&next, next.runs[&3].parent),
            Some("b".repeat(40).as_str())
        );
        enqueue(&mut db, &next, at, &path, |_, _| panic!()).unwrap();
        assert_eq!(db.ingress_count().unwrap(), 0);
    }

    #[test]
    fn private_retry_bound_to_stopped_generation_and_budget() {
        let mut s = decide(&Snapshot::default(), &agree(1), &policy())
            .unwrap()
            .state;
        for report in [
            Report::Plan(plan()),
            Binding::new(2, "thread".into(), "turn".into())
                .unwrap()
                .started(Model::Luna),
            Report::Blocked("QA".into()),
        ] {
            let run = if matches!(report, Report::Plan(_)) {
                1
            } else {
                2
            };
            s = decide(
                &s,
                &Envelope {
                    actor: Actor::Provider,
                    id: format!("step-{}", s.version),
                    command: Command::Observe { run, report },
                    ..agree(1)
                },
                &policy(),
            )
            .unwrap()
            .state;
        }
        let item = Item {
            run: 2,
            issue: 1,
            head: "main".into(),
            candidate: "b".repeat(40),
            path: "/private/tmp/brados-job.abc/work".into(),
        };
        assert!(eligible(&s, &item));
        assert!(starved(&s));
        s.paused.insert(1);
        assert!(!eligible(&s, &item));
        assert!(!starved(&s));
        s.paused.clear();
        let input = envelope(&s, &item, &"a".repeat(40), 1);
        let next = decide(&s, &input, &policy()).unwrap().state;
        assert!(!eligible(&next, &item));
        assert!(!starved(&next));
        assert_eq!(base(&next, Some(2)), Some("a".repeat(40).as_str()));
        assert!(base(&next, None).is_none());
        let batch = Batch {
            until: 10,
            limit: 1,
            items: vec![item],
        };
        assert!(batch.available(&s, 1));
        assert!(!batch.available(&s, 10));
        assert!(!batch.available(&next, 2));
        let mut closed = next.clone();
        closed.issues.get_mut(&1).unwrap().phase = Phase::Merged("tip".into());
        assert!(!batch.available(&closed, 3));
        closed.issues.get_mut(&1).unwrap().phase = Phase::Blocked("conflict".into());
        assert!(batch.available(&closed, 4));
        s.runs.get_mut(&2).unwrap().quarantine = Some("unknown".into());
        assert!(!eligible(&s, &batch.items[0]));
    }
}

// Host-only, time-limited authorization. A worker question never grants retry authority.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Batch {
    until: u64,
    limit: usize,
    items: Vec<Item>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Item {
    issue: u64,
    run: u64,
    head: String,
    candidate: String,
    path: String,
}

pub(super) fn starved(s: &Snapshot) -> bool {
    !s.runs.values().any(|r| r.stopped.is_none())
        && !s.issues.iter().any(|(id, i)| {
            !s.paused.contains(id)
                && i.tasks
                    .values()
                    .any(|t| matches!(t.status, Status::Ready { .. } | Status::Backoff(_)))
        })
        && s.issues.iter().any(|(id, i)| {
            !s.paused.contains(id)
                && i.phase == Phase::Active
                && i.tasks.values().any(|t| {
                    matches!(t.status, Status::Blocked(_) | Status::Checking(_))
                        && t.spec.kind == Kind::Code
                })
        })
}

fn eligible(s: &Snapshot, item: &Item) -> bool {
    let Some(r) = s.runs.get(&item.run) else {
        return false;
    };
    let Some(i) = s.issues.get(&item.issue) else {
        return false;
    };
    i.phase == Phase::Active
        && i.head == item.head
        && i.pr.is_none()
        && i.intent.artifact.is_none()
        && !s.paused.contains(&item.issue)
        && s.confirm_blocked(item.issue, &r.key, item.run).is_ok()
        && i.tasks[&r.key].spec.kind == Kind::Code
        && i.tasks[&r.key].spec.deps.is_empty()
        && i.tasks
            .values()
            .filter(|t| t.spec.kind == Kind::Code)
            .count()
            == 1
        && !s
            .runs
            .values()
            .any(|other| other.issue == item.issue && other.stopped.is_none())
        && github::valid_sha(&item.candidate)
        && item.path.starts_with("/private/tmp/brados-job.")
        && !item.path.contains("..")
        && item
            .path
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"/-._".contains(&b))
}

const PREFIX: &str = "Private Code recovery on ";
pub(in crate::factory) fn base(s: &Snapshot, parent: Option<u64>) -> Option<&str> {
    let value = s
        .feedback
        .get(&parent?)?
        .strip_prefix(PREFIX)?
        .split_once('\n')?
        .0;
    github::valid_sha(value).then_some(value)
}

fn envelope(s: &Snapshot, item: &Item, tip: &str, at: u64) -> Envelope {
    let rationale=format!("{PREFIX}{tip}\nReapply only the assigned change from retained commit {} in {} to this current protected integration base. Verify the commit and scope independently, preserve the original, and stop on conflicts, changed base or existing issue/task refs. Use a fresh private clone, fetch integration and create a linked worktree at this exact refreshed head. Publish one new single-parent task commit on this base under the new run only after all tests and fresh Worker QA v1. The supplied local_vm replaces historical MAC_QA handoff instructions; perform all original scenarios in the guest. For BradOSCore append --brados-core to factory-vm and verify core.log. Require named interaction screenshots, adverse and adjacent behavior, source.txt matching git write-tree and all four QA trailers. Never reuse evidence.",item.candidate,item.path);
    Envelope {
        source: "private-recovery".into(),
        id: format!("{}-{}", item.run, s.version),
        actor: Actor::Dot,
        expected: Some(s.version),
        schema: 1,
        at,
        command: Command::RecoverTask {
            issue: item.issue,
            key: s.runs[&item.run].key.clone(),
            run: item.run,
            action: Recovery::Guide {
                rationale,
                options: None,
            },
        },
    }
}

impl Batch {
    // A second worker on yesterday's base would immediately invalidate QA.
    fn available(&self, s: &Snapshot, at: u64) -> bool {
        if at >= self.until || self.items.len() > 32 {
            return false;
        }
        let mut merged = 0;
        for item in &self.items {
            if base(s, Some(item.run)).is_none() {
                continue;
            }
            let Some(i) = s.issues.get(&item.issue) else {
                return false;
            };
            match &i.phase {
                Phase::Merged(_) => merged += 1,
                Phase::Cancelled | Phase::Blocked(_) => (),
                Phase::Active
                    if i.tasks
                        .values()
                        .any(|t| matches!(t.status, Status::Blocked(_))) =>
                {
                    ()
                }
                _ => return false,
            }
        }
        merged < self.limit
    }
}

impl Service {
    pub(super) fn recover_private(&mut self, s: &Snapshot, at: u64) -> Result<(), String> {
        if self.agents.endpoint != identity::ENDPOINT
            || !self.merge_enabled
            || s.project != "brados-live"
            || !s.recovering.is_empty()
            || !Path::new(identity::ROOT)
                .join("private/vm/enabled")
                .is_file()
        {
            return Ok(());
        }
        let path = Path::new(identity::ROOT).join("private/recovery-batch.json");
        enqueue(&mut self.db, s, at, &path, |issue, head| {
            let deadline = Instant::now() + Duration::from_secs(20);
            github::private_base(issue, head, |p| github::get(p, deadline))
        })
    }
}
fn enqueue(
    db: &mut Store,
    s: &Snapshot,
    at: u64,
    path: &Path,
    mut lookup: impl FnMut(u64, &str) -> Option<String>,
) -> Result<(), String> {
    if !path.exists() {
        return Ok(());
    }
    let Some(batch) = std::fs::read(path)
        .ok()
        .and_then(|v| serde_json::from_slice::<Batch>(&v).ok())
    else {
        return Ok(());
    };
    if !batch.available(s, at) || db.ingress_count()? > 0 {
        return Ok(());
    }
    for item in batch.items.iter().filter(|i| eligible(s, i)) {
        if !db
            .question(item.run)?
            .is_some_and(|q| q.starts_with("MAC_QA") && q.contains(&item.candidate))
        {
            continue;
        }
        if let Some(tip) = lookup(item.issue, &item.head) {
            let sent = now()?;
            if sent < batch.until {
                db.enqueue(&envelope(s, item, &tip, sent))?;
            }
            break;
        }
    }
    Ok(())
}
