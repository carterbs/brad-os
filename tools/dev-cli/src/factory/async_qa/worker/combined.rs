//! Combined operator canary with the local dispatcher, Git, VM client and
//! broker. The App Server peer, CI decision and guest remain synthetic.
use super::*;
use crate::factory::{
    async_qa::{
        backlog::{Baseline, Candidate},
        evidence::{host, Evidence, Observation},
        journal, runtime, Coordinator,
    },
    codex::socket::{candidate_inventory, candidate_settings, Socket},
    fixtures, hash,
    promotion::MainQaClearance,
    vm::{proof::tests::scripted_phone_fixture, supervisor::candidate},
};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    io::{BufRead, BufReader, Write},
    net::{TcpListener, TcpStream},
    process::{Child, ChildStdin, ChildStdout, Stdio},
    time::Duration,
};
use tungstenite::{Message, WebSocket};

mod promotion;

const ISSUE: u64 = 701;
const CRITERION: &str = "opens history";
const THREAD: &str = "qa-thread";
const EXPLORE: &str = "qa-turn";
const REVIEW: &str = "receipt-turn";

#[test]
#[ignore = "requires a locally built factory-vm and disposable loopback sockets"]
fn candidate_operator_canary_runs_verified_script_and_adjudication() {
    let vm = std::env::var_os("FACTORY_CANDIDATE_VM_TEST_CLIENT").expect("path to factory-vm");
    for product_failure in [false, true] {
        exercise(Path::new(&vm), product_failure);
    }
}

fn exercise(vm: &Path, product_failure: bool) {
    let temp = tempfile::Builder::new()
        .prefix("qop-")
        .tempdir_in("/tmp")
        .unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repository = dir(&root, "repo");
    let deployment = dir(&root, "op");
    let jobs = dir(&root, "jobs");
    let private = dir(&deployment, "private");
    let state = dir(&private, "candidate-qa");
    let results = dir(&private, "candidate-evidence");
    let pool = dir(&private, "vm");
    let program = provision_client(&deployment, &pool, vm);
    let marker = hash(&(ISSUE, CRITERION));
    let (swift, response) = scripted_phone_fixture(product_failure.then_some(&marker));
    let response_body: Value = serde_json::from_slice(&response).unwrap();
    let expected_log = format!(
        "{:x}",
        Sha256::digest(response_body["log"].as_str().unwrap().as_bytes())
    );
    let broker = candidate::test_support::start(&pool, &response).unwrap();
    let mut policy = fixtures::policy();
    policy.project = "brados-live".into();
    let (commit, tree, key) = setup_candidate(&repository, &state, &policy);

    promotion::prepare(&private, &repository, &policy, &commit);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let endpoint = format!("ws://127.0.0.1:{}", listener.local_addr().unwrap().port());
    let peer = Peer {
        commit: commit.clone(),
        tree: tree.clone(),
        jobs: jobs.clone(),
        program,
        expected_log,
        product_failure,
    };
    let server = std::thread::spawn(move || peer.serve(listener));
    let mut socket = Socket::connect(&endpoint).unwrap();
    let recipe = runtime::Recipe {
        candidate_id: &key,
        swift: &swift,
        brados_core: false,
        criteria: BTreeMap::from([(
            ISSUE,
            BTreeMap::from([(CRITERION.into(), vec!["journey.log".into()])]),
        )]),
    };
    let collect = |batch: &Candidate, owner: &candidate::Enrollment| {
        assert_eq!(batch.head, commit);
        assert_eq!(owner.commit(), commit);
        assert_eq!(owner.tree(), tree);
        assert_eq!(owner.qa_run(), 1);
        let bound = candidate::binding_for_proof(&pool, owner).unwrap();
        assert!(candidate::status(&pool, owner, &bound).is_err());
        host::collect_at(&pool, batch, owner, repository.to_str().unwrap(), |head| {
            assert_eq!(head, commit);
            Ok(true)
        })
    };
    runtime::verify_at(
        &deployment,
        &repository,
        &jobs,
        &policy,
        recipe,
        "qa-model",
        "medium",
        &mut socket,
        collect,
    )
    .unwrap();
    server.join().unwrap();

    let record: Coordinator = journal::read(&state).unwrap().unwrap();
    assert_eq!(record.cleared(), !product_failure);
    assert_eq!(record.defects.awaiting_repair(), product_failure);
    assert_eq!(record.active_run, None);
    assert_eq!(record.candidate().unwrap().head, commit);
    let receipt = candidate::receipt_path(&pool, candidate::broker_id(1).unwrap());
    assert!(receipt.join("latest").is_file());
    assert_eq!(fs::read_dir(results).unwrap().count(), 1);
    assert_eq!(fs::read_dir(jobs).unwrap().count(), 0);
    broker.stop().unwrap();
    promotion::finish(&private, &record, &policy, product_failure);
}

