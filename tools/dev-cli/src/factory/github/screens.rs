//! Fetch only public synthetic results for active Code claims. The executor
//! never opens archives, follows worker-provided URLs or runs candidate code.
use super::*;
use sha2::{Digest, Sha256};
use std::{io::Write, path::Path};

const MAX: u64 = 32 * 1024 * 1024;
const LIST: &str = "actions/workflows/factory-ui.yml/runs?event=push&status=completed&per_page=30";

pub(crate) fn active(state: &Snapshot) -> Vec<(u64, u64)> {
    use crate::factory::RunPhase;
    state
        .runs
        .iter()
        .filter_map(|(&id, r)| {
            let issue = state.issues.get(&r.issue)?;
            (r.phase == RunPhase::Running
                && r.stopped.is_none()
                && r.quarantine.is_none()
                && issue.intent.artifact.is_none()
                && issue.revision == r.revision
                && issue.tasks.get(&r.key)?.spec.kind == Kind::Code)
                .then_some((r.issue, id))
        })
        .collect()
}

#[test]
fn only_live_code_can_request_evidence() {
    use crate::factory::{ArtifactFormat, RunPhase};
    let mut state = super::tests::check();
    assert!(active(&state).is_empty());
    let run = state.runs.get_mut(&2).unwrap();
    run.phase = RunPhase::Running;
    run.stopped = None;
    let key = run.key.clone();
    assert_eq!(active(&state), vec![(1, 2)]);
    state.runs.get_mut(&2).unwrap().quarantine = Some("held".into());
    assert!(active(&state).is_empty());
    state.runs.get_mut(&2).unwrap().quarantine = None;
    state.issues.get_mut(&1).unwrap().intent.artifact = Some(ArtifactFormat::Html);
    assert!(active(&state).is_empty());
    let issue = state.issues.get_mut(&1).unwrap();
    issue.intent.artifact = None;
    issue.tasks.get_mut(&key).unwrap().spec.kind = Kind::Check;
    assert!(active(&state).is_empty());
}

pub(crate) fn sync(claims: Vec<(u64, u64)>, directory: &Path) {
    let deadline = Instant::now() + Duration::from_secs(40);
    mirror(
        &claims,
        directory,
        |path| get(&format!("repos/{BRADOS}/{path}"), deadline),
        |id| {
            bytes(
                &format!("repos/{BRADOS}/actions/artifacts/{id}/zip"),
                deadline,
                MAX,
            )
            .ok()
        },
    );
}

fn mirror(
    claims: &[(u64, u64)],
    dir: &Path,
    mut read: impl FnMut(&str) -> Option<Value>,
    mut download: impl FnMut(u64) -> Option<Vec<u8>>,
) {
    if claims.is_empty() || !dir.canonicalize().is_ok_and(|p| p == dir && p.is_dir()) {
        return;
    }
    let Some(list) = read(LIST) else { return };
    for run in list["workflow_runs"].as_array().into_iter().flatten() {
        let (Some(id), Some(attempt), Some(branch), Some(sha)) = (
            run["id"].as_u64(),
            run["run_attempt"].as_u64(),
            run["head_branch"].as_str(),
            oid(&run["head_sha"]),
        ) else {
            continue;
        };
        if run["event"] != "push"
            || run["status"] != "completed"
            || run["repository"]["full_name"] != BRADOS
            || run["head_repository"]["full_name"] != BRADOS
            || run["path"] != ".github/workflows/factory-ui.yml"
            || !claims.iter().any(|(issue, run)| {
                branch
                    .strip_prefix(&format!("factory/qa-{issue}-{run}-"))
                    .is_some_and(|n| n.parse::<u64>().is_ok_and(|v| v > 0 && v.to_string() == n))
            })
        {
            continue;
        }
        let path = dir.join(format!("{id}-{attempt}.zip"));
        if path.exists() {
            continue;
        }
        let Some(artifacts) = read(&format!("actions/runs/{id}/artifacts?per_page=100")) else {
            continue;
        };
        let expected = format!("synthetic-ui-{sha}-{attempt}");
        for a in artifacts["artifacts"].as_array().into_iter().flatten() {
            let (Some(key), Some(size), Some(digest)) = (
                a["id"].as_u64(),
                a["size_in_bytes"].as_u64(),
                a["digest"].as_str(),
            ) else {
                continue;
            };
            if a["name"] != expected
                || a["expired"] != false
                || a["workflow_run"]["id"] != id
                || a["workflow_run"]["head_sha"] != sha
                || !(1..=MAX).contains(&size)
            {
                continue;
            }
            let Some(data) = download(key) else { continue };
            if data.len() as u64 != size || format!("sha256:{:x}", Sha256::digest(&data)) != digest
            {
                continue;
            }
            let saved = tempfile::NamedTempFile::new_in(dir).and_then(|mut file| {
                file.write_all(&data)?;
                file.persist_noclobber(&path).map_err(|e| e.error)?;
                Ok(())
            });
            if saved.is_err() {
                eprintln!("could not persist verified simulator evidence for {id}");
            }
            break;
        }
    }
}

#[test]
fn only_owned_and_digest_verified_results_are_cached() {
    use serde_json::json;
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().canonicalize().unwrap();
    let sha = "a".repeat(40);
    let item = json!({"id":6,"run_attempt":1,"head_branch":"factory/qa-12-17-2","head_sha":sha,
        "event":"push","status":"completed","repository":{"full_name":BRADOS},
        "head_repository":{"full_name":BRADOS},"path":".github/workflows/factory-ui.yml"});
    let artifact = json!({"id":43,"size_in_bytes":3,"expired":false,"name":format!("synthetic-ui-{sha}-1"),
        "workflow_run":{"id":6,"head_sha":sha},"digest":format!("sha256:{:x}",Sha256::digest(b"abc"))});
    let path = dir.join("6-1.zip");
    mirror(&[], &dir, |_| panic!(), |_| panic!());
    for key in [
        "/0/id",
        "/0/head_sha",
        "/0/event",
        "/0/status",
        "/0/repository/full_name",
        "/0/head_repository/full_name",
        "/0/path",
        "/0/head_branch",
        "/1/id",
        "/1/name",
        "/1/expired",
        "/1/workflow_run/id",
        "/1/workflow_run/head_sha",
        "/1/size_in_bytes",
        "/1/digest",
        "corrupt",
        "short",
        "good",
        "cached",
    ] {
        let mut data = json!([item, artifact]);
        if let Some(field) = data.pointer_mut(key) {
            *field = Value::Null
        }
        let mut requested = false;
        mirror(
            &[(12, 17)],
            &dir,
            |url| {
                Some(match url {
                    LIST => json!({"workflow_runs":[data[0]]}),
                    "actions/runs/6/artifacts?per_page=100" => json!({"artifacts":[data[1]]}),
                    _ => panic!(),
                })
            },
            |id| {
                assert_eq!(id, 43);
                requested = true;
                Some(match key {
                    "corrupt" => b"xyz".to_vec(),
                    "short" => vec![],
                    _ => b"abc".to_vec(),
                })
            },
        );
        assert_eq!(
            requested,
            matches!(key, "corrupt" | "short" | "good"),
            "{key}"
        );
        assert_eq!(path.exists(), matches!(key, "good" | "cached"), "{key}");
    }
    assert_eq!(std::fs::read(path).unwrap(), b"abc");
}
