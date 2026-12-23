//! Trusted, read-only cold-start products. Only the operator can create these.
//! Worker replies and their lease caches never enter the publication path.
use super::*;
use crate::factory::github::{stale::bounded_git, valid_sha};
use std::os::unix::fs::{MetadataExt, PermissionsExt};

const SLOTS: [&str; 2] = ["trusted-ui.apps", "trusted-core.apps"];
const REMOTE: &str = "git@github.com:carterbs/brad-os.git";
const USAGE: &str = "factory-service vm-seed LAB_POOL integration|main FULL_COMMIT [--brados-core]";

// Each slot is one atomically replaced file. Three fixed-width SHA-256
// strings identify source, pool and payload, followed by the opaque bytes.
fn copy(path: &Path, job: &Path, source: &str, pool: &str) -> io::Result<()> {
    let meta = path.symlink_metadata()?;
    require(
        meta.is_file() && meta.mode() & 0o777 == 0o400 && meta.nlink() == 1,
        "unsafe product seed",
    )?;
    let mut seed = File::open(path)?;
    let mut header = [0; 192];
    seed.read_exact(&mut header)?;
    require(
        &header[..64] == source.as_bytes() && &header[64..128] == pool.as_bytes(),
        "different seed inputs",
    )?;
    let mut tmp = tempfile::NamedTempFile::new_in(job)?;
    io::copy(&mut seed.take(products::LIMIT + 1), &mut tmp)?;
    require(
        products::digest(tmp.as_file_mut())?.as_bytes() == &header[128..],
        "changed product seed",
    )?;
    tmp.persist_noclobber(job.join(products::ARCHIVE))?;
    Ok(())
}

pub(super) fn stage(root: &Path, job: &Path, source: &str, pool: &str) -> io::Result<()> {
    require(
        SLOTS
            .iter()
            .any(|slot| copy(&root.join(slot), job, source, pool).is_ok()),
        "no matching trusted products",
    )
}

fn check_lab(root: &Path, live: &Path) -> io::Result<String> {
    require(
        root != live && !root.starts_with(live) && root.metadata()?.mode() & 0o077 == 0,
        "expected a private staging pool",
    )?;
    for item in ["enabled", "qa.sock", "receipts"] {
        require(
            matches!(root.join(item).symlink_metadata(), Err(e) if e.kind() == io::ErrorKind::NotFound),
            "active or enrolled pool",
        )?;
    }
    for item in ["vms", "vms/vms", "vms/vms/factory-base", "kit"] {
        require(
            root.join(item).symlink_metadata()?.is_dir(),
            "aliased pool storage",
        )?;
    }
    let version = qualification::version(root)?;
    require(
        qualified(root) && fs::read_to_string(root.join("vm-seed-lab"))? == version,
        "expected qualified staging pool with matching operator marker",
    )?;
    Ok(version)
}

fn export(remote: &str, branch: &str, sha: &str, core: bool) -> io::Result<Vec<u8>> {
    require(
        matches!(branch, "integration" | "main") && valid_sha(sha),
        USAGE,
    )?;
    // Do not use a worker checkout, local remote tracking ref or submitted tar.
    let repo = tempfile::tempdir()?;
    let deadline = Instant::now() + Duration::from_secs(60);
    let git = |args: &[&str]| {
        bounded_git(repo.path(), args, 0, deadline, MAX_SOURCE as u64)
            .ok_or(Error::other("could not export trusted baseline"))
    };
    git(&["init", "--bare", "--template="])?;
    git(&[
        "fetch",
        "--no-tags",
        "--no-recurse-submodules",
        "--depth=1",
        remote,
        &format!("refs/heads/{branch}"),
    ])?;
    require(
        git(&["rev-parse", "FETCH_HEAD"])? == format!("{sha}\n").as_bytes(),
        "protected branch moved",
    )?;
    let tree =
        String::from_utf8(git(&["rev-parse", "FETCH_HEAD^{tree}"])?).map_err(Error::other)?;
    git(&archive_args(tree.trim(), core))
}

fn check_reply(data: &[u8], core: bool, restored: bool) -> io::Result<()> {
    let journey = std::str::from_utf8(qualification::FIXTURE).map_err(Error::other)?;
    let evidence: Evidence = serde_json::from_slice(data)?;
    require(
        proof::validate(journey, data)? == core
            && evidence
                .log
                .contains("KeychainJourney testSyntheticConnectionSurvivesRelaunch]' passed")
            && evidence.log.contains("connection-after-relaunch")
            && matches!(
                (restored, evidence.products),
                (true, Some(products::Report::Restored))
                    | (false, Some(products::Report::Built(_)))
            ),
        "seed build or restore canary failed",
    )
}

