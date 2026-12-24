//! Keep immutable batch refs separate from the moving worker branch.
use super::{git::*, *};
#[path = "repair.rs"]
pub(super) mod repair;
#[path = "replace.rs"]
pub(super) mod replace;
#[path = "supersede.rs"]
pub(super) mod supersede;
use crate::factory::{
    hash,
    release_qa::{Candidate, Evidence},
    store::Store,
    Phase, Snapshot,
};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, fs, path::PathBuf};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Config {
    root: PathBuf,
    database: PathBuf,
    policy: PathBuf,
    directory: PathBuf,
    resolved_head: Option<String>,
    build: Option<qa::MacBuildConfig>,
}

fn read<T: serde::de::DeserializeOwned>(p: &Path) -> Result<T, String> {
    let bytes = fs::read(p).map_err(|_| format!("missing {}", p.display()))?;
    serde_json::from_slice(&bytes).map_err(|_| format!("invalid {}", p.display()))
}

fn history(root: &Path, main: &str) -> Result<Vec<String>, String> {
    let tip = current_ref(root, "integration")?;
    let range = format!("{main}..{tip}");
    let commits = git_text(root, &["rev-list", "--first-parent", "--reverse", &range])?;
    Ok(commits.lines().map(str::to_owned).collect())
}

fn receipts(s: &Snapshot, history: &[String]) -> Result<Vec<(u64, String)>, String> {
    let mut by_commit = BTreeMap::new();
    for (&id, i) in &s.issues {
        if let Phase::Merged(sha) = &i.phase {
            if by_commit.insert(sha, id).is_some() {
                return Err("duplicate merge receipt".into());
            }
        }
    }
    Ok(history
        .iter()
        .filter_map(|sha| by_commit.get(sha).map(|id| (*id, sha.clone())))
        .collect())
}

fn check_reverts(root: &Path, main: &str, tip: &str) -> Result<(), String> {
    if !git_text(
        root,
        &[
            "log",
            "-i",
            "--grep=^Revert ",
            "--grep=^This reverts commit ",
            "--format=%H",
            &format!("{main}..{tip}"),
        ],
    )?
    .is_empty()
    {
        return Err("hold batch for reconciliation of a reverted change".into());
    }
    Ok(())
}

fn prepare(
    root: &Path,
    main: &str,
    frozen: &str,
    resolved: Option<&str>,
) -> Result<String, String> {
    if is_ancestor(root, main, frozen)? {
        return Ok(frozen.into());
    }
    if let Some(head) = resolved.filter(|h| valid_sha(h)) {
        if commit_parents(root, head)? == [frozen, main] {
            // Initial cutover only. Preserve the tenth product tree byte-for-byte
            // and take only tooling from the already protected main branch.
            let tooling = |p: &String| {
                ["tools/", "docs/factory/", "formal/", "factory/"]
                    .iter()
                    .any(|prefix| p.starts_with(prefix))
            };
            if paths(root, frozen, head)?.iter().all(tooling)
                && !paths(root, main, head)?.iter().any(tooling)
            {
                return Ok(head.into());
            }
            return Err("manual resolution changed more than factory tooling".into());
        }
    }
    let tree = merge_tree(root, main, frozen)?;
    let sha = git_text(
        root,
        &[
            "commit-tree",
            tree.trim(),
            "-p",
            frozen,
            "-p",
            main,
            "-m",
            "Sync protected main into frozen factory batch",
        ],
    )?;
    Ok(sha.trim().into())
}

pub(super) fn preview(
    root: &Path,
    main: &str,
    frozen: &str,
    head: &str,
    range: &[String],
) -> Result<Preview, String> {
    let end = range
        .iter()
        .position(|s| s == frozen)
        .ok_or("batch left integration")?;
    let commits = supersede::history_with_tail(root, main, range, end, head)?;
    let changed_paths = paths(root, main, head)?;
    if changed_paths.is_empty() {
        return Err("empty promotion diff".into());
    }
    Ok(Preview {
        repository: "carterbs/brad-os".into(),
        sync_pr: 0,
        sync_sha: frozen.into(),
        main_sha: main.into(),
        integration_sha: head.into(),
        commits,
        affected_checks: affected_checks(&changed_paths),
        changed_paths,
    })
}

pub(super) fn check_refs(root: &Path, p: &Preview) -> Result<(), String> {
    let main = current_ref(root, "main")?;
    if main != p.main_sha
        || !is_ancestor(root, &main, &p.integration_sha)?
        || *p
            != preview(
                root,
                &main,
                &p.sync_sha,
                &p.integration_sha,
                &history(root, &main)?,
            )?
    {
        return Err("stale promotion base, frozen merge or parents".into());
    }
    Ok(())
}

