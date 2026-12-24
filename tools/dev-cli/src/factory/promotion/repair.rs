//! A frozen repair is an exact replay of a verified integration PR. A conflict
//! belongs to a worker. Never resolve it here or follow the integration tip.
use super::*;
use std::process::Command;

const CONFLICT: &str = "hold for worker: repair does not apply exactly to the frozen app";
const SCOPE: &str = "expected only regular iOS Swift source and test changes";
const STALE: &str = "wrong or stale release, receipt or repair request";

pub(super) fn tooling(root: &Path, from: &str, to: &str) -> Result<(), String> {
    let files = git_text(
        root,
        &["diff", "--no-renames", "--name-only", "-z", from, to],
    )?;
    if files.split_terminator('\0').all(|p| {
        ["tools/", "docs/factory/", "formal/", "factory/"]
            .iter()
            .any(|prefix| p.starts_with(prefix))
    }) {
        Ok(())
    } else {
        Err("protected main changed outside tooling, reconcile before repair".into())
    }
}

// Validate the whole tail on every later cycle, including any previous cutover.
pub(in crate::factory::promotion) fn lineage(
    root: &Path,
    main: &str,
    frozen: &str,
    head: &str,
) -> Result<Vec<String>, String> {
    Ok(chain(root, main, frozen, head, &[])?.0)
}

pub(super) fn chain(
    root: &Path,
    main: &str,
    frozen: &str,
    head: &str,
    later: &[String],
) -> Result<(Vec<String>, usize), String> {
    let mut expansion = 0;
    let mut tail = Vec::new();
    let mut tip = head.to_string();
    let mut base = main.to_string();
    while tip != frozen {
        if tail.len() >= 16 {
            return Err("too many repairs on this batch".into());
        }
        let parents = commit_parents(root, &tip)?;
        tail.push(tip.clone());
        match parents.as_slice() {
            [first, second] if first == frozen && is_ancestor(root, second, &base)? => break,
            [first, second] if second == &base => {
                let old = git_text(root, &["merge-base", first, second])?
                    .trim()
                    .to_owned();
                tooling(root, &old, second)?;
                tooling(root, first, &tip)?;
                if merge_tree(root, second, first)? != tree(root, &tip)? {
                    return Err(STALE.into());
                }
                base = old;
            }
            [first, through]
                if expansion == 0
                    && later.contains(through)
                    && is_ancestor(root, &base, through)? =>
            {
                // A replacement can have ordinary verified repairs or tooling syncs above it.
                expansion = later.iter().position(|s| s == through).ok_or(STALE)? + 1;
                base = git_text(root, &["merge-base", first, &base])?
                    .trim()
                    .to_string();
            }
            [parent] => {
                let paths = git_text(
                    root,
                    &["diff", "--name-only", "--no-renames", "-z", parent, &tip],
                )?;
                if paths.is_empty()
                    || !paths
                        .split_terminator('\0')
                        .all(|p| p.starts_with("ios/BradOS/"))
                {
                    return Err(SCOPE.into());
                }
            }
            _ => return Err("unexpected release merge".into()),
        }
        tip = parents[0].clone();
    }
    tail.reverse();
    Ok((tail, expansion))
}

pub(super) fn tree(root: &Path, sha: &str) -> Result<String, String> {
    Ok(
        git_text(root, &["rev-parse", "--verify", &format!("{sha}^{{tree}}")])?
            .trim()
            .into(),
    )
}

// The raw deltas include the full old and new object names, modes and paths.
// Even an apparently clean contextual merge must not adapt product code.
pub(in crate::factory::promotion) fn replay(
    root: &Path,
    frozen: &str,
    base: &str,
    merged: &str,
) -> Result<String, String> {
    let delta = |a: &str, b: &str| {
        git_text(
            root,
            &[
                "diff",
                "--raw",
                "--no-abbrev",
                "--no-renames",
                "--no-ext-diff",
                "--no-textconv",
                a,
                b,
            ],
        )
    };
    let source = delta(base, merged)?;
    if source.is_empty()
        || !source.lines().all(|row| {
            row.split_once('\t').is_some_and(|(m, p)| {
                (m.starts_with(":100644 100644 ") || m.starts_with(":000000 100644 "))
                    && p.starts_with("ios/BradOS/")
                    && p.ends_with(".swift")
            })
        })
    {
        return Err(SCOPE.into());
    }
    let result = git_text(
        root,
        &[
            "merge-tree",
            "--write-tree",
            &format!("--merge-base={base}"),
            frozen,
            merged,
        ],
    )
    .map_err(|_| CONFLICT)?;
    let result = result.trim();
    if !valid_sha(result) || delta(frozen, result)? != source {
        return Err(CONFLICT.into());
    }
    Ok(result.into())
}

