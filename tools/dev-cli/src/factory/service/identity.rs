// Local BradOS deployment only. The trusted scheduler selects a capability from
// the task kind. No prompt text, repository file or tool argument selects it.
use super::super::agents::Role;
use super::{github, hash, require, service_pin, Agents, Kind, Policy};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{io::Write, path::Path, process::Command};
pub(crate) const ROOT: &str = "/Users/bradcarter/.local/share/brados-factory/live";
pub(crate) const ENDPOINT: &str = "ws://127.0.0.1:4572";
// The launcher and provider remain private host assets. No role or credential
// input is accepted from a worker, a project manifest or a connector.
const OLD_PIN: &str = "0d2f92383237d0aa6d3436d31db667968577232f758ab022614570abfcca1b9c";
const POLICY: &str = "9635108e48ce13406022d733a3251c3a6b8177c2a32e8f846fa3f4c1c5ad511f";
const PROFILE_CONFIG: &str = "b360be83f2749c529219dfcbb0ee447d0a6b50450faa8bfa816b744f385f26ac";
const HELPER: &str = "339bb83367bd7c0a78808e2eaa5fd583e3ffac3a9745acdc47443a73abeb103a";
const SCRIPT: &str =
    "private/recovery-28d4f48/source/tools/dev-cli/src/factory/service/issue-token.cjs";

pub(in crate::factory) fn check_pin(endpoint: &str, cwd: &str, old: &str) -> Result<(), String> {
    if endpoint == ENDPOINT || cwd == format!("{ROOT}/repo") {
        require(
            endpoint == ENDPOINT && cwd == format!("{ROOT}/repo") && old == OLD_PIN,
            "live deployment pin mismatch",
        )?;
    }
    Ok(())
}

// The only approved prompt change. Derive the historical identity from the
// exact inverse transform, rather than loosening the immutable host pin.
pub(in crate::factory) const PRIOR_PR_TEXT: &str =
    " to main after local validation, unless the approved intent requires draft-only.";
pub(in crate::factory) const CURRENT_PR_TEXT: &str =
    " to the configured protected integration base after local validation, unless the approved intent requires draft-only.";

pub(in crate::factory) fn rewrite_prompt(
    a: &Agents,
    from: &str,
    to: &str,
) -> Result<Agents, String> {
    require(
        a.digest == hash(&(&a.repo, &a.base, &a.endpoint, &a.roles)),
        "invalid agent digest",
    )?;
    let mut result = a.clone();
    let role = result
        .roles
        .get_mut(&Role::Integrator)
        .ok_or("missing Integrator")?;
    require(
        role.prompt.matches(from).count() == 1 && !role.prompt.contains(to),
        "not the exact Integrator prompt transition",
    )?;
    role.prompt = role.prompt.replacen(from, to, 1);
    result.digest = hash(&(&result.repo, &result.base, &result.endpoint, &result.roles));
    Ok(result)
}

pub(in crate::factory) fn verify_historical_pin(a: &Agents, cwd: &str) -> Result<(), String> {
    if a.endpoint != ENDPOINT && cwd != format!("{ROOT}/repo") {
        return Ok(());
    }
    let historical = |roles: &_| {
        service_pin(
            cwd,
            &hash(&(&a.repo, "main", &a.endpoint, roles)),
            &None,
            true,
        )
    };
    if check_pin(&a.endpoint, cwd, &historical(&a.roles)).is_ok() {
        return Ok(());
    }
    let prior = rewrite_prompt(a, CURRENT_PR_TEXT, PRIOR_PR_TEXT)
        .map_err(|_| "live deployment pin mismatch")?;
    check_pin(&a.endpoint, cwd, &historical(&prior.roles))
}

