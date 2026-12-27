use super::*;

#[test]
fn accept_only_named_simulator_interactions() {
    for input in [
        r#"{"operation":"inspect"}"#,
        r#"{"operation":"reset"}"#,
        r#"{"operation":"tap_at","frame":0,"x":0.5,"y":0.3}"#,
        r#"{"operation":"type_focused","frame":1,"text":"42"}"#,
        r#"{"operation":"tap","label":"Profile","element":"button"}"#,
        r#"{"operation":"type","label":"Reps","text":"10"}"#,
        r#"{"operation":"swipe","direction":"up"}"#,
        r#"{"operation":"stop"}"#,
    ] {
        assert!(action(input.as_bytes()).is_ok());
    }
    for input in [
        r#"{"operation":"shell"}"#,
        r#"{"operation":"tap_at","frame":0,"x":-0.1,"y":0.3}"#,
        r#"{"operation":"tap_at","frame":0,"x":0.5,"y":1}"#,
        r#"{"operation":"type_focused","frame":1,"text":""}"#,
        r#"{"operation":"inspect","device":"other"}"#,
        r#"{"operation":"reset","device":"other"}"#,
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
    integration::synthetic_guest(repo);
    fs::create_dir_all(repo.join("receipts/0")).unwrap();
    let receipt = repo.join("receipts/0/latest");
    fs::write(&receipt, "previous").unwrap();
    let (mut lease, listener) = Lease::reserve().unwrap();
    lease.durable = true;
    lease.lab(listener, "owner".into(), repo.to_owned());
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
        let reset = r#"{"operation":"reset"}"#;
        assert!(call(reset).is_err());
        call(inspect).unwrap();
        assert!(call(r#"{"operation":"tap_at","frame":1,"x":0.5,"y":0.5}"#).is_err());
        assert_eq!(fs::read(dir.join("frame-0.txt")).unwrap(), b"Profile");
        fs::write(dir.join("next"), "0").unwrap();
        assert!(call(inspect).is_err());
        fs::write(dir.join("next"), "1").unwrap();
        call(reset).unwrap();
        assert_eq!(fs::read(dir.join("frame-1.txt")).unwrap(), b"Today");
        assert!(call(r#"{"operation":"tap_at","frame":0,"x":0.5,"y":0.5}"#).is_err());
        fs::write(repo.join("package.json"), "[]").unwrap();
        git(&["add", "package.json"]);
        assert!(call(inspect).is_err());
        call(r#"{"operation":"stop"}"#).unwrap();
        fs::write(repo.join("package.json"), "{}").unwrap();
        git(&["add", "package.json"]);
        run.join().unwrap().unwrap();
        assert!(call(inspect).is_err());
        assert!(!dir.join("proof").exists());
        assert_eq!(fs::read(&receipt).unwrap(), b"pending");
        assert_eq!(fs::read_dir(repo.join("receipts/0")).unwrap().count(), 1);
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
    fs::write(dir.join("tree-0.txt"), "Profile").unwrap();
    assert!(exchange(dir, 0, Action::Inspect {}).is_err());
    save(dir, 0, &serde_json::to_vec(&frame).unwrap()).unwrap();
    frame.hierarchy.clear();
    assert!(save(dir, 1, &serde_json::to_vec(&frame).unwrap()).is_err());
    assert!(!dir.join("frame-1.png").exists());
}

#[test]
fn reset_requires_a_fresh_matching_acknowledgement() {
    let root = tempfile::tempdir().unwrap();
    let request = root.path().join("reset-request");
    let ready = root.path().join("reset-ready");
    fs::write(&ready, "1").unwrap();
    assert!(reset_guest(root.path(), 1).is_err());
    assert!(!request.exists());
    fs::remove_file(&ready).unwrap();
    std::thread::scope(|scope| {
        scope.spawn(|| {
            let start = Instant::now();
            while !request.exists() {
                assert!(start.elapsed() < Duration::from_secs(2));
                std::thread::sleep(Duration::from_millis(10));
            }
            assert_eq!(fs::read_to_string(&request).unwrap(), "2");
            fs::remove_file(&request).unwrap();
            fs::write(&ready, "2").unwrap();
        });
        reset_guest(root.path(), 2).unwrap();
    });
    assert!(!ready.exists());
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
        // A human or visual agent can choose each next action from the PNG
        // instead of replaying the scripted lab journey. Never accept argv.
        if std::env::var("VM_VISUAL_LAB").as_deref() == Ok("1") {
            let frames = work.join("frames");
            let opened = Instant::now();
            for index in 0.. {
                let file = frames.join(format!("after-{index}.json"));
                while !file.exists() {
                    assert!(
                        opened.elapsed().as_secs() < 220 && runner.try_wait().unwrap().is_none()
                    );
                    std::thread::sleep(Duration::from_millis(200));
                }
                let command = action(&bounded(&file, 4096).unwrap()).unwrap();
                if matches!(command, Action::Stop {}) {
                    assert!(index > 0);
                    return;
                }
                assert!(call(&serde_json::to_string(&command).unwrap()));
            }
        }
        let commands = [
            (
                r#"{"operation":"tap","element":"button","label":"Profile"}"#,
                "Strava",
            ),
            (
                r#"{"operation":"tap_at","frame":1,"x":0.38,"y":0.304}"#,
                "Connect with Strava",
            ),
            (
                r#"{"operation":"swipe","direction":"up"}"#,
                "Developer: Inject Tokens",
            ),
            (
                r#"{"operation":"tap","element":"button","label":"Developer: Inject Tokens"}"#,
                "Developer: Inject Tokens",
            ),
            (r#"{"operation":"swipe","direction":"up"}"#, "Athlete ID"),
            (
                r#"{"operation":"type","label":"Athlete ID (from profile URL)","text":"424242"}"#,
                "424242",
            ),
        ];
        let mut frame = 0;
        for (i, (cmd, expected)) in commands.iter().enumerate() {
            let step = Instant::now();
            let mut input: serde_json::Value = serde_json::from_str(cmd).unwrap();
            if input.get("frame").is_some() {
                input["frame"] = frame.into();
            }
            assert!(call(&input.to_string()));
            loop {
                frame += 1;
                let tree =
                    fs::read_to_string(work.join(format!("frames/frame-{frame}.txt"))).unwrap();
                assert!(!tree.starts_with("Action failed"), "action failed at {i}");
                if tree.contains(expected) {
                    break;
                }
                assert!(step.elapsed().as_secs() < 18, "unexpected screen at {i}");
                // Poll only the postcondition. Never repeat the input.
                assert!(call(r#"{"operation":"inspect"}"#));
            }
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
    assert!(step_in(0, dir, &phone, resolve, io::empty(), io::sink()).is_err());
    fs::write(dir.join("Journey.swift"), SOURCE).unwrap();
    fs::write(&phone, "booted").unwrap();
    assert!(step_in(0, dir, &phone, resolve, io::empty(), io::sink()).is_err());
    fs::write(&phone, device).unwrap();
    let input = br#"{"operation":"inspect"}"#;
    fs::create_dir(dir.join("tmp")).unwrap();
    let mut reply = Vec::new();
    std::thread::scope(|scope| {
        scope.spawn(|| {
            std::thread::sleep(Duration::from_millis(200));
            fs::write(dir.join("tmp/image-0.png"), b"\x89PNG\r\n\x1a\n").unwrap();
            fs::write(dir.join("tmp/tree-0.txt"), "screen").unwrap();
        });
        step_in(0, dir, &phone, resolve, &input[..], &mut reply).unwrap();
    });
    save(dir, 0, &reply).unwrap();
    assert_eq!(fs::read(dir.join("frame-0.txt")).unwrap(), b"screen");
}

#[test]
fn two_clients_cannot_take_the_same_simulator_and_disconnect_releases_it() {
    use std::net::TcpStream;
    let root = tempfile::tempdir().unwrap();
    let repo = root.path();
    let lease = integration::synthetic_lease(repo, "single-owner".into());
    fs::write(repo.join("explore-run"), "").unwrap();
    let (port, token) = lease.credential().split_once('.').unwrap();
    let open = |client: &[u8]| {
        let mut stream = TcpStream::connect(format!("127.0.0.1:{port}")).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(15)))
            .unwrap();
        let marker = format!("\0factory-explore-v1 {}", hex(client));
        let body = [
            &(marker.len() as u32).to_be_bytes()[..],
            marker.as_bytes(),
            b"archive",
        ]
        .concat();
        write!(stream,"POST /qa HTTP/1.1\r\nAuthorization: Bearer {token}\r\nX-Factory-Tree: {}\r\nContent-Length: {}\r\n\r\n","a".repeat(40),body.len()).unwrap();
        stream.write_all(&body).unwrap();
        stream
    };
    let first = open(b"one");
    let mut second = open(b"two");
    let mut reply = String::new();
    second.read_to_string(&mut reply).unwrap();
    assert!(reply.starts_with("HTTP/1.1 403"));
    drop(first);
    let start = Instant::now();
    loop {
        let ops = fs::read_to_string(repo.join("operations")).unwrap();
        if ops.contains("delete factory-qa-1") {
            assert_eq!(ops.matches("clone factory-base").count(), 1);
            break;
        }
        assert!(start.elapsed().as_secs() < 10);
        std::thread::sleep(Duration::from_millis(100));
    }
}

#[test]
fn reset_waits_for_the_fresh_xctest_process_before_inspecting() {
    let dir = tempfile::tempdir().unwrap();
    let work = dir.path();
    let phone = work.join("phone");
    fs::write(&phone, "11111111-2222-3333-4444-555555555555").unwrap();
    fs::write(work.join("Journey.swift"), SOURCE).unwrap();
    let folder = work.join("tmp");
    fs::create_dir(&folder).unwrap();
    let mut checks = 0;
    std::thread::scope(|scope| {
        scope.spawn(|| {
            let start = Instant::now();
            while !work.join("reset-request").exists() {
                assert!(start.elapsed() < Duration::from_secs(5));
                std::thread::sleep(Duration::from_millis(10));
            }
            fs::rename(work.join("reset-request"), work.join("reset-ready")).unwrap();
        });
        step_in(
            1,
            work,
            &phone,
            |_| {
                checks += 1;
                assert!(!folder.join("request.json").exists());
                if checks == 2 {
                    fs::write(folder.join("runner-ready"), "ready")?;
                    fs::write(folder.join("image-1.png"), b"\x89PNG\r\n\x1a\n")?;
                    fs::write(folder.join("tree-1.txt"), "Today")?;
                }
                Ok(work.as_os_str().as_encoded_bytes().to_vec())
            },
            &br#"{"operation":"reset"}"#[..],
            io::sink(),
        )
        .unwrap();
    });
    assert_eq!(checks, 2);
}

#[test]
fn ownership_change_discards_requests_crossing_inspection() {
    use std::{
        net::{TcpListener, TcpStream},
        sync::atomic::{AtomicU64, Ordering},
    };

    let owner_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let _owner_client = TcpStream::connect(owner_listener.local_addr().unwrap()).unwrap();
    let (owner, _) = owner_listener.accept().unwrap();
    owner.set_nonblocking(true).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let tree = "b".repeat(40);
    let generation = AtomicU64::new(0);
    std::thread::scope(|scope| {
        let run = scope.spawn(|| {
            let mut dispatched = 0;
            let controller = Controller {
                owner: &owner,
                listener: &listener,
                token: "token",
                tree: &tree,
                session: "session",
                epoch: &|| Some(generation.load(Ordering::Acquire)),
                check: &|| {
                    // Lose and regain ownership after the first frame was received.
                    let _ = generation.compare_exchange(0, 2, Ordering::AcqRel, Ordering::Acquire);
                    Ok(())
                },
            };
            let start = Instant::now();
            let result = controller.drive(
                start,
                || start.elapsed() < Duration::from_secs(10),
                |_, _, _| {
                    dispatched += 1;
                    generation.store(4, Ordering::Release);
                    Ok(b"frame crossing the ownership gap".to_vec())
                },
            );
            (result, dispatched)
        });
        let inspect = || {
            let mut conn = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
            conn.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            let payload = br#"{"session":"session","index":0,"command":{"operation":"inspect"}}"#;
            let len = 4 + CONTROL.len() + payload.len();
            write!(conn, "POST /qa HTTP/1.1\r\nAuthorization: Bearer token\r\nContent-Length: {len}\r\nX-Factory-Tree: {tree}\r\n\r\n").unwrap();
            conn.write_all(&(CONTROL.len() as u32).to_be_bytes())
                .unwrap();
            conn.write_all(CONTROL).unwrap();
            conn.write_all(payload).unwrap();
            let mut reply = String::new();
            conn.read_to_string(&mut reply).unwrap();
            assert!(reply.starts_with("HTTP/1.1 503"));
            assert!(!reply.contains("frame crossing"));
        };
        inspect();
        inspect();
        let (result, dispatched) = run.join().unwrap();
        assert_eq!(
            result.unwrap_err().to_string(),
            "ownership changed during simulator action"
        );
        assert_eq!(dispatched, 1);
    });
}
