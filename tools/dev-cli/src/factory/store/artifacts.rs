//! Private, repo-relative delivery. No model-controlled path ever enters openat.
use super::*;
use base64::{engine::general_purpose::STANDARD, Engine};
use rustix::fs::{mkdirat, open, openat, Mode, OFlags};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{fs::File, io::Read, os::unix::fs::MetadataExt, path::PathBuf};
const MAX: u64 = 8 * 1024 * 1024;
const CHUNK: usize = 24 * 1024;
const BAD: &str = "artifact unavailable";
const DIR: &str = "factory-artifacts";

pub fn artifact_visible(gates: [bool; 8]) -> bool {
    gates.into_iter().all(|v| v)
}

fn directory(root: &Path, create: bool) -> Result<File, String> {
    let flags = OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::RDONLY;
    let mut fd = open(root, flags, Mode::empty()).map_err(error)?;
    for name in [".cache", DIR] {
        if create {
            match mkdirat(&fd, name, Mode::RUSR | Mode::WUSR | Mode::XUSR) {
                Ok(()) | Err(rustix::io::Errno::EXIST) => (),
                Err(e) => return Err(error(e)),
            }
        }
        fd = openat(&fd, name, flags, Mode::empty()).map_err(error)?;
    }
    Ok(fd.into())
}
fn name(run: u64, format: ArtifactFormat) -> String {
    format!(
        "run-{run}.{}",
        match format {
            ArtifactFormat::Html => "html",
            ArtifactFormat::Pdf => "pdf",
        }
    )
}
fn content(db: &Connection, run: u64, format: ArtifactFormat) -> Result<Vec<u8>, String> {
    let (root, dev, ino): (String, u64, u64) = db
        .query_row(
            "SELECT path,dev,inode FROM artifact_stage WHERE run=?",
            [run],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .map_err(error)?;
    let dir = directory(Path::new(&root), false)?;
    let file = File::from(
        openat(
            dir,
            name(run, format),
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK,
            Mode::empty(),
        )
        .map_err(error)?,
    );
    let m = file.metadata().map_err(error)?;
    require(
        m.is_file()
            && m.nlink() == 1
            && m.dev() == dev
            && m.ino() == ino
            && m.mode() & 0o077 == 0
            && (1..=MAX).contains(&m.len()),
        BAD,
    )?;
    let mut data = Vec::new();
    file.take(MAX + 1).read_to_end(&mut data).map_err(error)?;
    require(
        data.len() as u64 == m.len()
            && match format {
                ArtifactFormat::Html => std::str::from_utf8(&data).is_ok_and(|s| {
                    let s = s.trim_start().to_ascii_lowercase();
                    s.starts_with("<!doctype html>") || s.starts_with("<html")
                }),
                ArtifactFormat::Pdf => {
                    data.starts_with(b"%PDF-") && data.trim_ascii_end().ends_with(b"%%EOF")
                }
            },
        BAD,
    )?;
    Ok(data)
}

impl Store {
    pub(in crate::factory) fn stage_artifact(
        &mut self,
        run: u64,
        format: ArtifactFormat,
        repo: &Path,
    ) -> Result<PathBuf, String> {
        let root = repo.canonicalize().map_err(error)?;
        let dir = directory(&root, true)?;
        let filename = name(run, format);
        let file = File::from(
            openat(
                dir,
                &filename,
                OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW,
                Mode::RUSR | Mode::WUSR,
            )
            .map_err(error)?,
        );
        let m = file.metadata().map_err(error)?;
        self.conn
            .execute(
                "INSERT INTO artifact_stage VALUES(?,?,?,?)",
                params![run, root.to_str().ok_or(BAD)?, m.dev(), m.ino()],
            )
            .map_err(error)?;
        Ok(root.join(".cache").join(DIR).join(filename))
    }

    pub(in crate::factory) fn capture_artifact(
        &mut self,
        run: u64,
        evidence: &str,
        digest: &str,
    ) -> Result<(), String> {
        let head = self.assigned_head(run)?;
        let key = self.launch_key(run)?.ok_or(BAD)?;
        let saved = self.binding(&key)?.ok_or(BAD)?;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        let (tx, state) = guard::before(tx, &self.policy, None)?;
        let r = state.runs.get(&run).ok_or(BAD)?;
        let i = state.issues.get(&r.issue).ok_or(BAD)?;
        let format = i.intent.artifact.ok_or(BAD)?;
        require(
            i.phase == Phase::Active
                && i.head == head
                && i.revision == r.revision
                && i.pr.is_none()
                && r.session.as_ref() == Some(&saved)
                && codex::Binding::restore(&saved)?.run() == run
                && matches!(
                    r.phase,
                    RunPhase::Running | RunPhase::Unknown | RunPhase::Escalated
                )
                && r.stopped.is_none()
                && r.quarantine.is_none()
                && i.tasks.get(&r.key).is_some_and(|t| {
                    t.status == Status::Assigned(run) && t.spec.kind == Kind::Check
                })
                && !evidence.trim().is_empty()
                && evidence.len() <= 4096,
            BAD,
        )?;
        let data = content(&tx, run, format)?;
        require(digest == format!("{:x}", Sha256::digest(&data)), BAD)?;
        let media = if format == ArtifactFormat::Html {
            "text/html"
        } else {
            "application/pdf"
        };
        let meta=json!({"issue":r.issue,"run":run,"head":head,"revision":r.revision,"sha256":digest,"media_type":media,"bytes":data.len(),"evidence":evidence}).to_string();
        tx.execute(
            "INSERT INTO artifact_records VALUES(?,?) ON CONFLICT(run) DO NOTHING",
            params![run, meta],
        )
        .map_err(error)?;
        let prior: String = tx
            .query_row(
                "SELECT record FROM artifact_records WHERE run=?",
                [run],
                |r| r.get(0),
            )
            .map_err(error)?;
        require(meta == prior, "conflicting artifact")?;
        tx.commit().map_err(error)
    }

    fn delivered(
        &self,
        issue: u64,
        requested: Option<u64>,
    ) -> Result<Option<(Value, Vec<u8>)>, String> {
        let tx = self.conn.unchecked_transaction().map_err(error)?;
        require(!guard::quarantined(&tx)?, BAD)?;
        let state = verified(&tx)?;
        let i = state.issues.get(&issue).ok_or(BAD)?;
        let Some(format) = i.intent.artifact else {
            return Ok(None);
        };
        if i.phase != Phase::Verified {
            return Ok(None);
        }
        let task = i
            .tasks
            .values()
            .find(|t| t.spec.kind == Kind::Check)
            .ok_or(BAD)?;
        let run = task.last.ok_or(BAD)?;
        let r = state.runs.get(&run).ok_or(BAD)?;
        let raw: String = tx
            .query_row(
                "SELECT record FROM artifact_records WHERE run=?",
                [run],
                |r| r.get(0),
            )
            .map_err(error)?;
        let m: Value = serde_json::from_str(&raw).map_err(error)?;
        let data = content(&tx, run, format)?;
        require(
            artifact_visible([
                i.phase == Phase::Verified,
                m["issue"] == issue && r.issue == issue,
                m["revision"] == i.revision && r.revision == i.revision,
                m["head"] == i.head,
                requested.is_none_or(|n| n == run)
                    && m["run"] == run
                    && r.key == task.spec.key
                    && r.stopped.is_some()
                    && r.quarantine.is_none(),
                task.status == Status::Satisfied(run),
                i.pr.is_none(),
                m["bytes"] == data.len() && m["sha256"] == format!("{:x}", Sha256::digest(&data)),
            ]),
            BAD,
        )?;
        Ok(Some((m, data)))
    }

    pub fn artifacts(&self, issue: u64) -> Result<Vec<Value>, String> {
        Ok(self
            .delivered(issue, None)
            .map_err(|_| BAD)?
            .into_iter()
            .map(|(m, _)| m)
            .collect())
    }

    pub fn artifact(&self, issue: u64, run: u64, offset: u64) -> Result<Value, String> {
        let (mut m, data) = self
            .delivered(issue, Some(run))
            .map_err(|_| BAD)?
            .ok_or(BAD)?;
        let start = usize::try_from(offset).map_err(|_| BAD)?;
        require(start < data.len(), BAD)?;
        let end = (start + CHUNK).min(data.len());
        m["offset"] = json!(start);
        m["next_offset"] = json!((end < data.len()).then_some(end));
        m["data_base64"] = json!(STANDARD.encode(&data[start..end]));
        Ok(m)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::symlink};
    #[test]
    fn no_link_traversal_or_replaced_inode() {
        let root = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let cache = root.path().join(".cache");
        symlink(outside.path(), &cache).unwrap();
        assert!(directory(root.path(), true).is_err());
        assert!(!outside.path().join(DIR).exists());
        fs::remove_file(&cache).unwrap();
        let mut db = Store::open(&root.path().join("db"), fixtures::policy()).unwrap();
        db.service_init("fixture").unwrap();
        let f = ArtifactFormat::Html;
        let path = db.stage_artifact(1, f, root.path()).unwrap();
        assert!(db.stage_artifact(1, f, root.path()).is_err());
        assert!(content(&db.conn, 1, f).is_err());
        fs::write(&path, b"<html>valid").unwrap();
        assert!(content(&db.conn, 1, f).is_ok());
        let extra = root.path().join("extra");
        fs::hard_link(&path, &extra).unwrap();
        assert!(content(&db.conn, 1, f).is_err());
        fs::remove_file(&extra).unwrap();
        File::options()
            .write(true)
            .open(&path)
            .unwrap()
            .set_len(MAX + 1)
            .unwrap();
        assert!(content(&db.conn, 1, f).is_err());
        fs::rename(&path, &extra).unwrap();
        fs::write(&path, b"<html>replaced").unwrap();
        assert!(content(&db.conn, 1, f).is_err());
    }
}
