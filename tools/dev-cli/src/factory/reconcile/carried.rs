//! An older executor verified an evidence-only commit but rejected its publication.
//! Recover it only as the first parent of a newly tested conflict proposal.
use super::*;

pub(in crate::factory) fn receipt<'a>(s: &'a Snapshot, worker: &Run, x: &Resolution) -> Option<&'a Request> {
    let publisher = x.prior?;
    let submitted = s.runs.get(&publisher)?;
    let stopped = worker.parent?;
    let successor = s.runs.get(&stopped)?;
    let i = s.issues.get(&worker.issue)?;
    let receipt = s.recheck_receipt(submitted.parent)?;
    let carry = receipt.revision_carry.as_ref()?;
    (x.intermediate.is_none()
        && x.verification_method.is_some()
        && x.tip != i.head
        && receipt.issue == worker.issue
        && receipt.intent == i.digest
        && receipt.pr.is_some()
        && receipt.pr == i.pr
        && receipt.candidate == i.head
        && carry.task == worker.key
        && carry.previous_revision.checked_add(1) == Some(i.revision)
        && i.tasks.get(&worker.key)?.spec.paths == BTreeSet::from([CARRY_CONTRACT.into()])
        && submitted.issue == worker.issue
        && submitted.key == worker.key
        && submitted.revision == i.revision
        && submitted.phase == RunPhase::Stopped("Submitted".into())
        && submitted.stopped.is_some()
        && submitted.quarantine.is_none()
        && !s.attention.contains(&publisher)
        && !s.recovering.contains(&publisher)
        && successor.parent == Some(publisher)
        && service::conflict::ancestor(s, worker, stopped)
        && s.feedback.get(&publisher).is_some_and(|v| v == DENIED))
    .then_some(receipt)
}

pub(in crate::factory) const DENIED: &str =
    "Unapproved diff or insufficient QA repair evidence. Preserve refs and request scope review.";

pub(in crate::factory) fn authenticate(
    tx: &rusqlite::Connection,
    s: &Snapshot,
    run: u64,
    x: &Resolution,
    retired: bool,
) -> Result<(), String> {
    let worker = s.runs.get(&run).ok_or("unknown proposal")?;
    let Some(n) = x.prior.filter(|n| {
        x.intermediate.is_none()
            && s.runs
                .get(n)
                .is_some_and(|p| p.phase == RunPhase::Stopped("Submitted".into()))
    }) else {
        return Ok(());
    };
    let original = receipt(s, worker, x).ok_or("wrong carry recovery lineage")?;
    let stopped = worker.parent.unwrap();
    for id in [n, stopped, run] {
        if retired || id != run {
            store::service::retry_launch(tx, s, id, &original.candidate)?;
        }
    }
    // The failed Publish must be the actual cause of the stopped successor.
    // Its own cause must be the verified Check for this precise candidate.
    let check = Effect::Check {
        run: n,
        parent: original.candidate.clone(),
    };
    let publish = Effect::Publish {
        run: n,
        parent: original.candidate.clone(),
        candidate: x.tip.clone(),
    };
    let guide = Command::RecoverTask {
        issue: worker.issue,
        key: worker.key.clone(),
        run: stopped,
        action: Recovery::Guide {
            rationale: service::conflict::feedback(x),
            options: None,
        },
    };
    let ok:bool=tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM outbox w JOIN inbox g ON w.cause=g.seq
         JOIN outbox r ON r.launch=? JOIN inbox f ON f.seq=r.cause
         JOIN outbox p ON p.key=json_extract(f.observed,'$.command.Receipt.key')
         JOIN inbox v ON v.seq=p.cause
         JOIN outbox c ON c.key=json_extract(v.observed,'$.command.Receipt.key')
         WHERE w.launch=? AND g.source='foreman-mcp' AND json_extract(g.observed,'$.actor')='Dot'
         AND json_extract(g.observed,'$.command')=? AND f.source='factory-service' AND v.source='factory-service'
         AND json_extract(f.observed,'$.actor')='Provider' AND json_extract(v.observed,'$.actor')='Provider'
         AND c.sent=1 AND c.retired=1 AND p.sent=1 AND p.retired=1 AND c.effect=? AND p.effect=?
         AND json_extract(f.observed,'$.command.Receipt.result.Failed')=?
         AND json_extract(v.observed,'$.command.Receipt.result.Verified.candidate')=?)",
        rusqlite::params![stopped.to_string(),run.to_string(),serde_json::to_string(&guide).unwrap(),
            serde_json::to_string(&check).unwrap(),serde_json::to_string(&publish).unwrap(),DENIED,x.tip],
        |row|row.get(0)).map_err(|_|"missing publication history")?;
    require(ok, "unverified prior Check or Publish")
}
