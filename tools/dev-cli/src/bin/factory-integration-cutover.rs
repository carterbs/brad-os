//! Offline BradOS delivery-base migration. No service initialization or dispatch.
use dev_cli::factory::{agents::Agents, store::cutover::Cutover};
use std::{env, fs::File, path::Path};
const HELP:&str="factory-integration-cutover DB POLICY NEW_AGENTS WORKSPACE MERGE_MODE RATES_OR_DASH [REVIEW_DIGEST]\nfactory-integration-cutover --rotate-integrator OLD_AGENTS ROLLBACK_DB DB POLICY NEW_AGENTS WORKSPACE MERGE_MODE RATES_OR_DASH [REVIEW_DIGEST]\nUse protected or manual for the existing merge mode. Omit REVIEW_DIGEST to inspect only.";
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args = env::args().skip(1).collect::<Vec<_>>();
    if args == ["--help"] {
        println!("{HELP}");
        return Ok(());
    }
    let (rotation, args) = match args.as_slice() {
        [flag, prior, backup, rest @ ..] if flag == "--rotate-integrator" => {
            (Some((prior, backup)), rest)
        }
        other => (None, other),
    };
    let [db, policy, manifest, workspace, mode, rates, approval @ ..] = args else {
        return Err(HELP.into());
    };
    if approval.len() > 1 {
        return Err(HELP.into());
    }
    let policy = serde_json::from_reader(File::open(policy)?)?;
    let agents = Agents::load(Path::new(manifest))?;
    let config = Cutover {
        workspace: Path::new(workspace),
        agents: &agents,
        merge: match mode.as_str() {
            "protected" => true,
            "manual" => false,
            _ => return Err(HELP.into()),
        },
        rates: if rates == "-" {
            None
        } else {
            Some(serde_json::from_reader(File::open(rates)?)?)
        },
    };
    let approval = approval.first().map(String::as_str);
    let receipt = if let Some((prior, backup)) = rotation {
        let prior = Agents::load(Path::new(prior))?;
        config.review_or_rotate_prompt(
            Path::new(db),
            policy,
            &prior,
            Path::new(backup),
            approval,
        )?
    } else {
        config.review_or_apply(Path::new(db), policy, approval)?
    };
    println!("{}", serde_json::to_string(&receipt)?);
    Ok(())
}
