//! An explicitly enabled foreman may resolve a stopped assignment or
//! attest to a separate owner decision on an immutable replacement intent.
use super::*;
use dev_cli::factory::Recovery;

impl Registry {
    pub fn recover_task(
        &self,
        db: &mut Store,
        port: &Port,
        name: &str,
        mut args: Value,
    ) -> Result<Value, String> {
        let id = string(&mut args, "request_id", true)?;
        let version = number(&mut args, "expected_version")?;
        let issue = number(&mut args, "issue")?;
        let key = string(&mut args, "task", true)?;
        let run = number(&mut args, "run")?;
        let action = match name {
            "resolve_stopped_task" if args.get("retry_once").is_some() => {
                let mut retry = take(&mut args, "retry_once")?;
                let action = Recovery::RetryOnce {
                    revision: number(&mut retry, "revision")?,
                    digest: string(&mut retry, "digest", true)?,
                    head: string(&mut retry, "head", true)?,
                    readiness: string(&mut retry, "readiness", false)?,
                    rationale: string(&mut args, "rationale", false)?,
                };
                end(retry)?;
                action
            }
            "resolve_stopped_task" => Recovery::Guide {
                rationale: string(&mut args, "rationale", false)?,
                options: if args.get("options").is_some() {
                    Some(serde_json::from_value(take(&mut args, "options")?).map_err(|_| INVALID)?)
                } else {
                    None
                },
            },
            "revise_blocked_issue" => Recovery::Revise {
                current_digest: string(&mut args, "current_digest", true)?,
                proposal: string(&mut args, "proposal", true)?,
                digest: string(&mut args, "digest", true)?,
                owner_decision: string(&mut args, "owner_decision", true)?,
            },
            _ => return Err(INVALID.into()),
        };
        end(args)?;
        let command = Command::RecoverTask {
            issue,
            key,
            run,
            action,
        };
        if db.mailbox_status(SOURCE, &id)?.is_none() {
            if db.incident().map_err(|_| UNAVAILABLE)?.is_some() {
                return Err("project quarantined".into());
            }
            let state = db.snapshot().map_err(|_| UNAVAILABLE)?;
            if state.version != version {
                return Err("stale version, refresh and reconcile".into());
            }
            if let Command::RecoverTask { key, action, .. } = &command {
                if let Recovery::Revise {
                    proposal,
                    owner_decision,
                    ..
                } = action
                {
                    if port.retired.contains(proposal)
                        || self.decisions.iter().any(|d| {
                            d.decision == *owner_decision || d.proposal.as_ref() == Some(proposal)
                        })
                    {
                        return Err("reserved proposal or decision".into());
                    }
                }
                state.recovery_command(issue, key, run, action)?;
                if let Recovery::RetryOnce { head, .. } = action {
                    db.check_retry_launch(&state, run, head)?;
                }
            }
        }
        enqueue(db, id, version, command)
    }
}
