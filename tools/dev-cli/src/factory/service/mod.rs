//! Single local writer. Notifications wake reads, never decide outcomes.
//! Every mutating provider call follows a durable one-shot outbox claim.
use super::{
    agents::{Agents, Role},
    codex::{socket::Socket, Binding, Ownership, Signal},
    meter::{Meter, RateCard},
    store::Store,
    *,
};
use serde_json::{json, Value};
use std::{
    fs::File,
    path::Path,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
pub mod health;
pub(in crate::factory) mod identity;
use health::{Fault, Monitor};
pub(super) mod backlog;
#[cfg(test)]
pub(in crate::factory) mod batch;
mod checkpoint;
pub(in crate::factory) mod conflict;
pub(in crate::factory) mod continuation;
pub(in crate::factory) mod decisions;
mod grants;
mod guest;
mod infra;
pub use decisions::{decision_kind, recovery_route, SCOPE as CONFLICT_SCOPE};

/// A new stop after a rebuild deserves attention even if the cause has changed.
pub fn stopped_after_redo(state: &Snapshot, run: u64) -> bool {
    state
        .runs
        .get(&run)
        .is_some_and(|r| continuation::already_redone(state, r))
}
mod assignment;
mod pinned;
mod handoff;
mod merge;
mod observe;
pub(super) mod ownership;
mod planner;
mod qa_route;
pub(super) mod refill;
mod reports;
pub(in crate::factory) mod resolution;
mod result;
#[doc(hidden)]
pub use refill::replay_refresh;

// The private manifest remains pinned, including its deployment-specific
// clone, branch and credential restrictions. Version these assignment updates
// with the executor, just like the existing Mac and artifact instructions.
fn live_guidance(role: Role) -> &'static str {
    let source = match role {
        Role::Planner => include_str!("../../../../../factory/prompts/planner.md"),
        Role::Worker => include_str!("../../../../../factory/prompts/worker.md"),
        Role::Inspector => include_str!("../../../../../factory/prompts/inspector.md"),
        Role::Integrator => return include_str!("../../../../../factory/prompts/delivery.md"),
        Role::Foreman => return "",
    };
    source
        .split_once("## Local factory update")
        .expect("missing live role instructions")
        .1
        .trim()
}

#[test]
fn live_roles_and_refresh_keep_the_seed_read_only() {
    assert!(live_guidance(Role::Planner).contains("two exclusive"));
    assert!(live_guidance(Role::Planner)
        .contains("Do not create a Check to repeat routine Code verification"));
    assert!(live_guidance(Role::Worker).contains("QA-Tree"));
    assert!(live_guidance(Role::Inspector).contains("named concrete risk"));
    assert!(live_guidance(Role::Integrator).contains("No routine Integrator"));
    assert!(live_guidance(Role::Foreman).is_empty());
    let refresh = include_str!("../../../../../factory/prompts/refresh.md");
    assert!(refresh.contains("git clone --no-local --no-checkout"));
    assert!(refresh.contains("Never fetch or create worktrees in the seed"));
    assert!(refresh.contains("log_sha256"));
}

// A refresh and the subsequent Code run have different authority. Build the
// read-only assignment from scratch, including for legacy Integration nodes.
fn refresh_assignment(source: &Value) -> Value {
    let mut assignment = json!({
        "role": "Worker",
        "allowed_paths": [],
        "task": {
            "key": source["task"]["key"],
            "kind": "Check",
            "paths": [],
            "objective": "Read-only integration refresh. Never publish or modify the seed.",
            "evidence": "Validate the exact merged tree with scripts/factory-worker-test npm run validate. Return the structured validated proof or report the blocker. Do not run SwiftPM, Xcode or simulator checks here. A separate Code worker owns fresh VM QA."
        }
    });
    for key in [
        "repo",
        "base",
        "head",
        "project",
        "issue",
        "run",
        "operation",
    ] {
        assignment[key] = source[key].clone();
    }
    assignment
}

#[test]
fn refresh_cannot_inherit_code_or_delivery_instructions() {
    for kind in ["Code", "Integration"] {
        let original = json!({
            "role":"Integrator", "base":"integration", "head":"exact", "repo":"r",
            "project":"brados-live", "issue":7, "run":42, "operation":"op",
            "task":{"kind":kind, "key":"lifting", "evidence":"swift test",
                    "objective":"publish", "paths":["ios"], "criteria":["old"]},
            "intent":"old", "mac_qa":"old", "feedback":"old", "allowed_paths":["ios"],
            "recheck":"old", "local_vm":"old", "future_field":"old"
        });
        let check = refresh_assignment(&original);
        assert_eq!(check["task"]["kind"], "Check");
        assert_eq!(check["task"]["key"], "lifting");
        assert_eq!(check["role"], "Worker");
        assert_eq!(check["allowed_paths"], json!([]));
        assert_eq!(check["task"]["paths"], json!([]));
        for key in [
            "repo",
            "base",
            "head",
            "project",
            "issue",
            "run",
            "operation",
        ] {
            assert_eq!(check[key], original[key]);
        }
        let body = check.to_string();
        assert!(!body.contains("old") && !body.contains("swift test"));
        assert!(body.contains("npm run validate") && body.contains("structured validated proof"));
        assert_eq!(original["task"]["evidence"], "swift test");
    }
}

// Only a narrow set of build and verification inputs is UI-independent.
// Any explicit native acceptance step or mixed scope keeps the VM route.
pub(super) fn tooling(spec: &Spec) -> bool {
    spec.kind == Kind::Code
        && spec.resources.is_empty()
        && !spec.paths.is_empty()
        && spec.paths.iter().all(|p| {
            !p.contains("..")
                && (p.starts_with("tools/dev-cli/examples/")
                    || p.starts_with("tools/dev-cli/src/factory/")
                    || p.starts_with("tools/dev-cli/tests/factory_") && p.ends_with(".rs")
                    || p.starts_with("docs/factory/")
                    || p.starts_with("formal/factory/")
                    || matches!(
                        p.as_str(),
                        "scripts/run-integration-tests.sh"
                            | "scripts/run-integration-tests.test.ts"
                            | "tools/dev-cli/factory-mutations.md"
                            | "tools/dev-cli/src/integration_tests_runner.rs"
                    ))
        })
        && ![&spec.objective, &spec.evidence, &spec.rationale]
            .into_iter()
            .chain(&spec.criteria)
            .any(|line| native_requirement(line))
}
pub(in crate::factory) fn native_requirement(line: &str) -> bool {
    let lower = line.to_ascii_lowercase();
    lower
        .split(|c: char| !c.is_ascii_alphanumeric())
        .any(|word| matches!(word, "ios" | "ui" | "app"))
        || [
            "simulator",
            "physical device",
            "swift",
            "xctest",
            "mac_qa",
            "screenshot",
            "factory-vm",
            "iphone",
            "healthkit",
            "xcode",
        ]
        .iter()
        .any(|w| lower.contains(w))
}
pub(super) fn tooling_checks(i: &Issue, r: &Run) -> bool {
    i.pr.is_none() && tooling_requirements(i, r)
}
pub(super) fn tooling_requirements(i: &Issue, r: &Run) -> bool {
    let spec = &i.tasks[&r.key].spec;
    tooling(spec)
        && ![&i.intent.outcome, &i.intent.constraints]
            .into_iter()
            .chain(&i.intent.criteria)
            .any(|line| native_requirement(line))
        && spec.deps.iter().all(|k| {
            i.tasks.get(k).is_some_and(|t| {
                t.spec.kind == Kind::Check
                    && matches!(t.status,Status::Satisfied(n) if r.deps.get(k)==Some(&n))
            })
        })
}
fn route_tools(prompt: &mut Value) {
    prompt.as_object_mut().unwrap().remove("mac_qa");
    prompt["allowed_paths"] = prompt["task"]["paths"].clone();
    prompt["local_tools"]=json!(format!("For Kani only, use {}/bin/verification as V, put $V/bin first on PATH, make a private copy of $V/home and set HOME to that copy and RUSTUP_HOME, CARGO_HOME and KANI_HOME to its .rustup, .cargo and .kani subdirectories. Check versions against the assigned workflow. If TLC is missing before editing or publishing, return blocked with reason DOT: MISSING_TOOL TLC unpublished.",identity::ROOT));
    prompt["verification"]=json!("Build tooling only. Run all approved tooling checks, preserve baseline evidence, npm run validate, normal hooks and protected CI. Record QA-Tree, QA-Tests, QA-Review and QA-UI with an explanation of why no UI is affected. Do not launch the app or request screenshots. If any approved requirement needs native QA, stop and report it.");
}

// Only Check tasks asking for executable native verification borrow the
// simulator broker. The read profile and the evidence schema stay unchanged.
fn native_check(spec: &Spec, profile: Option<&str>, refresh: bool) -> bool {
    !refresh
        && profile == Some("read")
        && spec.kind == Kind::Check
        && [&spec.objective, &spec.evidence]
            .into_iter()
            .chain(&spec.criteria)
            .any(|s| {
                let text = s.to_ascii_lowercase();
                [
                    "simulator",
                    "xcuitest",
                    "xctest",
                    "bradostests",
                    "factory-vm",
                    "locked-mac-qa",
                    "swift test",
                    "mac_qa",
                ]
                .iter()
                .any(|k| text.contains(k))
            })
}

