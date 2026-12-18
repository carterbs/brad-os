//! Run two real local jobs through the durable scheduler. Only the planner,
//! assignment identities and approval are synthetic. Never dispatch user input.
use dev_cli::factory::{runtime::*, store::Store, *};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeSet,
    env,
    error::Error,
    fs, io,
    process::{Child, Command as Process},
};
use tempfile::TempDir;

type Result<T> = std::result::Result<T, Box<dyn Error>>;

const SOURCE: &str = r#"
#[test]
fn boundary() {
    let next = u32::MAX.checked_add(1);
    assert_eq!(next, None);
    std::fs::write("result", format!("{next:?}")).unwrap();
}
"#;

fn plan(a: &Assignment<'_>, project: &str) -> Plan {
    let compile = Spec {
        key: "compile".into(),
        kind: Kind::Check,
        objective: "Compile the pinned fixture".into(),
        evidence: "Executable test harness".into(),
        model: Model::Luna,
        rationale: "Fixed local verification job".into(),
        ..a.spec.clone()
    };
    let test = Spec {
        key: "test".into(),
        objective: "Exercise checked arithmetic".into(),
        evidence: "Passing test and result file".into(),
        deps: BTreeSet::from([compile.key.clone()]),
        criteria: a.intent.criteria.clone(),
        ..compile.clone()
    };
    Plan {
        project: project.into(),
        digest: hash(a.intent),
        tasks: vec![compile, test],
    }
}

struct Local {
    policy: Policy,
    build: TempDir,
    test: TempDir,
    compiler: Option<(String, Child)>,
    verified: Option<(u64, Vec<u8>)>,
}

impl Local {
    fn start(&mut self, a: &Assignment<'_>) -> io::Result<Report> {
        assert_eq!(a.head, hash(&SOURCE));
        match a.spec.key.as_str() {
            "plan" => Ok(Report::Plan(plan(a, &self.policy.project))),
            "compile" => {
                assert!(self.compiler.is_none() && a.prerequisites.is_empty());
                fs::write(self.build.path().join("fixture.rs"), SOURCE)?;
                let child = Process::new("rustc")
                    .args(["--edition=2021", "--test", "fixture.rs", "-o", "suite"])
                    .current_dir(self.build.path())
                    .spawn()?;
                self.compiler = Some((a.operation.into(), child));
                Ok(Report::Started {
                    session: a.operation.into(),
                    model: a.spec.model,
                })
            }
            "test" => {
                let (run, digest) = self.verified.as_ref().expect("unchecked build");
                assert_eq!(&a.prerequisites["compile"], run);
                let suite = self.test.path().join("suite");
                fs::copy(self.build.path().join("suite"), &suite)?;
                assert_eq!(Sha256::digest(fs::read(&suite)?).as_slice(), digest);
                let mut child = Process::new(suite)
                    .args(["--exact", "boundary"])
                    .current_dir(self.test.path())
                    .spawn()?;
                Ok(wait(&mut child))
            }
            _ => panic!("unexpected job"),
        }
    }
}

fn wait(child: &mut Child) -> Report {
    match child.wait() {
        Ok(status) if status.success() => Report::Submitted,
        Ok(status) => Report::Blocked(format!("subprocess exited with {status}")),
        Err(_) => Report::Unknown,
    }
}

impl AgentRuntime for Local {
    fn capabilities(&self, runner: &str) -> Option<Capabilities> {
        let local = self.policy.runners.get(runner)?;
        Some(Capabilities {
            runner: runner.into(),
            version: "local-smoke-1".into(),
            models: local.models.clone(),
            efforts: local.efforts.clone(),
            isolated: true,
            pin_revision: true,
            resume: false,
            cancel: false,
            lookup: true,
            replay: false,
            usage: false,
        })
    }

    fn launch(&mut self, a: Assignment<'_>) -> Report {
        println!("Launching {} as {}", a.spec.key, a.operation);
        self.start(&a)
            .unwrap_or_else(|e| Report::Blocked(e.to_string()))
    }

    fn observe(&mut self, target: Target<'_>) -> Report {
        let Some((operation, child)) = &mut self.compiler else {
            return Report::Unknown;
        };
        if operation != target.operation {
            return Report::Unknown;
        }
        println!("Reconciling {operation}");
        wait(child)
    }

    fn cancel(&mut self, _: &str, _: Target<'_>) {
        unreachable!("cancellation unsupported")
    }
}

