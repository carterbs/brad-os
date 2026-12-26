//! Explicit tag delivery from the trusted host. No scheduler, batch or PR effects.
use super::{
    git, qa, testflight, BuildLookup, GroupLookup, RequiredCheck, TestFlightProvider, WriteOutcome,
    WriteState,
};
use crate::factory::hash;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    fs::{self, File},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

#[path = "automatic.rs"]
mod automatic;
#[path = "certified.rs"]
mod certified;
pub(crate) use certified::persist_main_qa_clearance;
#[cfg(test)]
#[path = "tag_tests.rs"]
mod tests;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Config {
    root: PathBuf,
    directory: PathBuf,
    repository: String,
    checks: Vec<RequiredCheck>,
    build: qa::MacBuildConfig,
    automatic: Option<automatic::Automatic>,
    #[serde(default, deserialize_with = "certified::configured_path")]
    certified_main: Option<PathBuf>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Source {
    object: String,
    commit: String,
    tree: String,
}

fn resolve(root: &Path, remote: &str, tag: &str) -> Result<Source, String> {
    let reference = format!("refs/tags/{tag}");
    if tag.starts_with('-')
        || !git::run_git(root, &["check-ref-format", &reference])?
            .status
            .success()
    {
        return Err("expected one literal GitHub tag name".into());
    }
    let row = git::git_text(root, &["ls-remote", "--refs", remote, &reference])?;
    let object = row
        .trim_end()
        .strip_suffix(&format!("\t{reference}"))
        .filter(|s| git::valid_sha(s))
        .ok_or("exact GitHub tag not found")?
        .to_owned();
    // No local tag, FETCH_HEAD or branch is an input. Peel only the observed object.
    if !git::run_git(root, &["cat-file", "-e", &object])?
        .status
        .success()
    {
        git::git_text(
            root,
            &[
                "fetch",
                "--no-tags",
                "--no-write-fetch-head",
                remote,
                &reference,
            ],
        )?;
    }
    let peel = |kind: &str| {
        let sha = git::git_text(
            root,
            &[
                "--no-replace-objects",
                "rev-parse",
                "--verify",
                &format!("{object}^{{{kind}}}"),
            ],
        )?;
        if !git::valid_sha(sha.trim()) {
            return Err("invalid Git object".to_string());
        }
        Ok(sha.trim().to_owned())
    };
    Ok(Source {
        commit: peel("commit")?,
        tree: peel("tree")?,
        object,
    })
}

fn checked(required: &[RequiredCheck], commit: &str, page: &Value) -> Result<bool, String> {
    let rows = page["check_runs"]
        .as_array()
        .ok_or("missing GitHub check runs")?;
    if required.is_empty() || page["total_count"].as_u64() != Some(rows.len() as u64) {
        return Err("incomplete GitHub check evidence".into());
    }
    let mut ready = true;
    for check in required {
        let latest = rows
            .iter()
            .filter(|r| {
                r["head_sha"] == commit && r["name"] == check.name && r["app"]["id"] == check.app_id
            })
            .max_by_key(|r| r["id"].as_u64());
        match latest {
            Some(row) if row["status"] == "completed" => {
                if row["conclusion"] != "success" || row["id"].as_u64().is_none() {
                    return Err(format!("required check failed: {}", check.name));
                }
            }
            _ => ready = false,
        }
    }
    Ok(ready)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Receipt {
    tag: String,
    source: Source,
    destination: String,
    version: String,
    number: String,
    acceptance_qa: String,
    upload: WriteState,
    build_id: Option<String>,
    assignment: WriteState,
    receipt: Option<String>,
}

fn read(path: &Path) -> Result<Option<Receipt>, String> {
    match fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes)
            .map(Some)
            .map_err(|_| "invalid tag receipt".into()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.to_string()),
    }
}

fn save(dir: &Path, path: &Path, receipt: &impl Serialize) -> Result<(), String> {
    let tmp = tempfile::NamedTempFile::new_in(dir).map_err(|e| e.to_string())?;
    serde_json::to_writer_pretty(tmp.as_file(), receipt).map_err(|e| e.to_string())?;
    tmp.as_file().sync_all().map_err(|e| e.to_string())?;
    tmp.persist(path).map_err(|e| e.to_string())?;
    File::open(dir)
        .and_then(|d| d.sync_all())
        .map_err(|e| e.to_string())
}

