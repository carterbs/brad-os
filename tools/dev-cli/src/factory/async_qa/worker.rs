//! Prepare an independent QA turn from a pinned local Git object. The host
//! supplies the candidate and owns the broker lease and App Server journal.
use super::backlog::{Candidate, MAX_FEATURES};
use serde::Serialize;
use serde_json::{json, Map, Value};
use std::{
    collections::BTreeSet,
    ffi::{OsStr, OsString},
    fs::{self, File},
    os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    process::Command,
};

mod enrolled;
pub(in crate::factory) use enrolled::EnrolledLaunch;
mod review;
pub(in crate::factory) use review::CriterionReceipt;
mod scripted;
pub(in crate::factory) use scripted::{
    batch_plan, read_receipts, read_warm_receipts, ScriptedJourney, WarmJourney, WarmRun,
};
pub use scripted::{ReviewedScenario, ScriptedRun};

#[cfg(test)]
mod combined;
#[cfg(test)]
mod tests;

const INSTRUCTIONS: &str = include_str!("../../../../../factory/prompts/candidate-qa.md");

#[derive(Serialize)]
struct Batch {
    candidate: String,
    revision: u64,
    #[serde(rename = "qa_run")]
    run: u64,
    commit: String,
    tree: String,
    features: Vec<Feature>,
}

#[derive(Serialize)]
struct Feature {
    issue: u64,
    outcome: String,
    constraints: String,
    criteria: BTreeSet<String>,
    paths: BTreeSet<String>,
}

impl Batch {
    fn from_candidate(candidate: &Candidate, run: u64) -> Self {
        Self {
            candidate: candidate.id(),
            revision: candidate.revision,
            run,
            commit: candidate.head.clone(),
            tree: candidate.tree.clone(),
            features: candidate
                .obligations()
                .map(|obligation| Feature {
                    issue: obligation.issue,
                    outcome: obligation.intent.outcome.clone(),
                    constraints: obligation.intent.constraints.clone(),
                    criteria: obligation.intent.criteria.clone(),
                    paths: obligation.paths.clone(),
                })
                .collect(),
        }
    }

    fn validate(&self) -> Result<(), String> {
        let issues: BTreeSet<_> = self.features.iter().map(|feature| feature.issue).collect();
        if self.run == 0
            || self.revision == 0
            || !crate::factory::github::valid_sha(&self.commit)
            || !crate::factory::github::valid_sha(&self.tree)
            || !(1..=MAX_FEATURES).contains(&self.features.len())
            || issues.contains(&0)
            || issues.len() != self.features.len()
            || self.features.iter().any(|feature| {
                feature.criteria.is_empty()
                    || feature
                        .criteria
                        .iter()
                        .any(|criterion| criterion.trim().is_empty())
            })
        {
            return Err("invalid candidate QA assignment".into());
        }
        Ok(())
    }

    fn schema(&self, schema: impl Fn(u64, &str) -> Value) -> Value {
        let features: Map<String, Value> = self
            .features
            .iter()
            .map(|feature| {
                let criteria: Map<String, Value> = feature
                    .criteria
                    .iter()
                    .map(|criterion| (criterion.clone(), schema(feature.issue, criterion)))
                    .collect();
                (feature.issue.to_string(), object(criteria))
            })
            .collect();
        object(properties([
            ("commit", json!({"type":"string","enum":[self.commit]})),
            ("tree", json!({"type":"string","enum":[self.tree]})),
            ("qa_run", json!({"type":"integer","enum":[self.run]})),
            ("observations", object(features)),
        ]))
    }
}

fn properties<const N: usize>(fields: [(&str, Value); N]) -> Map<String, Value> {
    fields.into_iter().map(|(k, v)| (k.to_owned(), v)).collect()
}

fn object(properties: Map<String, Value>) -> Value {
    let required: Vec<_> = properties.keys().collect();
    json!({"type":"object","additionalProperties":false,"required":required,"properties":properties})
}

