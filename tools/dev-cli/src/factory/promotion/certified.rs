//! Only the trusted release host reads the private promotion records.
use super::{automatic, fs, git, hash, Config, Deserialize, Path, PathBuf, Source};
use crate::factory::promotion::MainQaClearance;
use serde::Deserializer;
use std::io::Read;

pub(super) fn configured_path<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<PathBuf>, D::Error> {
    PathBuf::deserialize(deserializer).map(Some)
}

#[cfg(unix)]
fn privately_owned(meta: &fs::Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    meta.mode() & 0o077 == 0 && meta.uid() == rustix::process::geteuid().as_raw()
}

#[cfg(not(unix))]
fn privately_owned(_meta: &fs::Metadata) -> bool {
    false
}

fn directory(path: &Path, root: &Path) -> Result<(), String> {
    let canonical = path
        .canonicalize()
        .map_err(|_| "missing private Main QA clearance directory")?;
    if canonical != path
        || canonical.starts_with(root)
        || !fs::symlink_metadata(path).is_ok_and(|m| m.is_dir() && privately_owned(&m))
    {
        return Err("invalid private Main QA clearance directory".into());
    }
    Ok(())
}

pub(super) fn validate_config(c: &Config, root: &Path, trusted: &Path) -> Result<(), String> {
    if let Some(path) = &c.certified_main {
        directory(path, root)?;
        let trusted = trusted
            .canonicalize()
            .map_err(|_| "missing host directory")?;
        if !path.starts_with(trusted) {
            return Err("Main QA clearances must stay under the trusted host directory".into());
        }
    }
    Ok(())
}

impl Config {
    pub(super) fn release_branch(&self) -> &'static str {
        if self.certified_main.is_some() {
            "main"
        } else {
            "integration"
        }
    }
}

pub(super) fn fetch_branch(c: &Config, remote: &str) -> Result<(), String> {
    git::git_text(
        &c.root,
        &[
            "fetch",
            "--no-tags",
            "--no-write-fetch-head",
            remote,
            &format!("refs/heads/{}", c.release_branch()),
        ],
    )?;
    Ok(())
}

pub(super) fn descends(root: &Path, ancestor: &str, head: &str) -> Result<bool, String> {
    if !git::valid_sha(ancestor) || !git::valid_sha(head) {
        return Err("invalid release history".into());
    }
    match git::run_git(
        root,
        &[
            "--no-replace-objects",
            "merge-base",
            "--is-ancestor",
            ancestor,
            head,
        ],
    )?
    .status
    .code()
    {
        Some(0) => Ok(true),
        Some(1) => Ok(false),
        _ => Err("cannot verify release history ancestry".into()),
    }
}

pub(super) fn tree(root: &Path, sha: &str) -> Result<String, String> {
    if !git::valid_sha(sha) {
        return Err("invalid release commit".into());
    }
    let tree = git::git_text(
        root,
        &[
            "--no-replace-objects",
            "rev-parse",
            "--verify",
            &format!("{sha}^{{tree}}"),
        ],
    )?;
    let tree = tree.trim();
    if !git::valid_sha(tree) {
        return Err("invalid release tree".into());
    }
    Ok(tree.to_owned())
}

fn path_for(dir: &Path, commit: &str) -> Result<PathBuf, String> {
    if !git::valid_sha(commit) {
        return Err("invalid Main QA clearance commit".into());
    }
    Ok(dir.join(format!("{commit}.json")))
}

fn read_clearance(path: &Path) -> Result<MainQaClearance, String> {
    if !fs::symlink_metadata(path).is_ok_and(|m| m.is_file() && privately_owned(&m)) {
        return Err("missing private Main QA clearance".into());
    }
    let mut bytes = Vec::new();
    fs::File::open(path)
        .and_then(|f| f.take(4097).read_to_end(&mut bytes))
        .map_err(|_| "cannot read Main QA clearance")?;
    if bytes.len() > 4096 {
        return Err("oversized Main QA clearance".into());
    }
    serde_json::from_slice(&bytes).map_err(|_| "invalid Main QA clearance".into())
}

fn valid_digest(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Export the record that was durably confirmed by the trusted promoter.
pub(crate) fn persist_main_qa_clearance(
    dir: &Path,
    checkout: &Path,
    record: &MainQaClearance,
) -> Result<(), String> {
    let root = checkout
        .canonicalize()
        .map_err(|_| "missing release checkout")?;
    directory(dir, &root)?;
    let path = path_for(dir, &record.commit)?;
    if record.repository.is_empty()
        || !git::valid_sha(&record.candidate)
        || !git::valid_sha(&record.tree)
        || !valid_digest(&record.evidence_digest)
    {
        return Err("invalid confirmed Main QA clearance".into());
    }
    let temp =
        tempfile::NamedTempFile::new_in(dir).map_err(|_| "cannot stage Main QA clearance")?;
    serde_json::to_writer_pretty(temp.as_file(), record)
        .map_err(|_| "cannot encode Main QA clearance")?;
    temp.as_file()
        .sync_all()
        .map_err(|_| "cannot sync Main QA clearance")?;
    match temp.persist_noclobber(&path) {
        Ok(_) => {}
        Err(e) if e.error.kind() == std::io::ErrorKind::AlreadyExists => {
            if read_clearance(&path)? != *record {
                return Err("existing Main QA clearance differs".into());
            }
        }
        Err(_) => return Err("cannot publish Main QA clearance".into()),
    }
    fs::File::open(dir)
        .and_then(|d| d.sync_all())
        .map_err(|_| "cannot sync Main QA clearance directory".into())
}

pub(super) fn digest(
    c: &Config,
    commit: &str,
    expected_tree: &str,
) -> Result<Option<String>, String> {
    let Some(dir) = &c.certified_main else {
        return Ok(None);
    };
    let root = c
        .root
        .canonicalize()
        .map_err(|_| "missing release checkout")?;
    directory(dir, &root)?;
    let evidence = read_clearance(&path_for(dir, commit)?)?;
    if evidence.repository != c.repository
        || evidence.commit != commit
        || evidence.tree != expected_tree
        || !valid_digest(&evidence.evidence_digest)
        || tree(&root, commit)? != evidence.tree
        || tree(&root, &evidence.candidate)? != evidence.tree
        || !descends(&root, &evidence.candidate, commit)?
    {
        return Err("Main QA clearance does not match the promoted candidate".into());
    }
    Ok(Some(hash(&evidence)))
}

pub(super) fn verify(c: &Config, remote: &str, source: &Source) -> Result<Option<String>, String> {
    if c.certified_main.is_none() {
        return Ok(None);
    }
    let tip = automatic::release_tip(c, remote)?;
    if tip != source.commit {
        fetch_branch(c, remote)?;
        if !descends(&c.root, &source.commit, &tip)? {
            return Err("release commit is absent from protected main".into());
        }
    }
    digest(c, &source.commit, &source.tree)
}
