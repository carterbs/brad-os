//! Compare every private artifact read in TLC with the production release gate.
use dev_cli::factory::store::artifact_visible;
use std::{collections::BTreeSet, error::Error, fs, path::Path};

pub(super) fn verify(path: &Path) -> Result<(), Box<dyn Error>> {
    let mut seen = BTreeSet::new();
    let mut available = BTreeSet::new();
    let mut retired_hidden = false;
    for state in fs::read_to_string(path)?.split("State ").skip(1) {
        if state.contains("answer = \"Unread\"") {
            continue;
        }
        let verified = state.contains("stage = \"Verified\"");
        let satisfied = verified || state.contains("stage = \"Satisfied\"");
        let matches = |fault: &str| !state.contains(&format!("\"{fault}\""));
        let successor = state.contains("generation = 2");
        let requested_second = state.contains("requested = 2");
        let gates = [
            verified,
            matches("issue"),
            matches("revision"),
            matches("head"),
            requested_second == successor && matches("run"),
            satisfied && matches("task"),
            matches("pr"),
            matches("digest"),
        ];
        let visible = state.contains("answer = \"Available\"");
        if visible == state.contains("answer = \"Hidden\"") || artifact_visible(gates) != visible {
            return Err(format!("artifact read mismatch: {state}").into());
        }
        if visible {
            available.insert(successor);
        }
        retired_hidden |=
            successor && !requested_second && verified && state.contains("faults = {}") && !visible;
        seen.insert(gates);
    }
    // Both values of each gate, including each single-fault denial.
    if available.len() != 2 || !retired_hidden || seen.len() != 256 {
        return Err("missing private artifact read decisions".into());
    }
    println!("All 256 artifact gate combinations match production");
    Ok(())
}
