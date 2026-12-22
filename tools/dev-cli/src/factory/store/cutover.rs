//! Offline, one-way service pin migration. Never initialize, drain or recover a project here.
use super::*;
use crate::factory::{
    agents::Agents,
    meter::RateCard,
    service::{executor_lock, identity, service_pin},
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
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rollback_sha256: Option<String>,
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
    pub(in crate::factory) fn integration_pin(&self) -> Result<String, String> {
        let a = self.agents;
        let cwd = self.workspace.canonicalize().map_err(error)?;
        let cwd = cwd.to_str().ok_or("invalid workspace")?;
        require(
            a.repo == github::BRADOS
                && a.base == github::INTEGRATION
                && a.digest == hash(&(&a.repo, &a.base, &a.endpoint, &a.roles)),
            "invalid integration agent configuration",
        )?;
        identity::verify_historical_pin(a, cwd)?;
        Ok(service_pin(cwd, &a.digest, &self.rates, self.merge))
    }

    /// Offline only. The caller must disable ingress and prove the rollback
    /// files are restorable before apply. Both effective manifests are required.
    pub fn review_or_rotate_prompt(
        &self,
        path: &Path,
        policy: Policy,
        prior: &Agents,
        backup: &Path,
        approval: Option<&str>,
    ) -> Result<PlanReceipt, String> {
        self.rotate(
            path,
            policy,
            prior,
            backup,
            approval,
            github::cutover::observe,
        )
    }

    fn rotate(
        &self,
        path: &Path,
        policy: Policy,
        prior: &Agents,
        backup: &Path,
        approval: Option<&str>,
        refs: impl FnMut() -> Result<github::cutover::Proof, String>,
    ) -> Result<PlanReceipt, String> {
        let candidate =
            identity::rewrite_prompt(prior, identity::PRIOR_PR_TEXT, identity::CURRENT_PR_TEXT)?;
        require(
            candidate.digest == self.agents.digest,
            "unapproved deployment change",
        )?;
        let previous = Cutover {
            agents: prior,
            workspace: self.workspace,
            rates: self.rates.clone(),
            merge: self.merge,
        };
        let (old, new) = (previous.integration_pin()?, self.integration_pin()?);
        require(old != new, "empty prompt transition")?;
        self.migrate(path, policy, approval, refs, old, new, Some(backup))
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
        refs: impl FnMut() -> Result<github::cutover::Proof, String>,
    ) -> Result<PlanReceipt, String> {
        let (old, new) = self.pins()?;
        self.migrate(path, policy, approval, refs, old, new, None)
    }

    #[allow(clippy::too_many_arguments)]
    fn migrate(
        &self,
        path: &Path,
        policy: Policy,
        approval: Option<&str>,
        mut refs: impl FnMut() -> Result<github::cutover::Proof, String>,
        old: String,
        new: String,
        backup: Option<&Path>,
    ) -> Result<PlanReceipt, String> {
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
        if backup.is_some() {
            require(
                state
                    .reconciliations
                    .values()
                    .all(|c| c.observed_base.is_some()),
                "unfinished reconciliation",
            )?;
        }
        let rollback = backup
            .map(|backup| {
                let resolved = backup.canonicalize().map_err(error)?;
                require(
                    resolved != path && backup.symlink_metadata().is_ok_and(|m| m.is_file()),
                    "invalid rollback file",
                )?;
                verify_standalone_backup(&resolved)?;
                // Do not create or consult SQLite sidecars for the verified
                // standalone copy, even if its header retains WAL mode.
                let mut uri = String::from("file:");
                for b in resolved.to_str().ok_or("invalid rollback path")?.bytes() {
                    use std::fmt::Write;
                    if b == b'/' || b.is_ascii_alphanumeric() {
                        uri.push(char::from(b));
                    } else {
                        write!(uri, "%{b:02X}").map_err(error)?;
                    }
                }
                uri.push_str("?immutable=1");
                let conn = Connection::open_with_flags(
                    uri,
                    OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI,
                )
                .map_err(error)?;
                let copy = Store {
                    conn,
                    policy: db.policy.clone(),
                };
                copy.verify_replay()?;
                check_pin(&copy.conn, &old)?;
                let before = logical_digest(&copy.conn)?;
                let sha = file_digest(&resolved)?;
                Ok::<_, String>((resolved, before, sha))
            })
            .transpose()?;
        let proof = refs()?;
        let executable_sha256 = file_digest(&std::env::current_exe().map_err(error)?)?;
        let version = state.version;
        let digest = if let Some((rollback, logical, sha)) = &rollback {
            hash(&(
                "integration-prompt-v1",
                &path,
                &old,
                &new,
                &proof,
                &executable_sha256,
                &db.policy,
                &state,
                rollback,
                logical,
                sha,
            ))
        } else {
            hash(&(
                "integration-v2",
                &path,
                &old,
                &new,
                &proof,
                &executable_sha256,
                &db.policy,
                &state,
            ))
        };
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
        if let Some((rollback, logical, sha)) = &rollback {
            require(pinned == old, "expected the proven predecessor")?;
            require(
                logical_digest(&tx)? == *logical && file_digest(rollback)? == *sha,
                "rollback copy differs from source",
            )?;
        }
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
        require(
            verified(&tx)? == state,
            "migration changed scheduler projection",
        )?;
        if let Some((rollback, _, sha)) = &rollback {
            verify_standalone_backup(rollback)?;
            require(file_digest(rollback)? == *sha, "rollback file changed")?;
        }
        let applied = approval.is_some() || pinned == new;
        tx.commit().map_err(error)?;
        Ok(PlanReceipt {
            old,
            new,
            proof,
            executable_sha256,
            version,
            rollback_sha256: rollback.map(|(_, _, sha)| sha),
            approval: digest,
            applied,
        })
    }
}

