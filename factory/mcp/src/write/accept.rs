//! Only a dedicated, authenticated Dot launcher can enable this port.
use super::*;
use std::{path::Path, process::Command as Git};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Port {
    project: String,
    repository: String,
    pub(super) retired: BTreeSet<String>,
}

impl Port {
    pub fn load(reader: impl Read, project: &str) -> Result<Self, String> {
        let bad = "invalid foreman port";
        let p: Self = serde_json::from_reader(reader).map_err(|_| bad)?;
        if p.project != project
            || p.retired.iter().any(|k| !id(k))
            || !(Path::new(&p.repository).is_absolute()
                || p.repository.starts_with("https://github.com/"))
        {
            return Err(bad.into());
        }
        Ok(p)
    }

    fn head(&self) -> Result<String, String> {
        let bad = "cannot resolve trusted integration";
        let out = Git::new("git")
            .args([
                "ls-remote",
                "--exit-code",
                "--refs",
                "--",
                &self.repository,
                "refs/heads/integration",
            ])
            .env("GIT_TERMINAL_PROMPT", "0")
            .stdin(std::process::Stdio::null())
            .output()
            .map_err(|_| bad)?;
        let head = std::str::from_utf8(&out.stdout)
            .ok()
            .and_then(|s| s.strip_suffix("\trefs/heads/integration\n"))
            .ok_or(bad)?;
        if !out.status.success()
            || head.len() != 40
            || !head
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        {
            return Err(bad.into());
        }
        Ok(head.into())
    }
}

// Existing plain-text proposals are indivisible. Structured proposals use
// the same typed intent (including artifact format) as the scheduler.
fn intent(text: &str) -> Result<Intent, String> {
    Intent::from_proposal(text)
}

impl Registry {
    pub fn active(mut self, port: Option<&Port>) -> Self {
        if let Some(p) = port {
            self.decisions
                .retain(|d| !d.proposal.as_ref().is_some_and(|k| p.retired.contains(k)));
        }
        self
    }

    pub fn review(&self, port: &Port, db: &Store, view: &Value) -> Result<Value, String> {
        let state = db.snapshot().map_err(|_| UNAVAILABLE)?;
        let mut choices = serde_json::Map::new();
        for (key, text) in view["proposals"].as_object().ok_or(UNAVAILABLE)? {
            let text = text.as_str().ok_or(UNAVAILABLE)?;
            if view["links"].get(key).is_some()
                || port.retired.contains(key)
                || state.rejects_proposal(key, text)
                || self
                    .decisions
                    .iter()
                    .any(|d| d.proposal.as_ref() == Some(key))
            {
                continue;
            }
            if let Ok(value) = intent(text) {
                choices.insert(key.clone(), json!({"digest":hash(&value),"intent":value}));
            }
        }
        Ok(Value::Object(choices))
    }

    pub fn accept(&self, db: &mut Store, port: &Port, mut args: Value) -> Result<Value, String> {
        let request_id = string(&mut args, "request_id", true)?;
        let version = number(&mut args, "expected_version")?;
        let proposal = string(&mut args, "proposal", true)?;
        let digest = string(&mut args, "digest", true)?;
        let decision = string(&mut args, "decision", true)?;
        let routing = routing(&mut args)?;
        end(args)?;
        // On replay the integration SHA and allocator may have advanced. Match only
        // the immutable client inputs before consulting current state or Git.
        if let Some((old, status)) = db.mailbox_status(SOURCE, &request_id)? {
            if let Command::Agree {
                routing: saved,
                proposal: Some(k),
                digest: d,
                decision: r,
                issue,
                ..
            } = old.command
            {
                if old.expected == Some(version)
                    && k == proposal
                    && d == digest
                    && r == decision
                    && saved == routing
                {
                    return Ok(json!({"request_id":request_id,"status":status,"issue":issue}));
                }
            }
            return Err(CONFLICT.into());
        }
        let s = db.snapshot().map_err(|_| UNAVAILABLE)?;
        if s.version != version {
            return Err("stale version, refresh and reconcile".into());
        }
        let approved = intent(s.proposals.get(&proposal).ok_or("missing proposal")?)?;
        if port.retired.contains(&proposal)
            || s.links.contains_key(&proposal)
            || s.rejects_decision(&decision, Some(&proposal), &approved)
            || self
                .decisions
                .iter()
                .any(|d| d.proposal.as_ref() == Some(&proposal) || d.decision == decision)
            || s.issues
                .values()
                .any(|i| i.decision == decision || i.previous_decisions.contains(&decision))
        {
            return Err("proposal or decision unavailable".into());
        }
        if hash(&approved) != digest {
            return Err("reviewed digest mismatch".into());
        }
        let issue = s
            .issues
            .keys()
            .copied()
            .chain(self.decisions.iter().map(|d| d.issue))
            .max()
            .unwrap_or(0)
            .checked_add(1)
            .ok_or("issue overflow")?;
        let command = Command::Agree {
            routing,
            issue,
            intent: approved,
            digest,
            decision,
            priority: 1,
            head: port.head()?,
            proposal: Some(proposal),
        };
        let mut answer = enqueue(db, request_id, version, command)?;
        answer["issue"] = json!(issue);
        Ok(answer)
    }

