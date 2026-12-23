//! Require a matching private host denial and a retired bound launch.
use super::*;
use std::io::{Read, Seek, SeekFrom};

// Exact run, source and question digest of the verified denial predating
// the structured signal. Other prerequisite requests remain with Dot.
const ARCHIVED: &str = "63217339cab99f715e383522803f3cd11c94a8f5194903a3e4bb13fece088b6e";
pub(super) const FEEDBACK: &str = "The host confirmed loss of the prior guest. Check the prior private checkpoint and current refs. Preserve scope, verify integration and rerun outstanding QA on the exact staged tree with this assignment's fresh guest. Never reuse a retired lease or record a missing check as passed.";

pub(super) fn matches_loss(why: &str, run: u64, head: &str, digest: &str) -> bool {
    match why {
        decisions::MISSING => hash(&(run, head, digest)) == ARCHIVED,
        "Codex reported a blocker" => digest == hash(&format!("VM_LOST {head} unpublished")),
        _ => false,
    }
}

// Only complete records from a bounded tail. Missing evidence fails closed.
fn denied(mut log: File, run: u64) -> std::io::Result<bool> {
    let len = log.metadata()?.len();
    let offset = len.saturating_sub(4 * 1024 * 1024);
    log.seek(SeekFrom::Start(offset))?;
    let mut data = Vec::new();
    log.take(len - offset).read_to_end(&mut data)?;
    let prefix = format!("VM QA run={run} reason=");
    Ok(data.split_inclusive(|b| *b == b'\n')
        .skip(usize::from(offset > 0))
        .any(|line| {
            let Some((kind, value)) = std::str::from_utf8(line)
                .ok()
                .and_then(|l| l.strip_suffix('\n'))
                .and_then(|l| l.strip_prefix(&prefix))
                .and_then(|s| s.split_once(" remaining_s="))
            else { return false };
            matches!(kind, "vm_revoked" | "vm_expired" | "vm_budget" | "vm_checkpoint")
                && value.parse::<u64>().is_ok_and(|s| s <= 7200)
        }))
}

pub(super) fn verified(db: &Store, s: &Snapshot, run: u64, why: &str) -> Option<String> {
    let head = s.assigned_sources.get(&run)?;
    let digest = hash(&db.question(run).ok()??);
    (matches_loss(why, run, head, &digest)
        && db.check_retry_launch(s, run, head).is_ok()
        && File::open(Path::new(identity::ROOT).join("logs/executor.err"))
            .and_then(|f| denied(f, run))
            .unwrap_or(false))
    .then_some(digest)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn guest_question_and_host_denial_must_match_the_run() {
        let sha = "a".repeat(40);
        let digest = hash(&format!("VM_LOST {sha} unpublished"));
        assert!(matches_loss("Codex reported a blocker", 1, &sha, &digest));
        assert!(!matches_loss(decisions::MISSING, 1, &sha, &digest));
        assert!(!matches_loss(decisions::CHOICE, 1, &sha, &digest));
        let mut log = tempfile::tempfile().unwrap();
        writeln!(log, "VM QA run=32 reason=vm_revoked remaining_s=5780").unwrap();
        writeln!(log, "VM QA run=3 reason=guest_failed remaining_s=20").unwrap();
        writeln!(log, "note VM QA run=3 reason=vm_expired remaining_s=0").unwrap();
        write!(log, "VM QA run=3 reason=vm_budget remaining_s=0").unwrap();
        assert!(!denied(log.try_clone().unwrap(), 3).unwrap());
        assert!(denied(log, 32).unwrap());
    }
}
