//! Runs only in the disposable guest. Everything the guest reports, including
//! attachments, is worker evidence and has no authority over release gates.
use super::{
    stages::{Stage, Trace},
    *,
};
use std::thread::sleep;
mod batched;
mod fast;
mod meals;
mod offline;
mod warm;
mod watch;
pub(super) use watch::requested as paired;

const APP: &str = "com.bradcarter.brad-os";
// These guests run their own loopback API and Firestore emulator. The separate
// fixture-only simulator mode bypasses both API requests and Keychain reads.
const EMULATOR_BUILD: &str = "BRAD_OS_SYNTHETIC_QA=NO";
fn cmd(name: &str, args: &[&str]) -> Command {
    let mut c = Command::new(name);
    let work = std::env::current_dir().expect("guest work directory");
    c.args(args).env(
        "PATH",
        format!(
            "{}:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            work.display()
        ),
    );
    c
}
fn logged_command(mut c: Command) -> io::Result<(Command, String)> {
    // The attachment exporter can print hundreds of hierarchy filenames.
    // Never let them evict the test failure from the bounded result.
    let name = Path::new(c.get_program())
        .file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .into_owned();
    let first = c.get_args().next().and_then(|s| s.to_str());
    let (step, file) = match (name.as_str(), first) {
        ("xcrun", Some("xcresulttool")) => ("export UI attachments", "attachments.log"),
        ("xcrun", Some("simctl")) => ("simulator setup", "qa.log"),
        ("xcodebuild", Some("test")) => ("UI tests", "qa.log"),
        ("xcodebuild", _) => ("build app", "qa.log"),
        _ => (name.as_str(), "qa.log"),
    };
    let log = File::options().create(true).append(true).open(file)?;
    c.stdin(Stdio::null()).stdout(log.try_clone()?).stderr(log);
    Ok((c, step.to_owned()))
}
fn logged(c: Command, background: bool) -> io::Result<()> {
    let (mut c, step) = logged_command(c)?;
    let mut child = c
        .spawn()
        .map_err(|e| Error::new(e.kind(), format!("{step}: {e}")))?;
    if !background {
        let status = child.wait()?;
        if !status.success() {
            return Err(Error::other(format!("{step}: {status}")));
        }
    }
    Ok(())
}
// SHA-256 of BradOS project.yml at 2f5cc72 and 71b9491^, before the
// project first tracked Package.resolved. Both used the 0.63.2 range.
// Only the offline simulator supports these historical manifests.
const SWIFTLINT_REVISION: &str = "ef7d692fc6706e8f5628e26bcafaefa445c58a97";
const LEGACY_PROJECTS: &[&str] = &[
    "3cc8ff68b9f4c082c38aedea1d7acf4397cbcb43255d03bc0d5a793f924c19f4",
    "462e2a37e6dde5cc4c34127771e86bc817d948794eed783648e8050c90d1f19d",
];
fn swift_pins(root: &Path, kit: &Path, legacy: &[&str]) -> io::Result<Vec<u8>> {
    let pins = fs::read(kit.join("Package.resolved"))?;
    let lock = root.join(LOCK);
    if lock.symlink_metadata().is_ok() {
        require(
            fs::read(lock)? == pins,
            "dependency pins changed, refresh offline kit",
        )?;
        return Ok(pins);
    }
    require(
        !lock.try_exists()?
            && legacy.contains(&hex(&fs::read(root.join("ios/BradOS/project.yml"))?).as_str()),
        "missing Package.resolved for an unknown project, refresh offline kit",
    )?;
    // The version requirement needs the release tag as well as the
    // immutable commit. Preserve all network locations and revisions.
    let mut data: serde_json::Value = serde_json::from_slice(&pins)?;
    let plugin = data["pins"]
        .as_array_mut()
        .and_then(|items| {
            items
                .iter_mut()
                .find(|p| p["identity"] == "swiftlintplugins")
        })
        .ok_or(Error::other("missing offline SwiftLint pin"))?;
    require(
        plugin["state"]["revision"] == SWIFTLINT_REVISION && plugin["state"]["version"].is_null(),
        "unexpected offline SwiftLint pin",
    )?;
    plugin["state"]["version"] = serde_json::json!("0.65.1");
    Ok(serde_json::to_vec(&data)?)
}
fn prepare(share: &str) -> io::Result<()> {
    prepare_app(share)?;
    prepare_journey(&fs::read(format!("{share}/job/Journey.swift"))?)
}

