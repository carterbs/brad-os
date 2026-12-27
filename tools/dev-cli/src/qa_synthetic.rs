use serde_json::Value;
use std::error::Error;
use std::fmt::{self, Display, Formatter};
use std::fs;
use std::io::{self, Read, Write};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const APP_BUNDLE_ID: &str = "com.bradcarter.brad-os";
const SETTING: &str = "BRAD_OS_SYNTHETIC_QA=YES";
#[cfg(test)]
const SYNTHETIC_UDID: &str = "A1B2C3D4-E5F6-4789-ABCD-0123456789AB";
const IOS_PROJECT_RELATIVE: &str = "ios/BradOS";
const APP_RELATIVE_PATH: &str = "Build/Products/Debug-iphonesimulator/Brad OS.app";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommandOutput {
    pub status: i32,
    pub stdout: String,
    pub stderr: String,
}

pub trait CommandRunner: Send + Sync {
    fn exists(&self, command: &str) -> bool;

    fn run(
        &self,
        command: &str,
        args: &[String],
        cwd: Option<&Path>,
        env: &[(&str, &str)],
    ) -> io::Result<CommandOutput>;
}

#[derive(Debug, Default)]
pub struct SystemCommandRunner;

impl CommandRunner for SystemCommandRunner {
    fn exists(&self, command: &str) -> bool {
        Command::new("which")
            .arg(command)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok_and(|status| status.success())
    }

    fn run(
        &self,
        command: &str,
        args: &[String],
        cwd: Option<&Path>,
        env: &[(&str, &str)],
    ) -> io::Result<CommandOutput> {
        let mut process = Command::new(command);
        process.args(args);
        if let Some(directory) = cwd {
            process.current_dir(directory);
        }
        process.envs(env.iter().copied());
        let output = process.output()?;
        Ok(CommandOutput {
            status: output.status.code().unwrap_or(1),
            stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
        })
    }
}

#[derive(Debug)]
pub struct SyntheticError(String);

impl Display for SyntheticError {
    fn fmt(&self, formatter: &mut Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl Error for SyntheticError {}

impl From<io::Error> for SyntheticError {
    fn from(error: io::Error) -> Self {
        Self(error.to_string())
    }
}

#[cfg(test)]
mod error_tests {
    use super::SyntheticError;

    #[test]
    fn io_errors_are_rendered_as_a_concise_message() {
        let error = SyntheticError::from(std::io::Error::other("fixture failure"));
        assert_eq!(error.to_string(), "fixture failure");
    }
}

struct DeviceCleanup<'a> {
    runner: &'a dyn CommandRunner,
    artifact_dir: PathBuf,
    udid: String,
    armed: bool,
}

impl DeviceCleanup<'_> {
    fn cleanup(&mut self) {
        if !self.armed {
            return;
        }
        self.armed = false;
        let _ = run_command(
            self.runner,
            "xcrun",
            strings(&["simctl", "shutdown", &self.udid]),
            None,
            &[],
            &self.artifact_dir,
            "cleanup-shutdown",
        );
        let _ = run_command(
            self.runner,
            "xcrun",
            strings(&["simctl", "delete", &self.udid]),
            None,
            &[],
            &self.artifact_dir,
            "cleanup-delete",
        );
    }
}

impl Drop for DeviceCleanup<'_> {
    fn drop(&mut self) {
        self.cleanup();
    }
}

pub struct SyntheticSession<'a> {
    pub udid: String,
    pub artifact_dir: PathBuf,
    cleanup: Option<DeviceCleanup<'a>>,
    fixture_server: Option<FixtureServer>,
}

impl SyntheticSession<'_> {
    pub fn cleanup(&mut self) {
        self.fixture_server.take();
        if let Some(mut cleanup) = self.cleanup.take() {
            cleanup.cleanup();
        }
    }
}

impl Drop for SyntheticSession<'_> {
    fn drop(&mut self) {
        self.cleanup();
    }
}

struct FixtureServer {
    base_url: String,
    shutdown: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl FixtureServer {
    fn start() -> io::Result<Self> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
        listener.set_nonblocking(true)?;
        let address = listener.local_addr()?;
        let shutdown = Arc::new(AtomicBool::new(false));
        let thread_shutdown = Arc::clone(&shutdown);
        let server_thread = thread::Builder::new()
            .name("brad-os-synthetic-fixtures".to_string())
            .spawn(move || {
                while !thread_shutdown.load(Ordering::Relaxed) {
                    match listener.accept() {
                        Ok((stream, _)) => serve_connection(stream),
                        Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                            thread::sleep(Duration::from_millis(20));
                        }
                        Err(_) => break,
                    }
                }
            })?;

        Ok(Self {
            base_url: format!("http://{address}/api/dev"),
            shutdown,
            thread: Some(server_thread),
        })
    }
}

impl Drop for FixtureServer {
    fn drop(&mut self) {
        self.shutdown.store(true, Ordering::Relaxed);
        if let Some(server_thread) = self.thread.take() {
            let _ = server_thread.join();
        }
    }
}

fn serve_connection(mut stream: TcpStream) {
    let request = read_http_headers(&mut stream).unwrap_or_default();
    if request.is_empty() {
        return;
    }
    let request_line = String::from_utf8_lossy(&request);
    let mut parts = request_line
        .lines()
        .next()
        .unwrap_or_default()
        .split_whitespace();
    let method = parts.next().unwrap_or_default();
    let path = parts.next().unwrap_or_default();
    let (status, body) = fixture_response(method, path);
    let reason = if status == 200 { "OK" } else { "Not Found" };
    let response = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        body.len(),
        body
    );
    let _ = stream.write_all(response.as_bytes());
}

fn read_http_headers(reader: &mut impl Read) -> io::Result<Vec<u8>> {
    let mut request = Vec::new();
    let mut chunk = [0_u8; 1024];
    while request.len() < 8192 {
        let limit = (8192 - request.len()).min(chunk.len());
        let read = reader.read(&mut chunk[..limit])?;
        if read == 0 {
            break;
        }
        request.extend_from_slice(&chunk[..read]);
        if request.windows(4).any(|window| window == b"\r\n\r\n") {
            break;
        }
    }
    Ok(request)
}

