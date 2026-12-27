use super::*;
use crate::factory::{codex::Binding, vm::supervisor::candidate};

fn fixture(issue: u64) -> (Scenario, ScenarioReply) {
    let (source, reply) = proof::tests::scripted_phone_fixture(None);
    (
        Scenario {
            issue,
            selectors: vec!["HistoryTests/testOpensHistory".into()],
            swift: String::from_utf8(source).unwrap(),
        },
        ScenarioReply {
            issue,
            evidence: serde_json::from_slice(&reply).unwrap(),
        },
    )
}

#[test]
fn plan_rejects_malformed_scopes_and_keeps_independent_sources() {
    let (base, _) = fixture(44);
    let mut other = base.clone();
    other.issue = 55;
    other.swift.push_str("\n// second independent source");
    let original = BatchPlan {
        brados_core: false,
        scenarios: vec![base.clone(), other],
    };
    original.validate().unwrap();
    let mut body = Vec::new();
    pack(&mut body, &original, b"archive").unwrap();
    let (roundtrip, archive) = unpack(&body).unwrap();
    assert_eq!(roundtrip, original);
    assert_eq!(archive, b"archive");
    assert_eq!(roundtrip.digest(), original.digest());
    for bytes in [
        b"QA99".as_slice(),
        MAGIC,
        b"QAB1\0\0\0\0",
        b"QAB1\0\0\0\x01",
    ] {
        assert!(unpack(bytes).is_err());
    }
    assert!(unpack(&body[..body.len() - b"archive".len()]).is_err());
    assert!(pack(Vec::new(), &original, b"").is_err());

    for invalid in [
        Scenario {
            issue: 0,
            ..base.clone()
        },
        Scenario {
            swift: String::new(),
            ..base.clone()
        },
        Scenario {
            swift: "  ".into(),
            ..base.clone()
        },
        Scenario {
            swift: "\0garbage".into(),
            ..base.clone()
        },
        Scenario {
            selectors: vec!["HistoryTests/*".into()],
            ..base.clone()
        },
        Scenario {
            selectors: vec!["--bad/test".into()],
            ..base.clone()
        },
        Scenario {
            selectors: vec!["Checks/HistoryTests/testOpens".into()],
            ..base.clone()
        },
        Scenario {
            selectors: vec!["HistoryTests/testOpens".into(); 2],
            ..base.clone()
        },
        Scenario {
            swift: "// factory-vm: Fixture {invalid}".into(),
            ..base.clone()
        },
    ] {
        assert!(BatchPlan {
            scenarios: vec![invalid],
            ..original.clone()
        }
        .validate()
        .is_err());
    }
    for scenarios in [
        vec![],
        vec![base.clone(), base.clone()],
        vec![base; MAX_SCENARIOS + 1],
    ] {
        assert!(BatchPlan {
            scenarios,
            ..original.clone()
        }
        .validate()
        .is_err());
    }
}

#[test]
fn reply_cannot_skip_reorder_or_duplicate_journeys() {
    let (first, a) = fixture(44);
    let (second, b) = fixture(55);
    let plan = BatchPlan {
        brados_core: false,
        scenarios: vec![first, second],
    };
    let mut reply = BatchReply {
        scenarios: vec![a, b],
    };
    reply.validate(&plan).unwrap();
    reply.scenarios.swap(0, 1);
    assert!(reply.validate(&plan).is_err());
    reply.scenarios.swap(0, 1);
    reply.scenarios[1].issue = 44;
    assert!(reply.validate(&plan).is_err());
    reply.scenarios[1].issue = 55;
    assert!(reply
        .validate(&BatchPlan {
            brados_core: true,
            ..plan.clone()
        })
        .is_err());
    reply.scenarios[1].evidence.core = Some("bogus Core evidence".into());
    assert!(reply.validate(&plan).is_err());
    reply.scenarios.pop();
    assert!(reply.validate(&plan).is_err());
}

#[test]
fn candidate_batch_cannot_start_without_exact_warm_ownership() {
    let (first, first_reply) = fixture(44);
    let (second, second_reply) = fixture(55);
    let plan = BatchPlan {
        brados_core: false,
        scenarios: vec![first, second],
    };
    let guest = BatchReply {
        scenarios: vec![first_reply, second_reply],
    };
    let output = serde_json::to_vec(&guest).unwrap();
    let root = tempfile::tempdir_in(Path::new("/tmp").canonicalize().unwrap()).unwrap();
    let pool = root.path().join("pool");
    let supervisor = candidate::test_support::start(&pool, &output).unwrap();
    let mut body = tempfile::NamedTempFile::new_in(root.path()).unwrap();
    pack(&mut body, &plan, b"fixture archive").unwrap();

    let tree = "a".repeat(40);
    let (mut ordinary, socket) = Lease::reserve().unwrap();
    ordinary.lab(socket, "ordinary".into(), pool.clone());
    assert!(send_with_limit(ordinary.credential(), body.path(), &tree, MAX_BATCH_REPLY).is_err());
    assert!(!pool.join("operations").exists());
    drop(ordinary);

    for (run, digest) in [(11, None), (12, Some(plan.digest()))] {
        let enrollment =
            candidate::enroll_plan(&pool, run, &"b".repeat(40), &tree, digest).unwrap();
        let lease = candidate::reserve(&pool, &enrollment).unwrap();
        let binding = Binding::new(enrollment.id(), "thread".into(), "turn".into()).unwrap();
        candidate::bind(&pool, &enrollment, &binding).unwrap();
        candidate::status(&pool, &enrollment, &binding).unwrap();
        assert!(send_with_limit(lease.credential(), body.path(), &tree, MAX_BATCH_REPLY).is_err());
        assert!(!pool.join("operations").exists());
        assert!(!fs::read_to_string(
            candidate::receipt_path(&pool, enrollment.id()).join("latest")
        )
        .is_ok_and(|digest| digest.len() == 64));
        candidate::revoke(&pool, &enrollment).unwrap();
    }
    supervisor.stop().unwrap();
}
