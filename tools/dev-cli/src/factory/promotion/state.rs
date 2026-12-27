use std::{
    fs::{self, File, OpenOptions},
    path::{Path, PathBuf},
};
pub struct StateFile {
    _lock: File,
}

// close-on-exec still permits short-lived duplicate descriptors between
// fork and exec. End this owner's lock when its transaction actually ends.
impl Drop for StateFile {
    fn drop(&mut self) {
        let _ = self._lock.unlock();
    }
}

impl StateFile {
    pub(super) fn exclusive(path: PathBuf) -> Result<Self, String> {
        let lock_path = path.with_extension("lock");
        if fs::symlink_metadata(&lock_path).is_ok_and(|m| !m.is_file()) {
            return Err("invalid release lock".into());
        }
        let lock = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .open(&lock_path)
            .map_err(|_| {
                "release state is already locked or needs local reconciliation".to_owned()
            })?;
        lock.try_lock()
            .map_err(|_| "release state is already locked")?;
        set_private(&lock_path)?;
        Ok(Self { _lock: lock })
    }
}
#[cfg(unix)]
fn set_private(path: &Path) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))
        .map_err(|_| "could not restrict local release state permissions".into())
}

#[cfg(not(unix))]
fn set_private(_path: &Path) -> Result<(), String> {
    Ok(())
}