fn prepare_app(share: &str) -> io::Result<()> {
    logged(cmd("tar", &["xf", &format!("{share}/kit/kit.tar")]), false)?;
    logged(
        cmd("tar", &["xf", &format!("{share}/job/source.tar.gz")]),
        false,
    )?;
    require(
        fs::read("package-lock.json")
            .map_err(|e| Error::new(e.kind(), format!("source package-lock.json: {e}")))?
            == fs::read(Path::new(share).join("kit/package-lock.json"))?,
        "dependency pins changed, refresh offline kit",
    )?;
    let pins = swift_pins(
        Path::new("."),
        &Path::new(share).join("kit"),
        LEGACY_PROJECTS,
    )?;
    let inventory = offline::verify(Path::new("SourcePackages"), &pins)
        .map_err(|e| Error::new(e.kind(), format!("offline SwiftPM kit: {e}")))?;
    let mut pins_log = File::create("offline-pins.log")?;
    writeln!(pins_log, "{inventory}")?;
    if !Path::new(LOCK).try_exists()? {
        writeln!(pins_log,"Source has no Package.resolved. Testing the archived project with the offline kit and SwiftLintPlugins 0.65.1.")?;
    }
    require(
        !Path::new("ios/BradOS/BradOS/GoogleService-Info.plist").exists(),
        "unexpected Firebase plist",
    )?;
    fs::write(
        "ios/BradOS/BradOS/GoogleService-Info.plist",
        include_bytes!("../../qa_start/synthetic.plist"),
    )?;
    let mut generate = cmd(
        std::env::current_dir()?
            .join("bin/xcodegen")
            .to_str()
            .ok_or(Error::other("guest path"))?,
        &["generate"],
    );
    generate.current_dir("ios/BradOS");
    logged(generate, false)?;
    fs::create_dir_all(Path::new(LOCK).parent().unwrap())?;
    fs::write(LOCK, pins)?;
    let git = |args: &[&str]| {
        output(cmd("git", &["-C", "SourcePackages/checkouts/SwiftLintPlugins"]).args(args))
    };
    let fingerprint = SWIFTLINT_REVISION;
    require(
        git(&["rev-parse", "HEAD"])? == format!("{fingerprint}\n").as_bytes()
            && git(&["status", "--porcelain"])?.is_empty(),
        "unexpected lint plugin",
    )?;
    let trust = PathBuf::from(std::env::var_os("HOME").ok_or(Error::other("guest home missing"))?)
        .join("Library/org.swift.swiftpm/security");
    fs::create_dir_all(&trust)?;
    fs::write(
        trust.join("plugins.json"),
        serde_json::to_vec(
            &serde_json::json!([{"fingerprint":fingerprint,"packageIdentity":"swiftlintplugins","targetName":"SwiftLintBuildToolPlugin"}]),
        )?,
    )?;
    Ok(())
}
fn prepare_journey(swift: &[u8]) -> io::Result<()> {
    fs::create_dir_all("Journey/Checks")?;
    fs::write(
        "Journey/Checks/JourneySupport.swift",
        include_str!("JourneySupport.swift"),
    )?;
    fs::write("Journey/project.yml", include_str!("Journey.yml"))?;
    fs::write("Journey/Checks/Journey.swift", swift)?;
    let mut generate = cmd(
        std::env::current_dir()?
            .join("bin/xcodegen")
            .to_str()
            .ok_or(Error::other("guest path"))?,
        &["generate"],
    );
    generate.current_dir("Journey");
    logged(generate, false)
}
fn services(
    trace: &Trace,
    start: impl FnOnce() -> io::Result<batched::Backend>,
) -> io::Result<batched::Backend> {
    trace.run(Stage::BackendCompile, compile_backend)?;
    trace.run(Stage::BackendReady, start)
}
fn compile_backend() -> io::Result<()> {
    logged(
        cmd(
            "./node",
            &[
                "node_modules/typescript/bin/tsc",
                "-p",
                "packages/functions",
            ],
        ),
        false,
    )
}
fn start_backend() -> io::Result<batched::Backend> {
    start_backend_for(&fs::read_to_string("Journey/Checks/Journey.swift")?)
}

fn start_backend_for(journey: &str) -> io::Result<batched::Backend> {
    let mut backend = batched::Backend::new();
    backend.start(
        logged_command(cmd(
            "jdk/bin/java",
            &[
                "-Xmx384m",
                "-jar",
                "firestore.jar",
                "--host",
                "127.0.0.1",
                "--port",
                "18223",
                "--project_id",
                "demo-brad-factory",
            ],
        ))?
        .0,
    )?;
    fs::create_dir_all("otel")?;
    let mut otel = cmd(
        "./node",
        &["--import", "tsx", "scripts/otel-collector/index.ts"],
    );
    otel.env("OTEL_OUTPUT_DIR", std::env::current_dir()?.join("otel"))
        .env("OTEL_COLLECTOR_PORT", "18224");
    backend.start(logged_command(otel)?.0)?;
    let mut api = cmd("./node", &["packages/functions/lib/server.js"]);
    api.envs([
        ("PORT", "18221"),
        ("GOOGLE_CLOUD_PROJECT", "demo-brad-factory"),
        ("GCLOUD_PROJECT", "demo-brad-factory"),
        ("BRAD_LOCAL_DEV_ONLY", "true"),
        ("NODE_ENV", "development"),
        ("APP_CHECK_BYPASS", "true"),
        ("FIRESTORE_EMULATOR_HOST", "127.0.0.1:18223"),
    ]);
    backend.meals = meals::configure(&mut api, journey)?;
    if Path::new("core.log").try_exists()?
        || journey.lines().any(|line| line == "// factory-vm: Meals")
    {
        // Keep backend request counts independent of the truncated build log.
        let log = File::create("api.log")?;
        api.stdin(Stdio::null())
            .stdout(log.try_clone()?)
            .stderr(log);
    } else {
        api = logged_command(api)?.0;
    }
    backend.start(api)?;
    for _ in 0..120 {
        if healthy() {
            return Ok(backend);
        }
        sleep(Duration::from_secs(1));
    }
    Err(Error::other("guest service readiness timeout"))
}
fn healthy() -> bool {
    ["18223", "18224"]
        .iter()
        .all(|port| output(&mut cmd("nc", &["-z", "127.0.0.1", port])).is_ok())
        && output(&mut cmd(
            "curl",
            &[
                "-fsS",
                "--max-time",
                "2",
                "http://127.0.0.1:18221/api/dev/health",
            ],
        ))
        .is_ok()
}
const CREATE_PHONE: &[&str] = &[
    "simctl",
    "create",
    "Factory",
    "com.apple.CoreSimulator.SimDeviceType.iPhone-17",
    "com.apple.CoreSimulator.SimRuntime.iOS-26-5",
];

fn app_build(dest: &str, jobs: &str, packages: &str) -> Command {
    cmd(
        "xcodebuild",
        &[
            "-project",
            "ios/BradOS/BradOS.xcodeproj",
            "-scheme",
            "BradOS",
            "-destination",
            dest,
            "-derivedDataPath",
            "dd",
            "-clonedSourcePackagesDirPath",
            packages,
            "-disableAutomaticPackageResolution",
            "-skipPackageUpdates",
            "-jobs",
            jobs,
            // Simulator-only ad hoc signing preserves the application identifier
            // required by SecItemAdd. No development certificate or profile.
            "CODE_SIGN_IDENTITY=-",
            EMULATOR_BUILD,
        ],
    )
}

