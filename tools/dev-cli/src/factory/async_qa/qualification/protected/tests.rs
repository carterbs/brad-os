use super::*;
use crate::factory::async_qa::promote::fixture::LocalRemote;
use std::os::unix::fs::{symlink, PermissionsExt};

fn private() -> tempfile::TempDir {
    let root = Path::new("/tmp").canonicalize().unwrap();
    tempfile::Builder::new()
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir_in(root)
        .unwrap()
}

fn write(path: &Path, bytes: &[u8]) {
    use std::{io::Write, os::unix::fs::OpenOptionsExt};
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)
        .unwrap();
    file.write_all(bytes).unwrap();
}

#[test]
fn protected_operator_authorization_is_private_and_has_one_repository() {
    let root = private();
    let path = root.path().join("operator.json");
    assert!(Authorization::read(&path).is_err());
    let mut config = json!({
        "version": 1, "repository": BRADOS, "app_id": 123, "app_slug": "candidate-qa",
        "model": "gpt-5.4", "effort": "high", "maintenance": ["a".repeat(40)]
    });
    write(&path, &serde_json::to_vec(&config).unwrap());
    assert_eq!(Authorization::read(&path).unwrap().app_id, 123);
    for (key, bad) in [
        ("repository", json!("other/repo")),
        ("version", json!(0)),
        ("app_id", json!(0)),
        ("app_slug", json!("../../other")),
        ("model", json!("invalid model")),
        ("effort", json!("none")),
        ("maintenance", json!(["main"])),
    ] {
        let original = config[key].clone();
        config[key] = bad;
        write(&path, &serde_json::to_vec(&config).unwrap());
        assert!(Authorization::read(&path).is_err(), "{key}");
        config[key] = original;
    }
    write(&path, &serde_json::to_vec(&config).unwrap());
    let alias = root.path().join("alias");
    symlink(&path, &alias).unwrap();
    assert!(Authorization::read(&alias).is_err());
    fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(Authorization::read(&path).is_err());
    assert!(read_file(&path, 16, false).is_err());
}

#[test]
fn reviewed_single_and_warm_recipes_bind_candidate_and_actual_journeys() {
    let root = private();
    let id = "a".repeat(64);
    let manifest = root.path().join(format!("{id}.json"));
    let bytes = b"import XCTest";
    let digest = format!("{:x}", Sha256::digest(bytes));
    let mut config = json!({
        "candidate": id, "brados_core": true, "criteria": {"88":{"renders":["Scenario/test"]}},
        "journeys":{"mode":"single","swift_sha256":digest},
    });
    write(&manifest, &serde_json::to_vec(&config).unwrap());
    write(&root.path().join(format!("{id}.swift")), bytes);
    let reviewed = ReviewedJourney::read(root.path(), &id).unwrap();
    let recipe = reviewed.recipe(&id).unwrap();
    let runtime::RecipeJourneys::Warm(single) = recipe.journeys else {
        panic!("one production issue should also use the warm handoff");
    };
    assert_eq!(single.len(), 1);
    assert_eq!(single[0].issue, 88);
    assert!(single[0].selectors.is_empty());
    assert_eq!(single[0].swift, bytes);
    assert!(crate::factory::async_qa::worker::batch_plan(&single, true).is_ok());
    assert!(reviewed.recipe(&"b".repeat(64)).is_err());
    assert!(ReviewedJourney::read(root.path(), "../etc").is_err());

    config["journeys"] = json!({"mode":"warm","scenarios":[
        {"issue":88,"selectors":["Scenario/test"],"swift_sha256":digest},
        {"issue":91,"selectors":["Next/testOther"],"swift_sha256":digest},
    ]});
    write(&manifest, &serde_json::to_vec(&config).unwrap());
    let first = root.path().join(format!("{id}-88.swift"));
    let second = root.path().join(format!("{id}-91.swift"));
    write(&first, bytes);
    write(&second, bytes);
    let reviewed = ReviewedJourney::read(root.path(), &id).unwrap();
    let recipe = reviewed.recipe(&id).unwrap();
    let runtime::RecipeJourneys::Warm(scenarios) = recipe.journeys else {
        panic!("expected warm journeys");
    };
    assert_eq!(
        scenarios.iter().map(|s| s.issue).collect::<Vec<_>>(),
        [88, 91]
    );
    write(&second, b"changed");
    assert!(ReviewedJourney::read(root.path(), &id).is_err());
    config["journeys"]["scenarios"][1]["issue"] = json!(88);
    write(&manifest, &serde_json::to_vec(&config).unwrap());
    assert!(ReviewedJourney::read(root.path(), &id).is_err());
}

#[test]
fn authenticated_tips_pin_exact_local_git_objects_before_cycle() {
    let mut remote = LocalRemote::new();
    let main = remote.tip("main").unwrap().unwrap();
    let (integration, _) = remote.add_integration("fixture update");
    let repo = remote.path().to_owned();
    hydrate(&repo, &mut remote, |path, first, second| {
        assert_eq!(
            (path, first, second),
            (repo.as_path(), main.as_str(), integration.as_str())
        );
        Ok(())
    })
    .unwrap();
    assert!(hydrate(private().path(), &mut remote, |_, _, _| Ok(())).is_err());
    assert!(hydrate(&repo, &mut remote, |_, _, _| Err("paused fetch".into())).is_err());
}
