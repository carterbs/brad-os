//! A one-time expansion of a held batch. Keep the original PR branch anchor,
//! take a pinned prefix of approved product receipts and leave later work out.
use super::*;
use std::process::Command;

const STALE: &str = "stale or incomplete supersession";
const SCOPE: &str = "unverified product changes in supersession";
const WORKER: &str = "hold for an exact protected worker resolution";
pub(super) const PROOF: &str = "supersession.json";

pub(super) fn history_with_tail(
    root: &Path,
    main: &str,
    range: &[String],
    end: usize,
    head: &str,
) -> Result<Vec<String>, String> {
    let (tail, added) = repair::chain(root, main, &range[end], head, &range[end + 1..])?;
    let mut history = range[..=end + added].to_vec();
    history.extend(tail);
    Ok(history)
}

// Preserve the scope of a verified expansion across later narrow repairs.
// Rebind all mutable identities, leaving the original receipt immutable.
pub(super) fn carry(old_dir: &Path, dir: &Path, repair: &Value) -> Result<(), String> {
    let original: Value = read(&old_dir.join(PROOF))?;
    let mut scope = original["scope"].clone();
    if original["plan"] != hash(&scope) || scope["head"] != repair["previous"] {
        return Err(STALE.into());
    }
    scope["parent_plan"] = original["plan"].clone();
    scope["repair_plan"] = repair["plan"].clone();
    for field in ["base", "head", "tree", "batch", "manifest"] {
        scope[field] = repair[field].clone();
    }
    repair::record(dir, PROOF, json!({"plan":hash(&scope),"scope":scope}))
}

// Only a durable plan bound to this exact manifest can change the threshold.
// Ordinary cycles still use the policy count, including after delivery.
pub(super) fn cutoff(dir: &Path, s: &PromotionState, n: usize) -> Result<String, String> {
    let p = &s.preview;
    let path = dir.join(PROOF);
    if n > 0 && s.issues.len() == n && !path.exists() {
        return Ok(p.sync_sha.clone());
    }
    let proof: Value = read(&path)?;
    let plan = &proof["scope"];
    let c: Candidate = read(&dir.join("candidate.json"))?;
    let through = plan["through"].as_str().ok_or(STALE)?;
    if n == 0
        || s.issues.len() <= n
        || plan["threshold"] != n
        || proof["plan"] != hash(plan)
        || plan["batch"] != p.identity()
        || plan["manifest"] != hash(&c)
        || plan["issues"] != json!(s.issues)
        || plan["pr"] != json!(s.promotion_pr.as_ref().ok_or(STALE)?.number)
        || c.history != p.commits
        || c.main != p.main_sha
        || c.integration != p.integration_sha
        || c.intents.len() != s.issues.len()
        || c.intents.get(&s.issues[n - 1]).map(|x| &x.0) != Some(&p.sync_sha)
        || c.intents
            .get(s.issues.last().ok_or(STALE)?)
            .map(|x| x.0.as_str())
            != Some(through)
    {
        return Err(STALE.into());
    }
    Ok(through.into())
}

fn changed(root: &Path, a: &str, b: &str) -> Result<Vec<String>, String> {
    Ok(
        git_text(root, &["diff", "--no-renames", "--name-only", "-z", a, b])?
            .split_terminator('\0')
            .map(str::to_string)
            .collect(),
    )
}

fn product(path: &str) -> bool {
    path.starts_with("ios/")
        || path.starts_with("packages/")
        || path == "docs/conventions/ios-swift.md"
}

