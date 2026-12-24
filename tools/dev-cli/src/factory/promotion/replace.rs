//! Retire a closed, unmerged promotion and take one owner-requested snapshot
//! of integration. The ordinary cycle still owns every external write.
use super::*;

pub(super) const PROOF: &str = "replacement.json";
const STALE: &str = "closed promotion or replacement scope changed";

pub(super) fn scope(p: &Preview, issues: &[u64], c: &Candidate, threshold: usize) -> Value {
    json!({"batch":p.identity(),"threshold":threshold,"issues":issues,"manifest":hash(c)})
}

// The integration tip may contain tooling commits beyond the last issue receipt.
pub(super) fn cutoff(dir: &Path, s: &PromotionState, n: usize) -> Result<String, String> {
    let path = dir.join(PROOF);
    if !path.try_exists().map_err(|_| STALE)? {
        return supersede::cutoff(dir, s, n);
    }
    let c: Candidate = read(&dir.join("candidate.json"))?;
    let p = &s.preview;
    if read::<Value>(&path)? != scope(p, &s.issues, &c, n)
        || dir.join(supersede::PROOF).exists()
        || c.integration != p.integration_sha
        || c.main != p.main_sha
        || c.history != p.commits
        || c.intents.len() != s.issues.len()
    {
        return Err(STALE.into());
    }
    if p.sync_sha != p.integration_sha {
        let fix: Value = read(&dir.join("repair.json"))?;
        if fix["batch"] != p.identity()
            || fix["head"] != p.integration_sha
            || fix["manifest"] != hash(&c)
        {
            return Err(STALE.into());
        }
    }
    c.intents
        .get(s.issues.last().ok_or(STALE)?)
        .map(|v| v.0.clone())
        .ok_or(STALE.into())
}

pub(in crate::factory::promotion) fn run<G: GitHubProvider>(
    args: &[String],
    provider: impl Fn(String) -> G,
) -> Result<Value, String> {
    let [action, config, file, pr, number, batch, prior, previous, live, base, main, through, tip] =
        args
    else {
        return Err(STALE.into());
    };
    if action != "replace"
        || config != "--config"
        || pr != "--pr"
        || batch != "--batch"
        || previous != "--previous"
        || base != "--base"
        || through != "--through"
        || ![main, tip, live].iter().all(|v| valid_sha(v))
    {
        return Err(STALE.into());
    }
    let number = number.parse::<u64>().map_err(|_| STALE)?;
    let cfg = private_config(Path::new(file))?;
    let (mut store, saved) = state::StateFile::open(&cfg.directory.join("active.json"))?;
    let old = saved.ok_or(STALE)?;
    let p = &old.preview;
    repair::guard(&cfg, &old, number, &p.integration_sha)?;
    if prior != &p.identity() || tip == &p.sync_sha || old.candidate_qa.is_some() {
        return Err(STALE.into());
    }
    let root = &cfg.root;
    let policy: Policy = read(&cfg.policy)?;
    let snapshot = Store::release_snapshot(&cfg.database, &policy)?;
    fetch(root)?;
    let range = history(root, main)?;
    if &current_ref(root, "main")? != main
        || range.last() != Some(tip)
        || !is_ancestor(root, main, tip)?
    {
        return Err(STALE.into());
    }
    check_reverts(root, main, tip)?;
    let mut fresh = PromotionState::new(preview(root, main, tip, tip, &range)?);
    fresh.issues = receipts(&snapshot, &range)?
        .into_iter()
        .map(|(id, _)| id)
        .collect();
    let c = Candidate::freeze(&snapshot, main, tip, range)?;
    if old.issues.is_empty()
        || !fresh.issues.starts_with(&old.issues)
        || c.intents.len() != fresh.issues.len()
    {
        return Err(STALE.into());
    }
    let mut github = provider(p.branch());
    let closed = github.promotion_pr(number)?;
    if closed.number != number
        || closed.merged
        || closed.state != "closed"
        || closed.draft
        || closed.head_ref != p.branch()
        || &closed.head_sha != live
        || closed.head_repository != p.repository
        || closed.base_ref != "main"
        || closed.base_repository != p.repository
        || closed.author != old.promotion_pr.as_ref().ok_or(STALE)?.author
    {
        return Err(STALE.into());
    }
    github.protection("main")?.validate()?;
    let mut target = provider(fresh.preview.branch());
    if !target.list_promotion_prs()?.is_empty() {
        return Err("replacement branch has prior PR history".into());
    }
    let dir = cfg.directory.join(fresh.preview.identity());
    fs::create_dir_all(&dir).map_err(|_| STALE)?;
    // Retry a partial local transaction only. Never reuse evidence or decisions.
    for entry in fs::read_dir(&dir).map_err(|_| STALE)? {
        let file = entry.map_err(|_| STALE)?;
        if !file.file_type().map_err(|_| STALE)?.is_file()
            || !matches!(file.file_name().to_str(), Some(PROOF | "candidate.json"))
        {
            return Err(STALE.into());
        }
    }
    let proof = scope(
        &fresh.preview,
        &fresh.issues,
        &c,
        policy.release_count as usize,
    );
    repair::record(&dir, PROOF, proof.clone())?;
    repair::record(&dir, "candidate.json", json!(c))?;
    let old_dir = cfg.directory.join(prior);
    repair::record(&old_dir, "retired.json", json!(old))?;
    repair::record(
        &old_dir,
        "replacement-plan.json",
        json!({"closed":closed,"scope":proof}),
    )?;
    store.save(&fresh)?;
    Ok(
        json!({"head":tip,"base":main,"batch":fresh.preview.identity(),"manifest":hash(&c),"issues":fresh.issues}),
    )
}
