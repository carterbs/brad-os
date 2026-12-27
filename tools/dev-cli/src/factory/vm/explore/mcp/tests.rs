use super::*;
use std::io::BufReader;

fn init() -> Value {
    json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{
        "protocolVersion":VERSIONS[0],"capabilities":{},"clientInfo":{"name":"lab","version":"1"}}})
}
fn initialized() -> Value {
    json!({"jsonrpc":"2.0","method":"notifications/initialized"})
}
fn call(id: u32, name: &str, args: Value) -> Value {
    json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":name,"arguments":args}})
}
fn rpc(method: &str) -> Value {
    json!({"jsonrpc":"2.0","id":2,"method":method})
}

fn has_label(result: &Value, label: &str) -> bool {
    result["content"][0]["text"]
        .as_str()
        .unwrap_or_default()
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .any(|row| row["label"] == label)
}

#[test]
fn an_unconfirmed_tap_keeps_its_frame_and_requires_observation() {
    let temp = tempfile::tempdir().unwrap();
    let png = b"\x89PNG\r\n\x1a\n";
    fs::write(temp.path().join("frame-6.png"), png).unwrap();
    fs::write(
        temp.path().join("frame-6.txt"),
        "Action unconfirmed. Tap dispatched with no observed accessibility change.\n{\"label\":\"Today\"}\n",
    )
    .unwrap();
    let reply = frame(temp.path(), 6).unwrap();
    assert_eq!(reply["isError"], false);
    assert_eq!(
        reply["structuredContent"]["observation"],
        "action_unconfirmed"
    );
    assert!(has_label(&reply, "Today"));
    assert!(!has_label(&reply, "Strava"));
    assert_eq!(reply["content"][1]["data"], STANDARD.encode(png));
}

#[test]
fn stdio_negotiates_and_denies_unbound_or_arbitrary_input() {
    let requests = [
        rpc("tools/list"),
        json!({"id":null}),
        json!({"jsonrpc":"2.0","id":false,"method":"ping"}),
        rpc("initialize"),
        init(),
        init(),
        initialized(),
        rpc("tools/list"),
        rpc("ping"),
        rpc("resources/list"),
        rpc("tools/call"),
        call(3, "simulator_start", json!({"lease":"injected"})),
        call(4, "simulator_inspect", json!({"operation":"stop"})),
        call(5, "simulator_tap_at", json!({"x":1,"y":1,"frame":0})),
        call(6, "simulator_stop", json!({})),
        call(7, "simulator_status", json!({})),
        call(8, "shell", json!({})),
        call(9, "simulator_status", json!({"device":"other"})),
        call(
            10,
            "simulator_tap",
            json!({"label":"Profile","element":"button"}),
        ),
        call(11, "simulator_inspect", json!([])),
    ];
    let mut input = String::from("bad json\n");
    for request in requests {
        input.push_str(&format!("{request}\n"));
    }
    let mut bytes = Vec::new();
    let mut client = Client::new("opaque-test-lease".into(), PathBuf::new());
    stream(&mut client, input.as_bytes(), &mut bytes).unwrap();
    let text = String::from_utf8(bytes).unwrap();
    assert!(!text.contains("opaque-test-lease") && !text.contains("injected"));
    let rows: Vec<Value> = text
        .lines()
        .map(|s| serde_json::from_str(s).unwrap())
        .collect();
    assert_eq!(rows.len(), 20);
    assert_eq!(rows[0]["error"]["code"], -32700);
    assert_eq!(rows[1]["error"]["code"], -32002);
    assert_eq!(rows[5]["result"]["protocolVersion"], VERSIONS[0]);
    assert_eq!(rows[7]["result"]["tools"].as_array().unwrap().len(), 11);
    assert!(client
        .route(call(20, "simulator_reset", json!({"device":"other"})))
        .unwrap()["error"]
        .is_object());
    assert_eq!(rows[8]["result"], json!({}));
    assert_eq!(rows[9]["error"]["code"], -32601);
    for i in [10, 11, 12, 13, 16, 17, 19] {
        assert!(rows[i]["error"].is_object(), "{i}");
    }
    assert_eq!(rows[14]["result"]["isError"], true);
    assert_eq!(rows[15]["result"]["content"][0]["text"], "idle");
    assert_eq!(rows[18]["result"]["isError"], true);
    assert!(stream(&mut client, &vec![b'x'; LINE + 1][..], io::sink()).is_err());
}

