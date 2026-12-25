use super::*;
use crate::factory::{fixtures, Phase};
use std::process::Command;

fn git(dir: &Path, args: &[&str]) -> String {
    let out = Command::new("git")
        .current_dir(dir)
        .args(args)
        .output()
        .unwrap();
    assert!(out.status.success(), "{args:?}: {:?}", out.stderr);
    String::from_utf8(out.stdout).unwrap().trim().to_owned()
}

fn legacy_repository() -> (tempfile::TempDir, Config, String) {
    let (t, mut c, _) = super::super::tests::fixture();
    fs::create_dir(&c.root).unwrap();
    let run = |args: &[&str]| git(&c.root, args);
    run(&["init", "-qb", "integration"]);
    run(&["config", "user.name", "Example"]);
    run(&["config", "user.email", "factory@example.invalid"]);
    run(&["commit", "-qm", "baseline", "--allow-empty"]);
    let base = run(&["rev-parse", "HEAD"]);
    let remote = t.path().join("remote.git").to_str().unwrap().to_string();
    run(&["init", "--bare", &remote]);
    run(&["push", &remote, "integration"]);
    c.automatic = Some(Automatic {
        database: t.path().join("db"),
        policy: t.path().join("policy"),
        previous_tag: "previous".into(),
    });
    let mut r = Receipt {
        tag: "previous".into(),
        source: Source {
            object: base.clone(),
            commit: base,
            tree: run(&["rev-parse", "HEAD^{tree}"]),
        },
        destination: destination(&c),
        version: "1.0".into(),
        number: "1".into(),
        acceptance_qa: "not_run".into(),
        upload: WriteState::Confirmed,
        build_id: Some("id".into()),
        assignment: WriteState::Confirmed,
        receipt: None,
    };
    save(t.path(), &receipt_path(&c, "previous"), &r).unwrap();
    assert!(boundary(&c, "previous").is_err());
    r.receipt = Some("available".into());
    save(t.path(), &receipt_path(&c, "previous"), &r).unwrap();
    (t, c, remote)
}
fn stamp(seconds: u64) -> ReleaseTime {
    ReleaseTime {
        wall: Duration::from_secs(1_700_000_000 + seconds),
        uptime: Duration::from_secs(100_000 + seconds),
    }
}

fn repository() -> (tempfile::TempDir, Config, String) {
    let (dir, c, remote) = legacy_repository();
    let progress = Progress {
        destination: hash(&audience(&c)),
        previous_tag: "previous".into(),
        cooldown_start: Some(stamp(0)),
        pending: None,
    };
    save(&c.directory, &c.directory.join("automatic.json"), &progress).unwrap();
    (dir, c, remote)
}

fn cycle(
    c: &Config,
    remote: &str,
    execute: bool,
    observe: impl Fn() -> Result<Observation, String>,
    green: impl Fn(&str) -> Result<bool, String>,
    ship: impl FnOnce(&str, &Source, Option<&str>) -> Result<Receipt, String>,
) -> Result<Value, String> {
    cycle_at(
        c,
        remote,
        execute,
        || Ok(stamp(21_600)),
        observe,
        green,
        ship,
    )
}

fn advance(c: &Config, remote: &str) -> String {
    git(&c.root, &["commit", "-qm", "issue", "--allow-empty"]);
    git(&c.root, &["push", remote, "integration"]);
    git(&c.root, &["rev-parse", "HEAD"])
}
fn observed(merges: &[String], idle: bool) -> Observation {
    Observation {
        merges: merges.to_vec(),
        quiet: idle,
        threshold: 10,
    }
}
fn never(_: &str, _: &Source, _: Option<&str>) -> Result<Receipt, String> {
    panic!("unexpected delivery")
}

