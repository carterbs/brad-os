//! Opt-in, synthetic guest fixtures. Only fixed loopback services are reachable.
use super::*;
use serde_json::{json, Value};

const MARKER: &str = "// factory-vm: Fixture";
const API: &str = "http://127.0.0.1:18221/api/dev";
const DOCUMENTS: &str =
    "http://127.0.0.1:18223/v1/projects/demo-brad-factory/databases/(default)/documents";

#[derive(Deserialize)]
#[serde(deny_unknown_fields, tag = "kind", rename_all = "snake_case")]
pub(super) enum Fixture {
    Workout {
        id: String,
        sets: Vec<String>,
        working: usize,
    },
    Health {
        score: u8,
    },
}

pub(super) fn read(source: &str) -> io::Result<Option<Fixture>> {
    let mut declarations = source
        .lines()
        .filter_map(|line| line.trim_start().strip_prefix(MARKER));
    let Some(value) = declarations.next() else {
        return Ok(None);
    };
    require(declarations.next().is_none(), "duplicate fixture directive")?;
    let fixture: Fixture =
        serde_json::from_str(value).map_err(|_| Error::other("invalid fixture schema"))?;
    match &fixture {
        Fixture::Health { score } => require(*score <= 100, "invalid recovery score")?,
        Fixture::Workout { id, sets, working } => {
            let valid = |id: &str| {
                (1..=64).contains(&id.len())
                    && id
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
            };
            require(
                valid(id)
                    && sets.iter().all(|s| valid(s))
                    && (1..=32).contains(working)
                    && sets.len() == *working
                    && sets.iter().collect::<std::collections::BTreeSet<_>>().len() == *working,
                "expected unique workout set IDs matching working count, excluding warmups",
            )?;
        }
    }
    Ok(Some(fixture))
}

impl Fixture {
    pub(super) fn seed(
        &self,
        mut send: impl FnMut(&str, &str, Value) -> io::Result<Value>,
    ) -> io::Result<()> {
        match self {
            Self::Health { score } => {
                let recovery = json!({
                    "date": "2026-02-09", "hrvMs": 42, "hrvVsBaseline": 16.7,
                    "rhrBpm": 52, "rhrVsBaseline": -3, "sleepHours": 7.8,
                    "sleepEfficiency": 92, "deepSleepPercent": 18,
                    "score": score, "state": "ready", "source": "healthkit"
                });
                let result = send(
                    "POST",
                    &format!("{API}/health-sync/sync"),
                    json!({"recovery":recovery}),
                )?;
                require(result["success"] == true, "health seed rejected")?;
                let result = send(
                    "GET",
                    &format!("{API}/health-sync/recovery?date=2026-02-09"),
                    Value::Null,
                )?;
                require(
                    result["success"] == true
                        && ["date", "score", "hrvMs", "rhrBpm"]
                            .iter()
                            .all(|key| result["data"][key] == recovery[key]),
                    "health GET incompatible with fixture",
                )
            }
            Self::Workout { id, sets, working } => {
                let fields = json!({
                    "mesocycle_id":{"stringValue":"qa-cycle"},
                    "plan_day_id":{"stringValue":"qa-day"},
                    "scheduled_date":{"stringValue":"2026-02-09"},
                    "week_number":{"integerValue":"1"},
                    "status":{"stringValue":"in_progress"},
                    "started_at":{"stringValue":"2026-02-09T12:00:00.000Z"}
                });
                send(
                    "PATCH",
                    &format!("{DOCUMENTS}/dev_workouts/{id}?currentDocument.exists=false"),
                    json!({"fields":fields}),
                )?;
                for (index, set) in sets.iter().enumerate() {
                    let fields = json!({
                        "workout_id":{"stringValue":id},
                        "exercise_id":{"stringValue":"qa-lift"},
                        "set_number":{"integerValue":(index+1).to_string()},
                        "target_weight":{"integerValue":"100"},
                        "target_reps":{"integerValue":"8"},
                        "status":{"stringValue":"pending"},
                        "actual_weight":{"nullValue":null},
                        "actual_reps":{"nullValue":null}
                    });
                    send(
                        "PATCH",
                        &format!("{DOCUMENTS}/dev_workout_sets/{set}?currentDocument.exists=false"),
                        json!({"fields":fields}),
                    )?;
                }
                let result = send("GET", &format!("{API}/workouts/{id}"), Value::Null)?;
                let exercise = &result["data"]["exercises"][0];
                require(
                    result["success"] == true
                        && result["data"]["id"] == *id
                        && exercise["exercise_id"] == "qa-lift"
                        && exercise["total_sets"] == *working
                        && exercise["sets"].as_array().is_some_and(|rows| {
                            rows.len() == *working
                                && rows
                                    .iter()
                                    .zip(sets)
                                    .all(|(row, set)| row["workout_id"] == *id && row["id"] == *set)
                        }),
                    "workout GET incompatible with expected working set IDs",
                )
            }
        }
    }
}

