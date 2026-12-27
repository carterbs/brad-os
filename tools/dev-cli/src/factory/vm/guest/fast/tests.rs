use super::*;
use std::sync::mpsc;

#[test]
fn ordinary_phone_only() {
    let journey = include_bytes!("../../../../../tests/fixtures/KeychainJourney.swift");
    assert!(plain(journey, b"ios/BradOS/project.yml\n"));
    assert!(plain(b"import XCTest", b"ios/\n"));
    for extension in ["BradOSTests", "Watch", "Meals", "Future"] {
        assert!(!plain(
            format!("import XCTest\r\n// factory-vm: {extension}\r\n").as_bytes(),
            b"ios/\n"
        ));
    }
    for core in [".nvmrc", "./.nvmrc", "ios/\n.nvmrc\n"] {
        assert!(!plain(journey, core.as_bytes()));
    }
    assert!(!plain(&[0xff], b"ios/\n"));
    assert!(!plain(journey, b""));
}

#[test]
fn two_branches_really_overlap() {
    let (created, creating) = mpsc::channel();
    let (prepared, preparing) = mpsc::channel();
    let (request, requested) = mpsc::channel();
    let (started, starting) = mpsc::channel();
    let (built, building) = mpsc::channel();
    let timeout = Duration::from_secs(5);
    let (id, ()) = schedule(
        move || {
            created.send(()).unwrap();
            preparing.recv_timeout(timeout).unwrap();
            requested.recv_timeout(timeout).unwrap();
            Ok("phone".to_string())
        },
        || {
            creating.recv_timeout(timeout).unwrap();
            prepared.send(()).unwrap();
            Ok(())
        },
        move || {
            request.send(()).unwrap();
            started.send(()).unwrap();
            building.recv_timeout(timeout).unwrap();
            Ok(())
        },
        |id| {
            assert_eq!(id, "phone");
            starting.recv_timeout(timeout).unwrap();
            built.send(()).unwrap();
            Ok(())
        },
        || Ok(()),
    )
    .unwrap();
    assert_eq!(id, "phone");
}

#[test]
fn never_install_on_failed_stage() {
    for fail in ["device", "setup", "services", "build", "health"] {
        let stage = |name| {
            if name == fail {
                Err(Error::other("injected"))
            } else {
                Ok(())
            }
        };
        let result = schedule(
            || stage("device").map(|_| "phone".to_string()),
            || stage("setup"),
            || {
                assert_ne!(fail, "setup");
                stage("services")
            },
            |_| {
                assert!(!matches!(fail, "device" | "setup"));
                stage("build")
            },
            || {
                assert_eq!(fail, "health");
                stage("health")
            },
        );
        assert!(result.is_err());
    }
}

#[test]
fn app_uses_offline_inputs_and_signed_emulator() {
    for native in [false, true] {
        let command = phone_build("platform=iOS Simulator,id=check", native);
        let args: Vec<_> = command
            .get_args()
            .map(|arg| arg.to_str().unwrap())
            .collect();
        for flag in [
            "CODE_SIGN_IDENTITY=-",
            "BRAD_OS_SYNTHETIC_QA=NO",
            "-disableAutomaticPackageResolution",
            "-skipPackageUpdates",
            "ARCHS=arm64",
            "ENABLE_DEBUG_DYLIB=NO",
            "SWIFT_ENABLE_EXPLICIT_MODULES=YES",
            "CLANG_ENABLE_EXPLICIT_MODULES=YES",
            "platform=iOS Simulator,id=check",
        ] {
            assert!(args.contains(&flag), "{flag}");
        }
        assert_eq!(args.last(), Some(&"build"));
        assert!(args.windows(2).any(|a| a == ["-jobs", "4"]));
        assert_eq!(args.contains(&"FactoryPackages"), native);
        assert_eq!(args.contains(&"SourcePackages"), !native);
        assert_eq!(
            args.iter().any(|s| s.contains("driver-batch-count")),
            native
        );
        assert!(!args.iter().any(
            |s| s.contains("skipPackagePluginValidation") || s.contains("CODE_SIGNING_ALLOWED")
        ));
    }
}

#[test]
fn post_boot_health_failure_precedes_missing_screenshots() {
    let trace = Trace::default();
    recheck(&trace, || true).unwrap();
    assert!(recheck(&trace, || false).is_err());
    assert!(trace
        .run(Stage::Evidence, || require(false, "missing screenshots"))
        .is_err());
    let report: serde_json::Value = serde_json::from_str(&trace.json()).unwrap();
    assert_eq!(
        report["first_failure"],
        serde_json::json!({"stage":"backend_recheck","kind":"operation"})
    );
    assert_eq!(report["stages"][0]["passed"], true);
    assert_eq!(report["stages"][1]["passed"], false);
}