#[test]
fn threshold_idle_and_verified_factory_snapshot() {
    let (_dir, c, _) = repository();
    let a = c.automatic.as_ref().unwrap();
    let mut policy = fixtures::policy();
    policy.idle = 300;
    fs::write(&a.policy, serde_json::to_vec(&policy).unwrap()).unwrap();
    assert!(a.observe().is_err());
    let mut store = Store::open(&a.database, policy.clone()).unwrap();
    store.apply(&fixtures::agree(1)).unwrap();
    let mut snapshot = store.snapshot().unwrap();
    assert!(!a.observe().unwrap().quiet);
    snapshot.issues.get_mut(&1).unwrap().phase = Phase::Merged("a".repeat(40));
    snapshot.ledger.step(1, true, &policy, None).unwrap();
    snapshot.now = 1;
    // Marking an issue merged cannot make an outstanding worker claim disappear.
    assert!(!Observation::new(&snapshot, &policy, 301).quiet);
    for run in snapshot.runs.values_mut() {
        run.stopped = Some(1);
        run.phase = crate::factory::RunPhase::Stopped("submitted".into());
    }
    snapshot.pending.clear();
    // The factory stops recording ticks when there is no work. Two release
    // polls on that same snapshot must still cross the idle deadline.
    assert!(!Observation::new(&snapshot, &policy, 300).quiet);
    let status = Observation::new(&snapshot, &policy, 301);
    assert_eq!(snapshot.now, 1);
    snapshot.now = 302;
    assert!(!Observation::new(&snapshot, &policy, 301).quiet);
    assert!(status.quiet);
    assert_eq!(status.merges, vec!["a".repeat(40)]);
    assert!(!observed(&[], true).ready(0));
    assert!(!observed(&[], false).ready(9));
    assert!(observed(&[], false).ready(10));
    assert!(observed(&[], true).ready(1));
    assert!(observed(&["x".into(), "x".into()], false)
        .count("x")
        .is_err());
}

#[test]
fn offline_tag_cycle_exact_origin_ci_crash_and_delivery_replay() {
    let (_dir, mut c, remote) = repository();
    let head = advance(&c, &remote);
    let busy = observed(std::slice::from_ref(&head), false);
    let fresh = observed(std::slice::from_ref(&head), true);
    let yes = |_: &str| Ok(true);
    for (obs, ci, execute) in [
        (&busy, true, true),
        (&fresh, false, true),
        (&fresh, true, false),
        (&observed(&[], true), true, true),
    ] {
        cycle(&c, &remote, execute, || Ok(obs.clone()), |_| Ok(ci), never).unwrap();
        assert!(git(&c.root, &["ls-remote", "--tags", &remote]).is_empty());
    }
    let tag = tag_name(&head);
    let green_count = std::cell::Cell::new(0);
    let pending = cycle(
        &c,
        &remote,
        true,
        || Ok(fresh.clone()),
        |_| {
            green_count.set(green_count.get() + 1);
            Ok(green_count.get() == 1)
        },
        never,
    )
    .unwrap();
    assert_eq!(pending["state"], "waiting_for_ci");
    assert!(git(&c.root, &["ls-remote", "--tags", &remote]).is_empty());
    let fail = |_: &str, _: &Source, _: Option<&str>| Err("interrupted".into());
    assert!(cycle(&c, &remote, true, || Ok(fresh.clone()), yes, fail).is_err());
    let src = resolve(&c.root, &remote, &tag).unwrap();
    assert_eq!(src.commit, head);
    assert_ne!(src.object, head);
    assert!(cycle(&c, &remote, false, || Ok(fresh.clone()), yes, never).is_ok());
    c.build.testflight.version = "2.0".into();
    assert!(cycle(&c, &remote, true, || Ok(fresh.clone()), yes, never)
        .unwrap_err()
        .contains("version"));
    c.build.testflight.version = "1.0".into();
    let state_path = c.directory.join("automatic.json");
    let before_confirming = fs::read(&state_path).unwrap();
    let mut other = super::super::tests::Apple::default();
    let ship = |name: &str, source: &Source, clearance: Option<&str>| {
        assert!(clearance.is_none());
        assert_eq!(source, &src);
        deliver(
            &c,
            name,
            &mut other,
            || resolve(&c.root, &remote, name),
            |_| Ok(()),
            |_, _| {
                let ipa = c.directory.join("fake.ipa");
                fs::write(&ipa, b"fake export").unwrap();
                Ok(ipa)
            },
            || Err("timeout".into()),
        )
    };
    cycle(&c, &remote, true, || Ok(fresh.clone()), yes, ship).unwrap();
    cycle(&c, &remote, true, || Ok(fresh.clone()), yes, never).unwrap();
    c.build.testflight.version = "2.0".into();
    assert_eq!(boundary(&c, &tag).unwrap(), head);
    // Simulate a restart between saving the Apple receipt and advancing the cursor.
    fs::write(&state_path, before_confirming).unwrap();
    let recovered = cycle(&c, &remote, true, || Ok(fresh.clone()), yes, never).unwrap();
    assert_eq!(recovered["state"], "delivered");
    assert_eq!(recovered["version"], "1.0");
    let after_bump = cycle(&c, &remote, true, || Ok(fresh.clone()), yes, never).unwrap();
    assert_eq!(after_bump["issues"], 0);
    assert_eq!(after_bump["remaining_seconds"], 21_600);
    c.build.testflight.tester_id = "changed".into();
    assert!(boundary(&c, &tag).is_err());
    assert!(cycle(&c, &remote, true, || Ok(fresh.clone()), yes, never).is_err());
    assert_eq!(other.uploads, 1);
    assert_eq!(other.assignments, 1);
    assert_eq!(resolve(&c.root, &remote, &tag).unwrap(), src);
    assert_eq!(git(&c.root, &["branch", "--show-current"]), "integration");
    assert!(!c.directory.join("active.json").exists());
}

