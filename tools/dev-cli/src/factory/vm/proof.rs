//! Host-private transcript of what the isolated guest returned. The only source
//! of candidate bytes at verification time is a clean fetch of the Git object.
use super::*;
use crate::factory::{
    github::{stale::bounded_git, valid_sha},
    promotion::locked_mac::passes,
    Kind, Snapshot,
};
use serde_json::Value;

#[derive(Serialize, Deserialize)]
pub(super) struct Bundle {
    pub name: String,
    pub device: String,
    pub summary: Value,
}

#[derive(Serialize, Deserialize)]
struct Transcript {
    run: u64,
    binding: String,
    tree: String,
    archive: String,
    journey: String,
    reply: String,
}

fn screenshot(encoded: &str) -> io::Result<()> {
    let bytes = STANDARD.decode(encoded).map_err(Error::other)?;
    require(bytes.len() < 1 << 20, "screenshot too large")?;
    let mut decoder = png::Decoder::new(io::Cursor::new(bytes));
    decoder.set_limits(png::Limits { bytes: 16 << 20 });
    let mut reader = decoder.read_info().map_err(Error::other)?;
    let info = reader.info();
    require(
        (1..=1200).contains(&info.width)
            && (1..=1200).contains(&info.height)
            && info.animation_control.is_none(),
        "invalid image dimensions",
    )?;
    let size = reader
        .output_buffer_size()
        .ok_or(Error::other("invalid image size"))?;
    reader
        .next_frame(&mut vec![0; size])
        .map_err(Error::other)?;
    reader.finish().map_err(Error::other)
}

fn validate(swift: &str, data: &[u8]) -> io::Result<bool> {
    let e: Evidence = serde_json::from_slice(data)?;
    require(
        e.passed && e.log.lines().next() == Some("journey result Ok(())"),
        "guest did not pass",
    )?;
    let watch = guest::paired(swift);
    let hosted = hosted_requested(swift.as_bytes());
    let [phone, wrist] = e.captures;
    require(
        (1..=7).contains(&phone)
            && wrist <= 3
            && watch == (wrist > 0)
            && phone + wrist <= 7
            && (phone + wrist..=phone + wrist + 1).contains(&e.images.len()),
        "missing UI attachments",
    )?;
    for image in &e.images {
        screenshot(image)?;
    }
    let device = |name: &str| {
        e.bundles
            .iter()
            .find(|b| b.name == name)
            .map(|b| b.device.as_str())
    };
    let id = device("journey.xcresult").ok_or(Error::other("missing phone journey"))?;
    require(
        !id.is_empty()
            && e.bundles.len() == 1 + usize::from(watch) + usize::from(hosted)
            && (!hosted || device("hosted.xcresult") == Some(id))
            && (!watch || device("watch.xcresult").is_some_and(|d| !d.is_empty() && d != id))
            && e.bundles.iter().all(|b| passes(&b.summary, &b.device)),
        "wrong device, missing or incomplete result",
    )?;
    if let Some(core) = &e.core {
        require(core_retry::passed(core, &e.log), "incomplete core suite")?;
    }
    Ok(e.core.is_some())
}

fn path(root: &Path, id: u64) -> PathBuf {
    root.join("receipts").join(id.to_string())
}

pub(super) fn begin(root: &Path, id: u64) -> io::Result<()> {
    // A failed retry cannot silently fall back to the previous successful run.
    fs::write(path(root, id).join("latest"), b"pending")
}

pub(super) fn record(
    root: &Path,
    id: u64,
    session: &str,
    tree: &str,
    body: &[u8],
    reply: &[u8],
) -> io::Result<()> {
    let (swift, archive) = unpack(body)?;
    if !serde_json::from_slice::<Evidence>(reply)?.passed {
        return Ok(());
    }
    let journey = std::str::from_utf8(swift).map_err(Error::other)?;
    validate(journey, reply)?;
    let data = serde_json::to_vec(&Transcript {
        run: id,
        binding: hex(session.as_bytes()),
        tree: tree.into(),
        archive: hex(archive),
        journey: journey.into(),
        reply: STANDARD.encode(reply),
    })?;
    let dir = path(root, id);
    let digest = hex(&data);
    let mut temp = tempfile::NamedTempFile::new_in(&dir)?;
    temp.write_all(&data)?;
    temp.as_file().sync_all()?;
    temp.persist(dir.join(&digest))?;
    let mut latest = tempfile::NamedTempFile::new_in(&dir)?;
    latest.write_all(digest.as_bytes())?;
    latest.persist(dir.join("latest"))?;
    Ok(())
}