fn verify_standalone_backup(path: &Path) -> Result<(), String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let meta = path.symlink_metadata().map_err(error)?;
        require(meta.is_file() && meta.nlink() == 1, "invalid rollback file")?;
    }
    for suffix in ["-wal", "-journal"] {
        let mut name = path.as_os_str().to_os_string();
        name.push(suffix);
        require(
            Path::new(&name)
                .symlink_metadata()
                .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound),
            "rollback copy must be a standalone database",
        )?;
    }
    Ok(())
}
fn file_digest(path: &Path) -> Result<String, String> {
    let mut file = std::fs::File::open(path).map_err(error)?;
    let mut hasher = Sha256::new();
    std::io::copy(&mut file, &mut hasher).map_err(error)?;
    Ok(format!("{:x}", hasher.finalize()))
}

// Hash schema, each row (including storage types), and row multiplicity. The
// logical image survives VACUUM INTO; checks include service/audit tables that
// need not participate in scheduler replay. No payload is returned or logged.
fn logical_digest(conn: &Connection) -> Result<String, String> {
    use rusqlite::types::ValueRef;
    fn put(h: &mut Sha256, data: &[u8]) {
        h.update((data.len() as u64).to_be_bytes());
        h.update(data);
    }
    let mut out = Sha256::new();
    let version: u32 = conn
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .map_err(error)?;
    put(&mut out, &version.to_be_bytes());
    let mut schema = conn
        .prepare("SELECT type,name,sql FROM sqlite_schema ORDER BY type,name")
        .map_err(error)?;
    let mut entries = schema.query([]).map_err(error)?;
    while let Some(entry) = entries.next().map_err(error)? {
        let kind: String = entry.get(0).map_err(error)?;
        let name: String = entry.get(1).map_err(error)?;
        let sql: Option<String> = entry.get(2).map_err(error)?;
        for field in [&*kind, &*name, sql.as_deref().unwrap_or("")] {
            put(&mut out, field.as_bytes());
        }
        if kind != "table" {
            continue;
        }
        let table = name.replace('"', "\"\"");
        let mut all = conn
            .prepare(&format!("SELECT * FROM \"{table}\""))
            .map_err(error)?;
        let cols = all.column_count();
        let mut rows = all.query([]).map_err(error)?;
        let mut digests = Vec::new();
        while let Some(row) = rows.next().map_err(error)? {
            let mut item = Sha256::new();
            for col in 0..cols {
                match row.get_ref(col).map_err(error)? {
                    ValueRef::Null => item.update([0]),
                    ValueRef::Integer(n) => {
                        item.update([1]);
                        put(&mut item, &n.to_be_bytes());
                    }
                    ValueRef::Real(n) => {
                        item.update([2]);
                        put(&mut item, &n.to_bits().to_be_bytes());
                    }
                    ValueRef::Text(s) => {
                        item.update([3]);
                        put(&mut item, s);
                    }
                    ValueRef::Blob(s) => {
                        item.update([4]);
                        put(&mut item, s);
                    }
                }
            }
            digests.push(item.finalize());
        }
        digests.sort_unstable();
        put(&mut out, &(digests.len() as u64).to_be_bytes());
        for digest in digests {
            put(&mut out, &digest);
        }
    }
    Ok(format!("{:x}", out.finalize()))
}