fn standard_start(
    share: &str,
    trace: &Trace,
) -> io::Result<(String, Option<watch::Pair>, batched::Backend)> {
    trace
        .run(Stage::Inputs, || prepare(share))
        .map_err(|e| Error::new(e.kind(), format!("prepare offline inputs: {e}")))?;
    // Only the opt-in archive includes the wrapper. Run it inside this
    // disposable guest, before starting any backend or simulator processes.
    if Path::new(".nvmrc").try_exists()? {
        trace.with_log(Stage::Core, "core.log", core_tests)?;
    }
    let (device, pair) = trace.run(Stage::Simulator, || {
        let device =
            String::from_utf8(output(&mut cmd("xcrun", CREATE_PHONE))?).map_err(Error::other)?;
        let pair = watch::Pair::create(device.trim())?;
        logged(cmd("xcrun", &["simctl", "boot", device.trim()]), false)?;
        if let Some(pair) = &pair {
            pair.boot()?;
        }
        Ok((device, pair))
    })?;
    let id = device.trim();
    let dest = format!("platform=iOS Simulator,id={id}");
    let backend = services(trace, start_backend)
        .map_err(|e| Error::new(e.kind(), format!("start synthetic services: {e}")))?;
    if let Some(fixture) = fixture::read(&fs::read_to_string("Journey/Checks/Journey.swift")?)? {
        trace.run(Stage::Fixture, || fixture.seed(fixture::request))?;
    }
    let mut build = app_build(&dest, "3", "SourcePackages");
    build.arg("build");
    trace.with_log(Stage::AppBuild, "qa.log", || logged(build, false))?;
    trace.run(Stage::Simulator, || {
        logged(cmd("xcrun", &["simctl", "bootstatus", id, "-b"]), false)
    })?;
    Ok((device, pair, backend))
}

fn core_tests() -> io::Result<()> {
    let log = File::create("core.log")?;
    let status = cmd(
        "./scripts/factory-worker-test",
        &[
            "swift",
            "test",
            "--package-path",
            "ios/BradOS/BradOSCore",
            "--jobs",
            "3",
        ],
    )
    .stdin(Stdio::null())
    .stdout(log.try_clone()?)
    .stderr(log)
    .status()?;
    require(status.success(), "BradOSCore tests failed")
}

// Store only elapsed times and fixed phase names. Keep evidence out of the
// bounded compiler tail so a large build cannot evict timing or test results.
struct Timing {
    start: Instant,
    entries: std::sync::Mutex<String>,
    trace: Trace,
}
impl Timing {
    fn new() -> Self {
        Self {
            start: Instant::now(),
            entries: Default::default(),
            trace: Trace::default(),
        }
    }
    fn record(&self, name: &'static str, duration: Duration) {
        if let Ok(mut entries) = self.entries.lock() {
            entries.push_str(&format!("VM timing {name}={}ms\n", duration.as_millis()));
        }
    }
    fn mark(&self, name: &'static str) {
        self.record(name, self.start.elapsed());
    }
}

fn journey(share: &str, bundles: &mut Vec<proof::Bundle>, timing: &Timing) -> io::Result<()> {
    let (device, pair, backend) = if fast::eligible(share)? {
        let (device, backend) = fast::start(share, timing)?;
        (device, None, backend)
    } else {
        timing.mark("standard");
        standard_start(share, &timing.trace)?
    };
    let id = device.trim();
    let dest = format!("platform=iOS Simulator,id={id}");
    let source = fs::read_to_string(format!("{share}/job/Journey.swift"))?;
    let exploring = source.as_bytes() == explore::SOURCE;
    require(
        !exploring || pair.is_none(),
        "unexpected paired exploration",
    )?;
    launch_journey(id, pair.as_ref(), timing)?;
    if exploring {
        return batched::drive(id, &dest, backend, &timing.trace);
    }
    let _backend = backend;
    JourneyRun {
        phone: id,
        destination: &dest,
        pair: pair.as_ref(),
        swift: &source,
        selectors: &[],
        hosted: HostedMode::BuildAndRun,
    }
    .tests(bundles, timing)
}

fn launch_journey(id: &str, pair: Option<&watch::Pair>, timing: &Timing) -> io::Result<()> {
    timing.mark("ready_to_install");
    if let Some(pair) = pair {
        timing.trace.run(Stage::WatchReady, || pair.register())?;
    } else {
        timing.trace.run(Stage::Install, || {
            install_phone(id)?;
            launch_phone(id)
        })?;
    }
    sleep(Duration::from_secs(8));
    logged(
        cmd("xcrun", &["simctl", "io", id, "screenshot", "initial.png"]),
        false,
    )?;
    timing.mark("first_screenshot");
    Ok(())
}

struct JourneyRun<'a> {
    phone: &'a str,
    destination: &'a str,
    pair: Option<&'a watch::Pair>,
    swift: &'a str,
    selectors: &'a [String],
    hosted: HostedMode,
}

impl JourneyRun<'_> {
    fn tests(self, bundles: &mut Vec<proof::Bundle>, timing: &Timing) -> io::Result<()> {
        let id = self.phone;
        let pair = self.pair;
        let phone_tests = || {
            timing.trace.with_log(Stage::PhoneUi, "qa.log", || {
                phone_tests(self.destination, self.selectors)
            })
        };
        if let Some(pair) = pair {
            // Both processes drive only their own simulator. Their two app
            // instances communicate through the real WatchConnectivity session.
            std::thread::scope(|scope| {
                let watch = scope.spawn(|| {
                    timing
                        .trace
                        .with_log(Stage::WatchUi, "watch.log", || pair.tests())
                });
                let phone = phone_tests();
                let watch = watch
                    .join()
                    .map_err(|_| Error::other("Watch test runner interrupted"))?;
                phone?;
                watch?;
                timing.trace.run(Stage::WatchVerification, || pair.verify())
            })?;
        } else {
            let phone = phone_tests();
            if phone.is_err() {
                capture_product_failure(self.swift, id, bundles);
            }
            phone?;
        }
        if hosted_requested(self.swift.as_bytes()) {
            bundles.push(timing.trace.with_log(Stage::Hosted, "hosted.log", || {
                app_tests(id, self.hosted)?;
                bundle("hosted.xcresult", id)
            })?);
        }
        timing.trace.run(Stage::Evidence, || {
            if let Some(pair) = pair {
                bundles.push(bundle("watch.xcresult", &pair.watch)?);
            }
            bundles.push(bundle("journey.xcresult", id)?);
            Ok(())
        })
    }
}

