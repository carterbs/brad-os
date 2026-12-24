//! Independent inclusion is evidence for a decision, never a merge receipt.
//! The host publishes a short-lived review next to its private registry. Only
//! a separately registered, content-addressed owner decision enables Cancel.
use super::*;
use dev_cli::factory::{
    github::inclusion::{self, Inclusion},
    Effect, Kind, Phase, Policy, RunPhase, Snapshot, Status,
};
use serde::Serialize;
use std::{fs::File, path::Path};

const HOLD: &str = "hold: independent delivery or owner decision is not established";
const DISPOSITION: &str = "cancel_as_superseded_without_delivery_credit";

#[derive(Serialize, Deserialize, PartialEq, Debug)]
#[serde(deny_unknown_fields)]
struct Review {
    project: String,
    version: u64,
    issue: u64,
    revision: u64,
    intent_digest: String,
    task: String,
    run: u64,
    predecessor: u64,
    operation: String,
    head: String,
    source_ref: String,
    feedback_digest: String,
    evidence: Inclusion,
    observed_at: u64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Approval {
    review: Review,
    disposition: String,
    owner_decision: String,
}

fn now() -> Result<u64, String> {
    Ok(SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| HOLD)?
        .as_secs())
}

fn review(s: &Snapshot, run: u64, evidence: Inclusion, observed_at: u64) -> Option<Review> {
    let r = s.runs.get(&run)?;
    let issue = r.issue;
    let i = s.issues.get(&issue)?;
    let task = i.tasks.get(&r.key)?;
    let predecessor = r.parent?;
    let prior = s.runs.get(&predecessor)?;
    let feedback = s.feedback.get(&predecessor)?;
    // Only an explicitly retained direct child from this stopped predecessor's
    // handoff. No unrelated sibling work or mixed delivery may be retired.
    if !evidence.well_formed()
        || i.phase != Phase::Active
        || i.pr.is_some()
        || i.intent.artifact.is_some()
        || i.tasks
            .values()
            .any(|t| t.spec.paths.iter().any(|p| Path::new(p).starts_with("ios")))
        || s.paused.contains(&issue)
        || r.revision != i.revision
        || r.phase != RunPhase::Stopped("Submitted".into())
        || prior.issue != issue
        || prior.key != r.key
        || prior.revision != r.revision
        || prior.phase != RunPhase::Stopped("blocked".into())
        || task.spec.kind != Kind::Code
        || task.last != Some(run)
        || task.status != Status::Checking(run)
        || i.tasks.iter().any(|(k, t)| {
            k != &r.key
                && (t.status != Status::Waiting
                    || !matches!(t.spec.kind, Kind::Check | Kind::Review | Kind::Integration))
        })
        || s.runs.iter().any(|(n, a)| {
            a.issue == issue
                && (a.stopped.is_none()
                    || a.quarantine.is_some()
                    || s.recovering.contains(n)
                    || s.attention.contains(n)
                    || s.qa_repairs.contains_key(n))
        })
        || ![&evidence.candidate, &evidence.tree, &i.head]
            .iter()
            .all(|sha| {
                feedback
                    .split(|c: char| !c.is_ascii_hexdigit())
                    .any(|v| v == sha.as_str())
            })
    {
        return None;
    }
    let mut pending = s.pending.iter().filter(|(_, e)| match e {
        Effect::Check { run, .. }
        | Effect::Publish { run, .. }
        | Effect::Observe { run }
        | Effect::Cancel { run }
        | Effect::Checkpoint { run, .. } => s.runs.get(run).is_some_and(|r| r.issue == issue),
        Effect::Launch { issue: id, .. }
        | Effect::Pr { issue: id, .. }
        | Effect::Gate { issue: id, .. }
        | Effect::Merge { issue: id, .. } => *id == issue,
        Effect::Release(_) => false,
    });
    let (operation, effect) = pending.next()?;
    if pending.next().is_some()
        || !matches!(effect,Effect::Check{run:n,parent} if *n==run && parent==&i.head)
    {
        return None;
    }
    Some(Review {
        project: s.project.clone(),
        version: s.version,
        issue,
        revision: i.revision,
        intent_digest: i.digest.clone(),
        task: r.key.clone(),
        run,
        predecessor,
        operation: operation.clone(),
        head: i.head.clone(),
        source_ref: format!("refs/heads/factory/task-{issue}-{run}"),
        feedback_digest: hash(feedback),
        evidence,
        observed_at,
    })
}

