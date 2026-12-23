//! Local, privileged operator entry point. Never forward unauthenticated JSON here.
use dev_cli::factory::{hash, release_qa, runtime, store::Store, Envelope, Policy};
use std::{
    env,
    error::Error,
    fs::{File, OpenOptions},
    io,
    path::Path,
};

type Result<T> = std::result::Result<T, Box<dyn Error>>;

const USAGE: &str = "factory-scheduler OP DB POLICY.json [ARGS]
  refresh-gate SENT_GATE_KEY | metrics [EXECUTOR_LOG] | backlog | next-actions | freeze-qa | verify-qa MANIFEST EVIDENCE LOG | init | apply (one trusted JSON envelope on stdin) | snapshot | incident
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
        ("refresh-gate", [key]) => {
            output(dev_cli::factory::github::refresh_gate(&mut store, &policy, key)?)
        }
        ("metrics", [] | [_]) => {
            let snapshot = store.snapshot()?;
            let mut metrics = release_qa::metrics(&snapshot);
            metrics["delivery"] = store.delivery_metrics(snapshot.version, None)?;
            if let Some(log) = args.first() {
                metrics["simulator"] = dev_cli::factory::store::simulator_metrics(
                    io::BufReader::new(File::open(log)?),
                )?;
            }
            output(metrics)
        }
        ("backlog", []) => output(dev_cli::factory::backlog_report::report(
            &store.snapshot()?,
            |n| store.question(n),
        )?),
        ("freeze-qa", []) | ("verify-qa", [_, _, _]) => {
            store.verify_replay()?;
            let git = |args: &[&str]| -> Result<String> {
                let out = std::process::Command::new("git").args(args).output()?;
                if !out.status.success() {
                    return Err("cannot verify candidate history".into());
                }
                Ok(String::from_utf8(out.stdout)?.trim().to_owned())
            };
            let main = git(&["rev-parse", "refs/remotes/origin/main"])?;
            let integration = git(&["rev-parse", "refs/remotes/origin/integration"])?;
            git(&["merge-base", "--is-ancestor", &main, &integration])?;
            let history = git(&[
                "rev-list",
                "--reverse",
                "--first-parent",
                &format!("{main}..{integration}"),
            ])?;
            let frozen = release_qa::Candidate::freeze(
                &store.snapshot()?,
                &main,
                &integration,
                history.lines().map(String::from).collect(),
            )?;
            if let [manifest, evidence, log] = args {
                let original: release_qa::Candidate =
                    serde_json::from_reader(File::open(manifest)?)?;
                if frozen != original {
                    return Err("candidate changed".into());
                }
                use sha2::{Digest, Sha256};
                let proof: release_qa::Evidence = serde_json::from_reader(File::open(evidence)?)?;
                if proof.integration_tests.log_sha256
                    != format!("{:x}", Sha256::digest(std::fs::read(log)?))
                {
                    return Err("integration log digest mismatch".into());
                }
                frozen.verify(&proof)?;
                output(serde_json::json!({"verified":hash(&frozen),"integration":integration}))
            } else {
                eprintln!("candidate {}", hash(&frozen));
                output(frozen)
            }
        }
        ("next-actions", []) => output(store.snapshot()?.next_actions(&policy)),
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
