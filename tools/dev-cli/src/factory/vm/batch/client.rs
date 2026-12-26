//! Encode the host-reviewed plans and save each scenario's private receipt.

use super::*;

#[derive(Serialize)]
struct SavedBatch<'a> {
    tree: &'a str,
    plan_sha256: String,
    scenarios: Vec<SavedScenario>,
}

#[derive(Serialize)]
struct SavedScenario {
    issue: u64,
    journey_sha256: String,
    passed: bool,
}

fn git() -> Command {
    let mut command = Command::new("/usr/bin/git");
    command.env_remove(ENV).env("GIT_NO_REPLACE_OBJECTS", "1");
    command
}

fn exact_tree() -> io::Result<String> {
    let output = git_output(git().arg("write-tree"), "batch staged tree")?;
    let head = git_output(
        git().args(["rev-parse", "HEAD^{tree}"]),
        "batch commit tree",
    )?;
    require(
        output == head,
        "candidate batch requires the exact committed source tree",
    )?;
    let tree = std::str::from_utf8(&head).map_err(Error::other)?.trim();
    require(
        crate::factory::github::valid_sha(tree),
        "invalid candidate tree",
    )?;
    Ok(tree.to_owned())
}

fn plan(path: &Path) -> io::Result<BatchPlan> {
    let mut bytes = Vec::new();
    File::open(path)?
        .take(MAX_PLAN as u64 + 1)
        .read_to_end(&mut bytes)?;
    require(
        (1..=MAX_PLAN).contains(&bytes.len()),
        "invalid candidate plan size",
    )?;
    let plan: BatchPlan = serde_json::from_slice(&bytes)?;
    plan.validate()?;
    Ok(plan)
}

fn save_batch(
    destination: &Path,
    plan: &BatchPlan,
    reply: BatchReply,
    tree: &str,
    archive: &[u8],
    verified: bool,
) -> io::Result<()> {
    reply.validate(plan)?;
    fs::create_dir(destination)?;
    let mut saved = SavedBatch {
        tree,
        plan_sha256: plan.digest(),
        scenarios: Vec::with_capacity(plan.scenarios.len()),
    };
    let archive_digest = hex(archive);
    for (scenario, result) in plan.scenarios.iter().zip(reply.scenarios) {
        let journey_sha256 = hex(scenario.swift.as_bytes());
        let source = format!("{tree}\n{journey_sha256}\n{archive_digest}\n");
        let evidence = serde_json::to_vec(&result.evidence)?;
        let dir = destination.join(scenario.issue.to_string());
        let checked = if verified {
            Ok(format!("{tree}\n").into_bytes())
        } else {
            Err(Error::other("candidate source changed during batch"))
        };
        let passed = save_checked(&dir, &evidence, &source, None, None, tree, checked).is_ok()
            && check_hosted(scenario.swift.as_bytes(), &result.evidence.log).is_ok();
        saved.scenarios.push(SavedScenario {
            issue: scenario.issue,
            journey_sha256,
            passed,
        });
    }
    serde_json::to_writer(File::create(destination.join("batch.json"))?, &saved)?;
    require(verified, "candidate source changed during batch")?;
    require(
        saved.scenarios.iter().all(|s| s.passed),
        "one or more candidate journeys did not pass",
    )
}

pub(in crate::factory::vm) fn run(manifest: &Path, destination: &Path) -> io::Result<()> {
    require(
        !destination.try_exists()?,
        "candidate evidence directory already exists",
    )?;
    let lease = std::env::var(ENV).map_err(|_| Error::other("no active candidate lease"))?;
    let plan = plan(manifest)?;
    let tree = exact_tree()?;
    let archive = git_output(
        git().args(archive_args(&tree, true)),
        "candidate source archive",
    )?;
    let mut body = tempfile::NamedTempFile::new()?;
    pack(&mut body, &plan, &archive)?;
    let bytes = send_with_limit(&lease, body.path(), &tree, MAX_BATCH_REPLY)?;
    let reply: BatchReply = serde_json::from_slice(&bytes)?;
    let verified = exact_tree().is_ok_and(|actual| actual == tree);
    save_batch(destination, &plan, reply, &tree, &archive, verified)
}

#[cfg(test)]
mod tests;
