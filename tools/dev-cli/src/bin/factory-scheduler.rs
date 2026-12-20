//! Local, privileged operator entry point. Never forward unauthenticated JSON here.
use dev_cli::factory::{runtime, store::Store, Envelope, Policy};
use std::{
    env,
    error::Error,
    fs::{File, OpenOptions},
    io,
    path::Path,
};

type Result<T> = std::result::Result<T, Box<dyn Error>>;

const USAGE: &str = "factory-scheduler OP DB POLICY.json [ARGS]
  init | apply (one trusted JSON envelope on stdin) | snapshot | incident
  events AFTER LIMIT | recover UTC_SECONDS | backup NEW_DB | export-task-routing NEW_DB | verify-replay";

fn create(path: &Path) -> Result<()> {
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path)?;
    Ok(())
}

fn output(value: impl serde::Serialize) -> Result<()> {
    serde_json::to_writer(io::stdout().lock(), &value)?;
    println!();
    Ok(())
}

fn main() -> Result<()> {
    let args: Vec<_> = env::args().skip(1).collect();
    if args == ["--help"] {
        println!("{USAGE}");
        return Ok(());
    }
    let [op, db, policy, args @ ..] = args.as_slice() else {
        return Err(USAGE.into());
    };
    let policy: Policy = serde_json::from_reader(File::open(policy)?)?;
    policy.validate()?;
    let path = &std::path::absolute(db)?;
    if op == "init" && args.is_empty() {
        create(path)?;
        return output(Store::open(path, policy)?.snapshot()?);
    }
    let mut store = Store::open_existing(path, policy.clone())?;
    match (op.as_str(), args) {
        ("snapshot", []) => output(store.snapshot()?),
        ("incident", []) => output(store.incident()?),
        ("apply", []) => {
            let input: Envelope = serde_json::from_reader(io::stdin().lock())?;
            output(store.apply(&input)?)
        }
        ("events", [after, limit]) => output(store.events(after.parse()?, limit.parse()?)?),
        ("recover", [at]) => output(runtime::recover(&mut store, at.parse()?)?),
        ("export-task-routing", [destination]) => {
            let path = &std::path::absolute(destination)?;
            create(path)?;
            output(store.export_task_routing(path)?)
        }
        ("backup", [destination]) => {
            let path = &std::path::absolute(destination)?;
            create(path)?;
            store.backup(path)?;
            Store::open_existing(path, policy)?.verify_replay()?;
            output(serde_json::json!({"verified":true}))
        }
        ("verify-replay", []) => {
            store.verify_replay()?;
            output(serde_json::json!({"verified":true}))
        }
        _ => Err(USAGE.into()),
    }
}
