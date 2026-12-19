//! Replay every TLC wake decision through the scheduler used by MCP.
use dev_cli::factory::{wake, Phase, Status};
use std::{collections::BTreeSet, error::Error, fs, path::Path};

pub(super) fn verify(path: &Path) -> Result<(), Box<dyn Error>> {
    let mut seen = BTreeSet::new();
    // TLC wraps longer tuples across lines.
    for line in fs::read_to_string(path)?.split("State ").skip(1) {
        let (_, fields) = line.split_once("<<").ok_or("missing wake vector")?;
        let (tuple, _) = fields.split_once(">>").ok_or("invalid wake vector")?;
        let tuple = tuple.replace("TRUE", "true").replace("FALSE", "false");
        let (
            p,
            s,
            held,
            waiting,
            quarantined,
            key,
            adopted,
            consumed,
            queued,
            rejected,
            other,
            expected,
        ): (
            String,
            String,
            bool,
            bool,
            bool,
            String,
            bool,
            bool,
            bool,
            bool,
            bool,
            bool,
        ) = serde_json::from_str(&format!("[{tuple}]"))?;
        let phase = match p.as_str() {
            "Planning" => Phase::Planning,
            "Active" => Phase::Active,
            "Verified" => Phase::Verified,
            "Candidate" => Phase::Candidate,
            "Merging" => Phase::Merging,
            "Merged" => Phase::Merged(String::new()),
            "Blocked" => Phase::Blocked(String::new()),
            "Cancelling" => Phase::Cancelling,
            "Cancelled" => Phase::Cancelled,
            _ => return Err(p.into()),
        };
        let status = match s.as_str() {
            "Waiting" => Status::Waiting,
            "Ready" => Status::Ready { since: 0, seq: 1 },
            "Assigned" => Status::Assigned(1),
            "Checking" => Status::Checking(1),
            "Integrating" => Status::Integrating(1),
            "Satisfied" => Status::Satisfied(1),
            "Backoff" => Status::Backoff(1),
            "Blocked" => Status::Blocked(String::new()),
            _ => return Err(s.into()),
        };
        let proposal = match key.as_str() {
            "Standalone" | "None" => None,
            "Pending" => Some((true, false)),
            "Missing" => Some((false, false)),
            "Linked" => Some((true, true)),
            _ => return Err(key.into()),
        };
        let approvals = (key != "None").then_some((
            wake::Approval {
                adopted,
                consumed,
                rejected,
                proposal,
            },
            || Ok(queued),
        ));
        let issues = [
            (&phase, held, [(&status, waiting)]),
            (&Phase::Active, other, [(&Status::Waiting, false)]),
        ];
        if wake::needs_attention(quarantined, approvals, issues)? != expected
            || !seen.insert((
                p,
                s,
                held,
                waiting,
                quarantined,
                key,
                adopted,
                consumed,
                queued,
                rejected,
                other,
            ))
        {
            return Err(format!("mismatched or duplicate wake decision {line}").into());
        }
    }
    if seen.len() != 92160 {
        return Err(format!("only {} wake vectors", seen.len()).into());
    }
    println!("All {} wake decisions match the scheduler", seen.len());
    Ok(())
}