fn generate(root: &Path, archive: &[u8], core: bool) -> io::Result<()> {
    let live = supervisor::pool();
    let live = live.canonicalize().unwrap_or(live);
    let version = check_lab(root, &live)?;
    let source = hex(archive);
    let fixture = qualification::FIXTURE;
    let mut body = (fixture.len() as u32).to_be_bytes().to_vec();
    body.extend(fixture);
    body.extend(archive);
    let mut private = products::Cache::default();
    let check = || {
        require(
            check_lab(root, &live)? == version,
            "pool changed during seeding",
        )
    };
    // The first clone starts cold. The second must restore what the first
    // built. Neither can read a published seed or a worker's private cache.
    for restored in [false, true] {
        let reply = host::run_isolated(root, &broker::Permit::new(), &body, &mut private, check)?;
        check_reply(&reply, core, restored)?;
    }
    let tmp = tempfile::tempdir_in(root)?;
    require(
        private.stage(tmp.path(), &source, &version)?,
        "missing verified build",
    )?;
    let mut apps = File::open(tmp.path().join(products::ARCHIVE))?;
    let digest = products::digest(&mut apps)?;
    use std::io::Seek;
    apps.rewind()?;
    let mut seed = tempfile::NamedTempFile::new_in(root)?;
    write!(seed, "{source}{version}{digest}")?;
    io::copy(&mut apps, &mut seed)?;
    seed.as_file()
        .set_permissions(fs::Permissions::from_mode(0o400))?;
    seed.as_file().sync_all()?;
    check()?;
    let slot = SLOTS[usize::from(core)];
    seed.persist(root.join(slot))?;
    println!("Saved {slot} source={source} pool={version} archive={digest}");
    Ok(())
}