#[test]
fn foreign_preexisting_or_moved_tag_and_drift_do_not_deliver() {
    let (_dir, c, remote) = repository();
    let head = advance(&c, &remote);
    let fresh = || Ok(observed(std::slice::from_ref(&head), true));
    let yes = |_: &str| Ok(true);
    let tag = tag_name(&head);
    let reference = format!("refs/tags/{tag}");
    git(&c.root, &["push", &remote, &format!("{head}:{reference}")]);
    assert!(cycle(&c, &remote, true, fresh, yes, never).is_err());
    git(&c.root, &["push", &remote, &format!(":{reference}")]);
    assert!(cycle(&c, &remote, true, fresh, |_| Err("red".into()), never).is_err());
    assert!(cycle(
        &c,
        &remote,
        true,
        fresh,
        |_| {
            advance(&c, &remote);
            Ok(true)
        },
        never
    )
    .is_err());
    let next = git(&c.root, &["rev-parse", "HEAD"]);
    let active = || Ok(observed(std::slice::from_ref(&next), true));
    assert!(cycle(&c, &remote, true, active, yes, |_, _, _| Err("hold".into())).is_err());
    git(
        &c.root,
        &[
            "push",
            &remote,
            &format!("+{head}:refs/tags/{}", tag_name(&next)),
        ],
    );
    assert!(cycle(&c, &remote, true, active, yes, never).is_err());
    assert!(matches_source(
        &resolve(&c.root, &remote, &tag_name(&next)).unwrap(),
        &Source {
            object: next.clone(),
            commit: next.clone(),
            tree: next.clone()
        }
    )
    .is_err());
}

