//! Fixed-repository operator entry point for the protected candidate service.
use super::report;
use crate::{
    factory::{
        async_qa::{
            backlog::MAX_FEATURES,
            ingest, journal,
            pipeline::{Consumer, Next},
            promote::{self, Remote},
            runtime, Coordinator,
        },
        github::{valid_sha, BRADOS},
        service::identity::ROOT,
        store::Store,
        Policy,
    },
    runner::{spawn_in_process_group, terminate_process_group},
};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, File},
    io::Read,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Authorization {
    version: u8,
    repository: String,
    app_id: u64,
    app_slug: String,
    model: String,
    effort: String,
    maintenance: BTreeSet<String>,
}

impl Authorization {
    fn read(path: &Path) -> Result<Self, String> {
        let bytes = read_file(path, 16 * 1024, true)?;
        let record: Self =
            serde_json::from_slice(&bytes).map_err(|_| "invalid candidate remote authorization")?;
        if record.version != 1
            || record.repository != BRADOS
            || record.app_id == 0
            || record.app_slug.is_empty()
            || record.app_slug.len() > 64
            || !record
                .app_slug
                .bytes()
                .all(|ch| ch.is_ascii_lowercase() || ch.is_ascii_digit() || ch == b'-')
            || record.model.is_empty()
            || record.model.len() > 128
            || !record
                .model
                .bytes()
                .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, b'.' | b'-' | b'_'))
            || !matches!(
                record.effort.as_str(),
                "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
            )
            || record.maintenance.iter().any(|sha| !valid_sha(sha))
        {
            return Err(
                "candidate remote authorization does not match the protected factory".into(),
            );
        }
        Ok(record)
    }
}

fn owned(path: &Path) -> Result<fs::Metadata, String> {
    let meta = fs::symlink_metadata(path).map_err(|_| "missing protected candidate input")?;
    if path.canonicalize().ok().as_deref() != Some(path)
        || meta.uid() != rustix::process::geteuid().as_raw()
    {
        return Err("protected candidate input must be canonical and operator-owned".into());
    }
    Ok(meta)
}

fn private_directory(path: &Path) -> Result<(), String> {
    let meta = owned(path)?;
    if !meta.is_dir() || meta.mode() & 0o7777 != 0o700 {
        return Err("protected candidate directory must have mode 0700".into());
    }
    Ok(())
}

