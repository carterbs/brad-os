//! Reuse one app build. Each journey gets new simulator devices, backend,
//! test runner and evidence.
use super::*;
use crate::factory::vm::batch::{BatchPlan, BatchReply, Scenario, ScenarioReply, MAX_PLAN};

const SCENARIO_DIRS: &[&str] = &[
    "Journey",
    "JourneyDD",
    "Watch",
    "WatchDD",
    "otel",
    "images",
    "watch-images",
    "journey.xcresult",
    "watch.xcresult",
    "hosted.xcresult",
];
const SCENARIO_FILES: &[&str] = &[
    "qa.log",
    "api.log",
    "attachments.log",
    "watch.log",
    "watch-registration.log",
    "hosted.log",
    "initial.png",
    "scaled.png",
    "explore-phone",
    "reset-request",
    "reset-ready",
];

fn remove(work: &Path, name: &str, dir: bool) -> io::Result<()> {
    let path = work.join(name);
    match path.symlink_metadata() {
        Ok(meta) if dir && meta.is_dir() => fs::remove_dir_all(path),
        Ok(_) => fs::remove_file(path),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    }
}

fn clear_scenario(work: &Path) -> io::Result<()> {
    for name in SCENARIO_DIRS {
        remove(work, name, true)?;
    }
    for name in SCENARIO_FILES {
        remove(work, name, false)?;
    }
    Ok(())
}

fn clean_inputs() -> io::Result<()> {
    let work = Path::new(".");
    clear_scenario(work)?;
    remove(work, "core.log", false)?;
    remove(work, "dd", true)
}

fn plan(input: impl Read) -> io::Result<BatchPlan> {
    let mut bytes = Vec::new();
    input.take((MAX_PLAN + 1) as u64).read_to_end(&mut bytes)?;
    require(bytes.len() <= MAX_PLAN, "oversized guest batch plan")?;
    let plan: BatchPlan = serde_json::from_slice(&bytes)?;
    plan.validate()?;
    for scenario in &plan.scenarios {
        require(
            scenario.swift.as_bytes() != explore::SOURCE,
            "diagnostic journey cannot produce batch evidence",
        )?;
    }
    Ok(plan)
}

struct Devices {
    phone: String,
    pair: Option<watch::Pair>,
}

fn simctl(args: &[&str]) -> io::Result<()> {
    logged(cmd("xcrun", args), false)
}

impl Devices {
    fn start() -> io::Result<Self> {
        let raw =
            String::from_utf8(output(&mut cmd("xcrun", CREATE_PHONE))?).map_err(Error::other)?;
        let phone = raw.trim().to_owned();
        require(!phone.is_empty(), "missing candidate phone simulator")?;
        let pair = watch::Pair::create(&phone)?;
        simctl(&["simctl", "boot", &phone])?;
        if let Some(pair) = &pair {
            pair.boot()?;
        }
        Ok(Self { phone, pair })
    }

    fn close(&self) -> io::Result<()> {
        if let Some(pair) = &self.pair {
            pair.close()?;
        }
        simctl(&["simctl", "shutdown", &self.phone])?;
        simctl(&["simctl", "delete", &self.phone])
    }
}

fn build(dest: &str, action: &str, trace: &Trace) -> io::Result<()> {
    trace.with_log(Stage::AppBuild, "qa.log", || {
        let mut build = app_build(dest, "3", "SourcePackages");
        build.arg(action);
        logged(build, false)
    })
}

