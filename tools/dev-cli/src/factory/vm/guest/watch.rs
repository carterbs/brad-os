//! A Watch app runs on a paired watchOS destination, never on the phone's
//! SpringBoard. The two XCTest runners share only synthetic guest services.
use super::*;
const BUNDLE: &str = "com.bradcarter.brad-os.watchkitapp";
const APP_PATH: &str = "dd/Build/Products/Debug-watchsimulator/Brad OS Watch.app";

pub(super) fn requested(source: &str) -> bool {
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

pub(super) struct Pair {
    id: String,
    phone: String,
    watch: String,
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

    pub(super) fn launch(&self) -> io::Result<()> {
        self.check()?;
        for args in [
            &["simctl", "install", &self.watch, APP_PATH][..],
            &["simctl", "get_app_container", &self.watch, BUNDLE, "app"][..],
            &["simctl", "launch", &self.watch, BUNDLE][..],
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