// App Server can retain the previous shell environment on thread/resume.
// A lease belongs only to the new turn and dies when that turn stops.
fn worker_thread<'a>(
    prompt: &mut Value,
    prior: Option<&'a Binding>,
    reserved: bool,
    refresh: bool,
) -> Option<&'a str> {
    if reserved {
        prompt["watch_qa"] = json!(include_str!("../../../../../factory/prompts/watch.md"));
        prompt["journey_preflight"] = json!(include_str!(
            "../../../../../factory/prompts/journey-preflight.md"
        ));
    }
    if reserved && prompt["task"]["kind"] == "Check" {
        prompt["local_vm"] = json!(include_str!(
            "../../../../../factory/prompts/native-check.md"
        ));
        prompt["allowed_paths"] = json!([]);
        return None;
    }
    if reserved {
        qa_route::apply(prompt);
        // The project-wide planner allowlist can include files the current
        // task cannot publish. Reconciliation uses the narrower task scope.
        prompt["allowed_paths"] = prompt["task"]["paths"].clone();
        prompt["scope"] = json!(qa_repair::GUIDANCE);
    }
    if reserved && prior.is_some() {
        prompt["repair"]=json!("This turn has a new isolated VM. Use the assigned head and feedback. Inspect the existing candidate independently. Repeat all scenarios with synthetic data and named screenshots, including adverse and nearby cases. Append --brados-core to factory-vm for SwiftPM. Record Worker QA v1 trailers for the exact staged tree. Publish only a single-parent child of the assigned head. Host handles base refresh.");
    }
    if refresh
        || reserved
        || (prompt["task"]["kind"] == "Planning" && prompt.get("worker_resolution").is_some())
    {
        None
    } else {
        prior.map(Binding::thread)
    }
}

fn checkpoint_resume<'a>(
    state: &'a Snapshot,
    attempt: &Run,
    prior: Option<&Binding>,
    selected_thread: Option<&str>,
) -> Result<Option<codex::ResumeCheckpoint<'a>>, &'static str> {
    let Some(parent_id) = attempt.parent else {
        return Ok(None);
    };
    let Some(parent) = state.runs.get(&parent_id) else {
        return Err("verified checkpoint parent is missing");
    };
    let Some(digest) = parent.checkpoint_digest.as_deref() else {
        return Ok(None);
    };
    let retained_binding = prior.is_some_and(|binding| {
        binding.run() == parent_id
            && parent.issue == attempt.issue
            && parent.key == attempt.key
            && parent.revision == attempt.revision
            && parent
                .session
                .as_deref()
                .and_then(|session| Binding::restore(session).ok())
                .as_ref()
                == Some(binding)
            && selected_thread == Some(binding.thread())
    });
    if !retained_binding {
        return Err("selected route discarded the verified checkpoint resume binding");
    }
    Ok(Some(codex::ResumeCheckpoint {
        issue: parent.issue,
        task: &parent.key,
        revision: parent.revision,
        digest,
    }))
}

#[test]
fn only_assigned_native_checks_get_read_only_vm() {
    let mut task = fixtures::spec();
    task.kind = Kind::Check;
    task.objective = "Inspect the implementation.".into();
    task.evidence = "Source inspection only.".into();
    task.criteria.clear();
    assert!(!native_check(&task, Some("read"), false));
    task.criteria
        .insert("Confirm backgrounding on the simulator".into());
    assert!(native_check(&task, Some("read"), false));
    for role in [None, Some("code"), Some("integration")] {
        assert!(!native_check(&task, role, false));
    }
    assert!(!native_check(&task, Some("read"), true));
    for kind in [Kind::Planning, Kind::Code, Kind::Integration, Kind::Review] {
        task.kind = kind;
        assert!(!native_check(&task, Some("read"), false));
    }
    task.kind = Kind::Check;
    task.criteria.clear();
    task.evidence = "Run BradOSTests in isolation".into();
    assert!(native_check(&task, Some("read"), false));
    task.evidence.clear();
    task.objective = "Run XCTest".into();
    assert!(native_check(&task, Some("read"), false));
}

#[test]
fn native_check_preserves_evidence_and_never_inherits_publication() {
    let prior = Binding::new(7, "old".into(), "turn".into()).unwrap();
    let mut p = json!({"allowed_paths":["ios"],"task":{"kind":"Check","paths":["ios/A.swift"],"evidence":"exercise relaunch"}});
    let task = p["task"].clone();
    assert_eq!(worker_thread(&mut p, Some(&prior), true, false), None);
    assert_eq!(p["task"], task);
    assert!(p["journey_preflight"]
        .as_str()
        .unwrap()
        .contains("-typecheck"));
    assert_eq!(p["allowed_paths"], json!([]));
    for k in ["scope", "repair", "mac_qa"] {
        assert!(p[k].is_null());
    }
    let vm = p["local_vm"].as_str().unwrap();
    for text in [
        "factory-vm",
        "QA-Tree",
        "--brados-core",
        "BradOSTests",
        "Never edit",
        "evidence",
    ] {
        assert!(vm.contains(text), "{text}");
    }
    assert!(!vm.contains("Publish only"));
}

#[test]
fn vm_repairs_never_reuse_a_dead_channel() {
    let old = Binding::new(1, "old".into(), "turn".into()).unwrap();
    let mut prompt = json!({"allowed_paths":["ios"], "task":{"paths":["ios/App.swift"]}});
    assert_eq!(
        worker_thread(&mut prompt, Some(&old), false, false),
        Some("old")
    );
    assert_eq!(worker_thread(&mut prompt, Some(&old), false, true), None);
    assert_eq!(prompt["allowed_paths"], json!(["ios"]));
    assert!(prompt["journey_preflight"].is_null());
    assert_eq!(worker_thread(&mut prompt, None, true, false), None);
    let quick = prompt["journey_preflight"].as_str().unwrap();
    for rule in [
        "optional",
        "-typecheck",
        "-module-cache-path",
        "factory-vm",
        "never counts as QA",
    ] {
        assert!(quick.contains(rule));
    }
    assert_eq!(prompt["allowed_paths"], json!(["ios/App.swift"]));
    assert!(prompt["scope"].as_str().unwrap().contains("--no-renames"));
    assert!(prompt["repair"].is_null());
    assert_eq!(worker_thread(&mut prompt, Some(&old), true, false), None);
    assert_eq!(prompt["task"]["rationale"], github::WORKER_QA);
    assert!(prompt["repair"].as_str().unwrap().contains("--brados-core"));
}

fn recheck_prompt(prompt: &mut Value, reserved: bool, resume: bool) -> Result<(), String> {
    require(
        reserved && !resume && prompt["local_vm"].is_string(),
        "retained Code recheck requires a fresh worker VM channel",
    )?;
    // Preserve the original plan digest. The receipt augments this assignment only.
    prompt["task"]["rationale"] = json!(github::WORKER_QA);
    prompt["recheck"] = json!(concat!(
        "The assigned head contains the retained change merged with integration. ",
        "Use a fresh private clone, Node 22 and scripts/factory-worker-test. ",
        "For assigned BradOSCore SwiftPM tests append --brados-core after the evidence directory ",
        "on the supplied factory-vm command. Check core.log for the passing guest test summary. ",
        "Require a passing local_vm XCTest journey covering changed, adverse and nearby behavior, ",
        "named interaction screenshots beyond pre-test capture and source.txt matching git write-tree. ",
        "Record Worker QA v1 on a new single-parent task commit. If no repairs are needed, ",
        "use --allow-empty with normal hooks. Never reuse prior evidence."
    ));
    Ok(())
}

#[test]
fn recheck_needs_a_new_vm_channel_and_explicit_worker_qa() {
    let mut prompt = json!({"task":{"rationale":"legacy"}});
    assert!(recheck_prompt(&mut prompt, true, false).is_err());
    prompt["local_vm"] = json!(include_str!("../../../../../factory/prompts/local-vm.md"));
    assert!(recheck_prompt(&mut prompt, true, true).is_err());
    assert!(recheck_prompt(&mut prompt, false, false).is_err());
    recheck_prompt(&mut prompt, true, false).unwrap();
    assert_eq!(prompt["task"]["rationale"], github::WORKER_QA);
    let instructions = prompt["recheck"].as_str().unwrap();
    for term in [
        "Node 22",
        "scripts/factory-worker-test",
        "--brados-core",
        "core.log",
        "interaction screenshots",
        "source.txt",
        "git write-tree",
    ] {
        assert!(instructions.contains(term));
    }
}

fn clock() -> Instant {
    #[cfg(test)]
    if let Some((instant, _)) = batch::time() {
        return instant;
    }
    Instant::now()
}

