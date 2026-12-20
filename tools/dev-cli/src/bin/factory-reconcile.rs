//! Trusted local host only. No generic envelope, target URL or ref arguments.
use dev_cli::factory::{
    agents::Agents,
    reconcile,
    store::{cutover::Cutover, Store},
    Policy,
};
use std::{env, fs::File, path::Path};
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = env::args().collect();
    if Path::new(&args[0]).file_name() == Some("pre-push".as_ref()) {
        return Ok(reconcile::pre_push()?);
    }
    let usage = "factory-reconcile DB POLICY AGENTS WORKSPACE MERGE_MODE RATES_OR_DASH REQUEST FULL_BUNDLE EVIDENCE";
    if args[1..] == ["--help"] {
        println!("{usage}");
        return Ok(());
    }
    let [_, db, policy, manifest, workspace, mode, rates, request, bundle, evidence] =
        args.as_slice()
    else {
        return Err(usage.into());
    };
    let p: Policy = serde_json::from_reader(File::open(policy)?)?;
    let agents = Agents::load(Path::new(manifest))?;
    let deployment = Cutover {
        workspace: Path::new(workspace),
        agents: &agents,
        merge: match mode.as_str() {
            "manual" => false,
            "protected" => true,
            _ => return Err(usage.into()),
        },
        rates: if rates == "-" {
            None
        } else {
            Some(serde_json::from_reader(File::open(rates)?)?)
        },
    };
    let r = serde_json::from_reader(File::open(request)?)?;
    // A separate inode avoids interfering with SQLite's byte-range locks on macOS.
    let mut path = std::fs::canonicalize(db)?.into_os_string();
    path.push(".reconcile.lock");
    let lock = File::options()
        .create(true)
        .truncate(false)
        .write(true)
        .open(path)?;
    lock.try_lock()?;
    let mut store = Store::open_existing(Path::new(db), p.clone())?;
    let receipt = reconcile::host(
        &deployment,
        &mut store,
        &p,
        &r,
        Path::new(bundle),
        Path::new(evidence),
    )?;
    println!("{}", serde_json::to_string(&receipt)?);
    Ok(())
}
