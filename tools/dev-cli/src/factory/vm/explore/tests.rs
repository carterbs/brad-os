use super::*;

#[test]
fn accept_only_named_simulator_interactions() {
    for input in [
        r#"{"operation":"inspect"}"#,
        r#"{"operation":"tap","label":"Profile","element":"button"}"#,
        r#"{"operation":"type","label":"Reps","text":"10"}"#,
        r#"{"operation":"swipe","direction":"up"}"#,
        r#"{"operation":"stop"}"#,
    ] {
        assert!(action(input.as_bytes()).is_ok());
    }
    for input in [
        r#"{"operation":"shell"}"#,
        r#"{"operation":"inspect","device":"other"}"#,
        r#"{"operation":"tap","label":"","element":"button"}"#,
        r#"{"operation":"tap","label":"a","element":"unknown"}"#,
        r#"{"operation":"type","label":"x","text":"a\nb"}"#,
        r#"{"operation":"swipe","direction":"other"}"#,
    ] {
        assert!(action(input.as_bytes()).is_err());
    }
    let long = serde_json::json!({"operation":"type","label":"x","text":"a".repeat(257)});
    assert!(action(&serde_json::to_vec(&long).unwrap()).is_err());
}

#[test]
fn diagnostic_round_trip_is_bound_to_worker_tree_and_sequence() {
    let root = tempfile::tempdir().unwrap();
    let repo = root.path();
    let git = |args: &[&str]| {
        assert!(Command::new("/usr/bin/git")
            .current_dir(repo)
            .args(args)
            .status()
            .unwrap()
            .success())
    };
    git(&["init", "-q"]);
    for path in [
        "ios/BradOS/a",
        "packages/functions/b",
        "scripts/otel-collector/c",
        "package-lock.json",
        "tsconfig.json",
    ] {
        let file = repo.join(path);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, "{}").unwrap();
        git(&["add", path]);
    }
    fs::write(repo.join("package.json"), "{}").unwrap();
    git(&["add", "package.json"]);
    fs::write(repo.join("explore-run"), "").unwrap();
    let dir = repo.join("session");
    let lease = integration::synthetic_lease(repo, "owner".into());
    let key = lease.credential();
    std::thread::scope(|scope| {
        let run = scope.spawn(|| start_with(key, &dir, repo));
        let begin = Instant::now();
        while !repo.join("interactive-running").exists() {
            assert!(!run.is_finished() && begin.elapsed().as_secs() < 12);
            std::thread::sleep(Duration::from_millis(50));
        }
        let inspect = r#"{"operation":"inspect"}"#;
        let call = |command| control_with(key, &dir, command, repo);
        let other = format!("{}.{}", key.split_once('.').unwrap().0, "a".repeat(64));
        assert!(control_with(&other, &dir, inspect, repo).is_err());
        let session = fs::read(dir.join("session")).unwrap();
        fs::write(dir.join("session"), "wrong").unwrap();
        assert!(call(inspect).is_err());
        fs::write(dir.join("session"), session).unwrap();
        assert!(call(r#"{"operation":"swipe","direction":"up"}"#).is_err());
        call(inspect).unwrap();
        assert_eq!(fs::read(dir.join("frame-0.txt")).unwrap(), b"Profile");
        fs::write(dir.join("next"), "0").unwrap();
        assert!(call(inspect).is_err());
        fs::write(dir.join("next"), "1").unwrap();
        fs::write(repo.join("package.json"), "[]").unwrap();
        git(&["add", "package.json"]);
        assert!(call(inspect).is_err());
        fs::write(repo.join("package.json"), "{}").unwrap();
        git(&["add", "package.json"]);
        call(r#"{"operation":"stop"}"#).unwrap();
        run.join().unwrap().unwrap();
        assert!(call(inspect).is_err());
        assert!(!dir.join("proof").exists());
    });
}

#[test]
fn only_complete_diagnostic_frames_are_saved() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    assert!(session(b"\0factory-explore-v1 short").is_err());
    assert!(bounded(dir, 0).is_err());
    fs::write(dir.join("image-0.png"), b"\x89PNG\r\n\x1a\n").unwrap();
    fs::write(dir.join("tree-0.txt"), "Profile").unwrap();
    assert!(bounded(&dir.join("tree-0.txt"), 3).is_err());
    let mut frame = exchange(dir, 0, Action::Inspect {}).unwrap();
    assert!(!dir.join("image-0.png").exists());
    assert!(exchange(dir, 0, Action::Inspect {}).is_err());
    save(dir, 0, &serde_json::to_vec(&frame).unwrap()).unwrap();
    frame.hierarchy.clear();
    assert!(save(dir, 1, &serde_json::to_vec(&frame).unwrap()).is_err());
    assert!(!dir.join("frame-1.png").exists());
}

#[test]
#[ignore = "requires an isolated offline lab, pinned sandbox with two private profiles and a disposable checkout"]
fn sandbox_exploration() {
    let path = |key| PathBuf::from(std::env::var_os(key).unwrap());
    let lab = path("VM_LAB");
    let work = path("VM_WORK");
    let (mut lease, listener) = Lease::reserve().unwrap();
    lease.lab(listener, "diagnostic".into(), path("VM_ROOT"));
    let client = |profile: &str| {
        let mut c = Command::new(lab.join("codex-aarch64-apple-darwin"));
        c.current_dir(&work)
            .env_clear()
            .env("HOME", std::env::var_os("HOME").unwrap())
            .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
            .env("CODEX_HOME", lab.join(profile))
            .env(ENV, lease.credential())
            .args(["sandbox", "-P", "code", "--", "./factory-vm"]);
        c
    };
    let start = Instant::now();
    let mut runner = client("profile2")
        .args(["--explore", "frames"])
        .spawn()
        .unwrap();
    let call = |action: &str| {
        client("profile3")
            .args(["--control", "frames", action])
            .status()
            .unwrap()
            .success()
    };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        loop {
            assert!(runner.try_wait().unwrap().is_none() && start.elapsed().as_secs() < 1080);
            std::thread::sleep(Duration::from_secs(15));
            if call(r#"{"operation":"inspect"}"#) {
                break;
            }
        }
        eprintln!("First frame after {}s", start.elapsed().as_secs());
        let commands = [
            (
                r#"{"operation":"tap","element":"button","label":"Profile"}"#,
                "Strava",
            ),
            (
                r#"{"operation":"tap","element":"button","label":"Strava"}"#,
                "Developer: Inject Tokens",
            ),
            (
                r#"{"operation":"swipe","direction":"up"}"#,
                "Developer: Inject Tokens",
            ),
            (
                r#"{"operation":"tap","element":"button","label":"Developer: Inject Tokens"}"#,
                "Athlete ID",
            ),
            (r#"{"operation":"swipe","direction":"up"}"#, "Athlete ID"),
            (
                r#"{"operation":"type","label":"Athlete ID (from profile URL)","text":"424242"}"#,
                "424242",
            ),
        ];
        for (i, (cmd, expected)) in commands.iter().enumerate() {
            let step = Instant::now();
            assert!(call(cmd));
            let tree =
                fs::read_to_string(work.join(format!("frames/frame-{}.txt", i + 1))).unwrap();
            assert!(
                tree.contains(expected) && !tree.starts_with("Action failed"),
                "unexpected screen at {i}"
            );
            eprintln!("Step {i} took {}ms", step.elapsed().as_millis());
        }
    }));
    if runner.try_wait().unwrap().is_none() {
        assert!(call(r#"{"operation":"stop"}"#));
    }
    assert!(runner.wait().unwrap().success());
    result.unwrap();
    assert!(!work.join("proof").exists());
}

#[test]
fn fixed_guest_step_binds_the_created_phone_and_test_container() {
    let root = tempfile::tempdir().unwrap();
    let dir = root.path();
    let phone = dir.join("phone");
    let device = "11111111-2222-3333-4444-555555555555";
    let resolve = |c: &mut Command| {
        assert_eq!(c.get_program(), "/usr/bin/xcrun");
        assert_eq!(
            c.get_args().collect::<Vec<_>>(),
            [
                "simctl",
                "get_app_container",
                device,
                "local.qa.Checks.xctrunner",
                "data"
            ]
        );
        Ok(dir.to_str().unwrap().as_bytes().to_vec())
    };
    fs::write(dir.join("Journey.swift"), "other").unwrap();
    assert!(step_in(0, dir, &phone, resolve, io::sink()).is_err());
    fs::write(dir.join("Journey.swift"), SOURCE).unwrap();
    fs::write(&phone, "booted").unwrap();
    assert!(step_in(0, dir, &phone, resolve, io::sink()).is_err());
    fs::write(&phone, device).unwrap();
    fs::write(dir.join("action.json"), br#"{"operation":"inspect"}"#).unwrap();
    fs::create_dir(dir.join("tmp")).unwrap();
    let mut reply = Vec::new();
    std::thread::scope(|scope| {
        scope.spawn(|| {
            std::thread::sleep(Duration::from_millis(200));
            fs::write(dir.join("tmp/image-0.png"), b"\x89PNG\r\n\x1a\n").unwrap();
            fs::write(dir.join("tmp/tree-0.txt"), "screen").unwrap();
        });
        step_in(0, dir, &phone, resolve, &mut reply).unwrap();
    });
    save(dir, 0, &reply).unwrap();
    assert_eq!(fs::read(dir.join("frame-0.txt")).unwrap(), b"screen");
}
