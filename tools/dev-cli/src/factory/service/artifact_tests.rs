use super::*;
use crate::factory::fixtures::{agree, policy};
use base64::{engine::general_purpose::STANDARD, Engine};
use sha2::{Digest, Sha256};
use std::fs;

fn setup(root: &Path, format: ArtifactFormat) -> Service {
    setup_contract(root, format, false)
}

fn setup_contract(root: &Path, format: ArtifactFormat, typed: bool) -> Service {
    let path = root.join("factory.db");
    drop(Store::open(&path, policy()).unwrap());
    let manifest = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml");
    let mut host = Service::open(
        &path,
        policy(),
        fixture_agents(&manifest),
        root,
        None,
        false,
    )
    .unwrap();
    let db = &mut host.db;
    let mut cmd = agree(1);
    cmd.at = now().unwrap();
    let mut plan = fixtures::plan();
    let Command::Agree {
        intent,
        digest,
        head,
        ..
    } = &mut cmd.command
    else {
        unreachable!()
    };
    intent.artifact = Some(format);
    *digest = hash(intent);
    plan.digest = digest.clone();
    assert!(plan.validate(&policy(), intent).is_err());
    plan.tasks[0].kind = Kind::Check;
    assert!(plan.validate(&policy(), intent).is_err());
    plan.tasks[0].paths.clear();
    *head = "a".repeat(40);
    if typed {
        plan.tasks[0].contract = Some(TaskContract {
            inputs: BTreeSet::new(),
            output: OutputKind::Artifact,
            delivery: Destination::Verified,
        });
    }
    db.apply(&cmd).unwrap();
    db.service_claim().unwrap().unwrap();
    db.apply(&Envelope {
        actor: Actor::Provider,
        id: "plan".into(),
        at: now().unwrap(),
        command: Command::Observe {
            run: 1,
            report: Report::Plan(plan),
        },
        ..agree(1)
    })
    .unwrap();
    let s = db.snapshot().unwrap();
    assert_eq!(s.issues[&1].tasks["a"].status, Status::Assigned(2));
    assert_eq!(
        s.issues[&1].tasks["a"]
            .spec
            .contract
            .as_ref()
            .unwrap()
            .output,
        OutputKind::Artifact
    );
    host
}
fn submit(host: &mut Service, bytes: &[u8], resume: bool) {
    let answer = json!({"outcome":"submitted","reason":"","head":host.db.snapshot().unwrap().issues[&1].head,"evidence":"checked phone and desktop","sha256":format!("{:x}",Sha256::digest(bytes))});
    let (socket, server) =
        codex::socket::tests::assignment_fixture(answer, resume, Some(bytes.to_vec()));
    host.socket = Some(socket);
    host.step().unwrap();
    if resume {
        host.step().unwrap();
    }
    server.join().unwrap();
    host.dispatch().unwrap();
    host.poll_github().unwrap();
    host.db.verify_replay().unwrap();
}
#[test]
fn artifact_output_uses_only_the_captured_digest_as_the_external_receipt() {
    let dir = tempfile::tempdir().unwrap();
    let mut host = setup_contract(dir.path(), ArtifactFormat::Html, true);
    let bytes = b"<!doctype html><h1>Private example</h1>";
    submit(&mut host, bytes, false);
    let s = host.db.snapshot().unwrap();
    assert_eq!(s.issues[&1].phase, Phase::Verified);
    let edge = ExternalInput {
        issue: 1,
        revision: 1,
        task: "a".into(),
        output: OutputKind::Artifact,
    };
    let receipt = s.delivered_input(2, &edge).unwrap();
    let display = serde_json::to_string(&receipt).unwrap();
    assert!(!display.contains("Private example") && !display.contains("checked phone"));
    assert_eq!(
        receipt.proof.unwrap().observations["inclusive"],
        format!("sha256:{:x}", Sha256::digest(bytes))
    );
    assert!(host.db.next_actions(&s).is_empty());
}
#[test]
fn artifact_delivery_and_continuation() {
    let dir = tempfile::tempdir().unwrap();
    let mut host = setup(dir.path(), ArtifactFormat::Html);
    assert!(host.db.artifacts(1).unwrap().is_empty());
    let s = host.db.snapshot().unwrap();
    let issue = &s.issues[&1];
    let missing = TaskProof::for_artifact(&issue.head, &issue.tasks["a"].spec, &"0".repeat(64));
    assert!(host
        .db
        .apply(&Envelope {
            actor: Actor::Provider,
            id: "no-file".into(),
            at: now().unwrap(),
            command: Command::Observe {
                run: 2,
                report: Report::Proven(missing)
            },
            ..agree(1)
        })
        .is_err());
    let html = format!("<!doctype html><h1>{}</h1>", "a".repeat(26000));
    submit(&mut host, html.as_bytes(), false);
    let state = host.db.snapshot().unwrap();
    assert_eq!(state.issues[&1].phase, Phase::Verified);
    assert!(state.pending.is_empty() && state.issues[&1].pr.is_none());
    let db = Store::open_existing(&dir.path().join("factory.db"), policy()).unwrap();
    assert_eq!(db.artifacts(1).unwrap().len(), 1);
    for (i, r, o) in [(2, 2, 0), (1, 1, 0), (1, 2, u64::MAX)] {
        assert!(db.artifact(i, r, o).is_err());
    }
    let mut data = vec![];
    loop {
        let chunk = db.artifact(1, 2, data.len() as u64).unwrap();
        data.extend(
            STANDARD
                .decode(chunk["data_base64"].as_str().unwrap())
                .unwrap(),
        );
        if chunk["next_offset"].is_null() {
            break;
        }
        assert_eq!(chunk["next_offset"], data.len());
    }
    assert_eq!(data, html.as_bytes());
    let request = Envelope {
        expected: Some(state.version),
        at: state.now,
        id: "continue".into(),
        command: Command::ContinueArtifact {
            issue: 1,
            run: 2,
            reason: "Bigger headings".into(),
        },
        ..agree(1)
    };
    assert!(decide(
        &state,
        &Envelope {
            actor: Actor::Provider,
            ..request.clone()
        },
        &policy()
    )
    .is_err());
    host.db.apply(&request).unwrap();
    host.db.apply(&request).unwrap();
    assert!(db.artifact(1, 2, 0).is_err());
    submit(&mut host, b"<html><h1>Updated</h1></html>", true);
    assert!(db.artifact(1, 2, 0).is_err());
    assert_eq!(db.artifact(1, 3, 0).unwrap()["run"], 3);
    let path = dir.path().join(".cache/factory-artifacts/run-3.html");
    fs::write(&path, b"<html>modified").unwrap();
    assert!(db.artifact(1, 3, 0).is_err());
    fs::remove_file(&path).unwrap();
    std::os::unix::fs::symlink(dir.path().join("factory.db"), &path).unwrap();
    assert!(db.artifact(1, 3, 0).is_err());
}
#[test]
fn pdf_and_invalid_format() {
    for (data, ok) in [("%PDF-1.4\n%%EOF", true), ("<html>", false)] {
        let dir = tempfile::tempdir().unwrap();
        let mut host = setup(dir.path(), ArtifactFormat::Pdf);
        submit(&mut host, data.as_bytes(), false);
        assert_eq!(host.db.artifact(1, 2, 0).is_ok(), ok);
        if !ok {
            assert!(matches!(
                host.db.snapshot().unwrap().issues[&1].tasks["a"].status,
                Status::Blocked(_)
            ));
        }
    }
}

