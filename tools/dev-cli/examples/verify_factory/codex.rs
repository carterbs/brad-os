//! Compare every populated TLC observation with the production stop gate.
//! The domain starts after thread/read classification. Mismatched identities,
//! interrupted turns and contradictory evidence all classify as Uncertain.
use dev_cli::factory::{
    codex::{Ownership, Signal},
    Report,
};
use std::{collections::BTreeSet, error::Error, fs, path::Path};

pub fn verify(dump: &Path) -> Result<(), Box<dyn Error>> {
    let contents = fs::read_to_string(dump)?;
    let mut seen = BTreeSet::new();
    let mut checked = 0;
    for line in contents.lines() {
        let Some(fields) = line.strip_prefix(r"/\ decision = <<") else {
            continue;
        };
        if fields == ">>" {
            continue; // No authoritative read yet.
        }
        let row = fields
            .strip_suffix(">>")
            .ok_or("invalid Codex observation")?
            .split(", ")
            .collect::<Vec<_>>();
        let &[identity, input, stopped, expected] = row.as_slice() else {
            return Err(format!("invalid Codex vector {line}").into());
        };
        let signal = match input {
            "\"Submitted\"" => Signal::Submitted,
            "\"Blocked\"" => Signal::Blocked("untrusted reason".into()),
            "\"Running\"" => Signal::Running,
            "\"Attention\"" => Signal::Attention("waiting"),
            "\"Uncertain\"" | "\"Interrupted\"" | "\"Conflict\"" => Signal::Uncertain("no proof"),
            _ => return Err(format!("unexpected signal {input}").into()),
        };
        let signal = match identity {
            "TRUE" => signal,
            "FALSE" => Signal::Uncertain("stale identity"),
            _ => return Err("invalid identity match".into()),
        };
        let ownership = match stopped {
            "TRUE" => Ownership::Stopped,
            "FALSE" => Ownership::Unresolved,
            _ => return Err("invalid stop evidence".into()),
        };
        let actual = signal.report(ownership);
        if !matches!(
            (expected, &actual),
            ("\"Unknown\"", Report::Unknown)
                | ("\"Submitted\"", Report::Submitted)
                | ("\"Blocked\"", Report::Blocked(_))
        ) {
            return Err(format!("Codex mismatch for {line}, Rust returned {actual:?}").into());
        }
        seen.insert((identity, input, stopped));
        checked += 1;
    }
    if checked != 312 || seen.len() != 28 {
        return Err(format!(
            "incomplete Codex coverage: {checked} observations, {} inputs",
            seen.len()
        )
        .into());
    }
    println!("All {checked} Codex observations match the production gate across 28 inputs");
    Ok(())
}

/// Translate the finite wire vocabulary only. All expected answers come from TLC.
pub fn verify_reads(dump: &Path) -> Result<(), Box<dyn Error>> {
    use dev_cli::factory::codex::classify;
    use serde_json::json;
    let mut seen = BTreeSet::new();
    let contents = fs::read_to_string(dump)?;
    // TLC wraps long tuples over multiple lines.
    for block in contents.split("observation = <<").skip(1) {
        let (line, _) = block.split_once(">>").ok_or("invalid read vector")?;
        let row = line
            .split(',')
            .map(|s| s.trim().trim_matches('"'))
            .collect::<Vec<_>>();
        let &[identity, thread, turn, error, full, answer, expected] = row.as_slice() else {
            return Err("invalid read fields".into());
        };
        if !seen.insert([identity, thread, turn, error, full, answer]) {
            return Err("duplicate read vector".into());
        }
        let status = match thread {
            "Idle" => json!({"type":"idle"}),
            "Running" => json!({"type":"active","activeFlags":[]}),
            "Approval" => json!({"type":"active","activeFlags":["waitingOnApproval"]}),
            "Input" => json!({"type":"active","activeFlags":["waitingOnUserInput"]}),
            "Unloaded" => json!({"type":"notLoaded"}),
            "SystemError" => json!({"type":"systemError"}),
            _ => return Err("unknown thread".into()),
        };
        let state = match turn {
            "Completed" => "completed",
            "InProgress" => "inProgress",
            "Interrupted" => "interrupted",
            "Failed" => "failed",
            _ => return Err("unknown turn".into()),
        };
        let mut message = json!({"type":"agentMessage","id":"a","phase":"final_answer","text":r#"{"outcome":"submitted","reason":""}"#});
        let mut items = vec![];
        match answer {
            "Submit" | "Missing" => {}
            "Block" => message["text"] = json!(r#"{"outcome":"blocked","reason":"missing input"}"#),
            "Malformed" => message["text"] = json!("done"),
            "Commentary" => message["phase"] = json!("commentary"),
            "Conflict" => {
                items.push(message.clone());
                message["id"] = json!("b");
                message["text"] = json!(r#"{"outcome":"blocked","reason":"conflict"}"#);
            }
            _ => return Err("unknown answer".into()),
        }
        if answer != "Missing" {
            items.push(message)
        }
        let mut snapshot = json!({"id":"t","status":status,"turns":[{
            "id":"u","status":state,"error":if error=="TRUE"{json!({"message":"failure"})}else{json!(null)},
            "itemsView":if full=="TRUE"{"full"}else{"summary"},"items":items
        }]});
        match identity {
            "Match" => {}
            "WrongThread" => snapshot["id"] = json!("other"),
            "WrongTurn" => snapshot["turns"][0]["id"] = json!("other"),
            "Duplicate" => {
                let duplicate = snapshot["turns"][0].clone();
                snapshot["turns"].as_array_mut().unwrap().push(duplicate);
            }
            "Superseded" => {
                snapshot["turns"]
                    .as_array_mut()
                    .unwrap()
                    .push(json!({"id":"newer"}));
            }
            _ => return Err("unknown identity".into()),
        }
        let actual = match classify(&snapshot, "t", "u") {
            Signal::Submitted => "Submitted",
            Signal::Blocked(_) => "Blocked",
            Signal::Running => "Running",
            Signal::Attention(_) => "Attention",
            Signal::Uncertain(_) => "Uncertain",
        };
        if actual != expected {
            return Err(format!("read mismatch {line}: Rust returned {actual}").into());
        }
    }
    if seen.len() != 2880 {
        return Err(format!("incomplete read vectors: {}", seen.len()).into());
    }
    println!(
        "All {} TLC thread reads match the production Codex classifier",
        seen.len()
    );
    Ok(())
}
