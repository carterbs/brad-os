//! Independently verify a dirty PR whose comparison base trails integration.
//! Never infer a conflict from the absence of checks or a merge ref.
use super::*;
use crate::factory::{store::Store, Actor, Envelope};
use crate::runner::{spawn_in_process_group, terminate_process_group};
use std::{
    io::{Seek, SeekFrom},
    path::Path,
};

const REMOTE: &str = "git@github.com:carterbs/brad-os.git";

fn git(dir: &Path, args: &[&str], code: i32, deadline: Instant) -> Option<Vec<u8>> {
    bounded_git(dir, args, code, deadline, 1024 * 1024)
}
pub(in crate::factory) fn bounded_git(
    dir: &Path,
    args: &[&str],
    code: i32,
    deadline: Instant,
    limit: u64,
) -> Option<Vec<u8>> {
    if Instant::now() >= deadline {
        return None;
    }
    let mut file = tempfile::tempfile().ok()?;
    let mut cmd = Command::new("git");
    for (key, _) in std::env::vars_os() {
        if key.to_string_lossy().starts_with("GIT_") {
            cmd.env_remove(key);
        }
    }
    cmd.current_dir(dir)
        .args(args)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_NO_REPLACE_OBJECTS", "1")
        .env(
            "GIT_SSH_COMMAND",
            "ssh -o BatchMode=yes -o StrictHostKeyChecking=yes",
        )
        .stdin(Stdio::null())
        .stdout(file.try_clone().ok()?)
        .stderr(Stdio::null());
    let (mut child, group) = spawn_in_process_group(&mut cmd).ok()?;
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.code() == Some(code) => break,
            Ok(Some(_)) => return None,
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(25)),
            _ => {
                terminate_process_group(&mut child, group, Duration::from_millis(100));
                let _ = child.wait();
                return None;
            }
        }
    }
    if file.metadata().ok()?.len() > limit {
        return None;
    }
    file.seek(SeekFrom::Start(0)).ok()?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).ok()?;
    Some(bytes)
}

pub(super) fn confirmed(head: &str, base: &str, paths: &BTreeSet<String>) -> bool {
    prove(
        REMOTE,
        head,
        base,
        paths,
        Instant::now() + Duration::from_secs(20),
    )
    .is_some()
}
fn prove(
    remote: &str,
    head: &str,
    base: &str,
    paths: &BTreeSet<String>,
    deadline: Instant,
) -> Option<()> {
    if !valid_sha(head) || !valid_sha(base) || head == base {
        return None;
    }
    let dir = tempfile::tempdir().ok()?;
    let run = |args: &[&str], code| git(dir.path(), args, code, deadline);
    run(&["init", "--bare", "--template="], 0)?;
    run(&["remote", "add", "origin", remote], 0)?;
    run(
        &[
            "fetch",
            "--no-tags",
            "--no-recurse-submodules",
            "--filter=blob:none",
            "origin",
            head,
            base,
        ],
        0,
    )?;
    let raw = run(
        &[
            "merge-tree",
            "--write-tree",
            "--no-messages",
            "--name-only",
            "-z",
            head,
            base,
        ],
        1,
    )?;
    let (tree, conflicts) = std::str::from_utf8(&raw).ok()?.split_once('\0')?;
    let scoped = |names: &str| {
        names.ends_with('\0')
            && names
                .split_terminator('\0')
                .all(|f| !f.is_empty() && paths.iter().any(|p| Path::new(f).starts_with(p)))
    };
    if !valid_sha(tree) || !scoped(conflicts) {
        return None;
    }
    let diff = run(
        &["diff", "--no-renames", "--name-only", "-z", base, tree],
        0,
    )?;
    scoped(std::str::from_utf8(&diff).ok()?).then_some(())
}

// One-shot poll during a rolling upgrade. Never run another dispatcher or
// accept a caller-provided result. Only a pending, sent conflict can advance.
pub fn refresh_gate(db: &mut Store, policy: &Policy, key: &str) -> Result<String, String> {
    refresh_using(db, key, |state, effect| {
        if !integration_ready(policy) {
            return Err("protection unavailable".into());
        }
        poll(BRADOS, INTEGRATION, policy, state, effect)
    })
}