fn capture_product_failure(swift: &str, device: &str, bundles: &mut Vec<proof::Bundle>) {
    if !swift.contains("FACTORY_PRODUCT_DEFECT:") {
        return;
    }
    if let Ok(bundle) = raw_bundle("journey.xcresult", device) {
        if proof::product_failures(swift, &bundle).is_some() {
            bundles.push(bundle);
        }
    }
}

fn bundle(name: &str, device: &str) -> io::Result<proof::Bundle> {
    let bundle = raw_bundle(name, device)?;
    require(
        crate::factory::promotion::locked_mac::passes(&bundle.summary, device),
        "invalid UI result bundle",
    )?;
    Ok(bundle)
}

fn raw_bundle(name: &str, device: &str) -> io::Result<proof::Bundle> {
    let summary = serde_json::from_slice(&output(&mut cmd(
        "xcrun",
        &[
            "xcresulttool",
            "get",
            "test-results",
            "summary",
            "--path",
            name,
        ],
    ))?)?;
    Ok(proof::Bundle {
        name: name.to_owned(),
        device: device.to_owned(),
        summary,
    })
}
fn install_phone(id: &str) -> io::Result<()> {
    logged(
        cmd(
            "xcrun",
            &[
                "simctl",
                "install",
                id,
                "dd/Build/Products/Debug-iphonesimulator/Brad OS.app",
            ],
        ),
        false,
    )
}

fn launch_phone(id: &str) -> io::Result<()> {
    let mut launch = cmd("xcrun", &["simctl", "launch", id, APP]);
    launch.envs([
        (
            "SIMCTL_CHILD_BRAD_OS_API_URL",
            "http://127.0.0.1:18221/api/dev",
        ),
        (
            "SIMCTL_CHILD_BRAD_OS_OTEL_BASE_URL",
            "http://127.0.0.1:18224",
        ),
        ("SIMCTL_CHILD_BRAD_OS_SKIP_SYSTEM_PROMPTS", "1"),
    ]);
    logged(launch, false)
}

fn phone_test_command(action: &str, dest: &str) -> Command {
    cmd(
        "xcodebuild",
        &[
            action,
            "-project",
            "Journey/Journey.xcodeproj",
            "-scheme",
            "Journey",
            "-destination",
            dest,
            "-parallel-testing-enabled",
            "NO",
            "-derivedDataPath",
            "JourneyDD",
        ],
    )
}

fn phone_tests(dest: &str, selectors: &[String]) -> io::Result<()> {
    let mut test = phone_test_command("test", dest);
    test.args([
        "-resultBundlePath",
        "journey.xcresult",
        "-test-timeouts-enabled",
        "YES",
        "-default-test-execution-time-allowance",
        "300",
    ]);
    test.args(
        selectors
            .iter()
            .map(|id| format!("-only-testing:Checks/{id}")),
    );
    let result = logged(test, false);
    let export = logged(
        cmd(
            "xcrun",
            &[
                "xcresulttool",
                "export",
                "attachments",
                "--path",
                "journey.xcresult",
                "--output-path",
                "images",
            ],
        ),
        false,
    );
    // The first failing step is the useful one, even if it left no bundle.
    result?;
    export
}

// Use the generated project with its test host. No arguments or test paths
// come from worker text. Preserve the separate UI journey and its captures.
#[derive(Clone, Copy)]
enum HostedMode {
    BuildAndRun,
    RunBuilt,
}
impl HostedMode {
    fn action(self) -> &'static str {
        match self {
            Self::BuildAndRun => "test",
            Self::RunBuilt => "test-without-building",
        }
    }
}
fn app_tests(id: &str, mode: HostedMode) -> io::Result<()> {
    let dest = format!("platform=iOS Simulator,id={id}");
    let log = File::create("hosted.log")?;
    let status = cmd(
        "xcodebuild",
        &[
            mode.action(),
            "-project",
            "ios/BradOS/BradOS.xcodeproj",
            "-scheme",
            "BradOS",
            "-only-testing:BradOSTests",
            "-resultBundlePath",
            "hosted.xcresult",
            "-destination",
            &dest,
            "-derivedDataPath",
            "dd",
            "-clonedSourcePackagesDirPath",
            "SourcePackages",
            "-disableAutomaticPackageResolution",
            "-skipPackageUpdates",
            "-jobs",
            "3",
            "-parallel-testing-enabled",
            "NO",
            "CODE_SIGN_IDENTITY=-",
            EMULATOR_BUILD,
        ],
    )
    .stdin(Stdio::null())
    .stdout(log.try_clone()?)
    .stderr(log)
    .status()?;
    require(status.success(), "BradOSTests command failed")?;
    // Xcode interleaves app diagnostics with test output, even mid-line.
    // Use the result bundle for the exact simulator instead of parsing stdout.
    let summary: serde_json::Value = serde_json::from_slice(&output(&mut cmd(
        "xcrun",
        &[
            "xcresulttool",
            "get",
            "test-results",
            "summary",
            "--path",
            "hosted.xcresult",
        ],
    ))?)
    .map_err(Error::other)?;
    require(
        crate::factory::promotion::locked_mac::passes(&summary, id),
        "no successful BradOSTests execution",
    )?;
    writeln!(
        File::options().append(true).open("hosted.log")?,
        "\
BradOSTests result bundle passed {} tests on {id} with zero failures or skips",
        summary["passedTests"]
    )
}