// Stable metadata means a crash after the leased push can be reconciled
// solely by observing the exact same head. Never copy a host identity.
pub(super) fn commit(
    root: &Path,
    tree: &str,
    parents: &[&str],
    source: &str,
    title: &str,
) -> Result<String, String> {
    let date = git_text(root, &["show", "-s", "--format=%cI", source])?;
    let mut cmd = Command::new("git");
    cmd.current_dir(root)
        .args(["commit-tree", tree, "-m", title]);
    for parent in parents {
        cmd.args(["-p", parent]);
    }
    for role in ["AUTHOR", "COMMITTER"] {
        cmd.env(format!("GIT_{role}_NAME"), "Release Service")
            .env(format!("GIT_{role}_EMAIL"), "release@example.invalid")
            .env(format!("GIT_{role}_DATE"), date.trim());
    }
    let out = cmd.output().map_err(|_| STALE)?;
    let sha = String::from_utf8(out.stdout).map_err(|_| STALE)?;
    if !out.status.success() || !valid_sha(sha.trim()) {
        return Err(STALE.into());
    }
    Ok(sha.trim().into())
}

pub(super) fn record(dir: &Path, name: &str, value: Value) -> Result<(), String> {
    let path = dir.join(name);
    if path.exists() {
        return if read::<Value>(&path)? == value {
            Ok(())
        } else {
            Err(STALE.into())
        };
    }
    let mut tmp = tempfile::NamedTempFile::new_in(dir).map_err(|_| STALE)?;
    serde_json::to_writer(&mut tmp, &value).map_err(|_| STALE)?;
    tmp.as_file().sync_all().map_err(|_| STALE)?;
    tmp.persist_noclobber(path).map_err(|_| STALE)?;
    fs::File::open(dir)
        .and_then(|d| d.sync_all())
        .map_err(|_| STALE.to_string())
}

pub(super) fn guard(
    cfg: &Config,
    s: &PromotionState,
    number: u64,
    previous: &str,
) -> Result<(), String> {
    let p = &s.preview;
    let prior_pr = s.promotion_pr.as_ref().ok_or(STALE)?;
    let old_dir = cfg.directory.join(p.identity());
    if s.schema != 1
        || s.repository != "carterbs/brad-os"
        || p.repository != s.repository
        || s.sync_pr != 0
        || p.sync_pr != 0
        || prior_pr.number != number
        || p.integration_sha != previous
        || !valid_promotion_pr(prior_pr, p)
        || s.pr_create != WriteState::Confirmed
        || s.merge != WriteState::NotStarted
        || s.release.is_some()
        || s.dot_marker.is_some()
        || s.merge_sha.is_some()
        || prior_pr.merged
        || prior_pr.draft
        || prior_pr.state != "open"
        || prior_pr.author.is_empty()
        || s.writes.promotion_merge != 0
        || s.writes.testflight_upload != 0
        || s.writes.testflight_group_assignment != 0
        || ["dot.json", "sent.json", "hold.json", "evidence.json"]
            .iter()
            .any(|name| old_dir.join(name).exists() || cfg.directory.join(name).exists())
    {
        return Err("hold: wrong batch or review or merge already attempted".into());
    }
    Ok(())
}