fn read_file(path: &Path, max: u64, private: bool) -> Result<Vec<u8>, String> {
    let original = owned(path)?;
    let file = File::from(
        rustix::fs::open(
            path,
            rustix::fs::OFlags::RDONLY
                | rustix::fs::OFlags::NOFOLLOW
                | rustix::fs::OFlags::NONBLOCK
                | rustix::fs::OFlags::CLOEXEC,
            rustix::fs::Mode::empty(),
        )
        .map_err(|_| "could not open protected candidate input")?,
    );
    let meta = file
        .metadata()
        .map_err(|_| "could not inspect protected candidate input")?;
    if !meta.is_file()
        || meta.mode() & (if private { 0o077 } else { 0o022 }) != 0
        || meta.nlink() != 1
        || meta.uid() != original.uid()
        || meta.dev() != original.dev()
        || meta.ino() != original.ino()
        || meta.len() > max
    {
        return Err("protected candidate input is too large or not private and regular".into());
    }
    let mut bytes = Vec::new();
    file.take(max + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "could not read protected candidate input")?;
    if bytes.len() as u64 > max {
        return Err("protected candidate input grew while reading".into());
    }
    Ok(bytes)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RecipeManifest {
    candidate: String,
    brados_core: bool,
    criteria: BTreeMap<u64, BTreeMap<String, Vec<String>>>,
    journeys: ManifestJourneys,
}

#[derive(Deserialize)]
#[serde(tag = "mode", rename_all = "snake_case", deny_unknown_fields)]
enum ManifestJourneys {
    Single { swift_sha256: String },
    Warm { scenarios: Vec<ManifestScenario> },
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ManifestScenario {
    issue: u64,
    selectors: Vec<String>,
    swift_sha256: String,
}

struct ReviewedJourney {
    candidate: String,
    brados_core: bool,
    criteria: BTreeMap<u64, BTreeMap<String, Vec<String>>>,
    journeys: Vec<LoadedScenario>,
}

struct LoadedScenario {
    issue: u64,
    selectors: Vec<String>,
    swift: Vec<u8>,
}

fn reviewed_source(path: &Path, digest: &str) -> Result<Vec<u8>, String> {
    let swift = read_file(path, 128 * 1024, true)?;
    if swift.is_empty() || digest != format!("{:x}", Sha256::digest(&swift)) {
        return Err("reviewed Swift journey does not match its digest".into());
    }
    Ok(swift)
}

impl ReviewedJourney {
    fn read(dir: &Path, id: &str) -> Result<Self, String> {
        private_directory(dir)?;
        if id.len() != 64
            || !id
                .bytes()
                .all(|ch| ch.is_ascii_digit() || matches!(ch, b'a'..=b'f'))
        {
            return Err("invalid candidate recipe identity".into());
        }
        let bytes = read_file(&dir.join(format!("{id}.json")), 128 * 1024, true)?;
        let manifest: RecipeManifest =
            serde_json::from_slice(&bytes).map_err(|_| "invalid reviewed candidate recipe")?;
        if manifest.candidate != id {
            return Err("reviewed recipe belongs to another candidate".into());
        }
        let journeys = match manifest.journeys {
            ManifestJourneys::Single { swift_sha256 } => {
                let issue = manifest
                    .criteria
                    .keys()
                    .next()
                    .copied()
                    .filter(|issue| *issue != 0 && manifest.criteria.len() == 1)
                    .ok_or("a single reviewed journey requires one issue")?;
                vec![LoadedScenario {
                    issue,
                    selectors: Vec::new(),
                    swift: reviewed_source(&dir.join(format!("{id}.swift")), &swift_sha256)?,
                }]
            }
            ManifestJourneys::Warm { scenarios } => {
                let mut seen = BTreeSet::new();
                if !(1..=MAX_FEATURES).contains(&scenarios.len())
                    || scenarios
                        .iter()
                        .any(|s| s.issue == 0 || !seen.insert(s.issue))
                {
                    return Err("invalid reviewed QA scenario membership".into());
                }
                let mut loaded = Vec::new();
                for scenario in scenarios {
                    let path = dir.join(format!("{id}-{}.swift", scenario.issue));
                    loaded.push(LoadedScenario {
                        issue: scenario.issue,
                        selectors: scenario.selectors,
                        swift: reviewed_source(&path, &scenario.swift_sha256)?,
                    });
                }
                loaded
            }
        };
        Ok(Self {
            candidate: manifest.candidate,
            brados_core: manifest.brados_core,
            criteria: manifest.criteria,
            journeys,
        })
    }

    fn recipe(&self, id: &str) -> Result<runtime::Recipe<'_>, String> {
        if id != self.candidate {
            return Err("candidate changed before the reviewed recipe could run".into());
        }
        // Even one feature can share the exploratory VM and installed build.
        // Empty selectors run the full reviewed XCTest journey for that issue.
        let journeys = runtime::RecipeJourneys::Warm(
            self.journeys
                .iter()
                .map(|scenario| runtime::ReviewedScenario {
                    issue: scenario.issue,
                    selectors: scenario.selectors.clone(),
                    swift: &scenario.swift,
                })
                .collect(),
        );
        Ok(runtime::Recipe {
            candidate_id: &self.candidate,
            journeys,
            brados_core: self.brados_core,
            criteria: self.criteria.clone(),
        })
    }
}

fn git_fetch_objects(repo: &Path, main: &str, integration: &str) -> Result<(), String> {
    // The repository is a dedicated operator-owned bare cache. Fetch only
    // objects named by the authenticated observer, with no change to any ref.
    let mut command = Command::new("/usr/bin/git");
    command
        .current_dir(repo)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_ALLOW_PROTOCOL", "https")
        .args([
            "--no-replace-objects",
            "-c",
            "core.hooksPath=/dev/null",
            "-c",
            "credential.helper=",
            "-c",
            "http.sslVerify=true",
            "-c",
            "http.followRedirects=false",
            "fetch",
            "--no-tags",
            "--no-recurse-submodules",
            "--no-write-fetch-head",
            "--no-auto-gc",
            "https://github.com/carterbs/brad-os.git",
            main,
            integration,
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let (mut child, group) = spawn_in_process_group(&mut command)
        .map_err(|_| "could not start protected candidate object fetch")?;
    let deadline = Instant::now() + Duration::from_secs(45);
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => return Ok(()),
            Ok(Some(_)) => return Err("could not fetch the protected candidate objects".into()),
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(25)),
            _ => {
                terminate_process_group(&mut child, group, Duration::from_secs(1));
                return Err("protected candidate object fetch timed out".into());
            }
        }
    }
}

