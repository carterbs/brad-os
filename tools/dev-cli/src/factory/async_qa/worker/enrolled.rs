//! Host composition of the durable broker lease and the independent App Server
//! turn. Both assignment records must agree before accepting worker activity.
use super::*;
use crate::factory::{
    codex::{
        socket::{CandidateLaunch, Socket},
        Binding,
    },
    vm::{supervisor::candidate, Lease},
};

pub(in crate::factory) struct EnrolledLaunch<'a> {
    pub deployment: &'a Path,
    pub enrollment: &'a candidate::Enrollment,
    pub model: &'a str,
    pub effort: &'a str,
}

impl Prepared {
    /// After the arm callback commits, reconcile a failed start by reading the
    /// existing claim. An ambiguous response never authorizes another turn.
    pub(in crate::factory) fn launch_enrolled(
        self,
        config: EnrolledLaunch<'_>,
        socket: &mut Socket,
        arm: impl FnOnce(&str) -> Result<String, String>,
        started: impl FnOnce(&Binding) -> Result<(), String>,
    ) -> Result<Running<Lease, Binding>, String> {
        let EnrolledLaunch {
            deployment,
            enrollment,
            model,
            effort,
        } = config;
        if self.batch.run != enrollment.qa_run()
            || self.batch.commit != enrollment.commit()
            || self.batch.tree != enrollment.tree()
        {
            return Err("candidate QA enrollment does not match the prepared batch".into());
        }
        let pool = deployment.join("private/vm");
        self.launch(
            |registration| {
                let mut lease = candidate::reserve(&pool, enrollment)
                    .map_err(|_| "candidate QA lease unavailable")?;
                lease
                    .register_candidate(
                        deployment,
                        registration.job,
                        registration.issue,
                        registration.run,
                        registration.head,
                        registration.tree,
                    )
                    .map_err(|_| "candidate QA simulator registration unavailable")?;
                let relay = lease
                    .simulator()
                    .ok_or("candidate QA simulator registration missing")?
                    .to_owned();
                Ok((relay, lease))
            },
            |launch| {
                let (thread, turn) = start_turn(
                    socket,
                    deployment,
                    launch.socket_assignment(model, effort),
                    arm,
                )?;
                let binding = Binding::new(enrollment.id(), thread, turn)?;
                started(&binding)?;
                candidate::bind(&pool, enrollment, &binding)
                    .map_err(|_| "candidate QA lease binding unavailable")?;
                candidate::status(&pool, enrollment, &binding)
                    .map_err(|_| "candidate QA lease binding unconfirmed")?;
                Ok(binding)
            },
        )
    }
}

/// Keep the trusted production root pinned. Tests use the same request builder
/// against an isolated operator root and a local App Server protocol peer.
fn start_turn(
    socket: &mut Socket,
    deployment: &Path,
    assignment: CandidateLaunch<'_>,
    arm: impl FnOnce(&str) -> Result<String, String>,
) -> Result<(String, String), String> {
    let operator_root = Path::new(crate::factory::service::identity::ROOT);
    if deployment == operator_root {
        return socket.launch_candidate(assignment, arm);
    }
    #[cfg(test)]
    {
        let home = std::env::var_os("HOME").ok_or("missing test home")?;
        socket.launch_candidate_test(assignment, deployment, Path::new(&home), arm)
    }
    #[cfg(not(test))]
    Err("unexpected candidate QA operator root".into())
}
