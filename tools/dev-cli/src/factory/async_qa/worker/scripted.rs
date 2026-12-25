//! Host-run exact-tree verification. The candidate model never receives the
//! lease, the trusted journey bytes, or write access to the evidence directory.
use super::*;
use crate::factory::{
    codex::{socket::Socket, Binding},
    vm::{supervisor::candidate, Lease},
};
use sha2::{Digest, Sha256};
use std::io::Read;
use std::process::Stdio;

mod receipts;
pub(in crate::factory) use receipts::read_receipts;

#[cfg(test)]
mod tests;

pub(in crate::factory) struct ScriptedJourney<'a> {
    pub deployment: &'a Path,
    pub evidence_root: &'a Path,
    pub swift: &'a [u8],
    pub brados_core: bool,
}

pub struct ScriptedRun {
    root: PathBuf,
    commit: String,
    tree: String,
    qa_run: u64,
    broker_run: u64,
    success: bool,
}

impl ScriptedRun {
    pub fn directory(&self) -> PathBuf {
        self.root.join("proof")
    }
    pub fn transcript(&self) -> PathBuf {
        self.root.join("factory-vm.log")
    }
    pub fn succeeded(&self) -> bool {
        self.success
    }
    pub fn commit(&self) -> &str {
        &self.commit
    }
    pub fn tree(&self) -> &str {
        &self.tree
    }
    pub fn qa_run(&self) -> u64 {
        self.qa_run
    }
    pub fn broker_run(&self) -> u64 {
        self.broker_run
    }
}

impl Running<Lease, Binding> {
    /// Confirm guest teardown before using the same lease for a scripted run.
    /// The supervisor revalidates this enrollment before and after the command.
    /// A successful exit here still needs independent receipt and CI validation.
    pub(in crate::factory) fn run_scripted(
        &self,
        journey: ScriptedJourney<'_>,
        enrollment: &candidate::Enrollment,
        socket: &mut Socket,
    ) -> Result<ScriptedRun, String> {
        let lease = &self._registration;
        let batch = &self.prepared.batch;
        if lease.simulator().is_none()
            || self.turn.run() != enrollment.id()
            || batch.run != enrollment.qa_run()
            || batch.commit != enrollment.commit()
            || batch.tree != enrollment.tree()
        {
            return Err("scripted QA requires the same registered candidate lease".into());
        }
        let executable = runtime(journey.deployment)?;
        let pool = journey.deployment.join("private/vm");
        if !crate::factory::vm::qualified(&pool) {
            return Err("candidate QA VM pool is no longer qualified".into());
        }
        socket.close_candidate_simulator(&self.turn)?;
        self.prepared.script(
            journey.evidence_root,
            &executable,
            journey.swift,
            lease.credential(),
            enrollment.id(),
            journey.brados_core,
            || {
                candidate::status(&pool, enrollment, &self.turn)
                    .map_err(|_| "candidate QA no longer owns its broker lease".into())
            },
        )
    }
}

fn runtime(deployment: &Path) -> Result<PathBuf, String> {
    let exe = deployment.join("bin/factory-vm");
    let meta = exe
        .symlink_metadata()
        .map_err(|_| "trusted factory-vm executable unavailable")?;
    if !exe.is_absolute()
        || exe.canonicalize().ok().as_ref() != Some(&exe)
        || !meta.is_file()
        || meta.uid() != rustix::process::geteuid().as_raw()
        || meta.mode() & 0o022 != 0
        || meta.mode() & 0o111 == 0
    {
        return Err("unqualified factory-vm executable".into());
    }
    Ok(exe)
}

fn proof_source(proof: &Path, tree: &str, journey: &[u8]) -> Result<(), String> {
    let mut text = String::new();
    File::open(proof.join("source.txt"))
        .and_then(|file| file.take(256).read_to_string(&mut text))
        .map_err(|_| "scripted QA returned no source attestation")?;
    let mut lines = text.lines();
    let journey_sha = format!("{:x}", Sha256::digest(journey));
    if lines.next() != Some(tree)
        || lines.next() != Some(journey_sha.as_str())
        || !lines.next().is_some_and(|digest| {
            digest.len() == 64
                && digest
                    .bytes()
                    .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
        })
        || lines.next().is_some()
    {
        return Err("scripted QA source attestation did not match".into());
    }
    Ok(())
}

impl Prepared {
    #[allow(clippy::too_many_arguments)]
    fn script(
        &self,
        evidence_root: &Path,
        executable: &Path,
        journey: &[u8],
        credential: &str,
        broker_run: u64,
        brados_core: bool,
        check_owner: impl Fn() -> Result<(), String>,
    ) -> Result<ScriptedRun, String> {
        self.verify()?;
        let evidence = Pin::open(evidence_root)?;
        if evidence_root.starts_with(self.job.path())
            || self.job.path().starts_with(evidence_root)
            || !(1..=128 * 1024).contains(&journey.len())
        {
            return Err("invalid scripted candidate QA inputs".into());
        }
        let run = tempfile::Builder::new()
            .prefix("candidate-proof.")
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in(evidence_root)
            .map_err(|_| "scripted evidence directory unavailable")?;
        let pin = Pin::open(run.path())?;
        let source = run.path().join("Journey.swift");
        fs::write(&source, journey).map_err(|_| "cannot save trusted QA journey")?;
        let transcript = File::create(run.path().join("factory-vm.log"))
            .map_err(|_| "cannot open private QA transcript")?;
        let proof = run.path().join("proof");
        let mut child = Command::new(executable);
        child
            .current_dir(&self.source)
            .env_clear()
            .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_NO_REPLACE_OBJECTS", "1")
            .env("BRAD_VM_LEASE", credential)
            .stdin(Stdio::null())
            .stdout(
                transcript
                    .try_clone()
                    .map_err(|_| "cannot open private QA transcript")?,
            )
            .stderr(transcript)
            .args([&source, &proof]);
        if brados_core {
            child.arg("--brados-core");
        }
        check_owner()?;
        let outcome = child.status().map_err(|_| "factory-vm failed to start")?;
        check_owner()?;
        self.verify()?;
        evidence.check()?;
        pin.check()?;
        if outcome.success() {
            proof_source(&proof, &self.batch.tree, journey)?;
        }
        Ok(ScriptedRun {
            root: run.keep(),
            commit: self.batch.commit.clone(),
            tree: self.batch.tree.clone(),
            qa_run: self.batch.run,
            broker_run,
            success: outcome.success(),
        })
    }
}