// Apply only the selected product projection to the existing release with
// protected main tooling. No checkout or change to the operator's index.
fn project(root: &Path, baseline: &str, source: &str) -> Result<String, String> {
    let tmp = tempfile::tempdir().map_err(|_| STALE)?;
    let index = |args: &[&str]| {
        let out = Command::new("git")
            .current_dir(root)
            .env("GIT_INDEX_FILE", tmp.path().join("index"))
            .env("GIT_LITERAL_PATHSPECS", "1")
            .args(args)
            .output()
            .map_err(|_| STALE)?;
        if !out.status.success() {
            return Err(STALE);
        }
        String::from_utf8(out.stdout).map_err(|_| STALE)
    };
    index(&["read-tree", baseline])?;
    let files = changed(root, baseline, source)?;
    let mut args = vec!["restore", "--staged", "--source", source, "--"];
    args.extend(files.iter().map(String::as_str).filter(|p| product(p)));
    if args.len() > 5 {
        index(&args)?;
    }
    let tree = index(&["write-tree"])?.trim().to_owned();
    if !valid_sha(&tree)
        || changed(root, &tree, source)?.iter().any(|p| product(p))
        || changed(root, baseline, &tree)?.iter().any(|p| !product(p))
    {
        return Err(SCOPE.into());
    }
    Ok(tree)
}

fn verify_source(
    g: &mut impl GitHubProvider,
    root: &Path,
    s: &Snapshot,
    entry: &(u64, String),
    protection: &Protection,
) -> Result<PullRequest, String> {
    let (id, sha) = entry;
    let issue = &s.issues[id];
    let number = issue
        .pr
        .as_ref()
        .ok_or(STALE)?
        .parse::<u64>()
        .map_err(|_| STALE)?;
    let pr = g.promotion_pr(number)?;
    if number == 0
        || pr.number != number
        || !pr.merged
        || pr.state != "closed"
        || pr.draft
        || pr.head_repository != "carterbs/brad-os"
        || pr.base_repository != pr.head_repository
        || pr.head_ref != format!("factory/issue-{id}")
        || pr.base_ref != "integration"
        || pr.head_sha != issue.head
        || pr.merge_sha.as_ref() != Some(sha)
        || commit_parents(root, sha)? != [pr.base_sha.as_str(), pr.head_sha.as_str()]
        || repair::tree(root, sha)? != merge_tree(root, &pr.base_sha, &pr.head_sha)?
        || issue.decision.trim().is_empty()
        || s.paused.contains(id)
        || hash(&issue.intent) != issue.digest
    {
        return Err(SCOPE.into());
    }
    let gates = g.gates(&pr, &pr.head_sha)?;
    let green = |r: &RequiredCheck| {
        let mut rows = gates
            .checks
            .iter()
            .filter(|c| c.head_sha == pr.head_sha && c.name == r.name && c.app_id == r.app_id);
        let Some(row) = rows.next() else { return false };
        row.status == "completed"
            && row.conclusion.as_deref() == Some("success")
            && rows.next().is_none()
    };
    if gates.pr_number != number
        || gates.head_sha != pr.head_sha
        || gates.base_sha != pr.base_sha
        || !protection.checks.iter().all(green)
    {
        return Err("missing exact source CI".into());
    }
    Ok(pr)
}

fn combine(
    root: &Path,
    base: &str,
    through: &str,
    previous: &str,
) -> Result<(String, Vec<String>), String> {
    let result = run_git(
        root,
        &[
            "merge-tree",
            "--write-tree",
            "--name-only",
            "-z",
            &format!("--merge-base={base}"),
            through,
            previous,
        ],
    )?;
    let data = String::from_utf8(result.stdout).map_err(|_| WORKER)?;
    let mut rows = data.split('\0');
    let tree = rows.next().ok_or(WORKER)?;
    let conflicts: Vec<_> = rows
        .take_while(|s| !s.is_empty())
        .map(str::to_owned)
        .collect();
    if !valid_sha(tree) || result.status.code() != Some(i32::from(!conflicts.is_empty())) {
        return Err(WORKER.into());
    }
    Ok((tree.into(), conflicts))
}

