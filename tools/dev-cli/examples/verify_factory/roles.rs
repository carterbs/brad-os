//! Compare each TLC assignment to a real launch and its two bounded retries.
use dev_cli::factory::{agents::Role, *};
use std::{
    collections::{BTreeMap, BTreeSet},
    error::Error,
    fs,
    path::Path,
};

#[allow(dead_code)]
#[path = "../../src/factory/fixtures.rs"]
mod fixtures;

type Result<T> = std::result::Result<T, Box<dyn Error>>;

fn apply(s: &mut Snapshot, command: Command, delay: u64) -> Result<()> {
    let input = Envelope {
        source: "verify".into(),
        id: s.version.to_string(),
        actor: Actor::Provider,
        expected: Some(s.version),
        at: s.now + delay,
        schema: 1,
        command,
    };
    *s = decide(s, &input, &fixtures::policy())?.state;
    Ok(())
}

// A review needs a completed subject. Keep this verification focused on
// scheduler roles, independently of the service's higher-level plan policy.
fn setup(kind: Kind) -> Result<Snapshot> {
    let mut s = decide(
        &Snapshot::default(),
        &fixtures::agree(1),
        &fixtures::policy(),
    )?
    .state;
    if kind == Kind::Planning {
        return Ok(s);
    }
    let mut plan = fixtures::plan();
    plan.tasks[0].kind = kind;
    if kind == Kind::Review {
        plan.tasks[0].review = Some("subject".into());
        plan.tasks[0].deps.insert("subject".into());
        plan.tasks.push(Spec {
            key: "subject".into(),
            kind: Kind::Check,
            ..fixtures::spec()
        });
    }
    apply(
        &mut s,
        Command::Observe {
            run: 1,
            report: Report::Plan(plan),
        },
        0,
    )?;
    if kind == Kind::Review {
        apply(
            &mut s,
            Command::Observe {
                run: 2,
                report: Report::Submitted,
            },
            0,
        )?;
        let key = s
            .pending
            .iter()
            .find_map(|(k, e)| matches!(e, Effect::Check { run: 2, .. }).then_some(k.clone()))
            .ok_or("missing subject check")?;
        apply(
            &mut s,
            Command::Receipt {
                key,
                result: Receipt::Verified { candidate: None },
            },
            0,
        )?;
    }
    Ok(s)
}

fn verify_attempts(kind: Kind, vectors: &BTreeMap<(Kind, u8), (Role, usize)>) -> Result<()> {
    let mut s = setup(kind)?;
    let mut parent = None;
    for attempt in 1..=3 {
        let [Effect::Launch { run, spec, .. }] = s.pending.values().collect::<Vec<_>>()[..] else {
            return Err(format!("missing or duplicate {kind:?} launch {attempt}").into());
        };
        let id = *run;
        let role = Role::for_kind(spec.kind);
        if spec.kind != kind
            || vectors.get(&(kind, attempt)) != Some(&(role, 3))
            || s.runs[&id].parent != parent
            || s.claims().len() != 1
        {
            return Err(format!(
                "TLC and Rust disagree on {kind:?} attempt {attempt}, Rust role {role:?}"
            )
            .into());
        }
        let stop = Command::Observe {
            run: id,
            report: Report::Transient,
        };
        apply(&mut s, stop.clone(), 0)?;
        if !s.claims().is_empty() {
            return Err("confirmed stop retained a claim".into());
        }
        apply(&mut s, Command::Tick, 120)?;
        let active = s.claims();
        let pending = s.pending.clone();
        apply(&mut s, stop, 0)?;
        if s.claims() != active || s.pending != pending {
            return Err("stale stop changed ownership".into());
        }
        parent = Some(id);
    }
    if !s.claims().is_empty() || !s.pending.is_empty() {
        return Err("unbounded retry".into());
    }
    Ok(())
}

pub fn verify(dump: &Path) -> Result<()> {
    let mut vectors = BTreeMap::new();
    for line in fs::read_to_string(dump)?.lines() {
        let Some(row) = line.strip_prefix(r"/\ decision = <<") else {
            continue;
        };
        let fields = row
            .strip_suffix(">>")
            .ok_or("invalid role vector")?
            .split(", ")
            .collect::<Vec<_>>();
        let &[kind, generation, role] = fields.as_slice() else {
            return Err("malformed role vector".into());
        };
        let key = (
            serde_json::from_str::<Kind>(kind)?,
            generation.parse::<u8>()?,
        );
        let expected = serde_json::from_str::<Role>(role)?;
        let (prior, count) = vectors.entry(key).or_insert((expected, 0));
        if expected != *prior {
            return Err(format!("conflicting TLC role decisions for {key:?}").into());
        }
        *count += 1;
    }
    if vectors.len() != 15 {
        return Err(format!("incomplete role coverage: {}", vectors.len()).into());
    }
    for kind in [
        Kind::Planning,
        Kind::Code,
        Kind::Check,
        Kind::Review,
        Kind::Integration,
    ] {
        verify_attempts(kind, &vectors)?;
    }
    println!("All 15 role decisions match production launches and retries");
    Ok(())
}