fn scenario(
    input: &Scenario,
    timing: Timing,
    build_action: Option<&str>,
) -> io::Result<ScenarioReply> {
    timing
        .trace
        .run(Stage::Inputs, || prepare_journey(input.swift.as_bytes()))?;
    let devices = timing.trace.run(Stage::Simulator, Devices::start)?;
    let dest = format!("platform=iOS Simulator,id={}", devices.phone);
    if let Some(action) = build_action {
        build(&dest, action, &timing.trace)?;
    }
    timing.trace.run(Stage::Simulator, || {
        simctl(&["simctl", "bootstatus", &devices.phone, "-b"])
    })?;
    let backend = timing.trace.run(Stage::BackendReady, start_backend)?;
    let mut bundles = Vec::new();
    let result = (|| {
        if let Some(fixture) = fixture::read(&input.swift)? {
            timing
                .trace
                .run(Stage::Fixture, || fixture.seed(fixture::request))?;
        }
        launch_journey(&devices.phone, devices.pair.as_ref(), &timing)?;
        JourneyRun {
            phone: &devices.phone,
            destination: &dest,
            pair: devices.pair.as_ref(),
            swift: &input.swift,
            selectors: &input.selectors,
            hosted: HostedMode::RunBuilt,
        }
        .tests(&mut bundles, &timing)
    })();
    timing.trace.run(Stage::Teardown, || {
        let phone = devices.close();
        let services = backend.stop();
        phone?;
        services
    })?;
    let mut evidence = collect(bundles, timing, result)?;
    // A batch may continue after an unrelated scenario setup failure. Only
    // results that reached Xcode's UI tests can carry the shared Core proof.
    if evidence
        .core
        .as_ref()
        .is_some_and(|core| !core_retry::passed(core, &evidence.log))
    {
        evidence.core = None;
    }
    Ok(ScenarioReply {
        issue: input.issue,
        evidence,
    })
}

pub(super) fn run(share: &str, path: &Path, writer: impl Write) -> io::Result<()> {
    require(
        path.symlink_metadata()?.is_file(),
        "invalid batch plan file",
    )?;
    let plan = plan(File::open(path)?)?;
    let timing = Timing::new();
    timing.trace.run(Stage::Inputs, || {
        prepare_app(share)?;
        clean_inputs()
    })?;
    execute(plan, timing, false, writer)
}

fn execute(plan: BatchPlan, timing: Timing, prebuilt: bool, writer: impl Write) -> io::Result<()> {
    if plan.brados_core {
        require(
            Path::new(".nvmrc").is_file(),
            "missing candidate Core inputs",
        )?;
        timing.trace.with_log(Stage::Core, "core.log", core_tests)?;
    }
    if !prebuilt {
        timing.trace.run(Stage::BackendCompile, compile_backend)?;
    }
    let hosted = plan
        .scenarios
        .iter()
        .any(|s| hosted_requested(s.swift.as_bytes()));
    let mut setup = Some(timing);
    let mut scenarios = Vec::with_capacity(plan.scenarios.len());
    for input in &plan.scenarios {
        let (timing, action) = if let Some(first) = setup.take() {
            (
                first,
                (!prebuilt).then_some(if hosted { "build-for-testing" } else { "build" }),
            )
        } else {
            clear_scenario(Path::new("."))?;
            (Timing::new(), None)
        };
        if action.is_none() {
            timing.mark("batch_app_reused");
        }
        scenarios.push(scenario(input, timing, action)?);
    }
    serde_json::to_writer(writer, &BatchReply { scenarios })?;
    Ok(())
}

fn request_handoff(work: &Path) -> io::Result<()> {
    let running = work.join("candidate-diagnostic");
    let handoff = work.join("candidate-handoff");
    require(
        running.symlink_metadata()?.is_file()
            && work.join("explore-phone").symlink_metadata()?.is_file()
            && !handoff.try_exists()?
            && !work.join("candidate-ready").try_exists()?,
        "no active candidate diagnostic runner",
    )?;
    // Competing requests cannot both consume the running marker.
    fs::rename(running, handoff)
}

pub(super) fn handoff(work: &Path, share: &str) -> io::Result<()> {
    require(
        fs::read(Path::new(share).join("job/Journey.swift"))? == explore::SOURCE,
        "not a candidate diagnostic guest",
    )?;
    request_handoff(work)
}

fn ready(work: &Path) -> io::Result<()> {
    let ready = work.join("candidate-ready");
    require(!ready.try_exists()?, "candidate handoff already completed")?;
    fs::rename(work.join("candidate-handoff"), ready)
}

fn consume_ready(work: &Path) -> io::Result<()> {
    let ready = work.join("candidate-ready");
    require(
        ready.symlink_metadata()?.is_file(),
        "candidate handoff is unavailable",
    )?;
    fs::remove_file(ready)
}