pub(in crate::factory::promotion) fn run<G: GitHubProvider>(
    args: &[String],
    provider: impl Fn(String) -> G,
) -> Result<Value, String> {
    let [action, config, file, pr, number, prior, previous, merge, source, rest @ ..] = args else {
        return Err(STALE.into());
    };
    let publish = match rest {
        [] => None,
        [flag, plan] if flag == "--publish" => Some(plan),
        _ => return Err(STALE.into()),
    };
    let number = number.parse::<u64>().map_err(|_| STALE)?;
    if action != "repair"
        || config != "--config"
        || pr != "--pr"
        || prior != "--previous"
        || merge != "--merge"
        || number == 0
        || !valid_sha(previous)
        || !valid_sha(source)
    {
        return Err(STALE.into());
    }
    let cfg = private_config(Path::new(file))?;
    let (mut store, saved) = state::StateFile::open(&cfg.directory.join("active.json"))?;
    let mut s = saved.ok_or(STALE)?;
    guard(&cfg, &s, number, previous)?;
    let p = &s.preview;
    let prior_pr = s.promotion_pr.as_ref().ok_or(STALE)?;
    let old_dir = cfg.directory.join(p.identity());
    let root = &cfg.root;
    fetch(root)?;
    let main = current_ref(root, "main")?;
    let policy: Policy = read(&cfg.policy)?;
    let snapshot = Store::release_snapshot(&cfg.database, &policy)?;
    let range = history(root, &main)?;
    let eligible = receipts(&snapshot, &range)?;
    let threshold = policy.release_count as usize;
    let cutoff = replace::cutoff(&old_dir, &s, threshold)?;
    let replacement = old_dir
        .join(replace::PROOF)
        .try_exists()
        .map_err(|_| STALE)?;
    let n = s.issues.len();
    let old: Candidate = read(&old_dir.join("candidate.json"))?;
    if n == 0
        || eligible.get(n - 1).map(|v| &v.1) != Some(&cutoff)
        || s.issues != eligible.iter().take(n).map(|e| e.0).collect::<Vec<_>>()
        || !is_ancestor(root, &p.main_sha, previous)?
        || !is_ancestor(root, &p.main_sha, &main)?
        || *p
            != preview(
                root,
                &p.main_sha,
                &p.sync_sha,
                previous,
                &history(root, &p.main_sha)?,
            )?
        || old != Candidate::freeze(&snapshot, &p.main_sha, previous, p.commits.clone())?
        || old.intents.len() != n
    {
        return Err(STALE.into());
    }
    let (id, _) = eligible
        .iter()
        .skip(n)
        .find(|e| e.1 == *source)
        .ok_or(STALE)?;
    let issue = &snapshot.issues[id];
    let repair_pr = issue
        .pr
        .as_ref()
        .ok_or(STALE)?
        .parse::<u64>()
        .map_err(|_| STALE)?;
    let branch = p.branch();
    let mut github = provider(branch.clone());
    let fix = github.promotion_pr(repair_pr)?;
    if fix.number != repair_pr
        || !fix.merged
        || fix.state != "closed"
        || fix.draft
        || fix.merge_sha.as_ref() != Some(source)
        || fix.head_sha != issue.head
        || fix.head_ref != format!("factory/issue-{id}")
        || fix.base_ref != "integration"
        || fix.head_repository != s.repository
        || fix.base_repository != s.repository
        || commit_parents(root, source)? != [fix.base_sha.as_str(), fix.head_sha.as_str()]
        || hash(&issue.intent) != issue.digest
        || !issue
            .intent
            .outcome
            .split(|c: char| !c.is_ascii_hexdigit())
            .any(|word| word == previous)
    {
        return Err("unverified or unrelated repair receipt".into());
    }
    check_reverts(root, &fix.base_sha, source)?;
    check_reverts(root, source, &current_ref(root, "integration")?)?;
    let describe = |base: &str, head: &str| -> Result<_, String> {
        let next = preview(root, base, &p.sync_sha, head, &history(root, base)?)?;
        let candidate = Candidate::freeze(&snapshot, base, head, next.commits.clone())?;
        if old.intents != candidate.intents {
            return Err(STALE.into());
        }
        let receipt = json!({
            "pr":number,"previous":previous,"base":base,"head":head,"tree":tree(root,head)?,
            "merge":source,"source_pr":repair_pr,"plan":hash(&(number,previous,source,repair_pr,&candidate)),
            "batch":next.identity(),"manifest":hash(&candidate),
        });
        Ok((next, candidate, receipt))
    };
    // A previous publish may have reached GitHub before the local transaction
    // committed. Verify its immutable plan against its own base first. Never
    // infer an authorized repair from seeing a different remote head alone.
    let reference = format!("refs/heads/{branch}");
    git_text(root, &["fetch", "--no-tags", "origin", &reference])?;
    let tip = git_text(root, &["rev-parse", "--verify", "FETCH_HEAD^{commit}"])?
        .trim()
        .to_owned();
    if !valid_sha(&tip) {
        return Err(STALE.into());
    }
    let mut recovered = None;
    let base = if tip == *previous {
        p.main_sha.clone()
    } else {
        let base = git_text(root, &["merge-base", &tip, &main])?
            .trim()
            .to_owned();
        if !is_ancestor(root, previous, &tip)? || !is_ancestor(root, &p.main_sha, &base)? {
            return Err(STALE.into());
        }
        let (prior, frozen, proof) = describe(&base, &tip)?;
        let staged = cfg.directory.join(prior.identity());
        if read::<Value>(&staged.join("repair.json"))? != proof
            || read::<Candidate>(&staged.join("candidate.json"))? != frozen
        {
            return Err(STALE.into());
        }
        recovered = Some(proof);
        base
    };
    let parent = if main == base {
        tip.clone()
    } else {
        tooling(root, &base, &main)?;
        let synced = merge_tree(root, &main, &tip)?;
        tooling(root, &tip, &synced)?;
        commit(
            root,
            &synced,
            &[&tip, &main],
            source,
            "Sync protected tooling into the frozen release",
        )?
    };
    let head = if recovered.is_some() {
        parent
    } else {
        let result = replay(root, &parent, &fix.base_sha, source)?;
        commit(
            root,
            &result,
            &[&parent],
            source,
            &format!("Apply verified iOS repair #{repair_pr} ({source})"),
        )?
    };
    let (new, candidate, receipt) = describe(&main, &head)?;
    check_refs(root, &new)?;
    let summary = |published| {
        let mut response = receipt.clone();
        response["published"] = json!(published);
        if recovered.is_some() {
            response["reconciled"] = json!(tip);
        }
        response
    };
    let observe = |g: &mut G| -> Result<PullRequest, String> {
        g.protection("main")?.validate()?;
        let current = g.promotion_pr(number)?;
        let mut expected = new.clone();
        expected.integration_sha = current.head_sha.clone();
        // A PR may still report its previous base before a tooling sync.
        if current.head_sha == tip && tip != head && current.base_sha == base {
            expected.main_sha = base.clone();
        }
        if !valid_promotion_pr(&current, &expected)
            || current.number != number
            || current.author != prior_pr.author
            || current.draft
            || current.merged
            || current.state != "open"
            || current_promotion_prs(root, &expected, g)? != [current.clone()]
            || git_text(root, &["ls-remote", "--refs", "origin", &reference])?.trim()
                != format!("{}\t{reference}", current.head_sha)
        {
            return Err(STALE.into());
        }
        Ok(current)
    };
    let observed = observe(&mut github)?;
    if observed.head_sha != tip {
        return Err(STALE.into());
    }
    let Some(key) = publish else {
        return Ok(summary(false));
    };
    if receipt["plan"] != *key {
        if recovered
            .as_ref()
            .is_some_and(|stored| stored["plan"] == *key)
        {
            // The old authorization cannot publish even a tooling-only change.
            return Ok(summary(false));
        }
        return Err(STALE.into());
    }
    let dir = cfg.directory.join(new.identity());
    fs::create_dir_all(&dir).map_err(|_| STALE)?;
    for entry in fs::read_dir(&dir).map_err(|_| STALE)? {
        let name = entry.map_err(|_| STALE)?.file_name();
        if name != "candidate.json"
            && name != "repair.json"
            && !(replacement && name == replace::PROOF)
            && !(!replacement && n > threshold && name == supersede::PROOF)
        {
            return Err("unexpected previous evidence".into());
        }
    }
    record(&dir, "candidate.json", json!(candidate))?;
    record(&dir, "repair.json", receipt.clone())?;
    if replacement {
        record(
            &dir,
            replace::PROOF,
            replace::scope(&new, &s.issues, &candidate, threshold),
        )?;
    } else if n > threshold {
        supersede::carry(&old_dir, &dir, &receipt)?;
    }
    if tip != head {
        // A fast-forward with an exact old-value lease. On lost response only
        // the remote branch and matching protected PR can confirm success.
        if !is_ancestor(root, &tip, &head)? {
            return Err(STALE.into());
        }
        run_git(
            root,
            &[
                "push",
                &format!("--force-with-lease={reference}:{tip}"),
                "origin",
                &format!("{head}:{reference}"),
            ],
        )?;
    }
    let after = observe(&mut provider(branch.clone()))?;
    if after.head_sha != head {
        return Err(STALE.into());
    }
    fetch(root)?;
    check_refs(root, &new)?;
    record(&old_dir, "superseded.json", json!(s))?;
    let response = summary(true);
    s.preview = new;
    s.promotion_pr = Some(after);
    s.candidate_qa = None;
    store.save(&s)?;
    Ok(response)
}
