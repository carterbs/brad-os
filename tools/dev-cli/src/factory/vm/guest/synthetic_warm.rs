//! A synthetic Xcode and simctl boundary for guest orchestration tests.
use super::*;
use std::os::unix::fs::PermissionsExt;

pub(super) fn fixture() -> (tempfile::TempDir, PathBuf) {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let fixture = root.join("fixture");
    for dir in [
        "share/job",
        "share/kit",
        "fixture/ios/BradOS/BradOS",
        "fixture/images",
        "fixture/watch-images",
        "fixture/scripts",
        "fixture/jdk/bin",
        "fixture/bin",
    ] {
        fs::create_dir_all(root.join(dir)).unwrap();
    }
    fs::create_dir_all(fixture.join(LOCK).parent().unwrap()).unwrap();
    for file in [
        "share/job/Journey.swift",
        "share/kit/package-lock.json",
        "fixture/package-lock.json",
        "fixture/images/test.png",
        "fixture/watch-images/test.png",
        "fixture/.nvmrc",
    ] {
        fs::write(root.join(file), "input").unwrap();
    }
    fs::write(
        root.join("share/job/Journey.swift"),
        "// factory-vm: BradOSTests\n// factory-vm: Watch\n",
    )
    .unwrap();
    let packages = fixture.join("SourcePackages");
    let checkout = packages.join("checkouts/firebase-ios-sdk");
    fs::create_dir_all(&checkout).unwrap();
    fs::write(checkout.join("Package.swift"), "// synthetic dependency").unwrap();
    let git = |args: &[&str]| output(checkout::pinned_git(&checkout).args(args)).unwrap();
    git(&["init", "--quiet"]);
    git(&["add", "Package.swift"]);
    git(&[
        "-c",
        "user.name=Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "-c",
        "commit.gpgSign=false",
        "commit",
        "-qm",
        "Initial",
    ]);
    let revision = String::from_utf8(git(&["rev-parse", "HEAD"])).unwrap();
    let revision = revision.trim();
    let pins = serde_json::to_vec(&serde_json::json!({"pins":[{
        "identity":"firebase-ios-sdk", "state":{"revision":revision}
    }]}))
    .unwrap();
    fs::write(fixture.join(LOCK), &pins).unwrap();
    fs::write(root.join("share/kit/Package.resolved"), pins).unwrap();
    fs::write(packages.join("workspace-state.json"), serde_json::to_vec(&serde_json::json!({"object":{
        "dependencies":[{"packageRef":{"identity":"firebase-ios-sdk"}, "state":{"checkoutState":{"revision":revision}}, "subpath":"firebase-ios-sdk"}],
        "artifacts":[]
    }})).unwrap()).unwrap();
    for name in [
        "scripts/factory-worker-test",
        "bin/xcodegen",
        "xcodebuild",
        "xcrun",
        "node",
        "jdk/bin/java",
        "curl",
        "nc",
        "git",
        "sips",
    ] {
        let file = fixture.join(name);
        let script = match name {
            "git" => {
                "case \"$3\" in rev-parse) echo ef7d692fc6706e8f5628e26bcafaefa445c58a97;; esac"
            }
            "scripts/factory-worker-test" => {
                r#"echo "$@"
if test "$BRAD_TEST_GUEST_CHILD" != 1; then
  echo core >> "$HOME/warm-core-commands"
  echo "✔ Test run with 1 test in 1 suite passed after 1.0 seconds."
fi
test ! -e reject-core"#
            }
            "xcodebuild" => {
                r#"echo "$@"; if test "$BRAD_TEST_GUEST_CHILD" != 1; then echo "$@" >> "$HOME/warm-xcode-commands"; fi
if test "$BRAD_TEST_GUEST_CHILD" = warm-diagnostic && test "$1" = test-without-building
then exec /bin/sleep 60; fi
test ! -e fail-hosted || exit 1; echo "2026-12-22 01:32:✔ Test run with 72 tests in 12 suites passed after 2.258 seconds."; if test "$1" = test-without-building; then echo "** TEST EXECUTE SUCCEEDED **"; else echo "** TEST SUCCEEDED **"; fi"#
            }
            "xcrun" => {
                r#"
case "$1 $2" in
  "simctl create")
if test "$BRAD_TEST_GUEST_CHILD" != 1; then
  n=0; if test -e "$HOME/phone-number"; then n=$(cat "$HOME/phone-number"); fi; n=$((n+1))
  echo "$n" > "$HOME/phone-number"; echo "phone-$n"
elif test "$3" = "Factory Watch"; then echo wrist; else echo dummy; fi;;
  "simctl delete") echo "$@";;
  "xcresulttool export")
if test "$BRAD_TEST_GUEST_CHILD" != 1; then mkdir -p "$7"; echo picture > "$7/test.png"; fi
echo "$@";;
  "simctl launch")