/// Local CLI only. No provider credentials or evidence values come from a tool call.
pub fn inspect(
    path: &Path,
    policy: &Policy,
    run: u64,
    candidate: &str,
    pr: u64,
) -> Result<Value, String> {
    let s = Store::release_snapshot(path, policy)?;
    let r = s.runs.get(&run).ok_or(HOLD)?;
    let i = &s.issues[&r.issue];
    if s.project != "brados-live" {
        return Err(HOLD.into());
    }
    let at = now()?;
    let evidence = inclusion::inspect(
        policy,
        r.issue,
        run,
        r.parent.ok_or(HOLD)?,
        &i.head,
        candidate,
        pr,
    )
    .ok_or(HOLD)?;
    let record = review(&s, run, evidence, at).ok_or(HOLD)?;
    let alarm = crate::failures::status(path, None, 1);
    if !missing(&alarm, &record, now()?) {
        return Err(HOLD.into());
    }
    Ok(json!(record))
}

fn missing(health: &Value, r: &Review, at: u64) -> bool {
    let alarm = &health["active"][format!("poll/{}", r.operation)];
    health["stale"] == false
        && alarm["isolated"] == true
        && alarm["fault"] == "GithubSourceMissing"
        && alarm["at"]
            .as_u64()
            .is_some_and(|t| at.checked_sub(t).is_some_and(|age| age <= 720))
}

fn load<T: serde::de::DeserializeOwned>(path: &Path) -> Option<T> {
    let metadata = path.symlink_metadata().ok()?;
    if !metadata.is_file() || metadata.len() > 32768 {
        return None;
    }
    serde_json::from_reader(File::open(path).ok()?).ok()
}

fn current(db: &Store, registry: &Path, health: &Value) -> Option<Review> {
    let r: Review = load(&registry.with_extension("inclusion.json"))?;
    let s = db.snapshot().ok()?;
    let at = now().ok()?;
    if db.incident().ok()?.is_some()
        || !missing(health, &r, at)
        || review(&s, r.run, r.evidence.clone(), r.observed_at)? != r
        || db.assigned_head(r.run).ok()? != r.head
        || db.assigned_head(r.predecessor).ok()? != r.head
        || !db
            .service_outstanding()
            .ok()?
            .iter()
            .any(|(k, e)| k == &r.operation && s.pending.get(k) == Some(e))
    {
        return None;
    }
    Some(r)
}

pub fn attach(db: &Store, registry: &Path, result: &mut Value) {
    let Some(r) = current(db, registry, &result["executor"]) else {
        return;
    };
    if result["version"] != r.version {
        return;
    }
    if let Some(rows) = result["blockers"].as_array_mut() {
        if let Some(row) = rows
            .iter_mut()
            .find(|v| v["operation"] == r.operation && v["kind"] == "CheckPoll")
        {
            row["independent_inclusion"] = json!({"fresh":fresh(&r),"review":r,"review_digest":hash(&r),"decision_required":"Compare the original intent and all remaining QA and delivery requirements. Only a separate registered owner decision can cancel as superseded. No issue merge or delivery credit."});
        }
    }
}

fn fresh(r: &Review) -> bool {
    now()
        .ok()
        .and_then(|at| at.checked_sub(r.observed_at))
        .is_some_and(|age| age <= 600)
}

