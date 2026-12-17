//! Exercise the operator protocol against disposable state and a bare Git remote.
use std::path::Path;
use std::process::Command;

fn slots(dir: &Path, args: &[&str]) -> bool {
    Command::new(env!("CARGO_BIN_EXE_factory-slots"))
        .arg("--state-dir")
        .arg(dir)
        .args(args)
        .output()
        .unwrap()
        .status
        .success()
}

fn git(dir: &Path, args: &[&str]) -> std::process::Output {
    Command::new("git")
        .current_dir(dir)
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE")
        .args(args)
        .output()
        .unwrap()
}

fn claim(dir: &Path, token: &str) -> bool {
    let dest = format!("refs/heads/factory/cloud-{token}");
    let push = git(
        dir,
        &[
            "push",
            "--porcelain",
            &format!("--force-with-lease={dest}:"),
            "origin",
            &format!("HEAD:{dest}"),
        ],
    );
    push.status.success()
        && String::from_utf8(push.stdout)
            .unwrap()
            .lines()
            .any(|line| line.split('\t').take(2).eq(["*", &format!("HEAD:{dest}")]))
}

#[test]
fn refill_one_opening_without_restarting_the_other_workers() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    for args in [
        &["init", "--bare", "remote.git"][..],
        &["init", "local"],
        &["-C", "local", "remote", "add", "origin", "../remote.git"],
        &[
            "-C",
            "local",
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "--allow-empty",
            "-m",
            "synthetic integration",
        ],
    ] {
        assert!(git(dir, args).status.success());
    }
    let repo = dir.join("local");
    let queue = [
        ("1", "a"),
        ("2", "b"),
        ("3", "c"),
        ("4", "d"),
        ("5", "e"),
        ("6", "f"),
        ("7", "g"),
    ];
    let refill = || {
        queue
            .iter()
            .filter(|(n, t)| slots(dir, &["reserve", n, t]))
            .copied()
            .collect::<Vec<_>>()
    };
    assert!(slots(dir, &["tick", "sol"]));
    assert!(!slots(dir, &["tick", "overlap"]));
    assert_eq!(refill(), queue[..5]);
    assert!(slots(dir, &["end-tick", "sol"]));
    let winners = std::thread::scope(|s| {
        let one = s.spawn(|| claim(&repo, "a"));
        let two = s.spawn(|| claim(&repo, "a"));
        usize::from(one.join().unwrap()) + usize::from(two.join().unwrap())
    });
    assert_eq!(winners, 1);
    assert!(!claim(&repo, "a"));
    assert!(claim(&repo, "b"));
    assert!(claim(&repo, "c"));
    // Three running and two queued still occupy all five slots.
    assert!(slots(dir, &["tick", "next"]));
    assert!(slots(dir, &["qa", "1", "a"]));
    assert!(!slots(dir, &["release", "1", "wrong"]));
    assert!(refill().is_empty());
    // Simulate verified termination and handoff of a, then terminal failure of b.
    assert!(slots(dir, &["release", "1", "a"]));
    assert!(slots(dir, &["reserve", "6", "f"]));
    assert!(claim(&repo, "f"));
    assert!(!slots(dir, &["reserve", "7", "g"]));
    assert!(slots(dir, &["release", "2", "b"]));
    assert!(slots(dir, &["reserve", "7", "g"]));
    assert!(slots(dir, &["end-tick", "next"]));
    let state: serde_json::Value =
        serde_json::from_slice(&std::fs::read(dir.join("state.json")).unwrap()).unwrap();
    assert_eq!(state["slots"].as_object().unwrap().len(), 5);
    for (issue, token) in &queue[2..] {
        assert_eq!(state["slots"][issue]["token"], *token);
    }
}