fn publish(root: &Path, p: &Preview) -> Result<(), String> {
    let branch = format!("refs/heads/{}", p.branch());
    let remote = || git_text(root, &["ls-remote", "--refs", "origin", &branch]);
    if remote()?.is_empty() {
        // An absent-ref lease permits creation only, including on a retry.
        let _ = run_git(
            root,
            &[
                "push",
                &format!("--force-with-lease={branch}:"),
                "origin",
                &format!("{}:{branch}", p.integration_sha),
            ],
        )?;
    }
    if remote()?.trim() != format!("{}\t{branch}", p.integration_sha) {
        return Err("cannot verify frozen remote branch".into());
    }
    Ok(())
}

fn manifest(dir: &Path, candidate: &Candidate) -> Result<(), String> {
    let path = dir.join("candidate.json");
    if !path.exists() {
        let tmp = dir.join("candidate.new");
        fs::write(
            &tmp,
            serde_json::to_vec_pretty(candidate).map_err(|e| e.to_string())?,
        )
        .and_then(|_| fs::rename(tmp, &path))
        .map_err(|_| "cannot save batch manifest")?;
    }
    if &read::<Candidate>(&path)? != candidate {
        return Err("frozen membership or intent changed".into());
    }
    Ok(())
}

fn integration(root: &Path, dir: &Path, c: &Candidate, runner: &Path) -> Result<(), String> {
    let log = dir.join("integration.log");
    let receipt = dir.join("receipt.json");
    if !receipt.exists() {
        let mac = qa::LocalMacQa::new(dir.join("integration"))?;
        let checkout = mac.checkout(root, &c.integration)?;
        let mut cmd = std::process::Command::new(runner);
        cmd.env_clear();
        for key in ["PATH", "HOME", "TMPDIR", "USER", "LANG", "JAVA_HOME"] {
            if let Some(value) = std::env::var_os(key) {
                cmd.env(key, value);
            }
        }
        let result = cmd
            .current_dir(checkout)
            .arg(dir.join("candidate.json"))
            .arg(&log)
            .arg(&receipt)
            .stdin(std::process::Stdio::null())
            .status()
            .map_err(|_| "cannot launch factory-batch-test")?;
        if !result.success() {
            return Err("batch integration suite failed, preserve the log".into());
        }
    }
    let r: crate::factory::release_qa::IntegrationResult = read(&receipt)?;
    let bytes = fs::read(log).map_err(|_| "missing integration log")?;
    if !r.passed
        || r.candidate != hash(c)
        || bytes.is_empty()
        || r.log_sha256 != format!("{:x}", Sha256::digest(bytes))
    {
        return Err("integration log or receipt does not match the frozen batch".into());
    }
    Ok(())
}

fn proof(dir: &Path, c: &Candidate) -> Result<(), String> {
    let evidence: Evidence = read(&dir.join("evidence.json"))?;
    c.verify(&evidence)?;
    let log = fs::read(dir.join("integration.log")).map_err(|_| "missing integration log")?;
    if log.is_empty()
        || format!("{:x}", Sha256::digest(log)) != evidence.integration_tests.log_sha256
    {
        return Err("integration log does not match batch evidence".into());
    }
    Ok(())
}

fn ship(
    config: &Config,
    dir: &Path,
    state: &mut PromotionState,
    policy: &Policy,
    save: &mut impl FnMut(&PromotionState) -> Result<(), String>,
) -> Result<Value, String> {
    let build = config
        .build
        .as_ref()
        .ok_or("verified main merge awaiting internal signing configuration")?;
    for path in [&build.export_options, &build.testflight.private_key_path] {
        if path
            .canonicalize()
            .map_err(|_| "missing private signing settings")?
            .starts_with(&config.root)
        {
            return Err("signing settings must be outside checkout".into());
        }
    }
    build.validate()?;
    let mut mac = qa::LocalMacQa::new(dir.join("artifacts"))?;
    let mut apple = testflight::LiveTestFlight::new(build.testflight.clone())?;
    let delivered = deliver_one(
        &config.root,
        state,
        policy,
        &mut mac,
        &mut apple,
        build,
        &build.testflight.internal_group,
        save,
    )?;
    Ok(json!({"merge":state.merge_sha,"delivered":delivered}))
}

pub(super) fn run(path: &Path, execute: bool) -> Result<Value, String> {
    with_provider(path, execute, live_provider)
}