// A worker may resolve the conflicting files only. All clean files must agree
// with the automatic three-way result, including their paths and modes.
fn resolved(
    root: &Path,
    through: &str,
    base: &str,
    source: &str,
    auto: &str,
    files: &[String],
    conflicts: &[String],
) -> Result<String, String> {
    if changed(root, base, source)? != files || conflicts.is_empty() {
        return Err(WORKER.into());
    }
    let entry = |sha: &str, path: &str| {
        git_text(root, &["--literal-pathspecs", "ls-tree", sha, "--", path])
    };
    for path in files {
        let new = entry(source, path)?;
        if entry(through, path)? != entry(base, path)?
            || !new.starts_with("100644 blob ")
            || (!conflicts.contains(path) && new != entry(auto, path)?)
        {
            return Err(WORKER.into());
        }
    }
    let (tree, left) = combine(root, base, through, source)?;
    if !left.is_empty()
        || changed(root, auto, &tree)? != conflicts
        || !run_git(root, &["diff", "--check", through, &tree])?
            .status
            .success()
    {
        return Err(WORKER.into());
    }
    Ok(tree)
}

// A branch update can occur before the controller stages a replacement.
// Accept only the exact clean tooling merge of the held tip and the
// protected anchor. Reconstruct that same parent after a lost response.
fn release_parent(
    root: &Path,
    previous: &str,
    anchor: &str,
    synced: &str,
    tip: &str,
) -> Result<String, String> {
    if tip != previous {
        let chain = git_text(
            root,
            &[
                "rev-list",
                "--first-parent",
                "--reverse",
                &format!("{previous}..{tip}"),
            ],
        )?;
        if let Some(first) = chain.lines().next() {
            if commit_parents(root, first)? == [previous, anchor] {
                if repair::tree(root, first)? != synced {
                    return Err(STALE.into());
                }
                repair::tooling(root, previous, first)?;
                return Ok(first.into());
            }
        }
    }
    Ok(previous.into())
}

// Match the two accepted trees to the same Code task and revision.
// A stopped retry in between provides no proof of its own.
fn submitted_pair(
    s: &Snapshot,
    id: u64,
    base: &str,
    original: &str,
    old_tree: &str,
    new_tree: &str,
) -> bool {
    use crate::factory::{Kind, RunPhase, Status};
    let issue = &s.issues[&id];
    issue.tasks.values().any(|task| {
        let Status::Satisfied(mut n) = task.status else {
            return false;
        };
        if task.spec.kind != Kind::Code {
            return false;
        }
        let mut latest = true;
        loop {
            let Some(r) = s.runs.get(&n) else {
                return false;
            };
            if r.issue != id
                || r.key != task.spec.key
                || r.revision != issue.revision
                || r.stopped.is_none()
                || r.quarantine.is_some()
                || s.attention.contains(&n)
                || s.recovering.contains(&n)
            {
                return false;
            }
            let Some(source) = s.assigned_sources.get(&n) else {
                return false;
            };
            if let Some(proof) = s.proofs.get(&n) {
                let (expected, tree) = if latest {
                    (original, new_tree)
                } else {
                    (base, old_tree)
                };
                if !matches!(&r.phase, RunPhase::Stopped(reason) if reason == "Submitted")
                    || source != expected
                    || proof.head != expected
                    || proof.tree.as_deref() != Some(tree)
                {
                    return false;
                }
                if !latest {
                    return true;
                }
                latest = false;
            } else if latest
                || source != original
                || !matches!(&r.phase, RunPhase::Stopped(reason) if reason == "blocked")
            {
                return false;
            }
            let Some(parent) = r.parent.filter(|p| *p < n) else {
                return false;
            };
            n = parent;
        }
    })
}

