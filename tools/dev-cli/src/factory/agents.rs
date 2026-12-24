//! Resolve trusted deployment settings before scheduling. Prompt paths are
//! relative to the manifest and must stay inside its directory after resolution.
use super::{hash, Kind, Model};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fs,
    path::{Component, Path},
};
use toml_edit::{DocumentMut, Table};

#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd, Serialize, Deserialize)]
pub enum Role {
    Foreman,
    Planner,
    Worker,
    Inspector,
    Integrator,
}

impl Role {
    pub fn for_kind(kind: Kind) -> Self {
        match kind {
            Kind::Planning => Self::Planner,
            Kind::Code | Kind::Check => Self::Worker,
            Kind::Review => Self::Inspector,
            Kind::Integration => Self::Integrator,
        }
    }
}

const ROLES: [(&str, Role); 5] = [
    ("foreman", Role::Foreman),
    ("planner", Role::Planner),
    ("worker", Role::Worker),
    ("inspector", Role::Inspector),
    ("integrator", Role::Integrator),
];

#[derive(Clone, Debug, Serialize)]
pub struct Agent {
    pub model: String,
    pub effort: String,
    pub prompt: String,
    pub tier: Model,
    pub capabilities: Vec<ProviderCapability>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct ProviderCapability {
    pub tier: Model,
    pub model: String,
    pub effort: String,
}

#[derive(Clone, Debug)]
pub struct Agents {
    pub roles: BTreeMap<Role, Agent>,
    pub repo: String,
    pub base: String,
    pub endpoint: String,
    pub digest: String,
}

fn reject_unknown(table: &Table, allowed: &[&str]) -> Result<(), String> {
    if let Some((key, _)) = table.iter().find(|(key, _)| !allowed.contains(key)) {
        return Err(format!("unknown agent configuration key {key}"));
    }
    Ok(())
}

fn field(table: &Table, name: &str) -> Result<String, String> {
    table
        .get(name)
        .and_then(|v| v.as_str())
        .filter(|v| !v.trim().is_empty() && v.trim() == *v)
        .map(str::to_string)
        .ok_or_else(|| format!("missing or invalid {name}"))
}

fn token(text: &str) -> bool {
    !text.is_empty()
        && !text.starts_with(['-', '.'])
        && text
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b'-'))
}

fn read_text(path: &Path) -> Result<String, String> {
    fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))
}

fn read_prompt(root: &Path, relative: &str) -> Result<String, String> {
    let path = Path::new(relative);
    if !path.components().all(|c| matches!(c, Component::Normal(_))) {
        return Err("expected a relative prompt path".into());
    }
    let target = root
        .join(path)
        .canonicalize()
        .map_err(|e| format!("{relative}: {e}"))?;
    if !target.starts_with(root) || !target.is_file() {
        return Err("prompt must be a file inside the manifest directory".into());
    }
    let prompt = read_text(&target)?;
    if prompt.trim().is_empty() || prompt.contains('\0') {
        return Err("empty or invalid prompt".into());
    }
    Ok(prompt)
}

impl Agent {
    fn resolve(root: &Path, table: &Table) -> Result<Self, String> {
        reject_unknown(table, &["model", "tier", "effort", "prompt", "capabilities"])?;
        let tier = match field(table, "tier")?.as_str() {
            "Luna" => Model::Luna,
            "Sol" => Model::Sol,
            "Astra" => Model::Astra,
            _ => return Err("unknown scheduler tier".into()),
        };
        let model = field(table, "model")?;
        let effort = field(table, "effort")?;
        if !token(&model)
            || !matches!(
                effort.as_str(),
                "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
            )
        {
            return Err("invalid model ID or reasoning effort".into());
        }
        let prompt = read_prompt(root, &field(table, "prompt")?)?;
        let mut capabilities = vec![ProviderCapability {
            tier,
            model: model.clone(),
            effort: effort.clone(),
        }];
        if let Some(value) = table.get("capabilities") {
            let entries = value
                .as_array_of_tables()
                .ok_or("invalid provider capabilities")?;
            for entry in entries {
                reject_unknown(entry, &["tier", "model", "effort"])?;
                let tier = match field(entry, "tier")?.as_str() {
                    "Luna" => Model::Luna,
                    "Sol" => Model::Sol,
                    "Astra" => Model::Astra,
                    _ => return Err("unknown scheduler tier".into()),
                };
                let model = field(entry, "model")?;
                let effort = field(entry, "effort")?;
                if !token(&model)
                    || !matches!(
                        effort.as_str(),
                        "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
                    )
                    || capabilities
                        .iter()
                        .any(|known| known.tier == tier && known.effort == effort)
                {
                    return Err("invalid or duplicate provider capability".into());
                }
                capabilities.push(ProviderCapability {
                    tier,
                    model,
                    effort,
                });
            }
        }
        Ok(Self {
            tier,
            model,
            effort,
            prompt,
            capabilities,
        })
    }

