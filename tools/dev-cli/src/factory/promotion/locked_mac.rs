//! Narrow recovery for the suspended test host in docs/guides/locked-mac-qa.md.
//! Only the child xcodebuild and its private, unique result bundle are observed.
use serde_json::Value;
use std::{
    fs,
    path::{Path, PathBuf},
    process::{Child, Command, ExitStatus},
    time::{Duration, Instant},
};

pub(in crate::factory) fn passes(s: &Value, device: &str) -> bool {
    s["result"] == "Passed"
        && s["totalTestCount"].as_u64().is_some_and(|n| n > 0)
        && s["passedTests"] == s["totalTestCount"]
        && s["failedTests"] == 0
        && s["skippedTests"] == 0
        && s["devicesAndConfigurations"]
            .as_array()
            .is_some_and(|ds| ds.len() == 1 && ds[0]["device"]["deviceId"] == device)
}

fn logs(dir: &Path, depth: u8, found: &mut Vec<PathBuf>) -> Option<()> {
    if depth == 0 {
        return None;
    }
    for entry in fs::read_dir(dir).ok()? {
        let entry = entry.ok()?;
        let kind = entry.file_type().ok()?;
        if kind.is_dir() {
            logs(&entry.path(), depth - 1, found)?;
        } else if kind.is_file()
            && entry
                .file_name()
                .to_str()?
                .starts_with("Session-BradOSTests-")
        {
            found.push(entry.path());
        }
    }
    Some(())
}

fn stopped(dir: &Path, device: &str, build: u32) -> Option<u32> {
    let mut files = vec![];
    logs(dir, 8, &mut files)?;
    let [file] = files.as_slice() else {
        return None;
    };
    let text = fs::read_to_string(file).ok()?;
    let needle =
        format!("] {device}: Launched app with identifier: com.bradcarter.brad-os (pid = ");
    let mut launches = text.lines().filter(|l| l.contains(&needle));
    let launch = launches.next()?;
    if launches.next().is_some()
        || !launch.contains(&format!(" xcodebuild[{build}:"))
        || !text.contains("\"wait_for_debugger\" = 1;")
        || !text.contains("DTServiceHubClient failed to bless service hub")
        || !text
            .lines()
            .rev()
            .find(|l| l.contains("XCTHTestOperationStateMachine: Transitioning"))?
            .ends_with("from state Initial to AcquiredPID")
        || text.contains("Test Case '")
        || text.contains("Test Suite '")
    {
        return None;
    }
    let pid = launch
        .split_once(&needle)?
        .1
        .trim()
        .strip_suffix(')')?
        .parse::<u32>()
        .ok()?;
    (pid > 1 && pid <= i32::MAX as u32).then_some(pid)
}

fn host_matches(container: &str, row: &str) -> bool {
    let Some((status, path)) = row.trim().split_once('/') else {
        return false;
    };
    let parts = status.split_whitespace().collect::<Vec<_>>();
    // Darwin P_TRACED (sys/proc.h). Never resume a process attached to a debugger.
    parts.len() == 2
        && parts[0].starts_with('T')
        && u32::from_str_radix(parts[1], 16).is_ok_and(|flags| flags & 0x800 == 0)
        && container.ends_with("/Brad OS.app")
        && format!("/{path}") == format!("{container}/Brad OS")
}

fn resume(device: &str, pid: u32) -> Option<()> {
    let read = |program: &str, args: &[&str]| {
        let o = Command::new(program).args(args).output().ok()?;
        o.status
            .success()
            .then(|| String::from_utf8(o.stdout).ok())?
    };
    resume_with(device, pid, read)
}
fn resume_with(
    device: &str,
    pid: u32,
    mut read: impl FnMut(&str, &[&str]) -> Option<String>,
) -> Option<()> {
    let pid = pid.to_string();
    let app = read(
        "/usr/bin/xcrun",
        &[
            "simctl",
            "get_app_container",
            device,
            "com.bradcarter.brad-os",
            "app",
        ],
    )?;
    let row = read(
        "/bin/ps",
        &["-p", &pid, "-o", "state=", "-o", "flags=", "-o", "comm="],
    )?;
    if !host_matches(app.trim(), &row) {
        return None;
    }
    read("/bin/kill", &["-CONT", &pid])?;
    eprintln!("resumed suspended BradOSTests host once on {device}");
    Some(())
}

#[derive(Default)]
struct Probe {
    seen: Option<(u32, u64)>,
    attempted: bool,
}
impl Probe {
    fn at(&mut self, now: u64, pid: Option<u32>) -> bool {
        if self.attempted {
            return false;
        }
        if let (Some((previous, start)), Some(id)) = (self.seen, pid) {
            if previous == id {
                self.attempted = now.saturating_sub(start) >= 10;
                return self.attempted;
            }
        }
        self.seen = pid.map(|id| (id, now));
        false
    }
}