pub fn provision(args: &[String]) -> io::Result<()> {
    let (path, branch, sha, core) = match args {
        [path, branch, sha] => (path, branch, sha, false),
        [path, branch, sha, flag] if flag == "--brados-core" => (path, branch, sha, true),
        _ => return Err(Error::other(USAGE)),
    };
    require(std::env::var_os(ENV).is_none(), "operator command only")?;
    let root = Path::new(path).canonicalize()?;
    check_lab(&root, &supervisor::pool())?;
    generate(&root, &export(REMOTE, branch, sha, core)?, core)
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn lab() -> tempfile::TempDir {
        let dir = tempfile::tempdir_in("/tmp").unwrap();
        let root = dir.path();
        fs::set_permissions(root, fs::Permissions::from_mode(0o700)).unwrap();
        integration::synthetic_guest(root);
        let version = qualification::version(root).unwrap();
        fs::write(root.join("qualified"), &version).unwrap();
        fs::write(root.join("vm-seed-lab"), version).unwrap();
        dir
    }

    #[test]
    fn operator_refuses_live_active_unqualified_or_aliased_storage() {
        let dir = lab();
        let root = dir.path().canonicalize().unwrap();
        assert!(check_lab(&root, &root).is_err());
        assert!(provision(&[]).is_err());
        assert!(provision(&["bad".into(), "main".into(), "x".into()]).is_err());
        assert!(provision(&["bad".into(), "main".into(), "x".into(), "--force".into()]).is_err());
        let live = root.join("other");
        check_lab(&root, &live).unwrap();
        for file in ["enabled", "qa.sock", "receipts"] {
            fs::write(root.join(file), "").unwrap();
            assert!(check_lab(&root, &live).is_err());
            fs::remove_file(root.join(file)).unwrap();
        }
        fs::rename(root.join("vms"), root.join("alias")).unwrap();
        std::os::unix::fs::symlink(root.join("alias"), root.join("vms")).unwrap();
        assert!(check_lab(&root, &live).is_err());
        fs::remove_file(root.join("vms")).unwrap();
        fs::rename(root.join("alias"), root.join("vms")).unwrap();
        fs::write(root.join("vm-seed-lab"), "stale").unwrap();
        assert!(check_lab(&root, &live).is_err());
        assert!(!root.join("operations").exists());
    }

    #[test]
    fn publishes_only_fresh_validated_apps_and_shares_private_copies() {
        let dir = lab();
        let root = dir.path().canonicalize().unwrap();
        let repo = root.join("repo");
        fs::create_dir(&repo).unwrap();
        let git = |args: &[&str]| {
            bounded_git(
                &repo,
                args,
                0,
                Instant::now() + Duration::from_secs(15),
                MAX_SOURCE as u64,
            )
            .unwrap()
        };
        git(&["init", "--template=", "-b", "integration"]);
        for p in &archive_args("", true)[5..] {
            let f = repo.join(p);
            fs::create_dir_all(f.parent().unwrap()).unwrap();
            fs::write(f, "fixture").unwrap();
        }
        git(&["add", "."]);
        git(&[
            "-c",
            "user.name=fixture",
            "-c",
            "user.email=fixture@example.org",
            "commit",
            "-m",
            "fixture",
        ]);
        let sha = String::from_utf8(git(&["rev-parse", "HEAD"])).unwrap();
        let sha = sha.trim();
        let remote = repo.to_str().unwrap();
        let archive = export(remote, "integration", sha, false).unwrap();
        assert_ne!(archive, export(remote, "integration", sha, true).unwrap());
        assert!(export(remote, "feature", sha, false).is_err());
        assert!(export(remote, "integration", &"a".repeat(40), false).is_err());
        let product = b"opaque product";
        fs::write(root.join("product"), product).unwrap();
        let mut response = proof::tests::reply();
        response["log"] = json!("journey result Ok(())\nKeychainJourney testSyntheticConnectionSurvivesRelaunch]' passed\nconnection-after-relaunch");
        response["products"] = json!({"Built":hex(product)});
        fs::write(root.join("built.json"), response.to_string()).unwrap();
        response["products"] = json!("Restored");
        fs::write(root.join("restored.json"), response.to_string()).unwrap();
        let source = hex(&archive);
        let version = qualification::version(&root).unwrap();
        generate(&root, &archive, false).unwrap();
        let path = root.join(SLOTS[0]);
        assert_eq!(path.metadata().unwrap().mode() & 0o777, 0o400);
        for journey in [b'A', b'B'] {
            // Each broker starts with a different empty lease cache.
            let mut body = vec![0, 0, 0, 1, journey];
            body.extend(&archive);
            let mut worker = products::Cache::default();
            let reply =
                host::run(&root, &broker::Permit::new(), &body, &mut worker, || Ok(())).unwrap();
            let observed: Evidence = serde_json::from_slice(&reply).unwrap();
            assert!(matches!(
                observed.products,
                Some(products::Report::Restored)
            ));
            let job = tempfile::tempdir().unwrap();
            assert!(!worker.stage(job.path(), &source, &version).unwrap());
            assert!(stage(&root, job.path(), "different", &version).is_err());
            assert!(stage(&root, job.path(), &source, "changed").is_err());
            assert_eq!(fs::read_dir(job.path()).unwrap().count(), 0);
            stage(&root, job.path(), &source, &version).unwrap();
            let copy = job.path().join(products::ARCHIVE);
            assert_eq!(fs::read(&copy).unwrap(), product);
            fs::write(copy, "worker write").unwrap();
            assert_eq!(fs::read_dir(job.path()).unwrap().count(), 1);
        }
        let old = fs::read(&path).unwrap();
        let mut bad = response.clone();
        bad["captures"] = json!([0, 0]);
        assert!(check_reply(&serde_json::to_vec(&bad).unwrap(), false, true).is_err());
        let reply = serde_json::to_vec(&response).unwrap();
        assert!(check_reply(&reply, false, false).is_err());
        assert!(check_reply(&reply, true, true).is_err());
        assert_eq!(old, fs::read(&path).unwrap());
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        let job = tempfile::tempdir().unwrap();
        assert!(stage(&root, job.path(), &source, &version).is_err());
        let mut changed = old;
        *changed.last_mut().unwrap() ^= 1;
        fs::write(&path, changed).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o400)).unwrap();
        assert!(stage(&root, job.path(), &source, &version).is_err());
        fs::remove_file(&path).unwrap();
        std::os::unix::fs::symlink(root.join("product"), &path).unwrap();
        assert!(stage(&root, job.path(), &source, &version).is_err());
        assert_eq!(fs::read_dir(job.path()).unwrap().count(), 0);
    }
}