fn now() -> Result<u64, String> {
    #[cfg(test)]
    if let Some((_, time)) = batch::time() {
        return Ok(time);
    }
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .map_err(|e| e.to_string())
}

pub struct Service {
    db: Store,
    policy: Policy,
    agents: Agents,
    cwd: String,
    meter: Meter,
    socket: Option<Socket>,
    wake: bool,
    next_read: Instant,
    report_cursor: u64,
    next_batch: Instant,
    health: Monitor,
    retry_protection: Instant,
    polls: BTreeMap<String, Instant>,
    merge_enabled: bool,
    cache: checkpoint::cache::Reaper,
    renewal: grants::Renewal,
    vm_leases: BTreeMap<u64, vm::Lease>,
    _lock: ExecutorLock,
}

pub(super) struct ExecutorLock(File);
impl Drop for ExecutorLock {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

#[test]
fn completed_executor_unlocks_even_if_a_child_inherited_the_descriptor() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("test.db");
    let lock = executor_lock(&path).unwrap();
    let inherited = lock.0.try_clone().unwrap();
    assert!(executor_lock(&path).is_err());
    drop(lock);
    assert!(executor_lock(&path).is_ok());
    drop(inherited);
}

pub(super) fn executor_lock(path: &Path) -> Result<ExecutorLock, String> {
    // Separate from SQLite's POSIX locks. Release automatically on process death.
    let mut name = path.as_os_str().to_owned();
    name.push(".executor.lock");
    let lock = File::options()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(name)
        .map_err(|e| e.to_string())?;
    lock.try_lock()
        .map_err(|e| format!("cannot acquire factory executor lock: {e}"))?;
    Ok(ExecutorLock(lock))
}
pub(super) fn service_pin(
    cwd: &str,
    agents: &str,
    rates: &Option<RateCard>,
    merge: bool,
) -> String {
    hash(&(
        cwd,
        agents,
        rates,
        merge,
        include_str!("../codex/CODEX_VERSION"),
    ))
}
impl Service {
    fn host_delivery(&self) -> bool {
        #[cfg(test)]
        if batch::enabled() {
            return true;
        }
        self.policy.project == "brados-live"
            && self.agents.endpoint == identity::ENDPOINT
            && self.agents.repo == github::BRADOS
    }
    fn provision_delivery() -> Result<(), String> {
        #[cfg(test)]
        if batch::enabled() {
            return Ok(());
        }
        identity::provision("integration").map(|_| ())
    }
    pub fn open(
        path: &Path,
        policy: Policy,
        agents: Agents,
        repo: &Path,
        rates: Option<RateCard>,
        merge_enabled: bool,
    ) -> Result<Self, String> {
        let cwd = repo
            .canonicalize()
            .map_err(|e| e.to_string())?
            .into_os_string()
            .into_string()
            .map_err(|_| "invalid repository path")?;
        let path = path.canonicalize().map_err(|e| e.to_string())?;
        identity::verify(
            &path,
            &policy,
            &agents,
            &cwd,
            merge_enabled,
            rates.is_some(),
        )?;
        if agents.endpoint == identity::ENDPOINT {
            identity::check_profiles(Path::new(identity::ROOT))?;
        }
        let lock = executor_lock(&path)?;
        require(
            !agents.repo.eq_ignore_ascii_case(github::BRADOS)
                || (agents.repo == github::BRADOS && agents.base == github::INTEGRATION),
            "BradOS issue delivery requires integration",
        )?;
        let planner = &agents.roles[&Role::Planner];
        require(
            policy.planner.model == planner.tier
                && policy.planner.effort == planner.effort
                && policy.planner.runners == ["local"],
            "planner policy does not match local deployment",
        )?;
        let mut db = Store::open_existing(&path, policy.clone())?;
        let expected = service_pin(&cwd, &agents.digest, &rates, merge_enabled);
        if agents.endpoint == identity::ENDPOINT {
            // This host must already have the separately reviewed cutover receipt.
            db.require_pin(&expected)?;
        }
        db.service_init(&expected)?;
        let mut host = Self {
            db,
            policy,
            agents,
            cwd,
            meter: Meter::default(),
            socket: None,
            wake: true,
            next_read: clock(),
            report_cursor: 0,
            next_batch: clock(),
            health: Monitor::open(&path)?,
            retry_protection: clock(),
            polls: BTreeMap::new(),
            merge_enabled,
            cache: Default::default(),
            renewal: Default::default(),
            vm_leases: BTreeMap::new(),
            _lock: lock,
        };
        host.drain()?;
        runtime::recover_current(&mut host.db, now()?, &host.agents)?;
        host.meter = Meter::restore(&host.db.snapshot()?.usage);
        if let Some(rates) = rates {
            host.meter = host.meter.with_rates(rates);
        }
        Ok(host)
    }

