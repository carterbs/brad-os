//! Durable operator ownership of candidate VM leases.

use super::*;
use crate::factory::{async_qa::journal, github::valid_sha};
use serde::{Deserialize, Serialize};
use std::{
    os::unix::fs::DirBuilderExt,
    time::{SystemTime, UNIX_EPOCH},
};

const NAMESPACE: u64 = 1 << 63;

pub(in crate::factory) fn is_id(id: u64) -> bool {
    id & NAMESPACE != 0
}

pub(in crate::factory) fn broker_id(run: u64) -> Option<u64> {
    (run != 0 && !is_id(run)).then_some(NAMESPACE | run)
}

pub(in crate::factory) fn receipt_path(root: &Path, id: u64) -> PathBuf {
    root.join("candidate-receipts").join(id.to_string())
}

fn ledger(root: &Path) -> PathBuf {
    root.join("candidate-owners")
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(in crate::factory) struct Enrollment {
    qa_run: u64,
    commit: String,
    tree: String,
    expires_at: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    plan: Option<String>,
    #[serde(skip)]
    activation: Option<[u8; 32]>,
}

impl std::fmt::Debug for Enrollment {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Enrollment")
            .field("qa_run", &self.qa_run)
            .field("commit", &self.commit)
            .field("tree", &self.tree)
            .field("expires_at", &self.expires_at)
            .finish()
    }
}

impl PartialEq for Enrollment {
    fn eq(&self, other: &Self) -> bool {
        self.plan == other.plan
            && (self.qa_run, &self.commit, &self.tree, self.expires_at)
                == (other.qa_run, &other.commit, &other.tree, other.expires_at)
    }
}

impl Eq for Enrollment {}

impl Enrollment {
    pub(in crate::factory) fn id(&self) -> u64 {
        NAMESPACE | self.qa_run
    }

    pub(in crate::factory) fn qa_run(&self) -> u64 {
        self.qa_run
    }

    pub(in crate::factory) fn commit(&self) -> &str {
        &self.commit
    }

    pub(in crate::factory) fn tree(&self) -> &str {
        &self.tree
    }

    pub(in crate::factory) fn plan_digest(&self) -> Option<&str> {
        self.plan.as_deref()
    }