fn receipt_path(c: &Config, tag: &str) -> PathBuf {
    c.directory.join(format!("tag-{}.json", hash(&tag)))
}

fn audience(c: &Config) -> [&str; 6] {
    let tf = &c.build.testflight;
    [
        &c.repository,
        &tf.bundle_id,
        &tf.app_id,
        &tf.group_id,
        &tf.internal_group,
        &tf.tester_id,
    ]
}

// Preserve the original seven-element receipt encoding across app upgrades.
fn receipt_destination(c: &Config, version: &str) -> String {
    let [repo, bundle, app, group, name, tester] = audience(c);
    hash(&[repo, bundle, app, group, name, tester, version])
}

fn destination(c: &Config) -> String {
    receipt_destination(c, &c.build.testflight.version)
}

fn deliver(
    c: &Config,
    tag: &str,
    apple: &mut impl TestFlightProvider,
    resolve: impl Fn() -> Result<Source, String>,
    ci: impl Fn(&str) -> Result<(), String>,
    build: impl FnOnce(&str, &str) -> Result<PathBuf, String>,
    wait: impl Fn() -> Result<(), String>,
) -> Result<Receipt, String> {
    let source = resolve()?;
    let tf = &c.build.testflight;
    let group = &tf.internal_group;
    let destination = destination(c);
    let acceptance_qa =
        certified::digest(c, &source.commit, &source.tree)?.unwrap_or_else(|| "not_run".into());
    let dir = &c.directory;
    let path = receipt_path(c, tag);
    let checkpoint = |r: &Receipt| save(dir, &path, r);
    let recheck = || {
        ci(&source.commit)?;
        if resolve()? != source {
            return Err("tag changed during delivery".to_string());
        }
        if certified::digest(c, &source.commit, &source.tree)?.unwrap_or_else(|| "not_run".into())
            != acceptance_qa
        {
            return Err("Main QA clearance changed during delivery".into());
        }
        Ok(())
    };
    eprintln!(
        "{} @ {} • internal TestFlight • {}",
        tag, source.commit, group
    );
    recheck()?;
    let _lock = super::state::StateFile::exclusive(dir.join("active.json"))?;
    let mut r = match read(&path)? {
        Some(r) if r.tag != tag || r.source != source || r.destination != destination => {
            return Err("tag or destination changed; choose a new tag".into())
        }
        Some(r) if r.acceptance_qa != acceptance_qa => {
            return Err("Main QA clearance changed since delivery began".into());
        }
        Some(r) if r.receipt.is_some() => return Ok(r),
        Some(r) => r,
        None => {
            apple.verify_internal_destination(group)?;
            let number = apple.next_build_number(&tf.version)?;
            let r = Receipt {
                tag: tag.into(),
                source: source.clone(),
                destination,
                version: tf.version.clone(),
                number,
                acceptance_qa: acceptance_qa.clone(),
                upload: WriteState::NotStarted,
                build_id: None,
                assignment: WriteState::NotStarted,
                receipt: None,
            };
            checkpoint(&r)?;
            r
        }
    };
    let pending = WriteState::Pending {
        operation_id: hash(&(tag, &source, &r.destination, &r.number)),
    };
    if r.upload == WriteState::NotStarted {
        apple.verify_internal_destination(group)?;
        eprintln!("Building {} ({})", r.version, r.number);
        let ipa = build(&source.commit, &r.number)?;
        recheck()?;
        apple.verify_internal_destination(group)?;
        if apple.find_build(&r.version, &r.number)? != BuildLookup::Absent {
            return Err(
                "build number already exists; refusing to claim an unrelated upload".into(),
            );
        }
        r.upload = pending.clone();
        checkpoint(&r)?;
        eprintln!("Uploading internal build");
        match apple.upload(&ipa, &r.number) {
            WriteOutcome::Accepted(()) => r.upload = WriteState::Confirmed,
            WriteOutcome::NotSent => {
                r.upload = WriteState::NotStarted;
                checkpoint(&r)?;
                return Err("upload could not start".into());
            }
            WriteOutcome::Uncertain => return Err("upload uncertain; no automatic resend".into()),
        }
        checkpoint(&r)?;
    }
    if r.upload != WriteState::Confirmed {
        return Err("unconfirmed upload needs reconciliation; no automatic resend".into());
    }
    eprintln!("Waiting for TestFlight processing and tester access");
    loop {
        let (id, assigned) = match apple.find_build(&r.version, &r.number)? {
            BuildLookup::Absent if r.build_id.is_none() => {
                wait()?;
                continue;
            }
            BuildLookup::Absent => return Err("observed build disappeared".into()),
            BuildLookup::Failed { .. } => return Err("TestFlight processing failed".into()),
            BuildLookup::Processing { id } => (id, None),
            BuildLookup::Valid { id, group_assigned } => (id, Some(group_assigned)),
        };
        if r.build_id.as_ref().is_some_and(|v| v != &id) {
            return Err("Apple build identity changed".into());
        }
        if r.build_id.is_none() {
            r.build_id = Some(id.clone());
            checkpoint(&r)?;
        }
        if let Some(assigned) = assigned {
            if !assigned && r.assignment == WriteState::NotStarted {
                recheck()?;
                apple.verify_internal_destination(group)?;
                r.assignment = pending.clone();
                checkpoint(&r)?;
                match apple.assign_internal_group(&id, group) {
                    WriteOutcome::NotSent => {
                        r.assignment = WriteState::NotStarted;
                        checkpoint(&r)?;
                        return Err("could not assign internal group".into());
                    }
                    WriteOutcome::Accepted(_) | WriteOutcome::Uncertain => continue,
                }
            }
            if assigned {
                apple.verify_internal_destination(group)?;
                if let GroupLookup::Confirmed(proof) =
                    apple.confirm_internal_group(&id, group, &r.assignment)?
                {
                    r.assignment = WriteState::Confirmed;
                    r.receipt = Some(proof);
                    checkpoint(&r)?;
                    return Ok(r);
                }
            }
        }
        wait()?;
    }
}

