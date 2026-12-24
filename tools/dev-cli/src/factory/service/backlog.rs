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
    fn typed_publication_wait_is_not_a_starved_private_retry() {
        let mut s = decide(&Snapshot::default(), &agree(1), &policy())
            .unwrap()
            .state;
        s.runs.get_mut(&1).unwrap().stopped = Some(10);
        let issue = s.issues.get_mut(&1).unwrap();
        issue.phase = Phase::Active;
        let t = issue.tasks.get_mut("plan").unwrap();
        t.spec.kind = Kind::Code;
        t.status = Status::Checking(1);
        t.spec.contract = Some(TaskContract {
            inputs: BTreeSet::new(),
            output: OutputKind::Change,
            delivery: Destination::Integration,
        });
        assert!(!starved(&s));
        s.get(1).unwrap().tasks.get_mut("plan").unwrap().status = Status::Blocked("held".into());
        assert!(!starved(&s));
        s.get(1)
            .unwrap()
            .tasks
            .get_mut("plan")
            .unwrap()
            .spec
            .contract = None;
        assert!(starved(&s));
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
            repair: Some(RetainedRepair {
                run: 4,
                path: "/private/tmp/brados-job.abc/work".into(),
                tree: "d".repeat(40),
            }),
        };
        assert!(eligible(&s, &item));
        assert!(starved(&s));
        let mut partial = s.clone();
        partial.capacity = Some((5, Default::default()));
        for n in 3..=7 {
            let mut r = s.runs[&2].clone();
            r.slot = (n - 3) as u32;
            r.phase = if n == 4 {
                RunPhase::Escalated
            } else {
                RunPhase::Running
            };
            r.stopped = None;
            partial.runs.insert(n, r);
            assert_eq!(starved(&partial), n < 7);
        }
        partial.capacity = Some((0, Default::default()));
        assert!(!starved(&partial));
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
        let mut stalled = s.clone();
        let mut r = stalled.runs[&2].clone();
        r.parent = Some(3);
        r.session = Some(
            serde_json::to_string(&Binding::new(4, "worker".into(), "repair".into()).unwrap())
                .unwrap(),
        );
        stalled.runs.insert(4, r);
        let mut published = stalled.runs[&2].clone();
        published.parent = Some(2);
        published.phase = RunPhase::Stopped("Submitted".into());
        stalled.runs.insert(3, published);
        let issue = stalled.issues.get_mut(&1).unwrap();
        issue.pr = Some("7".into());
        issue.head = "c".repeat(40);
        let task = issue.tasks.get_mut("a").unwrap();
        task.last = Some(4);
        task.repairs = 1;
        stalled.feedback = next.feedback.clone();
        stalled.feedback.insert(
            3,
            format!("required check failed: test on {}", "c".repeat(40)),
        );
        assert!(repair(&stalled, &item, "genuine conflict", |_, _, _, _| true).is_none());
        let reason = "factory-vm endpoint refused connections";
        assert!(repair(&stalled, &item, reason, |_, _, _, _| false).is_none());
        let retry = repair(&stalled, &item, reason, |i, n, _, p| {
            i == 1 && n == 4 && p == "7"
        })
        .unwrap();
        let launched = decide(&stalled, &retry, &policy()).unwrap().state;
        assert!(repair(&launched, &item, reason, |_, _, _, _| true).is_none());
        stalled.paused.insert(1);
        assert!(repair(&stalled, &item, reason, |_, _, _, _| true).is_none());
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
    repair: Option<RetainedRepair>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RetainedRepair {
    run: u64,
    path: String,
    tree: String,
}

