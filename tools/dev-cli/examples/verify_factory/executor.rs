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