fn dir(parent: &Path, name: &str) -> PathBuf {
    let path = parent.join(name);
    fs::DirBuilder::new().mode(0o700).create(&path).unwrap();
    path
}

fn provision_client(deployment: &Path, pool: &Path, vm: &Path) -> PathBuf {
    let bin = dir(deployment, "bin").join("factory-vm");
    fs::copy(vm, &bin).unwrap();
    fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
    fs::hard_link(&bin, dir(pool, "kit").join("factory-vm")).unwrap();
    let bridge = dir(&deployment.join("private"), "simulator");
    // Only this fixture substitutes for the pinned sandbox helper. The real
    // relay and QA client still run over the assigned private socket.
    let sandbox = bridge.join("codex-aarch64-apple-darwin");
    fs::write(
        &sandbox,
        b"#!/bin/sh\nset -eu\ntest \"$1\" = sandbox\ntest \"$4\" = --\nshift 4\nexec \"$@\"\n",
    )
    .unwrap();
    fs::set_permissions(&sandbox, fs::Permissions::from_mode(0o700)).unwrap();
    let mut pins = String::new();
    for file in [bin.clone(), sandbox].into_iter().chain((1..=5).map(|n| {
        let p = dir(&bridge, &format!("profile{n}")).join("config.toml");
        fs::write(&p, b"# synthetic local profile\n").unwrap();
        p
    })) {
        pins.push_str(&format!("{:x}\n", Sha256::digest(fs::read(file).unwrap())));
    }
    fs::write(bridge.join("qualified"), pins).unwrap();
    bin
}

fn setup_candidate(
    repository: &Path,
    state: &Path,
    policy: &crate::factory::Policy,
) -> (String, String, String) {
    use crate::factory::async_qa::tests::feature;
    git(repository, ["init", "--template="]).unwrap();
    for file in [
        "ios/BradOS/app.txt",
        "packages/functions/api.txt",
        "scripts/otel-collector/config.txt",
        "package.json",
        "package-lock.json",
        "tsconfig.json",
    ] {
        let path = repository.join(file);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, b"synthetic candidate\n").unwrap();
    }
    let base = commit(repository, "baseline");
    let base_tree = git(repository, ["rev-parse", "HEAD^{tree}"]).unwrap();
    let proof = "d".repeat(64);
    let mut qa = Coordinator::new(Baseline {
        head: base.clone(),
        main: base.clone(),
        tree: base_tree.clone(),
        evidence_digest: proof.clone(),
    })
    .unwrap();
    qa.enroll(
        policy,
        1,
        &MainQaClearance {
            repository: "carterbs/brad-os".into(),
            commit: base.clone(),
            candidate: base.clone(),
            tree: base_tree,
            evidence_digest: proof,
        },
    )
    .unwrap();
    fs::write(repository.join("ios/BradOS/app.txt"), b"history change\n").unwrap();
    let head = commit(repository, "bounded candidate");
    let tree = git(repository, ["rev-parse", "HEAD^{tree}"]).unwrap();
    let mut delta = feature(ISSUE);
    delta.first_parent = base;
    delta.oid = head.clone();
    delta.tree = tree.clone();
    let obligation = &mut delta.obligations[0];
    obligation.intent.criteria = BTreeSet::from([CRITERION.into()]);
    obligation.intent_digest = hash(&obligation.intent);
    obligation.implementation_head = head.clone();
    qa.enqueue(&[delta], ISSUE + 600).unwrap();
    let key = qa.candidate().unwrap().id();
    journal::transact(state, |_: Option<Coordinator>| Ok((qa, ()))).unwrap();
    (head, tree, key)
}

