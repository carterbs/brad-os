//! Host composition of the durable broker lease and the independent App Server
//! turn. Both assignment records must agree before accepting worker activity.
use super::*;
use crate::factory::{
    codex::{socket::Socket, Binding},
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
                let (thread, turn) =
                    socket.launch_candidate(launch.socket_assignment(model, effort), arm)?;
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
