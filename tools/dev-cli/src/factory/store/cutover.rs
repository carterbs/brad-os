//! Offline, one-way service pin migration. Never initialize, drain or recover a project here.
use super::*;
use crate::factory::{
    agents::Agents,
    meter::RateCard,
    service::{executor_lock, service_pin},
};
use rusqlite::OpenFlags;
use sha2::{Digest, Sha256};
#[cfg(test)]
mod tests;

pub struct Cutover<'a> {
    pub workspace: &'a Path,
    pub agents: &'a Agents,
    pub rates: Option<RateCard>,
    pub merge: bool,
}
#[derive(Serialize)]
pub struct PlanReceipt {
    pub old: String,
    pub new: String,
    proof: github::cutover::Proof,
    pub executable_sha256: String,
    pub version: u64,
    pub approval: String,
    pub applied: bool,
}

impl Cutover<'_> {
    pub(in crate::factory) fn pins(&self) -> Result<(String, String), String> {
        let a = self.agents;
        require(
            a.repo == github::BRADOS && a.base == github::INTEGRATION,
            "expected BradOS integration manifest",
        )?;
        let cwd = self.workspace.canonicalize().map_err(error)?;
        let cwd = cwd.to_str().ok_or("invalid workspace")?;
        let pin = |base: &str| {
            service_pin(
                cwd,
                &hash(&(&a.repo, base, &a.endpoint, &a.roles)),
                &self.rates,
                self.merge,
            )
        };
        let new = pin(github::INTEGRATION);
        require(
            new == service_pin(cwd, &a.digest, &self.rates, self.merge),
            "invalid agent digest",
        )?;
        let old = pin("main");
        crate::factory::service::identity::check_pin(&a.endpoint, cwd, &old)?;
        Ok((old, new))
    }
    pub fn review_or_apply(
        &self,
        path: &Path,
        policy: Policy,
        approval: Option<&str>,
    ) -> Result<PlanReceipt, String> {
        self.run(path, policy, approval, github::cutover::observe)
    }
    fn run(
        &self,
        path: &Path,
        policy: Policy,
        approval: Option<&str>,
        mut refs: impl FnMut() -> Result<github::cutover::Proof, String>,
    ) -> Result<PlanReceipt, String> {
        let (old, new) = self.pins()?;
        let path = path.canonicalize().map_err(error)?;
        let _lock = executor_lock(&path)?;
        policy.validate()?;
        let flags = if approval.is_some() {
            OpenFlags::SQLITE_OPEN_READ_WRITE
        } else {
            OpenFlags::SQLITE_OPEN_READ_ONLY
        };
        let conn = Connection::open_with_flags(&path, flags).map_err(error)?;
        let mut db = Store { conn, policy };
        let data_version = |conn: &Connection| {
            conn.query_row("PRAGMA data_version", [], |r| r.get::<_, u64>(0))
                .map_err(error)
        };
        let initial = data_version(&db.conn)?;
        db.verify_replay()?;
        let state = db.snapshot()?;
        require(
            state.pending.is_empty()
                && state.claims().is_empty()
                && state.attention.is_empty()
                && state.recovering.is_empty()
                && state
                    .runs
                    .values()
                    .all(|r| r.stopped.is_some() && r.quarantine.is_none()),
            "drain runs, claims and effects first",
        )?;
        require(
            state.issues.iter().all(|(id, i)| {
                matches!(
                    i.phase,
                    Phase::Merged(_) | Phase::Cancelled | Phase::Verified
                ) || (state.paused.contains(id)
                    && !matches!(i.phase, Phase::Merging | Phase::Cancelling))
            }),
            "hold all open work first",
        )?;
        require(
            github::supported_checks(&db.policy.checks),
            "unsupported service checks",
        )?;
        let proof = refs()?;
        let mut exe =
            std::fs::File::open(std::env::current_exe().map_err(error)?).map_err(error)?;
        let mut hasher = Sha256::new();
        std::io::copy(&mut exe, &mut hasher).map_err(error)?;
        let executable_sha256 = format!("{:x}", hasher.finalize());
        let version = state.version;
        let digest = hash(&(
            "integration-v2",
            &path,
            &old,
            &new,
            &proof,
            &executable_sha256,
            &db.policy,
            &state,
        ));
        let tx = db
            .conn
            .transaction_with_behavior(if approval.is_some() {
                TransactionBehavior::Immediate
            } else {
                TransactionBehavior::Deferred
            })
            .map_err(error)?;
        let (stored, pinned, busy): (String, String, bool) = tx
            .query_row(
                "SELECT policy,digest,EXISTS(SELECT 1 FROM service_ingress WHERE consumed=0)
             FROM project JOIN service_config USING(singleton) WHERE singleton=1",
                [],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .map_err(error)?;
        require(
            !busy
                && !guard::quarantined(&tx)?
                && data_version(&tx)? == initial
                && verified(&tx)? == state,
            "mailbox, quarantine or concurrent change",
        )?;
        require(
            stored == serde_json::to_string(&db.policy).map_err(error)?
                && (pinned == old || pinned == new),
            "service configuration digest mismatch",
        )?;
        if let Some(review) = approval {
            require(review == digest, "stale migration approval")?;
            if pinned == old {
                require(
                    tx.execute(
                        "UPDATE service_config SET digest=? WHERE singleton=1 AND digest=?",
                        params![new, old],
                    )
                    .map_err(error)?
                        == 1,
                    "pin changed",
                )?;
            }
        }
        // A mismatch rolls the SQLite transaction back, including a staged CAS.
        require(refs()? == proof, "cutover evidence changed")?;
        let applied = approval.is_some() || pinned == new;
        tx.commit().map_err(error)?;
        Ok(PlanReceipt {
            old,
            new,
            proof,
            executable_sha256,
            version,
            approval: digest,
            applied,
        })
    }
}