// Only synthetic development requests. Never return request bodies, headers
// or query strings. An incomplete log cannot establish exactly-once behavior.
fn completion_counts(file: File) -> io::Result<String> {
    use std::io::BufRead;
    let mut counts = std::collections::BTreeMap::<String, (usize, usize)>::new();
    let mut input = io::BufReader::new(file.take(8 << 20));
    let mut line = String::new();
    while input.read_line(&mut line)? != 0 {
        if !line.ends_with('\n') {
            return Ok("incomplete".into());
        }
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&line) {
            if v["message"] == "HTTP request completed"
                && v["environment"] == "dev"
                && v["method"] == "PUT"
            {
                if let Some(id) = v["path"].as_str().and_then(|p| {
                    p.strip_prefix("/api/dev/workouts/")?
                        .strip_suffix("/complete")
                }) {
                    require(
                        !id.is_empty()
                            && id.len() <= 128
                            && id
                                .bytes()
                                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'),
                        "invalid synthetic id",
                    )?;
                    let (total, ok) = counts.entry(id.to_owned()).or_default();
                    *total += 1;
                    *ok += usize::from(matches!(v["status"].as_u64(), Some(200..=299)));
                    require(counts.len() <= 128, "too many completions")?;
                }
            }
        } else if line.contains("HTTP request completed") || line.contains("/complete") {
            return Ok("incomplete".into());
        }
        line.clear();
    }
    if input.into_inner().limit() == 0 {
        return Ok("incomplete".into());
    }
    Ok(serde_json::to_string(&counts)?)
}

// Return only status codes, never synthetic messages or request payloads.
fn critique_statuses(file: File) -> io::Result<Vec<u16>> {
    use std::io::BufRead;
    let mut statuses = Vec::new();
    for line in io::BufReader::new(file.take(8 << 20)).lines() {
        let Ok(v) = serde_json::from_str::<serde_json::Value>(&line?) else {
            continue;
        };
        if v["message"] == "HTTP request completed"
            && v["environment"] == "dev"
            && v["method"] == "POST"
            && v["path"]
                .as_str()
                .and_then(|path| {
                    path.strip_prefix("/api/dev/mealplans/")?
                        .strip_suffix("/critique")
                })
                .is_some_and(|id| !id.is_empty() && !id.contains('/'))
        {
            if let Some(code @ 100..=599) = v["status"].as_u64() {
                statuses.push(code as u16);
                if statuses.len() == 128 {
                    break;
                }
            }
        }
    }
    Ok(statuses)
}

fn image(path: &Path) -> io::Result<String> {
    let mut c = cmd("sips", &["-s", "format", "png", "-Z", "1200"]);
    c.arg(path).args(["--out", "scaled.png"]);
    logged(c, false)?;
    let bytes = fs::read("scaled.png")?;
    require(bytes.len() < 1 << 20, "oversized image")?;
    Ok(STANDARD.encode(bytes))
}
const GUEST_SHARE: &str = "/Volumes/My Shared Files";
const GUEST_WORK: &str = "/private/tmp/qa";

pub(super) fn main() -> io::Result<()> {
    run(GUEST_SHARE, GUEST_WORK, io::stdout())
}
pub(super) fn candidate() -> io::Result<()> {
    warm::diagnose(GUEST_SHARE, Path::new(GUEST_WORK))
}
pub(super) fn handoff() -> io::Result<()> {
    warm::handoff(Path::new(GUEST_WORK), GUEST_SHARE)
}
pub(super) fn finish() -> io::Result<()> {
    warm::finish(Path::new(GUEST_WORK), io::stdin(), io::stdout())
}

fn run(share: &str, work: &str, writer: impl Write) -> io::Result<()> {
    require(
        Path::new(share).join("job/source.tar.gz").is_file(),
        "not a QA guest",
    )?;
    fs::create_dir(work)?;
    std::env::set_current_dir(work)?;
    let batch = Path::new(share).join("job/Batch.json");
    match batch.symlink_metadata() {
        Ok(_) => return warm::run(share, &batch, writer),
        Err(e) if e.kind() == io::ErrorKind::NotFound => (),
        Err(e) => return Err(e),
    }
    let input = fs::read(Path::new(share).join("job/Journey.swift"))?;
    if let Some(mode) = native::Mode::requested(&input) {
        return run_native(share, mode, writer);
    }
    let mut bundles = Vec::new();
    let timing = Timing::new();
    let result = journey(share, &mut bundles, &timing);
    let evidence = collect(bundles, timing, result)?;
    serde_json::to_writer(writer, &evidence)?;
    Ok(())
}

fn run_native(share: &str, mode: native::Mode, writer: impl Write) -> io::Result<()> {
    let trace = Trace::default();
    let result = native_check(share, mode, &trace);
    let mut log = format!("native result {result:?}\nVM QA stages {}\n", trace.json());
    for name in ["offline-pins.log", "qa.log", "hosted.log"] {
        if let Ok(file) = File::open(name) {
            log.push_str(&format!("\n{name}\n"));
            log.push_str(&tail(file)?);
        }
    }
    serde_json::to_writer(
        writer,
        &Evidence {
            bundles: vec![],
            captures: [0, 0],
            passed: result.is_ok(),
            log,
            images: vec![],
            core: None,
            native: Some(mode),
        },
    )?;
    Ok(())
}

fn native_check(share: &str, mode: native::Mode, trace: &Trace) -> io::Result<()> {
    trace
        .run(Stage::Inputs, || prepare_app(share))
        .map_err(|e| Error::new(e.kind(), format!("prepare offline inputs: {e}")))?;
    let device = trace.run(Stage::Simulator, || {
        String::from_utf8(output(&mut cmd("xcrun", CREATE_PHONE))?).map_err(Error::other)
    })?;
    let id = device.trim();
    if mode == native::Mode::BuildForTesting {
        let dest = format!("platform=iOS Simulator,id={id}");
        let mut build = app_build(&dest, "3", "SourcePackages");
        build.args(["build-for-testing", "CODE_SIGNING_ALLOWED=NO"]);
        return trace.with_log(Stage::AppBuild, "qa.log", || logged(build, false));
    }
    let _backend = services(trace, || start_backend_for(""))?;
    trace.run(Stage::Simulator, || {
        logged(cmd("xcrun", &["simctl", "boot", id]), false)?;
        logged(cmd("xcrun", &["simctl", "bootstatus", id, "-b"]), false)
    })?;
    trace.with_log(Stage::Hosted, "hosted.log", || {
        app_tests(id, HostedMode::BuildAndRun)
    })
}