fn protected_tips(observer: &mut impl Remote) -> Result<(String, String), String> {
    let mut tip = |branch| {
        observer
            .tip(branch)?
            .filter(|sha| valid_sha(sha))
            .ok_or_else(|| "missing protected candidate source".to_owned())
    };
    Ok((tip("main")?, tip("integration")?))
}

fn hydrate(
    repo: &Path,
    observer: &mut impl Remote,
    fetch: impl FnOnce(&Path, &str, &str) -> Result<(), String>,
) -> Result<(), String> {
    observer.protection()?;
    let (main, integration) = protected_tips(observer)?;
    fetch(repo, &main, &integration)?;
    for sha in [&main, &integration] {
        if ingest::commit_tree(repo, sha)? != observer.commit(sha)?.tree {
            return Err("fetched source differs from the protected Git object".into());
        }
    }
    if protected_tips(observer)? != (main, integration) {
        return Err("protected refs changed while hydrating the candidate cache".into());
    }
    Ok(())
}

/// Only this entry point supplies the live checkout, operator authority,
/// reviewed recipe and release receipt location to the protected transport.
pub(in crate::factory::async_qa) fn run(requalify: bool, now: u64) -> Result<Value, String> {
    let deployment = Path::new(ROOT);
    let private = deployment.join("private");
    private_directory(&private)?;
    let authorization = Authorization::read(&private.join("candidate-remote.json"))?;
    let repo = private.join("candidate-repo.git");
    let directory = private.join("candidate-qa");
    let credentials = private.join("candidate-github");
    for path in [&repo, &directory, &credentials] {
        private_directory(path)?;
    }

    let database = deployment.join("state/project.db");
    let db_meta = owned(&database)?;
    if !db_meta.is_file() || db_meta.nlink() != 1 || db_meta.mode() & 0o022 != 0 {
        return Err("invalid protected factory journal".into());
    }
    let bytes = read_file(&deployment.join("state/policy.json"), 128 * 1024, false)?;
    let policy: Policy =
        serde_json::from_slice(&bytes).map_err(|_| "invalid protected factory policy")?;
    Store::release_snapshot(&database, &policy)?;

    let state: Coordinator = journal::read(&directory)?.ok_or("missing candidate coordinator")?;
    if !state.allows_deferred(&policy, u64::MAX) {
        return Err("inactive protected candidate enrollment".into());
    }
    let receipts = release_receipts(&private)?;
    let mut remote = promote::GithubWriter::open(
        &repo,
        &credentials,
        authorization.app_id,
        &authorization.app_slug,
        Instant::now() + Duration::from_secs(45),
    )?;
    remote.provider_ready()?;
    hydrate(&repo, &mut remote, git_fetch_objects)?;

    if requalify {
        let candidate = Coordinator::requalify(&directory, &repo, &mut remote)?;
        let mut result = report(&directory, Next::Collecting, "protected", now)?;
        result["state"] = json!(if candidate.is_some() {
            "requalified"
        } else {
            "unchanged"
        });
        return Ok(result);
    }

    let consumer = Consumer {
        directory: &directory,
        repository: &repo,
        database: &database,
        policy: &policy,
        receipts: &receipts,
        maintenance: &authorization.maintenance,
    };
    let journey = state
        .candidate()
        .ok()
        .map(|batch| ReviewedJourney::read(&private.join("candidate-recipes"), &batch.id()))
        .transpose();
    let next = runtime::cycle(
        &consumer,
        &mut remote,
        &authorization.model,
        &authorization.effort,
        |id| {
            journey
                .as_ref()
                .map_err(Clone::clone)?
                .as_ref()
                .ok_or("no reviewed recipe for the protected candidate")?
                .recipe(id)
        },
    )?;
    report(&directory, next, "protected", now)
}

fn release_receipts(private: &Path) -> Result<PathBuf, String> {
    let path = private.join("tag-release.json");
    let data = read_file(&path, 128 * 1024, false)?;
    let settings: Value =
        serde_json::from_slice(&data).map_err(|_| "invalid protected release configuration")?;
    if !crate::factory::promotion::certified_main_enabled(&path, BRADOS) {
        return Err("certified main release policy is not enrolled".into());
    }
    let receipts = settings["certified_main"]
        .as_str()
        .map(PathBuf::from)
        .filter(|p| p.starts_with(private) && p != private)
        .ok_or("missing private certified main clearance directory")?;
    private_directory(&receipts)?;
    Ok(receipts)
}

#[cfg(test)]
mod tests;