fn init_repo(repo: &Path) {
    git_output(
        Command::new("/usr/bin/git")
            .current_dir(repo)
            .args(["init", "-q"]),
        "init",
    )
    .unwrap();
    stage_inputs(repo);
    fs::write(repo.join("explore-run"), "").unwrap();
}

fn stage_inputs(repo: &Path) {
    for file in [
        "ios/BradOS/a",
        "packages/functions/b",
        "scripts/otel-collector/c",
        "package.json",
        "package-lock.json",
        "tsconfig.json",
    ] {
        let path = repo.join(file);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, "{}").unwrap();
    }
    git_output(
        Command::new("/usr/bin/git")
            .current_dir(repo)
            .args(["add", "."]),
        "stage",
    )
    .unwrap();
}

#[test]
fn stdio_uses_only_its_assigned_guest() {
    let root = tempfile::tempdir().unwrap();
    let repo = root.path();
    init_repo(repo);
    let lease = integration::synthetic_lease(repo, "mcp-owner".into());
    let mut client = Client::new(lease.credential().into(), repo.into());
    let mut invoke = |request: Value| {
        let mut response = Vec::new();
        stream(
            &mut client,
            format!("{request}\n").as_bytes(),
            &mut response,
        )
        .unwrap();
        if response.is_empty() {
            return Value::Null;
        }
        let row: Value = serde_json::from_slice(&response).unwrap();
        assert!(!row.to_string().contains(lease.credential()));
        row["result"].clone()
    };
    invoke(init());
    invoke(initialized());
    let run = |tool: &str| call(1, tool, json!({}));
    assert_eq!(invoke(run("simulator_start"))["isError"], false);
    assert_eq!(invoke(run("simulator_start"))["isError"], true);
    assert_eq!(
        invoke(run("simulator_status"))["content"][0]["text"],
        "starting"
    );
    let start = Instant::now();
    while !repo.join("interactive-running").exists() {
        assert!(start.elapsed().as_secs() < 15);
        std::thread::sleep(Duration::from_millis(50));
    }
    loop {
        let result = invoke(run("simulator_inspect"));
        if result["content"][1]["type"] == "image" {
            assert!(result["content"][0]["text"]
                .as_str()
                .unwrap()
                .contains("Profile"));
            break;
        }
        assert!(start.elapsed().as_secs() < 20);
        std::thread::sleep(Duration::from_millis(100));
    }
    assert_eq!(
        invoke(run("simulator_status"))["content"][0]["text"],
        "active"
    );
    assert_eq!(
        invoke(run("simulator_inspect"))["content"][1]["mimeType"],
        "image/png"
    );
    fs::write(repo.join("package.json"), "[]").unwrap();
    git_output(
        Command::new("/usr/bin/git")
            .current_dir(repo)
            .args(["add", "package.json"]),
        "stage",
    )
    .unwrap();
    let stale = invoke(run("simulator_inspect"));
    assert!(
        stale["isError"] == true
            && stale["content"][0]["text"]
                .as_str()
                .unwrap()
                .starts_with("stale_tree.")
    );
    assert_eq!(invoke(run("simulator_stop"))["isError"], false);
    assert_eq!(
        invoke(run("simulator_status"))["content"][0]["text"],
        "idle"
    );
}

