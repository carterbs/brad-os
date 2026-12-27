//! Operator entry points for a private rehearsal and a protected candidate run.
use super::{
    evidence, journal,
    pipeline::{Consumer, Next},
    promote::{Action, Local, Progress, Remote},
    status, Coordinator, Policy,
};
use crate::factory::store::Store;
use serde_json::{json, Value};
use std::{fs, os::unix::fs::MetadataExt, path::Path};

pub(super) mod protected;

fn check(path: &Path, directory: bool) -> Result<(), String> {
    let meta = path
        .symlink_metadata()
        .map_err(|_| "missing local QA input")?;
    let tmp = Path::new("/tmp")
        .canonicalize()
        .map_err(|_| "temporary root unavailable")?;
    if !path.starts_with(&tmp)
        || path == tmp
        || path.canonicalize().ok().as_deref() != Some(path)
        || meta.uid() != rustix::process::geteuid().as_raw()
        || (directory && (!meta.is_dir() || meta.mode() & 0o777 != 0o700))
        || (!directory && (!meta.is_file() || meta.nlink() != 1 || meta.mode() & 0o022 != 0))
    {
        return Err("qualification requires private local inputs".into());
    }
    Ok(())
}

pub(super) fn run(root: &Path, maintenance: &[String], now: u64) -> Result<Value, String> {
    check(root, true)?;
    let repo = root.join("remote.git");
    let dir = root.join("candidate-qa");
    let receipts = root.join("receipts");
    let db = root.join("factory.db");
    let policy = root.join("policy.json");
    for path in [&repo, &dir, &receipts] {
        check(path, true)?;
    }
    for path in [&db, &policy] {
        check(path, false)?;
    }
    let policy: Policy =
        serde_json::from_slice(&fs::read(policy).map_err(|_| "unavailable factory policy")?)
            .map_err(|_| "invalid factory policy")?;
    policy.validate()?;
    let mut remote = Local::open(&repo)?;
    let tip = remote
        .tip("integration")?
        .ok_or("missing integration tip")?;
    let snapshot = Store::release_snapshot(&db, &policy)?;
    let consumer = Consumer {
        directory: &dir,
        repository: &repo,
        database: &db,
        policy: &policy,
        receipts: &receipts,
        maintenance: &maintenance.iter().cloned().collect(),
    };
    let next = consumer.step(&mut remote, &tip, &snapshot, now, |qa| {
        let pool = root.join("vm");
        check(&pool, true)?;
        for child in ["candidate-owners", "candidate-receipts"] {
            check(&pool.join(child), true)?;
        }
        let owner = qa
            .dispatch
            .owner
            .as_ref()
            .ok_or("missing qualification owner")?;
        if owner.qa_run() != qa.sequence {
            return Err("stale qualification owner".into());
        }
        let mut observer = Local::open(&repo)?;
        evidence::host::collect_at(
            &pool,
            qa.candidate()?,
            owner,
            repo.to_str().ok_or("invalid qualification source")?,
            |head| observer.checks_passed(head),
        )
    })?;
    report(&dir, next, "qualification", now)
}

fn report(dir: &Path, next: Next, mode: &str, now: u64) -> Result<Value, String> {
    let state = match next {
        Next::Collecting => "collecting",
        Next::Assigned(_) => "assigned",
        Next::Repair(_) => "repair",
        Next::Verify(_) => "verify",
        Next::Promotion(progress) => match progress {
            Progress::Action(Action::PublishRef(_)) => "published",
            Progress::Action(Action::OpenPull(_)) => "opened",
            Progress::Action(Action::AuthorizeMerge { .. }) => "authorized",
            Progress::Action(Action::MergePull { .. }) => "merged",
            Progress::AwaitChecks => "checks",
            Progress::Promoted(_) => "promoted",
            Progress::AwaitQa => return Err("unhandled QA state".into()),
        },
    };
    let qa = journal::read::<Coordinator>(dir)?.ok_or("missing candidate QA state")?;
    let mut result = status::summary(&qa.queue, now);
    result["mode"] = json!(mode);
    result["state"] = json!(state);
    result["candidate_id"] = json!(qa.queue.active().map(|c| c.id()));
    Ok(result)
}