fn load(dir: &Path, id: u64, session: &str, tree: &str) -> io::Result<(String, bool)> {
    let digest = fs::read_to_string(dir.join("latest"))?;
    require(
        digest.len() == 64 && digest.bytes().all(|b| b.is_ascii_hexdigit()),
        "no passing receipt",
    )?;
    let bytes = fs::read(dir.join(&digest))?;
    require(hex(&bytes) == digest, "changed VM evidence")?;
    let t: Transcript = serde_json::from_slice(&bytes)?;
    require(
        t.run == id && t.binding == hex(session.as_bytes()) && t.tree == tree,
        "wrong VM receipt owner or tree",
    )?;
    let core = validate(&t.journey, &STANDARD.decode(t.reply).map_err(Error::other)?)?;
    Ok((t.archive, core))
}

// A receipt belongs to the run that produced it. Recheck its own binding and
// archive, without copying it to the retry. A new request, even one which
// failed, takes precedence over any earlier success.
fn evidence_run(root: &Path, s: &Snapshot, run: u64) -> Result<u64, String> {
    let mut id = run;
    loop {
        if path(root, id)
            .join("latest")
            .try_exists()
            .map_err(|_| "inaccessible VM evidence")?
        {
            return Ok(id);
        }
        let Some(previous) = crate::factory::github::prior_submission(s, id) else {
            return Ok(run);
        };
        id = previous;
    }
}

fn excluded(s: &str) -> bool {
    let Some(reason) = s.trim().strip_prefix("N/A") else {
        return false;
    };
    reason
        .starts_with(|c: char| c.is_whitespace() || matches!(c, ':' | ';' | '-' | '–' | '—' | ','))
        && reason.chars().any(char::is_alphanumeric)
}

fn verify_git(
    dir: &Path,
    id: u64,
    session: &str,
    sha: &str,
    remote: &str,
    optional: bool,
) -> Result<bool, String> {
    if !valid_sha(sha) {
        return Ok(false);
    }
    let tmp = tempfile::tempdir().map_err(|_| "VM verification directory unavailable")?;
    let until = Instant::now() + Duration::from_secs(40);
    let git = |args: &[&str]| {
        bounded_git(tmp.path(), args, 0, until, MAX_SOURCE as u64)
            .ok_or_else(|| "VM verification Git unavailable".to_owned())
    };
    git(&["init", "--bare", "--template="])?;
    git(&[
        "fetch",
        "--no-tags",
        "--no-recurse-submodules",
        "--depth=1",
        remote,
        sha,
    ])?;
    let raw = git(&["show", "-s", "--format=%T%n%B", sha])?;
    let text = std::str::from_utf8(&raw).map_err(|_| "invalid candidate metadata")?;
    let (tree, message) = text.split_once('\n').ok_or("missing candidate tree")?;
    if !valid_sha(tree) {
        return Ok(false);
    }
    if optional
        && !dir
            .join("latest")
            .try_exists()
            .map_err(|_| "inaccessible VM evidence")?
    {
        let mut ui = message.lines().filter_map(|l| l.strip_prefix("QA-UI: "));
        return Ok(ui.next().is_some_and(excluded) && ui.next().is_none());
    }
    let Ok((archive, core)) = load(dir, id, session, tree) else {
        return Ok(false);
    };
    Ok(hex(&git(&archive_args(tree, core))?) == archive)
}

pub(in crate::factory) fn verified(s: &Snapshot, id: u64, sha: &str) -> Result<bool, String> {
    if s.project != "brados-live" {
        return Ok(true);
    }
    verified_at(
        s,
        id,
        sha,
        &supervisor::pool(),
        "git@github.com:carterbs/brad-os.git",
    )
}

