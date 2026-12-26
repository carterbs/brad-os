//! Synthetic Jev transport for a disposable Meals UI journey. The app API,
//! Jev client and validation, operation resolver and Firestore stay real.
use super::*;
use serde_json::{json, Value};
use std::net::{SocketAddr, TcpListener};

pub(super) fn configure(api: &mut Command) -> io::Result<Option<Server>> {
    let mut service = None;
    install(
        api,
        &fs::read_to_string("Journey/Checks/Journey.swift")?,
        || {
            let listener = listen()?;
            let endpoint = listener.endpoint;
            service = Some(listener);
            Ok(endpoint)
        },
    )?;
    Ok(service)
}

fn install(
    api: &mut Command,
    journey: &str,
    start: impl FnOnce() -> io::Result<SocketAddr>,
) -> io::Result<()> {
    if !journey.lines().any(|line| line == "// factory-vm: Meals") {
        return Ok(());
    }
    // The assigned source has a hard-coded HTTPS endpoint. Redirect only the
    // synthetic credential in this guest API process, without editing its tree.
    let endpoint = start()?;
    let preload = format!(
        r#"
const original = globalThis.fetch;
globalThis.fetch = (url, options) => {{
  if (url !== 'https://api.typesafe.ai/v1/systemone') return original(url, options);
  if (options.headers.Authorization !== 'Bearer factory-offline') throw new Error('expected synthetic Jev credential');
  return original('http://{endpoint}/v1/systemone', {{...options, redirect: 'error'}});
}};
"#
    );
    api.env("TYPESAFE_API_KEY", "factory-offline").env(
        "NODE_OPTIONS",
        format!(
            "--import=data:text/javascript;base64,{}",
            STANDARD.encode(preload)
        ),
    );
    Ok(())
}

pub(super) struct Server {
    endpoint: SocketAddr,
    stop: std::sync::mpsc::Sender<()>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.stop.send(());
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

fn listen() -> io::Result<Server> {
    let listener = TcpListener::bind(("127.0.0.1", 0))?;
    let endpoint = listener.local_addr()?;
    listener.set_nonblocking(true)?;
    let (stop, receiver) = std::sync::mpsc::channel();
    let worker = std::thread::Builder::new()
        .name("synthetic-jev".into())
        .spawn(move || {
            while matches!(
                receiver.try_recv(),
                Err(std::sync::mpsc::TryRecvError::Empty)
            ) {
                match listener.accept() {
                    Ok((client, _)) => {
                        let timeout = Some(Duration::from_secs(3));
                        if client.set_nonblocking(false).is_ok()
                            && client.set_read_timeout(timeout).is_ok()
                            && client.set_write_timeout(timeout).is_ok()
                        {
                            let _ = serve(&client, &client);
                        }
                    }
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                        if !matches!(
                            receiver.recv_timeout(Duration::from_millis(25)),
                            Err(std::sync::mpsc::RecvTimeoutError::Timeout)
                        ) {
                            break;
                        }
                    }
                    Err(_) => break,
                }
            }
        })?;
    Ok(Server {
        endpoint,
        stop,
        worker: Some(worker),
    })
}

// This listener is inside one disposable guest, for one client. Node fetch
// sends Content-Length for the JSON string produced by the real adapter.
fn serve(input: impl Read, mut client: impl Write) -> io::Result<()> {
    let mut reader = io::BufReader::new(input.take(160_000));
    use std::io::BufRead;
    let mut headers = reader.by_ref().lines();
    let valid = headers.next().transpose()?.as_deref() == Some("POST /v1/systemone HTTP/1.1");
    let mut length = None;
    let mut authorized = false;
    for line in headers {
        let line = line?;
        if line.is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':') {
            if name.eq_ignore_ascii_case("authorization") {
                authorized = value.trim() == "Bearer factory-offline"
            }
            if name.eq_ignore_ascii_case("content-length") {
                length = value.trim().parse::<u64>().ok()
            }
        }
    }
    let reply = if valid && authorized {
        let mut body = Vec::new();
        reader
            .take(length.unwrap_or_default())
            .read_to_end(&mut body)?;
        serde_json::from_slice(&body)
            .ok()
            .and_then(|data| answers(&data))
    } else {
        None
    };
    let (status, data) = match reply {
        Some(data) => ("200 OK", data.to_string()),
        None => ("400 Bad Request", "{}".to_string()),
    };
    write!(client,"HTTP/1.1 {status}\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{data}",data.len())
}

