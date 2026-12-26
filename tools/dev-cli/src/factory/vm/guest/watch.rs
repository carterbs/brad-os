//! A Watch app runs on a paired watchOS destination, never on the phone's
//! SpringBoard. The two XCTest runners share only synthetic guest services.
use super::*;
const BUNDLE: &str = "com.bradcarter.brad-os.watchkitapp";
const APP_PATH: &str = "dd/Build/Products/Debug-watchsimulator/Brad OS Watch.app";

pub(in crate::factory::vm) fn requested(source: &str) -> bool {
    source.lines().any(|line| line == "// factory-vm: Watch")
}

fn connected(devices: &serde_json::Value, pair: &str, watch: &str, phone: &str) -> bool {
    let state = &devices["pairs"][pair];
    state["state"] == "(active, connected)"
        && state["watch"]["udid"] == watch
        && state["watch"]["state"] == "Booted"
        && state["phone"]["udid"] == phone
        && state["phone"]["state"] == "Booted"
}

fn capture(args: &[&str], failure: &'static str) -> io::Result<String> {
    let bytes = output(&mut cmd("xcrun", args)).map_err(|_| Error::other(failure))?;
    let value = String::from_utf8(bytes).map_err(Error::other)?;
    require(!value.trim().is_empty(), failure)?;
    Ok(value.trim().into())
}

// A connected CoreSimulator pair and an installed container do not mean
// WatchConnectivity has registered the companion. Look only at the Debug
// app's activation messages from this launch on this exact phone.
fn ready(log: &str, offset: usize, phone: &str) -> bool {
    let mut installed = false;
    let mut reachable = false;
    for line in log.get(offset..).unwrap_or("").lines() {
        let Ok(event) = serde_json::from_str::<serde_json::Value>(line) else {
            continue;
        };
        if event["resource"]["simulator.udid"] != phone {
            continue;
        }
        match event["body"].as_str().map(str::trim) {
            Some("- Watch app installed: true") => installed = true,
            Some("- Watch app installed: false") => installed = false,
            Some("- Reachable: true" | "Watch reachability changed: true") => reachable = true,
            Some("- Reachable: false" | "Watch reachability changed: false") => reachable = false,
            _ => {}
        }
    }
    installed && reachable
}

pub(super) struct Pair {
    id: String,
    phone: String,
    pub(super) watch: String,
}

impl Pair {
    pub(super) fn create(phone: &str) -> io::Result<Option<Self>> {
        let journey = fs::read_to_string("Journey/Checks/Journey.swift")?;
        if !requested(&journey) {
            return Ok(None);
        }
        fs::create_dir_all("Watch/Checks")?;
        fs::write("Watch/Checks/Journey.swift", journey)?;
        let project = include_str!("../Journey.yml")
            .replace("platform: iOS", "platform: watchOS")
            .replace("\"17.0\"", "\"10.0\"")
            .replace("local.qa.Checks", "local.qa.WatchChecks");
        fs::write("Watch/project.yml", project)?;
        let mut generate = cmd(
            std::env::current_dir()?
                .join("bin/xcodegen")
                .to_str()
                .ok_or(Error::other("guest path"))?,
            &["generate"],
        );
        generate.current_dir("Watch");
        logged(generate, false)?;
        let watch = capture(
            &[
                "simctl",
                "create",
                "Factory Watch",
                "com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-11-46mm",
                "com.apple.CoreSimulator.SimRuntime.watchOS-26-5",
            ],
            "cannot create watchOS 26.5 simulator",
        )?;
        let id = capture(
            &["simctl", "pair", &watch, phone],
            "cannot pair Watch and iPhone simulators",
        )?;
        Ok(Some(Self {
            id,
            phone: phone.into(),
            watch,
        }))
    }

    fn check(&self) -> io::Result<()> {
        let pairs = capture(
            &["simctl", "list", "pairs", "--json"],
            "cannot read simulator pairs",
        )?;
        require(
            connected(
                &serde_json::from_str(&pairs)?,
                &self.id,
                &self.watch,
                &self.phone,
            ),
            "Watch and iPhone simulators are not booted, active and connected",
        )
    }

    pub(super) fn boot(&self) -> io::Result<()> {
        logged(
            cmd("xcrun", &["simctl", "bootstatus", &self.watch, "-b"]),
            false,
        )
        .map_err(|e| Error::other(format!("Watch simulator boot: {e}")))
    }

    pub(super) fn register(&self) -> io::Result<()> {
        self.register_with_delay(|seconds| sleep(Duration::from_secs(seconds)))
    }

    pub(super) fn register_with_delay(&self, delay: impl Fn(u64)) -> io::Result<()> {
        let path = "otel/logs.jsonl";
        let mut registration = File::create("watch-registration.log")?;
        for attempt in 1..=2 {
            self.check()?;
            let offset = fs::metadata(path).map_or(0, |m| m.len() as usize);
            install_phone(&self.phone)?;
            self.install()?;
            // Let the two independent install notifications propagate first.
            delay(6);
            self.activate()?;
            launch_phone(&self.phone)?;
            for tick in 0..20 {
                // A first-run Health Access sheet can obscure the Watch app
                // after launch. Bring the app forward without granting access.
                if tick == 6 {
                    self.activate()?;
                }
                if ready(
                    &fs::read_to_string(path).unwrap_or_default(),
                    offset,
                    &self.phone,
                ) {
                    writeln!(registration,"WatchConnectivity registered and reachable before UI tests on attempt {attempt}")?;
                    return Ok(());
                }
                delay(1);
            }
            writeln!(registration,"Attempt {attempt}: simulator pair connected, no matching installed and reachable WatchConnectivity session")?;
        }
        Err(Error::other("WatchConnectivity registration unavailable after reinstalling both apps. Check the companion bundle and session activation before retrying."))
    }