#[test]
#[ignore = "requires isolated disposable offline lab and pinned worker sandbox"]
fn sandbox_mcp() {
    let var = |key| PathBuf::from(std::env::var_os(key).unwrap());
    let lab = var("VM_LAB");
    let pool = var("VM_ROOT");
    let (mut lease, socket) = Lease::reserve().unwrap();
    lease.lab(socket, "diagnostic".into(), pool.clone());
    let work = var("VM_WORK");
    let artifacts = work.join("diagnostics");
    fs::create_dir(&artifacts).unwrap();
    let tree = std::env::var("VM_CANDIDATE_TREE").ok();
    let head = if tree.is_some() {
        Some(std::env::var("VM_CANDIDATE_HEAD").unwrap())
    } else {
        std::env::var("VM_WORKER_HEAD").ok()
    };
    let mut command = if let Some(head) = head {
        crate::factory::vm::registration::worker_command(
            &lab,
            "profile1",
            &work.join("factory-vm"),
            &work,
            1,
            1,
            &head,
            lease.credential(),
            tree.as_deref(),
        )
        .unwrap()
    } else {
        let mut command = Command::new(lab.join("codex-aarch64-apple-darwin"));
        command
            .current_dir(&work)
            .env_clear()
            .env("HOME", std::env::var_os("HOME").unwrap())
            .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
            .env("CODEX_HOME", lab.join("profile1"))
            .env(ENV, lease.credential())
            .args(["sandbox", "-P", "code", "--", "./factory-vm", "--mcp"]);
        command
    };
    command.stdin(Stdio::piped()).stdout(Stdio::piped());
    let (mut child, group) = crate::runner::spawn_in_process_group(&mut command).unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut send = |request: Value| {
        writeln!(input, "{request}").unwrap();
        input.flush().unwrap();
        if request.get("id").is_none() {
            return Value::Null;
        }
        let mut line = String::new();
        output.read_line(&mut line).unwrap();
        let response: Value = serde_json::from_str(&line).unwrap();
        assert!(response["id"] == request["id"] && response["error"].is_null());
        response["result"].clone()
    };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        run_mcp_canary(&mut send, &artifacts);
    }));
    // Revoke only this test lease and close the transport even if a UI
    // assertion failed. Await broker-side deletion before returning.
    drop(input);
    drop(lease);
    let cleanup = Instant::now();
    let status = loop {
        if let Some(status) = child.try_wait().unwrap() {
            break Some(status);
        }
        if cleanup.elapsed() >= Duration::from_secs(35) {
            crate::runner::terminate_process_group(&mut child, group, Duration::from_secs(2));
            break None;
        }
        thread::sleep(Duration::from_millis(100));
    };
    let clean = || {
        ["factory-qa-1", "factory-qa-2"].iter().all(|slot| {
            pool.join("vms/vms")
                .join(slot)
                .try_exists()
                .is_ok_and(|exists| !exists)
        })
    };
    while !clean() && cleanup.elapsed() < Duration::from_secs(45) {
        thread::sleep(Duration::from_millis(100));
    }
    if !clean() {
        eprintln!("Isolated canary guest deletion unconfirmed after cleanup timeout");
    }
    if let Err(panic) = result {
        std::panic::resume_unwind(panic);
    }
    assert!(
        status.is_some_and(|status| status.success()),
        "canary client did not exit cleanly"
    );
    assert!(clean(), "canary left a disposable guest");
}

