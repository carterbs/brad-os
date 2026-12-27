use super::*;
use regex::Regex;

pub(super) const SERVICES: &str = "\
Offline guest. Activate the prelaunched com.bradcarter.brad-os. On relaunch set
BRAD_OS_API_URL=http://127.0.0.1:18221/api/dev
BRAD_OS_OTEL_BASE_URL=http://127.0.0.1:18224
BRAD_OS_SKIP_SYSTEM_PROMPTS=1
FIRESTORE_EMULATOR_HOST=127.0.0.1:18223 project=demo-brad-factory
Firestore REST http://127.0.0.1:18223/v1/projects/demo-brad-factory/databases/(default)/documents
The guest starts empty unless you declare a factory-vm Fixture. Use synthetic dev API or dev_ collections.
Check the write AND the app's GET response before relying on UI state. Relaunch after seeding if needed.";

// Literal mistakes only. Dynamic expressions and deliberate offline/error
// probes belong to the journey. This lint never constitutes test evidence.
pub(super) fn check(swift: &[u8]) -> io::Result<()> {
    require(
        (1..=MAX_TEST).contains(&swift.len()),
        "empty or oversize journey",
    )?;
    let text = std::str::from_utf8(swift).map_err(Error::other)?;
    fixture::read(text)?;
    let settings = Regex::new(r#""(BRAD_OS_API_URL|BRAD_OS_OTEL_BASE_URL|BRAD_OS_SKIP_SYSTEM_PROMPTS|FIRESTORE_EMULATOR_HOST)"\s*(?:\]\s*=|:)\s*"([^"\\]*)""#).unwrap();
    let endpoint = Regex::new(r#""(https?://(?:localhost|127\.0\.0\.1):[0-9]+)(/api/dev\b|/v1/projects/([\w.-]+)(?:/|"))"#).unwrap();
    let mut problems = Vec::new();
    for (i, line) in text.lines().enumerate() {
        if line.trim_start().starts_with("//") {
            continue;
        }
        for setting in settings.captures_iter(line) {
            let key = &setting[1];
            let expected = match key {
                "BRAD_OS_API_URL" => "http://127.0.0.1:18221/api/dev",
                "BRAD_OS_OTEL_BASE_URL" => "http://127.0.0.1:18224",
                "BRAD_OS_SKIP_SYSTEM_PROMPTS" => "1",
                _ => "127.0.0.1:18223",
            };
            if &setting[2] != expected {
                problems.push(format!("line {} set {key}={expected}", i + 1));
            }
        }
        for url in endpoint.captures_iter(line) {
            if let Some(project) = url.get(3) {
                if &url[1] != "http://127.0.0.1:18223" || project.as_str() != "demo-brad-factory" {
                    problems.push(format!(
                        "line {} use Firestore at 127.0.0.1:18223 project demo-brad-factory",
                        i + 1
                    ));
                }
            } else if &url[1] != "http://127.0.0.1:18221" {
                problems.push(format!("line {} use http://127.0.0.1:18221/api/dev", i + 1));
            }
        }
    }
    if !problems.is_empty() {
        return Err(Error::other(format!(
            "Journey.swift fixture settings\n{}",
            problems.join("\n")
        )));
    }
    Ok(())
}

pub(super) fn failure(log: &str) -> Error {
    let first = log.lines().next().unwrap_or("");
    // Guest output is untrusted. Point to the actual failure without copying
    // arbitrary app output, payloads or terminal escapes into agent prompts.
    let diagnostic = log.lines().enumerate().skip(1).find(|(_, line)| {
        line.contains(": error:") || line.starts_with("error:") || line.contains(" error TS")
    });
    let mut location = "journey.log".to_string();
    let detail = if let Some((i, line)) = diagnostic {
        location.push_str(&format!(" line {}", i + 1));
        if let Some(number) = line
            .split_once("Journey.swift:")
            .and_then(|(_, tail)| tail.split(':').next())
            .and_then(|n| n.parse::<u32>().ok())
        {
            location.push_str(&format!(" (Journey.swift line {number})"));
        }
        line
    } else {
        ""
    };
    let hint = if first.contains("BradOSCore") {
        "inspect core.log for the failing Swift test or build diagnostic"
    } else if first.contains("prepare offline") {
        "check staged dependency pins against the offline kit"
    } else if first.contains("guest service health check failed")
        || first.contains("guest services stopped before installation")
    {
        "check the loopback services after simulator boot. The app was never installed"
    } else if first.contains("start synthetic") {
        "inspect synthetic service startup and TypeScript diagnostics before changing the XCTest"
    } else if first.contains("fixture") || first.contains("seed rejected") {
        "check the staged repository schema and synthetic API readback before navigating"
    } else if first.contains("WatchConnectivity") || first.contains("simulator pair") {
        "check the assigned pair, companion registration and reachability before UI tests"
    } else if first.contains("build app") {
        "inspect the first build or lint error before changing the XCTest"
    } else if first.contains("BradOSTests") {
        "inspect the separate hosted suite and failing test count"
    } else if detail.contains("NSURLErrorDomain Code=-1004") {
        "connection refused. Compare the fixture host, port and project with services.txt"
    } else if detail.contains("Timed out waiting") || detail.contains("No matches found") {
        "compare the failed selector with the current screen and accessibility hierarchy before retrying"
    } else if first.contains("UI tests") {
        "inspect XCTest errors and screenshots, verify fixture GET responses and current navigation before tapping"
    } else if first == "journey result Ok(())" {
        "verify .keepAlways screenshot attachments and any required core.log"
    } else {
        "inspect the guest failure and retained screenshots"
    };
    Error::other(format!(
        "QA failed. See {location} and services.txt. {hint}"
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preflight_needs_no_checkout_lease_or_vm() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("Journey.swift");
        let call = || client(vec!["--preflight".into(), path.to_str().unwrap().into()]);
        fs::write(
            &path,
            include_bytes!("../../../tests/fixtures/KeychainJourney.swift"),
        )
        .unwrap();
        call().unwrap();
        fs::write(&path, "").unwrap();
        assert!(call().is_err());
        fs::write(&path, [0xff]).unwrap();
        assert!(call().is_err());
        fs::write(&path, vec![b'x'; MAX_TEST + 1]).unwrap();
        assert!(call().is_err());
        for (input, fix) in [
            (
                r#"let url = "http://127.0.0.1:8080/v1/projects/demo-jev-eval/databases/(default)/documents""#,
                "18223",
            ),
            (
                r#"let url = "http://127.0.0.1:18223/v1/projects/demo-other/databases/(default)/documents""#,
                "demo-brad-factory",
            ),
            (
                r#"let url = "http://localhost:8080/api/dev/health""#,
                "18221",
            ),
            (
                r#"app.launchEnvironment["BRAD_OS_OTEL_BASE_URL"] = "http://127.0.0.1:8214""#,
                "18224",
            ),
            (r#""BRAD_OS_SKIP_SYSTEM_PROMPTS" : "true""#, "1"),
            (
                r#"app.launchEnvironment["BRAD_OS_API_URL"]="https://example.org""#,
                "/api/dev",
            ),
            (r#""FIRESTORE_EMULATOR_HOST": "localhost:8080""#, "18223"),
        ] {
            fs::write(&path, format!("import XCTest\n{input}")).unwrap();
            let message = call().unwrap_err().to_string();
            assert!(
                message.contains("line 2") && message.contains(fix),
                "{message}"
            );
        }
        for valid in [
            r#"let path = "http://127.0.0.1:18223/v1/projects/demo-brad-factory/databases/(default)/documents/dev_widgets""#,
            r#"// "BRAD_OS_SKIP_SYSTEM_PROMPTS": "0""#,
            r#""BRAD_OS_API_URL": apiBase.absoluteString"#,
            r#"let path = "http://127.0.0.1:18221/api/dev/health""#,
            r#"let path = "http://127.0.0.1:9999/not-a-guest-service""#,
            r#""BRAD_OS_API_URL": "http://127.0.0.1:\(port)/api/dev""#,
        ] {
            check(valid.as_bytes()).unwrap();
        }
    }

    #[test]
    fn failure_hints_distinguish_guest_stages() {
        let message = failure("UI tests: exit status: 65\nbuild\nJourney.swift:174: error: NSURLErrorDomain Code=-1004 private-data").to_string();
        assert!(
            message.contains("journey.log line 3 (Journey.swift line 174)")
                && message.contains("connection refused")
                && !message.contains("private-data")
        );
        assert!(
            failure("UI tests: exit status: 65\nerror: Timed out waiting for widget")
                .to_string()
                .contains("selector")
        );
        for (log, hint) in [
            ("BradOSCore tests failed", "core.log"),
            ("start synthetic services: timeout", "synthetic"),
            ("guest services stopped before installation", "loopback"),
            (
                "guest service health check failed before installation",
                "never installed",
            ),
            ("prepare offline inputs", "pins"),
            ("workout GET incompatible with fixture", "schema"),
            ("WatchConnectivity unavailable", "reachability"),
            ("build app: 65", "build"),
            ("BradOSTests command failed", "hosted"),
            ("UI tests: exit status: 65", "XCTest"),
            ("journey result Ok(())", "attachment"),
            ("unknown", "journey.log"),
        ] {
            let message = failure(log).to_string();
            assert!(message.contains(hint), "{message}");
        }
    }
}
