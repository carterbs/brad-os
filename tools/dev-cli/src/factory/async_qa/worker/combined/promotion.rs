//! Fixture authority is confined to a disposable private bare repository.
use super::*;
use crate::factory::{async_qa::qualification, github::CHECKS, store::Store, Policy};

fn record(repo: &Path, name: &str, body: Value) {
    let path = repo.parent().unwrap().join("operator-observation");
    fs::write(&path, body.to_string()).unwrap();
    let oid = git(repo, ["hash-object", "-w", path.to_str().unwrap()]).unwrap();
    git(repo, ["update-ref", name, &oid]).unwrap();
}
fn green(repo: &Path, sha: &str) {
    record(
        repo,
        &format!("refs/factory/qualification/ci/{sha}"),
        json!({"commit":sha,"passed":CHECKS}),
    );
}
fn step(root: &Path, expected: &str) {
    let status = qualification::run(root, &[], ISSUE + 610).unwrap();
    assert_eq!(status["mode"], "qualification");
    assert_eq!(status["state"], expected);
}
pub(super) fn prepare(root: &Path, source: &Path, policy: &Policy, base: &str, head: &str) {
    let remote = dir(root, "remote.git");
    dir(root, "receipts");
    fs::write(
        root.join("policy.json"),
        serde_json::to_vec(policy).unwrap(),
    )
    .unwrap();
    drop(Store::open(&root.join("factory.db"), policy.clone()).unwrap());
    git(
        &remote,
        ["init", "--bare", "--template=", "--initial-branch=main"],
    )
    .unwrap();
    git(
        &remote,
        [
            "-c",
            "protocol.file.allow=always",
            "fetch",
            "--no-write-fetch-head",
            source.to_str().unwrap(),
            "HEAD:refs/heads/integration",
        ],
    )
    .unwrap();
    git(&remote, ["update-ref", "refs/heads/main", base]).unwrap();
    record(
        &remote,
        "refs/factory/qualification/policy",
        json!({"version":1,"required_reviews":1,"checks":CHECKS}),
    );
    step(root, "published");
    step(root, "opened");
    step(root, "checks");
    green(&remote, head);
    step(root, "verify");
}
pub(super) fn finish(root: &Path, qa: &Coordinator, policy: &Policy, failed: bool) {
    let repo = root.join("remote.git");
    let main = || git(&repo, ["rev-parse", "main"]).unwrap();
    let original = main();
    let receipts = root.join("receipts");
    let mut db = Store::open(&root.join("factory.db"), policy.clone()).unwrap();
    if failed {
        step(root, "repair");
        for _ in 0..2 {
            qa.submit_proposals(&mut db, &db_snapshot(root, policy))
                .unwrap();
        }
        assert_eq!(db.ingress_count().unwrap(), 1);
        assert!(db.consume().unwrap());
        step(root, "repair");
        let snapshot = db.snapshot().unwrap();
        assert_eq!(snapshot.proposals.len(), 1);
        assert!(snapshot.issues.is_empty());
        assert_eq!(main(), original);
        assert_eq!(fs::read_dir(receipts).unwrap().count(), 0);
        return;
    }
    step(root, "checks");
    assert_eq!(main(), original);
    let c = qa.candidate().unwrap();
    let name = format!("refs/factory/qualification/pulls/{}", c.id());
    let mut review: Value =
        serde_json::from_str(&git(&repo, ["cat-file", "blob", &name]).unwrap()).unwrap();
    review["approved"] = json!(true);
    record(&repo, &name, review);
    step(root, "merged");
    let promoted = main();
    assert_ne!(original, promoted);
    step(root, "checks");
    assert_eq!(fs::read_dir(&receipts).unwrap().count(), 0);
    green(&repo, &promoted);
    step(root, "promoted");
    let clearance: MainQaClearance =
        serde_json::from_slice(&fs::read(receipts.join(format!("{promoted}.json"))).unwrap())
            .unwrap();
    assert_eq!(clearance.tree, c.tree);
    assert_eq!(clearance.candidate, c.head);
    assert_eq!(clearance.commit, promoted);
    assert!(db.snapshot().unwrap().proposals.is_empty());
}
fn db_snapshot(root: &Path, policy: &Policy) -> crate::factory::Snapshot {
    Store::release_snapshot(&root.join("factory.db"), policy).unwrap()
}