fn verified_at(
    s: &Snapshot,
    id: u64,
    sha: &str,
    root: &Path,
    remote: &str,
) -> Result<bool, String> {
    let dir = path(root, id);
    if !dir.try_exists().map_err(|_| "inaccessible VM enrollment")? {
        return Ok(true);
    }
    let r = s.runs.get(&id).ok_or("missing VM run")?;
    let spec = &s.issues[&r.issue].tasks[&r.key].spec;
    // The worker assesses applicability. A native Check or a dedicated
    // recheck still requires its own fresh broker evidence.
    let code = spec.kind == Kind::Code
        && spec.contract.is_some()
        && !crate::factory::service::resolution::dedicated_verification(s, id)
        && !s.recheck_parent(r.parent);
    let owner = if code { evidence_run(root, s, id)? } else { id };
    let dir = path(root, owner);
    let session = s.runs[&owner].session.as_deref().ok_or("unbound VM run")?;
    let optional = code && owner == id;
    verify_git(&dir, owner, session, sha, remote, optional)
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use serde_json::json;
    fn suite(name: &str, id: &str) -> Value {
        json!({"name":name,"device":id,"summary":{"result":"Passed","totalTestCount":2,"passedTests":2,
            "failedTests":0,"skippedTests":0,"devicesAndConfigurations":[{"device":{"deviceId":id}}]}})
    }
    pub(in crate::factory::vm) fn reply() -> Value {
        let mut png = vec![];
        png::Encoder::new(&mut png, 2, 2)
            .write_header()
            .unwrap()
            .write_image_data(&[1, 2, 3, 4])
            .unwrap();
        json!({"passed":true,"log":"journey result Ok(())\n","images":[STANDARD.encode(png)],
            "captures":[1,0],"bundles":[suite("journey.xcresult","phone")]})
    }
    #[test]
    fn check_entire_image_and_each_requested_bundle() {
        let ok = |s: &str, v: &Value| validate(s, &serde_json::to_vec(v).unwrap()).is_ok();
        let v = reply();
        assert!(ok("test", &v));
        for (field, value) in [
            ("passed", json!(false)),
            ("log", json!("failed")),
            ("captures", json!([0, 0])),
            ("images", json!([])),
            ("images", json!(["iVBORw0KGgo="])),
            ("bundles", json!([])),
            ("core", json!("failed")),
        ] {
            let mut bad = v.clone();
            bad[field] = value;
            assert!(!ok("test", &bad));
        }
        for field in [
            "failedTests",
            "skippedTests",
            "totalTestCount",
            "passedTests",
        ] {
            let mut bad = v.clone();
            bad["bundles"][0]["summary"][field] = json!(1);
            assert!(!ok("test", &bad));
        }
        let swift = "// factory-vm: BradOSTests\n// factory-vm: Watch";
        assert!(!ok(swift, &v));
        let mut pair = v.clone();
        pair["captures"] = json!([1, 1]);
        pair["images"] = json!([v["images"][0], v["images"][0]]);
        pair["bundles"] = json!([
            v["bundles"][0],
            suite("hosted.xcresult", "phone"),
            suite("watch.xcresult", "watch")
        ]);
        assert!(ok(swift, &pair));
        pair["bundles"][2] = suite("watch.xcresult", "phone");
        assert!(!ok(swift, &pair));
        let mut broken = STANDARD.decode(v["images"][0].as_str().unwrap()).unwrap();
        broken.truncate(broken.len() / 2);
        assert!(screenshot(&STANDARD.encode(broken)).is_err());
    }

    #[test]
    fn only_the_latest_request_for_the_same_verified_source_can_supply_evidence() {
        use crate::factory::{
            codex::Binding,
            github::tests::{attach_proof, check},
            RunPhase,
        };
        let mut s = check();
        attach_proof(&mut s);
        let mut run = s.runs[&2].clone();
        run.phase = RunPhase::Stopped("Submitted".into());
        run.session = Some(
            serde_json::to_string(&Binding::new(2, "first".into(), "first".into()).unwrap())
                .unwrap(),
        );
        s.runs.insert(2, run.clone());
        run.parent = Some(2);
        run.session = Some(
            serde_json::to_string(&Binding::new(3, "next".into(), "next".into()).unwrap()).unwrap(),
        );
        run.phase = RunPhase::Stopped("Continue".into());
        s.runs.insert(3, run.clone());
        run.parent = Some(3);
        s.runs.insert(4, run);
        s.proofs.insert(4, s.proofs[&2].clone());
        for id in [3, 4] {
            s.assigned_sources.insert(id, "a".repeat(40));
        }
        let root = tempfile::tempdir().unwrap();
        let source = |s: &Snapshot| evidence_run(root.path(), s, 4).unwrap();
        assert_eq!(source(&s), 4);
        for id in [2, 4] {
            fs::create_dir_all(path(root.path(), id)).unwrap();
        }
        let old = path(root.path(), 2).join("latest");
        fs::write(&old, "original").unwrap();
        assert_eq!(source(&s), 2);
        for change in [
            |s: &mut Snapshot| {
                s.runs.get_mut(&3).unwrap().phase = RunPhase::Stopped("blocked".into())
            },
            |s: &mut Snapshot| s.runs.get_mut(&3).unwrap().issue = 9,
            |s: &mut Snapshot| {
                s.runs.get_mut(&2).unwrap().deps.insert("changed".into(), 6);
            },
            |s: &mut Snapshot| s.proofs.get_mut(&4).unwrap().tree = Some("d".repeat(40)),
            |s: &mut Snapshot| {
                s.paused.insert(1);
            },
            |s: &mut Snapshot| s.issues.get_mut(&1).unwrap().revision += 1,
        ] {
            let mut invalid = s.clone();
            change(&mut invalid);
            assert_eq!(source(&invalid), 4);
        }
        begin(root.path(), 4).unwrap();
        assert_eq!(source(&s), 4);
        assert_eq!(fs::read_to_string(old).unwrap(), "original");
    }

    #[test]
    fn receipt_requires_exact_independently_fetched_source_and_unmodified_result() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        let dir = path(root, 5);
        fs::create_dir_all(&dir).unwrap();
        let repo = root.join("repo");
        fs::create_dir(&repo).unwrap();
        let git = |args: &[&str]| {
            bounded_git(
                &repo,
                args,
                0,
                Instant::now() + Duration::from_secs(15),
                MAX_SOURCE as u64,
            )
            .unwrap()
        };
        git(&["init", "--template="]);
        for p in &archive_args("", true)[5..] {
            let f = repo.join(p);
            fs::create_dir_all(f.parent().unwrap()).unwrap();
            fs::write(f, "fixture").unwrap();
        }
        git(&["add", "."]);
        let commit = || {
            git(&[
                "-c",
                "user.name=fixture",
                "-c",
                "user.email=fixture@example.org",
                "commit",
                "-m",
                "fixture",
            ]);
            String::from_utf8(git(&["rev-parse", "HEAD"]))
                .unwrap()
                .trim()
                .to_owned()
        };
        let exclude = |label: &str| {
            git(&[
                "-c",
                "user.name=fixture",
                "-c",
                "user.email=fixture@example.org",
                "commit",
                "--allow-empty",
                "-m",
                label,
            ]);
            let id = String::from_utf8(git(&["rev-parse", "HEAD"])).unwrap();
            verify_git(&dir, 5, "session", id.trim(), repo.to_str().unwrap(), true).unwrap()
        };
        let sha = commit();
        let tree = String::from_utf8(git(&["write-tree"]))
            .unwrap()
            .trim()
            .to_owned();
        let check = |head: &str| {
            verify_git(&dir, 5, "session", head, repo.to_str().unwrap(), false).unwrap()
        };
        let mut body = b"\0\0\0\x01s".to_vec();
        body.extend(git(&archive_args(&tree, false)));
        let result = serde_json::to_vec(&reply()).unwrap();
        let submit = |body: &[u8]| record(root, 5, "session", &tree, body, &result).unwrap();
        for reason in [
            "N/A: scheduler",
            "N/A; MCP only",
            "N/A - storage logic",
            "N/A for docs",
        ] {
            assert!(exclude(&format!("QA-UI: {reason}")), "{reason}");
        }
        let mut state = crate::factory::github::tests::check();
        crate::factory::github::tests::attach_proof(&mut state);
        let mut next = state.runs[&2].clone();
        next.session = Some("session".into());
        state.runs.insert(5, next);
        let genuine = |s: &Snapshot, commit: &str| {
            verified_at(s, 5, commit, root, repo.to_str().unwrap()).unwrap()
        };
        let tip = String::from_utf8(git(&["rev-parse", "HEAD"])).unwrap();
        assert!(genuine(&state, tip.trim()));
        let mut mandatory = state.clone();
        mandatory
            .issues
            .get_mut(&1)
            .unwrap()
            .tasks
            .get_mut("a")
            .unwrap()
            .spec
            .kind = Kind::Check;
        assert!(!genuine(&mandatory, tip.trim()));
        for bad in [
            "N/A",
            "N/A:  ",
            "N/Anything",
            "N/A; --",
            "N/A: CLI\nQA-UI: N/A: test",
            "passed",
        ] {
            assert!(!exclude(&format!("QA-UI: {bad}")), "{bad}");
        }
        begin(root, 5).unwrap();
        assert!(!exclude("QA-UI: N/A: no UI"));
        submit(&body);
        assert!(check(&sha));
        assert!(genuine(&state, &sha));
        assert!(genuine(&mandatory, &sha));
        assert!(!check("bad"));
        assert!(load(&dir, 6, "session", &tree).is_err());
        assert!(load(&dir, 5, "other", &tree).is_err());
        fs::write(repo.join("unrelated"), "changed").unwrap();
        git(&["add", "."]);
        assert!(!check(&commit()));
        let digest = fs::read_to_string(dir.join("latest")).unwrap();
        fs::write(dir.join(digest), "modified").unwrap();
        assert!(load(&dir, 5, "session", &tree).is_err());
        body.push(0);
        submit(&body);
        assert!(!check(&sha));
        begin(root, 5).unwrap();
        let mut failed = reply();
        failed["passed"] = json!(false);
        record(
            root,
            5,
            "session",
            &tree,
            &body,
            &serde_json::to_vec(&failed).unwrap(),
        )
        .unwrap();
        assert!(load(&dir, 5, "session", &tree).is_err());
    }
}
