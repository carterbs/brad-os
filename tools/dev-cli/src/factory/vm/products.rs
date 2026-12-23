//! Only this lease's worker can consume its own untrusted build output.
//! The host never extracts it, executes it or interprets it as evidence.
use super::*;
use std::io::Seek;

pub(super) const ARCHIVE: &str = "simulator-apps.tar.gz";
pub(super) const PHONE: &str = "dd/Build/Products/Debug-iphonesimulator/Brad OS.app";
pub(super) const WATCH: &str = "dd/Build/Products/Debug-watchsimulator/Brad OS Watch.app";
pub(super) const LIMIT: u64 = 128 << 20;

#[derive(Serialize, Deserialize)]
pub(super) enum Report {
    Built(String),
    Restored,
}

// Owned by one serial broker loop. The anonymous file disappears on exit
// (including executor crashes) and has no path that another lease can look up.
#[derive(Default)]
pub(super) struct Cache(Option<(String, String, File)>);
impl Cache {
    pub(super) fn save(&mut self, source: &str, pool: &str, file: File) {
        self.0 = Some((source.to_owned(), pool.to_owned(), file));
    }

    pub(super) fn stage(&mut self, job: &Path, source: &str, pool: &str) -> io::Result<bool> {
        let Some((prior, version, file)) = &mut self.0 else {
            return Ok(false);
        };
        if prior != source || version != pool {
            return Ok(false);
        }
        file.rewind()?;
        let mut copy = tempfile::NamedTempFile::new_in(job)?;
        io::copy(file, &mut copy)?;
        copy.persist(job.join(ARCHIVE))?;
        Ok(true)
    }
}

pub(super) fn digest(file: &mut File) -> io::Result<String> {
    file.rewind()?;
    let mut digest = Sha256::new();
    let size = io::copy(&mut file.take(LIMIT + 1), &mut digest)?;
    require((1..=LIMIT).contains(&size), "invalid product size")?;
    Ok(format!("{:x}", digest.finalize()))
}

pub(super) fn receive(
    root: &Path,
    stream: impl Read,
    expected: &str,
    limit: u64,
) -> io::Result<File> {
    let mut file = tempfile::tempfile_in(root)?;
    require(
        io::copy(&mut stream.take(limit + 1), &mut file)? <= limit,
        "oversized products",
    )?;
    // Compare against the digest taken before the UI journey, so a failed
    // or truncated transfer cannot be mistaken for a complete archive.
    require(digest(&mut file)? == expected, "changed build products")?;
    Ok(file)
}

// The following functions run inside the fresh disposable guest only.
fn tar(dir: &Path, action: &str, archive: &Path) -> io::Result<()> {
    let status = Command::new("/usr/bin/tar")
        .current_dir(dir)
        .arg(action)
        .arg(archive)
        .args([PHONE, WATCH])
        .env("COPYFILE_DISABLE", "1")
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()?;
    require(status.success(), "app bundle archive failed")
}

fn package(work: &Path) -> io::Result<String> {
    let archive = work.join(ARCHIVE);
    tar(work, "-czf", &archive)?;
    digest(&mut File::open(archive)?)
}

fn unpack_apps(work: &Path, job: &Path, valid: impl Fn(&Path) -> bool) -> io::Result<()> {
    let staging = tempfile::tempdir_in(work)?;
    tar(staging.path(), "-xzf", &job.join(ARCHIVE))?;
    for app in [PHONE, WATCH] {
        let bundle = staging.path().join(app);
        require(
            bundle.symlink_metadata()?.is_dir() && valid(&bundle),
            "bad simulator bundle",
        )?;
    }
    fs::rename(staging.path().join("dd"), work.join("dd"))
}