fn observation(digests: Option<(&BTreeSet<String>, bool)>) -> Value {
    let status = |s: &str| json!({"type":"string","enum":[s]});
    let string = || json!({"type":"string"});
    let inconclusive = object(properties([
        ("status", status("inconclusive")),
        ("reason", string()),
    ]));
    let Some((digests, supports_pass)) = digests else {
        return inconclusive;
    };
    let artifacts = json!({"type":"array","items":{"type":"string","enum":digests}});
    let mut outcomes = vec![
        object(properties([
            ("status", status("failed")),
            (
                "defect",
                object(properties([
                    ("summary", string()),
                    ("expected", string()),
                    ("observed", string()),
                    ("reproduction", json!({"type":"array","items":string()})),
                ])),
            ),
            ("artifacts", artifacts.clone()),
        ])),
        inconclusive,
    ];
    if supports_pass {
        outcomes.push(object(properties([
            ("status", status("passed")),
            ("observation", string()),
            ("artifacts", artifacts),
        ])));
    }
    json!({"anyOf":outcomes})
}

fn git<I, S>(at: &Path, args: I) -> Result<String, String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let output = Command::new("/usr/bin/git")
        .current_dir(at)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_NO_REPLACE_OBJECTS", "1")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .args([
            "-c",
            "core.hooksPath=/dev/null",
            "-c",
            "protocol.allow=never",
        ])
        .args(args)
        .output()
        .map_err(|_| "candidate checkout Git unavailable")?;
    if !output.status.success() {
        return Err("candidate checkout Git failed".into());
    }
    String::from_utf8(output.stdout)
        .map(|text| text.trim_end_matches('\n').to_owned())
        .map_err(|_| "non-UTF-8 candidate checkout metadata".into())
}

struct Pin {
    path: PathBuf,
    directory: File,
}

impl Pin {
    fn open(path: &Path) -> Result<Self, String> {
        if !path.is_absolute() || path.canonicalize().ok().as_deref() != Some(path) {
            return Err("candidate QA directory is not canonical".into());
        }
        let directory = File::open(path).map_err(|_| "candidate QA directory unavailable")?;
        let pin = Self {
            path: path.to_owned(),
            directory,
        };
        pin.check()?;
        Ok(pin)
    }

    fn check(&self) -> Result<(), String> {
        let original = self
            .directory
            .metadata()
            .map_err(|_| "candidate QA directory inaccessible")?;
        let current = self
            .path
            .symlink_metadata()
            .map_err(|_| "candidate QA directory missing")?;
        if !current.is_dir()
            || current.uid() != rustix::process::geteuid().as_raw()
            || current.mode() & 0o077 != 0
            || (current.dev(), current.ino()) != (original.dev(), original.ino())
        {
            return Err("candidate QA directory changed or is not private".into());
        }
        Ok(())
    }
}

pub struct Prepared {
    job: tempfile::TempDir,
    source: PathBuf,
    scratch: PathBuf,
    pins: [Pin; 5],
    batch: Batch,
}

pub struct Registration<'a> {
    pub job: &'a Path,
    pub issue: u64,
    pub run: u64,
    pub head: &'a str,
    pub tree: &'a str,
    pub scratch: &'a Path,
}

pub struct Launch<'a> {
    pub relay: &'a Path,
    pub source: &'a Path,
    pub scratch: &'a Path,
    pub assignment: &'a str,
    pub instructions: &'static str,
    pub schema: &'a Value,
}

impl Launch<'_> {
    pub(in crate::factory) fn socket_assignment<'a>(
        &'a self,
        model: &'a str,
        effort: &'a str,
    ) -> crate::factory::codex::socket::CandidateLaunch<'a> {
        crate::factory::codex::socket::CandidateLaunch {
            source: self.source,
            scratch: self.scratch,
            relay: self.relay,
            model,
            effort,
            instructions: self.instructions,
            prompt: self.assignment,
            schema: self.schema.clone(),
        }
    }
}

pub struct Running<R, T> {
    // Drop the registration before closing the private filesystem workspace.
    _registration: R,
    prepared: Prepared,
    turn: T,
}

/// The temporary job lives under a preconfigured, private host directory.
pub fn prepare(
    candidate: &Candidate,
    run: u64,
    trusted_repo: &Path,
    jobs: &Path,
) -> Result<Prepared, String> {
    prepare_batch(Batch::from_candidate(candidate, run), trusted_repo, jobs)
}