fn fixture_response(method: &str, request_path: &str) -> (u16, String) {
    if method != "GET" {
        return (200, envelope("{\"ok\":true}"));
    }

    let path = request_path
        .split('?')
        .next()
        .unwrap_or_default()
        .strip_prefix("/api/dev")
        .unwrap_or(request_path);
    let data = match path {
        "/workouts/today" | "/workouts/synthetic-workout" => WORKOUT_JSON,
        "/mealplans/latest" | "/mealplans/synthetic-meal-session" => MEAL_PLAN_JSON,
        "/health-sync/hrv" => HRV_JSON,
        "/health-sync/rhr" => RHR_JSON,
        "/health-sync/sleep" => SLEEP_JSON,
        "/health-sync/weight" => "[]",
        "/stretch-sessions/latest" | "/meditation-sessions/latest" => "null",
        _ if path.starts_with("/calendar/") => CALENDAR_JSON,
        _ if path.starts_with("/workouts/") => WORKOUT_JSON,
        _ => "null",
    };
    (200, envelope(data))
}

fn envelope(data: &str) -> String {
    format!("{{\"success\":true,\"data\":{data}}}")
}

const WORKOUT_JSON: &str = r#"{"id":"synthetic-workout-1","mesocycle_id":"synthetic-meso-1","plan_day_id":"synthetic-day-1","week_number":2,"scheduled_date":"2026-12-19T12:00:00Z","status":"in_progress","started_at":"2026-12-19T12:00:00Z","completed_at":null,"plan_day_name":"Synthetic Upper","exercises":[{"exercise_id":"synthetic-bench","exercise_name":"Bench Press","total_sets":3,"completed_sets":2,"rest_seconds":90,"warmup_sets":[],"sets":[{"id":"synthetic-set-1","workout_id":"synthetic-workout-1","exercise_id":"synthetic-bench","set_number":1,"target_reps":10,"target_weight":135,"actual_reps":10,"actual_weight":135,"status":"completed"},{"id":"synthetic-set-2","workout_id":"synthetic-workout-1","exercise_id":"synthetic-bench","set_number":2,"target_reps":10,"target_weight":135,"actual_reps":8,"actual_weight":135,"status":"completed"},{"id":"synthetic-set-3","workout_id":"synthetic-workout-1","exercise_id":"synthetic-bench","set_number":3,"target_reps":10,"target_weight":135,"actual_reps":null,"actual_weight":null,"status":"pending"}]}],"sets":null}"#;

const MEAL_PLAN_JSON: &str = r#"{"id":"synthetic-meal-session","plan":[{"day_index":0,"meal_track":"family","meal_type":"breakfast","meal_id":"synthetic-breakfast","meal_name":"Scrambled Eggs"},{"day_index":0,"meal_track":"family","meal_type":"lunch","meal_id":"synthetic-lunch","meal_name":"Chicken Caesar Salad"},{"day_index":0,"meal_track":"family","meal_type":"dinner","meal_id":"synthetic-dinner-new","meal_name":"Lentil Tomato Pasta"},{"day_index":1,"meal_track":"family","meal_type":"breakfast","meal_id":"synthetic-breakfast","meal_name":"Scrambled Eggs"},{"day_index":1,"meal_track":"family","meal_type":"lunch","meal_id":"synthetic-lunch","meal_name":"Chicken Caesar Salad"},{"day_index":1,"meal_track":"family","meal_type":"dinner","meal_id":"synthetic-dinner-new","meal_name":"Lentil Tomato Pasta"},{"day_index":2,"meal_track":"family","meal_type":"breakfast","meal_id":"synthetic-breakfast","meal_name":"Scrambled Eggs"},{"day_index":2,"meal_track":"family","meal_type":"lunch","meal_id":"synthetic-lunch","meal_name":"Chicken Caesar Salad"},{"day_index":2,"meal_track":"family","meal_type":"dinner","meal_id":"synthetic-dinner-new","meal_name":"Lentil Tomato Pasta"},{"day_index":3,"meal_track":"family","meal_type":"breakfast","meal_id":"synthetic-breakfast","meal_name":"Scrambled Eggs"},{"day_index":3,"meal_track":"family","meal_type":"lunch","meal_id":"synthetic-lunch","meal_name":"Chicken Caesar Salad"},{"day_index":3,"meal_track":"family","meal_type":"dinner","meal_id":"synthetic-dinner-new","meal_name":"Lentil Tomato Pasta"},{"day_index":4,"meal_track":"family","meal_type":"breakfast","meal_id":"synthetic-breakfast","meal_name":"Scrambled Eggs"},{"day_index":4,"meal_track":"family","meal_type":"lunch","meal_id":"synthetic-lunch","meal_name":"Chicken Caesar Salad"},{"day_index":4,"meal_track":"family","meal_type":"dinner","meal_id":"synthetic-dinner-new","meal_name":"Lentil Tomato Pasta"},{"day_index":5,"meal_track":"family","meal_type":"breakfast","meal_id":"synthetic-breakfast","meal_name":"Scrambled Eggs"},{"day_index":5,"meal_track":"family","meal_type":"lunch","meal_id":"synthetic-lunch","meal_name":"Chicken Caesar Salad"},{"day_index":5,"meal_track":"family","meal_type":"dinner","meal_id":"synthetic-dinner-new","meal_name":"Lentil Tomato Pasta"},{"day_index":6,"meal_track":"family","meal_type":"breakfast","meal_id":"synthetic-breakfast","meal_name":"Scrambled Eggs"},{"day_index":6,"meal_track":"family","meal_type":"lunch","meal_id":"synthetic-lunch","meal_name":"Chicken Caesar Salad"},{"day_index":6,"meal_track":"family","meal_type":"dinner","meal_id":"synthetic-dinner-new","meal_name":"Lentil Tomato Pasta"}],"meals_snapshot":[{"id":"synthetic-breakfast","name":"Scrambled Eggs","meal_type":"breakfast","audience":"family","effort":2,"has_red_meat":false,"prep_ahead":false,"url":null,"last_planned":null,"created_at":"2026-12-19T12:00:00Z","updated_at":"2026-12-19T12:00:00Z"},{"id":"synthetic-lunch","name":"Chicken Caesar Salad","meal_type":"lunch","audience":"family","effort":3,"has_red_meat":false,"prep_ahead":false,"url":null,"last_planned":null,"created_at":"2026-12-19T12:00:00Z","updated_at":"2026-12-19T12:00:00Z"},{"id":"synthetic-dinner-old","name":"Chickpea Curry","meal_type":"dinner","audience":"family","effort":3,"has_red_meat":false,"prep_ahead":true,"url":null,"last_planned":null,"created_at":"2026-12-19T12:00:00Z","updated_at":"2026-12-19T12:00:00Z"},{"id":"synthetic-dinner-new","name":"Lentil Tomato Pasta","meal_type":"dinner","audience":"family","effort":2,"has_red_meat":false,"prep_ahead":true,"url":null,"last_planned":null,"created_at":"2026-12-19T12:00:00Z","updated_at":"2026-12-19T12:00:00Z"}],"history":[{"role":"user","content":"Swap dinner for a make-ahead vegetarian meal.","operations":null},{"role":"assistant","content":"Swapped Chickpea Curry for Lentil Tomato Pasta.","operations":[{"day_index":0,"meal_track":"family","meal_type":"dinner","new_meal_id":"synthetic-dinner-new"}]}],"is_finalized":true,"created_at":"2026-12-19T12:00:00Z","updated_at":"2026-12-19T12:00:00Z"}"#;