    fn activate(&self) -> io::Result<()> {
        logged(
            cmd("xcrun", &["simctl", "launch", &self.watch, BUNDLE]),
            false,
        )
        .map_err(|e| Error::other(format!("Watch launch {BUNDLE}: {e}")))
    }

    fn install(&self) -> io::Result<()> {
        for args in [
            &["simctl", "install", &self.watch, APP_PATH][..],
            &["simctl", "get_app_container", &self.watch, BUNDLE, "app"][..],
        ] {
            logged(cmd("xcrun", args), false)
                .map_err(|e| Error::other(format!("Watch {} {BUNDLE}: {e}", args[1])))?;
        }
        Ok(())
    }

    pub(super) fn tests(&self) -> io::Result<()> {
        let dest = format!("platform=watchOS Simulator,id={}", self.watch);
        let log = File::create("watch.log")?;
        let status = cmd(
            "xcodebuild",
            &[
                "test",
                "-project",
                "Watch/Journey.xcodeproj",
                "-scheme",
                "Journey",
                "-destination",
                &dest,
                "-parallel-testing-enabled",
                "NO",
                "-derivedDataPath",
                "WatchDD",
                "-resultBundlePath",
                "watch.xcresult",
                "-test-timeouts-enabled",
                "YES",
                "-default-test-execution-time-allowance",
                "300",
            ],
        )
        .stdin(Stdio::null())
        .stdout(log.try_clone()?)
        .stderr(log)
        .status()?;
        let export = logged(
            cmd(
                "xcrun",
                &[
                    "xcresulttool",
                    "export",
                    "attachments",
                    "--path",
                    "watch.xcresult",
                    "--output-path",
                    "watch-images",
                ],
            ),
            false,
        );
        require(
            status.success(),
            "Watch UI tests failed, inspect the Watch section in journey.log",
        )?;
        export
    }

    pub(super) fn close(&self) -> io::Result<()> {
        logged(cmd("xcrun", &["simctl", "shutdown", &self.watch]), false)?;
        logged(cmd("xcrun", &["simctl", "unpair", &self.id]), false)?;
        logged(cmd("xcrun", &["simctl", "delete", &self.watch]), false)
    }

    pub(super) fn verify(&self) -> io::Result<()> {
        self.check()?;
        for (path, device) in [
            ("watch.xcresult", &self.watch),
            ("journey.xcresult", &self.phone),
        ] {
            let summary = capture(
                &[
                    "xcresulttool",
                    "get",
                    "test-results",
                    "summary",
                    "--path",
                    path,
                ],
                "missing paired UI result bundle",
            )?;
            let summary: serde_json::Value = serde_json::from_str(&summary)?;
            require(crate::factory::promotion::locked_mac::passes(&summary,device),"expected positive paired UI test counts on both assigned simulators without failures or skips")?;
            writeln!(
                File::options().append(true).open("watch.log")?,
                "{path} passed {} tests on {device}",
                summary["passedTests"]
            )?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn paired_ui_requires_both_exact_devices_and_active_link() {
        let mut devices = json!({"pairs":{"one":{
            "watch":{"udid":"watch","state":"Booted"},
            "phone":{"udid":"phone","state":"Booted"},
            "state":"(active, connected)"}}});
        assert!(connected(&devices, "one", "watch", "phone"));
        assert!(!connected(&devices, "other", "watch", "phone"));
        assert!(!connected(&devices, "one", "phone", "watch"));
        assert!(!connected(&devices, "one", "watch", "other"));
        devices["pairs"]["one"]["state"] = json!("(active, disconnected)");
        assert!(!connected(&devices, "one", "watch", "phone"));
        devices["pairs"]["one"]["state"] = json!("(active, connected)");
        for kind in ["phone", "watch"] {
            devices["pairs"]["one"][kind]["state"] = json!("Shutdown");
            assert!(!connected(&devices, "one", "watch", "phone"));
            devices["pairs"]["one"][kind]["state"] = json!("Booted");
        }
    }
    #[test]
    fn only_an_explicit_watch_journey_requests_a_pair() {
        assert!(requested(
            "// factory-vm: BradOSTests\n// factory-vm: Watch\r\nimport XCTest"
        ));
        for ordinary in ["", "watchOS", "// factory-vm: Watchdog", "app.watch"] {
            assert!(!requested(ordinary));
        }
    }
}

#[test]
fn require_the_new_launch_and_correct_simulator_for_registration() {
    let log = |body: &str, device: &str| {
        format!(
            "{}\n",
            serde_json::json!({"resource":{"simulator.udid":device},"body":body})
        )
    };
    let installed = log("  - Watch app installed: true", "phone");
    let awake = log("  - Reachable: true", "phone");
    let stale = installed.clone() + &awake;
    assert!(!ready(&stale, stale.len(), "phone"));
    assert!(!ready(&stale, stale.len() + 1, "phone"));
    assert!(!ready(&stale, 0, "another"));
    assert!(!ready(&installed, 0, "phone"));
    assert!(!ready(&awake, 0, "phone"));
    assert!(!ready(
        &(installed.clone() + &log("  - Reachable: false", "phone")),
        0,
        "phone"
    ));
    assert!(!ready(
        &(awake + &log("  - Watch app installed: false", "phone")),
        0,
        "phone"
    ));
    assert!(ready(&stale, 0, "phone"));
    assert!(ready(
        &("partial\n".to_owned() + &installed + &log("Watch reachability changed: true", "phone")),
        0,
        "phone"
    ));
    assert!(!ready(
        &(stale.clone() + &log("Watch reachability changed: false", "phone")),
        0,
        "phone"
    ));
}
