//! Offline evidence only. Main is read for ancestry and protection, never targeted.
use super::*;

pub(in crate::factory) const BASELINE: &str = "15946e883bf4bb83bbe40aef92602b2c798ec706";

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub(in crate::factory) struct Proof {
    pub baseline: String,
    pub main: String,
    pub main_tree: String,
    pub integration: String,
    pub integration_tree: String,
    pub protection_digest: String,
}

pub(in crate::factory) fn observe() -> Result<Proof, String> {
    let deadline = Instant::now() + Duration::from_secs(45);
    checked_base(|path| get(path, deadline))
        .ok_or("unverified cutover ancestry or protection".into())
}

pub(in crate::factory) fn checked_base(fetch: impl FnMut(&str) -> Option<Value>) -> Option<Proof> {
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch,
    };
    let integration_policy = api.read("branches/integration/protection")?;
    let main_policy = api.read("branches/main/protection")?;
    if !protected(&integration_policy, &main_policy) {
        return None;
    }
    let main = api.tip("main")?;
    let integration = api.tip(INTEGRATION)?;
    if !api.contains(&main, BASELINE) || !api.contains(&integration, &main) {
        return None;
    }
    let mut tree = |sha: &str| -> Option<String> {
        let commit = api.read(&format!("git/commits/{sha}"))?;
        if commit["sha"] != sha {
            return None;
        }
        Some(oid(&commit["tree"]["sha"])?.into())
    };
    let main_tree = tree(&main)?;
    let integration_tree = tree(&integration)?;
    if main == integration && main_tree != integration_tree {
        return None;
    }
    Some(Proof {
        baseline: BASELINE.into(),
        main,
        main_tree,
        integration,
        integration_tree,
        protection_digest: super::super::hash(&(main_policy, integration_policy)),
    })
}