pub(super) fn diagnose(share: &str, work: &Path) -> io::Result<()> {
    require(
        fs::read(Path::new(share).join("job/Journey.swift"))? == explore::SOURCE,
        "not a candidate diagnostic guest",
    )?;
    fs::create_dir(work)?;
    std::env::set_current_dir(work)?;
    let timing = Timing::new();
    timing.trace.run(Stage::Inputs, || {
        prepare_app(share)?;
        clean_inputs()?;
        prepare_journey(explore::SOURCE)
    })?;
    timing.trace.run(Stage::BackendCompile, compile_backend)?;
    let devices = timing.trace.run(Stage::Simulator, Devices::start)?;
    require(
        devices.pair.is_none(),
        "unexpected candidate diagnostic watch pair",
    )?;
    let dest = format!("platform=iOS Simulator,id={}", devices.phone);
    // The worker may request hosted checks after mapping real screens.
    build(&dest, "build-for-testing", &timing.trace)?;
    timing.trace.run(Stage::Simulator, || {
        simctl(&["simctl", "bootstatus", &devices.phone, "-b"])
    })?;
    let backend = timing.trace.run(Stage::BackendReady, start_backend)?;
    launch_journey(&devices.phone, None, &timing)?;
    let backend = batched::drive_candidate(&devices.phone, &dest, backend, &timing.trace)?;
    timing.trace.run(Stage::Teardown, || {
        let phone = devices.close();
        let services = backend.stop();
        phone?;
        services?;
        clear_scenario(Path::new("."))?;
        ready(Path::new("."))
    })?;
    eprintln!("VM QA warm diagnostic stages {}", timing.trace.json());
    Ok(())
}

pub(super) fn finish(work: &Path, reader: impl Read, writer: impl Write) -> io::Result<()> {
    let plan = plan(reader)?;
    consume_ready(work)?;
    std::env::set_current_dir(work)?;
    execute(plan, Timing::new(), true, writer)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn handoff_requires_a_running_candidate_and_is_consumed_once() {
        let dir = tempfile::tempdir().unwrap();
        let work = dir.path();
        assert!(consume_ready(work).is_err());
        assert!(request_handoff(work).is_err());
        fs::write(work.join("candidate-diagnostic"), b"").unwrap();
        assert!(request_handoff(work).is_err());
        fs::write(work.join("explore-phone"), b"assigned").unwrap();
        request_handoff(work).unwrap();
        assert!(request_handoff(work).is_err());
        assert!(consume_ready(work).is_err());
        ready(work).unwrap();
        assert!(request_handoff(work).is_err());
        consume_ready(work).unwrap();
        assert!(consume_ready(work).is_err());
    }

    #[test]
    fn renewed_scenarios_drop_every_old_runner_result_and_keep_app_and_core() {
        let dir = tempfile::tempdir().unwrap();
        let work = dir.path();
        for name in SCENARIO_DIRS {
            let path = work.join(name);
            fs::create_dir(&path).unwrap();
            fs::write(path.join("old"), "first scenario").unwrap();
        }
        for name in SCENARIO_FILES.iter().chain(&["core.log", "dd"]) {
            fs::write(work.join(name), "original").unwrap();
        }
        clear_scenario(work).unwrap();
        clear_scenario(work).unwrap();
        for name in SCENARIO_DIRS.iter().chain(SCENARIO_FILES) {
            assert!(!work.join(name).exists(), "retained {name}");
        }
        for name in ["core.log", "dd"] {
            assert_eq!(fs::read(work.join(name)).unwrap(), b"original");
        }
    }

    #[test]
    fn guest_plan_refuses_diagnostic_sources_and_trailing_junk() {
        let mut batch = BatchPlan {
            brados_core: false,
            scenarios: vec![Scenario {
                issue: 1,
                selectors: vec!["Acceptance/testToday".into()],
                swift: "import XCTest".into(),
            }],
        };
        assert_eq!(
            plan(serde_json::to_vec(&batch).unwrap().as_slice()).unwrap(),
            batch
        );
        batch.scenarios[0].swift = String::from_utf8(explore::SOURCE.to_vec()).unwrap();
        assert!(plan(serde_json::to_vec(&batch).unwrap().as_slice()).is_err());
        assert!(plan(&b"{bad}"[..]).is_err());
        assert!(plan(vec![b' '; MAX_PLAN + 1].as_slice()).is_err());
    }
}