echo "$@"
if test "$3" = "dummy"; then
  if test -e fail-watch; then exit 0; fi
  if test -e defer-watch; then mv defer-watch deferred; exit 0; fi
  echo '{"body":"  - Watch app installed: true","resource":{"simulator.udid":"dummy"}}' >> otel/logs.jsonl
  echo '{"body":"  - Reachable: true","resource":{"simulator.udid":"dummy"}}' >> otel/logs.jsonl
fi;;
  "simctl pair") test "$3 $4" = "wrist dummy" || exit 1; echo pair;;
  "simctl list") echo '{"pairs":{"pair":{"watch":{"udid":"wrist","state":"Booted"},"phone":{"udid":"dummy","state":"Booted"},"state":"(active, connected)"}}}';;
  "xcresulttool get")
if test "$BRAD_TEST_GUEST_CHILD" != 1; then
  n=$(cat "$HOME/phone-number")
  printf '{"result":"Passed","totalTestCount":1,"passedTests":1,"failedTests":0,"skippedTests":0,"devicesAndConfigurations":[{"device":{"deviceId":"phone-%s"}}]}\n' "$n"
  exit 0
fi
case "$6" in
  watch.xcresult) if test ! -e wrong-watch-device; then
    echo '{"result":"Passed","totalTestCount":72,"passedTests":72,"failedTests":0,"skippedTests":0,"devicesAndConfigurations":[{"device":{"deviceId":"wrist"}}]}'
    exit 0
  fi;;
  journey.xcresult|hosted.xcresult) ;;
  *) exit 1 ;;
esac
if test -e malformed-hosted; then echo invalid
elif test -e empty-hosted; then echo '{"result":"Passed","totalTestCount":0,"passedTests":0,"failedTests":0,"skippedTests":0,"devicesAndConfigurations":[{"device":{"deviceId":"dummy"}}]}'
else echo '{"result":"Passed","totalTestCount":72,"passedTests":72,"failedTests":0,"skippedTests":0,"devicesAndConfigurations":[{"device":{"deviceId":"dummy"}}]}'
fi;;
  *) echo "$@";;
esac"#
            }
            "sips" => "echo png > scaled.png",
            _ => "echo \"$@\"",
        };
        fs::write(&file, format!("#!/bin/sh\n{script}\n")).unwrap();
        fs::set_permissions(file, fs::Permissions::from_mode(0o700)).unwrap();
    }
    for (path, member) in [
        ("share/kit/kit.tar", "."),
        ("share/job/source.tar.gz", "package-lock.json"),
    ] {
        assert!(Command::new("tar")
            .current_dir(&fixture)
            .arg("cf")
            .arg(root.join(path))
            .arg(member)
            .status()
            .unwrap()
            .success());
    }
    (tmp, root)
}

pub(super) fn batch_child(root: &Path, handoff: bool) {
    let mut buffer = Vec::new();
    if handoff {
        warm::finish(
            &root.join("handoff-work"),
            File::open(root.join("share/job/Batch.json")).unwrap(),
            &mut buffer,
        )
        .unwrap();
    } else {
        run(
            root.join("share").to_str().unwrap(),
            "batch-work",
            &mut buffer,
        )
        .unwrap();
    }
    let batch: crate::factory::vm::batch::BatchReply = serde_json::from_slice(&buffer).unwrap();
    let [first, second] = batch.scenarios.as_slice() else {
        panic!("expected two scenario reports");
    };
    assert_eq!((first.issue, second.issue), (1, 2));
    assert!(first.evidence.passed, "{}", first.evidence.log);
    assert!(second.evidence.passed, "{}", second.evidence.log);
    assert_eq!(first.evidence.captures, [1, 0]);
    assert_eq!(second.evidence.captures, [1, 0]);
    let phone = |scenario: &crate::factory::vm::batch::ScenarioReply| {
        scenario
            .evidence
            .bundles
            .iter()
            .find(|bundle| bundle.name == "journey.xcresult")
            .unwrap()
            .device
            .clone()
    };
    assert_ne!(phone(first), phone(second));
    assert!(first
        .evidence
        .log
        .contains("-only-testing:Checks/Journey/testFirst"));
    assert!(second
        .evidence
        .log
        .contains("-only-testing:Checks/Journey/testSecond"));
    assert!(!second.evidence.log.contains("testFirst"));
    assert!(second.evidence.log.contains("batch_app_reused"));
    assert!(first.evidence.core.is_some());
    assert_eq!(first.evidence.core, second.evidence.core);
    let commands = fs::read_to_string(root.join("warm-xcode-commands")).unwrap();
    assert_eq!(
        commands
            .lines()
            .filter(|line| line.contains("-scheme BradOS ") && line.ends_with("build-for-testing"))
            .count(),
        1
    );
    assert_eq!(
        commands
            .lines()
            .filter(|line| line.starts_with("test-without-building ")
                && line.contains("-only-testing:BradOSTests"))
            .count(),
        1
    );
    assert_eq!(
        fs::read_to_string(root.join("warm-core-commands"))
            .unwrap()
            .lines()
            .count(),
        1
    );
    let first_phone = if handoff { "phone-2" } else { "phone-1" };
    let second_phone = if handoff { "phone-3" } else { "phone-2" };
    assert!(first
        .evidence
        .log
        .contains(&format!("simctl delete {first_phone}")));
    assert!(second
        .evidence
        .log
        .contains(&format!("simctl delete {second_phone}")));
    if handoff {
        assert!(first.evidence.log.contains("batch_app_reused"));
        assert!(!root.join("handoff-work/candidate-ready").exists());
    }
}

