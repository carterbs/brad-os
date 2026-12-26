use super::*;

fn fixture(issue: u64, passes: bool) -> (Scenario, ScenarioReply) {
    let (swift, reply) =
        proof::tests::scripted_phone_fixture((!passes).then_some("c".repeat(64)).as_deref());
    (
        Scenario {
            issue,
            selectors: Vec::new(),
            swift: String::from_utf8(swift).unwrap(),
        },
        ScenarioReply {
            issue,
            evidence: serde_json::from_slice(&reply).unwrap(),
        },
    )
}

#[test]
fn successful_items_keep_their_own_receipt_when_a_peer_fails() {
    let root = tempfile::tempdir().unwrap();
    let dest = root.path().join("proof");
    let (first, good) = fixture(101, true);
    let (second, failed) = fixture(102, false);
    let plan = BatchPlan {
        brados_core: false,
        scenarios: vec![first, second],
    };
    let reply = BatchReply {
        scenarios: vec![good, failed],
    };
    let tree = "a".repeat(40);
    let archive = b"qualified synthetic fixture";
    assert!(save_batch(&dest, &plan, reply, &tree, archive, true).is_err());

    let trace: serde_json::Value =
        serde_json::from_reader(File::open(dest.join("batch.json")).unwrap()).unwrap();
    assert_eq!(trace["plan_sha256"], plan.digest());
    assert_eq!(trace["tree"], tree);
    assert_eq!(trace["scenarios"][0]["passed"], true);
    assert_eq!(trace["scenarios"][1]["passed"], false);
    for scenario in &plan.scenarios {
        let dir = dest.join(scenario.issue.to_string());
        let expected = format!(
            "{tree}\n{}\n{}\n",
            hex(scenario.swift.as_bytes()),
            hex(archive)
        );
        assert_eq!(
            fs::read_to_string(dir.join("source.txt")).unwrap(),
            expected
        );
        assert!(dir.join("screen-0.png").is_file());
    }
}

#[test]
fn changed_tree_diagnostics_cannot_create_verified_source_receipts() {
    let root = tempfile::tempdir().unwrap();
    let dest = root.path().join("proof");
    let (scenario, good) = fixture(101, true);
    let plan = BatchPlan {
        brados_core: false,
        scenarios: vec![scenario],
    };
    let reply = BatchReply {
        scenarios: vec![good],
    };
    assert!(save_batch(&dest, &plan, reply, &"b".repeat(40), b"archive", false).is_err());
    assert!(!dest.join("101/source.txt").exists());
    assert!(dest.join("101/unverified.txt").is_file());
    assert!(dest.join("101/screen-0.png").is_file());
}

#[test]
fn local_manifest_is_bounded_and_revalidated() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("batch.json");
    assert!(plan(&path).is_err());
    fs::write(&path, vec![b' '; MAX_PLAN + 1]).unwrap();
    assert!(plan(&path).is_err());
    fs::write(&path, b"{partial").unwrap();
    assert!(plan(&path).is_err());
    fs::write(&path, b"{\"scenarios\": []}").unwrap();
    assert!(plan(&path).is_err());
    let (scenario, _) = fixture(14, true);
    let original = BatchPlan {
        brados_core: false,
        scenarios: vec![scenario],
    };
    fs::write(&path, serde_json::to_vec(&original).unwrap()).unwrap();
    assert_eq!(plan(&path).unwrap(), original);
}

#[test]
fn warm_hosted_requires_its_own_success_and_same_device_bundle() {
    let swift = format!("{HOSTED}\nimport XCTest");
    let mut e = proof::tests::reply();
    let mut hosted = e["bundles"][0].clone();
    hosted["name"] = "hosted.xcresult".into();
    let passed = |e: &serde_json::Value| {
        proof::batch_passed(&swift, &serde_json::from_value(e.clone()).unwrap())
    };
    let prefix = "journey result Ok(())\n** TEST SUCCEEDED **\nBradOSTests hosted suite\n";
    e["log"] = format!("{prefix}** TEST EXECUTE SUCCEEDED **\n").into();
    assert!(!passed(&e));
    e["bundles"].as_array_mut().unwrap().push(hosted);
    assert!(passed(&e));
    e["log"] = format!("{prefix}** TEST EXECUTE FAILED **\n").into();
    assert!(!passed(&e));
    e["log"] = format!("{prefix}** TEST SUCCEEDED **\n").into();
    assert!(passed(&e));
    e["bundles"][1]["device"] = "other".into();
    assert!(!passed(&e));
    e["bundles"][1]["device"] = "phone".into();
    e["bundles"][1]["summary"]["failedTests"] = 1.into();
    assert!(!passed(&e));
}