const HRV_JSON: &str = r#"[{"id":"synthetic-hrv-1","date":"2026-12-18","avgMs":42}]"#;
const RHR_JSON: &str = r#"[{"id":"synthetic-rhr-1","date":"2026-12-18","avgBpm":61}]"#;
const SLEEP_JSON: &str = r#"[{"id":"synthetic-sleep-1","date":"2026-12-18","totalSleepMinutes":406,"coreMinutes":230,"deepMinutes":76,"remMinutes":100,"awakeMinutes":32,"sleepEfficiency":92.7}]"#;
const CALENDAR_JSON: &str = r#"{"startDate":"2026-12-01","endDate":"2026-12-31","days":{}}"#;

fn strings(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| (*value).to_string()).collect()
}

fn unique_artifact_dir(root: &Path) -> Result<PathBuf, SyntheticError> {
    fs::create_dir_all(root)?;
    for suffix in 0..1000_u32 {
        let timestamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|error| SyntheticError(format!("System clock is before UNIX epoch: {error}")))?
            .as_nanos();
        let name = format!("run-{}-{timestamp}-{suffix}", std::process::id());
        let path = root.join(name);
        match fs::create_dir(&path) {
            Ok(()) => {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    fs::set_permissions(&path, fs::Permissions::from_mode(0o700))?;
                }
                return Ok(path);
            }
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error.into()),
        }
    }
    Err(SyntheticError(
        "Unable to allocate a unique synthetic QA artifact directory".to_string(),
    ))
}

fn run_command(
    runner: &dyn CommandRunner,
    command: &str,
    args: Vec<String>,
    cwd: Option<&Path>,
    env: &[(&str, &str)],
    artifact_dir: &Path,
    log_name: &str,
) -> Result<CommandOutput, SyntheticError> {
    let output = runner
        .run(command, &args, cwd, env)
        .map_err(|error| SyntheticError(format!("Could not run {command}: {error}")))?;
    let mut log = format!("$ {command} {}\n", args.join(" "));
    log.push_str(&output.stdout);
    log.push_str(&output.stderr);
    fs::write(artifact_dir.join(format!("{log_name}.log")), log)?;
    Ok(output)
}

fn run_checked(
    runner: &dyn CommandRunner,
    command: &str,
    args: Vec<String>,
    cwd: Option<&Path>,
    env: &[(&str, &str)],
    artifact_dir: &Path,
    log_name: &str,
) -> Result<CommandOutput, SyntheticError> {
    let output = run_command(
        runner,
        command,
        args.clone(),
        cwd,
        env,
        artifact_dir,
        log_name,
    )?;
    if output.status != 0 {
        return Err(SyntheticError(format!(
            "{command} {} failed with exit code {}. See {}",
            args.join(" "),
            output.status,
            artifact_dir.join(format!("{log_name}.log")).display()
        )));
    }
    Ok(output)
}

fn create_private_project(
    runner: &dyn CommandRunner,
    repository_root: &Path,
    artifact_dir: &Path,
) -> Result<PathBuf, SyntheticError> {
    let source = repository_root.join(IOS_PROJECT_RELATIVE);
    if !source.join("project.yml").is_file() {
        return Err(SyntheticError(format!(
            "Missing {}",
            source.join("project.yml").display()
        )));
    }
    let staged_ios = artifact_dir.join("staging/ios");
    fs::create_dir_all(&staged_ios)?;
    let staged_project = staged_ios.join("BradOS");
    let copy_args = vec![
        "-a".to_string(),
        "--exclude=BradOS/GoogleService-Info.plist".to_string(),
        format!("{}/", source.display()),
        format!("{}/", staged_project.display()),
    ];
    run_checked(
        runner,
        "rsync",
        copy_args,
        Some(repository_root),
        &[],
        artifact_dir,
        "stage-copy",
    )?;

    let app_resources = staged_project.join("BradOS");
    fs::create_dir_all(&app_resources)?;
    fs::write(
        app_resources.join("GoogleService-Info.plist"),
        inert_firebase_plist(),
    )?;
    Ok(staged_project)
}

fn inert_firebase_plist() -> &'static str {
    r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>API_KEY</key><string>synthetic-qa-inert</string>
<key>GCM_SENDER_ID</key><string>0</string>
<key>GOOGLE_APP_ID</key><string>1:0:ios:synthetic-qa-inert</string>
<key>PROJECT_ID</key><string>synthetic-qa-inert</string>
<key>BUNDLE_ID</key><string>com.bradcarter.brad-os</string>
<key>IS_ANALYTICS_ENABLED</key><false/>
<key>IS_APPINVITE_ENABLED</key><false/>
<key>IS_GCM_ENABLED</key><false/>
<key>IS_SIGNIN_ENABLED</key><false/>
</dict></plist>
"#
}

