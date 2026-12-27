use super::*;
use serde::{Deserialize, Serialize};
use std::os::unix::fs::{symlink, PermissionsExt};

#[derive(Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
struct Counter {
    count: u32,
}

fn private() -> tempfile::TempDir {
    tempfile::Builder::new()
        .permissions(PermissionsExt::from_mode(0o700))
        .tempdir_in(std::env::temp_dir().canonicalize().unwrap())
        .unwrap()
}

#[test]
fn state_survives_close_and_reopen() {
    let temp = private();
    assert_eq!(read::<Counter>(temp.path()).unwrap(), None);
    assert_eq!(
        transact(temp.path(), |previous: Option<Counter>| {
            assert_eq!(previous, None);
            Ok((Counter { count: 1 }, "stored"))
        })
        .unwrap(),
        "stored"
    );
    assert_eq!(
        transact(temp.path(), |previous: Option<Counter>| {
            let count = previous.unwrap().count + 1;
            Ok((Counter { count }, count))
        })
        .unwrap(),
        2
    );
    assert_eq!(
        read::<Counter>(temp.path()).unwrap(),
        Some(Counter { count: 2 })
    );
    for file in [LOCK, STATE] {
        assert_eq!(
            fs::symlink_metadata(temp.path().join(file)).unwrap().mode() & 0o777,
            0o600
        );
    }
}

