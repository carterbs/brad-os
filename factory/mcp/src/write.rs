//! Legacy approvals and a separately enabled, trusted foreman port.
mod accept;
pub mod included;
pub mod qa;
mod recover;
pub use accept::Port;
use dev_cli::factory::{hash, store::Store, Actor, Command, Envelope, Intent};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::BTreeSet,
    io::Read,
    time::{SystemTime, UNIX_EPOCH},
};

const SOURCE: &str = "foreman-mcp";
const INVALID: &str = "invalid tool arguments";
const UNAVAILABLE: &str = "factory storage unavailable";
const CONFLICT: &str = "request_id already used for different input";
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Registry {
    project: String,
    decisions: Vec<Approval>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Approval {
    decision: String,
    issue: u64,
    head: String,
    priority: u8,
    proposal: Option<String>,
    intent: Intent,
}

fn id(s: &str) -> bool {
    (1..=128).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}
fn take(args: &mut Value, name: &str) -> Result<Value, String> {
    args.as_object_mut()
        .and_then(|m| m.remove(name))
        .ok_or_else(|| INVALID.into())
}
fn string(args: &mut Value, name: &str, identifier: bool) -> Result<String, String> {
    let Value::String(s) = take(args, name)? else {
        return Err(INVALID.into());
    };
    if s.trim().is_empty() || s.len() > 4096 || identifier && !id(&s) {
        return Err(INVALID.into());
    }
    Ok(s)
}
fn number(args: &mut Value, name: &str) -> Result<u64, String> {
    take(args, name)?.as_u64().ok_or_else(|| INVALID.into())
}
fn routing(args: &mut Value) -> Result<dev_cli::factory::Routing, String> {
    if args.get("routing").is_none() {
        return Ok(Default::default());
    }
    serde_json::from_value(take(args, "routing")?).map_err(|_| INVALID.into())
}
fn end(args: Value) -> Result<(), String> {
    if args == json!({}) {
        Ok(())
    } else {
        Err(INVALID.into())
    }
}
fn receipt(id: &str, status: &str) -> Value {
    json!({"request_id":id,"status":status})
}

pub fn status(db: &Store, mut args: Value) -> Result<Value, String> {
    let key = string(&mut args, "request_id", true)?;
    end(args)?;
    let found = db.mailbox_status(SOURCE, &key)?;
    Ok(receipt(
        &key,
        found.as_ref().map_or("not_found", |(_, s)| s.as_str()),
    ))
}

impl Registry {
    pub fn load(reader: impl Read, project: &str) -> Result<Self, String> {
        let bad = "invalid trusted approval registry";
        let registry: Self = serde_json::from_reader(reader).map_err(|_| bad)?;
        let mut seen = BTreeSet::new();
        if registry.project != project
            || registry.decisions.iter().any(|d| {
                !id(&d.decision)
                    || !seen.insert(&d.decision)
                    || d.issue == 0
                    || d.priority > 3
                    || d.head.len() != 40
                    || !d
                        .head
                        .bytes()
                        .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
                    || d.proposal.as_ref().is_some_and(|k| !id(k))
                    || d.intent.validate().is_err()
            })
        {
            return Err(bad.into());
        }
        Ok(registry)
    }
    pub fn needs_attention(&self, db: &Store) -> Result<Value, String> {
        db.foreman_needs_attention(self.decisions.iter().map(|d| {
            (
                d.issue,
                d.decision.as_str(),
                d.proposal.as_deref(),
                &d.intent,
            )
        }))
        .map(Value::Bool)
        .map_err(|_| UNAVAILABLE.into())
    }

    pub fn available(&self, db: &Store, version: u64) -> Result<Vec<Value>, String> {
        let pending = db
            .pending_decisions(
                version,
                self.decisions.iter().map(|d| {
                    (
                        d.issue,
                        d.decision.as_str(),
                        d.proposal.as_deref(),
                        &d.intent,
                    )
                }),
            )
            .map_err(|_| UNAVAILABLE)?;
        Ok(self
            .decisions
            .iter()
            .filter(|decision| pending.contains(&decision.decision))
            .map(|decision| {
                json!({
                    "proposal": decision.proposal,
                    "decision": decision.decision,
                    "issue": decision.issue,
                    "intent": decision.intent,
                    "head": decision.head
                })
            })
            .collect())
    }
    pub fn submit(&self, db: &mut Store, name: &str, mut args: Value) -> Result<Value, String> {
        let key = string(&mut args, "request_id", true)?;
        let version = number(&mut args, "expected_version")?;
        let command = match name {
            "propose_issue" => Command::Propose {
                key: string(&mut args, "key", true)?,
                text: string(&mut args, "text", false)?,
            },
            "approve_issue" => {
                let decision = string(&mut args, "decision", true)?;
                let d = self
                    .decisions
                    .iter()
                    .find(|d| d.decision == decision)
                    .ok_or("no registered owner agreement")?;
                if db.snapshot().map_err(|_| UNAVAILABLE)?.rejects_decision(
                    &d.decision,
                    d.proposal.as_deref(),
                    &d.intent,
                ) {
                    return Err("decision or proposal was rejected".into());
                }
                Command::Agree {
                    routing: routing(&mut args)?,
                    issue: d.issue,
                    intent: d.intent.clone(),
                    digest: hash(&d.intent),
                    decision,
                    priority: d.priority,
                    head: d.head.clone(),
                    proposal: d.proposal.clone(),
                }
            }
            "continue_artifact" => Command::ContinueArtifact {
                issue: number(&mut args, "issue")?,
                run: number(&mut args, "run")?,
                reason: string(&mut args, "reason", false)?,
            },
            "set_task_model" => Command::SetTaskModel {
                issue: number(&mut args, "issue")?,
                key: string(&mut args, "task", true)?,
                route: dev_cli::factory::Route {
                    model: serde_json::from_value(take(&mut args, "model")?)
                        .map_err(|_| INVALID)?,
                    effort: if args.get("effort").is_some() {
                        Some(string(&mut args, "effort", true)?)
                    } else {
                        None
                    },
                },
            },
            "hold_issue" => Command::Hold {
                issue: number(&mut args, "issue")?,
                reason: string(&mut args, "reason", false)?,
            },
            "resolve_blocker" => Command::Resolve {
                issue: number(&mut args, "issue")?,
                key: if args.get("key").is_some() {
                    Some(string(&mut args, "key", true)?)
                } else {
                    None
                },
                reason: string(&mut args, "reason", false)?,
            },
            "cancel_issue" => Command::Cancel(number(&mut args, "issue")?),
            _ => return Err(INVALID.into()),
        };
        end(args)?;
        enqueue(db, key, version, command)
    }
}
fn enqueue(db: &mut Store, key: String, version: u64, command: Command) -> Result<Value, String> {
    let request = Envelope {
        source: SOURCE.into(),
        id: key.clone(),
        actor: if matches!(command, Command::Feedback { .. }) {
            Actor::Provider
        } else {
            Actor::Dot
        },
        expected: Some(version),
        schema: 1,
        at: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| "clock unavailable")?
            .as_secs(),
        command,
    };
    // Reconcile before checking the current version, including after a
    // lost response. Only the host-generated clock may differ on retry.
    let previous = |db: &Store| -> Result<Option<Value>, String> {
        let Some((mut saved, status)) = db.mailbox_status(SOURCE, &key)? else {
            return Ok(None);
        };
        saved.at = request.at;
        if saved != request {
            return Err(CONFLICT.into());
        }
        Ok(Some(receipt(&key, &status)))
    };
    if let Some(old) = previous(db)? {
        return Ok(old);
    }
    // The reducer repeats this check transactionally when consuming.
    if db.snapshot().map_err(|_| UNAVAILABLE)?.version != version {
        return previous(db)?.ok_or_else(|| "stale version, refresh and reconcile".into());
    }
    if db.enqueue(&request).is_err() {
        return previous(db)?.ok_or_else(|| UNAVAILABLE.into());
    }
    Ok(receipt(&key, "queued"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use dev_cli::factory::{Policy, Status};

    fn decisions() -> Value {
        json!({"project":"demo","decisions":[{"decision":"owner-1","issue":7,
            "head":"a".repeat(40),"priority":2,"proposal":"proposal",
            "intent":{"outcome":"Inspect example","constraints":"Read only","criteria":["Checked"]}}]})
    }
    fn load(v: Value) -> Result<Registry, String> {
        Registry::load(v.to_string().as_bytes(), "demo")
    }
    fn db(path: &std::path::Path) -> Store {
        let p: Policy = serde_json::from_str(include_str!(
            "../../../tools/dev-cli/factory-policy.example.json"
        ))
        .unwrap();
        Store::open(path, p).unwrap()
    }
    #[test]
    fn artifact_format_is_part_of_the_trusted_intent() {
        let mut v = decisions();
        let original = hash(&load(v.clone()).unwrap().decisions[0].intent);
        for format in ["html", "pdf"] {
            v["decisions"][0]["intent"]["artifact"] = json!(format);
            let registry = load(v.clone()).unwrap();
            assert_ne!(hash(&registry.decisions[0].intent), original);
        }
        v["decisions"][0]["intent"]["artifact"] = json!("../../secret");
        assert!(load(v).is_err());
    }
    #[test]
    fn registry_rejects_invalid_authority() {
        for (pointer, value) in [
            ("/project", json!("other")),
            ("/decisions/0/intent/criteria", json!([])),
            ("/decisions/0/priority", json!(4)),
            ("/decisions/0/head", json!("main")),
            ("/decisions/0/head", json!("x".repeat(40))),
            ("/decisions/0/decision", json!("x/1")),
            ("/decisions/0/issue", json!(0)),
            ("/decisions/0/proposal", json!("")),
        ] {
            let mut v = decisions();
            *v.pointer_mut(pointer).unwrap() = value;
            assert!(load(v).is_err(), "{pointer}");
        }
        let mut v = decisions();
        let copy = v["decisions"][0].clone();
        v["decisions"].as_array_mut().unwrap().push(copy);
        assert!(load(v).is_err());
        assert!(Registry::load("invalid".as_bytes(), "demo").is_err());
    }
    #[test]
    fn actor_and_approval_injection_fail_before_storage() {
        let root = tempfile::tempdir().unwrap();
        let mut store = db(&root.path().join("db"));
        let registry = load(decisions()).unwrap();
        for extra in [
            json!({"decision":"forged"}),
            json!({"decision":"owner-1","actor":"Provider"}),
            json!({"decision":"owner-1","intent":{}}),
            json!({"decision":"owner-1","head":"new"}),
            json!({"decision":"owner-1","expected_version":7}),
            json!({"decision":null}),
        ] {
            let mut args = json!({"request_id":"request","expected_version":0});
            args.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            assert!(registry.submit(&mut store, "approve_issue", args).is_err());
        }
        for (name, extra) in [
            ("observe", json!({})),
            ("continue_artifact", json!({"issue":1,"reason":"fix"})),
            ("continue_artifact", json!({"issue":1,"run":1,"reason":" "})),
            (
                "continue_artifact",
                json!({"issue":1,"run":1,"reason":"fix","head":"injected"}),
            ),
            ("cancel_issue", json!({"issue":-1})),
            ("hold_issue", json!({"issue":1,"reason":" "})),
            ("propose_issue", json!({"text":"é".repeat(2049),"key":"a"})),
            (
                "resolve_blocker",
                json!({"issue":1,"key":"a/b","reason":"ok"}),
            ),
        ] {
            let mut args = extra;
            args["request_id"] = json!("request");
            args["expected_version"] = json!(0);
            assert!(registry.submit(&mut store, name, args).is_err());
        }
        assert_eq!(
            status(&store, json!({"request_id":"request"})).unwrap()["status"],
            "not_found"
        );
        assert_eq!(store.snapshot().unwrap().version, 0);
    }
    #[test]
    fn commands_reconcile_across_restart_and_optimistic_conflict() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("db");
        let mut store = db(&path);
        let registry = load(decisions()).unwrap();
        let proposal = json!({"request_id":"r1","expected_version":0,"key":"proposal","text":"Inspect example"});
        let submit = |db: &mut Store| {
            registry
                .submit(db, "propose_issue", proposal.clone())
                .unwrap()
        };
        assert_eq!(submit(&mut store)["status"], "queued");
        let mut stale = proposal.clone();
        stale["request_id"] = json!("competing");
        registry.submit(&mut store, "propose_issue", stale).unwrap();
        assert!(store.consume().unwrap());
        assert!(store.consume().unwrap_err().contains("stale version"));
        assert_eq!(
            status(&store, json!({"request_id":"competing"})).unwrap()["status"],
            "rejected"
        );
        drop(store);
        let mut store = db(&path);
        assert_eq!(submit(&mut store)["status"], "applied");
        let mut conflict = proposal.clone();
        conflict["text"] = json!("changed");
        assert_eq!(
            registry
                .submit(&mut store, "propose_issue", conflict)
                .unwrap_err(),
            CONFLICT
        );
        for (i, (tool, mut params)) in [
            ("approve_issue", json!({"decision":"owner-1"})),
            ("hold_issue", json!({"issue":7,"reason":"inspect"})),
            (
                "resolve_blocker",
                json!({"issue":7,"reason":"inspection done"}),
            ),
            ("cancel_issue", json!({"issue":7})),
        ]
        .into_iter()
        .enumerate()
        {
            params["request_id"] = json!(format!("op-{i}"));
            params["expected_version"] = json!(store.snapshot().unwrap().version);
            assert_eq!(
                registry.submit(&mut store, tool, params).unwrap()["status"],
                "queued"
            );
            assert!(store.consume().unwrap());
            let s = store.snapshot().unwrap();
            if i == 0 {
                assert_eq!(s.links["proposal"], 7);
                assert_eq!(s.issues[&7].tasks["plan"].status, Status::Assigned(1));
                assert_eq!(s.issues[&7].digest, hash(&registry.decisions[0].intent));
            }
            assert_eq!(s.paused.contains(&7), i == 1);
        }
        assert!(!store.consume().unwrap());
        store.verify_replay().unwrap();
    }
}

#[cfg(test)]
#[test]
fn registered_proposals_only() {
    let registry=Registry::load(json!({"project":"demo","decisions":[{"decision":"only","proposal":"key","issue":1,"priority":1,"head":"a".repeat(40),"intent":{"outcome":"test","criteria":["ok"],"constraints":"local"}}]}).to_string().as_bytes(),"demo").unwrap();
    let mut db = Store::open(
        std::path::Path::new(":memory:"),
        serde_json::from_str(include_str!(
            "../../../tools/dev-cli/factory-policy.example.json"
        ))
        .unwrap(),
    )
    .unwrap();
    db.service_init("fixture").unwrap();
    assert!(registry.available(&db, 0).unwrap().is_empty());
    registry
        .submit(
            &mut db,
            "propose_issue",
            json!({"key":"key","text":"ok","request_id":"proposal","expected_version":0}),
        )
        .unwrap();
    db.consume().unwrap();
    assert!(registry.available(&db, 0).is_err());
    assert_eq!(registry.available(&db, 1).unwrap()[0]["decision"], "only");
    registry
        .submit(
            &mut db,
            "approve_issue",
            json!({"decision":"only","request_id":"adopt","expected_version":1}),
        )
        .unwrap();
    assert!(registry.available(&db, 1).unwrap().is_empty());
    db.consume().unwrap();
    assert!(registry.available(&db, 2).unwrap().is_empty());
}

#[cfg(test)]
#[test]
fn registered_approval_disappears_when_matching_rejection_is_queued_and_durable() {
    let idea = json!({
        "outcome":"test",
        "criteria":["ok"],
        "constraints":"local"
    })
    .to_string();
    let registry = Registry::load(
        json!({"project":"demo","decisions":[{"decision":"approval","proposal":"key","issue":1,"priority":1,"head":"a".repeat(40),"intent":{"outcome":"test","criteria":["ok"],"constraints":"local"}}]})
            .to_string()
            .as_bytes(),
        "demo",
    )
    .unwrap();
    let mut db = Store::open(
        std::path::Path::new(":memory:"),
        serde_json::from_str(include_str!(
            "../../../tools/dev-cli/factory-policy.example.json"
        ))
        .unwrap(),
    )
    .unwrap();
    db.service_init("fixture").unwrap();
    registry
        .submit(
            &mut db,
            "propose_issue",
            json!({"key":"key","text":idea,"request_id":"proposal","expected_version":0}),
        )
        .unwrap();
    assert!(db.consume().unwrap());
    assert_eq!(registry.available(&db, 1).unwrap().len(), 1);

    registry
        .reject(
            &mut db,
            json!({
                "proposal":"key",
                "request_id":"rejection",
                "expected_version":1,
                "rationale":"Keep the current scope",
                "decision":"declined"
            }),
        )
        .unwrap();
    assert!(registry.available(&db, 1).unwrap().is_empty());
    assert!(db.consume().unwrap());
    assert!(registry.available(&db, 2).unwrap().is_empty());
}
