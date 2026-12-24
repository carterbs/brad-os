//! Read-only scheduler projection. Storage supplies facts, never policy.
use super::{Phase, Status};

pub struct Approval {
    pub adopted: bool,
    pub consumed: bool,
    /// A durable or queued rejection makes this stale approval inert.
    pub rejected: bool,
    /// None is a standalone decision. Otherwise (proposal exists, linked).
    pub proposal: Option<(bool, bool)>,
}

impl Approval {
    pub(super) fn pending(
        &self,
        queued: impl FnOnce() -> Result<bool, String>,
    ) -> Result<bool, String> {
        Ok(!self.adopted
            && !self.consumed
            && !self.rejected
            && matches!(self.proposal, None | Some((true, false)))
            && !queued()?)
    }
}

pub fn needs_attention<'a, T: IntoIterator<Item = (&'a Status, bool)>>(
    quarantined: bool,
    approvals: impl IntoIterator<Item = (Approval, impl FnOnce() -> Result<bool, String>)>,
    issues: impl IntoIterator<Item = (&'a Phase, bool, T)>,
) -> Result<bool, String> {
    if quarantined {
        return Ok(true);
    }
    for (approval, queued) in approvals {
        if approval.pending(queued)? {
            return Ok(true);
        }
    }
    Ok(issues.into_iter().any(|(phase, held, tasks)| match phase {
        Phase::Merged(_) | Phase::Cancelled | Phase::Verified => false,
        Phase::Blocked(_) => true,
        Phase::Planning | Phase::Active | Phase::Candidate | Phase::Merging | Phase::Cancelling => {
            held || tasks.into_iter().any(|(status, waiting)| match status {
                Status::Blocked(_) => true,
                Status::Assigned(_) => waiting,
                Status::Waiting
                | Status::Ready { .. }
                | Status::Checking(_)
                | Status::Integrating(_)
                | Status::Satisfied(_)
                | Status::Backoff(_) => false,
            })
        }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejected_handoff_is_quiet_but_unrelated_blockers_still_wake_dot() {
        let approval = || {
            (
                Approval {
                    adopted: false,
                    consumed: false,
                    rejected: true,
                    proposal: Some((true, false)),
                },
                || Ok(false),
            )
        };
        assert!(!needs_attention(
            false,
            [approval()],
            std::iter::empty::<(&Phase, bool, std::iter::Empty<(&Status, bool)>)>(),
        )
        .unwrap());
        let blocked = Phase::Blocked("other issue".into());
        let task = Status::Blocked("reason".into());
        assert!(
            needs_attention(false, [approval()], [(&blocked, false, [(&task, false)])],).unwrap()
        );
    }
}