// A verified repair can have a final two-parent refresh with integration.
// Only the generated project may require resolution in this second merge.
// Never use that later tree as the source of the release delta.
fn worker_input(
    root: &Path,
    s: &Snapshot,
    id: u64,
    head: &str,
    fork: &str,
    conflicts: &[String],
) -> Result<(String, String), String> {
    const PROJECT: &str = "ios/BradOS/BradOS.xcodeproj/project.pbxproj";
    let parents = commit_parents(root, head)?;
    let (original, baseline) = match parents.as_slice() {
        [_] => return Ok((fork.into(), head.into())),
        [original, baseline] => (original, baseline),
        _ => return Err(WORKER.into()),
    };
    let inputs = commit_parents(root, original)?;
    let [base] = inputs.as_slice() else {
        return Err(WORKER.into());
    };
    if baseline != fork
        || !conflicts.iter().any(|p| p == PROJECT)
        || !submitted_pair(
            s,
            id,
            base,
            original,
            &repair::tree(root, original)?,
            &repair::tree(root, head)?,
        )
    {
        return Err(WORKER.into());
    }
    let (auto, overlap) = combine(root, base, original, baseline)?;
    if overlap != [PROJECT]
        || changed(root, &auto, head)? != overlap
        || !git_text(root, &["ls-tree", head, "--", PROJECT])?.starts_with("100644 blob ")
        || !run_git(root, &["diff", "--check", baseline, head])?
            .status
            .success()
    {
        return Err(WORKER.into());
    }
    Ok((base.clone(), original.clone()))
}

