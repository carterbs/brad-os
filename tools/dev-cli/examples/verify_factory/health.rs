// Compare every reachable decision with the actual executor policy.
use dev_cli::factory::service::health::recovery_step;
use std::{collections::BTreeSet, error::Error, fs, path::Path};

pub fn verify(path: &Path) -> Result<(), Box<dyn Error>> {
    let mut cases = BTreeSet::new();
    for line in fs::read_to_string(path)?.lines() {
        let Some(row) = line
            .trim_start_matches("/\\ ")
            .strip_prefix("decision = <<")
            .and_then(|s| s.strip_suffix(">>"))
        else {
            continue;
        };
        if row.is_empty() {
            continue;
        }
        let values = row
            .split(", ")
            .map(str::parse::<u8>)
            .collect::<Result<Vec<_>, _>>()?;
        let &[old, kind, shared, next, isolated, paused] = values.as_slice() else {
            return Err("invalid fault vector".into());
        };
        if old > 3 || kind > 2 || shared > 1 {
            return Err("invalid fault inputs".into());
        }
        let (n, i, p) = recovery_step(old, kind == 0, kind == 2, shared == 1);
        if (n, i as u8, p as u8) != (next, isolated, paused) {
            return Err(format!("executor recovery drift: {row}").into());
        }
        cases.insert((old, kind, shared));
    }
    if cases.len() != 24 {
        return Err(format!("expected 24 recovery cases, got {}", cases.len()).into());
    }
    Ok(())
}