fn load(path: &Path) -> Result<Config, String> {
    let private = |p: &Path, directory: bool| {
        let m = p
            .symlink_metadata()
            .map_err(|_| "trusted host release configuration unavailable")?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if m.permissions().mode() & 0o077 != 0 {
                return Err("release inputs must be private");
            }
        }
        if (directory && !m.is_dir()) || (!directory && !m.is_file()) {
            return Err("invalid release input");
        }
        Ok(())
    };
    let trusted = path.parent().ok_or("missing host directory")?;
    private(trusted, true)?;
    private(path, false)?;
    let c: Config =
        serde_json::from_slice(&fs::read(path).map_err(|_| "missing host configuration")?)
            .map_err(|_| "invalid host configuration")?;
    private(&c.directory, true)?;
    let root = c
        .root
        .canonicalize()
        .map_err(|_| "missing source repository")?;
    if !c.root.is_absolute()
        || !c.directory.is_absolute()
        || path.starts_with(&root)
        || c.directory
            .canonicalize()
            .map_err(|_| "missing storage")?
            .starts_with(&root)
        || c.repository.split('/').count() != 2
        || c.repository.split('/').any(|part| {
            part.is_empty()
                || part == "."
                || part == ".."
                || !part
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        })
        || c.checks.is_empty()
        || c.checks.iter().any(|r| r.name.is_empty() || r.app_id == 0)
    {
        return Err("invalid host repository, storage or CI policy".into());
    }
    certified::validate_config(&c, &root, trusted)?;
    Ok(c)
}

/// Read-only check for the configured host release policy. Candidate service
/// health and a qualified baseline are checked separately at cutover.
pub(crate) fn certified_main_enabled(path: &Path, repository: &str) -> bool {
    load(path).is_ok_and(|c| c.repository == repository && c.certified_main.is_some())
}

fn pause(deadline: Instant) -> Result<(), String> {
    if Instant::now() >= deadline {
        return Err("still waiting; run the same tag again to resume".into());
    }
    std::thread::sleep(Duration::from_secs(15));
    Ok(())
}

fn check_once(
    c: &Config,
    sha: &str,
    get: &impl Fn(&str, Instant) -> Option<Value>,
) -> Result<bool, String> {
    let url = format!(
        "repos/{}/commits/{sha}/check-runs?filter=latest&per_page=100",
        c.repository
    );
    let results = get(&url, Instant::now() + Duration::from_secs(40))
        .ok_or("cannot read required GitHub checks")?;
    checked(&c.checks, sha, &results)
}

fn wait_checks(
    c: &Config,
    sha: &str,
    get: impl Fn(&str, Instant) -> Option<Value>,
    wait: impl Fn() -> Result<(), String>,
) -> Result<(), String> {
    loop {
        if check_once(c, sha, &get)? {
            return Ok(());
        }
        eprintln!("Waiting for required checks on {sha}");
        wait()?;
    }
}