fn refresh_using(
    db: &mut Store,
    key: &str,
    observe: impl FnOnce(&Snapshot, &Effect) -> Result<Option<Receipt>, String>,
) -> Result<String, String> {
    let state = db.snapshot()?;
    let Some(effect @ Effect::Gate { issue, .. }) = state.pending.get(key) else {
        return Err("no current gate".into());
    };
    if state.project != "brados-live"
        || state.paused.contains(issue)
        || !state.recovering.is_empty()
        || db.incident()?.is_some()
        || db.ingress_count()? != 0
        || !db
            .service_outstanding()?
            .iter()
            .any(|(k, e)| k == key && e == effect)
    {
        return Err("gate unavailable".into());
    }
    let Some(Receipt::Failed(reason)) = observe(&state, effect)? else {
        return Err("no confirmed repair".into());
    };
    if !reason.starts_with("Conflict proposal v1\n") {
        return Err("no protected conflict proposal".into());
    }
    let input = Envelope {
        source: "host-gate-observation".into(),
        id: format!("{key}/{}", state.version),
        actor: Actor::Provider,
        expected: Some(state.version),
        at: std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(|e| e.to_string())?
            .as_secs(),
        schema: 1,
        command: crate::factory::Command::Receipt {
            key: key.into(),
            result: Receipt::Failed(reason),
        },
    };
    db.enqueue(&input)?;
    Ok(input.id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::{
        fixtures::{agree, plan, policy},
        Command as Input, Report,
    };
    #[test]
    fn immutable_pair_requires_real_conflict_and_scoped_combined_delta() {
        let repo = tempfile::tempdir().unwrap();
        let remote = repo.path().to_str().unwrap();
        let until = Instant::now() + Duration::from_secs(15);
        let run = |args: &[&str]| {
            String::from_utf8(git(repo.path(), args, 0, until).unwrap())
                .unwrap()
                .trim()
                .to_owned()
        };
        run(&["init", "--template=", "-b", "main"]);
        let commit = |file: &str, value: &str| {
            std::fs::write(repo.path().join(file), value).unwrap();
            run(&["add", file]);
            run(&[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "-m",
                value,
            ]);
            run(&["rev-parse", "HEAD"])
        };
        let start = commit("owned", "start");
        let base = commit("owned", "base");
        run(&["checkout", "--detach", &start]);
        let head = commit("owned", "head");
        let extra = commit("outside", "extra");
        let paths = BTreeSet::from(["owned".into()]);
        assert_eq!(prove(remote, &head, &base, &paths, until), Some(()));
        for (a, b) in [
            (&extra, &base),
            (&head, &start),
            (&head, &head),
            (&"a".repeat(40), &base),
        ] {
            assert_eq!(prove(remote, a, b, &paths, until), None);
        }
        assert!(prove(remote, &head, &base, &BTreeSet::new(), until).is_none());
        assert!(prove(remote, &head, &base, &paths, Instant::now()).is_none());
        assert!(!confirmed("invalid", &base, &paths));
    }

    #[test]
    fn sent_gate_only_once_and_replay() {
        let dir = tempfile::tempdir().unwrap();
        let mut p = policy();
        p.project = "brados-live".into();
        let mut db = Store::open(&dir.path().join("project"), p.clone()).unwrap();
        db.service_init("test").unwrap();
        assert!(refresh_gate(&mut db, &p, "unknown").is_err());
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs();
        db.apply(&Envelope {
            at: now,
            ..agree(1)
        })
        .unwrap();
        let mut plan = plan();
        plan.project = p.project.clone();
        let provider = |id, command| Envelope {
            actor: Actor::Provider,
            source: "provider".into(),
            command,
            at: now,
            ..agree(id)
        };
        for (run, report) in [(1, Report::Plan(plan)), (2, Report::Submitted)] {
            db.claim().unwrap().unwrap();
            db.apply(&provider(run as u32, Input::Observe { run, report }))
                .unwrap();
        }
        for (n, result) in [
            Receipt::Verified {
                candidate: Some("tip".into()),
            },
            Receipt::Published("tip".into()),
            Receipt::PullRequest("pr".into()),
        ]
        .into_iter()
        .enumerate()
        {
            let (key, _) = db.claim().unwrap().unwrap();
            db.apply(&provider(3 + n as u32, Input::Receipt { key, result }))
                .unwrap();
        }
        let state = db.snapshot().unwrap();
        let key = state.pending.keys().next().unwrap();
        assert!(refresh_using(&mut db, key, |_, _| panic!()).is_err());
        db.claim().unwrap().unwrap();
        for result in [None, Some(Receipt::Failed("other".into()))] {
            assert!(refresh_using(&mut db, key, |_, _| Ok(result)).is_err());
        }
        let observe = |_: &Snapshot, _: &Effect| {
            Ok(Some(Receipt::Failed(format!(
                "Conflict proposal v1\n{{\"tip\":\"{}\",\"base\":\"{}\",\"prior\":null}}",
                "a".repeat(40),
                "b".repeat(40)
            ))))
        };
        assert_eq!(
            refresh_using(&mut db, key, observe).unwrap(),
            format!("{key}/{}", state.version)
        );
        assert!(refresh_using(&mut db, key, observe).is_err());
        assert!(db.consume().unwrap());
        assert_eq!(db.snapshot().unwrap().version, state.version + 1);
        assert!(refresh_using(&mut db, key, observe).is_err());
        db.verify_replay().unwrap();
    }
}