fn signed(bundle: &Path) -> bool {
    Command::new("/usr/bin/codesign")
        .args(["--verify", "--deep"])
        .arg(bundle)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

pub(super) fn prepare(
    job: &Path,
    build: impl FnOnce() -> io::Result<()>,
) -> io::Result<Option<Report>> {
    prepare_in(&std::env::current_dir()?, job, signed, build)
}

fn prepare_in(
    work: &Path,
    job: &Path,
    valid: impl Fn(&Path) -> bool,
    build: impl FnOnce() -> io::Result<()>,
) -> io::Result<Option<Report>> {
    if job.join(ARCHIVE).is_file() && unpack_apps(work, job, valid).is_ok() {
        return Ok(Some(Report::Restored));
    }
    build()?;
    Ok(package(work).ok().map(Report::Built))
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn only_the_same_lease_source_and_pool_can_stage_a_copy() {
        let pool = tempfile::tempdir().unwrap();
        let job = tempfile::tempdir().unwrap();
        let mut cache = Cache::default();
        let input = b"opaque archive, never extracted on the host";
        let entry = receive(pool.path(), input.as_slice(), &hex(input), 100).unwrap();
        cache.save("source", "pool", entry);
        let stage = |cache: &mut Cache, source: &str, version: &str| {
            cache.stage(job.path(), source, version).unwrap()
        };
        assert!(!stage(&mut Cache::default(), "source", "pool"));
        assert!(!stage(&mut cache, "other", "pool"));
        assert!(!stage(&mut cache, "source", "changed"));
        assert!(stage(&mut cache, "source", "pool"));
        let file = job.path().join(ARCHIVE);
        assert_eq!(fs::read(&file).unwrap(), input);
        fs::write(&file, "changed by the copy owner").unwrap();
        assert!(stage(&mut cache, "source", "pool"));
        assert_eq!(fs::read(&file).unwrap(), input);
        assert_eq!(fs::read_dir(job.path()).unwrap().count(), 1);
        assert_eq!(fs::read_dir(pool.path()).unwrap().count(), 0);
        drop(cache);
        assert!(!stage(&mut Cache::default(), "source", "pool"));
    }

    #[test]
    fn reject_nonmatching_partial_empty_and_oversized_streams() {
        let pool = tempfile::tempdir().unwrap();
        let data = b"data";
        let accept = |bytes: &[u8], digest: String| {
            receive(pool.path(), Cursor::new(bytes), &digest, 4).is_ok()
        };
        assert!(accept(data, hex(data)));
        assert!(!accept(b"dat", hex(data)));
        assert!(!accept(b"wrong", hex(b"wrong")));
        assert!(!accept(b"", hex(b"")));
        assert_eq!(fs::read_dir(pool.path()).unwrap().count(), 0);
    }

    #[test]
    fn only_app_bundles_cross_guests_and_corruption_falls_back_to_build() {
        let job = tempfile::tempdir().unwrap();
        let first = tempfile::tempdir().unwrap();
        let work = first.path();
        for app in [PHONE, WATCH] {
            fs::create_dir_all(work.join(app)).unwrap();
            fs::write(work.join(app).join("Info.plist"), "signed app").unwrap();
        }
        fs::write(work.join("qa.log"), "evidence").unwrap();
        fs::write(work.join("dd/private"), "metadata").unwrap();
        let Some(Report::Built(digest)) = prepare_in(work, job.path(), signed, || Ok(())).unwrap()
        else {
            panic!("missing products after successful build");
        };
        let archive = job.path().join(ARCHIVE);
        fs::copy(work.join(ARCHIVE), &archive).unwrap();
        assert_eq!(hex(&fs::read(&archive).unwrap()), digest);
        let next = tempfile::tempdir().unwrap();
        let restored = next.path();
        let fail = || Err(Error::other("cold build failed"));
        let result = prepare_in(restored, job.path(), signed, fail);
        assert_eq!(result.err().unwrap().to_string(), "cold build failed");
        assert!(!restored.join("dd").exists());
        let valid = |p: &Path| p.join("Info.plist").is_file();
        assert!(matches!(
            prepare_in(restored, job.path(), valid, fail).unwrap(),
            Some(Report::Restored)
        ));
        for app in [PHONE, WATCH] {
            assert_eq!(
                fs::read_to_string(restored.join(app).join("Info.plist")).unwrap(),
                "signed app"
            );
        }
        assert!(!restored.join("qa.log").exists());
        assert!(!restored.join("dd/private").exists());
        fs::remove_dir_all(restored.join("dd")).unwrap();
        fs::write(&archive, "bad tar").unwrap();
        assert!(prepare_in(restored, job.path(), valid, || Ok(()))
            .unwrap()
            .is_none());
        assert!(!restored.join("dd").exists());
        assert!(package(restored).is_err());
    }
}