    fn drain(&mut self) -> Result<(), String> {
        let mut recovered = false;
        // Drain through the current tail, including our own submitted input.
        // New arrivals cannot extend this batch indefinitely.
        let mut left = self.db.ingress_count()?;
        while left > 0 {
            match self.db.consume() {
                Ok(false) => return Ok(()),
                Ok(true) => {
                    recovered = false;
                    left -= 1;
                }
                Err(e) if e == "clock jump requires Recover" && !recovered => {
                    runtime::recover(&mut self.db, now()?)?;
                    recovered = true;
                }
                Err(e) if e.starts_with("rejected input: ") => {
                    eprintln!("{e}");
                    left -= 1;
                }
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }
    fn submit(&mut self, command: Command) -> Result<(), String> {
        let snapshot = self.db.snapshot()?;
        let input = Envelope {
            source: "factory-service".into(),
            id: hash(&(snapshot.version, &command)),
            at: now()?,
            schema: 1,
            expected: None,
            actor: Actor::Provider,
            command,
        };
        self.db.enqueue(&input)?;
        self.drain()
    }
    fn report(&mut self, run: u64, report: Report) -> Result<(), String> {
        self.submit(Command::Observe { run, report })
    }

    fn launch(&mut self, key: &str, effect: Effect) -> Result<(), String> {
        let Effect::Launch {
            run,
            issue,
            spec,
            head,
            resume,
            runner,
        } = effect
        else {
            unreachable!()
        };
        let state = self.db.snapshot()?;
        if !state.pending.contains_key(key) {
            return Ok(());
        }
        let attempt = &state.runs[&run];
        let role = Role::for_kind(spec.kind);
        let agent = &self.agents.roles[&role];
        let override_active = attempt.override_request.is_some();
        let Some(provider_model) = self
            .agents
            .provider_model(spec.kind, spec.model, &spec.effort)
            .or_else(|| {
                (!override_active)
                    .then(|| self.agents.model_id(role, spec.model))
                    .flatten()
            })
        else {
            return self.report(run, Report::Blocked("provider model and effort unavailable".into()));
        };
        let mut authorized = (*spec).clone();
        if !override_active {
            authorized.model = agent.tier;
            authorized.effort.clone_from(&agent.effort);
            state.issues[&issue].routing.apply(&mut authorized);
        }
        let runner_allowed = self.policy.runners.get(&runner).is_some_and(|policy| {
            policy.models.contains(&spec.model) && policy.efforts.contains(&spec.effort)
        });
        if runner != "local"
            || !runner_allowed
            || attempt.expected_provider_model.as_deref().is_some_and(|expected| expected != provider_model)
            || (!override_active
                && (authorized.model != spec.model || authorized.effort != spec.effort))
        {
            return self.report(run, Report::Blocked("role policy mismatch".into()));
        }
        // Keep the durable DAG node and launch claim, including legacy plans.
        // A fresh claim allows one PR request or a read-only refresh check.
        let legacy = spec.contract.is_none();
        let preflight = legacy
            && spec.kind == Kind::Code
            && state.project == "brados-live"
            && refill::refresh(&state, attempt.parent);
        let review =
            legacy && state.project == "brados-live" && continuation::reviewing(&state, attempt);
        let refresh = review
            || preflight
            || (spec.kind == Kind::Integration
                && (state.project == "brados-live" || (!legacy && self.host_delivery())));
        if refresh && !preflight && !review {
            let current = &state.issues[&issue];
            let deadline = Instant::now() + Duration::from_secs(45);
            if let Some(report) = merge::prepare(
                issue,
                &head,
                current.pr.as_deref(),
                current.head == head && self.merge_enabled && self.host_delivery(),
                |p| github::get(p, deadline),
                Self::provision_delivery,
                |cmd, args| {
                    if !legacy {
                        let tag = self.db.prepare_launch(&state, run, key, Store::HOST_PR)?;
                        self.db.arm_launch(key, &tag, Store::HOST_PR)?;
                    }
                    merge::execute(cmd, args)
                },
            )
            .report(legacy)
            {
                return self.report(run, report);
            }
            if !legacy {
                let Some((target, _)) = current
                    .tasks
                    .iter()
                    .filter(|(_, t)| t.spec.kind == Kind::Code)
                    .max_by_key(|(_, t)| t.last)
                else {
                    return self.report(run, Report::Blocked("No implementation owner".into()));
                };
                return self.report(run,Report::Finding{task:target.clone(),reason:"Protected base requires a current candidate. Incorporate integration and verify the combined result.".into()});
            }
        }
        let private = (legacy && spec.kind == Kind::Code && state.project == "brados-live")
            .then(|| backlog::base(&state, attempt.parent))
            .flatten();
        let proposal = legacy.then(|| conflict::target(&state, attempt)).flatten();
        if let Some(x) = proposal.as_ref() {
            if self.db.check_carried(&state, run, x).is_err() {
                return self.report(run, Report::Blocked("Cannot verify carried QA journal".into()));
            }
            if let Some(original) = reconcile::carried::receipt(&state, attempt, x) {
                let deadline = Instant::now() + Duration::from_secs(45);
                if github::carry_refs(original, x, attempt.parent.unwrap(), true, |path| {
                    github::get(path, deadline)
                }).is_none() {
                    return self.report(run, Report::Blocked("Cannot verify carried QA refs".into()));
                }
            }
        }
        if let Some(x) = proposal.as_ref().filter(|x| x.intermediate.is_some()) {
            let deadline = Instant::now() + Duration::from_secs(45);
            if self.db.check_intermediate(&state, run, x).is_err()
                || github::intermediate_preflight(&state, run, x, |path| {
                    github::get(path, deadline)
                })
                .is_none()
            {
                return self.report(
                    run,
                    Report::Blocked("Cannot verify submitted conflict lineage".into()),
                );
            }
        }
        let mut published_tooling = false;
        if let Some(x) = proposal.as_ref().filter(|_| !attempt.deps.is_empty()) {
            if let Some(pr) = state.issues[&issue].pr.as_ref() {
                self.db.check_published_projection(run, attempt, x, pr)?;
                published_tooling = true;
            }
            let deadline = Instant::now() + Duration::from_secs(45);
            if reconcile::baseline::preflight(&state, run, x, |path| github::get(path, deadline))
                .is_none()
            {
                return self.report(
                    run,
                    Report::Blocked("Cannot verify historical baseline conflict assignment".into()),
                );
            }
        }
        let resume = if proposal.is_some()
            || private.is_some()
            || continuation::repairing(&state, attempt)
        {
            None
        } else {
            resume
        };
        let prior = resume.as_deref().map(Binding::restore).transpose()?;
        if prior
            .as_ref()
            .is_some_and(|b| Some(b.run()) != attempt.parent)
        {
            return Err("prior run binding mismatch".into());
        }
        let mut prompt = json!({"role":role,"repo":self.agents.repo,"base":self.agents.base,"head":head,
      "project":state.project,"issue":issue,"run":run,"operation":key,"intent":state.issues[&issue].intent,
      "allowed_paths":self.policy.paths,"task":spec,"prerequisites":attempt.deps,
      "feedback":attempt.parent.and_then(|r|state.feedback.get(&r))});
        if spec.kind == Kind::Planning && !state.issues[&issue].routing.by_task.is_empty() {
            prompt["required_task_keys"] = json!(state.issues[&issue]
                .routing
                .by_task
                .keys()
                .collect::<Vec<_>>());
        }
        let artifact = state.issues[&issue].intent.artifact;
        if artifact.is_none() && state.project == "brados-live" {
            if spec.kind == Kind::Code {
                prompt["mac_qa"] = json!(include_str!("../../../../../factory/prompts/mac-qa.md"));
            }
            prompt["delivery_target"]=json!("Use the configured base for every PR. Prior turns naming a different base are obsolete.");
        }
        use codex::socket::ArtifactAccess;
        let mut access = None;
        if let Some(format) = artifact {
            access = Some(ArtifactAccess::Source);
            prompt["allowed_paths"] = json!([]);
            prompt["delivery"] = json!({"format":format,"max_bytes":8388608});
            if role != Role::Planner {
                if spec.kind != Kind::Check || !spec.paths.is_empty() {
                    return self.report(run, Report::Blocked("invalid artifact assignment".into()));
                }
                match self.db.stage_artifact(run, format, Path::new(&self.cwd)) {
                    Ok(path) => {
                        prompt["delivery"]["output_file"] = json!(path);
                        access = Some(ArtifactAccess::Output(path));
                    }
                    Err(_) => {
                        return self.report(
                            run,
                            Report::Blocked("private artifact staging unavailable".into()),
                        )
                    }
                }
            }
        }
        let contracted = spec.contract.is_some()
            && artifact.is_none()
            && !refresh
            && matches!(spec.kind, Kind::Code | Kind::Check | Kind::Review);
        let schema = if contracted {
            result::schema()
        } else if role == Role::Planner {
            planner::schema()
        } else if matches!(spec.kind, Kind::Check | Kind::Review) {
            let mut schema = planner::evidence_schema();
            if artifact.is_some() {
                schema["required"]
                    .as_array_mut()
                    .unwrap()
                    .push(json!("sha256"));
                schema["properties"]["sha256"] = json!({"type":"string"});
            }
            schema
        } else {
            codex::output_schema()
        };
        let schema = if review {
            continuation::schema()
        } else if refresh {
            handoff::schema()
        } else {
            schema
        };
        let mut instructions = if review {
            continuation::INSTRUCTIONS.to_owned()
        } else if refresh {
            prompt["role"] = json!("Worker");
            format!(
                "{}\n\n{}",
                live_guidance(Role::Integrator),
                include_str!("../../../../../factory/prompts/refresh.md")
            )
        } else if artifact.is_some() {
            format!(
                "{}\n\n{}",
                agent.prompt,
                include_str!("../../../../../factory/prompts/artifact.md")
            )
        } else if state.project == "brados-live" {
            format!("{}\n\nCurrent deployment instructions supersede older delivery and QA wording. Integration is a host operation. Never launch an Integrator or request elevated access.\n{}", agent.prompt, live_guidance(role))
        } else {
            agent.prompt.clone()
        };
        let verification = resolution::verification::assignment(&state, run);
        let access_kind = if refresh || verification.is_some() {
            Kind::Check
        } else {
            spec.kind
        };
        let profile = (artifact.is_none() && self.agents.endpoint == identity::ENDPOINT)
            .then(|| identity::profile(access_kind));
        // Only a privileged operator can enable the local kit. No assignment
        // fields or repository files select the host, VM or capability.
        let vm_root = Path::new(identity::ROOT).join("private/vm");
        let tools_only = profile == Some("code")
            && state.project == "brados-live"
            && !refresh
            && (tooling_checks(&state.issues[&issue], attempt)
                || published_tooling)
            && !state.recheck_parent(attempt.parent)
            && !refill::required(&state, attempt.parent);
        let check_vm = native_check(&spec, profile, refresh) || verification.is_some();
        let native =
            check_vm || (profile == Some("code") && !tools_only && spec.kind == Kind::Code);
        let needs = infra::Needs::route(tools_only, native);
        let pins = std::cell::OnceCell::new();
        let installed = || *pins.get_or_init(pinned::installed);
        let park = contracted && self.host_delivery();
        if let Some(role) = profile {
            if let Err(reason) = needs.check(Path::new(identity::ROOT), installed, vm::qualified) {
                eprintln!("worker preflight for {run}: {reason}");
                return self.report(run, needs.wait(park));
            }
            match identity::provision(role) {
                Ok(expires) if role == "code" => self.renewal.record(expires),
                Ok(_) => (),
                Err(error) => return self.report(run, Report::Blocked(error)),
            }
        }
        if tools_only {
            route_tools(&mut prompt);
        }
        let reserved = if native {
            match vm::supervisor::reserve(&vm_root, run) {
                Ok(pair) => {
                    if check_vm {
                        instructions.push_str("\n\nFor this Check use the read-only local_vm instructions. Code repair and publication directions do not apply.");
                    } else {
                        prompt["local_vm"] =
                            json!(include_str!("../../../../../factory/prompts/local-vm.md"));
                    }
                    Some(pair)
                }
                Err(_) => {
                    eprintln!("worker preflight for {run}: VM broker unavailable");
                    return self.report(run, needs.wait(park));
                }
            }
        } else {
            None
        };
        if let Some(base) = private {
            if reserved.is_none() && !tools_only {
                return self.report(
                    run,
                    Report::Blocked("private recovery requires fresh VM".into()),
                );
            }
            prompt["head"] = json!(base);
            prompt["task"]["rationale"] = json!(github::WORKER_QA);
            prompt["recheck"]=json!("Follow the private recovery feedback for this new first publication. The refreshed head supersedes historical base references. Never overwrite an existing issue branch.");
        }
        if legacy
            && !preflight
            && spec.kind == Kind::Code
            && !refill::configure(&state, attempt.parent, &mut prompt, reserved.is_some())
        {
            return self.report(
                run,
                Report::Blocked("automatic recovery requires fresh VM".into()),
            );
        }
        resolution::attach(&state, run, &mut prompt);
        let resume_thread = worker_thread(
            &mut prompt,
            prior.as_ref(),
            reserved.is_some(),
            refresh || tools_only,
        );
        let resume_checkpoint = match checkpoint_resume(&state, attempt, prior.as_ref(), resume_thread)
        {
            Ok(checkpoint) => checkpoint,
            Err(_) => {
                return self.report(
                    run,
                    Report::Blocked(
                        "selected execution route cannot preserve the verified checkpoint".into(),
                    ),
                )
            }
        };
        let resume_binding = resume_thread.and_then(|_| prior.as_ref());
        if review {
            let problem = self
                .db
                .question(
                    continuation::original(&state, attempt).ok_or("missing stopped assignment")?,
                )?
                .unwrap_or_else(|| continuation::NO_DETAIL.into());
            prompt = continuation::assignment(&state, attempt, &problem);
            if profile.is_some() && matches!(spec.kind, Kind::Code | Kind::Check) {
                checkpoint::assess(
                    &Path::new(identity::ROOT).join("private"),
                    Path::new("/private/tmp"),
                    &state,
                    run,
                    &mut prompt,
                    |n| self.db.assigned_head(n).ok(),
                );
            }
        } else if refresh {
            prompt = refresh_assignment(&prompt);
        } else if state.recheck_parent(attempt.parent) {
            if let Err(reason) = recheck_prompt(&mut prompt, reserved.is_some(), prior.is_some()) {
                return self.report(run, Report::Blocked(reason));
            }
        }
        if let Some(x) = proposal {
            if review || refresh || spec.kind != Kind::Code || (!tools_only && reserved.is_none()) {
                return self.report(
                    run,
                    Report::Blocked("Conflict resolution requires an isolated Code worker".into()),
                );
            }
            conflict::configure(&state, attempt, &mut prompt, &x, |n| {
                self.db.question(n).ok().flatten()
            });
            instructions.push_str("\n\n");
            instructions.push_str(include_str!("../../../../../factory/prompts/conflict.md"));
        }
        if state.project == "brados-live"
            && (review || matches!(spec.kind, Kind::Code | Kind::Check | Kind::Review))
        {
            reports::attach(&state, attempt, &mut prompt, |n| {
                self.db.report_for(n).ok()?.map(|(h, v, _)| (h, v))
            });
        }
        if profile.is_some()
            && state.project == "brados-live"
            && !refresh
            && matches!(spec.kind, Kind::Code | Kind::Check)
        {
            match checkpoint::attach(
                &Path::new(identity::ROOT).join("private"),
                Path::new("/private/tmp"),
                &state,
                run,
                &mut prompt,
                |n| self.db.assigned_head(n).ok(),
            ) {
                Ok(()) => instructions.push_str(checkpoint::INSTRUCTIONS),
                Err(e) => eprintln!(
                    "worker {run} using private mktemp without checkpoint registration ({:?})",
                    e.kind()
                ),
            }
        }
        instructions.push_str(decisions::GUIDANCE);
        if role == Role::Planner {
            instructions.push_str(planner::INSTRUCTIONS);
        }
        if !refresh {
            result::assignment(&state, run, &mut prompt);
            if contracted {
                prompt["task"]["criteria"] = json!(spec.criteria);
                assignment::prepare(&state, run, &mut prompt, &mut instructions);
                instructions.push_str(result::INSTRUCTIONS);
                if native {
                    instructions.push_str("\nOnly when a guest explicitly reports vm_revoked, vm_expired, vm_budget or vm_checkpoint before publication, preserve your checkpoint and return blocked with reason exactly DOT: VM_LOST <assigned head> unpublished. Substitute the full assignment SHA. Never use this for failed tests, permission decisions, scope changes, or an uncertain write.");
                }
            }
        }
        if let Some(v) = verification {
            resolution::verification::restrict(&mut prompt, &v);
            instructions.push_str("\nThis read-only verification of previously merged work supersedes Code publication instructions. Follow recheck and local_vm. Use the pinned recheck.integration commit as the test source. Report successful verification as submitted with the original assignment head, tested integration tree and criterion observations. This is evidence for later-head review only. Never publish, request a merge, or modify the assigned source.");
        }
        // Refresh and recovery can replace the entire packet. Add verified
        // references only after those transformations, before launch hashing.
        pinned::attach(
            &mut prompt,
            profile.is_some() && state.project == "brados-live",
            access_kind,
            installed,
        );
        let text = prompt.to_string();
        let tag = self.db.prepare_launch(&state, run, key, &text)?;
        let result = self.socket.as_mut().ok_or("disconnected")?.launch(
            profile,
            reserved.as_ref().map(|(lease, _)| lease.credential()),
            access.as_ref(),
            provider_model,
            &spec.effort,
            &self.cwd,
            &instructions,
            &text,
            schema,
            resume_binding,
            resume_checkpoint,
            |thread| {
                self.db.arm_launch(key, &tag, thread)?;
                Ok(tag)
            },
        );
        let (thread, turn) = match result {
            Ok(ids) => ids,
            Err(e) if e == codex::socket::RESUME_CHECKPOINT_UNVERIFIED => {
                let state = self.db.snapshot()?;
                if let Some(evidence) = self.db.launch_evidence(&state, run)? {
                    if !self.db.seal_unsent(&evidence)? {
                        return Err("unverified checkpoint launch could not be sealed".into());
                    }
                }
                self.health.clear("launch", now()?)?;
                return self.report(
                    run,
                    Report::Blocked(
                        "resumed thread did not retain the verified checkpoint".into(),
                    ),
                );
            }
            Err(e) => {
                eprintln!("launch {run} unresolved: {e}");
                let at = now()?;
                self.health.fail("launch", Fault::classify(&e), at)?;
                self.health
                    .fail(&format!("run/{run}"), Fault::classify(&e), at)?;
                self.socket = None;
                return self.report(run, Report::Unknown);
            }
        };
        self.health.clear("launch", now()?)?;
        let binding = Binding::new(run, thread, turn)?;
        let report = binding.started_settings(spec.model, provider_model, &spec.effort);
        if let Report::Started { session, .. } | Report::StartedSettings { session, .. } = &report {
            self.db.bind(key, session)?;
        }
        self.wake = true;
        self.report(run, report)?;
        if let Some((mut lease, socket)) = reserved {
            let state = self.db.snapshot()?;
            let attempt = &state.runs[&run];
            if attempt.phase == RunPhase::Running && attempt.quarantine.is_none() {
                if let Some(session) = &attempt.session {
                    if Binding::restore(session)? == binding {
                        if let Some(socket) = socket {
                            lease.bind(socket, session.clone(), vm_root, run);
                        } else {
                            lease.binding = session.clone();
                        }
                        self.vm_leases.insert(run, lease);
                    }
                }
            }
        }
        Ok(())
    }

    fn dispatch(&mut self) -> Result<(), String> {
        // Bound each batch so active sessions get observed under sustained load.
        for _ in 0..32 {
            if self.socket.is_none() {
                break;
            }
            let mut protection = None;
            let claim = if !self.health.admit(now()?) {
                self.db.guarded_claim(|| false)?
            } else if self.agents.repo == github::BRADOS {
                self.db.guarded_claim(|| {
                    if clock() < self.retry_protection {
                        return false;
                    }
                    let ok = github::integration_ready(&self.policy);
                    protection = Some(ok);
                    if ok {
                        return true;
                    }
                    eprintln!("launch held: integration protection unverified");
                    self.retry_protection = clock() + Duration::from_secs(30);
                    false
                })?
            } else {
                self.db.service_claim()?
            };
            match protection {
                Some(true) => self.health.clear("protection", now()?)?,
                Some(false) => self.health.fail("protection", Fault::Protection, now()?)?,
                None => {}
            }
            let Some((key, effect)) = claim else {
                break;
            };
            match effect {
                Effect::Launch { .. } => {
                    self.launch(&key, effect)?;
                    break;
                }
                Effect::Checkpoint { run, request_id } => {
                    let state = self.db.snapshot()?;
                    let valid = state.pending.contains_key(&key)
                        && state.overrides.get(&request_id).is_some_and(|request| {
                            request.status == OverrideStatus::CheckpointRequested
                                && request.previous_run == Some(run)
                        })
                        && state.runs.get(&run).is_some_and(|attempt| {
                            attempt.phase == RunPhase::Running && attempt.stopped.is_none()
                        });
                    if !valid {
                        continue;
                    }
                    match self.bound(run)? {
                        Some(binding) => {
                            self.submit(Command::CheckpointAttempt {
                                run,
                                request_id: request_id.clone(),
                            })?;
                            let attempted = self.db.snapshot()?;
                            if !attempted.overrides.get(&request_id).is_some_and(|request| {
                                request.status == OverrideStatus::CheckpointSending
                            }) || !attempted.runs.get(&run).is_some_and(|attempt| {
                                attempt.phase == RunPhase::Running && attempt.stopped.is_none()
                            }) {
                                continue;
                            }
                            let result = self
                                .socket
                                .as_mut()
                                .ok_or("disconnected")?
                                .interrupt(binding.thread(), binding.turn());
                            match result {
                                Ok(()) => {
                                    let state = self.db.snapshot()?;
                                    if state.overrides.get(&request_id).is_some_and(|request| {
                                        request.status == OverrideStatus::CheckpointSending
                                    }) {
                                        self.submit(Command::CheckpointAck { run, request_id })?;
                                    }
                                }
                                Err(error) => {
                                    eprintln!("checkpoint {run} unresolved: {error}");
                                    // The one-shot was durably spent before send.
                                    // Reconnect and observe this exact binding only.
                                    self.socket = None;
                                }
                            }
                            self.wake = true;
                        }
                        None => {
                            self.report(run, Report::Unknown)?;
                        }
                    }
                }
                Effect::Cancel { run } => {
                    if let Some(binding) = self.bound(run)? {
                        if let Err(e) = self
                            .socket
                            .as_mut()
                            .unwrap()
                            .interrupt(binding.thread(), binding.turn())
                        {
                            eprintln!("interrupt {run} unresolved: {e}");
                            self.health
                                .fail(&format!("run/{run}"), Fault::classify(&e), now()?)?;
                            self.socket = None;
                        }
                    }
                    self.wake = true;
                }
                Effect::Merge { .. } if self.merge_enabled => {
                    if let Err(e) = merge::request(
                        &self.agents.repo,
                        &self.agents.base,
                        &self.policy,
                        &self.db.snapshot()?,
                        &effect,
                        || {
                            if self.agents.repo == github::BRADOS {
                                self.db.arm_merge(&key, &effect)?;
                            }
                            Ok(())
                        },
                    ) {
                        self.health
                            .fail(&format!("github/{key}"), Fault::Merge, now()?)?;
                        eprintln!("guarded merge {key} requires reconciliation: {e}");
                    }
                    break;
                }
                Effect::Observe { .. } => {}
                // Read-only effects are reconciled by key on this and later passes.
                _ => {}
            }
        }
        Ok(())
    }

    fn events(&mut self) {
        if let Some(socket) = &mut self.socket {
            for event in socket.events() {
                self.meter.event(&event);
                if event.get("id").is_some()
                    || matches!(
                        event["method"].as_str(),
                        Some("thread/status/changed" | "turn/completed" | "thread/closed")
                    )
                {
                    self.wake = true;
                }
            }
        }
    }

    fn poll_github(&mut self) -> Result<(), String> {
        self.poll_using(github::poll)
    }
    fn poll_using(
        &mut self,
        poll: impl Fn(&str, &str, &Policy, &Snapshot, &Effect) -> Result<Option<Receipt>, String>,
    ) -> Result<(), String> {
        let state = self.db.snapshot()?;
        self.polls.retain(|k, _| state.pending.contains_key(k));
        // Service the oldest due poll first. A slow remote cannot consume
        // one full network timeout for every pending PR in a single pass.
        let mut outstanding = self.db.service_outstanding()?;
        outstanding.sort_by_key(|(key, _)| self.polls.get(key).copied());
        for (key, effect) in outstanding {
            if matches!(
                effect,
                Effect::Launch { .. }
                    | Effect::Cancel { .. }
                    | Effect::Observe { .. }
                    | Effect::Checkpoint { .. }
            ) || self
                .polls
                .get(&key)
                .is_some_and(|due| *due > clock())
            {
                continue;
            }
            let state = self.db.snapshot()?;
            if state.pending.get(&key) != Some(&effect) {
                continue;
            }
            // A concurrent publication can advance the head between the
            // terminal read, inbox commit and this check, including on restart.
            if let Effect::Check { run, parent } = &effect {
                if !self.health.check_due(&format!("poll/{key}"), now()?) {
                    continue;
                }
                let r = &state.runs[run];
                let task = &state.issues[&r.issue].tasks[&r.key];
                if matches!(task.spec.kind, Kind::Check | Kind::Review)
                    && self.db.assigned_head(*run)? != *parent
                {
                    self.submit(Command::Receipt {
                        key,
                        result: Receipt::Failed(
                            "evidence was collected on an obsolete issue head".into(),
                        ),
                    })?;
                    continue;
                }
            }
            // An armed request can only be resolved through the remote.
            // Sealing an unarmed claim prevents a late write by that key.
            if self.merge_enabled
                && self.agents.repo == github::BRADOS
                && matches!(effect, Effect::Merge { .. })
                && self.db.seal_unsent_merge(&key, &effect)?
            {
                self.submit(Command::Receipt {
                    key,
                    result: Receipt::Absent,
                })?;
                break;
            }
            let receipt = poll(
                &self.agents.repo,
                &self.agents.base,
                &self.policy,
                &state,
                &effect,
            );
            let wait = if matches!(effect, Effect::Merge { .. }) {
                60
            } else {
                30
            };
            self.polls
                .insert(key.clone(), clock() + Duration::from_secs(wait));
            let receipt = match receipt {
                Ok(v) => {
                    self.health.clear(&format!("poll/{key}"), now()?)?;
                    v
                }
                Err(e) => {
                    let fault = match &effect {
                        Effect::Check { .. } => Fault::github(&e),
                        _ if e == github::GH_LIMIT => Fault::GithubLimit,
                        _ if e == github::GH_TIMEOUT => Fault::GithubTimeout,
                        _ => Fault::Github,
                    };
                    self.health.fail(&format!("poll/{key}"), fault, now()?)?;
                    break;
                }
            };
            if let Some(result) = receipt {
                self.submit(Command::Receipt { key, result })?;
            }
            break;
        }
        Ok(())
    }

    pub fn step(&mut self) -> Result<(), String> {
        let result = self.cycle();
        let at = now()?;
        if result.is_err() {
            self.health.fail("executor", Fault::ExecutorError, at)?;
        } else {
            self.health.beat(&self.db.snapshot()?, at)?;
        }
        result
    }
    fn bind_inputs(&mut self, s: &Snapshot) -> Result<(), String> {
        for (&issue, i) in &s.issues {
            let Some(merges) = s.ready_to_bind(issue) else {
                continue;
            };
            let deadline = Instant::now() + Duration::from_secs(15);
            let label = format!("inputs/{issue}");
            if !self.health.due(&label, now()?) {
                continue;
            }
            let Some(base) = source::verify_source(
                &self.agents.repo,
                &self.agents.base,
                &i.head,
                &merges,
                |path| github::get(path, deadline),
            ) else {
                self.health.fail(&label, Fault::Unconfirmed, now()?)?;
                continue;
            };
            self.health.clear(&label, now()?)?;
            self.submit(Command::BindInputs {
                issue,
                revision: i.revision,
                head: i.head.clone(),
                base,
                merges,
            })?;
        }
        Ok(())
    }

    fn cycle(&mut self) -> Result<(), String> {
        self.drain()?;
        let mut state = self.db.snapshot()?;
        if clock() >= self.next_batch {
            self.next_batch = clock() + Duration::from_secs(30);
            self.bind_inputs(&state)?;
            state = self.db.snapshot()?;
            if self.host_delivery() && self.db.ingress_count()? == 0 {
                let deadline = Instant::now() + Duration::from_secs(20);
                if let Some(e) = ownership::recover_live(
                    &state, &self.policy, now()?,
                    |path| github::get(path, deadline),
                    |n, why| guest::verified(&self.db, &state, n, why),
                ) {
                    self.db.enqueue(&e)?;
                }
            }
            self.recover_private(&state, now()?)?;
            // Refill can reserve another attempt. Recheck before releasing leases or caches.
            state = self.db.snapshot()?;
        }
        self.vm_leases.retain(|id, lease| {
            state.runs.get(id).is_some_and(|run| {
                lease.current(run)
                    && !state.paused.contains(&run.issue)
                    && !state.recovering.contains(id)
            })
        });
        // The executor lock spans this pass and every dispatch/recovery.
        // A stopped VM lease has been dropped before touching any outputs.
        if self.agents.endpoint == identity::ENDPOINT && state.project == "brados-live" {
            vm::supervisor::restore(&vm::supervisor::pool(), &state, &mut self.vm_leases);
            self.cache.tick(&state, &self.vm_leases);
            self.renew_code(&state, now()?, identity::provision);
        }
        let at = now()?;
        for (&id, run) in &state.runs {
            if run.phase == RunPhase::Unknown
                && self
                    .db
                    .ownership_since(id)?
                    .is_some_and(|t| at.saturating_sub(t) >= 120)
            {
                self.report(id, Report::Escalate)?;
            }
        }
        if at.saturating_sub(state.now) > 3600 {
            runtime::recover(&mut self.db, at)?;
            self.wake = true;
        } else if state.needs_tick(&self.policy, at) {
            self.submit(Command::Tick)?;
        }
        if self.socket.is_none() {
            if !self.health.due("provider", at) {
                return self.poll_github();
            }
            let connection = if self.agents.endpoint == identity::ENDPOINT {
                identity::check_profiles(Path::new(identity::ROOT))?;
                Socket::connect_host()
            } else {
                Socket::connect(&self.agents.endpoint)
            };
            match connection {
                Ok(s) => {
                    self.health.clear("provider", now()?)?;
                    self.socket = Some(s);
                    self.wake = true;
                }
                Err(e) => {
                    self.health.fail("provider", Fault::classify(&e), now()?)?;
                    eprintln!("App Server unavailable: {e}");
                    return self.poll_github();
                }
            }
        }
        // Observe first. A failing notification stream or new launch cannot
        // repeatedly cut in front of reconciliation of existing claims.
        if self.wake || clock() >= self.next_read {
            self.wake = false;
            self.next_read = clock() + Duration::from_secs(10);
            self.observe()?;
        }
        if let Some(socket) = self.socket.as_mut() {
            if !self.health.due("notifications", now()?) {
                return self.poll_github();
            }
            if let Err(e) = socket.pump() {
                self.health
                    .fail("notifications", Fault::classify(&e), now()?)?;
                self.socket = None;
                self.wake = true;
                return self.poll_github();
            }
            self.health.clear("notifications", now()?)?;
            self.events();
            self.dispatch()?;
            self.events();
            if self.socket.is_some() && self.wake {
                self.wake = false;
                self.observe()?;
            }
        }
        self.poll_github()
    }
    pub fn run(&mut self) -> Result<(), String> {
        let live =
            self.agents.endpoint == identity::ENDPOINT && self.policy.project == "brados-live";
        let watchdog = live.then(health::watchdog);
        if live {
            std::thread::spawn(|| loop {
                let result = std::process::Command::new("/usr/bin/python3")
                    .args(["-I", "-c", include_str!("refresh.py")])
                    .current_dir(identity::ROOT)
                    .status();
                if !matches!(result,Ok(s) if s.success()) {
                    health::external("refresh", Fault::RefreshFailed);
                    eprintln!("integration refresh needs attention");
                }
                std::thread::sleep(Duration::from_secs(30));
            });
        }
        loop {
            self.step()?;
            if let Some(pulse) = &watchdog {
                pulse
                    .send(())
                    .map_err(|_| "executor watchdog disconnected")?;
            }
            std::thread::sleep(if self.socket.is_some() {
                Duration::from_millis(250)
            } else {
                Duration::from_secs(5)
            });
        }
    }
}

#[cfg(test)]
fn fixture_agents(manifest: &Path) -> Agents {
    let mut a = Agents::load(manifest).unwrap();
    a.repo = "fixture/offline".into();
    a.digest = hash(&(&a.repo, &a.base, &a.endpoint, &a.roles));
    a
}
#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use crate::factory::fixtures::{agree, policy};

    fn checkpoint_fixture_run(
        parent: Option<u64>,
        session: Option<String>,
        checkpoint_digest: Option<String>,
    ) -> Run {
        Run {
            waited: 0,
            quarantine: None,
            issue: 1,
            key: "a".into(),
            runner: "local".into(),
            slot: 0,
            parent,
            session,
            model: Model::Luna,
            effort: "medium".into(),
            expected_provider_model: None,
            actual_provider_model: None,
            actual_effort: None,
            override_request: None,
            checkpoint_digest,
            resources: Default::default(),
            phase: RunPhase::Stopped("fixture stop".into()),
            assigned: 1,
            started: Some(1),
            stopped: Some(2),
            revision: 3,
            deps: Default::default(),
        }
    }

    #[test]
    fn selected_vm_and_refresh_routes_cannot_drop_checkpoint_resume_binding() {
        let prior = Binding::new(2, "old-thread".into(), "old-turn".into()).unwrap();
        let mut state = Snapshot::default();
        state.runs.insert(
            2,
            checkpoint_fixture_run(
                None,
                Some(serde_json::to_string(&prior).unwrap()),
                Some("verified-checkpoint".into()),
            ),
        );
        let attempt = checkpoint_fixture_run(Some(2), None, None);

        let mut vm_prompt = json!({"task":{"kind":"Code","paths":["src/task.rs"]}});
        let vm_thread = worker_thread(&mut vm_prompt, Some(&prior), true, false);
        assert_eq!(vm_thread, None);
        assert!(checkpoint_resume(&state, &attempt, Some(&prior), vm_thread).is_err());

        let mut refresh_prompt = json!({"task":{"kind":"Code","paths":["src/task.rs"]}});
        let refresh_thread = worker_thread(&mut refresh_prompt, Some(&prior), false, true);
        assert_eq!(refresh_thread, None);
        assert!(checkpoint_resume(&state, &attempt, Some(&prior), refresh_thread).is_err());

        let resumed = checkpoint_resume(&state, &attempt, Some(&prior), Some(prior.thread()))
            .unwrap()
            .unwrap();
        assert_eq!(resumed.digest, "verified-checkpoint");
    }

    #[test]
    fn restart_pins_settings_and_excludes_competing_executors() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("project.db");
        let mut db = Store::open(&path, policy()).unwrap();
        let mut command = agree(1);
        command.at = now().unwrap();
        db.enqueue(&command).unwrap();
        let manifest = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml");
        let open = |merge| {
            Service::open(
                &path,
                policy(),
                Agents::load(&manifest).unwrap(),
                tmp.path(),
                None,
                merge,
            )
        };
        let host = open(false).unwrap();
        assert!(open(false).err().unwrap().contains("executor lock"));
        assert!(host.db.snapshot().unwrap().issues.contains_key(&1));
        drop(host);
        assert!(open(true).err().unwrap().contains("digest mismatch"));
        let host = open(false).unwrap();
        host.db.verify_replay().unwrap();
        assert_eq!(host.db.snapshot().unwrap().runs.len(), 1);
    }