pub fn retire(
    db: &mut Store,
    path: &Path,
    registry: &Path,
    mut args: Value,
) -> Result<Value, String> {
    let id = string(&mut args, "request_id", true)?;
    let version = number(&mut args, "expected_version")?;
    let issue = number(&mut args, "issue")?;
    let run = number(&mut args, "run")?;
    let digest = string(&mut args, "review_digest", true)?;
    end(args)?;
    if id != format!("retire-{digest}")
        || digest.len() != 64
        || !digest.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(INVALID.into());
    }
    let approved: Approval = load(&registry.with_extension(format!("{id}.json"))).ok_or(HOLD)?;
    let r = &approved.review;
    if approved.disposition != DISPOSITION
        || approved.owner_decision.trim().is_empty()
        || r.issue != issue
        || r.run != run
        || r.version != version
        || hash(r) != digest
    {
        return Err(HOLD.into());
    }
    if db.mailbox_status(SOURCE, &id)?.is_none() {
        let health = crate::failures::status(path, None, 1);
        if !fresh(r) || current(db, registry, &health).as_ref() != Some(r) {
            return Err(HOLD.into());
        }
    }
    // Existing cancellation has a transactional version guard, retracts the
    // sole Check and never changes delivery or release receipts.
    enqueue(db, id, version, Command::Cancel(issue))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::inclusion_fixtures::*;
    use dev_cli::factory::{Phase, Report};
    use std::fs;
    #[test]
    fn exact_registered_disposition_is_once_only_and_never_delivery() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("state.db");
        let registry = dir.path().join("approvals.json");
        let preview = registry.with_extension("inclusion.json");
        let mut db = Store::open(&path, policy()).unwrap();
        db.service_init("fixture").unwrap();
        let at = now().unwrap();
        let mut start = agree(1);
        start.at = at;
        let head = "a".repeat(40);
        let candidate = "b".repeat(40);
        let tree = "c".repeat(40);
        if let Command::Agree { head: h, .. } = &mut start.command {
            *h = head.clone()
        }
        db.apply(&start).unwrap();
        let apply = |db: &mut Store, actor, command| {
            let version = db.snapshot().unwrap().version;
            db.apply(&Envelope {
                actor,
                command,
                expected: Some(version),
                id: version.to_string(),
                at,
                ..agree(1)
            })
            .unwrap();
        };
        for (run, report) in [
            (1, Report::Plan(plan())),
            (2, Report::Blocked("audit".into())),
            (3, Report::Submitted),
        ] {
            db.service_claim().unwrap().unwrap();
            apply(&mut db, Actor::Provider, Command::Observe { run, report });
            if run == 2 {
                apply(
                    &mut db,
                    Actor::Dot,
                    Command::Resolve {
                        issue: 1,
                        key: Some("a".into()),
                        reason: format!("Audit {candidate} tree {tree} parent {head}"),
                    },
                );
            }
        }
        let (key, _) = db.service_claim().unwrap().unwrap();
        let mut peer = agree(2);
        peer.at = at;
        db.apply(&peer).unwrap();
        let s = db.snapshot().unwrap();
        let evidence = Inclusion {
            candidate,
            tree,
            pr: 9,
            base: "d".repeat(40),
            pr_head: "e".repeat(40),
            merge: "f".repeat(40),
            integration: "0".repeat(40),
            checks: [
                "Factory safety (TLC and Rust)",
                "Validate (typecheck + lint + test + architecture)",
                "Cloud Run tooling contracts",
                "Production Cloud Run container",
                "Credential-free Firestore integration",
            ]
            .map(String::from)
            .into(),
        };
        let r = review(&s, 3, evidence.clone(), at).unwrap();
        let mut bad = s.clone();
        bad.paused.insert(1);
        assert!(review(&bad, 3, evidence.clone(), at).is_none());
        bad = s.clone();
        bad.feedback.clear();
        assert!(review(&bad, 3, evidence.clone(), at).is_none());
        bad = s.clone();
        bad.pending.insert(
            "merge".into(),
            Effect::Merge {
                issue: 1,
                head: head.clone(),
                base: head.clone(),
                pr: "7".into(),
            },
        );
        assert!(review(&bad, 3, evidence.clone(), at).is_none());
        bad = s.clone();
        bad.attention.insert(3);
        assert!(review(&bad, 3, evidence.clone(), at).is_none());
        assert!(!fresh(&review(&s, 3, evidence.clone(), at - 601).unwrap()));
        let mut incomplete = evidence.clone();
        incomplete.checks.clear();
        assert!(review(&s, 3, incomplete, at).is_none());
        let digest = hash(&r);
        let id = format!("retire-{digest}");
        let file = registry.with_extension(format!("{id}.json"));
        let args = json!({"issue":1,"run":3,"request_id":id,"expected_version":s.version,"review_digest":digest});
        let call = |db: &mut Store, a: Value| retire(db, &path, &registry, a);
        let approval =
            json!({"review":r,"owner_decision":"fixture-owner","disposition":DISPOSITION});
        let health = rusqlite::Connection::open(path.with_extension("health.sqlite")).unwrap();
        health.execute_batch("CREATE TABLE health(id INTEGER PRIMARY KEY,data TEXT); CREATE TABLE history(seq INTEGER PRIMARY KEY,at INTEGER,scope TEXT,fault TEXT,strikes INTEGER);").unwrap();
        let fault = |name: &str| {
            let v = json!({"heartbeat":at,"last_completion":null,"busy_since":null,"cursor":null,"issues":{format!("poll/{key}"):{"fault":name,"since":at,"at":at,"strikes":3,"isolated":true,"pause":false}}});
            health
                .execute("insert or replace into health values(1,?)", [v.to_string()])
                .unwrap();
            crate::failures::status(&path, None, 1)
        };
        assert!(call(&mut db, args.clone()).is_err());
        fs::write(&file, approval.to_string()).unwrap();
        assert!(call(&mut db, args.clone()).is_err());
        fs::write(&preview, json!(r).to_string()).unwrap();
        fault("GithubNotFoundOrHidden");
        assert!(call(&mut db, args.clone()).is_err());
        let h = fault("GithubSourceMissing");
        let mut view = json!({"executor":h,"version":s.version,"blockers":[{"operation":key,"kind":"CheckPoll"}]});
        attach(&db, &registry, &mut view);
        assert_eq!(
            view["blockers"][0]["independent_inclusion"]["review_digest"],
            digest
        );
        for (field, value) in [
            ("run", json!(2)),
            ("expected_version", json!(0)),
            ("issue", json!(2)),
            ("request_id", json!("spoof")),
        ] {
            let mut other = args.clone();
            other[field] = value;
            assert!(call(&mut db, other).is_err());
        }
        let mut wrong = approval.clone();
        wrong["review"]["evidence"]["pr"] = json!(8);
        fs::write(&file, wrong.to_string()).unwrap();
        assert!(call(&mut db, args.clone()).is_err());
        assert!(!db.consume().unwrap());
        assert_eq!(s, db.snapshot().unwrap());
        let mut no_owner = approval.clone();
        no_owner["owner_decision"] = json!(" ");
        fs::write(&file, no_owner.to_string()).unwrap();
        assert!(call(&mut db, args.clone()).is_err());
        fs::write(&file, approval.to_string()).unwrap();
        assert_eq!(call(&mut db, args.clone()).unwrap()["status"], "queued");
        assert_eq!(call(&mut db, args.clone()).unwrap()["status"], "queued");
        // Race a new owner hold against a queued, previously valid decision.
        let copy = dir.path().join("race.db");
        db.backup(&copy).unwrap();
        let mut race = Store::open_existing(&copy, policy()).unwrap();
        apply(
            &mut race,
            Actor::Dot,
            Command::Hold {
                issue: 1,
                reason: "owner hold".into(),
            },
        );
        let held = race.snapshot().unwrap();
        assert_eq!(race.consume().unwrap_err(), "rejected input: stale version");
        assert!(!race.consume().unwrap());
        assert_eq!(race.snapshot().unwrap(), held);
        assert!(held.paused.contains(&1));
        assert_eq!(held.issues[&1].phase, Phase::Active);
        race.verify_replay().unwrap();
        assert!(db.consume().unwrap());
        assert!(!db.consume().unwrap());
        let after = db.snapshot().unwrap();
        assert_eq!(after.issues[&1].phase, Phase::Cancelled);
        assert_eq!(after.issues[&2], s.issues[&2]);
        assert_eq!(after.ledger, s.ledger);
        assert_eq!(after.runs, s.runs);
        let mut pending = s.pending.clone();
        pending.remove(&key);
        assert_eq!(after.pending, pending);
        assert_eq!(call(&mut db, args).unwrap()["status"], "applied");
        assert_eq!(after, db.snapshot().unwrap());
        db.verify_replay().unwrap();
    }
}