pub(super) fn request(method: &str, url: &str, body: Value) -> io::Result<Value> {
    let mut curl = Command::new("/usr/bin/curl");
    curl.args([
        "-q",
        "--noproxy",
        "*",
        "--max-time",
        "45",
        "-fs",
        "-X",
        method,
    ]);
    if !body.is_null() {
        curl.args([
            "-H",
            "Content-Type: application/json",
            "--data-binary",
            &body.to_string(),
        ]);
    }
    let bytes =
        output(curl.arg(url)).map_err(|_| Error::other("synthetic fixture request failed"))?;
    Ok(serde_json::from_slice(&bytes)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn loopback_transport_checks_status_and_json_for_both_methods() {
        use std::net::TcpListener;
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/fixture", server.local_addr().unwrap());
        std::thread::scope(|scope| {
            scope.spawn(|| {
                for (method, status, body) in [
                    ("PATCH", "200 OK", "{}"),
                    ("GET", "200 OK", "[]"),
                    ("GET", "404 Not Found", "{}"),
                    ("GET", "200 OK", "invalid"),
                ] {
                    let (mut stream, _) = server.accept().unwrap();
                    stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
                    let mut request = Vec::new();
                    let suffix = if method == "PATCH" { "\r\n\r\n{}" } else { "\r\n\r\n" };
                    while !request.ends_with(suffix.as_bytes()) {
                        let mut byte = [0];
                        stream.read_exact(&mut byte).unwrap();
                        request.push(byte[0]);
                    }
                    assert!(request.starts_with(format!("{method} /fixture ").as_bytes()));
                    write!(stream, "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
                }
            });
            assert_eq!(request("PATCH", &url, json!({})).unwrap(), json!({}));
            assert_eq!(request("GET", &url, Value::Null).unwrap(), json!([]));
            assert!(request("GET", &url, Value::Null).is_err());
            assert!(request("GET", &url, Value::Null).is_err());
        });
    }

    fn parse(body: &str) -> io::Result<Fixture> {
        read(&format!("{MARKER} {body}"))?.ok_or(Error::other("missing fixture"))
    }

    #[test]
    fn reject_bad_declarations_before_admission() {
        assert!(read("import XCTest").unwrap().is_none());
        for body in [
            "",
            "{}",
            r#"{"kind":"health","score":101}"#,
            r#"{"kind":"health","score":70,"url":"private"}"#,
            r#"{"kind":"workout","id":"a","sets":[],"working":0}"#,
            r#"{"kind":"workout","id":"../a","sets":["b"],"working":1}"#,
            r#"{"kind":"workout","id":"a","sets":["b","b"],"working":2}"#,
            r#"{"kind":"workout","id":"a","sets":["b","c","d"],"working":5}"#,
            "{\"kind\":\"health\",\"score\":60}\n// factory-vm: Fixture {}",
        ] {
            assert!(parse(body).is_err());
        }
    }

    #[test]
    fn warmups_never_count_as_working_sets() {
        let scenario =
            parse(r#"{"kind":"workout","id":"lift","sets":["a","b","c"],"working":3}"#).unwrap();
        let row = |id: &str| json!({"workout_id":"lift","id":id});
        let mut response = json!({"success":true,"data":{"id":"lift","exercises":[{"exercise_id":"qa-lift","total_sets":3,"sets":[row("a"),row("b"),row("c")],"warmup_sets":[{},{}]}]}});
        let mut writes = 0;
        scenario
            .seed(|method, url, body| {
                if method == "GET" {
                    assert_eq!(url, format!("{API}/workouts/lift"));
                    return Ok(response.clone());
                }
                assert!(url.starts_with(DOCUMENTS));
                assert!(body["fields"].is_object());
                writes += 1;
                Ok(json!({}))
            })
            .unwrap();
        assert_eq!(writes, 4);
        for bad in [
            json!(null),
            json!([]),
            json!([row("a"), row("b"), row("wrong")]),
            json!([row("a"), row("b"), row("c"), row("d"), row("e")]),
        ] {
            response["data"]["exercises"][0]["sets"] = bad;
            assert!(scenario.seed(|_, _, _| Ok(response.clone())).is_err());
        }
        assert!(scenario
            .seed(|_, _, _| Err(Error::other("write failed")))
            .is_err());
    }

    #[test]
    fn health_requires_success_and_exact_readback() {
        let scenario = parse(r#"{"kind":"health","score":78}"#).unwrap();
        for (score, success, ok) in [(78, true, true), (60, true, false), (78, false, false)] {
            let result = scenario.seed(|method,url,body|{
                if method == "POST" {
                    assert_eq!(body["recovery"]["score"],78);
                    assert_eq!(url,format!("{API}/health-sync/sync"));
                } else {
                    assert!(url.ends_with("/health-sync/recovery?date=2026-02-09"));
                }
                Ok(json!({"success":success,"data":{"score":score,"date":"2026-02-09","hrvMs":42,"rhrBpm":52}}))
            });
            assert_eq!(result.is_ok(), ok);
        }
    }
}