    #[test]
    fn resolved_blocker_resumes_thread_and_verifies_evidence_on_fresh_turn() {
        recovery_roundtrip(false);
    }

    #[test]
    #[ignore = "requires FACTORY_MCP_BIN, fake provider only"]
    fn recovery_through_real_stdio() {
        recovery_roundtrip(true);
    }

    pub(in crate::factory) fn resolve_over_mcp(
        root: &Path,
        version: u64,
        run: u64,
        read_back: bool,
    ) {
        let call = if read_back {
            json!({"name":"live_get_request","arguments":{"request_id":format!("fixture-recovery-{run}")}})
        } else {
            json!({"name":"live_resolve_stopped_task","arguments":{
                "request_id":format!("fixture-recovery-{run}"),"expected_version":version,"issue":1,"task":"a","run":run,
                "rationale":"fixed","options":["Use local data","Try an empty fixture"]}})
        };
        let receipt = call_mcp(root, call);
        assert_eq!(
            receipt["status"],
            if read_back { "applied" } else { "queued" }
        );
    }

    fn call_mcp(root: &Path, call: Value) -> Value {
        use std::{
            io::Write,
            process::{Command as Process, Stdio},
        };
        std::fs::write(root.join("policy"), serde_json::to_vec(&policy()).unwrap()).unwrap();
        std::fs::write(
            root.join("registry"),
            json!({"project":policy().project,"decisions":[]}).to_string(),
        )
        .unwrap();
        std::fs::write(
            root.join("port"),
            json!({"project":policy().project,"repository":root,"retired":[]}).to_string(),
        )
        .unwrap();
        let mut child = Process::new(std::env::var("FACTORY_MCP_BIN").unwrap())
            .current_dir(root)
            .args([
                "factory.db",
                "policy",
                "--dot",
                "registry",
                "--accept",
                "port",
                "--recovery",
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut stdin = child.stdin.take().unwrap();
        for message in [
            json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"fixture","version":"1"}}}),
            json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
            json!({"jsonrpc":"2.0","id":2,"method":"tools/call","params":call}),
        ] {
            writeln!(stdin, "{message}").unwrap();
        }
        drop(stdin);
        let out = child.wait_with_output().unwrap();
        assert!(out.status.success());
        let frame: Value = serde_json::from_str(
            std::str::from_utf8(&out.stdout)
                .unwrap()
                .lines()
                .last()
                .unwrap(),
        )
        .unwrap();
        assert_eq!(frame["result"]["isError"], false, "{frame}");
        let receipt: Value =
            serde_json::from_str(frame["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
        receipt
    }

    #[test]
    fn check_alarm_is_local_and_recoverable() {
        check_alarm(false)
    }
    #[test]
    #[ignore = "requires FACTORY_MCP_BIN, offline fixture"]
    fn check_alarm_stdio() {
        check_alarm(true)
    }
    fn check_alarm(mcp: bool) {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("factory.db");
        drop(Store::open(&path, policy()).unwrap());
        let manifest = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml");
        let mut host = Service::open(
            &path,
            policy(),
            fixture_agents(&manifest),
            tmp.path(),
            None,
            false,
        )
        .unwrap();
        for id in [1, 2] {
            let mut input = agree(id);
            input.at = now().unwrap();
            let Command::Agree { head, .. } = &mut input.command else { unreachable!() };
            *head = "a".repeat(40);
            let proof = TaskProof {
                head: head.clone(),
                tree: Some("d".repeat(40)),
                observations: [("inclusive".into(), "Boundary included".into())].into(),
            };
            host.db.apply(&input).unwrap();
            for report in [Report::Plan(fixtures::plan()), Report::Proven(proof)] {
                let (_, Effect::Launch { run, .. }) = host.db.service_claim().unwrap().unwrap()
                else {
                    panic!()
                };
                host.report(run, report).unwrap();
            }
            assert!(matches!(
                host.db.service_claim().unwrap(),
                Some((_, Effect::Check { .. }))
            ));
        }
        let s = host.db.snapshot().unwrap();
        let key = s
            .pending
            .iter()
            .find(|(_, e)| matches!(e, Effect::Check { run: 2, .. }))
            .unwrap()
            .0
            .clone();
        let scope = format!("poll/{key}");
        host.poll_using(|_, _, _, _, _| Err(github::GH_MISSING.into()))
            .unwrap();
        host.polls.clear();
        host.poll_using(|_, _, _, _, e| {
            assert!(matches!(e, Effect::Check { run: 4, .. }));
            Ok(Some(Receipt::Verified {
                candidate: Some("b".repeat(40)),
            }))
        })
        .unwrap();
        assert!(matches!(
            host.db.snapshot().unwrap().issues[&2].tasks["a"].status,
            Status::Integrating(4)
        ));
        let at = now().unwrap() - 1200;
        for n in 1..=5 {
            host.health
                .fail(&scope, Fault::GithubSourceMissing, at + n)
                .unwrap();
        }
        host.health = Monitor::open(&path).unwrap();
        assert!(!host.health.check_due(&scope, at + 604));
        assert!(host.health.check_due(&scope, at + 605));
        let history = health::inspect(&path, None, 10).unwrap();
        assert_eq!(history["records"].as_array().unwrap().len(), 3);
        let blockers = || {
            call_mcp(
                tmp.path(),
                json!({"name":"live_get_blockers","arguments":{}}),
            )["blockers"]
                .clone()
        };
        if mcp {
            let rows = blockers();
            assert_eq!(rows.as_array().unwrap().len(), 1, "{rows}");
            assert_eq!(rows[0]["operation"], key);
            assert_eq!(rows[0]["ref"], "refs/heads/factory/task-1-2");
            assert_eq!(rows[0]["fault"], "GithubSourceMissing");
            for (error, expected) in [
                (github::GH_AUTH, "GithubAuthentication"),
                (github::GH_DENIED, "GithubForbidden"),
                (github::GH_HIDDEN, "GithubNotFoundOrHidden"),
                (github::GH_RATE, "GithubRateLimited"),
                (github::GH_DOWN, "GithubUnavailable"),
                (github::GH_TIMEOUT, "GithubTimeout"),
                (github::GH_LIMIT, "GithubLimit"),
                ("opaque", "GithubUnknown"),
            ] {
                host.health
                    .fail(&scope, Fault::github(error), at + 6)
                    .unwrap();
                let row = &blockers()[0];
                assert_eq!(row["fault"], expected);
                assert!(row["action"].is_string());
            }
        }
        host.poll_using(|_, _, _, _, _| {
            Ok(Some(Receipt::Verified {
                candidate: Some("c".repeat(40)),
            }))
        })
        .unwrap();
        assert!(!host.db.snapshot().unwrap().pending.contains_key(&key));
        assert_eq!(
            health::inspect(&path, None, 1).unwrap()["records"][0]["kind"],
            "Recovered"
        );
        host.health.fail(&scope, Fault::GithubLimit, at).unwrap();
        if mcp {
            assert_eq!(blockers(), json!([]));
        }
        host.db.verify_replay().unwrap();
    }
    fn recovery_roundtrip(mcp: bool) {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("factory.db");
        let mut db = Store::open(&path, policy()).unwrap();
        let manifest = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../factory/agents.toml");
        let mut host = Service::open(
            &path,
            policy(),
            fixture_agents(&manifest),
            tmp.path(),
            None,
            false,
        )
        .unwrap();
        let mut input = agree(1);
        input.at = now().unwrap();
        if let Command::Agree { head, .. } = &mut input.command {
            *head = "a".repeat(40);
        }
        db.apply(&input).unwrap();
        db.service_claim().unwrap().unwrap();
        let mut plan = fixtures::plan();
        plan.tasks[0].kind = Kind::Check;
        plan.tasks[0].paths.clear();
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
        for resume in [false, true] {
            let answer = if resume {
                let s = db.snapshot().unwrap();
                assert!(matches!(s.issues[&1].tasks["a"].status, Status::Blocked(_)));
                if mcp {
                    resolve_over_mcp(tmp.path(), s.version, 2, false);
                } else {
                    db.enqueue(&Envelope {
                        id: "resolve".into(),
                        expected: Some(s.version),
                        at: now().unwrap(),
                        command: Command::Resolve {
                            issue: 1,
                            key: Some("a".into()),
                            reason: "fixed".into(),
                        },
                        ..agree(1)
                    })
                    .unwrap();
                }
                json!({"outcome":"submitted","reason":"","head":"a".repeat(40),"tree":"","target":"","observations":[{"criterion":"inclusive","result":"Boundary included"}]})
            } else {
                json!({"outcome":"blocked","reason":"missing file","head":"a".repeat(40),"tree":"","target":"","observations":[]})
            };
            let (socket, server) = codex::socket::tests::assignment(answer, resume);
            host.socket = Some(socket);
            host.step().unwrap();
            if resume {
                let s = db.snapshot().unwrap();
                assert_eq!(s.runs[&3].phase, RunPhase::Unknown);
                assert_eq!(s.claims().len(), 1);
                assert!(host.socket.is_some());
                host.step().unwrap();
            }
            server.join().unwrap();
        }
        host.dispatch().unwrap();
        host.poll_github().unwrap();
        let s = db.snapshot().unwrap();
        assert_eq!(s.issues[&1].phase, Phase::Verified);
        assert!(s.pending.is_empty());
        assert_eq!(s.runs[&3].parent, Some(2));
        if mcp {
            assert!(s.feedback[&2].contains("2. Try an empty fixture"));
            assert_eq!(
                db.mailbox_status("foreman-mcp", "fixture-recovery-2")
                    .unwrap()
                    .unwrap()
                    .1,
                "applied"
            );
        }
        db.verify_replay().unwrap();
    }
}

