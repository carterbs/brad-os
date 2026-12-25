//! A scheduler tick can only resume its own durable, exact tag object.
//! No tag listing, webhook, PR, default branch or worker request is an input.
use super::*;
use crate::factory::{store::Store, Phase, Policy, Snapshot};
use serde_json::json;
use std::{
    collections::BTreeSet,
    io::Write,
    process::{Command, Stdio},
};

#[cfg(test)]
#[path = "automatic_tests.rs"]
mod tests;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Automatic {
    database: PathBuf,
    policy: PathBuf,
    previous_tag: String,
}

#[derive(Clone)]
struct Observation {
    merges: Vec<String>,
    quiet: bool,
    threshold: usize,
}

impl Observation {
    fn new(s: &Snapshot, p: &Policy, observed_at: u64) -> Self {
        Self {
            merges: s
                .issues
                .values()
                .filter_map(|issue| match &issue.phase {
                    Phase::Merged(sha) => Some(sha.clone()),
                    _ => None,
                })
                .collect(),
            // A dependency-only wait clears the historical batch clock. The
            // last committed transition then bounds the start of quiet time,
            // even if there is no future scheduler tick to start that clock.
            quiet: observed_at >= s.now
                && s.release_idle()
                && if s.batch_idle() {
                    s.ledger.quiet(observed_at, p.idle)
                } else {
                    observed_at - s.now >= p.idle
                },
            threshold: p.release_count as usize,
        }
    }
    fn count(&self, history: &[&str]) -> Result<usize, String> {
        let receipts: BTreeSet<_> = self.merges.iter().map(String::as_str).collect();
        if receipts.len() != self.merges.len() {
            return Err("duplicate issue merge receipt".into());
        }
        Ok(history
            .iter()
            .filter(|sha| receipts.contains(**sha))
            .count())
    }
    fn ready(&self, n: usize) -> bool {
        n > 0 && (n >= self.threshold || self.quiet)
    }
}

fn unix_seconds() -> Result<u64, String> {
    Ok(std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| "invalid clock")?
        .as_secs())
}