fn commit(repository: &Path, label: &str) -> String {
    git(repository, ["add", "."]).unwrap();
    git(
        repository,
        [
            "-c",
            "user.name=QA",
            "-c",
            "user.email=qa@example.invalid",
            "commit",
            "-m",
            label,
        ],
    )
    .unwrap();
    git(repository, ["rev-parse", "HEAD"]).unwrap()
}

struct Peer {
    commit: String,
    tree: String,
    jobs: PathBuf,
    program: PathBuf,
    expected_log: String,
    product_failure: bool,
}

impl Peer {
    fn serve(self, listener: TcpListener) {
        let (stream, _) = listener.accept().unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(60)))
            .unwrap();
        let mut wire = Wire(tungstenite::accept(stream).unwrap());
        let init = wire.take("initialize");
        let version = include_str!("../../codex/CODEX_VERSION").trim();
        wire.reply(
            &init,
            json!({"userAgent":format!("app/{version} candidate-fixture")}),
        );
        wire.take("initialized");

        let start = wire.take("thread/start");
        let params = &start["params"];
        let source = PathBuf::from(params["cwd"].as_str().unwrap());
        let scratch = source.parent().unwrap().join("scratch");
        assert!(source.starts_with(&self.jobs));
        assert_eq!(git(&source, ["rev-parse", "HEAD"]).unwrap(), self.commit);
        assert_eq!(
            git(&source, ["rev-parse", "HEAD^{tree}"]).unwrap(),
            self.tree
        );
        let mcp = &params["config"]["mcp_servers"]["simulator"];
        let endpoint = mcp["args"][1].as_str().unwrap();
        assert_eq!(mcp["required"], true);
        assert_eq!(mcp["command"], json!(self.program));
        assert!(!params.to_string().contains("BRAD_VM_LEASE"));
        let mut relay = ModelRelay::attach(&self.program, endpoint);
        assert_eq!(
            relay.call("tools/list", json!({}))["tools"]
                .as_array()
                .unwrap()
                .len(),
            11
        );
        wire.reply(&start, candidate_settings(&source, &scratch));
        wire.discover();

        let first = wire.take("turn/start");
        let launch_packet = packet(&first);
        assert_eq!(launch_packet["qa_run"], 1);
        assert_eq!(launch_packet["commit"], self.commit);
        assert_eq!(launch_packet["tree"], self.tree);
        let first_arm = first["params"]["clientUserMessageId"].as_str().unwrap();
        wire.reply(&first, json!({"turn":{"id":EXPLORE}}));
        let diagnostic = self.report(Observation::Inconclusive {
            reason: "Inspected the batch pending independently verified assertions".into(),
        });
        let exploratory = thread_reply(&source, [(EXPLORE, &diagnostic)]);
        for _ in 0..2 {
            let read = wire.take("thread/read");
            wire.reply(&read, exploratory.clone());
        }
        wire.discover();
        let status = wire.take("mcpServer/tool/call");
        assert_eq!(
            status["params"],
            json!({
                "threadId":THREAD,"server":"simulator","tool":"simulator_status","arguments":{}
            })
        );
        let status_reply = relay.call(
            "tools/call",
            json!({"name":"simulator_status","arguments":{}}),
        );
        assert_eq!(status_reply["content"][0]["text"], "idle");
        wire.reply(&status, status_reply);

        let read = wire.take("thread/read");
        wire.reply(&read, exploratory);
        let review = wire.take("turn/start");
        assert_ne!(review["params"]["clientUserMessageId"], first_arm);
        assert!(review["params"]["config"].is_null());
        let receipt = packet(&review)["criterion_receipts"][ISSUE.to_string()][CRITERION].clone();
        assert_eq!(receipt["artifacts"], json!([self.expected_log.clone()]));
        assert_eq!(receipt["supports_pass"], !self.product_failure);
        wire.reply(&review, json!({"turn":{"id":REVIEW}}));
        let artifacts = BTreeSet::from([self.expected_log.clone()]);
        let report = self.report(if self.product_failure {
            Observation::Failed {
                defect: crate::factory::async_qa::evidence::Defect {
                    summary: "History failed to open".into(),
                    expected: "The workout detail opens its history".into(),
                    observed: "The history screen was missing".into(),
                    reproduction: vec!["Select a completed workout and open History".into()],
                },
                artifacts,
            }
        } else {
            Observation::Passed {
                observation: "The workout history assertion passed".into(),
                artifacts,
            }
        });
        let read = wire.take("thread/read");
        wire.reply(
            &read,
            thread_reply(&source, [(EXPLORE, &diagnostic), (REVIEW, &report)]),
        );
    }

    fn report(&self, observation: Observation) -> Evidence {
        Evidence {
            commit: self.commit.clone(),
            tree: self.tree.clone(),
            qa_run: 1,
            observations: BTreeMap::from([(
                ISSUE,
                BTreeMap::from([(CRITERION.into(), observation)]),
            )]),
        }
    }
}