pub(super) fn starved(s: &Snapshot) -> bool {
    // A reserved slot still consumes capacity. One occupied slot must
    // not suppress the stall signal for the rest of the pool.
    let limit = s.capacity.as_ref().map_or(1, |(limit, _)| *limit as usize);
    s.runs.values().filter(|r| r.stopped.is_none()).count() < limit
        && !s.issues.iter().any(|(id, i)| {
            !s.paused.contains(id)
                && i.tasks
                    .values()
                    .any(|t| matches!(t.status, Status::Ready { .. } | Status::Backoff(_)))
        })
        && s.issues.iter().any(|(id, i)| {
            !s.paused.contains(id)
                && i.phase == Phase::Active
                // This alarm belongs to the legacy private recovery queue.
                // Typed workers are observed by the per-issue progress monitor.
                && i.tasks.values().all(|t| t.spec.contract.is_none())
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
        && i.tasks.values().all(|t| t.spec.contract.is_none())
        && i.head == item.head
        && i.pr.is_none()
        && i.intent.artifact.is_none()
        && !decisions::pending(i)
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
        && valid_path(&item.path)
}
fn valid_path(path: &str) -> bool {
    path.starts_with("/private/tmp/brados-job.")
        && !path.contains("..")
        && path
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"/-._".contains(&b))
}

pub(super) const PREFIX: &str = "Private Code recovery on ";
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
        if Path::new(identity::ROOT)
            .join("private/automatic-recovery")
            .is_file()
        {
            let mut reader = None;
            reports::restore(&self.db, s, &mut self.report_cursor, |thread| {
                if reader.is_none() {
                    reader = Socket::connect_host().ok();
                }
                reader.as_mut()?.read(thread).ok()
            });
            if !vm::qualified(&Path::new(identity::ROOT).join("private/vm")) {
                if self.health.due("vm-qualification", at) {
                    self.health
                        .fail("vm-qualification", Fault::Unconfirmed, at)?;
                }
                // A failed simulator qualification blocks native work only.
                return refill::refill(&self.policy, &mut self.db, s, at, false);
            }
            self.health.clear("vm-qualification", at)?;
            if self.host_delivery() && self.db.ingress_count()? == 0 {
                if let Some(request) = resolution::live(s, &self.policy, &self.db, at, github::get)
                {
                    return self.db.enqueue(&request);
                }
            }
            return refill::refill(&self.policy, &mut self.db, s, at, true);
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
    for item in &batch.items {
        let Some(run) = s
            .runs
            .get(&item.run)
            .and_then(|r| s.issues.get(&item.issue)?.tasks.get(&r.key)?.last)
        else {
            continue;
        };
        if run == item.run || base(s, Some(item.run)).is_none() {
            continue;
        }
        let Some(reason) = db.question(run)? else {
            continue;
        };
        if let Some(mut input) = repair(s, item, &reason, |i, n, h, p| {
            let deadline = Instant::now() + Duration::from_secs(20);
            github::repair_ready(i, n, h, p, |path| github::get(path, deadline))
        }) {
            input.at = now()?;
            if input.at < batch.until {
                db.enqueue(&input)?;
            }
            return Ok(());
        }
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

// At most one failed CI repair directly descending from an authorized
// private recovery. Never infer publication failure from a worker message.
fn repair(
    s: &Snapshot,
    item: &Item,
    reason: &str,
    ready: impl FnOnce(u64, u64, &str, &str) -> bool,
) -> Option<Envelope> {
    let id = item.issue;
    let i = s.issues.get(&id)?;
    let original = s.runs.get(&item.run)?;
    let key = &original.key;
    let t = i.tasks.get(key)?;
    let run = t.last?;
    let stopped = s.runs.get(&run)?;
    let parent = stopped.parent?;
    let published = s.runs.get(&parent)?;
    let failure = s.feedback.get(&parent)?;
    let pr = i.pr.as_deref()?;
    let saved = item.repair.as_ref()?;
    if run != saved.run
        || !github::valid_sha(&saved.tree)
        || !valid_path(&saved.path)
        || !reason.contains("factory-vm")
        || !reason.contains("refused connections")
        || i.phase != Phase::Active
        || decisions::pending(i)
        || s.paused.contains(&id)
        || t.spec.kind != Kind::Code
        || t.repairs != 1
        || original.issue != id
        || original.revision != i.revision
        || published.issue != id
        || published.key != *key
        || published.revision != i.revision
        || published.parent != Some(item.run)
        || published.quarantine.is_some()
        || published.stopped.is_none()
        || base(s, published.parent).is_none()
        || !failure.starts_with("required check failed: ")
        || !failure.ends_with(&i.head)
        || !s.feedback.get(&item.run)?.contains(&item.candidate)
        || s.confirm_blocked(id, key, run).is_err()
        || s.runs
            .values()
            .any(|r| r.issue == id && r.stopped.is_none())
        || !ready(id, run, &i.head, pr)
    {
        return None;
    }
    let rationale = format!(
        "Fresh VM retry of {failure}. The previous repair stopped before publication. \
         Inspect the retained private worktree {} at index tree {} and its adjacent Journey.swift. \
         Verify its HEAD matches the assigned head. Preserve it and reapply only the scoped repair \
         in a fresh private clone. Reproduce CI with the workflow emulator configuration. \
         Use only the new local_vm and fresh evidence. Retain the existing PR and use the exact \
         assigned issue head as sole parent. Integration advancing alone requires no repeat QA. \
         Never publish a merge commit.",
        saved.path, saved.tree
    );
    Some(Envelope {
        at: s.now,
        source: "private-recovery".into(),
        id: format!("repair-{run}-{}", s.version),
        actor: Actor::Dot,
        expected: Some(s.version),
        schema: 1,
        command: Command::RecoverTask {
            issue: id,
            key: key.clone(),
            run,
            action: Recovery::Guide {
                options: None,
                rationale,
            },
        },
    })
}