fn latest_runtime(json: &str) -> Result<String, SyntheticError> {
    let root: Value = serde_json::from_str(json)
        .map_err(|error| SyntheticError(format!("Could not parse simulator runtimes: {error}")))?;
    let runtimes = root
        .get("runtimes")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            SyntheticError("Simulator runtime list has no runtimes array".to_string())
        })?;
    let mut candidates: Vec<(Vec<u32>, String)> = runtimes
        .iter()
        .filter(|runtime| runtime.get("isAvailable").and_then(Value::as_bool) == Some(true))
        .filter(|runtime| {
            runtime.get("platform").and_then(Value::as_str) == Some("iOS")
                || runtime
                    .get("identifier")
                    .and_then(Value::as_str)
                    .is_some_and(|identifier| identifier.contains("SimRuntime.iOS"))
        })
        .filter_map(|runtime| {
            let identifier = runtime.get("identifier")?.as_str()?.to_string();
            let version = runtime
                .get("version")
                .and_then(Value::as_str)
                .map(version_parts)
                .unwrap_or_else(|| version_parts(&identifier));
            Some((version, identifier))
        })
        .collect();
    candidates.sort_by(|left, right| right.0.cmp(&left.0));
    candidates
        .into_iter()
        .next()
        .map(|candidate| candidate.1)
        .ok_or_else(|| SyntheticError("No available iOS Simulator runtime was found".to_string()))
}

fn version_parts(value: &str) -> Vec<u32> {
    value
        .split(|character: char| !character.is_ascii_digit())
        .filter(|part| !part.is_empty())
        .filter_map(|part| part.parse().ok())
        .collect()
}

fn available_iphone_type(json: &str) -> Result<String, SyntheticError> {
    let root: Value = serde_json::from_str(json).map_err(|error| {
        SyntheticError(format!("Could not parse simulator device types: {error}"))
    })?;
    let types = root
        .get("devicetypes")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            SyntheticError("Simulator device type list has no devicetypes array".to_string())
        })?;
    let mut candidates: Vec<(Vec<u32>, bool, String)> = types
        .iter()
        .filter_map(|device| {
            let name = device.get("name")?.as_str()?;
            if !name.starts_with("iPhone") {
                return None;
            }
            let identifier = device.get("identifier")?.as_str()?.to_string();
            Some((version_parts(name), name.contains("Pro"), identifier))
        })
        .collect();
    candidates.sort_by(|left, right| right.0.cmp(&left.0).then_with(|| right.1.cmp(&left.1)));
    candidates
        .into_iter()
        .next()
        .map(|candidate| candidate.2)
        .ok_or_else(|| SyntheticError("No iPhone Simulator device type was found".to_string()))
}

fn valid_udid(value: &str) -> bool {
    let groups: Vec<&str> = value.split('-').collect();
    groups.len() == 5
        && [8, 4, 4, 4, 12]
            .iter()
            .zip(groups)
            .all(|(expected, group)| {
                group.len() == *expected
                    && group.chars().all(|character| character.is_ascii_hexdigit())
            })
}

fn app_path(derived_data: &Path) -> PathBuf {
    derived_data.join(APP_RELATIVE_PATH)
}

fn print_summary<W: Write>(
    writer: &mut W,
    udid: &str,
    artifact_dir: &Path,
    fixture_url: &str,
) -> io::Result<()> {
    writeln!(writer, "Synthetic QA app launched on simulator {udid}.")?;
    writeln!(writer, "Artifacts: {}", artifact_dir.display())?;
    writeln!(writer, "Fixture API: {fixture_url} (loopback only)")?;
    writeln!(writer, "Fixture checks: In Progress, Bench Press 2/3 sets; Lentil Tomato Pasta swapped from Chickpea Curry; HRV 42 ms, RHR 61 bpm, sleep 406 min.")?;
    writeln!(
        writer,
        "Press Ctrl-C to shut down and delete simulator {udid}."
    )?;
    writeln!(
        writer,
        "Manual cleanup: xcrun simctl shutdown {udid} && xcrun simctl delete {udid}"
    )
}