fn packet(turn: &Value) -> Value {
    serde_json::from_str(turn["params"]["input"][0]["text"].as_str().unwrap()).unwrap()
}

fn thread_reply<const N: usize>(source: &Path, turns: [(&str, &Evidence); N]) -> Value {
    json!({"thread":{
        "id":THREAD,"ephemeral":false,"cwd":source,"modelProvider":"openai",
        "model":"qa-model","reasoningEffort":"medium","status":{"type":"idle"},
        "turns":turns.into_iter().map(|(id, report)| {
            let mut items = Vec::new();
            if id == EXPLORE {
                items.extend([
                    json!({"type":"mcpToolCall","server":"simulator","tool":"simulator_start","arguments":{},"status":"completed",
                           "result":{"content":[{"type":"text","text":"starting"}]},"error":null}),
                    json!({"type":"mcpToolCall","server":"simulator","tool":"simulator_inspect","arguments":{},"status":"completed",
                           "result":{"content":[{"type":"text","text":"Diagnostic frame 0\n{}"},{"type":"image","mimeType":"image/png","data":"synthetic-marker"}]},"error":null}),
                ]);
            }
            items.push(json!({"type":"agentMessage","text":serde_json::to_string(report).unwrap()}));
            json!({"id":id,"status":"completed","items":items})
        }).collect::<Vec<_>>()
    }})
}

struct Wire(WebSocket<TcpStream>);

impl Wire {
    fn take(&mut self, method: &str) -> Value {
        let value: Value = serde_json::from_str(self.0.read().unwrap().to_text().unwrap()).unwrap();
        assert_eq!(value["method"], method);
        value
    }

    fn reply(&mut self, request: &Value, result: Value) {
        self.0
            .send(Message::text(
                json!({"id":request["id"],"result":result}).to_string(),
            ))
            .unwrap();
    }

    fn discover(&mut self) {
        let names = self.take("mcpServerStatus/list");
        assert_eq!(names["params"], json!({"threadId":THREAD,"limit":2}));
        self.reply(
            &names,
            json!({"data":[{"name":"simulator","toolsError":"closed","tools":{}}]}),
        );
        let tools = self.take("mcpServerStatus/list");
        assert_eq!(
            tools["params"],
            json!({"threadId":THREAD,"serverName":"simulator","limit":2})
        );
        self.reply(&tools, candidate_inventory());
    }
}

struct ModelRelay {
    process: Child,
    input: ChildStdin,
    output: BufReader<ChildStdout>,
    sequence: u64,
}

impl ModelRelay {
    fn attach(program: &Path, endpoint: &str) -> Self {
        let mut process = Command::new(program)
            .args(["--mcp-relay", endpoint])
            .env_clear()
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut relay = Self {
            input: process.stdin.take().unwrap(),
            output: BufReader::new(process.stdout.take().unwrap()),
            process,
            sequence: 0,
        };
        relay.call("initialize",json!({
            "protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"candidate-fixture","version":"1"}
        }));
        writeln!(
            relay.input,
            "{}",
            json!({"jsonrpc":"2.0","method":"notifications/initialized"})
        )
        .unwrap();
        relay
    }

    fn call(&mut self, method: &str, params: Value) -> Value {
        self.sequence += 1;
        writeln!(
            self.input,
            "{}",
            json!({"jsonrpc":"2.0","id":self.sequence,"method":method,"params":params})
        )
        .unwrap();
        self.input.flush().unwrap();
        let mut response = String::new();
        self.output.read_line(&mut response).unwrap();
        let value: Value = serde_json::from_str(&response).unwrap();
        assert_eq!(value["id"], self.sequence);
        assert!(value["error"].is_null());
        value["result"].clone()
    }
}

impl Drop for ModelRelay {
    fn drop(&mut self) {
        let _ = self.process.kill();
        let _ = self.process.wait();
    }
}