    pub fn reject(&self, db: &mut Store, mut args: Value) -> Result<Value, String> {
        let request_id = string(&mut args, "request_id", true)?;
        let version = number(&mut args, "expected_version")?;
        let proposal = args
            .as_object_mut()
            .and_then(|fields| fields.remove("proposal"))
            .map(|value| match value {
                Value::String(key) if id(&key) => Ok(key),
                _ => Err("invalid tool arguments".to_owned()),
            })
            .transpose()?;
        let supplied_idea = args
            .as_object_mut()
            .and_then(|fields| fields.remove("idea"))
            .map(|value| match value {
                Value::String(idea) if !idea.trim().is_empty() && idea.len() <= 4096 => Ok(idea),
                _ => Err("invalid tool arguments".to_owned()),
            })
            .transpose()?;
        if proposal.is_some() == supplied_idea.is_some() {
            return Err("provide exactly one proposal key or idea text".into());
        }
        let rationale = string(&mut args, "rationale", false)?;
        if rationale.len() > 1024 {
            return Err("rationale exceeds 1024 UTF-8 bytes".into());
        }
        let decision = string(&mut args, "decision", true)?;
        end(args)?;

        // Reconcile an identical request before reading mutable scheduler
        // state. The stored idea is authoritative if the proposal has since
        // been adopted or the connector restarted.
        if let Some((old, status)) = db.mailbox_status(SOURCE, &request_id)? {
            if let Command::Reject {
                decision: old_decision,
                proposal: old_proposal,
                idea: old_idea,
                rationale: old_rationale,
            } = old.command
            {
                let source_matches = match (&proposal, &supplied_idea) {
                    (Some(key), None) => old_proposal.as_ref() == Some(key),
                    (None, Some(idea)) => old_proposal.is_none() && old_idea == *idea,
                    _ => false,
                };
                if old.expected == Some(version)
                    && source_matches
                    && old_decision == decision
                    && old_rationale == rationale
                {
                    return Ok(receipt(&request_id, &status));
                }
            }
            return Err(CONFLICT.into());
        }

        let state = db.snapshot().map_err(|_| UNAVAILABLE)?;
        if state.version != version {
            return Err("stale version, refresh and reconcile".into());
        }
        let idea = if let Some(key) = &proposal {
            state
                .proposals
                .get(key)
                .cloned()
                .ok_or("missing proposal")?
        } else {
            supplied_idea.ok_or("missing idea text")?
        };
        let duplicate_proposal =
            proposal.is_none() && state.proposals.values().any(|text| text == &idea);
        let already_approved = proposal.is_none()
            && Intent::from_proposal(&idea).ok().is_some_and(|candidate| {
                state.issues.values().any(|issue| issue.intent == candidate)
            });
        if state.rejection_conflicts(&decision, proposal.as_deref())
            || self.decisions.iter().any(|old| old.decision == decision)
            || state.rejects_idea(&idea)
            || duplicate_proposal
            || already_approved
            || proposal
                .as_deref()
                .is_some_and(|key| state.links.contains_key(key))
        {
            return Err("decision or idea was already rejected".into());
        }
        enqueue(
            db,
            request_id,
            version,
            Command::Reject {
                decision,
                proposal,
                idea,
                rationale,
            },
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn private_port_filters_obsolete_handoffs_but_reserves_their_ids() {
        let config = json!({"project":"demo","repository":"/fixture","retired":["old"]});
        let load = |v: Value| Port::load(v.to_string().as_bytes(), "demo");
        for (key, value) in [
            ("project", json!("elsewhere")),
            ("repository", json!("ext::unsafe")),
            ("retired", json!(["bad/key"])),
        ] {
            let mut bad = config.clone();
            bad[key] = value;
            assert!(load(bad).is_err());
        }
        let port = load(config).unwrap();
        let registry = Registry {
            project: "demo".into(),
            decisions: vec![Approval {
                decision: "former".into(),
                issue: 7,
                head: "a".repeat(40),
                priority: 1,
                proposal: Some("old".into()),
                intent: intent("old").unwrap(),
            }],
        };
        let temp = tempfile::tempdir().unwrap();
        let policy: dev_cli::factory::Policy = serde_json::from_str(include_str!(
            "../../../../tools/dev-cli/factory-policy.example.json"
        ))
        .unwrap();
        let db = Store::open(&temp.path().join("db"), policy).unwrap();
        let view = json!({"proposals":{"old":"old","broken":"{","live":"live","linked":"submitted"},"links":{"linked":4}});
        let choices = registry.review(&port, &db, &view).unwrap();
        assert_eq!(choices.as_object().unwrap().len(), 1);
        assert!(choices.get("live").is_some());
        assert_eq!(registry.decisions[0].issue, 7);
        assert!(registry.active(Some(&port)).decisions.is_empty());
    }
}