pub fn launch_scenario<'a>(
    runner: &'a dyn CommandRunner,
    repository_root: &Path,
    artifact_root: &Path,
) -> Result<SyntheticSession<'a>, SyntheticError> {
    for command in ["rsync", "xcodegen", "xcodebuild", "xcrun"] {
        if !runner.exists(command) {
            return Err(SyntheticError(format!(
                "Required command not found: {command}"
            )));
        }
    }

    let artifact_dir = unique_artifact_dir(artifact_root)?;
    let project_dir = create_private_project(runner, repository_root, &artifact_dir)?;
    run_checked(
        runner,
        "xcodegen",
        strings(&["generate"]),
        Some(&project_dir),
        &[],
        &artifact_dir,
        "xcodegen",
    )?;

    let runtimes = run_checked(
        runner,
        "xcrun",
        strings(&["simctl", "list", "runtimes", "--json"]),
        Some(&project_dir),
        &[],
        &artifact_dir,
        "simulator-runtimes",
    )?;
    let runtime = latest_runtime(&runtimes.stdout)?;
    let device_types = run_checked(
        runner,
        "xcrun",
        strings(&["simctl", "list", "devicetypes", "--json"]),
        Some(&project_dir),
        &[],
        &artifact_dir,
        "simulator-device-types",
    )?;
    let device_type = available_iphone_type(&device_types.stdout)?;
    let unique_name = format!(
        "BradOS Synthetic QA {}-{}",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|error| SyntheticError(format!("System clock error: {error}")))?
            .as_millis()
    );
    let created = run_checked(
        runner,
        "xcrun",
        vec![
            "simctl".to_string(),
            "create".to_string(),
            unique_name,
            device_type,
            runtime,
        ],
        Some(&project_dir),
        &[],
        &artifact_dir,
        "simulator-create",
    )?;
    let udid = created.stdout.trim().to_string();
    if !valid_udid(&udid) {
        return Err(SyntheticError(
            "simctl create returned an invalid simulator UDID".to_string(),
        ));
    }
    let cleanup = DeviceCleanup {
        runner,
        artifact_dir: artifact_dir.clone(),
        udid: udid.clone(),
        armed: true,
    };

    run_checked(
        runner,
        "xcrun",
        vec!["simctl".to_string(), "boot".to_string(), udid.clone()],
        Some(&project_dir),
        &[],
        &artifact_dir,
        "simulator-boot",
    )?;
    run_checked(
        runner,
        "xcrun",
        vec![
            "simctl".to_string(),
            "bootstatus".to_string(),
            udid.clone(),
            "-b".to_string(),
        ],
        Some(&project_dir),
        &[],
        &artifact_dir,
        "simulator-bootstatus",
    )?;

    let fixture_server = FixtureServer::start()?;
    let derived_data = artifact_dir.join("DerivedData");
    let package_cache = std::env::var_os("BRAD_OS_SWIFT_PACKAGE_CACHE")
        .map(PathBuf::from)
        .or_else(|| {
            std::env::var_os("HOME")
                .map(PathBuf::from)
                .map(|home| home.join(".cache/brad-os-derived-data/SourcePackages"))
        })
        .unwrap_or_else(|| PathBuf::from(".cache/brad-os-derived-data/SourcePackages"));
    let destination = format!("platform=iOS Simulator,id={udid}");
    let build_args = vec![
        "-project".to_string(),
        project_dir.join("BradOS.xcodeproj").display().to_string(),
        "-scheme".to_string(),
        "BradOS".to_string(),
        "-destination".to_string(),
        destination,
        "-derivedDataPath".to_string(),
        derived_data.display().to_string(),
        "-clonedSourcePackagesDirPath".to_string(),
        package_cache.display().to_string(),
        "-skipPackageUpdates".to_string(),
        SETTING.to_string(),
        "CODE_SIGNING_ALLOWED=NO".to_string(),
        "build".to_string(),
    ];
    run_checked(
        runner,
        "xcodebuild",
        build_args,
        Some(&project_dir),
        &[("BRAD_OS_SYNTHETIC_QA", "YES")],
        &artifact_dir,
        "xcodebuild",
    )?;
    let app = app_path(&derived_data);
    if !app.is_dir() {
        return Err(SyntheticError(format!(
            "Build succeeded but app bundle is missing at {}",
            app.display()
        )));
    }

    run_checked(
        runner,
        "xcrun",
        vec![
            "simctl".to_string(),
            "install".to_string(),
            udid.clone(),
            app.display().to_string(),
        ],
        Some(&project_dir),
        &[],
        &artifact_dir,
        "simulator-install",
    )?;
    run_checked(
        runner,
        "xcrun",
        vec![
            "simctl".to_string(),
            "launch".to_string(),
            "--terminate-running-process".to_string(),
            udid.clone(),
            APP_BUNDLE_ID.to_string(),
        ],
        Some(&project_dir),
        &[
            ("SIMCTL_CHILD_BRAD_OS_API_URL", &fixture_server.base_url),
            (
                "SIMCTL_CHILD_BRAD_OS_OTEL_BASE_URL",
                "http://127.0.0.1:4318",
            ),
            ("SIMCTL_CHILD_BRAD_OS_SKIP_SYSTEM_PROMPTS", "1"),
            ("SIMCTL_CHILD_BRAD_OS_SYNTHETIC_QA", "YES"),
            ("SIMCTL_CHILD_XCTestConfigurationFilePath", "synthetic-qa"),
        ],
        &artifact_dir,
        "simulator-launch",
    )?;

    // Keep the exact created simulator alive for interactive inspection. Dropping
    // the session shuts down and deletes only this UDID.
    let session = SyntheticSession {
        udid,
        artifact_dir,
        cleanup: Some(cleanup),
        fixture_server: Some(fixture_server),
    };
    Ok(session)
}

