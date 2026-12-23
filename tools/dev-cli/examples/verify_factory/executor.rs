use dev_cli::factory::service::replay_refresh;
use std::{error::Error, fs, path::Path};
pub fn verify(path: &Path) -> Result<(), Box<dyn Error>> {
    let mut seen = [false; 2];
    for line in fs::read_to_string(path)?.lines() {
        let Some(v) = line
            .trim_start_matches("/\\ ")
            .strip_prefix("decision = <<")
        else {
            continue;
        };
        let (moved, replan) = match v {
            ">>" => continue,
            "0, 0>>" => (false, false),
            "1, 1>>" => (true, true),
            _ => return Err("unexpected executor vector".into()),
        };
        if replay_refresh(moved) != replan {
            return Err("executor disagrees with TLC refresh decision".into());
        }
        seen[usize::from(moved)] = true;
    }
    if seen != [true, true] {
        return Err("missing executor decision".into());
    }
    Ok(())
}

pub fn repair(path: &Path) -> Result<(), Box<dyn Error>> {
    let mut seen = std::collections::BTreeSet::new();
    for line in fs::read_to_string(path)?.lines() {
        let Some(row) = line
            .trim_start_matches("/\\ ")
            .strip_prefix("decision = <<")
        else {
            continue;
        };
        if row == ">>" {
            continue;
        }
        let v = row
            .trim_end_matches(">>")
            .split(", ")
            .map(str::parse::<usize>)
            .collect::<Result<Vec<_>, _>>()?;
        let &[src, tests, regression, evidence, grant] = v.as_slice() else {
            return Err("invalid repair vector".into());
        };
        if usize::from(dev_cli::factory::repair_budget(
            src,
            tests,
            regression == 1,
            evidence == 1,
        )) != grant
        {
            return Err("repair admission differs from TLC".into());
        }
        seen.insert((src, tests, regression, evidence));
    }
    if seen.len() != 64 {
        return Err("incomplete repair vectors".into());
    }
    Ok(())
}
