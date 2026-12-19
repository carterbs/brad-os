//! Offline BradOS delivery-base migration. No service initialization or dispatch.
use dev_cli::factory::{agents::Agents, store::cutover::Cutover};
use std::{env, fs::File, path::Path};
const HELP:&str="factory-integration-cutover DB POLICY NEW_AGENTS WORKSPACE MERGE_MODE RATES_OR_DASH [REVIEW_DIGEST]\nUse protected or manual for the existing merge mode. Omit REVIEW_DIGEST to inspect only.";
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args = env::args().skip(1).collect::<Vec<_>>();
    if args == ["--help"] {
        println!("{HELP}");
        return Ok(());
    }
    let [db, policy, manifest, workspace, mode, rates, approval @ ..] = args.as_slice() else {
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
    let receipt =
        config.review_or_apply(Path::new(db), policy, approval.first().map(String::as_str))?;
    println!("{}", serde_json::to_string(&receipt)?);
    Ok(())
}
