//! Compare both missing and extra reservations with exact TLC output.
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

pub fn verify(dump: &Path) -> Result<(), Box<dyn Error>> {
    let mut seen = BTreeSet::new();
    for line in fs::read_to_string(dump)?
        .lines()
        .filter(|l| l.starts_with("decision"))
    {
        let row = line
            .strip_prefix("decision = <<")
            .and_then(|s| s.strip_suffix(">>"))
            .ok_or("unrecognized TLC admission state")?
            .split(", ")
            .map(str::parse::<u32>)
            .collect::<Result<Vec<_>, _>>()?;
        let &[old, new, age, global, runner, exclusive, first, second] = row.as_slice() else {
            return Err("invalid admission vector".into());
        };
        if old > 3
            || new > 3
            || age > 3
            || global > 2
            || runner > 2
            || exclusive > 1
            || !seen.insert([old, new, age, global, runner, exclusive])
        {
            return Err(format!("bad or repeated input {row:?}").into());
        }
        let mut policy = fixtures::policy();
        if exclusive == 1 {
            policy.planner.resources.insert("simulator".into());
        }
        let mut s = Snapshot::default();
        s.strict_priority = true;
        let mut resize = fixtures::agree(3);
        resize.command = Command::Capacity {
            limit: 0,
            runners: BTreeMap::new(),
        };
        resize.expected = Some(0);
        s = decide(&s, &resize, &policy)?.state;
        for (issue, priority, at) in [(2, old, 0), (1, new, u64::from(age) * policy.aging)] {
            let mut input = fixtures::agree(issue);
            input.at = at;
            if let Command::Agree { priority: p, .. } = &mut input.command {
                *p = priority as u8;
            }
            s = decide(&s, &input, &policy)?.state;
            if !s.claims().is_empty() {
                return Err(format!("dispatched during zero capacity: {row:?}").into());
            }
        }
        resize.id = "refill".into();
        resize.command = Command::Capacity {
            limit: global,
            runners: BTreeMap::from([("local".into(), runner)]),
        };
        resize.expected = Some(s.version);
        resize.at = s.now;
        let state = decide(&s, &resize, &policy)?.state;
        let expected: Vec<_> = [first, second]
            .into_iter()
            .filter(|&x| x > 0)
            .map(u64::from)
            .collect();
        let mut actual = vec![];
        for effect in state.pending.values() {
            let Effect::Launch { run, issue, .. } = effect else {
                return Err("unexpected non-launch effect".into());
            };
            if state.runs[run].issue != *issue {
                return Err("launch without matching run".into());
            }
            actual.push(*issue);
        }
        if actual != expected || state.claims().len() != expected.len() {
            return Err(format!(
                "TLC decision {row:?}, Rust launches {actual:?} and claims {:?}",
                state.claims()
            )
            .into());
        }
    }
    if seen.len() != 1152 {
        return Err(format!("incomplete admission coverage: {}", seen.len()).into());
    }
    println!(
        "All {} admission decisions match production refill",
        seen.len()
    );
    Ok(())
}