fn run_mcp_canary(mut send: impl FnMut(Value) -> Value, artifacts: &Path) {
    let start = Instant::now();
    assert!(send(init())["capabilities"]["tools"].is_object());
    send(initialized());
    let list = send(rpc("tools/list"));
    assert_eq!(list["tools"].as_array().unwrap().len(), 11);
    assert_eq!(
        send(call(3, "simulator_start", json!({})))["isError"],
        false
    );
    let check = |result: &Value, label: &str| {
        assert_eq!(result["isError"], false);
        assert!(
            has_label(result, label),
            "expected {label} in the observed screen"
        );
        let png = STANDARD
            .decode(result["content"][1]["data"].as_str().unwrap())
            .unwrap();
        assert!(png.starts_with(b"\x89PNG\r\n\x1a\n") && png.len() > 1000);
    };
    let (profile, expected_tap, pixel) = loop {
        assert!(start.elapsed().as_secs() < 1080);
        std::thread::sleep(Duration::from_secs(8));
        let frame = send(call(4, "simulator_inspect", json!({})));
        if frame["content"][1]["type"] == "image" {
            check(&frame, "Profile");
            let mut rows = frame["content"][0]["text"]
                .as_str()
                .unwrap()
                .lines()
                .skip(1)
                .map(|line| serde_json::from_str::<Value>(line).unwrap());
            let header = rows.next().unwrap();
            assert_eq!(header["frame"], 0);
            let mut candidates =
                rows.filter(|row| row["role"] == "button" && row["label"] == "Profile");
            let profile = candidates.next().unwrap();
            assert!(candidates.next().is_none() && profile["enabled"] == true);
            let bounds = profile["bounds"].as_array().unwrap();
            assert_eq!(bounds.len(), 4);
            for (i, axis) in ["width", "height"].iter().enumerate() {
                let length = bounds[i + 2].as_u64().unwrap();
                assert!(
                    length > 0
                        && bounds[i].as_u64().unwrap() + length <= header[*axis].as_u64().unwrap()
                );
            }
            let image = STANDARD
                .decode(frame["content"][1]["data"].as_str().unwrap())
                .unwrap();
            assert_eq!(
                u32::from_be_bytes(image[16..20].try_into().unwrap()),
                header["width"].as_u64().unwrap() as u32
            );
            assert_eq!(
                u32::from_be_bytes(image[20..24].try_into().unwrap()),
                header["height"].as_u64().unwrap() as u32
            );
            fs::write(artifacts.join("initial.png"), image).unwrap();
            fs::write(artifacts.join("profile.json"), profile.to_string()).unwrap();
            let dimensions = ["width", "height"].map(|axis| header[axis].as_f64().unwrap());
            let center = [0, 1].map(|i| {
                (bounds[i].as_f64().unwrap() + bounds[i + 2].as_f64().unwrap() / 2.0)
                    / dimensions[i]
            });
            let pixel = dimensions.map(|dimension| 1.0 / dimension);
            break (profile["id"].as_str().unwrap().to_owned(), center, pixel);
        }
        assert_ne!(
            send(call(5, "simulator_status", json!({})))["content"][0]["text"],
            "ended"
        );
    };
    eprintln!("MCP first frame after {}ms", start.elapsed().as_millis());
    let step = Instant::now();
    let mut result = send(call(
        6,
        "simulator_tap_id",
        json!({"frame":0,"label":&profile}),
    ));
    let record = |frame: &Value, stem: &str| {
        if let Some(tree) = frame["content"][0]["text"].as_str() {
            fs::write(artifacts.join(format!("{stem}.txt")), tree).unwrap();
        }
        if let Some(png) = frame["content"][1]["data"].as_str() {
            fs::write(
                artifacts.join(format!("{stem}.png")),
                STANDARD.decode(png).unwrap(),
            )
            .unwrap();
        }
    };
    record(&result, "profile-tap");
    let tap = result["content"][0]["text"]
        .as_str()
        .unwrap()
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .find_map(|row| row.get("tapPoint").cloned())
        .expect("tap_id did not report its resolved coordinate");
    assert_eq!(tap["frame"], 0);
    for (i, axis) in ["x", "y"].iter().enumerate() {
        assert!((tap[*axis].as_f64().unwrap() - expected_tap[i]).abs() <= pixel[i]);
    }
    let tap_observation = result["structuredContent"]["observation"].clone();
    let mut inspections = 0;
    // Allow a delayed transition to become observable. The tap above is the
    // only input. An unchanged screen through this window fails the canary.
    while result["isError"] == false
        && !has_label(&result, "Strava")
        && step.elapsed() < Duration::from_secs(12)
    {
        std::thread::sleep(Duration::from_millis(300));
        result = send(call(8, "simulator_inspect", json!({})));
        inspections += 1;
        record(&result, &format!("profile-inspect-{inspections}"));
    }
    eprintln!("MCP Profile tap observation={tap_observation} passive_inspections={inspections}");
    check(&result, "Strava");
    eprintln!("MCP Profile tap after {}ms", step.elapsed().as_millis());
    let old_frame = result["content"][0]["text"]
        .as_str()
        .unwrap()
        .lines()
        .next()
        .unwrap()
        .strip_prefix("Diagnostic frame ")
        .unwrap()
        .parse::<u32>()
        .unwrap();
    let reset_started = Instant::now();
    let clean = send(call(9, "simulator_reset", json!({})));
    check(&clean, "Today");
    let hierarchy = clean["content"][0]["text"].as_str().unwrap();
    assert!(hierarchy.starts_with(&format!("Diagnostic frame {}\n", old_frame + 1)));
    assert!(!has_label(&clean, "Strava"));
    eprintln!(
        "MCP clean scenario after {}ms",
        reset_started.elapsed().as_millis()
    );
    let stale = send(call(
        10,
        "simulator_tap_at",
        json!({"frame":old_frame,"x":0.5,"y":0.5}),
    ));
    assert_eq!(stale["isError"], true);
    let stale_id = send(call(
        12,
        "simulator_tap_id",
        json!({"frame":0,"label":&profile}),
    ));
    assert_eq!(stale_id["isError"], true);
    check(&send(call(11, "simulator_inspect", json!({}))), "Today");
    assert_eq!(send(call(7, "simulator_stop", json!({})))["isError"], false);
}