impl Automatic {
    fn observe(&self) -> Result<Observation, String> {
        let policy: Policy =
            serde_json::from_slice(&fs::read(&self.policy).map_err(|_| "missing factory policy")?)
                .map_err(|_| "invalid factory policy")?;
        let snapshot = Store::release_snapshot(&self.database, &policy)?;
        Ok(Observation::new(&snapshot, &policy, unix_seconds()?))
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Pending {
    tag: String,
    version: String,
    source: Source,
    published: bool,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Progress {
    destination: String,
    previous_tag: String,
    pending: Option<Pending>,
}

fn boundary(c: &Config, tag: &str) -> Result<String, String> {
    let r = read(&receipt_path(c, tag))?.ok_or("missing previous release receipt")?;
    if r.tag != tag
        || r.destination != receipt_destination(c, &r.version)
        || !git::valid_sha(&r.source.commit)
        || r.upload != WriteState::Confirmed
        || r.assignment != WriteState::Confirmed
        || r.receipt.as_ref().is_none_or(String::is_empty)
    {
        return Err("previous internal delivery was not confirmed for this destination".into());
    }
    Ok(r.source.commit)
}

pub(super) fn matches_source(current: &Source, expected: &Source) -> Result<(), String> {
    if current != expected {
        return Err("factory tag was replaced or moved".into());
    }
    Ok(())
}

fn tag_name(head: &str) -> String {
    format!("factory/internal/{head}")
}

fn remote_ref(root: &Path, remote: &str, reference: &str) -> Result<Option<String>, String> {
    let text = git::git_text(root, &["ls-remote", "--refs", remote, reference])?;
    if text.trim().is_empty() {
        return Ok(None);
    }
    let sha = text
        .trim_end()
        .strip_suffix(&format!("\t{reference}"))
        .filter(|s| git::valid_sha(s))
        .ok_or("invalid remote ref")?;
    Ok(Some(sha.to_string()))
}

fn integration(c: &Config, remote: &str) -> Result<String, String> {
    remote_ref(&c.root, remote, "refs/heads/integration")?
        .ok_or_else(|| "missing integration".into())
}

fn prepare(root: &Path, tag: &str, head: &str) -> Result<Source, String> {
    let tree = git::git_text(
        root,
        &["rev-parse", "--verify", &format!("{head}^{{tree}}")],
    )?
    .trim()
    .to_owned();
    // A fresh opaque marker binds crash recovery to the annotation made on this host.
    let marker = tempfile::Builder::new()
        .rand_bytes(24)
        .tempfile()
        .map_err(|_| "cannot allocate tag marker")?;
    let nonce = hash(&marker.path());
    let at = unix_seconds()?;
    let mut child = Command::new("git")
        .arg("mktag")
        .current_dir(root)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "cannot create annotated tag")?;
    let data=format!("object {head}\ntype commit\ntag {tag}\ntagger Factory <release@example.invalid> {at} +0000\n\nInternal TestFlight {nonce}\n");
    let sent = child
        .stdin
        .take()
        .is_some_and(|mut w| w.write_all(data.as_bytes()).is_ok());
    let output = child
        .wait_with_output()
        .map_err(|_| "cannot verify tag creation")?;
    let object = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    if !sent || !output.status.success() || !git::valid_sha(&object) || !git::valid_sha(&tree) {
        return Err("invalid factory tag object".into());
    }
    Ok(Source {
        object,
        commit: head.to_owned(),
        tree,
    })
}

fn count_merges(
    c: &Config,
    remote: &str,
    last: &str,
    head: &str,
    observation: &Observation,
) -> Result<usize, String> {
    git::git_text(
        &c.root,
        &[
            "fetch",
            "--no-tags",
            "--no-write-fetch-head",
            remote,
            "refs/heads/integration",
        ],
    )?;
    let history = git::git_text(
        &c.root,
        &[
            "--no-replace-objects",
            "rev-list",
            "--first-parent",
            "--reverse",
            &format!("{last}..{head}"),
        ],
    )?;
    let list = history.lines().collect::<Vec<_>>();
    let first = list.first().copied().unwrap_or(head);
    if head != last
        && git::git_text(
            &c.root,
            &[
                "--no-replace-objects",
                "rev-list",
                "--parents",
                "-n",
                "1",
                first,
            ],
        )?
        .split_whitespace()
        .nth(1)
            != Some(last)
    {
        return Err("integration no longer descends from the delivered boundary".into());
    }
    observation.count(&list)
}

fn cycle(
    c: &Config,
    remote: &str,
    execute: bool,
    observe: impl Fn() -> Result<Observation, String>,
    green: impl Fn(&str) -> Result<bool, String>,
    ship: impl FnOnce(&str, &Source) -> Result<Receipt, String>,
) -> Result<Value, String> {
    let a = c
        .automatic
        .as_ref()
        .ok_or("automatic delivery is not configured")?;
    let path = c.directory.join("automatic.json");
    let _lock = if execute {
        Some(super::super::state::StateFile::exclusive(path.clone())?)
    } else {
        None
    };
    let mut state: Progress = match fs::read(&path) {
        Ok(bytes) => {
            serde_json::from_slice(&bytes).map_err(|_| "invalid automatic release state")?
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Progress {
            destination: hash(&audience(c)),
            previous_tag: a.previous_tag.clone(),
            pending: None,
        },
        _ => return Err("cannot read automatic release state".into()),
    };
    if state.destination != hash(&audience(c)) {
        return Err("automatic destination changed".into());
    }
    let last = boundary(c, &state.previous_tag)?;
    let observation = observe()?;
    if state.pending.is_none() {
        let head = integration(c, remote)?;
        let count = count_merges(c, remote, &last, &head, &observation)?;
        let due = observation.ready(count);
        let ready = due && green(&head)?;
        if !ready || !execute {
            return Ok(
                json!({"integration":head,"issues":count,"threshold":observation.threshold,"idle":observation.quiet,
                "state":if ready {"ready"}else if due {"waiting_for_ci"}else{"waiting_for_merges_or_idle"}}),
            );
        }
        let tag = tag_name(&head);
        if remote_ref(&c.root, remote, &format!("refs/tags/{tag}"))?.is_some() {
            return Err("refusing to adopt an existing tag".into());
        }
        if integration(c, remote)? != head || !observe()?.ready(count) {
            return Err("integration or factory activity changed before tagging".into());
        }
        state.pending = Some(Pending {
            source: prepare(&c.root, &tag, &head)?,
            version: c.build.testflight.version.clone(),
            tag,
            published: false,
        });
        save(&c.directory, &path, &state)?;
    }
    let pending = state.pending.as_mut().ok_or("missing automatic release")?;
    let tag = pending.tag.clone();
    let source = pending.source.clone();
    if !git::valid_sha(&source.commit)
        || !git::valid_sha(&source.object)
        || tag != tag_name(&source.commit)
    {
        return Err("invalid pending tag".into());
    }
    let completed = read(&receipt_path(c, &tag))?.filter(|r| r.receipt.is_some());
    if pending.version != c.build.testflight.version && completed.is_none() {
        return Err("in-flight tag version changed".into());
    }
    let reference = format!("refs/tags/{tag}");
    if !execute {
        return Ok(json!({"state":"pending","tag":tag,"published":pending.published}));
    }
    if !pending.published {
        if remote_ref(&c.root, remote, &reference)?.is_none() {
            if integration(c, remote)? != source.commit {
                // No remote tag exists. Drop the obsolete local proposal and reconsider next tick.
                state.pending = None;
                save(&c.directory, &path, &state)?;
                return Err("integration changed before publication".into());
            }
            if !green(&source.commit)? {
                return Ok(json!({"state":"waiting_for_ci"}));
            }
            // Create only. Always reconcile against the remote, including a lost push response.
            git::run_git(
                &c.root,
                &[
                    "push",
                    "--no-follow-tags",
                    remote,
                    &format!("{}:{reference}", source.object),
                ],
            )?;
        }
        matches_source(&resolve(&c.root, remote, &tag)?, &source)?;
        pending.published = true;
        save(&c.directory, &path, &state)?;
    }
    matches_source(&resolve(&c.root, remote, &tag)?, &source)?;
    let receipt = match completed {
        Some(r) => r,
        None => ship(&tag, &source)?,
    };
    matches_source(&receipt.source, &source)?;
    if receipt.tag != tag || boundary(c, &tag)? != source.commit {
        return Err("missing matching automatic delivery receipt".into());
    }
    state.previous_tag = tag.clone();
    state.pending = None;
    save(&c.directory, &path, &state)?;
    Ok(json!({"state":"delivered","tag":tag,"version":receipt.version,"build":receipt.number}))
}

pub(super) fn run(c: &Config, execute_cycle: bool) -> Result<Value, String> {
    let remote = format!("https://github.com/{}.git", c.repository);
    let a = c
        .automatic
        .as_ref()
        .ok_or("automatic delivery is not configured")?;
    cycle(
        c,
        &remote,
        execute_cycle,
        || a.observe(),
        |sha| check_once(c, sha, &crate::factory::github::get),
        |tag, source| execute(c, tag, Some(source)),
    )
}