    fn valid(&self) -> bool {
        broker_id(self.qa_run).is_some() && valid_sha(&self.commit) && valid_sha(&self.tree)
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Registered {
    owner: Enrollment,
    activation_digest: String,
    binding: Option<Binding>,
    revoked: bool,
}

impl Registered {
    fn active(&self, enrollment: &Enrollment, now: u64) -> bool {
        enrollment.valid()
            && self.owner == *enrollment
            && !self.revoked
            && now < enrollment.expires_at
    }
}

fn now() -> io::Result<u64> {
    Ok(SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(Error::other)?
        .as_secs())
}

fn private(directory: &Path) -> io::Result<()> {
    let meta = directory.symlink_metadata()?;
    require(
        meta.is_dir()
            && meta.mode() & 0o7777 == 0o700
            && meta.uid() == rustix::process::geteuid().as_raw()
            && directory.canonicalize()? == directory,
        "private candidate QA directory required",
    )
}

pub(in crate::factory) fn enroll(
    root: &Path,
    qa_run: u64,
    commit: &str,
    tree: &str,
) -> io::Result<Enrollment> {
    enroll_plan(root, qa_run, commit, tree, None)
}

pub(in crate::factory) fn enroll_plan(
    root: &Path,
    qa_run: u64,
    commit: &str,
    tree: &str,
    plan: Option<String>,
) -> io::Result<Enrollment> {
    register_at(root, qa_run, commit, tree, now()?, plan)
}

#[cfg(test)]
fn enroll_at(
    root: &Path,
    qa_run: u64,
    commit: &str,
    tree: &str,
    at: u64,
) -> io::Result<Enrollment> {
    register_at(root, qa_run, commit, tree, at, None)
}

fn register_at(
    root: &Path,
    qa_run: u64,
    commit: &str,
    tree: &str,
    at: u64,
    plan: Option<String>,
) -> io::Result<Enrollment> {
    private(&root.join("candidate-receipts"))?;
    let mut activation = [0; 32];
    File::open("/dev/urandom")?.read_exact(&mut activation)?;
    let owner = Enrollment {
        qa_run,
        commit: commit.to_owned(),
        tree: tree.to_owned(),
        plan,
        expires_at: at
            .checked_add(broker::LEASE_LIFETIME.as_secs())
            .ok_or(Error::other("candidate expiry overflow"))?,
        activation: Some(activation),
    };
    require(owner.valid(), "invalid candidate run or source")?;
    journal::ownership_transact(&ledger(root), |prior: Option<Registered>| {
        if let Some(record) = prior {
            if record.active(&record.owner, at)
                && record.owner.qa_run == qa_run
                && record.owner.commit == commit
                && record.owner.tree == tree
                && record.owner.plan == owner.plan
            {
                let owner = record.owner.clone();
                return Ok((record, owner));
            }
            if !record.revoked || record.owner.qa_run >= qa_run {
                return Err("candidate run already enrolled or retired".into());
            }
        }
        let record = Registered {
            owner: Enrollment {
                activation: None,
                ..owner.clone()
            },
            activation_digest: hex(&activation),
            binding: None,
            revoked: false,
        };
        Ok((record, owner))
    })
    .map_err(Error::other)
}

fn exact(prior: Option<Registered>, enrollment: &Enrollment, utc: u64) -> io::Result<Registered> {
    prior
        .filter(|record| record.active(enrollment, utc))
        .ok_or(Error::other(
            "candidate lease revoked, expired or ownership changed",
        ))
}

pub(in crate::factory) fn reserve(root: &Path, enrollment: &Enrollment) -> io::Result<Lease> {
    exact(
        journal::ownership_read(&ledger(root)).map_err(Error::other)?,
        enrollment,
        now()?,
    )?;
    let activation = enrollment
        .activation
        .as_ref()
        .ok_or(Error::other("candidate activation consumed or unavailable"))?;
    let conn = UnixStream::connect(root.join("qa.sock"))?;
    let (lease, _) = proxy_lease(request_with(conn, enrollment.id(), true, Some(activation))?)?;
    Ok(lease)
}

fn matching_binding(enrollment: &Enrollment, binding: &Binding) -> bool {
    enrollment.valid()
        && enrollment.id() == binding.run()
        && !binding.thread().trim().is_empty()
        && !binding.turn().trim().is_empty()
}

pub(in crate::factory) fn bind(
    root: &Path,
    enrollment: &Enrollment,
    binding: &Binding,
) -> io::Result<()> {
    require(
        matching_binding(enrollment, binding),
        "candidate run binding mismatch",
    )?;
    private(&receipt_path(root, enrollment.id()))?;
    journal::ownership_transact(&ledger(root), |prior: Option<Registered>| {
        let mut record = exact(prior, enrollment, now().map_err(|e| e.to_string())?)
            .map_err(|error| error.to_string())?;
        if record
            .binding
            .as_ref()
            .is_some_and(|prior| prior != binding)
        {
            return Err("candidate thread or turn changed".into());
        }
        record.binding = Some(binding.clone());
        Ok((record, ()))
    })
    .map_err(Error::other)
}

pub(in crate::factory) fn status(
    root: &Path,
    enrollment: &Enrollment,
    binding: &Binding,
) -> io::Result<()> {
    let record = exact(
        journal::ownership_read(&ledger(root)).map_err(Error::other)?,
        enrollment,
        now()?,
    )?;
    require(
        record.binding.as_ref() == Some(binding),
        "wrong candidate status owner",
    )?;
    let identity = serde_json::to_vec(binding)?;
    require(
        exchange(root, enrollment.id(), false)? == hex(&identity),
        "candidate broker binding is unconfirmed",
    )
}

/// A completed run's evidence is read using its exact durable assignment.
pub(in crate::factory) fn binding_for_proof(
    root: &Path,
    enrollment: &Enrollment,
) -> io::Result<Binding> {
    journal::ownership_read::<Registered>(&ledger(root))
        .map_err(Error::other)?
        .filter(|record| record.owner == *enrollment)
        .and_then(|record| record.binding)
        .filter(|binding| matching_binding(enrollment, binding))
        .ok_or(Error::other("no recorded candidate proof owner"))
}

pub(in crate::factory) fn revoke(root: &Path, enrollment: &Enrollment) -> io::Result<()> {
    journal::ownership_transact(&ledger(root), |prior: Option<Registered>| {
        let mut record = prior
            .filter(|record| record.owner == *enrollment)
            .ok_or("wrong candidate revocation owner")?;
        record.revoked = true;
        Ok((record, ()))
    })
    .map_err(Error::other)
}

fn observation(root: &Path, id: u64, utc: u64) -> Result<Option<Registered>, String> {
    Ok(journal::read::<Registered>(&ledger(root))?
        .filter(|r| r.owner.id() == id && r.active(&r.owner, utc)))
}

pub(super) fn observe(slot: &mut Slot, root: &Path, id: u64, at: Instant) -> bool {
    if slot.lease.until <= at {
        return false;
    }
    match now()
        .map_err(|e| e.to_string())
        .and_then(|utc| observation(root, id, utc))
    {
        // A concurrent ledger update cannot grant or extend VM access.
        Err(error) if error == journal::LOCKED => slot.wait(at),
        Ok(Some(record)) if slot.candidate.as_ref() == Some(&record.owner) => {
            match record.binding {
                None if slot.lease.binding.is_empty() => slot.wait(at),
                Some(binding) if matching_binding(&record.owner, &binding) => {
                    let Ok(identity) = serde_json::to_string(&binding) else {
                        return false;
                    };
                    if !slot.lease.binding.is_empty() && slot.lease.binding != identity {
                        return false;
                    }
                    slot.since = None;
                    if let Some(listener) = slot.listener.take() {
                        slot.lease.bind_candidate(
                            listener,
                            identity,
                            root.to_owned(),
                            id,
                            record.owner.tree,
                            record.owner.plan,
                        );
                    }
                    slot.lease.suspend(false);
                    true
                }
                _ => false,
            }
        }
        _ => false,
    }
}

pub(super) fn control(
    slots: &mut BTreeMap<u64, Slot>,
    root: &Path,
    id: u64,
    create: bool,
    activation: Option<&[u8; 32]>,
) -> io::Result<String> {
    let utc = now()?;
    let record = observation(root, id, utc)
        .map_err(Error::other)?
        .ok_or(Error::other("no active candidate owner"))?;
    if !create {
        let slot = slots
            .get(&id)
            .ok_or(Error::other("no active candidate broker"))?;
        let identity =
            serde_json::to_string(&record.binding.ok_or(Error::other("unbound candidate"))?)?;
        require(
            slot.since.is_none()
                && slot.candidate.as_ref() == Some(&record.owner)
                && slot.lease.binding == identity
                && Instant::now() < slot.lease.until,
            "unconfirmed candidate owner",
        )?;
        return Ok(hex(identity.as_bytes()));
    }

    require(
        activation.is_some_and(|bytes| hex(bytes) == record.activation_digest)
            && !slots.contains_key(&id)
            && record.binding.is_none(),
        "candidate activation refused",
    )?;
    private(&root.join("candidate-receipts"))?;
    let (mut lease, listener) = Lease::reserve()?;
    fs::DirBuilder::new()
        .mode(0o700)
        .create(receipt_path(root, id))?;
    File::open(root.join("candidate-receipts"))?.sync_all()?;
    lease.durable = true;
    let remaining = Duration::from_secs(record.owner.expires_at - utc).min(broker::LEASE_LIFETIME);
    lease.until = lease.until.min(Instant::now() + remaining);
    let credential = lease.credential().to_owned();
    slots.insert(
        id,
        Slot {
            lease,
            listener: Some(listener),
            since: Some(Instant::now()),
            candidate: Some(record.owner),
        },
    );
    Ok(credential)
}

#[cfg(test)]
mod tests;

#[cfg(test)]
pub(in crate::factory) mod test_support;