#[cfg(test)]
mod artifact_tests;

#[test]
fn refresh_ownership_survives_crash_but_yields_to_owner() {
    let (source, _) = include_str!("refresh.py")
        .split_once("for n, q in conn.execute(")
        .unwrap();
    let tmp = tempfile::tempdir().unwrap();
    std::fs::create_dir(tmp.path().join("state")).unwrap();
    std::fs::create_dir(tmp.path().join("private")).unwrap();
    File::create(tmp.path().join("state/project.db")).unwrap();
    let test = r#"
conn=sqlite3.connect(":memory:")
conn.execute("create table inbox(seq integer primary key,source,id,observed,response)")
def hold(source, tag, issue, result):
    conn.execute("insert into inbox values(null,?,?,?,?)",
        (source,tag,json.dumps({"command":{"Hold":{"issue":issue}}}),result))
assert not owns_hold(9,4)
hold("base-refresh","refresh-4-hold-10",9,'{"Ok":{}}')
assert owns_hold(9,4) and not owns_hold(9,5)
hold("owner","hold",9,'{"Err":1}')
hold("owner","hold",8,'{"Ok":{}}')
assert owns_hold(9,4)
hold("owner","hold",9,'{"Ok":{}}')
assert not owns_hold(9,4)
"#;
    assert!(std::process::Command::new("python3")
        .args(["-I", "-c", &format!("{source}\n{test}")])
        .current_dir(tmp.path())
        .status()
        .unwrap()
        .success());
}

