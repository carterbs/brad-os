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
    let value = if text.trim_start().starts_with('{') {
        serde_json::from_str::<Intent>(text).map_err(|_| "invalid structured proposal")?
    } else {
        Intent {
            outcome: text.into(),
            constraints: "Stay within the approved proposal.".into(),
            criteria: BTreeSet::from(["Verify every requirement in the approved outcome.".into()]),
            artifact: None,
        }
    };
    value.validate()?;
    Ok(value)
}

impl Registry {
    pub fn active(mut self, port: Option<&Port>) -> Self {
        if let Some(p) = port {
            self.decisions
                .retain(|d| !d.proposal.as_ref().is_some_and(|k| p.retired.contains(k)));
        }
        self
    }

    pub fn review(&self, port: &Port, view: &Value) -> Result<Value, String> {
        let mut choices = serde_json::Map::new();
        for (key, text) in view["proposals"].as_object().ok_or(UNAVAILABLE)? {
            if view["links"].get(key).is_some()
                || port.retired.contains(key)
                || self
                    .decisions
                    .iter()
                    .any(|d| d.proposal.as_ref() == Some(key))
            {
                continue;
            }
            if let Ok(value) = intent(text.as_str().ok_or(UNAVAILABLE)?) {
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
        if port.retired.contains(&proposal)
            || s.links.contains_key(&proposal)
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
        let approved = intent(s.proposals.get(&proposal).ok_or("missing proposal")?)?;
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
        let view = json!({"proposals":{"old":"old","broken":"{","live":"live","linked":"submitted"},"links":{"linked":4}});
        let choices = registry.review(&port, &view).unwrap();
        assert_eq!(choices.as_object().unwrap().len(), 1);
        assert!(choices.get("live").is_some());
        assert_eq!(registry.decisions[0].issue, 7);
        assert!(registry.active(Some(&port)).decisions.is_empty());
    }
}
