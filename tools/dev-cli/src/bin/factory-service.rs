//! The operator, service and database share a trusted local security boundary.
use dev_cli::factory::{agents::Agents, meter, service::Service, store::Store, Policy};
use std::{env, fs::File, io, path::Path};
const HELP: &str =
    "factory-service run DB POLICY.json AGENTS.toml REPO_PATH [RATES.json] [--protected-merge]
factory-service enqueue DB POLICY.json < trusted-envelope.json
factory-service usage DB POLICY.json
factory-service vm-broker
factory-service vm-seed LAB_POOL integration|main FULL_COMMIT [--brados-core]";
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = env::args().skip(1).collect::<Vec<_>>();
    if args.first().is_some_and(|op| op == "vm-seed") {
        return Ok(dev_cli::factory::vm::provision(&args[1..])?);
    }
    if args == ["vm-broker"] {
        return Ok(dev_cli::factory::vm::serve_broker()?);
    }
    if args == ["--help"] {
        println!("{HELP}");
        return Ok(());
    }
    let merge_enabled = args.first().is_some_and(|op| op == "run")
        && args.last().is_some_and(|v| v == "--protected-merge");
    if merge_enabled {
        args.pop();
    }
    let [op, db, policy, rest @ ..] = args.as_slice() else {
        return Err(HELP.into());
    };
    let policy: Policy = serde_json::from_reader(File::open(policy)?)?;
    let path = Path::new(db);
    match (op.as_str(), rest) {
        ("run", [agents, repo, extra @ ..]) if extra.len() <= 1 => {
            let rates = extra
                .first()
                .map(File::open)
                .transpose()?
                .map(serde_json::from_reader)
                .transpose()?;
            Service::open(
                path,
                policy,
                Agents::load(Path::new(agents))?,
                Path::new(repo),
                rates,
                merge_enabled,
            )?
            .run()?;
        }
        ("enqueue", []) => Store::open_existing(path, policy)?
            .enqueue(&serde_json::from_reader(io::stdin().lock())?)?,
        ("usage", []) => println!(
            "{}",
            serde_json::to_string_pretty(&meter::report(
                &Store::open_existing(path, policy)?.snapshot()?
            ))?
        ),
        _ => return Err(HELP.into()),
    }
    Ok(())
}
