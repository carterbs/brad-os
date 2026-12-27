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
    time::{Duration, Instant},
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
    for (features, product_failure) in [(1, false), (1, true), (5, false), (3, true)] {
        exercise(Path::new(&vm), features, product_failure);
    }
}

fn exercise(vm: &Path, features: usize, product_failure: bool) {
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
    let scenarios = scenarios(features, product_failure);
    let expected_logs = scenarios
        .iter()
        .map(|(issue, _, reply)| {
            (
                *issue,
                format!(
                    "{:x}",
                    Sha256::digest(reply["log"].as_str().unwrap().as_bytes())
                ),
            )
        })
        .collect();
    let response = if features == 1 {
        scenarios[0].2.clone()
    } else {
        json!({"scenarios": scenarios.iter().map(|(issue,_,reply)| {
            json!({"issue":issue,"evidence":reply})
        }).collect::<Vec<_>>()})
    };
    let broker =
        candidate::test_support::start(&pool, &serde_json::to_vec(&response).unwrap()).unwrap();
    let mut policy = fixtures::policy();
    policy.project = "brados-live".into();
    let (baseline, commit, tree, key) = setup_candidate(&repository, &state, &policy, features);

    promotion::prepare(&private, &repository, &policy, &baseline, &commit);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let endpoint = format!("ws://127.0.0.1:{}", listener.local_addr().unwrap().port());
    let peer = Peer {
        commit: commit.clone(),
        tree: tree.clone(),
        jobs: jobs.clone(),
        program,
        expected_logs,
        product_failure,
    };
    let server = std::thread::spawn(move || peer.serve(listener));
    let mut socket = Socket::connect(&endpoint).unwrap();
    let recipe = runtime::Recipe {
        candidate_id: &key,
        journeys: if features == 1 {
            runtime::RecipeJourneys::Single(&scenarios[0].1)
        } else {
            runtime::RecipeJourneys::Warm(
                scenarios
                    .iter()
                    .map(|(issue, swift, _)| runtime::ReviewedScenario {
                        issue: *issue,
                        swift,
                        selectors: vec!["HistoryTests/testOpensHistory".into()],
                    })
                    .collect(),
            )
        },
        brados_core: false,
        criteria: scenarios
            .iter()
            .map(|(issue, _, _)| {
                (
                    *issue,
                    BTreeMap::from([(CRITERION.into(), vec!["journey.log".into()])]),
                )
            })
            .collect(),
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
    assert_eq!(fs::read_dir(&results).unwrap().count(), 1);
    assert_eq!(fs::read_dir(jobs).unwrap().count(), 0);
    let operations = fs::read_to_string(pool.join("operations")).unwrap();
    assert_eq!(
        operations
            .lines()
            .filter(|line| line.starts_with("clone "))
            .count(),
        1
    );
    if features > 1 {
        let output = fs::read_dir(&results)
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path()
            .join("proof");
        for (issue, _, _) in &scenarios {
            assert!(output.join(issue.to_string()).join("source.txt").is_file());
        }
        let report = &record.reports[&1].1;
        assert!(matches!(
            report.observations[&(ISSUE + 1)][CRITERION],
            Observation::Passed { .. }
        ));
    }
    broker.stop().unwrap();
    promotion::finish(&private, &record, &policy, product_failure);
}

fn scenarios(features: usize, product_failure: bool) -> Vec<(u64, Vec<u8>, Value)> {
    (0..features)
        .map(|index| {
            let issue = ISSUE + index as u64;
            let marker = hash(&(issue, CRITERION));
            let (swift, reply) =
                scripted_phone_fixture((product_failure && index == 0).then_some(&marker));
            let mut reply: Value = serde_json::from_slice(&reply).unwrap();
            reply["log"] = json!(format!(
                "{}\nfixture scenario {issue}\n",
                reply["log"].as_str().unwrap()
            ));
            (issue, swift, reply)
        })
        .collect()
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
    features: usize,
) -> (String, String, String, String) {
    use crate::factory::async_qa::tests::feature;
    git(repository, ["init", "--template="]).unwrap();
    for file in [
        "ios/BradOS/app.txt",
        "packages/functions/api.txt",
        "scripts/otel-collector/config.txt",
        ".nvmrc",
        "scripts/check-node-version.js",
        "scripts/factory-worker-test",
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
    let mut previous = base.clone();
    let mut commits = Vec::new();
    for index in 0..features {
        let issue = ISSUE + index as u64;
        fs::write(
            repository.join("ios/BradOS/app.txt"),
            format!("history change {issue}\n"),
        )
        .unwrap();
        let head = commit(repository, &format!("bounded candidate {issue}"));
        let tree = git(repository, ["rev-parse", "HEAD^{tree}"]).unwrap();
        let mut delta = feature(issue);
        delta.first_parent = previous;
        delta.oid = head.clone();
        delta.tree = tree;
        let obligation = &mut delta.obligations[0];
        obligation.intent.criteria = BTreeSet::from([CRITERION.into()]);
        obligation.intent_digest = hash(&obligation.intent);
        obligation.implementation_head = head.clone();
        previous = head;
        commits.push(delta);
    }
    qa.enqueue(&commits, ISSUE + 600).unwrap();
    let candidate = qa.candidate().unwrap();
    let (head, tree, key) = (
        candidate.head.clone(),
        candidate.tree.clone(),
        candidate.id(),
    );
    journal::transact(state, |_: Option<Coordinator>| Ok((qa, ()))).unwrap();
    (base, head, tree, key)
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
    expected_logs: BTreeMap<u64, String>,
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
        let diagnostic = self.report(|_, _| Observation::Inconclusive {
            reason: "Inspected the batch pending independently verified assertions".into(),
        });
        let exploration = if self.expected_logs.len() > 1 {
            relay.explore(self.expected_logs.len())
        } else {
            synthetic_exploration()
        };
        let exploratory = thread_reply(&source, [(EXPLORE, &diagnostic)], &exploration);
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
        for (&issue, digest) in &self.expected_logs {
            let receipt =
                packet(&review)["criterion_receipts"][issue.to_string()][CRITERION].clone();
            assert_eq!(receipt["artifacts"], json!([digest]));
            assert_eq!(
                receipt["supports_pass"],
                !self.product_failure || issue != ISSUE
            );
        }
        wire.reply(&review, json!({"turn":{"id":REVIEW}}));
        let report = self.report(|issue, digest| {
            let artifacts = BTreeSet::from([digest.to_owned()]);
            if self.product_failure && issue == ISSUE {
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
            }
        });
        let read = wire.take("thread/read");
        wire.reply(
            &read,
            thread_reply(
                &source,
                [(EXPLORE, &diagnostic), (REVIEW, &report)],
                &exploration,
            ),
        );
    }

    fn report(&self, observation: impl Fn(u64, &str) -> Observation) -> Evidence {
        Evidence {
            commit: self.commit.clone(),
            tree: self.tree.clone(),
            qa_run: 1,
            observations: self
                .expected_logs
                .iter()
                .map(|(&issue, digest)| {
                    (
                        issue,
                        BTreeMap::from([(CRITERION.into(), observation(issue, digest))]),
                    )
                })
                .collect(),
        }
    }
}

fn packet(turn: &Value) -> Value {
    serde_json::from_str(turn["params"]["input"][0]["text"].as_str().unwrap()).unwrap()
}

fn thread_reply<const N: usize>(
    source: &Path,
    turns: [(&str, &Evidence); N],
    exploration: &[Value],
) -> Value {
    json!({"thread":{
        "id":THREAD,"ephemeral":false,"cwd":source,"modelProvider":"openai",
        "model":"qa-model","reasoningEffort":"medium","status":{"type":"idle"},
        "turns":turns.into_iter().map(|(id, report)| {
            let mut items = Vec::new();
            if id == EXPLORE {
                items.extend_from_slice(exploration);
            }
            items.push(json!({"type":"agentMessage","text":serde_json::to_string(report).unwrap()}));
            json!({"id":id,"status":"completed","items":items})
        }).collect::<Vec<_>>()
    }})
}

fn model_item(tool: &str, result: Value) -> Value {
    json!({
        "type":"mcpToolCall", "server":"simulator", "tool":tool, "arguments":{},
        "status":"completed", "result":result, "error":null
    })
}

fn synthetic_exploration() -> Vec<Value> {
    vec![
        model_item(
            "simulator_start",
            json!({"content":[{"type":"text","text":"starting"}]}),
        ),
        model_item(
            "simulator_inspect",
            json!({"content":[
                {"type":"text","text":"Diagnostic frame 0\n{}"},
                {"type":"image","mimeType":"image/png","data":"synthetic-marker"}
            ]}),
        ),
        model_item(
            "simulator_stop",
            json!({"content":[{"type":"text","text":"closed"}]}),
        ),
    ]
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

    fn explore(&mut self, count: usize) -> Vec<Value> {
        let start = self.tool("simulator_start");
        assert_eq!(start["content"][0]["text"], "starting");
        let mut items = vec![model_item("simulator_start", start)];
        let until = Instant::now() + Duration::from_secs(12);
        let frame = loop {
            let frame = self.tool("simulator_inspect");
            if frame["content"][1]["type"] == "image" {
                break frame;
            }
            assert!(
                Instant::now() < until,
                "candidate fixture produced no frame"
            );
            std::thread::sleep(Duration::from_millis(120));
        };
        items.push(model_item("simulator_inspect", frame));
        for _ in 1..count {
            let reset = self.tool("simulator_reset");
            assert_eq!(reset["content"][1]["type"], "image");
            assert_eq!(reset["isError"], false);
            items.push(model_item("simulator_reset", reset));
        }
        let stop = self.tool("simulator_stop");
        assert_eq!(stop["content"][0]["text"], "closed");
        items.push(model_item("simulator_stop", stop));
        items
    }

    fn tool(&mut self, name: &str) -> Value {
        self.call("tools/call", json!({"name":name,"arguments":{}}))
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