#[test]
#[ignore = "requires built FACTORY_MCP_BIN, no inference or remote services"]
fn artifact_stdio_roundtrip() {
    use std::io::Write;
    use std::process::{Command as Process, Stdio};
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let mut host = setup(root, ArtifactFormat::Html);
    let html = format!(
        "<!doctype html><title>Plan</title><p>{}</p>",
        "z".repeat(25000)
    );
    submit(&mut host, html.as_bytes(), false);
    fs::write(root.join("policy"), serde_json::to_vec(&policy()).unwrap()).unwrap();
    fs::write(
        root.join("decisions"),
        br#"{"project":"demo","decisions":[]}"#,
    )
    .unwrap();
    let version = host.db.snapshot().unwrap().version;
    let mut child = Process::new(std::env::var("FACTORY_MCP_BIN").unwrap())
        .current_dir(root)
        .args(["factory.db", "policy", "--dot", "decisions"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut stdin = child.stdin.take().unwrap();
    writeln!(stdin,"{}",json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"fixture","version":"1"}}})).unwrap();
    writeln!(
        stdin,
        "{}",
        json!({"jsonrpc":"2.0","method":"notifications/initialized"})
    )
    .unwrap();
    for (id, name, args) in [
        (2, "live_get_issue", json!({"issue":1})),
        (3, "live_get_artifact", json!({"issue":1,"run":2})),
        (
            4,
            "live_get_artifact",
            json!({"issue":1,"run":2,"offset":24576}),
        ),
        (
            5,
            "live_continue_artifact",
            json!({"issue":1,"run":2,"reason":"Bigger headings","request_id":"again","expected_version":version}),
        ),
    ] {
        writeln!(stdin,"{}",json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":name,"arguments":args}})).unwrap();
    }
    drop(stdin);
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success());
    let replies: Vec<Value> = std::str::from_utf8(&output.stdout)
        .unwrap()
        .lines()
        .skip(1)
        .map(|l| {
            let frame: Value = serde_json::from_str(l).unwrap();
            assert_eq!(frame["result"]["isError"], false, "{frame}");
            serde_json::from_str(frame["result"]["content"][0]["text"].as_str().unwrap()).unwrap()
        })
        .collect();
    let meta = &replies[0]["artifacts"][0];
    assert_eq!(meta["run"], 2);
    assert_eq!(meta["bytes"], html.len());
    assert_eq!(replies[1]["next_offset"], 24576);
    assert!(replies[2]["next_offset"].is_null());
    let bytes: Vec<u8> = replies[1..3]
        .iter()
        .flat_map(|chunk| {
            STANDARD
                .decode(chunk["data_base64"].as_str().unwrap())
                .unwrap()
        })
        .collect();
    assert_eq!(bytes, html.as_bytes());
    assert_eq!(format!("{:x}", Sha256::digest(&bytes)), meta["sha256"]);
    assert_eq!(replies[3]["status"], "queued");
    host.drain().unwrap();
    assert_eq!(host.db.snapshot().unwrap().claims().len(), 1);
    assert!(host.db.artifact(1, 2, 0).is_err());
    submit(&mut host, b"<html><h1>New</h1></html>", true);
    assert_eq!(host.db.artifact(1, 3, 0).unwrap()["run"], 3);
}