pub(super) fn verify(
    path: &Path,
    p: &Policy,
    a: &Agents,
    cwd: &str,
    protected: bool,
    rates: bool,
) -> Result<(), String> {
    let db = Path::new(ROOT).join("state/project.db");
    if p.project == "brados-live"
        || a.endpoint == ENDPOINT
        || path == db
        || cwd == format!("{ROOT}/repo")
    {
        require(
            path == db
                && a.endpoint == ENDPOINT
                && p.project == "brados-live"
                && a.repo == github::BRADOS
                && a.base == github::INTEGRATION
                && protected
                && !rates
                && p.limit == 5
                && p.runners.get("local").is_some_and(|r| r.limit == 5)
                && (hash(p) == POLICY
                    || p.before_task_routing()
                        .is_ok_and(|old| hash(&old) == POLICY))
                && a.digest == hash(&(&a.repo, &a.base, &a.endpoint, &a.roles)),
            "live deployment mismatch",
        )?;
        verify_historical_pin(a, cwd)?;
    }
    Ok(())
}

fn checked_file(path: &Path, expected: &str) -> Result<Vec<u8>, String> {
    let bad = "untrusted deployment file";
    if !path.symlink_metadata().is_ok_and(|m| m.is_file()) {
        return Err(bad.into());
    }
    let bytes = std::fs::read(path).map_err(|_| bad)?;
    require(format!("{:x}", Sha256::digest(&bytes)) == expected, bad)?;
    Ok(bytes)
}

pub(super) fn check_profiles(root: &Path) -> Result<(), String> {
    checked_file(&root.join("home/config.toml"), PROFILE_CONFIG)?;
    checked_file(&root.join(SCRIPT), HELPER)?;
    role_directories(root)
}
fn role_directories(root: &Path) -> Result<(), String> {
    for role in ["read", "code", "integration"] {
        let path = root.join(role);
        require(
            path.canonicalize().is_ok_and(|p| p == path && p.is_dir()),
            "invalid role directory",
        )?;
    }
    Ok(())
}

pub(crate) fn profile(kind: Kind) -> &'static str {
    match kind {
        Kind::Code => "code",
        Kind::Integration => "integration",
        Kind::Planning | Kind::Review | Kind::Check => "read",
    }
}
fn permissions(role: &str) -> Result<Value, String> {
    if !["code", "integration", "read"].contains(&role) {
        return Err("unknown role".into());
    }
    Ok(json!({"contents":if role=="code"{"write"}else{"read"},
    "pull_requests":if role=="integration"{"write"}else{"read"},
    "checks":"read","actions":"read","issues":"read"}))
}
fn persist(root: &Path, role: &str, reply: Value, at: u64) -> Result<u64, String> {
    let expires = reply["expires_at"]
        .as_str()
        .and_then(|v| {
            time::OffsetDateTime::parse(v, &time::format_description::well_known::Rfc3339).ok()
        })
        .and_then(|v| u64::try_from(v.unix_timestamp()).ok())
        // Require at least half a fresh hour to avoid a tight renewal loop.
        // Allow one minute of clock skew above GitHub's one-hour lifetime.
        .filter(|v| (1800..=3660).contains(&v.saturating_sub(at)))
        .ok_or("GitHub App grant expiry invalid or too near. Check provider and host clock")?;
    let expected = permissions(role)?;
    let bad = "unexpected GitHub App grant";
    let allowed = reply["permissions"].as_object().ok_or(bad)?;
    if !expected
        .as_object()
        .unwrap()
        .iter()
        .all(|(k, v)| allowed.get(k) == Some(v))
        || allowed.iter().any(|(k, v)| {
            !expected.get(k).is_some_and(|x| x == v) && !(k == "metadata" && v == "read")
        })
        || reply["repositories"]
            .as_array()
            .is_none_or(|r| r.len() != 1 || r[0]["full_name"] != "carterbs/brad-os")
    {
        return Err(bad.into());
    }
    let token = reply["token"]
        .as_str()
        .filter(|s| s.starts_with("ghs_") && s.len() > 20 && !s.chars().any(char::is_whitespace))
        .ok_or(bad)?;
    let dir = root.join(role);
    if dir.canonicalize().ok().as_ref() != Some(&dir) {
        return Err(bad.into());
    }
    let mut out = tempfile::NamedTempFile::new_in(&dir).map_err(|_| bad)?;
    let data = json!({"github.com":{"oauth_token":token,"git_protocol":"https","user":"brad-os-factory[bot]"}});
    write!(out, "{data}").map_err(|_| bad)?;
    out.persist(dir.join("hosts.yml")).map_err(|_| bad)?;
    Ok(expires)
}
pub(super) fn provision(role: &str) -> Result<u64, String> {
    check_profiles(Path::new(ROOT))?;
    let script = checked_file(&Path::new(ROOT).join(SCRIPT), HELPER)?;
    issue(Path::new(ROOT), role, &script, super::now, |cmd| {
        cmd.output().map_err(|_| "credential helper unavailable")
    })
}