fn tail(mut file: File) -> io::Result<String> {
    use std::io::{Seek, SeekFrom};
    file.seek(SeekFrom::Start(
        file.metadata()?.len().saturating_sub(32768),
    ))?;
    let mut bytes = Vec::new();
    file.take(32768).read_to_end(&mut bytes)?;
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

fn collect(
    bundles: Vec<proof::Bundle>,
    timing: Timing,
    result: io::Result<()>,
) -> io::Result<Evidence> {
    timing.mark("journey_end");
    let mut images = Vec::new();
    if let Ok(first) = image(Path::new("initial.png")) {
        images.push(first);
    }
    let before = images.len();
    let paired = Path::new("Watch/project.yml").is_file();
    let mut counts = [0usize; 2];
    for (i, folder) in ["images", "watch-images"]
        .into_iter()
        .take(if paired { 2 } else { 1 })
        .enumerate()
    {
        let mut files: Vec<_> = fs::read_dir(folder)
            .into_iter()
            .flatten()
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                p.extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(|e| matches!(e, "png" | "jpg" | "jpeg" | "heic"))
            })
            .collect();
        files.sort();
        let limit = if paired { [4, 3][i] } else { 7 };
        for path in files.iter().take(limit) {
            if let Ok(pic) = image(path) {
                counts[i] += 1;
                images.push(pic)
            }
        }
    }
    let screenshots = timing.trace.run(Stage::Evidence, || {
        require(
            counts[0] > 0 && (!paired || counts[1] > 0),
            "missing journey screenshots",
        )
    });
    let mut log = format!("journey result {result:?}\n");
    log.push_str(&format!("VM QA stages {}\n", timing.trace.json()));
    log.push_str(&timing.entries.into_inner().unwrap_or_default());
    if let Ok(file) = File::open("offline-pins.log") {
        log.push_str(&tail(file)?);
    }
    if let Ok(file) = File::open("qa.log") {
        log.push_str(&tail(file)?);
    }
    if let Ok(attachments) = File::open("attachments.log") {
        log.push_str("\nUI attachments\n");
        log.push_str(&tail(attachments)?);
    }
    if paired {
        if let Ok(registration) = File::open("watch-registration.log") {
            log.push_str(&tail(registration)?);
        }
        log.push_str(&format!("\nPaired screenshots, after {before} startup image(s), {} iPhone then {} Watch. Both require .keepAlways attachments.\n",counts[0],counts[1]));
        if let Ok(watch) = File::open("watch.log") {
            log.push_str("\nWatch UI tests\n");
            log.push_str(&tail(watch)?);
        }
    }
    if let Ok(hosted) = File::open("hosted.log") {
        log.push_str("\nBradOSTests hosted suite\n");
        log.push_str(&tail(hosted)?);
    }
    if let Ok(api) = File::open("api.log") {
        let statuses = critique_statuses(File::open("api.log")?)?;
        if !statuses.is_empty() {
            log.push_str(&format!(
                "\nSynthetic meal critique POST statuses: {statuses:?}\n"
            ));
        }
        log.push_str(&format!(
            "\nWorkout completion requests [total,successful]: {}\n",
            completion_counts(api)?
        ));
    }
    Ok(Evidence {
        bundles,
        captures: counts,
        core: File::open("core.log").ok().map(tail).transpose()?,
        passed: result.is_ok() && screenshots.is_ok(),
        log,
        images,
        native: None,
    })
}