pub(super) fn wait(
    child: &mut Child,
    bundle: &Path,
    device: &str,
    limit: u64,
) -> Result<ExitStatus, String> {
    let start = Instant::now();
    let diagnostics = bundle.join("Staging/1_Test/Diagnostics");
    let mut probe = Probe::default();
    loop {
        if let Some(status) = child
            .try_wait()
            .map_err(|_| "cannot observe simulator test command")?
        {
            return Ok(status);
        }
        let elapsed = start.elapsed().as_secs();
        if elapsed >= limit {
            child.kill().map_err(|_| "cannot stop stalled xcodebuild")?;
            let _ = child.wait();
            return Err("simulator test deadline reached; inspect private xcresult".into());
        }
        if !probe.attempted && diagnostics.is_dir() {
            let pid = stopped(&diagnostics, device, child.id());
            if probe.at(elapsed, pid) {
                if let Some(id) = pid {
                    let _ = resume(device, id);
                }
            }
        }
        std::thread::sleep(Duration::from_secs(1));
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    const LOG:&str="test xcodebuild[42:1] SIM: Launching app with identifier: com.bradcarter.brad-os and options: {\n    \"wait_for_debugger\" = 1;\ntest xcodebuild[42:2] SIM: Launched app with identifier: com.bradcarter.brad-os (pid = 567)\ntest XCTHTestOperationStateMachine: Transitioning from state Initial to AcquiredPID\nDTServiceHubClient failed to bless service hub";
    #[test]
    fn requires_exact_stalled_launch_and_untraced_host() {
        let tmp = tempfile::tempdir().unwrap();
        let log = tmp.path().join("Session-BradOSTests-1.log");
        let pid = || stopped(tmp.path(), "SIM", 42);
        assert_eq!(pid(), None);
        fs::write(&log, LOG).unwrap();
        assert_eq!(pid(), Some(567));
        for key in [
            "SIM",
            "42:",
            "wait_for_debugger",
            "bless service",
            "AcquiredPID",
            "brad-os",
            "567",
        ] {
            fs::write(&log, LOG.replace(key, "other")).unwrap();
            assert_eq!(pid(), None);
        }
        fs::write(&log,format!("{LOG}\nXCTHTestOperationStateMachine: Transitioning from state AcquiredPID to Running")).unwrap();
        assert_eq!(pid(), None);
        fs::write(&log, LOG).unwrap();
        fs::write(tmp.path().join("Session-BradOSTests-2.log"), LOG).unwrap();
        assert_eq!(pid(), None);
        let valid = |s| host_matches("/sim/Brad OS.app", s);
        assert!(valid("Ts 4004 /sim/Brad OS.app/Brad OS"));
        for s in [
            "Ts 4804 /sim/Brad OS.app/Brad OS",
            "Ss 4004 /sim/Brad OS.app/Brad OS",
            "Ts 4004 /other/Brad OS.app/Brad OS",
            "T",
            "",
        ] {
            assert!(!valid(s));
        }
    }
    #[test]
    fn checks_machine_readable_result_and_destination() {
        let good = serde_json::json!({"result":"Passed","totalTestCount":63,"passedTests":63,"failedTests":0,"skippedTests":0,"devicesAndConfigurations":[{"device":{"deviceId":"SIM"}}]});
        assert!(passes(&good, "SIM"));
        assert!(!passes(&good, "different"));
        for (k, v) in [
            ("result", "\"Failed\""),
            ("totalTestCount", "0"),
            ("passedTests", "60"),
            ("failedTests", "1"),
            ("skippedTests", "3"),
            ("devicesAndConfigurations", "[]"),
        ] {
            let mut bad = good.clone();
            bad[k] = serde_json::from_str(v).unwrap();
            assert!(!passes(&bad, "SIM"));
        }
    }
    #[test]
    fn resume_only_uses_current_container_and_stopped_pid() {
        for valid in [true, false] {
            let mut fired = false;
            let result = resume_with("SIM", 42, |cmd, args| {
                Some(match cmd {
                    "/usr/bin/xcrun" => {
                        assert_eq!(args[2], "SIM");
                        "/sim/Brad OS.app".into()
                    }
                    "/bin/ps" => {
                        assert_eq!(args[1], "42");
                        if valid {
                            "Ts 4004 /sim/Brad OS.app/Brad OS".into()
                        } else {
                            "Ts 4004 /other".into()
                        }
                    }
                    "/bin/kill" => {
                        assert_eq!(args, ["-CONT", "42"]);
                        fired = true;
                        String::new()
                    }
                    _ => panic!(),
                })
            });
            assert_eq!(fired, valid);
            assert_eq!(result.is_some(), valid);
        }
        let mut child = Command::new("true").spawn().unwrap();
        assert!(wait(&mut child, Path::new("/missing"), "test", 10)
            .unwrap()
            .success());
    }

    #[test]
    fn bounds_wait_and_never_repeats_recovery() {
        let mut probe = Probe::default();
        assert!(!probe.at(4, Some(2)));
        assert!(!probe.at(14, Some(3)));
        assert!(!probe.at(23, Some(3)));
        assert!(!probe.at(24, None));
        assert!(!probe.at(26, Some(3)));
        assert!(probe.at(36, Some(3)));
        assert!(!probe.at(46, Some(3)));
        assert!(!probe.at(47, Some(4)));
        let mut child = Command::new("sleep").arg("30").spawn().unwrap();
        assert!(wait(&mut child, Path::new("/missing"), "test", 0).is_err());
        assert!(child.try_wait().unwrap().is_some());
    }
}