fn check(db: &mut Store, local: &mut Local, task: &str, at: u64) -> Result<Snapshot> {
    let before = db.snapshot()?;
    let Status::Checking(run) = before.issues[&1].tasks[task].status else {
        return Err(format!("{task} failed: {:?}", before.issues[&1].tasks[task].status).into());
    };
    assert!(before.runs[&run].stopped.is_some() && before.claims().is_empty());
    let (key, effect) = db.claim()?.ok_or("missing check")?;
    assert_eq!(
        effect,
        Effect::Check {
            run,
            parent: hash(&SOURCE)
        }
    );
    let artifact = if task == "compile" {
        assert_eq!(before.issues[&1].tasks["test"].status, Status::Waiting);
        let suite = local.build.path().join("suite");
        let list = Process::new(&suite)
            .arg("--list")
            .current_dir(local.build.path())
            .output()?;
        assert!(list.status.success() && list.stdout.starts_with(b"boundary: test"));
        let bytes = fs::read(suite)?;
        local.verified = Some((run, Sha256::digest(&bytes).to_vec()));
        bytes
    } else {
        let bytes = fs::read(local.test.path().join("result"))?;
        assert_eq!(bytes, b"None");
        bytes
    };
    let id = format!("{task}/{:x}", Sha256::digest(artifact));
    println!("Verified {id}");
    Ok(db
        .apply(&Envelope {
            source: "smoke".into(),
            id,
            actor: Actor::Provider,
            expected: Some(before.version),
            schema: 1,
            at,
            command: Command::Receipt {
                key,
                result: Receipt::Verified { candidate: None },
            },
        })?
        .state)
}

fn main() -> Result<()> {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let [path] = args.as_slice() else {
        return Err("usage: factory_smoke NEW_DB".into());
    };
    let path = std::path::absolute(path)?;
    fs::File::create_new(&path)?;
    let mut local = Local {
        policy: serde_json::from_str(include_str!("../factory-policy.example.json"))?,
        build: tempfile::tempdir()?,
        test: tempfile::tempdir()?,
        compiler: None,
        verified: None,
    };
    let mut db = Store::open(&path, local.policy.clone())?;
    let intent = Intent {
        outcome: "Verify a checked addition boundary".into(),
        constraints: "Local fixture only".into(),
        criteria: BTreeSet::from(["Overflow yields None".into()]),
    };
    db.apply(&Envelope {
        source: "smoke".into(),
        id: "start".into(),
        actor: Actor::Dot,
        expected: Some(0),
        at: 1,
        schema: 1,
        command: Command::Agree {
            issue: 1,
            digest: hash(&intent),
            intent,
            decision: "synthetic".into(),
            priority: 1,
            head: hash(&SOURCE),
            proposal: None,
        },
    })?;
    let planned = drive_one(&mut db, &mut local, 2)?
        .ok_or("missing plan")?
        .state;
    assert_eq!(planned.issues[&1].tasks["test"].status, Status::Waiting);
    let running = drive_one(&mut db, &mut local, 3)?
        .ok_or("missing compiler")?
        .state;
    if let Status::Blocked(reason) = &running.issues[&1].tasks["compile"].status {
        return Err(format!("cannot launch rustc: {reason}").into());
    }
    assert_eq!(running.claims().len(), 1);
    drop(db);

    let mut db = Store::open_existing(&path, local.policy.clone())?;
    let recovered = recover(&mut db, 4)?.state;
    assert_eq!(running.claims(), recovered.claims());
    assert_eq!(recovered.recovering.len(), 1);
    drive_one(&mut db, &mut local, 5)?.ok_or("missing observation")?;
    let compiled = check(&mut db, &mut local, "compile", 6)?;
    assert!(matches!(
        compiled.issues[&1].tasks["test"].status,
        Status::Assigned(_)
    ));
    drive_one(&mut db, &mut local, 7)?.ok_or("missing test")?;
    let done = check(&mut db, &mut local, "test", 8)?;
    assert_eq!(done.runs.len(), 3);
    assert_eq!(done.issues[&1].phase, Phase::Candidate);
    assert!(done.issues[&1]
        .tasks
        .values()
        .all(|t| matches!(t.status, Status::Satisfied(_))));
    assert!(matches!(
        done.pending.values().next(),
        Some(Effect::Pr { issue: 1, .. })
    ));
    db.verify_replay()?;
    println!("Replay verified. Both jobs satisfied. PR pending locally.");
    Ok(())
}
