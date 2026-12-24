use super::PromotionState;
use serde_json;
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    path::{Path, PathBuf},
};

pub struct StateFile {
    path: PathBuf,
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
    pub fn open(path: &Path) -> Result<(Self, Option<PromotionState>), String> {
        let path = path.canonicalize_parent().map_err(|_| {
            "promotion state must have an existing private parent directory".to_owned()
        })?;
        match fs::symlink_metadata(&path) {
            Ok(metadata) if metadata.file_type().is_symlink() || !metadata.is_file() => {
                return Err("promotion state must be a regular local file".into());
            }
            Ok(_) => set_private(&path)?,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return Err("could not inspect local promotion state".into()),
        }
        let mut store = Self::exclusive(path)?;
        let value = store.read()?;
        Ok((store, value))
    }

    // Tag delivery shares the distribution lock without reading or changing a batch.
    pub(super) fn exclusive(path: PathBuf) -> Result<Self, String> {
        let lock_path = path.with_extension("lock");
        if fs::symlink_metadata(&lock_path).is_ok_and(|m| !m.is_file()) {
            return Err("invalid promotion lock".into());
        }
        let lock = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .open(&lock_path)
            .map_err(|_| {
                "promotion state is already locked or needs local reconciliation".to_owned()
            })?;
        lock.try_lock()
            .map_err(|_| "promotion state is already locked")?;
        set_private(&lock_path)?;
        Ok(Self { path, _lock: lock })
    }

    pub fn save(&mut self, state: &PromotionState) -> Result<(), String> {
        let bytes = serde_json::to_vec_pretty(state)
            .map_err(|_| "could not encode promotion state".to_owned())?;
        let temp = self.path.with_extension("tmp");
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temp)
            .map_err(|_| "promotion state temporary file already exists".to_owned())?;
        set_private(&temp)?;
        file.write_all(&bytes)
            .and_then(|()| file.sync_all())
            .map_err(|_| "could not durably write promotion state".to_owned())?;
        fs::rename(&temp, &self.path)
            .map_err(|_| "could not atomically replace promotion state".to_owned())?;
        if let Some(parent) = self.path.parent() {
            File::open(parent)
                .and_then(|directory| directory.sync_all())
                .map_err(|_| "could not durably sync promotion state directory".to_owned())?;
        }
        Ok(())
    }

    fn read(&mut self) -> Result<Option<PromotionState>, String> {
        let mut file = match File::open(&self.path) {
            Ok(file) => file,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err("could not read local promotion state".into()),
        };
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes)
            .map_err(|_| "could not read local promotion state".to_owned())?;
        let state: PromotionState = serde_json::from_slice(&bytes)
            .map_err(|_| "promotion state is invalid; do not retry external writes".to_owned())?;
        if state.schema != 1 {
            return Err("unsupported promotion state schema".into());
        }
        Ok(Some(state))
    }
}

trait CanonicalizeParent {
    fn canonicalize_parent(&self) -> std::io::Result<PathBuf>;
}

impl CanonicalizeParent for Path {
    fn canonicalize_parent(&self) -> std::io::Result<PathBuf> {
        let parent = self.parent().ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::InvalidInput, "missing state parent")
        })?;
        let parent = parent.canonicalize()?;
        let name = self.file_name().ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::InvalidInput, "missing state filename")
        })?;
        Ok(parent.join(name))
    }
}

#[cfg(unix)]
fn set_private(path: &Path) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))
        .map_err(|_| "could not restrict local promotion state permissions".into())
}

#[cfg(not(unix))]
fn set_private(_path: &Path) -> Result<(), String> {
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state() -> PromotionState {
        PromotionState::new(super::super::Preview {
            repository: "carterbs/brad-os".into(),
            sync_pr: 1,
            sync_sha: "a".repeat(40),
            main_sha: "a".repeat(40),
            integration_sha: "b".repeat(40),
            commits: vec!["b".repeat(40)],
            changed_paths: vec!["feature.txt".into()],
            affected_checks: vec![],
        })
    }

    #[test]
    fn inherited_handle_cannot_extend_a_completed_batch_lock() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("cycle.json");
        let (store, _) = StateFile::open(&path).unwrap();
        let inherited = store._lock.try_clone().unwrap();
        assert!(StateFile::open(&path).is_err());
        drop(store);
        assert!(StateFile::open(&path).is_ok());
        drop(inherited);
    }

    #[test]
    fn state_round_trips_atomically_and_refuses_a_second_writer() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("promotion.json");
        let (mut file, state) = StateFile::open(&path).unwrap();
        assert!(state.is_none());
        let preview = super::super::Preview {
            repository: "carterbs/brad-os".into(),
            sync_pr: 1,
            sync_sha: "a".repeat(40),
            main_sha: "a".repeat(40),
            integration_sha: "b".repeat(40),
            commits: vec!["b".repeat(40)],
            changed_paths: vec!["ios/BradOS/project.yml".into()],
            affected_checks: vec!["Mac simulator QA".into()],
        };
        let value = PromotionState::new(preview);
        file.save(&value).unwrap();
        assert!(StateFile::open(&path).is_err());
        drop(file);
        let (file, loaded) = StateFile::open(&path).unwrap();
        assert_eq!(loaded, Some(value));
        drop(file);
    }

    #[test]
    fn invalid_state_and_leftover_temporary_file_fail_closed() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("promotion.json");
        fs::write(&path, b"not json").unwrap();
        assert!(StateFile::open(&path).err().unwrap().contains("invalid"));
        fs::remove_file(&path).unwrap();
        fs::write(path.with_extension("tmp"), b"stale").unwrap();
        let (mut store, _) = StateFile::open(&path).unwrap();
        let preview = super::super::Preview {
            repository: "carterbs/brad-os".into(),
            sync_pr: 1,
            sync_sha: "a".repeat(40),
            main_sha: "a".repeat(40),
            integration_sha: "b".repeat(40),
            commits: vec!["b".repeat(40)],
            changed_paths: vec!["feature.txt".into()],
            affected_checks: vec![],
        };
        assert!(store.save(&PromotionState::new(preview)).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn state_symlinks_are_rejected_before_reading() {
        use std::os::unix::fs::symlink;
        let directory = tempfile::tempdir().unwrap();
        let target = directory.path().join("target.json");
        fs::write(&target, b"{}").unwrap();
        let link = directory.path().join("promotion.json");
        symlink(&target, &link).unwrap();
        assert!(StateFile::open(&link).is_err());
    }

    #[test]
    fn state_directory_lock_collision_and_missing_parent_fail_closed() {
        let directory = tempfile::tempdir().unwrap();
        let non_file = directory.path().join("state.json");
        fs::create_dir(&non_file).unwrap();
        assert!(StateFile::open(&non_file)
            .err()
            .unwrap()
            .contains("regular"));

        fs::remove_dir(&non_file).unwrap();
        fs::write(directory.path().join("state.lock"), b"another writer").unwrap();
        assert!(StateFile::open(&non_file).is_ok());

        assert!(StateFile::open(&directory.path().join("missing/state.json")).is_err());
        assert!(Path::new("/").canonicalize_parent().is_err());
        assert!(Path::new("state.json").canonicalize_parent().is_err());
    }

    #[test]
    fn unsupported_state_schema_requires_manual_reconciliation() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("promotion.json");
        let mut value = serde_json::to_value(state()).unwrap();
        value["schema"] = serde_json::json!(2);
        fs::write(&path, serde_json::to_vec(&value).unwrap()).unwrap();
        assert!(StateFile::open(&path)
            .err()
            .unwrap()
            .contains("unsupported promotion state schema"));
    }
}
