//! Diagnostics only. Serialize fixed labels and durations, never command
//! arguments, paths, assertion text, fixture values, or underlying errors.
use super::*;
use std::sync::Mutex;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Stage {
    Queue,
    Clone,
    Boot,
    Guest,
    Teardown,
    Inputs,
    BackendCompile,
    BackendReady,
    BackendRecheck,
    Fixture,
    Core,
    Simulator,
    AppBuild,
    WatchReady,
    Install,
    PhoneUi,
    WatchUi,
    WatchVerification,
    Hosted,
    Evidence,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Failure {
    Operation,
    Compile,
    Lint,
    Navigation,
    Accessibility,
    TextEntry,
    Assertion,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
struct Fingerprint {
    stage: Stage,
    kind: Failure,
}

#[derive(Serialize)]
struct Sample {
    stage: Stage,
    elapsed_ms: u128,
    passed: bool,
}

#[derive(Default, Serialize)]
struct Report {
    stages: Vec<Sample>,
    first_failure: Option<Fingerprint>,
}

#[derive(Default)]
pub(super) struct Trace(Mutex<Report>);

impl Trace {
    pub(super) fn run<T>(
        &self,
        stage: Stage,
        operation: impl FnOnce() -> io::Result<T>,
    ) -> io::Result<T> {
        self.measure(stage, None, operation)
    }

    pub(super) fn with_log<T>(
        &self,
        stage: Stage,
        log: &str,
        operation: impl FnOnce() -> io::Result<T>,
    ) -> io::Result<T> {
        self.measure(stage, Some(log), operation)
    }

    fn measure<T>(
        &self,
        stage: Stage,
        log: Option<&str>,
        operation: impl FnOnce() -> io::Result<T>,
    ) -> io::Result<T> {
        let start = Instant::now();
        let result = operation();
        let failure = result.as_ref().err().map(|_| {
            log.and_then(|path| failure_log(path, stage))
                .unwrap_or(Failure::Operation)
        });
        let mut report = self.0.lock().unwrap_or_else(|e| e.into_inner());
        report.stages.push(Sample {
            stage,
            elapsed_ms: start.elapsed().as_millis(),
            passed: result.is_ok(),
        });
        if let Some(kind) = failure {
            report
                .first_failure
                .get_or_insert(Fingerprint { stage, kind });
        }
        result
    }

    pub(super) fn json(&self) -> String {
        let report = self.0.lock().unwrap_or_else(|e| e.into_inner());
        serde_json::to_string(&*report).expect("serialize stage diagnostics")
    }
}

fn failure_log(path: &str, stage: Stage) -> Option<Failure> {
    use std::io::{Seek, SeekFrom};

    let mut file = File::open(path).ok()?;
    let offset = file.metadata().ok()?.len().saturating_sub(128 * 1024);
    file.seek(SeekFrom::Start(offset)).ok()?;
    let mut bytes = Vec::new();
    file.take(128 * 1024).read_to_end(&mut bytes).ok()?;
    classify(&String::from_utf8_lossy(&bytes), stage)
}

fn classify(log: &str, stage: Stage) -> Option<Failure> {
    log.lines().find_map(|line| {
        let error = line.contains(": error:") || line.starts_with("error:");
        if stage == Stage::AppBuild && error && line.contains(" Violation:") {
            Some(Failure::Lint)
        } else if error && line.contains("FACTORY_QA/navigation") {
            Some(Failure::Navigation)
        } else if error && line.contains("FACTORY_QA/accessibility") {
            Some(Failure::Accessibility)
        } else if error && line.contains("FACTORY_QA/text_entry") {
            Some(Failure::TextEntry)
        } else if error && line.contains("XCTAssert") {
            Some(Failure::Assertion)
        } else if line.contains(".swift:") && error && !line.contains(" : ") {
            Some(Failure::Compile)
        } else {
            None
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn records_the_first_failed_stage_without_retaining_private_output() {
        let trace = Trace::default();
        trace.run(Stage::Clone, || Ok(())).unwrap();
        trace
            .with_log(Stage::Boot, "/does-not-exist", || {
                Err::<(), _>(Error::other("private"))
            })
            .unwrap_err();
        trace
            .run(Stage::Teardown, || Err::<(), _>(Error::other("private")))
            .unwrap_err();
        let json = trace.json();
        assert!(!json.contains("private"));
        let value: serde_json::Value = serde_json::from_str(&json).unwrap();
        assert_eq!(
            value["first_failure"],
            serde_json::json!({"stage":"boot","kind":"operation"})
        );
        assert_eq!(value["stages"][0]["passed"], true);
        assert_eq!(value["stages"][2]["passed"], false);
        assert!(value["stages"][1]["elapsed_ms"].is_u64());
    }

    #[test]
    fn only_allowlisted_failure_codes_escape_logs() {
        let log = tempfile::NamedTempFile::new().unwrap();
        for (stage, message, kind) in [
            (Stage::AppBuild, "a.swift:8: error: Line Length Violation: private", "lint"),
            (Stage::PhoneUi, "Journey.swift:3:22: error: compile private", "compile"),
            (Stage::PhoneUi, "Journey.swift:4: error: -[test] : XCTAssertTrue failed - FACTORY_QA/navigation private", "navigation"),
            (Stage::PhoneUi, "error: FACTORY_QA/accessibility private", "accessibility"),
            (Stage::PhoneUi, "error: FACTORY_QA/text_entry private", "text_entry"),
            (Stage::Hosted, "Journey.swift:4: error: -[test] : XCTAssertEqual failed - private", "assertion"),
            (Stage::Hosted, "XCTAssert secret indiscriminate log", "operation"),
        ] {
            fs::write(log.path(), message).unwrap();
            let trace = Trace::default();
            trace.with_log(stage, log.path().to_str().unwrap(), || Err::<(), _>(Error::other("private"))).unwrap_err();
            let json = trace.json();
            assert!(!json.contains("private"));
            let parsed: serde_json::Value = serde_json::from_str(&json).unwrap();
            assert_eq!(parsed["first_failure"]["kind"], kind);
        }
    }
}