#[test]
fn damaged_state_or_another_scheduler_cannot_publish() {
    use crate::factory::promotion::state::StateFile;
    let (_dir, c, remote) = legacy_repository();
    let head = advance(&c, &remote);
    let path = c.directory.join("automatic.json");
    let tick = || {
        cycle(
            &c,
            &remote,
            true,
            || Ok(observed(std::slice::from_ref(&head), true)),
            |_| Ok(true),
            never,
        )
    };
    assert!(StateFile::exclusive(c.directory.join("missing/lock.json")).is_err());
    let lock = StateFile::exclusive(path.clone()).unwrap();
    assert!(tick().is_err());
    drop(lock);
    fs::remove_file(path.with_extension("lock")).unwrap();
    fs::create_dir(path.with_extension("lock")).unwrap();
    assert!(tick().is_err());
    fs::remove_dir(path.with_extension("lock")).unwrap();
    fs::create_dir(&path).unwrap();
    assert!(tick().is_err());
    fs::remove_dir(&path).unwrap();
    fs::write(&path, "{").unwrap();
    assert!(tick().is_err());
    let mut state = Progress {
        destination: "other".into(),
        cooldown_start: None,
        previous_tag: "previous".into(),
        pending: None,
    };
    save(&c.directory, &path, &state).unwrap();
    assert!(tick().unwrap_err().contains("destination"));
    state.destination = hash(&audience(&c));
    state.pending = Some(Pending {
        tag: "untrusted".into(),
        version: c.build.testflight.version.clone(),
        source: prepare(&c.root, &tag_name(&head), &head).unwrap(),
        published: false,
        clearance: None,
    });
    save(&c.directory, &path, &state).unwrap();
    assert!(tick().unwrap_err().contains("invalid pending"));
    state.pending.as_mut().unwrap().tag = tag_name(&head);
    save(&c.directory, &path, &state).unwrap();
    advance(&c, &remote);
    assert!(tick().unwrap_err().contains("integration changed"));
    assert!(git(&c.root, &["ls-remote", "--tags", &remote]).is_empty());
}

#[test]
fn divergent_history_and_missing_or_wrong_receipts_block_advancement() {
    let (_dir, c, remote) = repository();
    let head = advance(&c, &remote);
    let observe = || Ok(observed(std::slice::from_ref(&head), true));
    let r = cycle(
        &c,
        &remote,
        true,
        observe,
        |_| Ok(true),
        |_, source, _| {
            let mut r = read(&receipt_path(&c, "previous")).unwrap().unwrap();
            r.source = source.clone();
            Ok(r)
        },
    );
    assert!(r.unwrap_err().contains("receipt"));
    let path = c.directory.join("automatic.json");
    let mut progress: Progress = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(progress.previous_tag, "previous");
    // A push completed, but the host died before recording confirmation.
    progress.pending.as_mut().unwrap().published = false;
    progress.cooldown_start = None;
    save(&c.directory, &path, &progress).unwrap();
    assert!(cycle(
        &c,
        &remote,
        true,
        observe,
        |_| panic!(),
        |_, _, _| Err("resumed".into())
    )
    .unwrap_err()
    .contains("resumed"));
    git(&c.root, &["checkout", "--orphan", "unrelated"]);
    for _ in 0..2 {
        git(&c.root, &["commit", "--allow-empty", "-m", "new root"]);
    }
    git(&c.root, &["push", &remote, "+HEAD:refs/heads/integration"]);
    let old = git(&c.root, &["rev-parse", "integration"]);
    let mut unrelated = read(&receipt_path(&c, "previous")).unwrap().unwrap();
    unrelated.source.commit = old;
    save(&c.directory, &receipt_path(&c, "previous"), &unrelated).unwrap();
    progress.pending = None;
    save(&c.directory, &path, &progress).unwrap();
    assert!(cycle(&c, &remote, true, observe, |_| Ok(true), never)
        .unwrap_err()
        .contains("descends"));
}

#[test]
fn real_plan_reads_a_private_store_and_never_dispatches() {
    let (_dir, mut c, remote) = legacy_repository();
    let a = c.automatic.as_ref().unwrap();
    fs::write(&a.policy, serde_json::to_vec(&fixtures::policy()).unwrap()).unwrap();
    let _store = Store::open(&a.database, fixtures::policy()).unwrap();
    git(
        &c.root,
        &[
            "config",
            &format!("url.{remote}.insteadOf"),
            &format!("https://github.com/{}.git", c.repository),
        ],
    );
    let result = run(&c, false).unwrap();
    assert_eq!(result["issues"], 0);
    assert!(!c.directory.join("automatic.json").exists());
    assert_eq!(run(&c, true).unwrap()["state"], "cooldown");
    assert!(c.directory.join("automatic.json").exists());
    assert!(git(&c.root, &["ls-remote", "--tags", &remote]).is_empty());
    git(&c.root, &["push", &remote, ":refs/heads/integration"]);
    assert!(run(&c, false).unwrap_err().contains("missing integration"));
    c.automatic = None;
    assert!(run(&c, true).is_err());
}

