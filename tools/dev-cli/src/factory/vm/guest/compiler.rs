//! The only cross-worker compiler inputs come from the sealed VM template.
//! Each run consumes its own APFS clone. No worker has a write-back path.
use super::*;

const CACHE: &str = "CompilationCache.noindex";
const DD: &str = "dd";

// Diagnostic only. A populated seed alone cannot establish compiler reuse.
pub(super) fn replays(reader: impl Read) -> Option<(usize, usize)> {
    use std::io::{BufRead, BufReader};
    // Xcode 26.5 emits several diagnostic lines for a single miss.
    // Use its per-build totals instead of counting individual remarks.
    BufReader::new(reader)
        .lines()
        .map_while(Result::ok)
        .find_map(|line| {
            let (hits, rest) = line.trim().strip_prefix("note: ")?.split_once(" hits / ")?;
            let (tasks, _) = rest.split_once(" cacheable tasks")?;
            let hits = hits.parse::<usize>().ok()?;
            Some((hits, tasks.parse::<usize>().ok()?.checked_sub(hits)?))
        })
}

fn seed_path() -> io::Result<PathBuf> {
    Ok(
        PathBuf::from(std::env::var_os("HOME").ok_or(Error::other("missing home"))?)
            .join("Library/BradOSCompilerSeed"),
    )
}

fn recipe(kit: &Path) -> io::Result<String> {
    let mut h = Sha256::new();
    for name in ["factory-vm", "Package.resolved", "package-lock.json"] {
        h.update(Sha256::digest(fs::read(kit.join(name))?));
    }
    h.update(output(&mut cmd("xcodebuild", &["-version"]))?);
    Ok(format!("{:x}", h.finalize()))
}

fn nonempty(dir: &Path) -> bool {
    dir.symlink_metadata().is_ok_and(|m| m.is_dir())
        && fs::read_dir(dir).is_ok_and(|mut items| matches!(items.next(), Some(Ok(_))))
}

fn seal(dd: &Path, seed: &Path, version: &str) -> io::Result<()> {
    let cas = dd.join(CACHE);
    require(nonempty(&cas), "Xcode produced no compiler cache")?;
    fs::create_dir(seed)?;
    fs::rename(cas, seed.join(CACHE))?;
    fs::write(seed.join("recipe"), version)
}

fn activate(seed: &Path, dd: &Path, version: &str) -> bool {
    let cas = seed.join(CACHE);
    seed.symlink_metadata().is_ok_and(|m| m.is_dir())
        && fs::read_to_string(seed.join("recipe")).is_ok_and(|v| v == version)
        && nonempty(&cas)
        && fs::create_dir(dd).is_ok()
        && fs::rename(cas, dd.join(CACHE)).is_ok()
}

pub(super) fn restore(share: &str) -> bool {
    seed_path().is_ok_and(|seed| {
        seed.is_dir()
            && recipe(&Path::new(share).join("kit"))
                .is_ok_and(|v| activate(&seed, Path::new(DD), &v))
    })
}

pub(super) fn run_build(
    dd: &Path,
    warm: bool,
    mut build: impl FnMut(bool) -> io::Result<()>,
) -> io::Result<bool> {
    match build(warm) {
        Ok(()) => Ok(warm),
        Err(e) if !warm => Err(e),
        Err(_) => {
            // Quarantine the failed build inside this clone. Never suppress
            // a second error or copy failed output into the template.
            fs::rename(dd, dd.with_file_name("failed-seeded-build"))?;
            build(false)?;
            Ok(false)
        }
    }
}

// Provisioning only. The operator supplies a trusted export on a read-only
// share. This mode never boots a simulator or executes a worker journey.
pub(in crate::factory::vm) fn prime() -> io::Result<()> {
    require(
        std::env::var_os(ENV).is_none(),
        "not available in a worker lease",
    )?;
    provision(
        "/Volumes/My Shared Files",
        Path::new("/private/tmp/qa"),
        &seed_path()?,
    )
}

fn provision(share: &str, work: &Path, seed: &Path) -> io::Result<()> {
    let marker = Path::new(share).join("job/prime.sha256");
    let archive = Path::new(share).join("job/source.tar.gz");
    require(
        marker.is_file() && !seed.try_exists()?,
        "requires a pristine offline template and operator export",
    )?;
    require(
        fs::read_to_string(marker)?.trim() == hex(&fs::read(archive)?),
        "unexpected template source",
    )?;
    let parent = std::env::current_dir()?;
    fs::create_dir(work)?;
    std::env::set_current_dir(work)?;
    prepare_source(share)?;
    let identity = recipe(&Path::new(share).join("kit"))?;
    logged(
        app_xcodebuild("build", "generic/platform=iOS Simulator", true),
        false,
    )?;
    seal(Path::new(DD), seed, &identity)?;
    std::env::set_current_dir(parent)?;
    fs::remove_dir_all(work)?;
    println!("Compiler seed {identity}");
    Ok(())
}

