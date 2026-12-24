//! Only the batch controller can initiate production writes.
use super::{batch, simulation};
use std::{env, path::Path};

const HELP: &str = "factory-promotion queue --config batch.json
factory-promotion replace --config FILE --pr NUMBER --batch ID --previous CLOSED_HEAD --base MAIN --through INTEGRATION
factory-promotion supersede --config FILE --pr NUMBER --batch ID --through SHA --issues ORDERED_IDS [--resolution MERGE_SHA] [--publish PLAN]
factory-promotion repair --config FILE --pr NUMBER --previous HEAD --merge MERGE_SHA [--publish PLAN]
factory-promotion cycle --config batch.json --execute-protected-merge --execute-internal-testflight
factory-promotion simulate
The trusted Mac verifies the frozen batch before promotion. Internal TestFlight only.";

pub fn run() -> Result<(), String> {
    run_args(env::args().skip(1).collect())
}

fn request(args: &[String]) -> Result<(&Path, bool), String> {
    match args {
        [action, flag, path] if action == "queue" && flag == "--config" => {
            Ok((Path::new(path), false))
        }
        [action, flag, path, merge, upload]
            if action == "cycle"
                && flag == "--config"
                && merge == "--execute-protected-merge"
                && upload == "--execute-internal-testflight" =>
        {
            Ok((Path::new(path), true))
        }
        _ => Err(HELP.into()),
    }
}

fn run_args(args: Vec<String>) -> Result<(), String> {
    if args == ["--help"] || args == ["-h"] {
        println!("{HELP}");
        return Ok(());
    }
    if args
        .first()
        .is_some_and(|arg| matches!(arg.as_str(), "repair" | "replace" | "supersede"))
    {
        if !cfg!(target_os = "macos") {
            return Err("live promotion requires the trusted Mac".into());
        }
        let report = if args[0] == "replace" {
            batch::replace::run(&args, batch::live_provider)?
        } else if args[0] == "supersede" {
            batch::supersede::run(&args, batch::live_provider)?
        } else {
            batch::repair::run(&args, batch::live_provider)?
        };
        println!("{report}");
        return Ok(());
    }
    let value = if args == ["simulate"] {
        serde_json::to_value(simulation::run()?).map_err(|e| e.to_string())?
    } else {
        let (path, writes) = request(&args)?;
        if !cfg!(target_os = "macos") {
            return Err("live promotion requires the trusted Mac".into());
        }
        batch::run(path, writes)?
    };
    println!(
        "{}",
        serde_json::to_string_pretty(&value).map_err(|e| e.to_string())?
    );
    Ok(())
}

#[test]
fn live_writes_require_both_explicit_flags_and_a_private_config() {
    let args = |s: &str| s.split_whitespace().map(str::to_owned).collect::<Vec<_>>();
    let live =
        "cycle --config missing.json --execute-protected-merge --execute-internal-testflight";
    assert!(request(&args(live)).unwrap().1);
    assert!(!request(&args("queue --config private")).unwrap().1);
    for input in [
        "replace --config missing",
        "supersede --config missing",
        "repair --config missing --pr 1 --previous HEAD --merge HEAD",
        "merge",
        "deliver",
        "cycle --config private",
        "cycle --config private --execute-protected-merge",
        "queue --config private --force",
        live,
    ] {
        assert!(run_args(args(input)).is_err());
    }
    run_args(args("--help")).unwrap();
    run_args(args("simulate")).unwrap();
}