pub(in crate::factory::promotion) fn run<G: GitHubProvider>(
    args: &[String],
    provider: impl Fn(String) -> G,
) -> Result<Value, String> {
    let [action, config, file, pr, num, batch, prior, target, through, ids, list, rest @ ..] = args
    else {
        return Err(STALE.into());
    };
    let (resolution, rest) = match rest {
        [flag, sha, tail @ ..] if flag == "--resolution" && valid_sha(sha) => (Some(sha), tail),
        _ => (None, rest),
    };
    let publish = match rest {
        [] => None,
        [flag, key] if flag == "--publish" => Some(key),
        _ => return Err(STALE.into()),
    };
    let number = num.parse::<u64>().map_err(|_| STALE)?;
    let issues = list
        .split(',')
        .map(str::parse::<u64>)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| STALE)?;
    if action != "supersede"
        || config != "--config"
        || pr != "--pr"
        || batch != "--batch"
        || target != "--through"
        || ids != "--issues"
        || !valid_sha(through)
        || number == 0
    {
        return Err(STALE.into());
    }
    let cfg = private_config(Path::new(file))?;
    let root = &cfg.root;
    let (mut store, saved) = state::StateFile::open(&cfg.directory.join("active.json"))?;
    let mut s = saved.ok_or(STALE)?;
    let p = &s.preview;
    let previous = &p.integration_sha;
    if p.identity() != *prior {
        return Err(STALE.into());
    }
    repair::guard(&cfg, &s, number, previous)?;
    let prior_pr = s.promotion_pr.as_ref().ok_or(STALE)?;
    let old_dir = cfg.directory.join(prior);
    let old: Candidate = read(&old_dir.join("candidate.json"))?;
    let branch = p.branch();
    let reference = format!("refs/heads/{branch}");
    fetch(root)?;
    git_text(root, &["fetch", "--no-tags", "origin", &reference])?;
    let main = current_ref(root, "main")?;
    // Reconstruct the original replacement independently of later main
    // movement. Any subsequent tooling sync needs its own plan.
    let merge_base = |tip: &str| -> Result<String, String> {
        Ok(git_text(root, &["merge-base", tip, &main])?
            .trim()
            .to_owned())
    };
    let anchor = merge_base(through)?;
    let range = history(root, &main)?;
    let policy: Policy = read(&cfg.policy)?;
    let n = policy.release_count as usize;
    let snapshot = Store::release_snapshot(&cfg.database, &policy)?;
    let eligible = receipts(&snapshot, &range)?;
    let prefix = eligible.get(..issues.len()).ok_or(STALE)?;
    if n == 0
        || n >= issues.len()
        || prefix[n - 1].1 != p.sync_sha
        || s.issues != issues[..n]
        || prefix.last().map(|e| &e.1) != Some(through)
        || prefix.iter().map(|e| e.0).ne(issues.iter().copied())
        || issues.iter().any(|id| {
            snapshot.paused.contains(id) || snapshot.issues[id].decision.trim().is_empty()
        })
        || !is_ancestor(root, &p.main_sha, previous)?
        || !is_ancestor(root, &p.main_sha, &main)?
        || !is_ancestor(root, &p.main_sha, &anchor)?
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
        return Err("wrong approved prefix, original manifest or base".into());
    }
    check_reverts(root, &p.sync_sha, &current_ref(root, "integration")?)?;
    repair::tooling(root, &p.main_sha, &main)?;
    repair::tooling(root, &p.main_sha, &anchor)?;
    let synced = merge_tree(root, &anchor, previous)?;
    repair::tooling(root, previous, &synced)?;
    let mut g = provider(branch.clone());
    let protection = g.protection("main")?;
    protection.validate()?;
    // Match every product-changing first-parent commit. A benign final diff
    // alone cannot establish that the intervening changes were authorized.
    let product_log = git_text(
        root,
        &[
            "log",
            "--first-parent",
            "--reverse",
            "--format=%H",
            &format!("{}..{through}", p.sync_sha),
            "--",
            "ios/",
            "packages/",
            "docs/conventions/ios-swift.md",
        ],
    )?;
    if product_log
        .lines()
        .ne(prefix[n..].iter().map(|e| e.1.as_str()))
    {
        return Err(SCOPE.into());
    }
    for entry in &prefix[n..] {
        let source = verify_source(&mut g, root, &snapshot, entry, &protection)?;
        if changed(root, &source.base_sha, &entry.1)?
            .iter()
            .any(|p| !product(p))
        {
            return Err(SCOPE.into());
        }
    }
    // Verify every sync, including the initial cutover. Keep all validated
    // tooling on both sides of the delta, even when syncs separate repairs.
    for sha in repair::lineage(root, &p.main_sha, &p.sync_sha, previous)? {
        if let [parent, _] = commit_parents(root, &sha)?.as_slice() {
            repair::tooling(root, parent, &sha)?;
        }
    }
    let base = project(root, previous, &p.sync_sha)?;
    let files = changed(root, &base, previous)?;
    let (auto, conflicts) = combine(root, &base, through, previous)?;
    if files.iter().any(|p| !p.starts_with("ios/BradOS/"))
        || conflicts.iter().any(|p| !files.contains(p))
    {
        return Err(SCOPE.into());
    }
    let observe = |github: &mut G| -> Result<PullRequest, String> {
        let current = github.promotion_pr(number)?;
        let mut expected = p.clone();
        expected.integration_sha = current.head_sha.clone();
        // GitHub can retain the original base on the untouched PR. Only
        // that exact old pair is a valid input. Readback of the new head
        // and every later CI gate must identify current protected main.
        if current.head_sha != *previous {
            if !valid_sha(&current.head_sha) {
                return Err(STALE.into());
            }
            expected.main_sha = if current.base_sha == main {
                main.clone()
            } else {
                merge_base(&current.head_sha)?
            };
        } else if current.base_sha != p.main_sha {
            expected.main_sha = main.clone();
        }
        if current.number != number
            || !valid_promotion_pr(&current, &expected)
            || current.author != prior_pr.author
            || current.draft
            || current.merged
            || current.state != "open"
            || current_promotion_prs(root, &expected, github)? != [current.clone()]
            || git_text(root, &["ls-remote", "--refs", "origin", &reference])?.trim()
                != format!("{}\t{reference}", current.head_sha)
            || git_text(root, &["ls-remote", "--refs", "origin", "refs/heads/main"])?.trim()
                != format!("{main}\trefs/heads/main")
        {
            return Err("stale release PR or protected ref".into());
        }
        Ok(current)
    };
    let observed = observe(&mut g)?;
    let parent_tip = release_parent(root, previous, &anchor, &synced, &observed.head_sha)?;
    let criteria = issues
        .iter()
        .map(|id| snapshot.issues[id].intent.criteria.len())
        .sum::<usize>();
    let result = if let Some(merge) = resolution {
        let entry = eligible
            .iter()
            .skip(issues.len())
            .find(|e| &e.1 == merge)
            .ok_or(WORKER)?;
        let intent = &snapshot.issues[&entry.0].intent;
        if [previous, through].iter().any(|sha| {
            !intent
                .outcome
                .split(|c: char| !c.is_ascii_hexdigit())
                .any(|word| word == **sha)
        }) {
            return Err(WORKER.into());
        }
        let worker = verify_source(&mut g, root, &snapshot, entry, &protection)?;
        // verify_source has checked both parents, the exact PR head's CI and
        // the complete protected merge tree. A later integration edit can
        // share a path with a repair without being part of that repair.
        let fork = git_text(
            root,
            &["merge-base", "--all", &worker.base_sha, &worker.head_sha],
        )?;
        let fork = fork.trim();
        let (input, source) =
            worker_input(root, &snapshot, entry.0, &worker.head_sha, fork, &conflicts)?;
        if !valid_sha(fork)
            || !range.iter().any(|sha| sha == fork)
            || !range.contains(&input)
            || !is_ancestor(root, through, &input)?
            || !is_ancestor(root, &input, fork)?
            || changed(root, &worker.base_sha, merge)? != files
        {
            return Err(WORKER.into());
        }
        // Compare the original submission to the frozen inputs and automatic
        // outputs without reversing later edits on the integration branch.
        resolved(root, through, &input, &source, &auto, &files, &conflicts)?
    } else if !conflicts.is_empty() {
        if publish.is_some() || observed.head_sha != parent_tip {
            return Err(WORKER.into());
        }
        return Ok(json!({
            "published":false, "hold":WORKER, "conflicts":conflicts, "required_paths":files,
            "pr":number, "prior":prior, "previous":previous, "base":main,
            "through":through, "issues":issues, "criteria":criteria
        }));
    } else {
        auto
    };
    let tree = project(root, &synced, &result)?;
    let initial = repair::commit(
        root,
        &tree,
        &[&parent_tip, through],
        resolution.unwrap_or(through),
        "Reconcile verified product receipts with the frozen release",
    )?;
    let describe = |base: &str, head: &str| -> Result<_, String> {
        let next = preview(root, base, &p.sync_sha, head, &history(root, base)?)?;
        let candidate = Candidate::freeze(&snapshot, base, head, next.commits.clone())?;
        if candidate.intents.len() != issues.len()
            || old
                .intents
                .iter()
                .any(|(id, intent)| candidate.intents.get(id) != Some(intent))
        {
            return Err(STALE.into());
        }
        let scope = json!({
            "pr":number, "prior":prior, "previous":previous, "base":base, "through":through,
            "issues":issues, "threshold":n, "criteria":criteria, "resolution":resolution,
            "tree":repair::tree(root,head)?, "head":head, "batch":next.identity(),
            "manifest":hash(&candidate), "previous_manifest":hash(&old)
        });
        let proof = json!({"plan":hash(&scope),"scope":scope});
        Ok((next, candidate, proof))
    };
    // A lost response may leave the PR on a staged commit with the old
    // protected base. Reconcile only an exact durable receipt and manifest.
    let tip = &observed.head_sha;
    let mut recovered = None;
    let (parent, base) = if tip == &parent_tip {
        (&initial, anchor)
    } else {
        let base = merge_base(tip)?;
        if !is_ancestor(root, &initial, tip)? || !is_ancestor(root, &anchor, &base)? {
            return Err(STALE.into());
        }
        repair::tooling(root, &initial, tip)?;
        let (staged, prior_candidate, proof) = describe(&base, tip)?;
        let prior_dir = cfg.directory.join(staged.identity());
        if read::<Value>(&prior_dir.join(PROOF))? != proof
            || read::<Candidate>(&prior_dir.join("candidate.json"))? != prior_candidate
        {
            return Err(STALE.into());
        }
        recovered = Some(proof["plan"].clone());
        (tip, base)
    };
    let head = if base == main {
        parent.clone()
    } else {
        repair::tooling(root, &base, &main)?;
        let synced = merge_tree(root, &main, parent)?;
        repair::tooling(root, parent, &synced)?;
        repair::commit(
            root,
            &synced,
            &[parent, &main],
            resolution.unwrap_or(through),
            "Sync protected tooling into the replacement batch",
        )?
    };
    let (next, candidate, proof) = describe(&main, &head)?;
    check_refs(root, &next)?;
    let dir = cfg.directory.join(next.identity());
    let mut scope = proof["scope"].clone();
    scope["plan"] = proof["plan"].clone();
    scope["published"] = json!(false);
    if recovered.is_some() {
        scope["reconciled"] = json!(tip);
    }
    let Some(key) = publish else { return Ok(scope) };
    if proof["plan"] != *key {
        if recovered.as_ref().is_some_and(|old| old == key) {
            return Ok(scope);
        }
        return Err(STALE.into());
    }
    fs::create_dir_all(&dir).map_err(|_| STALE)?;
    for entry in fs::read_dir(&dir).map_err(|_| STALE)? {
        let name = entry.map_err(|_| STALE)?.file_name();
        if name != "candidate.json" && name != PROOF {
            return Err(STALE.into());
        }
    }
    repair::record(&dir, "candidate.json", json!(candidate))?;
    repair::record(&dir, PROOF, proof)?;
    repair::guard(&cfg, &s, number, previous)?;
    if tip != &head {
        if !is_ancestor(root, tip, &head)? {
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
    let mut after = provider(branch);
    after.protection("main")?.validate()?;
    let verified = observe(&mut after)?;
    if verified.head_sha != head || verified.base_sha != main {
        return Err(STALE.into());
    }
    fetch(root)?;
    check_refs(root, &next)?;
    repair::guard(&cfg, &s, number, previous)?;
    repair::record(&old_dir, "superseded.json", json!(s))?;
    s.preview = next;
    s.issues = issues;
    s.promotion_pr = Some(verified);
    s.candidate_qa = None;
    store.save(&s)?;
    scope["published"] = json!(true);
    Ok(scope)
}

#[cfg(test)]
#[test]
fn worker_cannot_change_clean_files_or_their_inputs_or_leave_conflict_markers() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let git = |args: &[&str]| git_text(root, args).unwrap().trim().to_owned();
    git(&["init", "-qb", "base"]);
    git(&["config", "user.name", "Fixture"]);
    git(&["config", "user.email", "fixture@example.invalid"]);
    let save = |a: &str, b: &str, c: &str| {
        for (name, value) in [("a", a), ("b", b), ("c", c)] {
            fs::write(root.join(name), value).unwrap();
        }
        git(&["add", "."]);
        git(&["commit", "-qm", "fixture"]);
        git(&["rev-parse", "HEAD"])
    };
    let base = save("old", "old", "old");
    let through = save("source", "source", "old");
    let previous = save("release", "release", "clean");
    let (auto, conflicts) = combine(root, &base, &through, &previous).unwrap();
    assert_eq!(conflicts, ["a", "b"]);
    let files = changed(root, &base, &previous).unwrap();
    let check =
        |parent: &str, sha: &str| resolved(root, &through, parent, sha, &auto, &files, &conflicts);
    let ok = save("merged", "both", "clean");
    assert!(check(&through, &ok).is_ok());
    assert!(check(&base, &ok).is_err());
    for bad in [
        save("merged", "both", "lost"),
        save("merged", "both", "old"),
        save("<<<<<<< ours\n", "both", "clean"),
    ] {
        assert!(check(&through, &bad).is_err());
    }
}