pub(super) fn live_provider(branch: String) -> github::LiveGitHub {
    let mut g = github::LiveGitHub::default();
    g.branch = branch;
    g
}

fn private_config(path: &Path) -> Result<Config, String> {
    let mut cfg: Config = read(path)?;
    cfg.root = cfg.root.canonicalize().map_err(|_| "missing checkout")?;
    cfg.directory = cfg
        .directory
        .canonicalize()
        .map_err(|_| "missing batch directory")?;
    let root = &cfg.root;
    for file in [path, &cfg.directory, &cfg.database, &cfg.policy] {
        if file
            .canonicalize()
            .map_err(|_| "missing private batch input")?
            .starts_with(root)
        {
            return Err("batch inputs must be outside checkout".into());
        }
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if fs::metadata(&cfg.directory)
            .map_err(|_| "cannot stat batch directory")?
            .permissions()
            .mode()
            & 0o077
            != 0
        {
            return Err("batch directory must be private".into());
        }
    }
    Ok(cfg)
}

pub(super) fn with_provider<G: GitHubProvider>(
    path: &Path,
    execute: bool,
    provider: impl FnOnce(String) -> G,
) -> Result<Value, String> {
    let cfg = private_config(path)?;
    let root = &cfg.root;
    let policy: Policy = read(&cfg.policy)?;
    let snapshot = Store::release_snapshot(&cfg.database, &policy)?;
    let count = policy.release_count as usize;
    let path = cfg.directory.join("active.json");
    let (mut store, saved) = state::StateFile::open(&path)?;
    fetch(root)?;
    let main = current_ref(root, "main")?;
    let range = history(root, &main)?;
    let eligible = receipts(&snapshot, &range)?;
    let mut save = |s: &PromotionState| store.save(s);
    if !execute || (saved.is_none() && eligible.len() < count) {
        return Ok(
            json!({"threshold":count,"eligible":eligible.len(),"issues":eligible.iter().map(|(id,_)|*id).collect::<Vec<_>>(),"freeze":eligible.get(count-1).map(|(_,s)|s),"active":saved.map(|s|s.preview.identity())}),
        );
    }
    let mut state = if let Some(state) = saved {
        state
    } else {
        let frozen = &eligible[count - 1].1;
        check_reverts(root, &main, frozen)?;
        let head = prepare(root, &main, frozen, cfg.resolved_head.as_deref())?;
        let mut s = PromotionState::new(preview(root, &main, frozen, &head, &range)?);
        s.issues = eligible.iter().take(count).map(|(id, _)| *id).collect();
        save(&s)?;
        s
    };
    let p = state.preview.clone();
    let dir = cfg.directory.join(p.identity());
    fs::create_dir_all(&dir).map_err(|_| "cannot create batch directory")?;
    let mut github = provider(p.branch());
    let cutoff = replace::cutoff(&dir, &state, count)?;
    let count = state.issues.len();
    if state.sync_pr != 0 || state.repository != "carterbs/brad-os" {
        return Err("invalid active batch".into());
    }
    if state.release.as_ref().is_some_and(|r| r.delivered) {
        fs::rename(path, dir.join("delivered.json"))
            .map_err(|_| "cannot archive delivered batch")?;
        return Ok(json!({"delivered":true,"issues":state.issues}));
    }
    if matches!(state.merge, WriteState::Confirmed) {
        return ship(&cfg, &dir, &mut state, &policy, &mut save);
    }
    if matches!(state.merge, WriteState::NotStarted) {
        check_refs(root, &p)?;
        if state.issues
            != eligible
                .iter()
                .take(count)
                .map(|(id, _)| *id)
                .collect::<Vec<_>>()
            || eligible.get(count - 1).map(|v| &v.1) != Some(&cutoff)
            || p != preview(root, &main, &p.sync_sha, &p.integration_sha, &range)?
        {
            return Err("release membership drift".into());
        }
        let c = Candidate::freeze(&snapshot, &main, &p.integration_sha, p.commits.clone())?;
        if c.intents.len() != count {
            return Err("incomplete receipt membership".into());
        }
        manifest(&dir, &c)?;
        if state.promotion_pr.is_none() {
            github.protection("main")?.validate()?;
            publish(root, &p)?;
            let pr = ensure_promotion_pr(root, &mut state, &mut github, &mut save)?;
            return Ok(json!({"pr":pr.number,"issues":state.issues,"manifest":hash(&c)}));
        }
        inspect_gates(root, &mut state, &mut github, &mut save)?;
        let runner = std::env::current_exe()
            .map_err(|_| "missing operator binary")?
            .with_file_name("factory-batch-test");
        integration(root, &dir, &c, &runner)?;
        proof(&dir, &c)?;
        if state.candidate_qa.is_none() {
            let mut mac = qa::LocalMacQa::new(dir.join("artifacts"))?;
            run_candidate_qa(root, &mut state, &mut github, &mut mac, &mut save)?;
        }
    }
    let sha = request_promotion_merge(root, &mut state, &mut github, &mut save)?;
    Ok(json!({"merge":sha,"issues":state.issues}))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn divergence_can_only_carry_main_tooling_over_a_frozen_product() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let git = |args: &[&str]| git_text(root, args).unwrap().trim().to_owned();
        git(&["init", "-q", "-b", "main"]);
        git(&["config", "user.name", "Fixture"]);
        git(&["config", "user.email", "fixture@example.invalid"]);
        let commit = |file: &str, content: &str| {
            fs::write(root.join(file), content).unwrap();
            git(&["add", file]);
            git(&["commit", "-qm", content]);
            git(&["rev-parse", "HEAD"])
        };
        fs::create_dir(root.join("tools")).unwrap();
        commit("tools/service", "old");
        git(&["checkout", "-qb", "integration"]);
        let frozen = commit("product", "first ten");
        git(&["checkout", "-q", "main"]);
        let main = commit("tools/service", "upgrade");
        let head = prepare(root, &main, &frozen, None).unwrap();
        assert_eq!(
            commit_parents(root, &head).unwrap(),
            [frozen.clone(), main.clone()]
        );
        assert_eq!(prepare(root, &main, &frozen, Some(&head)).unwrap(), head);
        git(&["update-ref", "refs/remotes/origin/main", &main]);
        git(&["update-ref", "refs/remotes/origin/integration", &frozen]);
        let range = history(root, &main).unwrap();
        let p = preview(root, &main, &frozen, &head, &range).unwrap();
        assert_eq!(p.commits, vec![frozen.clone(), head.clone()]);
        check_refs(root, &p).unwrap();
        let drift = commit("outside", "main only");
        let untrusted = prepare(root, &drift, &frozen, None).unwrap();
        assert!(prepare(root, &drift, &frozen, Some(&untrusted)).is_err());
        git(&["update-ref", "refs/remotes/origin/main", &drift]);
        assert!(check_refs(root, &p).is_err());
        let revert = commit("product", "Revert prior change");
        assert!(check_reverts(root, &main, &revert).is_err());
        let conflict = prepare(root, &revert, &frozen, None).unwrap_err();
        assert!(
            conflict.contains("worker") && conflict.contains(&frozen) && conflict.contains(&revert)
        );
        assert!(!merge_tree(root, &revert, "missing-revision")
            .unwrap_err()
            .contains("conflict"));
        assert!(preview(root, &main, &frozen, &main, &range).is_err());
    }

    #[test]
    fn batch_runner_requires_a_trusted_checkout_and_exact_integration_receipt() {
        use crate::factory::{decide, fixtures};
        let mut s = decide(
            &Snapshot::default(),
            &fixtures::agree(1),
            &fixtures::policy(),
        )
        .unwrap()
        .state;
        let sha = "b".repeat(40);
        s.issues.get_mut(&1).unwrap().phase = Phase::Merged(sha.clone());
        let c = Candidate::freeze(&s, &"a".repeat(40), &sha, vec![sha.clone()]).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        manifest(root, &c).unwrap();
        assert!(integration(root, root, &c, Path::new("missing-runner")).is_err());
        fs::write(
            root.join("receipt.json"),
            serde_json::to_vec(&json!({"candidate":hash(&c),"passed":false,"log_sha256":"x"}))
                .unwrap(),
        )
        .unwrap();
        fs::write(root.join("integration.log"), "failed").unwrap();
        assert!(integration(root, root, &c, Path::new("missing-runner")).is_err());
        assert!(proof(root, &c).is_err());
        let changed = Candidate::freeze(&s, &"c".repeat(40), &sha, vec![sha.clone()]).unwrap();
        assert!(manifest(root, &changed).is_err());
        let config = root.join("config.json");
        fs::write(
            &config,
            serde_json::to_vec(
                &json!({"directory":root,"policy":root,"root":root,"database":root}),
            )
            .unwrap(),
        )
        .unwrap();
        assert!(run(&config, true).unwrap_err().contains("outside checkout"));
    }
}
