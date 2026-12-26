use super::*;
use crate::factory::async_qa::worker::tests::{batch, private_jobs, source};
use std::os::unix::fs::{symlink, PermissionsExt};

const JOURNEY: &[u8] = b"// trusted QA fixture\n";

#[test]
fn host_runs_the_pinned_journey_with_only_the_disposable_credential() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let (work, evidence, deployment) = paths(&root);
    let executable = fake_client(
        &deployment,
        r#"
test "$BRAD_VM_LEASE" = '1111.mock' || exit 2
test -z "$GH_CONFIG_DIR" || exit 3
test "$3" = '--brados-core' || exit 4
test "$(cat "$1")" = '// trusted QA fixture' || exit 5
mkdir "$2"
head_tree=$(git rev-parse 'HEAD^{tree}')
swift=$(shasum -a 256 "$1" | cut -d' ' -f1)
printf '%s\n%s\n%s\n' "$head_tree" "$swift" 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' > "$2/source.txt"
printf 'Executed journey\n'
"#,
    );
    let run = work
        .script(
            &evidence,
            &executable,
            JOURNEY,
            "1111.mock",
            99,
            true,
            || Ok(()),
        )
        .unwrap();
    assert_eq!(run.qa_run(), 55);
    assert_eq!(run.broker_run(), 99);
    assert!(run.succeeded());
    assert_eq!(run.commit(), work.batch.commit);
    assert_eq!(run.tree(), work.batch.tree);
    assert!(run.directory().join("source.txt").is_file());
    assert!(fs::read_to_string(run.transcript())
        .unwrap()
        .contains("Executed journey"));
    assert_eq!(
        fs::read_dir(evidence).unwrap().count(),
        1,
        "keep only the result directory"
    );
}

#[test]
fn rejects_source_mutation_and_malformed_success() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let (work, evidence, deployment) = paths(&root);
    let executable = fake_client(&deployment, "exit 0");
    assert!(work
        .script(
            &evidence,
            &executable,
            JOURNEY,
            "1111.mock",
            99,
            false,
            || Ok(())
        )
        .is_err());
    assert!(work
        .script(
            &work.scratch,
            &executable,
            JOURNEY,
            "1111.mock",
            99,
            false,
            || Ok(())
        )
        .is_err());
    assert!(work
        .script(&evidence, &executable, b"", "1111.mock", 99, false, || Ok(
            ()
        ))
        .is_err());
    let executable = fake_client(&deployment, "printf 'dirty\n' > app.txt");
    assert!(work
        .script(
            &evidence,
            &executable,
            JOURNEY,
            "1111.mock",
            99,
            false,
            || Ok(())
        )
        .is_err());
    assert!(work.verify().is_err());
    assert_eq!(fs::read_dir(evidence).unwrap().count(), 0);
}

#[test]
fn preserves_failed_run_log_and_fences_changed_ownership() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let (work, evidence, deployment) = paths(&root);
    let executable = fake_client(&deployment, "printf 'test failed\n'; exit 1");
    let job = work
        .script(
            &evidence,
            &executable,
            JOURNEY,
            "1111.mock",
            99,
            false,
            || Ok(()),
        )
        .unwrap();
    assert!(!job.succeeded());
    assert_eq!(
        fs::read_to_string(job.transcript()).unwrap(),
        "test failed\n"
    );
    let refuse = || Err("lease revoked".into());
    assert!(work
        .script(
            &evidence,
            &executable,
            JOURNEY,
            "1111.mock",
            99,
            false,
            refuse
        )
        .is_err());
    assert_eq!(fs::read_dir(&evidence).unwrap().count(), 1);
    let checks = std::cell::Cell::new(0);
    assert!(work
        .script(
            &evidence,
            &executable,
            JOURNEY,
            "1111.mock",
            99,
            false,
            || {
                checks.set(checks.get() + 1);
                if checks.get() == 2 {
                    refuse()
                } else {
                    Ok(())
                }
            }
        )
        .is_err());
    assert_eq!(checks.get(), 2);
    assert_eq!(fs::read_dir(evidence).unwrap().count(), 1);
    let suspected_replacement = deployment.join("link");
    symlink(&deployment, &suspected_replacement).unwrap();
    assert!(runtime(&suspected_replacement).is_err());
}

fn fake_client(root: &Path, program: &str) -> PathBuf {
    let path = root.join("bin/factory-vm");
    fs::write(&path, format!("#!/bin/sh\n{program}\n")).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
    runtime(root).unwrap()
}

fn paths(root: &Path) -> (Prepared, PathBuf, PathBuf) {
    let repo = root.join("repo");
    fs::create_dir(&repo).unwrap();
    let (head, tree) = source(&repo);
    let jobs = private_jobs(root);
    let deployment = root.join("deployment");
    fs::create_dir_all(deployment.join("bin")).unwrap();
    let evidence = root.join("evidence");
    fs::DirBuilder::new().mode(0o700).create(&evidence).unwrap();
    (
        prepare_batch(batch(head, tree), &repo, &jobs).unwrap(),
        evidence,
        deployment,
    )
}
