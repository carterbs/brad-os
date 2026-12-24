//! Local single-principal MCP. The trusted launcher supplies all authority.
//! No request can select a project, a credential, a provider or a database.
#[cfg(test)]
use dev_cli::factory::*;
#[cfg(test)]
use std::collections::{BTreeMap, BTreeSet};
mod failures;
#[cfg(test)]
#[path = "../../../tools/dev-cli/src/factory/fixtures.rs"]
mod inclusion_fixtures;
mod protocol;
mod read;
mod tools;
mod write;
use dev_cli::factory::{agents::Agents, store::Store, Policy};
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

const HELP: &str = "factory-mcp DB POLICY.json [--foreman APPROVALS.json | --dot APPROVALS.json [--accept PORT.json [--recovery [--models AGENTS.toml]]]]";
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args = env::args().skip(1).collect::<Vec<_>>();
    if args == ["--help"] {
        println!("{HELP}");
        return Ok(());
    }
    if let [op, path, policy, run, candidate, pr] = args.as_slice() {
        if op == "--review-inclusion" {
            let policy = serde_json::from_reader(File::open(policy)?)?;
            println!(
                "{}",
                write::included::inspect(
                    Path::new(path),
                    &policy,
                    run.parse()?,
                    candidate,
                    pr.parse()?
                )?
            );
            return Ok(());
        }
    }
    let [path, policy, extra @ ..] = args.as_slice() else {
        return Err(HELP.into());
    };
    let policy: Policy = serde_json::from_reader(File::open(policy)?)?;
    let (extra, model_manifest) = match extra {
        [flag, _, accept, _, recovery, models, path]
            if flag == "--dot"
                && accept == "--accept"
                && recovery == "--recovery"
                && models == "--models" => (&extra[..5], Some(path.as_str())),
        _ => (extra, None),
    };
    let recovery = matches!(extra,[flag,_,accept,_,last] if flag=="--dot" && accept=="--accept" && last=="--recovery");
    let extra = if recovery { &extra[..4] } else { extra };
    let (extra, port) = match extra {
        [flag, _, accept, path] if flag == "--dot" && accept == "--accept" => (
            &extra[..2],
            Some(write::Port::load(File::open(path)?, &policy.project)?),
        ),
        _ => (extra, None),
    };
    let dot = matches!(extra, [flag,_] if flag=="--dot");
    let model_config = match model_manifest {
        Some(path) if recovery && dot && port.is_some() => {
            Some(Agents::load(Path::new(path))?)
        }
        Some(_) => return Err(HELP.into()),
        None => None,
    };
    let project = policy.project.clone();
    let registry = match extra {
        [] => None,
        [flag, path] if flag == "--foreman" || dot => {
            Some(write::Registry::load(File::open(path)?, &policy.project)?)
        }
        _ => return Err(HELP.into()),
    };
    let mut db = Store::open_existing(Path::new(path), policy.clone())?;
    // Use a separate connection for notification hints. A slow client never
    // holds a SQLite transaction. The journal remains the source of truth.
    let watcher = Store::open_existing(Path::new(path), policy.clone())?;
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
    let mut listed = tools::tools(registry.is_some());
    if port.is_some() {
        listed
            .as_array_mut()
            .unwrap()
            .push(tools::accept_proposal());
    }
    if recovery {
        listed
            .as_array_mut()
            .unwrap()
            .push(tools::retire_included());
        listed.as_array_mut().unwrap().extend(tools::recovery());
        listed.as_array_mut().unwrap().extend(tools::qa());
        listed.as_array_mut().unwrap().push(tools::failures());
    }
    if model_config.is_some() {
        listed
            .as_array_mut()
            .unwrap()
            .push(tools::override_task_model());
    }
    let current_registry = || {
        write::Registry::load(
            File::open(&extra[1]).map_err(|_| "registry unavailable")?,
            &project,
        )
    };
    if dot {
        listed.as_array_mut().unwrap().retain(|v| {
            !matches!(
                v["name"].as_str(),
                Some("cancel_issue" | "hold_issue" | "resolve_blocker")
            )
        });
        for tool in listed.as_array_mut().unwrap() {
            tool["name"] = json!(format!("live_{}", tool["name"].as_str().unwrap()));
            tool["description"] = json!(format!(
                "LIVE BradOS factory. {}",
                tool["description"].as_str().unwrap()
            ));
        }
    }
    protocol::serve(
        io::stdin().lock(),
        dot,
        io::stdout(),
        listed,
        |name, args| {
            let name = if dot {
                name.strip_prefix("live_").unwrap_or(name)
            } else {
                name
            };
            match name {
                "@latest" => Ok(json!({"sequence":db.event_head()?})),
                "@subscribe" => {
                    *cursor.lock().unwrap() = Some(db.event_head()?);
                    Ok(json!({}))
                }
                "@unsubscribe" => {
                    *cursor.lock().unwrap() = None;
                    Ok(json!({}))
                }
                "list_failures" if dot && recovery => failures::list(Path::new(path), &db, args),
                "needs_attention" if registry.is_some() => {
                    if args != json!({}) {
                        return Err("invalid arguments".into());
                    }
                    if recovery
                        && dot
                        && failures::status(Path::new(path), None, 1)["attention"] == true
                    {
                        return Ok(json!(true));
                    }
                    if dot {
                        current_registry()?
                            .active(port.as_ref())
                            .needs_attention(&db)
                    } else {
                        registry
                            .as_ref()
                            .ok_or("registry unavailable")?
                            .needs_attention(&db)
                    }
                }
                "get_blockers" if registry.is_some() => {
                    let mut result = read::scoped(&db, name, args, recovery && dot)?;
                    for row in result["blockers"]
                        .as_array_mut()
                        .ok_or("invalid blocker list")?
                    {
                        if row["kind"] == "Blocked" {
                            if let Some(run) = row["run"].as_u64() {
                                if let Some(question) = db.question(run)? {
                                    read::attach_question(row, &question);
                                }
                            }
                        }
                    }
                    if recovery && dot {
                        result["recovery_notices"] = db.lost_work_notices(
                            result["version"].as_u64().ok_or("missing version")?,
                        )?;
                        let mut recent = failures::list(Path::new(path), &db, json!({"limit": 5}))?;
                        result["executor"] = recent["executor"].take();
                        failures::check_blockers(&db, &mut result)?;
                        write::included::attach(&db, Path::new(&extra[1]), &mut result);
                        result["scheduler"] = recent["scheduler"].take();
                        let qa = write::qa::queue(&db, json!({}))?;
                        if qa["version"] == result["version"] {
                            result["mac_qa"] = json!({"runs":qa["requests"].as_array().unwrap().iter().map(|r|&r["run"]).collect::<Vec<_>>(),"handoff":"Stopped native work. Preserve candidates and holds. Workers own QA. Reconcile access before resuming or return existing exact-tree evidence via live_report_qa."});
                        }
                    }
                    Ok(result)
                }
                "cancel_issue" | "hold_issue" | "resolve_blocker" if dot => {
                    Err("local operator only".into())
                }
                "retire_included" if recovery && dot => {
                    current_registry()?;
                    write::included::retire(&mut db, Path::new(path), Path::new(&extra[1]), args)
                }
                "list_qa_requests" if recovery && dot => write::qa::queue(&db, args),
                "report_qa" | "request_repair" if recovery && dot => {
                    current_registry()?;
                    write::qa::submit(&mut db, name, args)
                }
                "resolve_stopped_task" | "revise_blocked_issue" if recovery && dot => {
                    current_registry()?.recover_task(
                        &mut db,
                        port.as_ref().ok_or("recovery disabled")?,
                        name,
                        args,
                    )
                }
                "accept_proposal" if dot => current_registry()?.accept(
                    &mut db,
                    port.as_ref().ok_or("approval port disabled")?,
                    args,
                ),
                "approve_issue" if dot => current_registry()?
                    .active(port.as_ref())
                    .submit(&mut db, name, args),
                "list_issues" if dot => {
                    let mut view = read::read(&db, name, args)?;
                    let current = current_registry()?.active(port.as_ref());
                    if let Some(p) = &port {
                        view["reviewable"] = current.review(p, &view)?;
                    }
                    view["registered_decisions"] = json!(current
                        .available(&db, view["version"].as_u64().ok_or("missing version")?)?);
                    view["project"] = json!(project);
                    Ok(view)
                }
                "get_request" if dot => write::status_foreman(&db, args),
                "get_request" => write::status(&db, args),
                "override_task_model" if dot && recovery => write::override_task(
                    &mut db,
                    &policy,
                    model_config.as_ref().ok_or("task override configuration unavailable")?,
                    args,
                ),
                "propose_issue" | "approve_issue" | "continue_artifact" | "cancel_issue"
                | "resolve_blocker" | "hold_issue" | "set_task_model" => registry
                    .as_ref()
                    .ok_or("read only")?
                    .submit(&mut db, name, args),
                _ => read::scoped(&db, name, args, registry.is_some()).map(|mut v| {
                    if dot && v.is_object() {
                        v["project"] = json!(project);
                    }
                    v
                }),
            }
        },
    )?;
    Ok(())
}
