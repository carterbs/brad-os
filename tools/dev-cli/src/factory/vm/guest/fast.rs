//! Build for a freshly created, stopped phone. Both the app and healthy
//! services are mandatory before installation. All paths run the same journey.
use super::*;
mod cache;
mod graph;
mod lint;
mod project;
#[cfg(test)]
mod tests;
mod widget;

fn plain(journey: &[u8], listing: &[u8]) -> bool {
    std::str::from_utf8(journey).is_ok_and(|s| {
        !s.lines()
            .any(|line| line.trim_start().starts_with("// factory-vm:"))
    }) && std::str::from_utf8(listing).is_ok_and(|s| {
        !s.is_empty()
            && !s
                .lines()
                .any(|name| Path::new(name).file_name().is_some_and(|n| n == ".nvmrc"))
    })
}

pub(super) fn eligible(share: &str) -> io::Result<bool> {
    let job = Path::new(share).join("job");
    let journey = fs::read(job.join("Journey.swift"))?;
    // Check the read-only archive before touching the simulator. Core test
    // jobs must run their wrapper successfully before starting any services.
    let members = output(
        Command::new("/usr/bin/tar")
            .arg("tf")
            .arg(job.join("source.tar.gz")),
    )?;
    Ok(plain(&journey, &members))
}

fn recheck(trace: &Trace, probe: impl FnOnce() -> bool) -> io::Result<()> {
    trace.run(Stage::BackendRecheck, || {
        require(
            probe(),
            "guest service health check failed before installation",
        )
    })
}

fn schedule<B: Send>(
    create: impl FnOnce() -> io::Result<String> + Send,
    prepare: impl FnOnce() -> io::Result<()>,
    services: impl FnOnce() -> io::Result<B> + Send,
    build_and_boot: impl FnOnce(&str) -> io::Result<()>,
    health: impl FnOnce() -> io::Result<()>,
) -> io::Result<(String, B)> {
    std::thread::scope(|scope| {
        let device = scope.spawn(create);
        prepare()?;
        // Do not wait for device creation to launch the services.
        let startup = scope.spawn(services);
        let built = device
            .join()
            .map_err(|_| Error::other("phone creation interrupted"))
            .and_then(|r| r)
            .and_then(|id| {
                build_and_boot(id.trim())?;
                Ok(id)
            });
        let joined = startup
            .join()
            .map_err(|_| Error::other("backend startup interrupted"));
        let id = built?;
        let backend = joined??;
        health()?;
        Ok((id, backend))
    })
}

fn phone_build(dest: &str, native: bool) -> Command {
    let mut build = app_build(
        dest,
        "4",
        if native {
            "FactoryPackages"
        } else {
            "SourcePackages"
        },
    );
    build.args([
        "ENABLE_DEBUG_DYLIB=NO",
        "ARCHS=arm64",
        "COMPILER_INDEX_STORE_ENABLE=NO",
        "GCC_GENERATE_DEBUGGING_SYMBOLS=NO",
        "SWIFT_ENABLE_EXPLICIT_MODULES=YES",
        "CLANG_ENABLE_EXPLICIT_MODULES=YES",
    ]);
    if native {
        build.args([
            "BRAD_BATCH_BradOSWidget=1","BRAD_BATCH_BradOSWatch=1",
            "BRAD_BATCH_FirebaseCoreInternal=1","BRAD_BATCH_BradOSCore=2",
            "OTHER_SWIFT_FLAGS=$(inherited) -driver-batch-count $(BRAD_BATCH_$(TARGET_NAME):default=4)",
        ]);
    }
    build.arg("build");
    build
}

fn create() -> io::Result<String> {
    // No tool lookup in the working directory while its archives are unpacked.
    let mut create = Command::new("/usr/bin/xcrun");
    create
        .current_dir("/")
        .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
        .args(CREATE_PHONE);
    let device = String::from_utf8(output(&mut create)?).map_err(Error::other)?;
    require(
        device.trim().len() == 36
            && device
                .trim()
                .bytes()
                .all(|b| b.is_ascii_hexdigit() || b == b'-'),
        "invalid simulator ID",
    )?;
    Ok(device)
}

pub(super) fn start(share: &str, timing: &Timing) -> io::Result<(String, batched::Backend)> {
    schedule(
        || timing.trace.run(Stage::Simulator, create),
        || {
            timing.trace.run(Stage::Inputs, || prepare(share))?;
            require(
                !Path::new(".nvmrc").try_exists()?,
                "unexpected Core test inputs",
            )?;
            timing.trace.run(Stage::BackendCompile, compile_backend)?;
            timing.mark("typescript");
            Ok(())
        },
        || {
            let backend = timing.trace.run(Stage::BackendReady, start_backend)?;
            timing.mark("services");
            Ok(backend)
        },
        |id| {
            let start = Instant::now();
            timing.mark("build_start");
            let native = project::install()?;
            timing.mark(if native { "native" } else { "swiftpm" });
            let dest = format!("platform=iOS Simulator,id={id}");
            timing.trace.with_log(Stage::AppBuild, "qa.log", || {
                logged(phone_build(&dest, native), false)
            })?;
            timing.mark("build_end");
            timing.record("cold_build", start.elapsed());
            if native {
                project::verify()?;
            }
            timing.trace.run(Stage::Simulator, || {
                logged(cmd("xcrun", &["simctl", "boot", id]), false)?;
                logged(cmd("xcrun", &["simctl", "bootstatus", id]), false)
            })?;
            timing.mark("booted");
            Ok(())
        },
        || recheck(&timing.trace, healthy),
    )
}