pub fn run<W: Write>(writer: &mut W, repository_root: &Path) -> Result<(), SyntheticError> {
    let runner = SystemCommandRunner;
    let artifact_root = std::env::var_os("BRAD_OS_SYNTHETIC_ARTIFACT_ROOT")
        .map(PathBuf::from)
        .unwrap_or_else(|| std::env::temp_dir().join("brad-os-synthetic-qa"));
    let mut session = launch_scenario(&runner, repository_root, &artifact_root)?;
    let fixture_url = session
        .fixture_server
        .as_ref()
        .map(|server| server.base_url.as_str())
        .unwrap_or("http://127.0.0.1/unavailable");
    print_summary(writer, &session.udid, &session.artifact_dir, fixture_url)?;
    writer.flush()?;

    let (signal_sender, signal_receiver) = std::sync::mpsc::channel();
    ctrlc::set_handler(move || {
        let _ = signal_sender.send(());
    })
    .map_err(|error| SyntheticError(format!("Could not install Ctrl-C handler: {error}")))?;
    let _ = signal_receiver.recv();
    session.cleanup();
    writeln!(
        writer,
        "Synthetic QA simulator {} was removed.",
        session.udid
    )?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;
    use std::sync::Mutex;
    use tempfile::TempDir;

    #[derive(Debug, Clone, PartialEq, Eq)]
    struct Invocation {
        program: String,
        args: Vec<String>,
        env: Vec<(String, String)>,
    }

    #[derive(Default)]
    struct FakeRunner {
        calls: Mutex<Vec<Invocation>>,
        failures: Mutex<HashSet<String>>,
        unavailable: Mutex<HashSet<String>>,
    }

    impl FakeRunner {
        fn fail(&self, step: &str) {
            self.failures.lock().unwrap().insert(step.to_string());
        }

        fn calls(&self) -> Vec<Invocation> {
            self.calls.lock().unwrap().clone()
        }

        fn step(command: &str, args: &[String]) -> String {
            if command == "xcodebuild" {
                return "build".to_string();
            }
            if command == "xcrun" {
                if args.get(1).map(String::as_str) == Some("list") {
                    return match args.get(2).map(String::as_str) {
                        Some("runtimes") => "runtime-json".to_string(),
                        Some("devicetypes") => "device-type-json".to_string(),
                        _ => "list".to_string(),
                    };
                }
                return args.get(1).cloned().unwrap_or_else(|| command.to_string());
            }
            if command == "xcodegen" {
                return args.first().cloned().unwrap_or_else(|| command.to_string());
            }
            args.get(1).cloned().unwrap_or_else(|| command.to_string())
        }
    }

    impl CommandRunner for FakeRunner {
        fn exists(&self, command: &str) -> bool {
            !self.unavailable.lock().unwrap().contains(command)
        }

        fn run(
            &self,
            command: &str,
            args: &[String],
            _cwd: Option<&Path>,
            env: &[(&str, &str)],
        ) -> io::Result<CommandOutput> {
            self.calls.lock().unwrap().push(Invocation {
                program: command.to_string(),
                args: args.to_vec(),
                env: env
                    .iter()
                    .map(|(key, value)| ((*key).to_string(), (*value).to_string()))
                    .collect(),
            });
            let step = Self::step(command, args);
            if self.failures.lock().unwrap().contains(&step) {
                return Ok(CommandOutput {
                    status: 17,
                    stdout: String::new(),
                    stderr: format!("synthetic failure at {step}"),
                });
            }
            let stdout = match (command, args.get(1).map(String::as_str), args.get(2).map(String::as_str)) {
                ("xcrun", Some("list"), Some("runtimes")) => {
                    r#"{"runtimes":[{"platform":"iOS","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-17-4","version":"17.4","isAvailable":true},{"platform":"iOS","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-18-2","version":"18.2","isAvailable":true},{"platform":"watchOS","identifier":"com.apple.CoreSimulator.SimRuntime.watchOS-11-0","version":"11.0","isAvailable":true}]}"#.to_string()
                }
                ("xcrun", Some("list"), Some("devicetypes")) => {
                    r#"{"devicetypes":[{"name":"iPhone 16 Pro","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro"},{"name":"iPad Pro","identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro"}]}"#.to_string()
                }
                ("xcrun", Some("create"), _) => SYNTHETIC_UDID.to_string(),
                ("xcodebuild", _, _) if args.last().map(String::as_str) == Some("build") => {
                    let derived_data = args
                        .windows(2)
                        .find(|pair| pair[0] == "-derivedDataPath")
                        .map(|pair| PathBuf::from(&pair[1]));
                    if let Some(path) = derived_data {
                        fs::create_dir_all(app_path(&path)).unwrap();
                    }
                    String::new()
                }
                _ => String::new(),
            };
            Ok(CommandOutput {
                status: 0,
                stdout,
                stderr: String::new(),
            })
        }
    }

    fn fixture_repo(root: &Path) {
        let project = root.join(IOS_PROJECT_RELATIVE);
        fs::create_dir_all(project.join("BradOS")).unwrap();
        fs::write(project.join("project.yml"), "name: BradOS\n").unwrap();
        fs::write(
            project.join("BradOS/GoogleService-Info.plist"),
            "local config must be excluded",
        )
        .unwrap();
    }

    fn launch<'a>(
        fixture: &TempDir,
        runner: &'a FakeRunner,
    ) -> Result<SyntheticSession<'a>, SyntheticError> {
        let repo = fixture.path().join("repo");
        fixture_repo(&repo);
        launch_scenario(runner, &repo, &fixture.path().join("artifacts"))
    }

    fn commands(calls: &[Invocation]) -> Vec<String> {
        calls
            .iter()
            .map(|call| {
                if call.program == "xcodebuild" {
                    "xcodebuild build".to_string()
                } else if call.program == "xcrun" {
                    call.args
                        .get(1)
                        .cloned()
                        .unwrap_or_else(|| call.program.clone())
                } else if call.program == "xcodegen" {
                    call.args
                        .first()
                        .cloned()
                        .unwrap_or_else(|| call.program.clone())
                } else if call.program == "rsync" {
                    "rsync".to_string()
                } else {
                    call.args
                        .iter()
                        .skip(1)
                        .take(1)
                        .next()
                        .cloned()
                        .unwrap_or_else(|| call.program.clone())
                }
            })
            .collect()
    }

    #[test]
    fn launch_order_uses_the_synthetic_build_setting_and_same_udid() {
        let fixture = TempDir::new().unwrap();
        let runner = FakeRunner::default();
        let session = launch(&fixture, &runner).unwrap();
        assert_eq!(session.udid, SYNTHETIC_UDID);
        let calls = runner.calls();
        let install_index = calls
            .iter()
            .position(|call| call.args.get(1).map(String::as_str) == Some("install"))
            .unwrap();
        let launch_index = calls
            .iter()
            .position(|call| call.args.get(1).map(String::as_str) == Some("launch"))
            .unwrap();
        let build_index = calls
            .iter()
            .position(|call| call.program == "xcodebuild")
            .unwrap();
        assert!(build_index < install_index && install_index < launch_index);
        assert!(calls[build_index].args.iter().any(|arg| arg == SETTING));
        assert!(calls[build_index]
            .args
            .iter()
            .any(|arg| arg == "-skipPackageUpdates"));
        assert!(calls[build_index].args.windows(2).any(|pair| {
            pair[0] == "-destination"
                && pair[1] == format!("platform=iOS Simulator,id={SYNTHETIC_UDID}")
        }));
        assert_eq!(
            calls[build_index].env,
            vec![("BRAD_OS_SYNTHETIC_QA".into(), "YES".into())]
        );
        assert_eq!(calls[install_index].args[2], SYNTHETIC_UDID);
        let launch_call = &calls[launch_index];
        assert_eq!(
            launch_call.args,
            [
                "simctl",
                "launch",
                "--terminate-running-process",
                SYNTHETIC_UDID,
                APP_BUNDLE_ID
            ]
        );
        assert_eq!(
            launch_call.env,
            vec![
                (
                    "SIMCTL_CHILD_BRAD_OS_API_URL".into(),
                    session.fixture_server.as_ref().unwrap().base_url.clone()
                ),
                (
                    "SIMCTL_CHILD_BRAD_OS_OTEL_BASE_URL".into(),
                    "http://127.0.0.1:4318".into()
                ),
                (
                    "SIMCTL_CHILD_BRAD_OS_SKIP_SYSTEM_PROMPTS".into(),
                    "1".into()
                ),
                ("SIMCTL_CHILD_BRAD_OS_SYNTHETIC_QA".into(), "YES".into()),
                (
                    "SIMCTL_CHILD_XCTestConfigurationFilePath".into(),
                    "synthetic-qa".into()
                ),
            ]
        );
        let ordered = commands(&calls);
        assert_eq!(
            ordered,
            vec![
                "rsync",
                "generate",
                "list",
                "list",
                "create",
                "boot",
                "bootstatus",
                "xcodebuild build",
                "install",
                "launch",
            ]
        );
        assert!(!calls[launch_index]
            .args
            .iter()
            .any(|arg| arg.contains("GoogleService-Info")));
        drop(session);
        let after_cleanup = runner.calls();
        let cleanup: Vec<&Invocation> = after_cleanup
            .iter()
            .filter(|call| {
                call.args.get(1).map(String::as_str) == Some("shutdown")
                    || call.args.get(1).map(String::as_str) == Some("delete")
            })
            .collect();
        assert_eq!(cleanup.len(), 2);
        assert!(cleanup.iter().all(|call| call.args[2] == SYNTHETIC_UDID));
    }

    #[test]
    fn failed_build_cannot_install_or_launch_and_only_created_device_is_cleaned() {
        let fixture = TempDir::new().unwrap();
        let runner = FakeRunner::default();
        runner.fail("build");
        assert!(launch(&fixture, &runner).is_err());
        let calls = runner.calls();
        assert!(calls.iter().any(|call| call.program == "xcodebuild"));
        assert!(!calls
            .iter()
            .any(|call| call.args.get(1).map(String::as_str) == Some("install")));
        assert!(!calls
            .iter()
            .any(|call| call.args.get(1).map(String::as_str) == Some("launch")));
        let cleanup: Vec<&Invocation> = calls
            .iter()
            .filter(|call| {
                call.args.get(1).map(String::as_str) == Some("shutdown")
                    || call.args.get(1).map(String::as_str) == Some("delete")
            })
            .collect();
        assert_eq!(cleanup.len(), 2);
        assert!(cleanup.iter().all(|call| call.args[2] == SYNTHETIC_UDID));
    }

    #[test]
    fn failed_boot_cannot_reach_build_install_or_launch_and_cleans_created_udid() {
        let fixture = TempDir::new().unwrap();
        let runner = FakeRunner::default();
        runner.fail("boot");
        assert!(launch(&fixture, &runner).is_err());
        let calls = runner.calls();
        assert!(!calls.iter().any(|call| call.program == "xcodebuild"));
        assert!(!calls
            .iter()
            .any(|call| call.args.get(1).map(String::as_str) == Some("install")));
        assert!(!calls
            .iter()
            .any(|call| call.args.get(1).map(String::as_str) == Some("launch")));
        let cleanup: Vec<&Invocation> = calls
            .iter()
            .filter(|call| {
                call.args.get(1).map(String::as_str) == Some("shutdown")
                    || call.args.get(1).map(String::as_str) == Some("delete")
            })
            .collect();
        assert_eq!(cleanup.len(), 2);
        assert!(cleanup.iter().all(|call| call.args[2] == SYNTHETIC_UDID));
    }

    #[test]
    fn missing_tools_and_invalid_runtime_fail_before_creating_a_device() {
        let fixture = TempDir::new().unwrap();
        let unavailable = FakeRunner::default();
        unavailable
            .unavailable
            .lock()
            .unwrap()
            .insert("xcodegen".to_string());
        assert!(launch(&fixture, &unavailable).is_err());
        assert!(unavailable.calls().is_empty());

        let bad_runtime = FakeRunner::default();
        bad_runtime
            .failures
            .lock()
            .unwrap()
            .insert("runtime-json".to_string());
        let repo = fixture.path().join("bad-runtime-repo");
        fixture_repo(&repo);
        assert!(
            launch_scenario(&bad_runtime, &repo, &fixture.path().join("bad-artifacts")).is_err()
        );
        assert!(!bad_runtime
            .calls()
            .iter()
            .any(|call| call.args.get(2).map(String::as_str) == Some("create")));
    }

    #[test]
    fn fixture_routes_contain_partial_workout_swapped_meal_and_sparse_health_values() {
        let workout = fixture_response("GET", "/api/dev/workouts/today?date=today").1;
        let meal = fixture_response("GET", "/api/dev/mealplans/latest").1;
        let hrv = fixture_response("GET", "/api/dev/health-sync/hrv?days=30").1;
        let rhr = fixture_response("GET", "/api/dev/health-sync/rhr?days=30").1;
        let sleep = fixture_response("GET", "/api/dev/health-sync/sleep?days=30").1;
        assert!(workout.contains("\"completed_sets\":2"));
        assert!(workout.contains("\"status\":\"pending\""));
        assert!(meal.contains("Chickpea Curry") && meal.contains("Lentil Tomato Pasta"));
        assert!(meal.contains("\"new_meal_id\":\"synthetic-dinner-new\""));
        assert!(hrv.contains("\"avgMs\":42"));
        assert!(rhr.contains("\"avgBpm\":61"));
        assert!(sleep.contains("\"totalSleepMinutes\":406"));
        assert_eq!(
            fixture_response("GET", "/api/dev/health-sync/weight").1,
            envelope("[]")
        );
        assert_eq!(
            fixture_response("PUT", "/api/dev/workout-sets/1/log").1,
            envelope("{\"ok\":true}")
        );
    }

    #[test]
    fn fixture_server_serves_only_loopback_api_responses_and_stops_cleanly() {
        let server = FixtureServer::start().unwrap();
        let address = server
            .base_url
            .strip_prefix("http://")
            .unwrap()
            .split('/')
            .next()
            .unwrap();
        let mut stream = TcpStream::connect(address).unwrap();
        stream
            .write_all(b"GET /api/dev/workouts/today HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .unwrap();
        let mut response_bytes = [0_u8; 8192];
        let response_length = stream.read(&mut response_bytes).unwrap();
        let response = String::from_utf8_lossy(&response_bytes[..response_length]);
        assert!(response.starts_with("HTTP/1.1 200 OK"));
        assert!(response.contains("Synthetic Upper"));
        drop(server);
    }

    #[test]
    fn request_reader_waits_for_fragmented_headers() {
        struct FragmentedReader {
            bytes: Vec<u8>,
            offset: usize,
            max_chunk: usize,
        }

        impl Read for FragmentedReader {
            fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
                let remaining = self.bytes.len().saturating_sub(self.offset);
                let count = remaining.min(output.len()).min(self.max_chunk);
                output[..count].copy_from_slice(&self.bytes[self.offset..self.offset + count]);
                self.offset += count;
                Ok(count)
            }
        }

        let request = b"GET /api/dev/workouts/today HTTP/1.1\r\nHost: localhost\r\n\r\n";
        let mut reader = FragmentedReader {
            bytes: request.to_vec(),
            offset: 0,
            max_chunk: 3,
        };
        assert_eq!(read_http_headers(&mut reader).unwrap(), request);
        assert_eq!(reader.offset, request.len());
    }

    #[test]
    fn system_command_runner_captures_output_directory_and_environment() {
        let runner = SystemCommandRunner;
        assert!(runner.exists("sh"));
        assert!(!runner.exists("brad-os-command-that-is-not-installed"));
        let directory = TempDir::new().unwrap();
        let result = runner
            .run(
                "sh",
                &[
                    "-c".to_string(),
                    "printf '%s:%s' \"$QA_FIXTURE_VALUE\" \"$PWD\"".to_string(),
                ],
                Some(directory.path()),
                &[("QA_FIXTURE_VALUE", "ready")],
            )
            .unwrap();
        assert_eq!(result.status, 0);
        assert_eq!(
            result.stdout,
            format!(
                "ready:{}",
                directory.path().canonicalize().unwrap().display()
            )
        );
        assert!(runner
            .run("brad-os-command-that-is-not-installed", &[], None, &[])
            .is_err());
    }

    #[test]
    fn artifact_directories_are_unique_private_and_missing_projects_fail_before_copy() {
        let fixture = TempDir::new().unwrap();
        let root = fixture.path().join("artifacts");
        let first = unique_artifact_dir(&root).unwrap();
        let second = unique_artifact_dir(&root).unwrap();
        assert_ne!(first, second);
        assert!(first.is_dir() && second.is_dir());
        let missing = fixture.path().join("empty-repo");
        fs::create_dir_all(&missing).unwrap();
        let error = create_private_project(&FakeRunner::default(), &missing, &first).unwrap_err();
        assert!(error.to_string().contains("project.yml"));
    }

    #[test]
    fn preparation_and_simulator_command_failures_stop_and_clean_only_created_udid() {
        for failed_step in [
            "generate",
            "runtime-json",
            "device-type-json",
            "create",
            "bootstatus",
            "install",
            "launch",
        ] {
            let fixture = TempDir::new().unwrap();
            let runner = FakeRunner::default();
            runner.fail(failed_step);
            assert!(
                launch(&fixture, &runner).is_err(),
                "{failed_step} should fail"
            );
            let calls = runner.calls();
            let created = calls
                .iter()
                .any(|call| call.args.get(1).map(String::as_str) == Some("create"));
            let cleanup: Vec<&Invocation> = calls
                .iter()
                .filter(|call| {
                    call.args.get(1).map(String::as_str) == Some("shutdown")
                        || call.args.get(1).map(String::as_str) == Some("delete")
                })
                .collect();
            if created && failed_step != "create" {
                assert_eq!(cleanup.len(), 2, "{failed_step} cleanup count");
                assert!(cleanup.iter().all(|call| call.args[2] == SYNTHETIC_UDID));
            } else {
                assert!(
                    cleanup.is_empty(),
                    "{failed_step} must not clean other devices"
                );
            }
            if failed_step == "bootstatus" {
                assert!(!calls
                    .iter()
                    .any(|call| call.args.get(1).map(String::as_str) == Some("install")));
                assert!(!calls
                    .iter()
                    .any(|call| call.args.get(1).map(String::as_str) == Some("launch")));
            }
        }
    }

    #[test]
    fn private_staging_replaces_firebase_resource_with_inert_config() {
        let fixture = TempDir::new().unwrap();
        let repo = fixture.path().join("repo");
        fixture_repo(&repo);
        let artifacts = fixture.path().join("artifacts");
        fs::create_dir_all(&artifacts).unwrap();
        let runner = FakeRunner::default();
        let project = create_private_project(&runner, &repo, &artifacts).unwrap();
        let plist = fs::read_to_string(project.join("BradOS/GoogleService-Info.plist")).unwrap();
        assert!(plist.contains("synthetic-qa-inert"));
        assert!(!plist.contains("local config must be excluded"));
        assert!(runner.calls()[0]
            .args
            .iter()
            .any(|argument| argument == "--exclude=BradOS/GoogleService-Info.plist"));
    }

    #[test]
    fn simulator_selection_uses_latest_available_ios_and_an_iphone_type() {
        let runtime = r#"{"runtimes":[{"platform":"iOS","identifier":"old","version":"17.10","isAvailable":true},{"platform":"iOS","identifier":"new","version":"18.2","isAvailable":true},{"platform":"iOS","identifier":"hidden","version":"99.0","isAvailable":false}]}"#;
        let types = r#"{"devicetypes":[{"name":"iPhone 16","identifier":"phone"},{"name":"iPhone 17 Pro","identifier":"pro"},{"name":"Apple Watch","identifier":"watch"}]}"#;
        assert_eq!(latest_runtime(runtime).unwrap(), "new");
        assert_eq!(available_iphone_type(types).unwrap(), "pro");
        assert!(latest_runtime(r#"{"runtimes":[]}"#).is_err());
        assert!(latest_runtime(r#"{}"#).is_err());
        assert!(available_iphone_type(r#"{"devicetypes":[]}"#).is_err());
        assert!(available_iphone_type(r#"{}"#).is_err());
        assert_eq!(version_parts("iPhone 17 Pro"), vec![17]);
        assert!(valid_udid(SYNTHETIC_UDID));
        assert!(!valid_udid("not-a-device"));
    }

    #[test]
    fn summary_prints_device_artifacts_expected_fixtures_and_cleanup() {
        let mut output = Vec::new();
        let artifact_dir = Path::new("/tmp/brad-os-synthetic-qa/run-test");
        print_summary(
            &mut output,
            SYNTHETIC_UDID,
            artifact_dir,
            "http://127.0.0.1:1234/api/dev",
        )
        .unwrap();
        let output = String::from_utf8(output).unwrap();
        assert!(output.contains(SYNTHETIC_UDID));
        assert!(output.contains("In Progress, Bench Press 2/3 sets"));
        assert!(output.contains("Lentil Tomato Pasta swapped from Chickpea Curry"));
        assert!(output.contains("HRV 42 ms, RHR 61 bpm, sleep 406 min"));
        assert!(output.contains("Manual cleanup"));
        assert!(output.contains(artifact_dir.to_str().unwrap()));
    }
}
