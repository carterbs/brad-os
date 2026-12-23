//! Exercise the operator upgrade against a private SQLite backup. Without
//! an operator journal, exercise the same restart on a synthetic queue.
use super::Execution;
use crate::factory::{agents::Agents, fixtures, runtime::recover_current, store::Store, Policy};
use rusqlite::{Connection, OpenFlags};
use std::{
    env,
    path::{Path, PathBuf},
};

fn manifest(path: &Path) -> Agents {
    let manifest = env::var_os("FACTORY_REPLAY_AGENTS")
        .map(PathBuf::from)
        .unwrap_or_else(|| path.with_file_name("../agents.toml"));
    Agents::load(&manifest).unwrap_or_else(|_| panic!("invalid operator manifest"))
}

#[cfg(unix)]
#[test]
fn activate_disposable_store() {
    use std::{fs::Permissions, os::unix::fs::PermissionsExt, process::Command};
    let dir = tempfile::Builder::new()
        .permissions(Permissions::from_mode(0o700))
        .tempdir()
        .unwrap();
    let copy = dir.path().join("offline.db");
    let (agents, policy) = if let Some(source) = env::var_os("FACTORY_REPLAY_DB") {
        let path = PathBuf::from(source)
            .canonicalize()
            .expect("missing journal");
        let agents = manifest(&path);
        let backup = Command::new("sqlite3")
            .current_dir(dir.path())
            .args(["-init", "/dev/null", "-readonly"])
            .arg(&path)
            .arg(".backup offline.db")
            .output()
            .expect("requires sqlite3");
        assert!(backup.status.success(), "read-only backup failed");
        let raw: String = Connection::open_with_flags(&copy, OpenFlags::SQLITE_OPEN_READ_ONLY)
            .unwrap()
            .query_row("SELECT policy FROM project WHERE singleton=1", [], |r| {
                r.get(0)
            })
            .expect("missing project policy");
        let policy: Policy =
            serde_json::from_str(&raw).unwrap_or_else(|_| panic!("invalid policy"));
        (agents, policy)
    } else {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml");
        let mut db = Store::open(&copy, fixtures::policy()).unwrap();
        db.apply(&fixtures::agree(1)).unwrap();
        (Agents::load(&path).unwrap(), fixtures::policy())
    };
    let mut db =
        Store::open_existing(&copy, policy.clone()).unwrap_or_else(|_| panic!("open backup"));
    let before = db.snapshot().unwrap_or_else(|_| panic!("invalid backup"));
    let after = recover_current(&mut db, before.now, &agents)
        .unwrap_or_else(|_| panic!("restart rejected"))
        .state;
    assert_eq!(after.version, before.version + 1);
    assert!(after.execution == Some(Execution::from_agents(&agents)));
    assert!(db.incident().unwrap().is_none());
    drop(db);
    let db = Store::open_existing(&copy, policy).unwrap_or_else(|_| panic!("reopen backup"));
    assert!(db.snapshot().as_ref() == Ok(&after));
    assert!(db.verify_replay().is_ok(), "journal replay mismatch");
}
