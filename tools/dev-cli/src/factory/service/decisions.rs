//! A worker can raise a decision. Only a trusted command can resolve it.
use super::*;

pub(super) const GUIDANCE:&str = "

For every assignment, including planning, checks, conflict resolution and recovery, if progress requires work outside approved scope, preserve your checkpoint and ask the foreman whether to authorize the prerequisite. State what is missing, the evidence, the smallest proposed work and what can resume. Do not implement or schedule it. Return blocked with a single line reason beginning exactly 'DOT: PREREQUISITE: ' (a planner supplies tasks []). In a recovery assessment use decision escalate and reason 'PREREQUISITE: ...'. An existing approved dependency with a known issue and head can still use WAIT_FOR. Routine build setup within scope is yours to fix.
Resolve merge conflicts yourself inside the authorized scope. Preserve both intended behaviors and test any changed resolution. If intent is incompatible, name the incompatible behaviors and ask which should prevail using 'DOT: INTENT_CONFLICT: ...'. Integration advancing by itself never requires new issue QA. Do not change protected branches or release settings. During recovery, check named commits, their parents and trees against integration and merged PRs. A missing branch or job alone does not mean work was lost. If the change is already integrated, report that evidence and leave reconciliation to the host. Never duplicate it.";

pub(crate) const MISSING: &str = "Missing prerequisite";
pub(crate) const CHOICE: &str = "Conflicting intent";
pub const SCOPE: &str = "Conflict scope review required: ";

/// The model checks the same disposition used to route incidents. Inputs
/// describe host-verified situations, not authority supplied in agent text.
pub fn recovery_route(event: &str) -> &'static str {
    match event {
        "clean_advance" => "gate",
        "conflict" | "promotion_conflict" => "worker",
        "lost_unpublished" => "redo_and_notify",
        "missing_prerequisite" => "ask_foreman",
        "incompatible" | "repeated_loss" => "foreman",
        _ => "foreman",
    }
}

pub fn decision_kind(question: &str) -> Option<&'static str> {
    let question = question
        .strip_prefix("Assessment requires review: ")
        .unwrap_or(question);
    [
        ("PREREQUISITE:", "missing_prerequisite"),
        ("INTENT_CONFLICT:", "incompatible"),
    ]
    .into_iter()
    .find_map(|(prefix, kind)| {
        question
            .strip_prefix(prefix)
            .filter(|body| !body.trim().is_empty())
            .map(|_| kind)
    })
}

pub(super) fn report(question: &str) -> Option<Report> {
    let kind = decision_kind(question)?;
    let reason = if recovery_route(kind) == "ask_foreman" {
        MISSING
    } else {
        CHOICE
    };
    Some(Report::Blocked(reason.to_owned()))
}

pub(in crate::factory) fn pending(i: &Issue) -> bool {
    i.tasks
        .values()
        .any(|t| matches!(&t.status, Status::Blocked(r) if r==MISSING || r==CHOICE))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_explicit_decisions_park_recovery() {
        for (q, why) in [
            ("PREREQUISITE: need importer", MISSING),
            (
                "Assessment requires review: PREREQUISITE: new schema",
                MISSING,
            ),
            ("INTENT_CONFLICT: both sides change rounding", CHOICE),
        ] {
            assert_eq!(report(q), Some(Report::Blocked(why.into())));
        }
        for q in [
            "WAIT_FOR 41 abc",
            "PREREQUISITE:  ",
            "unknown",
            "not PREREQUISITE: x",
        ] {
            assert_eq!(report(q), None);
        }
        for (event, owner) in [
            ("clean_advance", "gate"),
            ("conflict", "worker"),
            ("promotion_conflict", "worker"),
            ("lost_unpublished", "redo_and_notify"),
            ("repeated_loss", "foreman"),
            ("other", "foreman"),
        ] {
            assert_eq!(recovery_route(event), owner);
        }
    }
}
