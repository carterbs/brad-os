//! Read-only Cloud selector. The trusted coordinator supplies one verified snapshot.
use serde::{Deserialize, Serialize};
use std::{collections::BTreeSet, io, process::ExitCode};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Snapshot {
    integration: String,
    free_agents: usize,
    leases: Vec<Lease>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Lease {
    issue: u64,
    uuid: String,
    scope: Vec<String>,
    owner: Owner,
}

#[derive(Deserialize)]
#[serde(tag = "state", rename_all = "snake_case", deny_unknown_fields)]
enum Owner {
    Queued {
        priority: u8,
        ready: bool,
        approved: bool,
        dependencies_met: bool,
        cloud_safe: bool,
        dispatch: Box<Pins>,
        current: Box<Pins>,
    },
    Claimed {},
    Running {
        thread: String,
    },
    Interrupted {},
    Terminal {
        stopped: bool,
        withdrawn: bool,
        settled: bool,
        receipt: Receipt,
    },
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Receipt {
    issue: u64,
    uuid: String,
    evidence: String,
}

#[derive(Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct Pins {
    parent: String,
    child: String,
    manifest: String,
    base: String,
    revision: Option<String>,
}

#[derive(Serialize, Default, Debug)]
struct Plan {
    queued: Vec<String>,
    claimed: Vec<String>,
    running: Vec<String>,
    held: Vec<String>,
    terminal: Vec<String>,
    launch: Vec<String>,
    deferred: std::collections::BTreeMap<String, &'static str>,
}

fn hex(s: &str, len: usize) -> bool {
    s.len() == len && s.bytes().all(|b| b.is_ascii_hexdigit())
}

fn uuid(s: &str) -> bool {
    s.split('-').map(str::len).eq([8, 4, 4, 4, 12]) && hex(&s.replace('-', ""), 32)
}

impl Pins {
    fn valid(&self, base: &str) -> bool {
        self.base == base
            && [&self.parent, &self.child, &self.manifest]
                .iter()
                .all(|v| hex(v, 64))
            && self.revision.as_ref().is_none_or(|v| hex(v, 40))
    }
}

fn overlaps(a: &str, b: &str) -> bool {
    a == b
        || a.strip_prefix(b).is_some_and(|s| s.starts_with('/'))
        || b.strip_prefix(a).is_some_and(|s| s.starts_with('/'))
}

fn select(snapshot: Snapshot) -> Result<Plan, &'static str> {
    if snapshot.leases.len() > 5 || !hex(&snapshot.integration, 40) {
        return Err("invalid integration or more than five reservations");
    }
    let mut plan = Plan::default();
    let (mut issues, mut tokens, mut threads) = (BTreeSet::new(), BTreeSet::new(), BTreeSet::new());
    let mut queue = vec![];
    let mut busy = Vec::new();
    for lease in snapshot.leases {
        let Lease {
            issue,
            uuid: id,
            scope,
            owner,
        } = lease;
        if issue == 0
            || !issues.insert(issue)
            || !uuid(&id)
            || !tokens.insert(id.to_ascii_lowercase())
        {
            return Err("invalid or conflicting issue/UUID");
        }
        if scope.is_empty()
            || scope.iter().any(|p| {
                p.contains(['\\', '*', '?', '[', ']'])
                    || p.split('/').any(|s| matches!(s, "" | "." | ".."))
            })
        {
            return Err("require concrete repository paths for every lease");
        }
        match owner {
            Owner::Queued {
                priority,
                ready,
                approved,
                dependencies_met,
                cloud_safe,
                dispatch,
                current,
            } => {
                plan.queued.push(id.clone());
                let reason = if !ready || priority > 3 || !cloud_safe || issue == 85 {
                    "ineligible"
                } else if !approved {
                    "approval"
                } else if !dependencies_met {
                    "dependencies"
                } else if dispatch != current || !dispatch.valid(&snapshot.integration) {
                    "stale"
                } else {
                    queue.push((priority, issue, id, scope));
                    continue;
                };
                plan.deferred.insert(id, reason);
                continue;
            }
            Owner::Claimed {} => plan.claimed.push(id),
            Owner::Running { thread } => {
                if thread.trim().is_empty() || !threads.insert(thread) {
                    return Err("missing or duplicate running owner");
                }
                plan.running.push(id);
            }
            Owner::Terminal {
                stopped: true,
                withdrawn: true,
                settled: true,
                receipt,
            } if receipt.issue == issue
                && receipt.uuid == id
                && !receipt.evidence.trim().is_empty() =>
            {
                plan.terminal.push(id)
            }
            _ => plan.held.push(id),
        }
        // Even a verified terminal handoff occupies its slot until Sol releases it.
        busy.extend(scope);
    }
    queue.sort_unstable();
    for (_, _, id, scope) in queue {
        if busy.iter().any(|a| scope.iter().any(|b| overlaps(a, b))) {
            plan.deferred.insert(id, "overlap");
        } else if plan.launch.len() >= snapshot.free_agents {
            plan.deferred.insert(id, "capacity");
        } else {
            plan.launch.push(id);
            busy.extend(scope);
        }
    }
    Ok(plan)
}

fn main() -> ExitCode {
    match serde_json::from_reader(io::stdin().lock())
        .map_err(|_| "invalid snapshot")
        .and_then(select)
    {
        Ok(plan) => {
            println!("{}", serde_json::to_string(&plan).unwrap());
            ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}