fn issue(
    root: &Path,
    role: &str,
    script: &[u8],
    clock: impl FnOnce() -> Result<u64, String>,
    execute: impl FnOnce(&mut Command) -> Result<std::process::Output, &'static str>,
) -> Result<u64, String> {
    let body = json!({"repositories":["brad-os"],"permissions":permissions(role)?});
    // Node's built-in RS256 and HTTPS support. No tokens in arguments, logs or server requests.
    let script = std::str::from_utf8(script).map_err(|_| "invalid grant helper")?;
    let result = execute(Command::new(root.join("bin/node")).env_clear().args([
        "-e",
        script,
        &body.to_string(),
    ]))?;
    if !result.status.success() {
        return Err("GitHub App credential unavailable".into());
    }
    persist(
        root,
        role,
        serde_json::from_slice(&result.stdout).map_err(|_| "invalid grant")?,
        clock()?,
    )
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn min_grants() {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().canonicalize().unwrap();
        for (kind, role) in [
            (Kind::Code, "code"),
            (Kind::Integration, "integration"),
            (Kind::Check, "read"),
            (Kind::Planning, "read"),
            (Kind::Review, "read"),
        ] {
            assert_eq!(profile(kind), role);
            std::fs::create_dir_all(dir.path().join(role)).unwrap();
            let p = permissions(role).unwrap();
            assert_eq!(p["contents"] == "write", role == "code");
            assert_eq!(p["pull_requests"] == "write", role == "integration");
            let grant = json!({"expires_at":"1970-01-01T01:00:00Z","token":format!("ghs_{}", "x".repeat(24)),"permissions":p,"repositories":[{"full_name":"carterbs/brad-os"}]});
            persist(&base, role, grant.clone(), 0).unwrap();
            for (path, v) in [
                ("/permissions/contents", json!("admin")),
                ("/permissions", json!({"pull_requests":"write"})),
                ("/repositories", json!([])),
                ("/token", json!("short")),
            ] {
                let mut bad = grant.clone();
                *bad.pointer_mut(path).unwrap() = v;
                assert!(persist(&base, role, bad, 0).is_err());
            }
            let mut bad = grant;
            bad["permissions"]["administration"] = json!("write");
            assert!(persist(&base, role, bad, 0).is_err());
        }
        assert!(permissions("foreman").is_err());
    }

    #[test]
    fn scoped_deployment_refuses_partial_matches() {
        let mut a =
            Agents::load(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml"))
                .unwrap();
        let mut p = crate::factory::fixtures::policy();
        let repo = format!("{ROOT}/repo");
        let db = Path::new(ROOT).join("state/project.db");
        let scratch = Path::new("/tmp/fixture.db");
        assert!(verify(scratch, &p, &a, "/tmp", false, false).is_ok());
        assert!(verify(&db, &p, &a, "/tmp", true, false).is_err());
        assert!(verify(scratch, &p, &a, &repo, true, false).is_err());
        a.endpoint = ENDPOINT.into();
        assert!(verify(scratch, &p, &a, "/tmp", true, false).is_err());
        p.project = "brados-live".into();
        for (merge, rates) in [(false, false), (true, true), (true, false)] {
            assert!(verify(&db, &p, &a, &repo, merge, rates).is_err());
        }
        assert!(check_pin(ENDPOINT, &repo, OLD_PIN).is_ok());
        assert!(check_pin(ENDPOINT, &repo, "stale").is_err());
        assert!(check_pin(ENDPOINT, "/tmp", OLD_PIN).is_err());
        assert!(check_pin("ws://127.0.0.1:4500", &repo, OLD_PIN).is_err());
    }

    #[test]
    #[cfg(unix)]
    fn private_helper_and_atomic_grants() {
        use std::fs;
        use std::os::unix::{
            fs::{symlink, PermissionsExt},
            process::ExitStatusExt,
        };
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        assert!(check_profiles(&root).is_err());
        assert!(role_directories(&root).is_err());
        for name in ["read", "code", "integration"] {
            fs::create_dir(root.join(name)).unwrap();
        }
        role_directories(&root).unwrap();
        let path = root.join("fixture");
        fs::write(&path, b"fixture").unwrap();
        let digest = format!("{:x}", Sha256::digest(b"fixture"));
        assert_eq!(checked_file(&path, &digest).unwrap(), b"fixture");
        assert!(checked_file(&path, HELPER).is_err());
        symlink(&path, root.join("link")).unwrap();
        assert!(checked_file(&root.join("link"), &digest).is_err());
        let output = |status, data| {
            Ok(std::process::Output {
                stdout: data,
                stderr: vec![],
                status: std::process::ExitStatus::from_raw(status),
            })
        };
        let grant = json!({"expires_at":"1970-01-01T01:00:00Z","token":format!("ghs_{}", "x".repeat(24)),"permissions":permissions("code").unwrap(),"repositories":[{"full_name":github::BRADOS}]});
        issue(
            &root,
            "code",
            b"fixture",
            || Ok(0),
            |cmd| {
                assert_eq!(Path::new(cmd.get_program()), root.join("bin/node"));
                let args = cmd.get_args().collect::<Vec<_>>();
                assert_eq!(args.len(), 3);
                let body: Value = serde_json::from_str(args[2].to_str().unwrap()).unwrap();
                assert_eq!(
                    body,
                    json!({"repositories":["brad-os"],"permissions":permissions("code").unwrap()})
                );
                output(0, serde_json::to_vec(&grant).unwrap())
            },
        )
        .unwrap();
        let file = root.join("code/hosts.yml");
        let before = fs::read(&file).unwrap();
        for at in [2700, 3600, 5300] {
            assert!(issue(
                &root,
                "code",
                b"fixture",
                || Ok(at),
                |_| output(0, serde_json::to_vec(&grant).unwrap())
            )
            .is_err());
        }
        for invalid in [Value::Null, json!("bad"), json!("1970-01-02T00:00:00Z")] {
            let mut bad = grant.clone();
            bad["expires_at"] = invalid;
            assert!(persist(&root, "code", bad, 0).is_err());
        }
        assert!(persist(&root, "read", grant.clone(), 0).is_err());
        assert_eq!(fs::metadata(&file).unwrap().permissions().mode() & 0o077, 0);
        assert!(issue(&root, "code", b"fixture", || Ok(0), |_| output(256, vec![])).is_err());
        assert!(issue(&root, "code", b"fixture", || Ok(0), |_| output(0, vec![])).is_err());
        assert!(issue(&root, "code", b"fixture", || Ok(0), |_| Err("unavailable")).is_err());
        assert!(issue(&root, "foreman", b"fixture", || Ok(0), |_| panic!()).is_err());
        assert!(issue(&root, "code", &[255], || Ok(0), |_| panic!()).is_err());
        assert_eq!(fs::read(&file).unwrap(), before);
        fs::rename(root.join("code"), root.join("other")).unwrap();
        symlink(root.join("other"), root.join("code")).unwrap();
        assert!(role_directories(&root).is_err());
        assert!(persist(&root, "code", grant, 0).is_err());
    }
}
