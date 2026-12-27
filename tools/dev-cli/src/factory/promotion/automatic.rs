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
            // The batch ledger can be stale or unset for dependency waits.
            // Never backdate quietness past the latest scheduler transition.
            quiet: observed_at
                .checked_sub(s.now)
                .is_some_and(|age| age >= p.idle)
                && s.release_idle()
                && (!s.batch_idle() || s.ledger.quiet(observed_at, p.idle)),
            threshold: p.release_count as usize,
        }
    }
    fn count(&self, history: &str) -> Result<usize, String> {
        let receipts: BTreeSet<_> = self.merges.iter().map(String::as_str).collect();
        if receipts.len() != self.merges.len() {
            return Err("duplicate issue merge receipt".into());
        }
        Ok(history
            .lines()
            .filter(|sha| receipts.contains(*sha))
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    clearance: Option<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Progress {
    destination: String,
    previous_tag: String,
    pending: Option<Pending>,
    // Older receipts prove delivery but contain no trustworthy delivery time.
    #[serde(default)]
    cooldown_start: Option<ReleaseTime>,
}

const INTERVAL: Duration = Duration::from_secs(6 * 60 * 60);

#[derive(Clone, Copy, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct ReleaseTime {
    wall: Duration,
    uptime: Duration,
}

impl ReleaseTime {
    fn now() -> Result<Self, String> {
        use rustix::time::{clock_gettime, ClockId};
        Ok(Self {
            wall: std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_err(|_| "invalid clock")?,
            uptime: clock_gettime(ClockId::Monotonic)
                .try_into()
                .map_err(|_| "invalid monotonic clock")?,
        })
    }
}

impl Progress {
    fn cooldown(&mut self, c: &Config, now: ReleaseTime, execute: bool) -> Result<u64, String> {
        // Both clocks must advance six hours. Uptime survives process restart.
        // A reboot can only shorten the measured elapsed time. If either
        // reading regresses past the boundary, start a fresh conservative wait.
        let elapsed = self.cooldown_start.and_then(|start| {
            Some(
                now.wall
                    .checked_sub(start.wall)?
                    .min(now.uptime.checked_sub(start.uptime)?),
            )
        });
        let Some(elapsed) = elapsed else {
            if execute {
                self.cooldown_start = Some(now);
                save(&c.directory, &c.directory.join("automatic.json"), self)?;
            }
            return Ok(INTERVAL.as_secs());
        };
        Ok(INTERVAL.as_secs().saturating_sub(elapsed.as_secs()))
    }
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

pub(super) fn release_tip(c: &Config, remote: &str) -> Result<String, String> {
    let branch = c.release_branch();
    remote_ref(&c.root, remote, &format!("refs/heads/{branch}"))?
        .ok_or_else(|| format!("missing {branch}"))
}

fn prepare(root: &Path, tag: &str, head: &str) -> Result<Source, String> {
    let tree = certified::tree(root, head)?;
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
    if !sent || !output.status.success() || !git::valid_sha(&object) {
        return Err("invalid factory tag object".into());
    }
    Ok(Source {
        object,
        commit: head.to_owned(),
        tree,
    })
}

fn merge_history(c: &Config, remote: &str, last: &str, head: &str) -> Result<String, String> {
    certified::fetch_branch(c, remote)?;
    // Protected promotion may retain integration commits through the second
    // parent. The previously delivered source must still be an ancestor.
    if c.certified_main.is_some() {
        if !certified::descends(&c.root, last, head)? {
            return Err("main no longer descends from the delivered boundary".into());
        }
        return git::git_text(
            &c.root,
            &[
                "--no-replace-objects",
                "rev-list",
                "--reverse",
                &format!("{last}..{head}"),
            ],
        );
    }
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
    let first = history.lines().next().unwrap_or(head);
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
    Ok(history)
}

fn cycle_at(
    c: &Config,
    remote: &str,
    execute: bool,
    clock: impl Fn() -> Result<ReleaseTime, String>,
    observe: impl Fn() -> Result<Observation, String>,
    green: impl Fn(&str) -> Result<bool, String>,
    ship: impl FnOnce(&str, &Source, Option<&str>) -> Result<Receipt, String>,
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
            cooldown_start: None,
        },
        _ => return Err("cannot read automatic release state".into()),
    };
    if state.destination != hash(&audience(c)) {
        return Err("automatic destination changed".into());
    }
    let last = boundary(c, &state.previous_tag)?;
    let observation = observe()?;
    let planned_history = if state.pending.is_none() {
        let remaining = state.cooldown(c, clock()?, execute)?;
        let head = release_tip(c, remote)?;
        let history = merge_history(c, remote, &last, &head)?;
        let clearance = if c.certified_main.is_some() {
            let tree = certified::tree(&c.root, &head)?;
            certified::digest(c, &head, &tree)?
        } else {
            None
        };
        let count = observation.count(&history)?;
        let due = observation.ready(count);
        if remaining > 0 {
            return Ok(
                json!({(c.release_branch()):head,"issues":count,"threshold":observation.threshold,
                "idle":observation.quiet,"state":"cooldown","remaining_seconds":remaining}),
            );
        }
        let ready = due && green(&head)?;
        if !ready || !execute {
            return Ok(
                json!({(c.release_branch()):head,"issues":count,"threshold":observation.threshold,"idle":observation.quiet,
                "state":if ready {"ready"}else if due {"waiting_for_ci"}else{"waiting_for_merges_or_idle"}}),
            );
        }
        let tag = tag_name(&head);
        if remote_ref(&c.root, remote, &format!("refs/tags/{tag}"))?.is_some() {
            return Err("refusing to adopt an existing tag".into());
        }
        let current = observe()?;
        if release_tip(c, remote)? != head || !current.ready(current.count(&history)?) {
            return Err(format!(
                "{} or factory activity changed before tagging",
                c.release_branch()
            ));
        }
        state.pending = Some(Pending {
            source: prepare(&c.root, &tag, &head)?,
            version: c.build.testflight.version.clone(),
            tag,
            published: false,
            clearance,
        });
        save(&c.directory, &path, &state)?;
        Some(history)
    } else {
        None
    };
    let pending = state.pending.as_ref().ok_or("missing automatic release")?;
    let tag = pending.tag.clone();
    let source = pending.source.clone();
    if !git::valid_sha(&source.commit)
        || !git::valid_sha(&source.object)
        || tag != tag_name(&source.commit)
    {
        return Err("invalid pending tag".into());
    }
    let clearance = certified::verify(c, remote, &source)?;
    if pending.clearance != clearance {
        return Err("pending tag QA clearance changed; keep its original delivery mode".into());
    }
    let existing = read(&receipt_path(c, &tag))?;
    let has_receipt = existing.is_some();
    let completed = existing.filter(|r| r.receipt.is_some());
    if pending.version != c.build.testflight.version && completed.is_none() {
        return Err("in-flight tag version changed".into());
    }
    let reference = format!("refs/tags/{tag}");
    if !execute {
        return Ok(json!({"state":"pending","tag":tag,"published":pending.published}));
    }
    if !pending.published {
        if remote_ref(&c.root, remote, &reference)?.is_none() {
            if has_receipt {
                return Err("missing remote tag for existing delivery attempt".into());
            }
            if release_tip(c, remote)? != source.commit {
                // No remote tag exists. Drop the obsolete local proposal and reconsider next tick.
                state.pending = None;
                save(&c.directory, &path, &state)?;
                return Err(format!("{} changed before publication", c.release_branch()));
            }
            // A local proposal may predate this version, or have waited
            // through a CI failure. Only an actual remote tag is in flight.
            let remaining = state.cooldown(c, clock()?, true)?;
            if remaining > 0 {
                return Ok(json!({"state":"cooldown","remaining_seconds":remaining}));
            }
            let history = match planned_history {
                Some(history) => history,
                None => merge_history(c, remote, &last, &source.commit)?,
            };
            if !green(&source.commit)? {
                return Ok(json!({"state":"waiting_for_ci"}));
            }
            let tip = release_tip(c, remote)?;
            let current = observe()?;
            if tip != source.commit || !current.ready(current.count(&history)?) {
                return Err(format!(
                    "{} or factory activity changed before publication",
                    c.release_branch()
                ));
            }
            if certified::digest(c, &source.commit, &source.tree)? != clearance {
                return Err("Main QA clearance changed before tag publication".into());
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
        state
            .pending
            .as_mut()
            .ok_or("missing automatic release")?
            .published = true;
        save(&c.directory, &path, &state)?;
    }
    matches_source(&resolve(&c.root, remote, &tag)?, &source)?;
    if certified::verify(c, remote, &source)? != clearance {
        return Err("Main QA clearance changed before delivery".into());
    }
    let receipt = match completed {
        Some(r) => r,
        None => ship(&tag, &source, clearance.as_deref())?,
    };
    matches_source(&receipt.source, &source)?;
    if receipt.tag != tag
        || receipt.acceptance_qa != clearance.as_deref().unwrap_or("not_run")
        || boundary(c, &tag)? != source.commit
    {
        return Err("missing matching automatic delivery receipt".into());
    }
    // Sample after confirmation, even on recovery after a lost response.
    // Save the boundary and time together under the same exclusive lock.
    state.cooldown_start = Some(clock()?);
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
    cycle_at(
        c,
        &remote,
        execute_cycle,
        ReleaseTime::now,
        || a.observe(),
        |sha| check_once(c, sha, &crate::factory::github::get),
        |tag, source, clearance| execute(c, tag, Some((source, clearance))),
    )
}
