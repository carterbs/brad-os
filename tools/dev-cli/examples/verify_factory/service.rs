//! Replay every FactoryService prefix on a fresh project. No simulated DB.
//! The only external input is one synthetic provider turn and its result.
use dev_cli::factory::{agents::Agents, codex::Binding, service::Service, store::Store, *};
use rusqlite::{Connection, OpenFlags};
use std::{
    collections::{BTreeMap, BTreeSet},
    error::Error,
    fs,
    path::Path,
};
#[path = "../../src/factory/fixtures.rs"]
#[allow(dead_code)]
mod fixtures;
type Result<T> = std::result::Result<T, Box<dyn Error>>;

fn stage(conn: &Connection, input: &Envelope) -> Result<u8> {
    Ok(conn.query_row(
        "SELECT coalesce((SELECT 1 + consumed +
          EXISTS(SELECT 1 FROM inbox WHERE source=?1 AND id=?2)
          FROM service_ingress WHERE source=?1 AND id=?2),0)",
        [&input.source, &input.id],
        |r| r.get(0),
    )?)
}

fn replay(trace: &[u8], agents: &Agents) -> Result<[u8; 11]> {
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("project.db");
    let policy = fixtures::policy();
    let mut db = Store::open(&path, policy.clone())?;
    // Use the real boot sequence, but never enter the network loop.
    let boot = || {
        Service::open(
            &path,
            policy.clone(),
            agents.clone(),
            dir.path(),
            None,
            false,
        )
    };
    drop(boot()?);
    let agreement = fixtures::agree(1);
    let mut result = Envelope {
        source: "provider".into(),
        id: "finish".into(),
        actor: Actor::Provider,
        command: Command::Observe {
            run: 1,
            report: Report::Blocked("fixture".into()),
        },
        ..agreement.clone()
    };
    let session = Binding::new(1, "thread".into(), "turn".into())?.started(Model::Sol);
    let Report::Started {
        session: ref token, ..
    } = session
    else {
        unreachable!()
    };
    let mut starts = 0;
    let mut restarts = 0;
    for &action in trace {
        match action {
            1 => db.enqueue(&agreement)?,
            // Simulate losing the process immediately after Store::apply's
            // transaction, before Store::consume marks the row consumed.
            2 => {
                db.apply(&agreement)?;
            }
            3 | 11 => {
                if !db.consume()? {
                    return Err("lost mailbox entry".into());
                }
            }
            4 => {
                if !matches!(
                    db.service_claim()?,
                    Some((_, Effect::Launch { run: 1, .. }))
                ) {
                    return Err("missing planner launch".into());
                }
            }
            5 => {
                if !matches!(
                    db.service_outstanding()?.as_slice(),
                    [(_, Effect::Launch { run: 1, .. })]
                ) {
                    return Err("unclaimed or retired provider send".into());
                }
                starts += 1;
            }
            6 => {
                let key = db.launch_key(1)?.ok_or("no claimed assignment")?;
                db.bind(&key, token)?;
                db.bind(&key, token)?;
                if db.bind(&key, "conflict").is_ok() {
                    return Err("binding overwritten".into());
                }
            }
            7 => {
                let start = Envelope {
                    id: "start".into(),
                    command: Command::Observe {
                        run: 1,
                        report: session.clone(),
                    },
                    ..result.clone()
                };
                db.enqueue(&start)?;
                if !db.consume()? {
                    return Err("missing start".into());
                }
            }
            8 | 9 => {
                if action == 9 {
                    result.command = Command::Observe {
                        run: 1,
                        report: Report::Plan(fixtures::plan()),
                    };
                }
                db.enqueue(&result)?;
            }
            10 => {
                db.apply(&result)?;
            }
            12 => {
                drop(db);
                drop(boot()?);
                db = Store::open_existing(&path, policy.clone())?;
                restarts += 1;
            }
            _ => return Err("unknown service action".into()),
        }
    }
    db.verify_replay()?;
    let s = db.snapshot()?;
    let conn = Connection::open_with_flags(&path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let mail = stage(&conn, &agreement)?;
    let recorded = stage(&conn, &result)?;
    let key = if s.runs.is_empty() {
        None
    } else {
        db.launch_key(1)?
    };
    let bound = key.as_ref().map(|k| db.binding(k)).transpose()?.flatten();
    let started = s.runs.get(&1).and_then(|r| r.session.as_ref());
    if bound.as_ref().is_some_and(|v| v != token)
        || started.is_some_and(|v| Some(v) != bound.as_ref())
    {
        return Err("wrong provider identity".into());
    }
    let outcome = if recorded == 0 {
        0
    } else {
        let raw: String = conn.query_row(
            "SELECT request FROM service_ingress WHERE source=? AND id=?",
            [&result.source, &result.id],
            |r| r.get(0),
        )?;
        match serde_json::from_str::<Envelope>(&raw)?.command {
            Command::Observe {
                run: 1,
                report: Report::Blocked(_),
            } => 1,
            Command::Observe {
                run: 1,
                report: Report::Plan(_),
            } => 2,
            _ => return Err("invalid terminal report".into()),
        }
    };
    if recorded >= 2 {
        let issue = &s.issues[&1];
        if s.runs[&1].stopped.is_none()
            || !(match outcome {
                1 => matches!(issue.tasks["plan"].status, Status::Blocked(_)),
                2 => matches!(issue.tasks["a"].status, Status::Assigned(2)),
                _ => false,
            })
        {
            return Err("wrong post-stop disposition".into());
        }
    }
    // Probe duplicate delivery and a second executor claim after every prefix.
    // Replayed input must retain its original journal and mailbox position.
    for (input, prior) in [(&agreement, mail), (&result, recorded)] {
        if prior != 0 {
            db.enqueue(input)?;
            if stage(&conn, input)? != prior {
                return Err("duplicate moved mailbox".into());
            }
            if prior >= 2 {
                db.apply(input)?;
            }
        }
    }
    if db.snapshot()? != s {
        return Err("replayed input changed state".into());
    }
    if key.is_some()
        && matches!(
            db.service_claim()?,
            Some((_, Effect::Launch { run: 1, .. }))
        )
    {
        return Err("blind resend".into());
    }
    Ok([
        mail,
        key.is_some() as u8,
        starts,
        bound.is_some() as u8,
        started.is_some() as u8,
        outcome,
        recorded,
        s.recovering.contains(&1) as u8,
        s.claims().len().try_into()?,
        s.runs.len().try_into()?,
        restarts,
    ])
}

fn tuple(state: &str, name: &str) -> Result<Vec<u8>> {
    let prefix = format!(r"/\ {name} = <<");
    let body = state
        .lines()
        .find_map(|l| l.strip_prefix(&prefix))
        .and_then(|v| v.strip_suffix(">>"))
        .ok_or("invalid service vector")?;
    Ok(serde_json::from_str(&format!("[{body}]"))?)
}

pub fn verify(path: &Path) -> Result<()> {
    let agents =
        Agents::load(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml"))?;
    let mut seen = BTreeSet::new();
    for state in fs::read_to_string(path)?.split("State ").skip(1) {
        let trace = tuple(state, "trace")?;
        let expected = tuple(state, "projection")?;
        let actual =
            replay(&trace, &agents).map_err(|e| format!("service trace {trace:?}: {e}"))?;
        if actual.as_slice() != expected || !seen.insert(trace.clone()) {
            return Err(
                format!("service trace {trace:?}: TLC {expected:?}, SQLite {actual:?}").into(),
            );
        }
    }
    if seen.len() != 84 {
        return Err("incomplete service exploration".into());
    }
    println!("All 84 factory traces match SQLite and service recovery");
    Ok(())
}