#[cfg(test)]
#[path = "guest/synthetic_warm.rs"]
mod synthetic_warm;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn critique_diagnostics_only_report_eligible_dev_statuses() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("requests");
        let mut f = File::create(&path).unwrap();
        writeln!(f, "partial").unwrap();
        for (method, env, id, status) in [
            ("POST", "dev", "first", 202),
            ("POST", "dev", "second", 409),
            ("GET", "dev", "first", 200),
            ("POST", "prod", "third", 200),
            ("POST", "dev", "bad/path", 200),
            ("POST", "dev", "fourth", 0),
        ] {
            writeln!(f,"{}",serde_json::json!({"message":"HTTP request completed","environment":env,"method":method,"path":format!("/api/dev/mealplans/{id}/critique"),"status":status,"body":"private text"})).unwrap();
        }
        assert_eq!(
            critique_statuses(File::open(path).unwrap()).unwrap(),
            vec![202, 409]
        );
    }

    #[test]
    fn counts_original_synthetic_workout_and_exposes_duplicates() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("api");
        let mut f = File::create(&path).unwrap();
        for (id, status, method) in [
            ("original", 200, "PUT"),
            ("other", 200, "PUT"),
            ("original", 200, "GET"),
        ] {
            writeln!(f,"{}",serde_json::json!({"environment":"dev","method":method,"path":format!("/api/dev/workouts/{id}/complete"),"message":"HTTP request completed","status":status})).unwrap();
        }
        let read = || completion_counts(File::open(&path).unwrap()).unwrap();
        assert_eq!(read(), r#"{"original":[1,1],"other":[1,1]}"#);
        writeln!(f,"{}",serde_json::json!({"environment":"dev","method":"PUT","path":"/api/dev/workouts/original/complete","message":"HTTP request completed","status":409})).unwrap();
        assert_eq!(read(), r#"{"original":[2,1],"other":[1,1]}"#);
        write!(f, "partial").unwrap();
        assert_eq!(read(), "incomplete");
    }

    #[test]
    fn unpinned_historical_project_uses_the_exact_offline_revision_only() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        fs::create_dir_all(root.join(LOCK).parent().unwrap()).unwrap();
        let project = root.join("ios/BradOS/project.yml");
        fs::write(&project, "legacy").unwrap();
        let hash = hex(b"legacy");
        let read = || swift_pins(root, root, &[&hash]);
        let raw=br#"{"pins":[{"identity":"other","state":{"revision":"unchanged"}},{"identity":"swiftlintplugins","state":{"revision":"ef7d692fc6706e8f5628e26bcafaefa445c58a97"}}]}"#;
        fs::write(root.join("Package.resolved"), raw).unwrap();
        let expected: serde_json::Value = serde_json::from_slice(raw).unwrap();
        let mut resolved: serde_json::Value = serde_json::from_slice(&read().unwrap()).unwrap();
        assert_eq!(resolved["pins"][1]["state"]["version"], "0.65.1");
        resolved["pins"][1]["state"]
            .as_object_mut()
            .unwrap()
            .remove("version");
        assert_eq!(resolved, expected);
        assert!(!root.join(LOCK).exists());
        fs::write(&project, "unrecognized").unwrap();
        assert!(read().unwrap_err().to_string().contains("Package.resolved"));
        fs::write(&project, "legacy").unwrap();
        fs::write(root.join(LOCK), "different").unwrap();
        assert!(read().is_err());
        fs::write(root.join(LOCK), raw).unwrap();
        assert_eq!(read().unwrap(), raw);
        fs::remove_file(root.join(LOCK)).unwrap();
        for bad in [
            "{}",
            "invalid",
            r#"{"pins":[]}"#,
            r#"{"pins":[{"identity":"swiftlintplugins","state":{"revision":"changed"}}]}"#,
        ] {
            fs::write(root.join("Package.resolved"), bad).unwrap();
            assert!(read().is_err());
        }
    }

    // Spawn a separate test process so the simulated guest never changes the
    // test runner's working directory, HOME or tool lookup.
    #[test]
    fn synthetic_guest() {
        if let Some(mode) = std::env::var_os("BRAD_TEST_GUEST_CHILD") {
            let root = std::env::current_dir().unwrap();
            if mode == "batch" {
                synthetic_warm::batch_child(&root, false);
                return;
            }
            let mut buffer = Vec::new();
            run(root.join("share").to_str().unwrap(), "work", &mut buffer).unwrap();
            let evidence: Evidence = serde_json::from_slice(&buffer).unwrap();
            if mode == "native" {
                fs::write(root.join("evidence.json"), buffer).unwrap();
                return;
            }
            assert!(evidence.passed, "{}", evidence.log);
            assert_eq!(evidence.images.len(), 3);
            for text in [
                "simctl install wrist dd/Build/Products/Debug-watchsimulator/Brad OS Watch.app",
                "simctl get_app_container wrist com.bradcarter.brad-os.watchkitapp app",
                "simctl launch wrist com.bradcarter.brad-os.watchkitapp",
                "platform=watchOS Simulator,id=wrist",
                "1 iPhone then 1 Watch",
                "watch.xcresult passed 72 tests on wrist",
                "journey.xcresult passed 72 tests on dummy",
            ] {
                assert!(evidence.log.contains(text), "{text}: {}", evidence.log);
            }
            let pair = watch::Pair::create("dummy").unwrap().unwrap();
            assert!(evidence
                .log
                .contains("registered and reachable before UI tests on attempt 1"));
            fs::write("defer-watch", "").unwrap();
            pair.register_with_delay(|_| {}).unwrap();
            assert!(fs::read_to_string("watch-registration.log")
                .unwrap()
                .contains("registered and reachable before UI tests on attempt 2"));
            fs::write("fail-watch", "").unwrap();
            assert!(pair
                .register_with_delay(|_| {})
                .unwrap_err()
                .to_string()
                .contains("registration unavailable"));
            assert_eq!(
                fs::read_to_string("watch-registration.log")
                    .unwrap()
                    .lines()
                    .count(),
                2
            );
            fs::write("wrong-watch-device", "").unwrap();
            assert!(pair.verify().is_err());
            fs::remove_file("wrong-watch-device").unwrap();
            pair.close().unwrap();
            assert!(fs::read_to_string("qa.log")
                .unwrap()
                .contains("simctl unpair pair"));
            fs::write("Journey/Checks/Journey.swift", "import XCTest").unwrap();
            assert!(watch::Pair::create("dummy").unwrap().is_none());
            assert!(evidence.log.contains("-only-testing:BradOSTests"));
            let app_commands: Vec<_> = evidence
                .log
                .lines()
                .filter(|line| line.contains("-scheme BradOS "))
                .collect();
            assert_eq!(app_commands.len(), 2);
            for command in app_commands {
                assert!(command.contains("BRAD_OS_SYNTHETIC_QA=NO"), "{command}");
                assert!(!command.contains("BRAD_OS_SYNTHETIC_QA=YES"));
            }
            assert!(evidence
                .log
                .contains("BradOSTests result bundle passed 72 tests"));
            assert!(app_tests("other", HostedMode::BuildAndRun).is_err());
            fs::write("malformed-hosted", "").unwrap();
            assert!(app_tests("dummy", HostedMode::BuildAndRun).is_err());
            fs::remove_file("malformed-hosted").unwrap();
            fs::write("empty-hosted", "").unwrap();
            assert!(app_tests("dummy", HostedMode::BuildAndRun)
                .unwrap_err()
                .to_string()
                .contains("no successful"));
            fs::write("fail-hosted", "").unwrap();
            assert!(app_tests("dummy", HostedMode::BuildAndRun)
                .unwrap_err()
                .to_string()
                .contains("command failed"));
            assert!(evidence
                .core
                .unwrap()
                .contains("swift test --package-path ios/BradOS/BradOSCore --jobs 3"));
            fs::remove_file("ios/BradOS/BradOS/GoogleService-Info.plist").unwrap();
            // Prepare extracts the kit again, so use a persistent failure flag.
            fs::write("reject-core", "").unwrap();
            assert!(journey(
                root.join("share").to_str().unwrap(),
                &mut Vec::new(),
                &Timing::new()
            )
            .unwrap_err()
            .to_string()
            .contains("BradOSCore tests failed"));
            assert!(evidence.log.contains("com.bradcarter.brad-os"));
            assert!(evidence.log.contains("-disableAutomaticPackageResolution"));
            assert!(evidence.log.contains("CODE_SIGN_IDENTITY=-"));
            assert!(!evidence.log.contains("CODE_SIGNING_ALLOWED=NO"));
            assert!(evidence.log.contains("-parallel-testing-enabled NO"));
            assert!(!evidence.log.contains("skipPackagePluginValidation"));
            assert!(
                fs::read_to_string("ios/BradOS/BradOS/GoogleService-Info.plist")
                    .unwrap()
                    .contains("demo-brad-factory")
            );
            fs::remove_file("ios/BradOS/BradOS/GoogleService-Info.plist").unwrap();
            fs::write("../share/kit/package-lock.json", "different").unwrap();
            assert!(prepare(root.join("share").to_str().unwrap()).is_err());
            assert!(logged(Command::new("absent-guest-utility"), false)
                .unwrap_err()
                .to_string()
                .contains("absent-guest-utility"));
            let mut test = Command::new("/bin/sh");
            test.args(["-c", "echo unique-failure; exit 44"]);
            let err = logged(test, false).unwrap_err().to_string();
            assert!(
                err.contains("44") && err.contains("sh") && !err.contains("unique-failure"),
                "{err}"
            );
            let mut exporter = cmd("xcrun", &["xcresulttool", "export", "attachments"]);
            exporter.args(["Dummy"]);
            logged(exporter, false).unwrap();
            assert!(fs::read_to_string("qa.log")
                .unwrap()
                .contains("unique-failure"));
            assert!(!fs::read_to_string("qa.log").unwrap().contains("Dummy"));
            assert!(fs::read_to_string("attachments.log")
                .unwrap()
                .contains("Dummy"));
            return;
        }
        let (_fixture, root) = synthetic_warm::fixture();
        let status = Command::new(std::env::current_exe().unwrap())
            .env("HOME", &root)
            .env("BRAD_TEST_GUEST_CHILD", "1")
            .current_dir(&root)
            .args([
                "--exact",
                "factory::vm::guest::tests::synthetic_guest",
                "--nocapture",
            ])
            .status()
            .unwrap();
        assert!(status.success());
        // The standard fixture deliberately perturbs the shared pin after its checks.
        fs::write(root.join("share/kit/package-lock.json"), "input").unwrap();
        synthetic_warm::write_plan(&root);
        let status = Command::new(std::env::current_exe().unwrap())
            .env("HOME", &root)
            .env("BRAD_TEST_GUEST_CHILD", "batch")
            .current_dir(&root)
            .args([
                "--exact",
                "factory::vm::guest::tests::synthetic_guest",
                "--nocapture",
            ])
            .status()
            .unwrap();
        assert!(status.success());
    }

    #[test]
    fn concurrent_fresh_native_guests_use_pinned_inputs_and_stop_with_a_missing_checkout() {
        let run = |mode: native::Mode, broken| {
            let (tmp, root) = synthetic_warm::fixture();
            fs::write(root.join("share/job/Journey.swift"), mode.payload()).unwrap();
            if broken {
                fs::remove_dir_all(root.join("fixture/SourcePackages/checkouts")).unwrap();
                assert!(Command::new("tar")
                    .current_dir(root.join("fixture"))
                    .args(["cf", "../share/kit/kit.tar", "."])
                    .status()
                    .unwrap()
                    .success());
            }
            let child = Command::new(std::env::current_exe().unwrap())
                .current_dir(&root)
                .env("BRAD_TEST_GUEST_CHILD", "native")
                .env("HOME", &root)
                .args(["--exact", "factory::vm::guest::tests::synthetic_guest"])
                .spawn()
                .unwrap();
            (tmp, root, child)
        };
        let read = |(_tmp, root, mut child): (tempfile::TempDir, PathBuf, std::process::Child)| {
            assert!(child.wait().unwrap().success());
            let evidence: Evidence =
                serde_json::from_reader(File::open(root.join("evidence.json")).unwrap()).unwrap();
            assert!(evidence.images.is_empty());
            assert!(evidence.bundles.is_empty());
            assert!(!root.join("work/Journey").exists());
            evidence
        };
        let compile = run(native::Mode::BuildForTesting, false);
        let hosted = run(native::Mode::BradOSTests, false);
        let build = read(compile);
        let test = read(hosted);
        let fresh = read(run(native::Mode::BuildForTesting, false));
        for evidence in [&build, &test, &fresh] {
            assert!(evidence.passed, "{}", evidence.log);
            assert!(evidence
                .log
                .contains("1 pinned checkouts, 0 binary artifacts"));
            for arg in [
                "-clonedSourcePackagesDirPath SourcePackages",
                "-disableAutomaticPackageResolution",
                "-skipPackageUpdates",
            ] {
                assert!(evidence.log.contains(arg), "{arg}: {}", evidence.log);
            }
        }
        assert_eq!(build.native, Some(native::Mode::BuildForTesting));
        assert!(build
            .log
            .contains("build-for-testing CODE_SIGNING_ALLOWED=NO"));
        assert!(!build.log.contains("hosted.log"));
        assert_eq!(test.native, Some(native::Mode::BradOSTests));
        assert!(test
            .log
            .contains("BradOSTests result bundle passed 1 tests"));
        let broken = read(run(native::Mode::BradOSTests, true));
        assert!(!broken.passed);
        assert!(broken
            .log
            .contains("missing or wrong pinned SwiftPM checkout firebase-ios-sdk"));
        assert!(!broken.log.contains("xcodebuild"));
        assert!(!broken.log.contains("simctl"));
    }
}