#[cfg(test)]
pub(super) fn exercise_provisioning(root: &Path) {
    std::env::set_var(ENV, "test");
    assert!(client(vec!["--prime-compiler-cache".to_owned()]).is_err());
    std::env::remove_var(ENV);
    let share = root.join("share");
    let input = share.to_str().unwrap();
    let work = root.join("provision");
    let seed = seed_path().unwrap();
    let job = share.join("job");
    let marker = job.join("prime.sha256");
    fs::write(share.join("kit/factory-vm"), "synthetic").unwrap();
    assert!(provision(input, &work, &seed).is_err());
    fs::write(&marker, "wrong").unwrap();
    assert!(provision(input, &work, &seed).is_err());
    assert!(!work.exists());
    fs::write(&marker, hex(&fs::read(job.join("source.tar.gz")).unwrap())).unwrap();
    provision(input, &work, &seed).unwrap();
    assert!(!work.exists());
    assert!(provision(input, &work, &seed).is_err());
    assert!(!seed.join("Build").exists());
    fs::create_dir(&work).unwrap();
    std::env::set_current_dir(&work).unwrap();
    fs::copy(root.join("fixture/xcodebuild"), "xcodebuild").unwrap();
    fs::write(share.join("kit/factory-vm"), "other").unwrap();
    assert!(!restore(input));
    fs::write(share.join("kit/factory-vm"), "synthetic").unwrap();
    assert!(restore(input));
    assert_eq!(
        fs::read_to_string("dd/CompilationCache.noindex/probe")
            .unwrap()
            .trim(),
        "cached"
    );
    assert!(!restore(input));
    std::env::set_current_dir(root).unwrap();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_cas_moves_from_template_to_a_fresh_build() {
        let root = tempfile::tempdir().unwrap();
        let work = root.path().join("dd");
        let seed = root.path().join("seed");
        let cas = work.join(CACHE);
        fs::create_dir_all(&cas).unwrap();
        fs::write(cas.join("actions"), "baseline").unwrap();
        fs::write(work.join("build.db"), "private").unwrap();
        assert!(seal(&work, &seed, "recipe").is_ok());
        assert!(!seed.join("build.db").exists());
        assert!(!activate(&seed, &work, "recipe"));
        let next = root.path().join("next");
        assert!(!activate(&seed, &next, "changed"));
        assert!(!next.exists());
        assert!(activate(&seed, &next, "recipe"));
        assert!(!activate(&seed, &next, "recipe"));
        assert_eq!(
            fs::read(next.join(CACHE).join("actions")).unwrap(),
            b"baseline"
        );
        assert!(!next.join("build.db").exists());
        assert!(!seed.join(CACHE).exists());
    }

    #[test]
    fn incomplete_or_symlinked_seed_is_a_miss() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let dd = root.join("dd");
        let seed = root.join("seed");
        let next = root.join("next");
        assert!(!activate(&seed, &next, "recipe"));
        assert!(seal(&dd, &seed, "recipe").is_err());
        fs::create_dir_all(dd.join(CACHE)).unwrap();
        assert!(seal(&dd, &seed, "recipe").is_err());
        fs::create_dir(&seed).unwrap();
        fs::write(seed.join("recipe"), "recipe").unwrap();
        std::os::unix::fs::symlink(&dd, seed.join(CACHE)).unwrap();
        assert!(!activate(&seed, &next, "recipe"));
        assert!(!next.exists());
        fs::write(dd.join(CACHE).join("sample"), "ok").unwrap();
        assert!(seal(&dd, &seed, "recipe").is_err());
    }

    #[test]
    fn cached_build_keeps_module_scans_and_rebuilds_on_failure() {
        let root = tempfile::tempdir().unwrap();
        let dd = root.path().join("dd");
        fs::create_dir(&dd).unwrap();
        let mut calls = vec![];
        let mut build = |warm: bool| {
            calls.push(warm);
            if warm {
                Err(Error::other("bad cache"))
            } else {
                Ok(())
            }
        };
        assert!(!run_build(&dd, true, &mut build).unwrap());
        assert_eq!(calls, [true, false]);
        assert!(!dd.exists());
        assert!(run_build(&dd, true, |_| Ok(())).unwrap());
        assert!(run_build(&dd, false, |_| Err(Error::other("real error"))).is_err());
        let args = app_xcodebuild("build", "test", true);
        let flags: Vec<_> = args.get_args().map(|v| v.to_str().unwrap()).collect();
        assert!(flags.contains(&"COMPILATION_CACHE_ENABLE_CACHING=YES"));
        assert!(!flags.contains(&"SWIFT_ENABLE_EXPLICIT_MODULES=NO"));
        assert!(flags.contains(&"-showBuildTimingSummary"));
        assert!(flags.contains(&"ARCHS=arm64"));
    }

    #[test]
    fn replay_counts_exclude_flags_and_non_cache_diagnostics() {
        let log = b"note: Local cache miss for key: abc\nnote: Replay cache miss\nCompilationCacheMetrics\nnote: 553 hits / 560 cacheable tasks (99%)\n";
        assert_eq!(replays(&log[..]), Some((553, 7)));
        for bad in [
            "",
            "note: 3 hits / 2 cacheable tasks (100%)",
            "note: 1 hits / 3 other tasks",
        ] {
            assert_eq!(replays(bad.as_bytes()), None);
        }
        assert_eq!(
            replays("note: 0 hits / 560 cacheable tasks (0%)".as_bytes()),
            Some((0, 560))
        );
    }
}
