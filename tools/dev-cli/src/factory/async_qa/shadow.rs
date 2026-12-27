//! Replay the read-only join against an isolated private cursor. The distinct
//! record shape prevents a shadow baseline from seeding the promotion ledger.
use super::{
    backlog::{Backlog, Baseline},
    ingest, journal, status,
};
use crate::factory::{hash, Policy};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::BTreeSet,
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Shadow {
    baseline: String,
    policy_digest: String,
    queue: Backlog,
}
impl Shadow {
    fn status(&self, now: u64) -> Value {
        let mut result = status::summary(&self.queue, now);
        result["baseline"] = json!(self.baseline);
        result["mode"] = json!("shadow");
        result
    }
}

pub fn run(args: &[String]) -> Result<Value, String> {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| "clock before epoch")?
        .as_secs();
    match args {
        [cmd] if cmd=="run-protected"=> super::qualification::protected::run(false,now),
        [cmd] if cmd=="requalify-protected"=> super::qualification::protected::run(true,now),
        [cmd,root,maintenance @ ..] if cmd=="qualify"=> super::qualification::run(Path::new(root),maintenance,now),
        [cmd,dir] if cmd=="status" => Ok(journal::read::<Shadow>(Path::new(dir))?.ok_or("no shadow observations")?.status(now)),
        [cmd,dir,repo,db,policy,base,tip,maintenance @ ..] if cmd=="shadow"=>{
            let repo=Path::new(repo);
            let policy:Policy=serde_json::from_slice(&std::fs::read(policy).map_err(|_|"cannot read policy")?).map_err(|_|"invalid policy")?;
            let maintenance:BTreeSet<_>=maintenance.iter().cloned().collect();
            journal::transact(Path::new(dir),|old:Option<Shadow>|{
                let mut state=match old {
                    None=>Shadow{
                        baseline:base.clone(),policy_digest:hash(&policy),
                        queue:Backlog::from_baseline(Baseline{head:base.clone(),main:base.clone(),tree:ingest::commit_tree(repo,base)?,evidence_digest:hash(&("shadow only",base))})?
                    },
                    Some(s) if s.baseline==*base && s.policy_digest==hash(&policy)=>s,
                    Some(_)=>return Err("shadow baseline or policy changed".into()),
                };
                let delta=ingest::observe(repo,Path::new(db),&policy,state.queue.integration_tip(),tip,&maintenance,now)?;
                state.queue.ingest(&delta)?;
                if state.queue.active().is_none(){state.queue.plan(now)?;}
                let status=state.status(now);
                Ok((state,status))
            })
        },
        _=>Err("usage: factory-candidate shadow DIR REPO DB POLICY BASE_SHA TIP_SHA [MAINTENANCE_SHA ...] | status DIR | qualify PRIVATE_LAB [MAINTENANCE_SHA ...] | run-protected | requalify-protected".into())
    }
}