pub(super) fn write_plan(root: &Path) {
    let plan = serde_json::json!({
        "brados_core": true,
        "scenarios": [
            {"issue":1, "selectors":["Journey/testFirst"], "swift":"// factory-vm: BradOSTests\nimport XCTest"},
            {"issue":2, "selectors":["Journey/testSecond"], "swift":"// factory-vm: Meals\nimport XCTest"}
        ]
    });
    fs::write(
        root.join("share/job/Batch.json"),
        serde_json::to_vec(&plan).unwrap(),
    )
    .unwrap();
}

#[test]
fn handoff_reuses_the_build_after_diagnostic_runner_exit() {
    let root = std::env::current_dir().unwrap();
    let share = root.join("share");
    let work = root.join("handoff-work");
    match std::env::var("BRAD_TEST_GUEST_CHILD").as_deref() {
        Ok("warm-diagnostic") => {
            warm::diagnose(share.to_str().unwrap(), &work).unwrap();
            return;
        }
        Ok("warm-finish") => {
            batch_child(&root, true);
            return;
        }
        _ => {}
    }

    let (_fixture, root) = fixture();
    let share = root.join("share");
    let work = root.join("handoff-work");
    assert!(warm::handoff(&work, share.to_str().unwrap()).is_err());
    fs::write(share.join("job/Journey.swift"), explore::SOURCE).unwrap();
    write_plan(&root);
    let child = |mode| {
        let mut command = Command::new(std::env::current_exe().unwrap());
        command
            .env("HOME", &root)
            .env("BRAD_TEST_GUEST_CHILD", mode)
            .current_dir(&root)
            .args([
                "--exact",
                "factory::vm::guest::synthetic_warm::handoff_reuses_the_build_after_diagnostic_runner_exit",
                "--nocapture",
            ]);
        command
    };
    let mut diagnostic = child("warm-diagnostic").spawn().unwrap();
    let await_check =
        |process: &mut std::process::Child,
         check: &mut dyn FnMut(&mut std::process::Child) -> bool| {
            let started = Instant::now();
            while !check(process) {
                if started.elapsed() > Duration::from_secs(30) {
                    let _ = process.kill();
                    let _ = process.wait();
                    panic!("synthetic warm guest did not reach its expected state");
                }
                sleep(Duration::from_millis(50));
            }
        };
    await_check(&mut diagnostic, &mut |child| {
        assert!(child.try_wait().unwrap().is_none());
        work.join("candidate-diagnostic").is_file()
    });
    require(!work.join("candidate-ready").exists(), "premature handoff").unwrap();
    warm::handoff(&work, share.to_str().unwrap()).unwrap();
    assert!(warm::handoff(&work, share.to_str().unwrap()).is_err());
    await_check(&mut diagnostic, &mut |child| {
        child
            .try_wait()
            .unwrap()
            .inspect(|status| assert!(status.success()))
            .is_some()
    });
    assert!(work.join("candidate-ready").is_file());
    assert!(!work.join("explore-phone").exists());
    assert!(child("warm-finish").status().unwrap().success());
    assert!(!work.join("candidate-ready").exists());
}