fn prepare_batch(batch: Batch, trusted_repo: &Path, jobs: &Path) -> Result<Prepared, String> {
    batch.validate()?;
    let parents = Pin::open(jobs)?;
    let trusted_repo = trusted_repo
        .canonicalize()
        .map_err(|_| "trusted candidate repository unavailable")?;
    if !trusted_repo.is_dir() {
        return Err("invalid trusted candidate repository".into());
    }
    let job = tempfile::Builder::new()
        .prefix("brados-candidate.")
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir_in(jobs)
        .map_err(|_| "candidate QA job unavailable")?;
    let database = job.path().join("source");
    let source = job.path().join("worktree");
    let scratch = job.path().join("scratch");
    for dir in [&database, &source, &scratch] {
        fs::DirBuilder::new()
            .mode(0o700)
            .create(dir)
            .map_err(|_| "cannot create candidate work directory")?;
    }
    git(&database, ["init", "--template="])?;
    let fetch: Vec<OsString> = [
        "-c",
        "protocol.file.allow=always",
        "fetch",
        "--no-tags",
        "--no-recurse-submodules",
        "--no-write-fetch-head",
        "--depth=1",
        "--",
    ]
    .into_iter()
    .map(Into::into)
    .chain([trusted_repo.into_os_string(), (&batch.commit).into()])
    .collect();
    git(&database, fetch)?;
    let issue = batch.features[0].issue;
    let branch = format!("factory/task-{issue}-{}", batch.run);
    git(
        &database,
        [
            "worktree",
            "add",
            "-b",
            &branch,
            "../worktree",
            &batch.commit,
        ],
    )?;
    let pins = [
        parents,
        Pin::open(job.path())?,
        Pin::open(&database)?,
        Pin::open(&source)?,
        Pin::open(&scratch)?,
    ];
    let prepared = Prepared {
        job,
        source,
        scratch,
        pins,
        batch,
    };
    prepared.verify()?;
    Ok(prepared)
}

impl Prepared {
    fn verify(&self) -> Result<(), String> {
        for pin in &self.pins {
            pin.check()?;
        }
        let commit_tree = git(
            &self.source,
            ["rev-parse", "HEAD", "HEAD^{tree}", "--show-toplevel"],
        )?;
        let expected = format!(
            "{}\n{}\n{}",
            self.batch.commit,
            self.batch.tree,
            self.source.display()
        );
        let expected_branch = format!(
            "refs/heads/factory/task-{}-{}",
            self.batch.features[0].issue, self.batch.run
        );
        if commit_tree != expected
            || git(&self.source, ["symbolic-ref", "HEAD"])? != expected_branch
            || !git(
                &self.source,
                ["status", "--porcelain=v1", "--untracked-files=all"],
            )?
            .is_empty()
        {
            return Err("candidate QA checkout no longer matches the pinned source".into());
        }
        Ok(())
    }

    /// Keep the fresh lease registration and worktree alive until the trusted
    /// caller collects the turn. An ambiguous launch is the caller's responsibility.
    pub fn launch<R, T>(
        self,
        register: impl FnOnce(Registration<'_>) -> Result<(PathBuf, R), String>,
        start: impl FnOnce(Launch<'_>) -> Result<T, String>,
    ) -> Result<Running<R, T>, String> {
        self.verify()?;
        let (relay, registration) = register(Registration {
            job: self.job.path(),
            issue: self.batch.features[0].issue,
            run: self.batch.run,
            head: &self.batch.commit,
            tree: &self.batch.tree,
            scratch: &self.scratch,
        })?;
        if !relay.is_absolute() {
            return Err("candidate QA requires a private simulator relay".into());
        }
        self.verify()?;
        let assignment = serde_json::to_string(&self.batch).map_err(|_| "invalid QA assignment")?;
        let schema = self.batch.schema(|_, _| observation(None));
        let turn = start(Launch {
            relay: &relay,
            source: &self.source,
            scratch: &self.scratch,
            assignment: &assignment,
            instructions: INSTRUCTIONS,
            schema: &schema,
        })?;
        Ok(Running {
            _registration: registration,
            prepared: self,
            turn,
        })
    }
}

impl<R, T> Running<R, T> {
    pub fn turn(&self) -> &T {
        &self.turn
    }

    pub fn verify(&self) -> Result<(), String> {
        self.prepared.verify()
    }
}