// Reconstruct the exact labels generated by MealPlanAction.swift. This is
// only a queue fixture. Never guess at freeform intent or stale slot names.
fn actions(state: &Value) -> Option<Vec<&'static str>> {
    let mut pending = state["latest_request"].as_str()?;
    let rows = state["current_plan"].as_array()?;
    let mut actions = vec!["preserve"; rows.len()];
    for (verb, suffix, action) in [
        ("Swap ", " for something different.", "replace"),
        ("Remove ", " from the plan.", "clear"),
    ] {
        let Some(mut rest) = pending.strip_prefix(verb) else {
            continue;
        };
        loop {
            let (index, remaining) = rows.iter().enumerate().find_map(|(index, row)| {
                let (slot, name) = row.as_str()?.split_once(": ")?;
                let (day, kind) = slot.split_once(" family ")?;
                let label = format!("{day} {kind} ({name})");
                rest.strip_prefix(&label).map(|after| (index, after))
            })?;
            if actions[index] != "preserve" {
                return None;
            }
            actions[index] = action;
            if let Some(next) = remaining.strip_prefix(" and ") {
                rest = next;
            } else {
                let after = remaining.strip_prefix(suffix)?;
                pending = if after.is_empty() {
                    ""
                } else {
                    after.strip_prefix(' ')?
                };
                break;
            }
        }
    }
    (pending.is_empty() && actions.iter().any(|a| *a != "preserve")).then_some(actions)
}