    pub fn provider_model(&self, tier: Model, effort: &str) -> Option<&str> {
        self.capabilities
            .iter()
            .find(|capability| capability.tier == tier && capability.effort == effort)
            .map(|capability| capability.model.as_str())
    }
}

impl Agents {
    pub fn provider_model(&self, kind: Kind, tier: Model, effort: &str) -> Option<&str> {
        self.roles
            .get(&Role::for_kind(kind))?
            .provider_model(tier, effort)
    }

    // Use the original role's configured ID for its own tier. For cross-tier
    // requests the canonical worker/planner ID wins over incidental roles.
    pub fn model_id(&self, role: Role, tier: Model) -> Option<&str> {
        [
            role,
            Role::Worker,
            Role::Planner,
            Role::Inspector,
            Role::Integrator,
        ]
        .into_iter()
        .filter_map(|r| self.roles.get(&r))
        .find(|a| a.tier == tier)
        .map(|a| a.model.as_str())
        .or_else(|| (tier == Model::Astra).then_some("gpt-6.3-astra"))
    }

    pub fn load(path: &Path) -> Result<Self, String> {
        let manifest = path
            .canonicalize()
            .map_err(|e| format!("{}: {e}", path.display()))?;
        let root = manifest.parent().ok_or("missing manifest directory")?;
        let doc = read_text(&manifest)?
            .parse::<DocumentMut>()
            .map_err(|e| format!("invalid agents TOML: {e}"))?;
        let settings = doc.as_table();
        reject_unknown(
            settings,
            &["repo", "base", "endpoint", "roles", "unattended"],
        )?;
        let repo = field(settings, "repo")?;
        let base = field(settings, "base")?;
        let endpoint = field(settings, "endpoint")?;
        if !repo
            .split_once('/')
            .is_some_and(|(owner, name)| token(owner) && token(name))
        {
            return Err("expected owner/repo".into());
        }
        if !base.split('/').all(|part| {
            token(part) && !part.contains("..") && !part.ends_with(".lock") && !part.ends_with('.')
        }) {
            return Err("invalid base branch".into());
        }
        let port = endpoint
            .strip_prefix("ws://127.0.0.1:")
            .and_then(|port| port.parse::<u16>().ok());
        if !port.is_some_and(|port| port != 0 && endpoint == format!("ws://127.0.0.1:{port}")) {
            return Err("expected ws://127.0.0.1:<port>".into());
        }
        let config = settings
            .get("roles")
            .and_then(|v| v.as_table())
            .ok_or("missing roles")?;
        reject_unknown(config, &ROLES.map(|(name, _)| name))?;
        let common = if settings.contains_key("unattended") {
            Some(read_prompt(root, &field(settings, "unattended")?)?)
        } else {
            None
        };
        let mut roles = BTreeMap::new();
        for (name, role) in ROLES {
            let table = config
                .get(name)
                .and_then(|v| v.as_table())
                .ok_or_else(|| format!("missing role {name}"))?;
            let mut agent = Agent::resolve(root, table).map_err(|e| format!("{name}: {e}"))?;
            if role != Role::Foreman {
                if let Some(text) = &common {
                    agent.prompt = format!("{text}\n\n{}", agent.prompt);
                }
            }
            roles.insert(role, agent);
        }
        // Hash the effective values, including prompt bytes. Relocating the
        // manifest or changing a comment does not change the assigned work.
        let digest = hash(&(&repo, &base, &endpoint, &roles));
        Ok(Self {
            roles,
            repo,
            base,
            endpoint,
            digest,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(dir: &Path) -> String {
        let mut doc = String::from(
            "repo='owner/demo'\nbase='release/main'\nendpoint='ws://127.0.0.1:4500'\n",
        );
        for (name, role) in ROLES {
            let tier = match role {
                Role::Worker => "Luna",
                Role::Inspector => "Astra",
                _ => "Sol",
            };
            fs::write(dir.join(format!("{name}.md")), name).unwrap();
            doc.push_str(&format!("[roles.{name}]\nmodel='gpt-5.4'\ntier='{tier}'\neffort='medium'\nprompt='{name}.md'\n"));
        }
        doc
    }

    fn load(dir: &Path, doc: &str) -> Result<Agents, String> {
        let path = dir.join("agents.toml");
        fs::write(&path, doc).unwrap();
        Agents::load(&path)
    }

    #[test]
    fn pins_resolved_settings_and_separates_foreman_from_task_roles() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let doc = config(root);
        let agents = load(root, &doc).unwrap();
        assert_eq!(agents.roles.len(), 5);
        assert_eq!(agents.repo, "owner/demo");
        assert_eq!(agents.base, "release/main");
        assert_eq!(agents.endpoint, "ws://127.0.0.1:4500");
        assert_eq!(agents.roles[&Role::Foreman].prompt, "foreman");
        for (kind, role, tier) in [
            (Kind::Planning, Role::Planner, Model::Sol),
            (Kind::Code, Role::Worker, Model::Luna),
            (Kind::Check, Role::Worker, Model::Luna),
            (Kind::Review, Role::Inspector, Model::Astra),
            (Kind::Integration, Role::Integrator, Model::Sol),
        ] {
            assert_eq!(Role::for_kind(kind), role);
            assert_eq!(agents.roles[&role].tier, tier);
        }
        assert_eq!(
            agents.digest,
            load(root, &format!("# comment\n{doc}")).unwrap().digest
        );
        for (before, after) in [
            ("gpt-5.4", "gpt-5.4-mini"),
            ("medium", "low"),
            ("4500", "4501"),
            ("owner", "other"),
            ("main", "next"),
            ("Astra", "Sol"),
        ] {
            let changed = load(root, &doc.replacen(before, after, 1)).unwrap();
            assert_ne!(changed.digest, agents.digest);
        }
        fs::write(root.join("integrator.md"), "changed").unwrap();
        assert_ne!(agents.digest, load(root, &doc).unwrap().digest);
    }

    #[test]
    fn rejects_untrusted_or_incomplete_routing() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let doc = config(root);
        assert!(Agents::load(&root.join("none")).is_err());
        assert!(load(root, "[broken").is_err());
        assert!(load(root, doc.split("[roles.").next().unwrap()).is_err());
        assert!(load(root, doc.split("[roles.integrator]").next().unwrap()).is_err());
        assert!(load(root, &format!("{doc}unknown=true")).is_err());
        for (before, after) in [
            ("owner/demo", "owner/other/demo"),
            ("owner/demo", "-flag/demo"),
            ("release/main", "main..next"),
            ("release/main", "main.lock"),
            ("127.0.0.1", "localhost"),
            ("4500", "0"),
            ("4500", "4500@other"),
            ("4500", "65536"),
            ("foreman]", "foreman2]"),
            ("gpt-5.4", ""),
            ("gpt-5.4", "--flag"),
            ("medium", "bogus"),
            ("Sol", "bad"),
            ("planner.md", "../planner.md"),
            ("planner.md", "/planner.md"),
            ("planner.md", "absent.md"),
        ] {
            assert!(
                load(root, &doc.replace(before, after)).is_err(),
                "{before} -> {after}"
            );
        }
        fs::write(root.join("planner.md"), "  ").unwrap();
        assert!(load(root, &doc).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn prompt_symlink_cannot_escape_manifest_directory() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("factory");
        fs::create_dir(&root).unwrap();
        let doc = config(&root);
        std::os::unix::fs::symlink(dir.path().join("external"), root.join("escape.md")).unwrap();
        fs::write(dir.path().join("external"), "untrusted").unwrap();
        assert!(load(&root, &doc.replace("worker.md", "escape.md"))
            .unwrap_err()
            .contains("inside"));
    }

    #[test]
    fn unattended_instructions_pinned_for_all_dispatched_roles() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory");
        let settings = Agents::load(&root.join("agents.toml")).unwrap();
        let common = read_prompt(&root.canonicalize().unwrap(), "prompts/unattended.md").unwrap();
        for (role, agent) in settings.roles {
            assert_eq!(agent.prompt.starts_with(&common), role != Role::Foreman);
        }
        let dir = tempfile::tempdir().unwrap();
        let doc = format!("unattended='shared.md'\n{}", config(dir.path()));
        assert!(load(dir.path(), &doc).is_err());
        fs::write(dir.path().join("shared.md"), "first").unwrap();
        let initial = load(dir.path(), &doc).unwrap();
        fs::write(dir.path().join("shared.md"), "second").unwrap();
        assert_ne!(initial.digest, load(dir.path(), &doc).unwrap().digest);
    }

    #[test]
    fn provider_capabilities_are_explicit_exact_role_model_effort_pairs() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let base = config(root);
        let extended = format!(
            "{base}\n[[roles.worker.capabilities]]\ntier='Astra'\nmodel='gpt-5.4'\neffort='high'\n"
        );
        let initial = load(root, &base).unwrap();
        let capable = load(root, &extended).unwrap();
        assert_ne!(initial.digest, capable.digest);
        assert_eq!(
            capable.provider_model(Kind::Code, Model::Astra, "high"),
            Some("gpt-5.4")
        );
        assert_eq!(
            capable.provider_model(Kind::Code, Model::Astra, "medium"),
            None
        );
        assert_eq!(
            capable.provider_model(Kind::Review, Model::Astra, "high"),
            None
        );
        assert_eq!(
            capable.roles[&Role::Worker].prompt,
            initial.roles[&Role::Worker].prompt
        );
        assert!(load(
            root,
            &format!(
                "{extended}[[roles.worker.capabilities]]\ntier='Astra'\nmodel='other'\neffort='high'\n"
            )
        )
        .is_err());
        assert!(load(
            root,
            &format!("{extended}[[roles.worker.capabilities]]\nunknown='bad'\n")
        )
        .is_err());
        assert!(load(
            root,
            &format!("{base}\n[roles.worker.capabilities]\ntier='Astra'\nmodel='gpt-5.4'\neffort='high'\n")
        )
        .is_err());
    }
}
