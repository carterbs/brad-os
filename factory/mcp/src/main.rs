//! Local single-principal MCP. The trusted launcher supplies all authority.
//! No request can select a project, a credential, a provider or a database.
mod protocol;
mod read;
mod tools;
mod write;
use dev_cli::factory::{store::Store, Policy};
use serde_json::json;
use std::{
    env,
    fs::File,
    io::{self, Write},
    path::Path,
    sync::{Arc, Mutex},
    thread,
    time::Duration,
};

const HELP: &str = "factory-mcp DB POLICY.json [--foreman APPROVALS.json]";
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args = env::args().skip(1).collect::<Vec<_>>();
    if args == ["--help"] {
        println!("{HELP}");
        return Ok(());
    }
    let [path, policy, extra @ ..] = args.as_slice() else {
        return Err(HELP.into());
    };
    let policy: Policy = serde_json::from_reader(File::open(policy)?)?;
    let registry = match extra {
        [] => None,
        [flag, path] if flag == "--foreman" => {
            Some(write::Registry::load(File::open(path)?, &policy.project)?)
        }
        _ => return Err(HELP.into()),
    };
    let mut db = Store::open_existing(Path::new(path), policy.clone())?;
    // Use a separate connection for notification hints. A slow client never
    // holds a SQLite transaction. The journal remains the source of truth.
    let watcher = Store::open_existing(Path::new(path), policy)?;
    let cursor = Arc::new(Mutex::new(None));
    let subscription = cursor.clone();
    thread::spawn(move || loop {
        thread::sleep(Duration::from_millis(250));
        let mut seen = subscription.lock().unwrap();
        let Some(previous) = *seen else { continue };
        let Ok(head) = watcher.event_head() else {
            continue;
        };
        if previous != head {
            let hint = json!({"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":"factory://events/latest"}});
            let mut out = io::stdout().lock();
            if writeln!(out, "{hint}").and_then(|_| out.flush()).is_err() {
                break;
            }
            *seen = Some(head);
        }
    });
    protocol::serve(
        io::stdin().lock(),
        io::stdout(),
        tools::tools(registry.is_some()),
        |name, args| match name {
            "@latest" => Ok(json!({"sequence":db.event_head()?})),
            "@subscribe" => {
                *cursor.lock().unwrap() = Some(db.event_head()?);
                Ok(json!({}))
            }
            "@unsubscribe" => {
                *cursor.lock().unwrap() = None;
                Ok(json!({}))
            }
            "get_blockers" if registry.is_some() => {
                let mut result = read::read(&db, name, args)?;
                for row in result["blockers"]
                    .as_array_mut()
                    .ok_or("invalid blocker list")?
                {
                    if row["kind"] == "Blocked" {
                        if let Some(run) = row["run"].as_u64() {
                            if let Some(question) = db.question(run)? {
                                row["question"] = json!(question);
                            }
                        }
                    }
                }
                Ok(result)
            }
            "get_request" => write::status(&db, args),
            "propose_issue" | "approve_issue" | "cancel_issue" | "resolve_blocker"
            | "hold_issue" => registry
                .as_ref()
                .ok_or("read only")?
                .submit(&mut db, name, args),
            _ => read::read(&db, name, args),
        },
    )?;
    Ok(())
}