#[test]
fn history_must_be_available_and_refusals_cannot_advance_the_cursor() {
    let (_dir, c, remote) = repository();
    let head = advance(&c, &remote);
    let observe = || Ok(observed(std::slice::from_ref(&head), true));
    let receipt_path = receipt_path(&c, "previous");
    let mut previous = read(&receipt_path).unwrap().unwrap();
    previous.source.commit = "a".repeat(40);
    save(&c.directory, &receipt_path, &previous).unwrap();
    assert!(cycle(&c, &remote, true, observe, |_| Ok(true), never).is_err());
    let valid = git(&c.root, &["rev-parse", "HEAD^"]);
    previous.source.commit = valid;
    save(&c.directory, &receipt_path, &previous).unwrap();
    assert!(merge_history(&c, "absent-remote", &head, &head).is_err());
    assert!(prepare(&c.root, "bad tag", &head).is_err());
    assert!(prepare(&c.root, "unused", &"a".repeat(40)).is_err());
    let config = Path::new(&remote).join("hooks/pre-receive");
    use std::os::unix::fs::PermissionsExt;
    fs::write(&config, "#!/bin/sh\nexit 1\n").unwrap();
    fs::set_permissions(&config, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(cycle(&c, &remote, true, observe, |_| Ok(true), never).is_err());
    let state: Progress =
        serde_json::from_slice(&fs::read(c.directory.join("automatic.json")).unwrap()).unwrap();
    assert!(!state.pending.unwrap().published);
    assert_eq!(state.previous_tag, "previous");
    assert!(git(&c.root, &["ls-remote", "--tags", &remote]).is_empty());
}

#[test]
fn scheduled_restart_rechecks_host_credentials_before_resuming() {
    let (_dir, mut c, remote) = repository();
    let a = c.automatic.as_ref().unwrap();
    fs::write(&a.policy, serde_json::to_vec(&fixtures::policy()).unwrap()).unwrap();
    let _store = Store::open(&a.database, fixtures::policy()).unwrap();
    git(
        &c.root,
        &[
            "config",
            &format!("url.{remote}.insteadOf"),
            &format!("https://github.com/{}.git", c.repository),
        ],
    );
    let head = advance(&c, &remote);
    let status = cycle(
        &c,
        &remote,
        true,
        || Ok(observed(std::slice::from_ref(&head), true)),
        |_| Ok(true),
        |_, _, _| Err("interrupted".into()),
    );
    assert_eq!(status.unwrap_err(), "interrupted");
    let path = c.directory.join("automatic.json");
    let pending = fs::read(&path).unwrap();
    c.build.testflight.private_key_path = c.directory.join("absent/AuthKey_KEY.p8");
    assert!(run(&c, true)
        .unwrap_err()
        .contains("local App Store Connect key"));
    assert_eq!(fs::read(&path).unwrap(), pending);
    assert!(!receipt_path(&c, &tag_name(&head)).exists());
}

#[path = "idle_tests.rs"]
mod idle;

#[test]
fn legacy_delivery_cannot_immediately_start_another_release() {
    let (_dir, c, remote) = legacy_repository();
    let head = advance(&c, &remote);
    let obs = || Ok(observed(std::slice::from_ref(&head), true));
    let status = cycle(&c, &remote, false, obs, |_| Ok(true), never).unwrap();
    assert_eq!(status["state"], "cooldown");
    assert!(!c.directory.join("automatic.json").exists());
}

#[test]
fn recent_activity_overrides_stale_batch_idle_time() {
    let mut s = Snapshot::default();
    let mut policy = fixtures::policy();
    policy.idle = 300;
    s.ledger.step(10, true, &policy, None).unwrap();
    s.now = 500;
    assert!(!Observation::new(&s, &policy, 799).quiet);
    assert!(Observation::new(&s, &policy, 800).quiet);
}

#[path = "cooldown_tests.rs"]
mod cooldown;

#[path = "certified_tests.rs"]
mod certified_tests;