fn answers(request: &Value) -> Option<Value> {
    let model = request["model"].as_str()?.strip_prefix("jev-")?;
    let targets = actions(&request["state"])?;
    let mut results = serde_json::Map::new();
    for (id, q) in request["questions"].as_object()? {
        if q["type"] != "choice" {
            return None;
        }
        let options = q["criteria"].as_object()?;
        let choice = match id.as_str() {
            "request" => "edit",
            "transfer_pattern" => "ordinary",
            "scope_review" => "correct",
            "requirements" => "satisfied",
            "meal" => options
                .keys()
                .find(|key| key.starts_with("meal_"))?
                .as_str(),
            x if x.starts_with("scope_") => *targets.get(x[6..].parse::<usize>().ok()?)?,
            x if x.starts_with("rejection_") => "available",
            x if x.starts_with("fit_") => "fits",
            x if x.starts_with("family_") => "distinct",
            x if x.starts_with("clear_")
                && targets.get(x[6..].parse::<usize>().ok()?) == Some(&"clear") =>
            {
                "explicitly_unneeded"
            }
            _ => return None,
        };
        if !options.contains_key(choice) {
            return None;
        }
        let probabilities = options
            .keys()
            .map(|key| (key.clone(), json!(u8::from(key == choice))))
            .collect::<serde_json::Map<_, _>>();
        results.insert(
            id.clone(),
            json!({"type":"choice","choice":choice,"probabilities":probabilities,"confidence":1}),
        );
    }
    Some(json!({"model":format!("jev-{model}"),"answers":results}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn synthetic_meals_listener_drops_at_scenario_end() {
        let server = listen().unwrap();
        let endpoint = server.endpoint;
        let mut client = std::net::TcpStream::connect(endpoint).unwrap();
        client
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        client.write_all(b"GET / HTTP/1.1\r\n\r\n").unwrap();
        client.shutdown(std::net::Shutdown::Write).unwrap();
        let mut response = String::new();
        client.read_to_string(&mut response).unwrap();
        assert!(response.starts_with("HTTP/1.1 400 Bad Request"));
        drop(server);
        assert!(std::net::TcpStream::connect(endpoint).is_err());
    }

    fn body() -> Value {
        let mut body = json!({
            "model":"jev-1.13.0",
            "state":{
                "latest_request":"Swap Monday breakfast (Factory QA Oats) for something different. Remove Friday lunch (Factory QA Rice) from the plan.",
                "current_plan":["Monday family breakfast: Factory QA Oats","Friday family lunch: Factory QA Rice","Tuesday family dinner: Factory QA Noodles"]
            },
            "questions":{}
        });
        for (id, choice) in [
            ("request", "edit"),
            ("transfer_pattern", "ordinary"),
            ("scope_0", "replace"),
            ("scope_1", "clear"),
            ("scope_2", "preserve"),
            ("scope_review", "correct"),
            ("rejection_4", "available"),
            ("fit_0_4", "fits"),
            ("family_0", "distinct"),
            ("clear_1", "explicitly_unneeded"),
            ("requirements", "satisfied"),
            ("meal", "meal_4"),
        ] {
            body["questions"][id] = json!({"type":"choice","criteria":{(choice):"offered"}});
        }
        body["questions"]["scope_0"]["criteria"]["preserve"] = json!("preserve");
        body
    }

    #[test]
    fn matches_the_actual_named_slots_and_only_the_offered_choices() {
        let request = body();
        let reply = answers(&request).unwrap();
        assert_eq!(reply["model"], request["model"]);
        assert_eq!(
            reply["answers"]["scope_0"]["probabilities"],
            json!({"replace":1,"preserve":0})
        );
        assert_eq!(reply["answers"]["scope_1"]["choice"], "clear");
        assert_eq!(reply["answers"]["scope_2"]["choice"], "preserve");
        assert_eq!(reply["answers"]["meal"]["choice"], "meal_4");
        for (path, bad) in [
            ("/state/latest_request", json!("Change everything")),
            (
                "/state/current_plan/1",
                json!("Friday family lunch: Factory QA Other"),
            ),
            ("/questions/scope_1/criteria", json!({"preserve":"only"})),
            ("/questions/meal/type", json!("noul")),
            ("/questions/meal/criteria", json!({})),
            ("/model", json!("unknown")),
        ] {
            let mut bad_request = request.clone();
            *bad_request.pointer_mut(path).unwrap() = bad;
            assert!(answers(&bad_request).is_none(), "{path}");
        }
        let mut unknown = request;
        unknown["questions"]["future"] = json!({"type":"choice","criteria":{"yes":"yes"}});
        assert!(answers(&unknown).is_none());
    }

    #[test]
    fn follows_the_ios_queue_without_assuming_fixed_slot_positions() {
        let mut request = body();
        request["state"]["latest_request"]=json!("Remove Tuesday dinner (Factory QA Noodles) and Monday breakfast (Factory QA Oats) from the plan.");
        request["questions"] =
            json!({"scope_0":{"type":"choice","criteria":{"clear":"clear","preserve":"retain"}}});
        assert_eq!(
            answers(&request).unwrap()["answers"]["scope_0"]["choice"],
            "clear"
        );
        request["state"]["latest_request"] =
            json!("Swap Tuesday dinner (Factory QA Noodles) for something different.");
        assert_eq!(
            answers(&request).unwrap()["answers"]["scope_0"]["choice"],
            "preserve"
        );
        for text in [
            "Remove Tuesday dinner (Factory QA Noodles) from the plan. Also finalize it.",
            "Swap Tuesday dinner (Factory QA Noodles) for something different. Remove Tuesday dinner (Factory QA Noodles) from the plan.",
            "Remove Tuesday dinner (Factory QA Oats) from the plan."
        ] {
            request["state"]["latest_request"]=json!(text);
            assert!(answers(&request).is_none());
        }
    }

    #[test]
    fn unsupported_http_requests_cannot_reach_the_critique_double() {
        let data = body().to_string();
        let length = data.len().to_string();
        for (request, size) in [
            ("GET /v1/systemone", length.as_str()),
            ("POST /unexpected", length.as_str()),
            ("POST /v1/systemone", "bad"),
            ("POST /v1/systemone", "0"),
        ] {
            let input=format!("{request} HTTP/1.1\r\nAuthorization: Bearer factory-offline\r\nContent-Length: {size}\r\n\r\n{data}");
            let mut output = Vec::new();
            serve(input.as_bytes(), &mut output).unwrap();
            let response = String::from_utf8(output).unwrap();
            assert!(response.starts_with("HTTP/1.1 400 Bad Request"));
            assert!(response.ends_with("\r\n\r\n{}"));
        }
    }

    #[test]
    fn failed_listener_setup_leaves_the_api_unchanged() {
        let mut program = Command::new("node");
        let result = install(&mut program, "// factory-vm: Meals", || {
            Err(io::ErrorKind::AddrInUse.into())
        });
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::AddrInUse);
        assert_eq!(program.get_envs().count(), 0);
    }

    #[test]
    fn fixture_is_opt_in_and_loopback_only() {
        let mut program = Command::new("node");
        install(&mut program, "// factory-vm: Meals preview", || panic!()).unwrap();
        assert_eq!(program.get_envs().count(), 0);
        install(
            &mut program,
            "// factory-vm: BradOSTests\n// factory-vm: Meals\n",
            || Ok(([127, 0, 0, 1], 18665).into()),
        )
        .unwrap();
        assert!(program.get_envs().any(|(k, _)| k == "TYPESAFE_API_KEY"));
        let preload = program
            .get_envs()
            .find(|(k, _)| *k == "NODE_OPTIONS")
            .unwrap()
            .1
            .unwrap()
            .to_str()
            .unwrap();
        let module = STANDARD
            .decode(
                preload
                    .strip_prefix("--import=data:text/javascript;base64,")
                    .unwrap(),
            )
            .unwrap();
        let source = String::from_utf8(module).unwrap();
        assert!(source.contains("http://127.0.0.1:18665/v1/systemone"));
        assert!(source.contains("redirect: 'error'"));
        assert!(source.contains("https://api.typesafe.ai/v1/systemone"));
        let request = body().to_string();
        for (auth, data, expected) in [
            ("Bearer factory-offline", request.as_str(), "200 OK"),
            ("Bearer wrong", request.as_str(), "400 Bad Request"),
            ("Bearer factory-offline", "{}", "400 Bad Request"),
        ] {
            let input=format!("POST /v1/systemone HTTP/1.1\r\nAuthorization: {auth}\r\nContent-Length: {}\r\n\r\n{data}",data.len());
            let mut output = Vec::new();
            serve(input.as_bytes(), &mut output).unwrap();
            let reply = String::from_utf8(output).unwrap();
            assert!(reply.starts_with(&format!("HTTP/1.1 {expected}")));
            assert!(!reply.contains("Factory QA"));
            assert!(!reply.contains("Bearer"));
        }
    }
}