#[test]
fn assigned_startup_keeps_polling_one_guest_until_the_first_frame() {
    let (_dir, assignment) = checkout::tests::job();
    let root = assignment.root.clone();
    stage_inputs(&root.join("worktree"));
    fs::write(root.join("explore-run"), "").unwrap();
    let lease = integration::synthetic_lease(&root, "assigned".into());
    let mut client = Client::new(lease.credential().into(), root.clone());
    client.assignment = Some((assignment, File::open(&root).unwrap()));
    assert_eq!(
        client.call("simulator_start", json!({})).unwrap()["content"][0]["text"],
        "starting"
    );
    let s = client.active.as_mut().unwrap();
    let pending = s.wait_for_startup(Some(Instant::now()), || false).unwrap();
    assert_eq!(pending["isError"], false);
    assert!(pending["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("simulator_inspect"));
    // A startup probe can fail while the guest is still building.
    s.probe = Some(thread::spawn(|| Err(Error::other("private diagnostic"))));
    let mut call = |op| client.call(op, json!({})).unwrap();
    let retry = call("simulator_inspect");
    assert!(retry["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("simulator_status"));
    assert!(!retry.to_string().contains("private diagnostic"));
    assert_eq!(call("simulator_status")["content"][0]["text"], "starting");
    let inspect = call("simulator_inspect");
    assert_eq!(inspect["content"][1]["type"], "image", "{inspect}");
    assert_eq!(call("simulator_status")["content"][0]["text"], "active");
    assert_eq!(call("simulator_stop")["content"][0]["text"], "closed");
    let ops = fs::read_to_string(root.join("operations")).unwrap();
    assert_eq!(ops.matches("clone ").count(), 1);
    assert_eq!(ops.matches("--guest-step 0").count(), 1);
}

#[test]
fn separate_connections_cannot_retarget_or_close_a_peer() {
    let root = tempfile::tempdir().unwrap();
    let repo = root.path();
    fs::write(repo.join("explore-run"), "").unwrap();
    integration::synthetic_guest(repo);
    let reserve = |owner: &str| {
        let (mut lease, socket) = Lease::reserve().unwrap();
        lease.lab(socket, owner.into(), repo.into());
        let checkout = repo.join(owner);
        fs::create_dir(&checkout).unwrap();
        init_repo(&checkout);
        let mut client = Client::new(lease.credential().into(), checkout);
        client.route(init());
        client.route(initialized());
        assert_eq!(
            client.route(call(1, "simulator_start", json!({}))).unwrap()["result"]["isError"],
            false
        );
        (lease, client)
    };
    let (_alice, mut a) = reserve("alice");
    let (_bob, mut b) = reserve("bob");
    let a_dir = a.active.as_ref().unwrap().dir.clone();
    let b_dir = b.active.as_ref().unwrap().dir.clone();
    assert_ne!(a_dir, b_dir);
    let start = Instant::now();
    let ready = |client: &mut Client| loop {
        let result = client
            .route(call(2, "simulator_inspect", json!({})))
            .unwrap();
        if result["result"]["content"][1]["type"] == "image" {
            break;
        }
        assert!(start.elapsed().as_secs() < 25);
        thread::sleep(Duration::from_millis(100));
    };
    ready(&mut a);
    ready(&mut b);
    let session = fs::read_to_string(a_dir.join("session")).unwrap();
    assert_ne!(session, fs::read_to_string(b_dir.join("session")).unwrap());
    assert!(b
        .route(call(3, "simulator_stop", json!({"session":session})))
        .unwrap()["error"]
        .is_object());
    drop(a);
    assert!(!a_dir.exists());
    ready(&mut b);
    assert!(b_dir.join("frame-1.png").exists());
    drop(b);
    assert!(!b_dir.exists());
}

#[test]
fn inactive_worker_reports_end_without_revealing_local_errors() {
    let root = tempfile::tempdir().unwrap();
    let mut client = Client::new("unknown".into(), root.path().into());
    client.call("simulator_start", json!({})).unwrap();
    let start = Instant::now();
    while !client.active.as_ref().unwrap().worker.is_finished() {
        assert!(start.elapsed().as_secs() < 4);
        thread::sleep(Duration::from_millis(10));
    }
    let reply = client.call("simulator_status", json!({})).unwrap();
    assert_eq!(reply["content"][0]["text"], "ended");
    let ended = client
        .active
        .as_ref()
        .unwrap()
        .wait_for_startup(Some(Instant::now()), || false)
        .unwrap();
    assert_eq!(ended["isError"], true);
    assert!(ended["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("ended"));
    assert_eq!(
        client.call("simulator_stop", json!({})).unwrap()["isError"],
        false
    );
}

#[test]
fn only_authenticated_stop_markers_reach_a_worker() {
    for code in ["vm_expired", "vm_revoked", "vm_checkpoint", "vm_budget"] {
        assert_eq!(
            checkpoint(&Error::other(format!("{code} run=1 remaining_s=99 secret"))),
            Some(code)
        );
    }
    for message in [
        "vm_revoked",
        "prefix vm_budget run=2",
        "vm_expired_now run=2",
        "configuration error",
    ] {
        assert!(checkpoint(&Error::other(message)).is_none());
    }
    let root = tempfile::tempdir().unwrap();
    let mut client = Client::new("unknown".into(), root.path().into());
    client.call("simulator_start", json!({})).unwrap();
    client
        .active
        .as_ref()
        .unwrap()
        .reason
        .set("vm_budget")
        .unwrap();
    let stopped = client.call("simulator_inspect", json!({})).unwrap();
    assert_eq!(stopped["isError"], true);
    assert!(stopped["content"][0]["text"]
        .as_str()
        .unwrap()
        .starts_with("vm_budget."));
}

#[test]
fn assigned_client_checks_checkout_at_first_use_and_again_before_actions() {
    let (_dir, assignment) = checkout::tests::job();
    let root = assignment.root.clone();
    let mut client = Client::new("unused".into(), root.clone());
    client.assignment = Some((assignment, File::open(&root).unwrap()));
    client.verify_checkout().unwrap();
    assert_eq!(client.repo, root.join("worktree"));
    client.verify_checkout().unwrap();
    fs::rename(&client.repo, root.join("moved")).unwrap();
    let denied = client.call("simulator_inspect", json!({})).unwrap();
    assert!(denied["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("checkout_mismatch"));
    assert!(super::super::assigned("1", "1", "invalid", "0", "0", None).is_err());
}

#[test]
fn candidate_relay_uses_pinned_tree_and_separate_scratch() {
    use std::os::unix::fs::DirBuilderExt;
    let (_dir, assignment) = checkout::tests::job();
    let root = assignment.root.clone();
    let scratch = root.join("scratch");
    fs::DirBuilder::new().mode(0o700).create(&scratch).unwrap();
    let repo = root.join("worktree");
    let tree = String::from_utf8(
        git_output(
            checkout::pinned_git(&repo).args(["rev-parse", "HEAD^{tree}"]),
            "test tree",
        )
        .unwrap(),
    )
    .unwrap();
    let mut client = Client::new("unused".into(), root.clone());
    client.assignment = Some((assignment, File::open(&root).unwrap()));
    client.candidate = Some(checkout::Candidate::new(&root, tree.trim()).unwrap());
    assert_eq!(
        client.call("simulator_start", json!({})).unwrap()["isError"],
        false
    );
    let active = client.active.as_ref().unwrap();
    assert_eq!(active.pinned_tree.as_deref(), Some(tree.trim()));
    assert_eq!(active._root.path().parent(), Some(scratch.as_path()));
    fs::write(repo.join("replacement"), "mutated").unwrap();
    git_output(
        checkout::pinned_git(&repo).args(["add", "replacement"]),
        "test mutation",
    )
    .unwrap();
    let denied = client.call("simulator_inspect", json!({})).unwrap();
    assert_eq!(denied["isError"], true);
    assert!(denied["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("checkout_mismatch"));
}

mod full_lab;