#[test]
fn fresh_vm_replaces_stored_handoff_without_losing_the_journey() {
    let mut prompt = json!({"mac_qa":"Run npm run qa:start", "task":{"paths":["App.swift"],"rationale":"Configured Worker","evidence":"Before publication, retain the exact candidate privately and return DOT: MAC_QA with its commit or tree, issue 72446, task recipe-preview, retained reference, completed non-simulator checks, and the remaining scenarios. Ask the foreman to open the preview from a finalized meal using synthetic data, exercise 4 → 6 → 4, check fraction and unmeasured-ingredient display, dismiss and reopen at the original amounts, and confirm the recipe response is identical before and after with no recipe write requests. Resume publication only with passing QA evidence for the identical content."}});
    let old = prompt.clone();
    worker_thread(&mut prompt, None, false, false);
    assert_eq!(prompt, old);
    worker_thread(&mut prompt, None, true, false);
    let body = prompt.to_string();
    for stale in ["qa:start", "MAC_QA", "Ask the foreman", "mac_qa"] {
        assert!(!body.contains(stale), "{stale}");
    }
    for keep in [
        "4 → 6 → 4",
        "no recipe write requests",
        "identical content",
        "Worker QA v1",
    ] {
        assert!(body.contains(keep), "{keep}");
    }
}