#[test]
fn callback_error_and_corrupt_state_preserve_previous_bytes() {
    let temp = private();
    let state = temp.path().join(STATE);
    transact(temp.path(), |_: Option<Counter>| {
        Ok((Counter { count: 4 }, ()))
    })
    .unwrap();
    let prior = fs::read(&state).unwrap();
    assert_eq!(
        transact::<Counter, ()>(temp.path(), |_| Err("rejected transition".into())),
        Err("rejected transition".into())
    );
    assert_eq!(fs::read(&state).unwrap(), prior);

    fs::write(&state, br#"{"count":4} trailing partial entry"#).unwrap();
    let corrupt = fs::read(&state).unwrap();
    assert!(read::<Counter>(temp.path()).is_err());
    assert!(
        transact::<Counter, ()>(temp.path(), |_| panic!("corrupt state reached callback")).is_err()
    );
    assert_eq!(fs::read(&state).unwrap(), corrupt);
}

#[test]
fn lock_serializes_reads_and_writes() {
    let temp = private();
    transact(temp.path(), |_: Option<Counter>| {
        std::thread::scope(|scope| {
            scope.spawn(|| {
                assert!(read::<Counter>(temp.path()).unwrap_err().contains("locked"));
                assert!(transact::<Counter, ()>(temp.path(), |_| panic!(
                    "concurrent writer entered"
                ))
                .unwrap_err()
                .contains("locked"));
            });
        });
        Ok((Counter { count: 1 }, ()))
    })
    .unwrap();
    assert_eq!(
        read::<Counter>(temp.path()).unwrap(),
        Some(Counter { count: 1 })
    );
}

#[test]
fn rejects_missing_public_or_symlinked_root() {
    let temp = private();
    assert!(read::<Counter>(&temp.path().join("missing")).is_err());
    assert!(read::<Counter>(Path::new(".")).is_err());
    let link = temp.path().join("link");
    symlink(temp.path(), &link).unwrap();
    assert!(read::<Counter>(&link).is_err());
    fs::set_permissions(temp.path(), PermissionsExt::from_mode(0o755)).unwrap();
    assert!(read::<Counter>(temp.path()).is_err());
    assert!(!temp.path().join(LOCK).exists());
}

#[test]
fn rejects_symlinked_public_or_hardlinked_entries() {
    let temp = private();
    let target = temp.path().join("target");
    fs::write(&target, br#"{"count":4}"#).unwrap();
    for file in [LOCK, STATE] {
        let entry = temp.path().join(file);
        let _ = fs::remove_file(&entry);
        symlink(&target, &entry).unwrap();
        assert!(read::<Counter>(temp.path()).is_err());
        fs::remove_file(&entry).unwrap();
        fs::hard_link(&target, &entry).unwrap();
        assert!(read::<Counter>(temp.path()).is_err());
        fs::remove_file(&entry).unwrap();
        fs::write(&entry, br#"{"count":4}"#).unwrap();
        fs::set_permissions(&entry, PermissionsExt::from_mode(0o644)).unwrap();
        assert!(read::<Counter>(temp.path()).is_err());
        fs::remove_file(&entry).unwrap();
    }
    assert_eq!(fs::read(&target).unwrap(), br#"{"count":4}"#);
}

#[test]
fn serialization_failure_does_not_replace_snapshot() {
    #[derive(Deserialize)]
    #[serde(transparent)]
    struct RefuseSerialize(Counter);
    impl Serialize for RefuseSerialize {
        fn serialize<S: serde::Serializer>(&self, _: S) -> Result<S::Ok, S::Error> {
            assert_eq!(self.0.count, 2);
            Err(serde::ser::Error::custom("deliberate failure"))
        }
    }
    let temp = private();
    transact(temp.path(), |_: Option<Counter>| {
        Ok((Counter { count: 1 }, ()))
    })
    .unwrap();

    assert!(transact(temp.path(), |_: Option<RefuseSerialize>| {
        Ok((RefuseSerialize(Counter { count: 2 }), ()))
    })
    .is_err());
    assert_eq!(
        read::<Counter>(temp.path()).unwrap(),
        Some(Counter { count: 1 })
    );
    assert_eq!(fs::read_dir(temp.path()).unwrap().count(), 2);
}

#[test]
fn crash_before_commit_recovers_previous_state() {
    const CHILD_DIRECTORY: &str = "BRADOS_ASYNC_QA_JOURNAL_CRASH_TEST_DIR";
    if let Some(directory) = std::env::var_os(CHILD_DIRECTORY) {
        let _ = transact::<Counter, ()>(Path::new(&directory), |previous| {
            assert_eq!(previous, Some(Counter { count: 1 }));
            std::process::exit(42);
        });
        panic!("test subprocess did not reach the interrupted transition");
    }

    let temp = private();
    transact(temp.path(), |_: Option<Counter>| {
        Ok((Counter { count: 1 }, ()))
    })
    .unwrap();

    let child = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            &format!(
                "{}::crash_before_commit_recovers_previous_state",
                module_path!().split_once("::").unwrap().1
            ),
        ])
        .env(CHILD_DIRECTORY, temp.path())
        .output()
        .unwrap();
    assert_eq!(child.status.code(), Some(42));

    // A process can also die while staging bytes. An orphan cannot become state.
    fs::write(temp.path().join(".qa-pending-crashed"), "{").unwrap();
    transact(temp.path(), |previous: Option<Counter>| {
        assert_eq!(previous, Some(Counter { count: 1 }));
        Ok((Counter { count: 2 }, ()))
    })
    .unwrap();
    assert_eq!(
        read::<Counter>(temp.path()).unwrap(),
        Some(Counter { count: 2 })
    );
}

#[test]
fn ownership_wait_is_bounded_and_never_replays_a_transition() {
    let temp = private();
    let path = temp.path();
    let guard = acquire(&owned_directory(path).unwrap()).unwrap();
    assert_eq!(ownership_read::<Counter>(path).unwrap_err(), LOCKED);
    assert_eq!(
        ownership_transact::<Counter, ()>(path, |_| panic!("locked")).unwrap_err(),
        LOCKED
    );
    std::thread::scope(|scope| {
        scope.spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(10));
            drop(guard);
        });
        ownership_transact(path, |prior: Option<Counter>| {
            assert!(prior.is_none());
            Ok((Counter { count: 1 }, ()))
        })
        .unwrap();
    });
    assert_eq!(ownership_read::<Counter>(path).unwrap().unwrap().count, 1);
}
