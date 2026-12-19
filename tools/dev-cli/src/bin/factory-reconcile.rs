//! Trusted local host only. No generic envelope, target URL or ref arguments.
use dev_cli::factory::{reconcile, store::Store, Policy};
use std::{env, fs::File, path::Path};
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = env::args().collect();
    if Path::new(&args[0]).file_name() == Some("pre-push".as_ref()) {
        return Ok(reconcile::pre_push()?);
    }
    let usage = "factory-reconcile DB POLICY REQUEST FULL_BUNDLE EVIDENCE";
    if args[1..] == ["--help"] {
        println!("{usage}");
        return Ok(());
    }
    let [_, db, policy, request, bundle, evidence] = args.as_slice() else {
        return Err(usage.into());
    };
    let p: Policy = serde_json::from_reader(File::open(policy)?)?;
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
    let receipt = reconcile::host(&mut store, &p, &r, Path::new(bundle), Path::new(evidence))?;
    println!("{}", serde_json::to_string(&receipt)?);
    Ok(())
}
