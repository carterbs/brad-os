//! Operator-owned snapshots for the asynchronous QA coordinator.
//!
//! Commit the state describing an external action before sending the action.
//! If a save fails after rename, reload and reconcile the uncertain commit
//! before sending anything. The transaction callback only computes a transition.

use rustix::fs::{open, openat, Mode, OFlags};
use serde::{de::DeserializeOwned, Serialize};
use std::{
    fs::{self, File},
    io::BufReader,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::Path,
};

pub(crate) const LOCKED: &str = "QA journal is locked";
const LOCK: &str = "qa.lock";
const STATE: &str = "qa.json";

pub(super) struct LockedDirectory(File);

impl Drop for LockedDirectory {
    fn drop(&mut self) {
        // End this transaction even if a fork briefly inherited the descriptor.
        let _ = self.0.unlock();
    }
}

fn owned_directory(directory: &Path) -> Result<File, String> {
    if !directory.is_absolute() || fs::canonicalize(directory).ok().as_deref() != Some(directory) {
        return Err("QA journal requires a canonical absolute directory".into());
    }

    let dir = File::from(
        open(
            directory,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|_| "could not open QA journal directory")?,
    );
    let meta = dir
        .metadata()
        .map_err(|_| "could not inspect QA journal directory")?;
    if meta.mode() & 0o7777 != 0o700 || meta.uid() != rustix::process::geteuid().as_raw() {
        return Err("QA journal directory must be operator-owned and mode 0700".into());
    }
    Ok(dir)
}

fn checked_file(file: File) -> Result<File, String> {
    let meta = file
        .metadata()
        .map_err(|_| "could not inspect QA journal file")?;
    if !meta.is_file()
        || meta.mode() & 0o7777 != 0o600
        || meta.nlink() != 1
        || meta.uid() != rustix::process::geteuid().as_raw()
    {
        return Err("QA journal requires private operator-owned regular files".into());
    }
    Ok(file)
}

fn acquire(dir: &File) -> Result<LockedDirectory, String> {
    acquire_named(dir, LOCK)
}

pub(super) fn dispatcher(root: &Path) -> Result<LockedDirectory, String> {
    acquire_named(&owned_directory(root)?, "dispatcher.lock")
}

fn acquire_named(dir: &File, name: &str) -> Result<LockedDirectory, String> {
    let lock = checked_file(File::from(
        openat(
            dir,
            name,
            OFlags::RDWR | OFlags::CREATE | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK,
            Mode::RUSR | Mode::WUSR,
        )
        .map_err(|_| "could not open QA journal lock")?,
    ))?;
    lock.try_lock().map_err(|_| LOCKED)?;
    Ok(LockedDirectory(lock))
}

fn load<T: DeserializeOwned>(dir: &File) -> Result<Option<T>, String> {
    let fd = match openat(
        dir,
        STATE,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK,
        Mode::empty(),
    ) {
        Ok(fd) => fd,
        Err(rustix::io::Errno::NOENT) => return Ok(None),
        Err(_) => return Err("could not open QA journal state".into()),
    };
    let file = checked_file(File::from(fd))?;
    serde_json::from_reader(BufReader::new(file))
        .map(Some)
        .map_err(|_| "invalid QA journal state".into())
}

fn save<T: Serialize>(directory: &Path, dir: &File, state: &T) -> Result<(), String> {
    let mut staging = tempfile::Builder::new()
        .prefix(".qa-pending-")
        .permissions(fs::Permissions::from_mode(0o600))
        .tempfile_in(directory)
        .map_err(|_| "could not stage QA journal state")?;
    serde_json::to_writer(&mut staging, state)
        .map_err(|_| "could not serialize QA journal state")?;
    staging
        .as_file()
        .sync_all()
        .map_err(|_| "could not sync staged QA journal state")?;
    let name = staging.path().file_name().expect("staging file has a name");
    rustix::fs::renameat(dir, name, dir, STATE)
        .map_err(|_| "could not replace QA journal state")?;
    dir.sync_all()
        .map_err(|_| "uncertain QA journal commit, reload before sending effects".into())
}

// Only the candidate owner competes with a continuously polling supervisor.
// Wait for the lock before reading any identity or executing a transition.
// The supervisor itself and all ordinary journal operations remain nonblocking.
fn ownership_lock(dir: &File) -> Result<LockedDirectory, String> {
    use std::time::{Duration, Instant};
    let start = Instant::now();
    loop {
        match acquire(dir) {
            Err(e) if e == LOCKED && start.elapsed() < Duration::from_millis(250) => {
                std::thread::sleep(Duration::from_millis(2));
            }
            result => return result,
        }
    }
}

pub(crate) fn ownership_read<T: DeserializeOwned>(directory: &Path) -> Result<Option<T>, String> {
    let dir = owned_directory(directory)?;
    let _lock = ownership_lock(&dir)?;
    load(&dir)
}

pub(crate) fn ownership_transact<T: Serialize + DeserializeOwned, R>(
    directory: &Path,
    operation: impl FnOnce(Option<T>) -> Result<(T, R), String>,
) -> Result<R, String> {
    transition(directory, ownership_lock, operation)
}

/// Read the committed snapshot while holding the same lock as writers.
pub fn read<T: DeserializeOwned>(directory: &Path) -> Result<Option<T>, String> {
    let dir = owned_directory(directory)?;
    let _lock = acquire(&dir)?;
    load(&dir)
}

/// Apply one transition and return its result only after the new state is durable.
pub fn transact<T: Serialize + DeserializeOwned, R>(
    directory: &Path,
    operation: impl FnOnce(Option<T>) -> Result<(T, R), String>,
) -> Result<R, String> {
    transition(directory, acquire, operation)
}

fn transition<T: Serialize + DeserializeOwned, R>(
    directory: &Path,
    lock: fn(&File) -> Result<LockedDirectory, String>,
    operation: impl FnOnce(Option<T>) -> Result<(T, R), String>,
) -> Result<R, String> {
    let dir = owned_directory(directory)?;
    let _lock = lock(&dir)?;
    let (state, result) = operation(load(&dir)?)?;
    save(directory, &dir, &state)?;
    Ok(result)
}

#[cfg(test)]
mod tests;