fn authorized_source(
    c: &Config,
    remote: &str,
    tag: &str,
    expected: Option<(&Source, Option<&str>)>,
) -> Result<Source, String> {
    let current = resolve(&c.root, remote, tag)?;
    let clearance = certified::verify(c, remote, &current)?;
    if let Some((pinned, verified_clearance)) = expected {
        automatic::matches_source(&current, pinned)?;
        if clearance.as_deref() != verified_clearance {
            return Err("Main QA clearance changed before delivery".into());
        }
    }
    Ok(current)
}

fn execute(
    c: &Config,
    tag: &str,
    expected: Option<(&Source, Option<&str>)>,
) -> Result<Receipt, String> {
    let remote = format!("https://github.com/{}.git", c.repository);
    let mut apple = testflight::LiveTestFlight::new(c.build.testflight.clone())?;
    let deadline = Instant::now() + Duration::from_secs(3600);
    deliver(
        c,
        tag,
        &mut apple,
        || authorized_source(c, &remote, tag, expected),
        |sha| wait_checks(c, sha, crate::factory::github::get, || pause(deadline)),
        |sha, number| archive(c, sha, number),
        || pause(deadline),
    )
}

#[cfg(target_os = "macos")]
fn archive(c: &Config, sha: &str, number: &str) -> Result<PathBuf, String> {
    let tf = &c.build.testflight;
    let artifacts = tempfile::Builder::new()
        .prefix("tag-")
        .tempdir_in(&c.directory)
        .map_err(|e| e.to_string())?
        .keep();
    let ipa =
        qa::LocalMacQa::new(artifacts)?.archive(&c.root, sha, &tf.version, number, &c.build)?;
    super::package::verify(&ipa, &tf.bundle_id, &tf.version, number)?;
    Ok(ipa)
}

#[cfg(not(target_os = "macos"))]
fn archive(_: &Config, _: &str, _: &str) -> Result<PathBuf, String> {
    Err("Xcode build host required".into())
}

const HELP: &str = "factory-release TAG\nfactory-release --check\nfactory-release --preflight\nfactory-release --plan\nfactory-release --auto\nfactory-release --status TAG\nDeliver one GitHub tag to the configured internal TestFlight group.";

pub fn run(args: &[String]) -> Result<(), String> {
    if args == ["--help"] || args == ["-h"] {
        println!("{HELP}");
        return Ok(());
    }
    if !matches!(args,[tag] if !tag.starts_with('-') || matches!(tag.as_str(),"--check"|"--preflight"|"--auto"|"--plan"))
        && !matches!(args,[opt,_] if opt=="--status")
    {
        return Err(HELP.into());
    }
    let exe = std::env::current_exe()
        .map_err(|_| "cannot locate installed service")?
        .canonicalize()
        .map_err(|_| "invalid executable path")?;
    let base = exe
        .parent()
        .and_then(Path::parent)
        .ok_or("missing service root")?;
    command(args, &base.join("private/tag-release.json"))
}

fn command(args: &[String], config: &Path) -> Result<(), String> {
    let c = load(config)?;
    let r = match args {
        [_, tag] => read(&receipt_path(&c, tag))?.ok_or("no local receipt for this tag")?,
        [tag] => {
            if let Some(path) = &c.build.testflight.host_keys {
                if path
                    .canonicalize()
                    .map_err(|_| "missing signing settings")?
                    .starts_with(c.root.canonicalize().map_err(|_| "missing repository")?)
                {
                    return Err("signing settings must be outside the checkout".into());
                }
            }
            c.build.validate()?;
            if tag == "--check" {
                println!("Internal TestFlight configuration valid. {} required checks. No provider calls.",c.checks.len());
                return Ok(());
            }
            if tag == "--preflight" {
                let tf = &c.build.testflight;
                let mut apple = testflight::LiveTestFlight::new(tf.clone())?;
                apple.verify_internal_destination(&tf.internal_group)?;
                println!("Verified internal destination and sole configured tester. No writes.");
                return Ok(());
            }
            if matches!(tag.as_str(), "--auto" | "--plan") {
                println!("{}", automatic::run(&c, tag == "--auto")?);
                return Ok(());
            }
            execute(&c, tag, None)?
        }
        _ => unreachable!(),
    };
    println!(
        "{}",
        serde_json::to_string_pretty(&r).map_err(|e| e.to_string())?
    );
    Ok(())
}
