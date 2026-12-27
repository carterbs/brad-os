//! Host-private transcript of what the isolated guest returned. The only source
//! of candidate bytes at verification time is a clean fetch of the Git object.
use super::*;
use crate::factory::{
    github::{stale::bounded_git, valid_sha},
    promotion::locked_mac::passes,
    Kind, Snapshot,
};
use serde_json::Value;
use std::collections::BTreeSet;

mod batch;
pub(super) use batch::{batch_passed, record_batch};
pub(in crate::factory) use batch::{candidate_batch, BatchArtifacts};

#[derive(Serialize, Deserialize)]
pub(super) struct Bundle {
    pub name: String,
    pub device: String,
    pub summary: Value,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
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
    validate_evidence(swift, &serde_json::from_slice(data)?)
}

fn validate_evidence(swift: &str, e: &Evidence) -> io::Result<bool> {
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

/// Only an independently reviewed assertion can classify a product failure.
/// An ordinary XCTest failure may be a fixture, runner, or simulator failure.
pub(super) fn product_failures(swift: &str, bundle: &Bundle) -> Option<BTreeSet<String>> {
    let summary = &bundle.summary;
    let failures = summary["testFailures"].as_array()?;
    let passed = summary["passedTests"].as_u64()?;
    let failed = summary["failedTests"].as_u64()?;
    let total = passed.checked_add(failed)?;
    if bundle.name != "journey.xcresult"
        || bundle.device.is_empty()
        || summary["result"] != "Failed"
        || failed == 0
        || failed != failures.len() as u64
        || summary["totalTestCount"].as_u64() != Some(total)
        || summary["skippedTests"] != 0
        || summary["expectedFailures"] != 0
        || !summary["devicesAndConfigurations"]
            .as_array()
            .is_some_and(|devices| {
                devices.len() == 1 && devices[0]["device"]["deviceId"] == bundle.device
            })
    {
        return None;
    }
    failures
        .iter()
        .map(|failure| {
            if failure["targetName"] != "Checks"
                || failure["testIdentifierString"]
                    .as_str()
                    .is_none_or(str::is_empty)
            {
                return None;
            }
            let message = failure["failureText"].as_str()?;
            let (assertion, marked) = message.rsplit_once(" - ")?;
            if !(assertion == "failed"
                || (assertion.starts_with("XCTAssert") && assertion.contains(" failed"))
                || assertion == "XCTFail failed")
            {
                return None;
            }
            let scope = marked.strip_prefix("FACTORY_PRODUCT_DEFECT:")?;
            (scope.len() == 64
                && scope
                    .bytes()
                    .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
                && swift.contains(&format!("\"{marked}\"")))
            .then(|| scope.to_owned())
        })
        .collect()
}

fn validate_product_failure(swift: &str, evidence: &Evidence) -> io::Result<BTreeSet<String>> {
    let [phone, watch] = evidence.captures;
    let [bundle] = evidence.bundles.as_slice() else {
        return Err(Error::other("missing independent product failure result"));
    };
    require(
        !evidence.passed
            && !guest::paired(swift)
            && evidence
                .log
                .lines()
                .next()
                .is_some_and(|line| line.starts_with("journey result Err("))
            && watch == 0
            && phone <= 7
            && (phone..=phone + 1).contains(&evidence.images.len()),
        "unqualified product failure result",
    )?;
    for image in &evidence.images {
        screenshot(image)?;
    }
    if let Some(core) = &evidence.core {
        require(
            core_retry::passed(core, &evidence.log),
            "incomplete core suite",
        )?;
    }
    product_failures(swift, bundle).ok_or(Error::other("no reviewed product failure assertion"))
}

fn path(root: &Path, id: u64) -> PathBuf {
    if supervisor::candidate::is_id(id) {
        supervisor::candidate::receipt_path(root, id)
    } else {
        root.join("receipts").join(id.to_string())
    }
}

pub(super) fn begin(root: &Path, id: u64) -> io::Result<()> {
    // A failed retry cannot silently fall back to the previous successful run.
    write_latest(&path(root, id), b"pending")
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
    let evidence: Evidence = serde_json::from_slice(reply)?;
    // Standalone worker checks return native.log to the caller. Leave begin's
    // pending marker in place: neither outcome can supply journey proof.
    if let Some(mode) = native::Mode::requested(swift) {
        return require(
            !supervisor::candidate::is_id(id)
                && mode.matches(&evidence)
                && (!evidence.passed
                    || evidence.log.lines().next() == Some("native result Ok(())")),
            "unexpected standalone native result",
        );
    }
    require(
        evidence.native.is_none(),
        "unexpected native mode for journey",
    )?;
    let journey = std::str::from_utf8(swift).map_err(Error::other)?;
    if evidence.passed {
        validate(journey, reply)?;
    } else if !supervisor::candidate::is_id(id)
        || validate_product_failure(journey, &evidence).is_err()
    {
        return Ok(());
    }
    let data = serde_json::to_vec(&Transcript {
        run: id,
        binding: hex(session.as_bytes()),
        tree: tree.into(),
        archive: hex(archive),
        journey: journey.into(),
        reply: STANDARD.encode(reply),
    })?;
    persist(&path(root, id), &data)
}

fn write_latest(dir: &Path, pointer: &[u8]) -> io::Result<()> {
    let mut latest = tempfile::NamedTempFile::new_in(dir)?;
    latest.write_all(pointer)?;
    latest.as_file().sync_all()?;
    latest.persist(dir.join("latest"))?;
    File::open(dir)?.sync_all()
}

fn persist(dir: &Path, data: &[u8]) -> io::Result<()> {
    let digest = hex(data);
    let mut temp = tempfile::NamedTempFile::new_in(dir)?;
    temp.write_all(data)?;
    temp.as_file().sync_all()?;
    temp.persist(dir.join(&digest))?;
    write_latest(dir, digest.as_bytes())
}

fn read_receipt(dir: &Path, max_length: usize) -> io::Result<(String, Vec<u8>)> {
    let digest = fs::read_to_string(dir.join("latest"))?;
    require(
        digest.len() == 64 && digest.bytes().all(|b| b.is_ascii_hexdigit()),
        "no current receipt",
    )?;
    let mut bytes = Vec::new();
    File::open(dir.join(&digest))?
        .take(max_length as u64 + 1)
        .read_to_end(&mut bytes)?;
    require(
        bytes.len() <= max_length && hex(&bytes) == digest,
        "changed VM evidence",
    )?;
    Ok((digest, bytes))
}

struct Loaded {
    archive: String,
    core: bool,
    reply: Vec<u8>,
    product_failures: BTreeSet<String>,
}

fn load(dir: &Path, id: u64, session: &str, tree: &str) -> io::Result<Loaded> {
    let (_, bytes) = read_receipt(dir, 2 * MAX_REPLY + MAX_TEST)?;
    let t: Transcript = serde_json::from_slice(&bytes)?;
    require(
        t.run == id && t.binding == hex(session.as_bytes()) && t.tree == tree,
        "wrong VM receipt owner or tree",
    )?;
    let reply = STANDARD.decode(t.reply).map_err(Error::other)?;
    let evidence: Evidence = serde_json::from_slice(&reply)?;
    let (core, product_failures) = if evidence.passed {
        (validate(&t.journey, &reply)?, BTreeSet::new())
    } else if supervisor::candidate::is_id(id) {
        (
            evidence.core.is_some(),
            validate_product_failure(&t.journey, &evidence)?,
        )
    } else {
        return Err(Error::other("ordinary receipts require passing evidence"));
    };
    Ok(Loaded {
        archive: t.archive,
        core,
        reply,
        product_failures,
    })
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

enum Requirement<'a> {
    Ordinary { optional: bool },
    Candidate(&'a str),
}

enum Check {
    Missing,
    Excluded,
    Receipt(Loaded),
}

struct GitSource {
    directory: tempfile::TempDir,
    deadline: Instant,
}

impl GitSource {
    fn fetch(sha: &str, remote: &str) -> Result<Self, String> {
        let git = Self {
            directory: tempfile::tempdir().map_err(|_| "VM verification directory unavailable")?,
            deadline: Instant::now() + Duration::from_secs(40),
        };
        git.run(&["init", "--bare", "--template="])?;
        git.run(&[
            "fetch",
            "--no-tags",
            "--no-recurse-submodules",
            "--depth=1",
            remote,
            sha,
        ])?;
        Ok(git)
    }

    fn run(&self, args: &[&str]) -> Result<Vec<u8>, String> {
        bounded_git(
            self.directory.path(),
            args,
            0,
            self.deadline,
            MAX_SOURCE as u64,
        )
        .ok_or_else(|| "VM verification Git unavailable".to_owned())
    }

    fn metadata(&self, sha: &str) -> Result<String, String> {
        String::from_utf8(self.run(&["show", "-s", "--format=%T%n%B", sha])?)
            .map_err(|_| "invalid candidate metadata".into())
    }
}

fn check_git(
    dir: &Path,
    id: u64,
    session: &str,
    sha: &str,
    remote: &str,
    requirement: Requirement<'_>,
) -> Result<Check, String> {
    if !valid_sha(sha) {
        return Ok(Check::Missing);
    }
    let git = GitSource::fetch(sha, remote)?;
    let text = git.metadata(sha)?;
    let (tree, message) = text.split_once('\n').ok_or("missing candidate tree")?;
    if !valid_sha(tree)
        || matches!(requirement, Requirement::Candidate(expected) if tree != expected)
    {
        return Ok(Check::Missing);
    }
    if matches!(requirement, Requirement::Ordinary { optional: true })
        && !dir
            .join("latest")
            .try_exists()
            .map_err(|_| "inaccessible VM evidence")?
    {
        let mut ui = message.lines().filter_map(|l| l.strip_prefix("QA-UI: "));
        return Ok(if ui.next().is_some_and(excluded) && ui.next().is_none() {
            Check::Excluded
        } else {
            Check::Missing
        });
    }
    let Ok(loaded) = load(dir, id, session, tree) else {
        return Ok(Check::Missing);
    };
    if (matches!(requirement, Requirement::Ordinary { .. }) && !loaded.product_failures.is_empty())
        || hex(&git.run(&archive_args(tree, loaded.core))?) != loaded.archive
    {
        return Ok(Check::Missing);
    }
    Ok(Check::Receipt(loaded))
}

fn verify_git(
    dir: &Path,
    id: u64,
    session: &str,
    sha: &str,
    remote: &str,
    optional: bool,
) -> Result<bool, String> {
    Ok(!matches!(
        check_git(
            dir,
            id,
            session,
            sha,
            remote,
            Requirement::Ordinary { optional }
        )?,
        Check::Missing
    ))
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(in crate::factory) struct CandidateArtifacts {
    pub digests: BTreeSet<String>,
    pub product_failures: BTreeSet<String>,
}

/// Recover worker-visible digests from the host-private, validated transcript.
/// No explicit exclusion or earlier generation can qualify a candidate.
pub(in crate::factory) fn candidate_artifacts(
    root: &Path,
    id: u64,
    session: &str,
    sha: &str,
    tree: &str,
    remote: &str,
) -> Result<CandidateArtifacts, String> {
    if !supervisor::candidate::is_id(id)
        || session.is_empty()
        || !valid_sha(sha)
        || !valid_sha(tree)
    {
        return Err("invalid candidate receipt binding".into());
    }
    let dir = path(root, id);
    if !dir
        .join("latest")
        .try_exists()
        .map_err(|_| "inaccessible candidate evidence")?
    {
        return Ok(Default::default());
    }
    let Check::Receipt(receipt) =
        check_git(&dir, id, session, sha, remote, Requirement::Candidate(tree))?
    else {
        return Ok(Default::default());
    };
    let evidence: Evidence =
        serde_json::from_slice(&receipt.reply).map_err(|_| "unreadable candidate evidence")?;
    Ok(CandidateArtifacts {
        digests: artifact_digests(&evidence)?,
        product_failures: receipt.product_failures,
    })
}

fn artifact_digests(evidence: &Evidence) -> Result<BTreeSet<String>, String> {
    let mut digests = BTreeSet::from([hex(evidence.log.as_bytes())]);
    for image in &evidence.images {
        digests.insert(hex(&STANDARD
            .decode(image)
            .map_err(|_| "unreadable candidate attachment")?));
    }
    if let Some(core) = &evidence.core {
        digests.insert(hex(core.as_bytes()));
    }
    Ok(digests)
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
        false,
    )
}

/// Scope exceptions require actual host evidence even if a regular Code
/// assignment can skip interactive QA or explain that UI testing is irrelevant.
pub(in crate::factory) fn verified_required(
    s: &Snapshot,
    id: u64,
    sha: &str,
) -> Result<bool, String> {
    verified_at(
        s,
        id,
        sha,
        &supervisor::pool(),
        "git@github.com:carterbs/brad-os.git",
        true,
    )
}

fn verified_at(
    s: &Snapshot,
    id: u64,
    sha: &str,
    root: &Path,
    remote: &str,
    required: bool,
) -> Result<bool, String> {
    let dir = path(root, id);
    if !dir.try_exists().map_err(|_| "inaccessible VM enrollment")? {
        return Ok(!required);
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
    let optional = !required && code && owner == id;
    verify_git(&dir, owner, session, sha, remote, optional)
}

#[cfg(test)]
pub(in crate::factory) mod tests {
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
    fn failed_reply(scope: &str) -> Value {
        let mut failed = reply();
        failed["passed"] = json!(false);
        failed["log"] = json!("journey result Err(UI tests failed)\n");
        failed["bundles"][0]["summary"] = json!({
            "result": "Failed",
            "totalTestCount": 1,
            "passedTests": 0,
            "failedTests": 1,
            "skippedTests": 0,
            "expectedFailures": 0,
            "devicesAndConfigurations": [{"device":{"deviceId":"phone"}}],
            "testFailures": [{
                "targetName": "Checks",
                "testIdentifierString": "HistoryTests/testOpensHistory()",
                "failureText": format!("XCTAssertTrue failed - FACTORY_PRODUCT_DEFECT:{scope}"),
            }]
        });
        failed
    }

    /// Synthetic reply for tests that exercise the actual client, broker and
    /// protected evidence store without booting a VM.
    pub(in crate::factory) fn scripted_phone_fixture(
        product_scope: Option<&str>,
    ) -> (Vec<u8>, Vec<u8>) {
        let (assertion, mut evidence, outcome) = match product_scope {
            Some(scope) => (
                format!("XCTAssertTrue(false, \"FACTORY_PRODUCT_DEFECT:{scope}\")"),
                failed_reply(scope),
                "failed",
            ),
            None => {
                let mut evidence = reply();
                evidence["bundles"][0]["summary"]["passedTests"] = json!(1);
                evidence["bundles"][0]["summary"]["totalTestCount"] = json!(1);
                ("XCTAssertTrue(true)".into(), evidence, "passed")
            }
        };
        let swift = format!(
            "import XCTest\nfinal class HistoryTests: XCTestCase {{\n    func testOpensHistory() {{\n        {assertion}\n    }}\n}}\n",
        );
        let log = evidence["log"].as_str().unwrap();
        evidence["log"] = json!(format!(
            "{log}Test Case '-[Checks.HistoryTests testOpensHistory]' {outcome} (0.1 seconds).\n",
        ));
        (swift.into_bytes(), serde_json::to_vec(&evidence).unwrap())
    }

    #[test]
    fn failure_classifier_uses_reviewed_xctest_assertions_and_exact_phone_bundle() {
        let scope = "c".repeat(64);
        let swift = format!("XCTAssertTrue(false, \"FACTORY_PRODUCT_DEFECT:{scope}\")");
        let good = failed_reply(&scope);
        let check = |swift: &str, reply: &Value| {
            let evidence = serde_json::from_value(reply.clone()).unwrap();
            validate_product_failure(swift, &evidence)
        };
        assert_eq!(
            check(&swift, &good).unwrap(),
            BTreeSet::from([scope.clone()])
        );
        assert!(check("XCTAssertTrue(false, \"unexpected\")", &good).is_err());
        for (key, value) in [
            ("result", json!("Passed")),
            ("failedTests", json!(0)),
            ("expectedFailures", json!(1)),
            ("skippedTests", json!(1)),
            ("totalTestCount", json!(2)),
            (
                "devicesAndConfigurations",
                json!([{"device":{"deviceId":"second phone"}}]),
            ),
        ] {
            let mut bad = good.clone();
            bad["bundles"][0]["summary"][key] = value;
            assert!(check(&swift, &bad).is_err(), "{key}");
        }
        for message in [
            format!("Connection lost - FACTORY_PRODUCT_DEFECT:{scope}"),
            "XCTAssertTrue failed after simulator timeout".into(),
            format!("XCTAssertTrue failed - FACTORY_PRODUCT_DEFECT:{scope} trailing"),
        ] {
            let mut bad = good.clone();
            bad["bundles"][0]["summary"]["testFailures"][0]["failureText"] = json!(message);
            assert!(check(&swift, &bad).is_err());
        }
        let mut diagnostic = good;
        diagnostic["log"] = json!(format!(
            "journey result Err(timeout)\nFACTORY_PRODUCT_DEFECT:{scope}"
        ));
        diagnostic["bundles"] = json!([]);
        assert!(check(&swift, &diagnostic).is_err());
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
    fn native_results_cannot_cross_modes_or_supply_candidate_evidence() {
        let root = tempfile::tempdir().unwrap();
        let check = |run, input: &[u8], result: Value| {
            let body = [&(input.len() as u32).to_be_bytes()[..], input, b"archive"].concat();
            record(
                root.path(),
                run,
                "worker",
                "tree",
                &body,
                &serde_json::to_vec(&result).unwrap(),
            )
        };
        let native = native::Mode::BradOSTests;
        let result =
            json!({"native":native,"log":"native result Ok(())","images":[],"passed":true});
        assert!(check(1, native.payload(), result.clone()).is_ok());
        assert!(check(
            supervisor::candidate::broker_id(1).unwrap(),
            native.payload(),
            result.clone()
        )
        .is_err());
        assert!(check(1, native::Mode::BuildForTesting.payload(), result.clone()).is_err());
        for (field, value) in [
            ("log", json!("journey result Ok(())")),
            ("captures", json!([1, 0])),
            ("bundles", json!([suite("journey.xcresult", "phone")])),
            ("images", json!(["image"])),
            ("core", json!("passed")),
        ] {
            let mut invalid = result.clone();
            invalid[field] = value;
            assert!(check(1, native.payload(), invalid).is_err());
        }
        let mut mixed = reply();
        mixed["native"] = json!(native);
        assert!(check(1, b"test", mixed).is_err());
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
        use crate::factory::{
            async_qa::{
                backlog::Candidate,
                evidence::{host, product_scope, Defect, Evidence as Report, Observation},
            },
            codex::Binding,
        };
        use std::{
            collections::{BTreeMap, BTreeSet},
            os::unix::fs::DirBuilderExt,
        };

        let tmp = tempfile::tempdir().unwrap();
        let root = &tmp.path().canonicalize().unwrap();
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
        let candidate_id = supervisor::candidate::broker_id(5).unwrap();
        let candidate_dir = path(root, candidate_id);
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&candidate_dir)
            .unwrap();
        fs::DirBuilder::new()
            .mode(0o700)
            .create(root.join("candidate-owners"))
            .unwrap();
        let enrollment = supervisor::candidate::enroll(root, 5, &sha, &tree).unwrap();
        let pinned = Candidate {
            base: "e".repeat(40),
            main: "f".repeat(40),
            head: sha.clone(),
            tree: tree.clone(),
            commits: vec![],
            revision: 1,
            repairs: vec![],
            required_carry: vec![],
            carried: BTreeSet::new(),
            carrier: None,
        };
        let collect = |pinned: &Candidate| {
            host::collect_at(root, pinned, &enrollment, repo.to_str().unwrap(), |head| {
                assert_eq!(head, sha);
                Ok(true)
            })
        };
        assert!(collect(&pinned).is_err());
        let binding = Binding::new(
            candidate_id,
            "candidate thread".into(),
            "candidate turn".into(),
        )
        .unwrap();
        supervisor::candidate::bind(root, &enrollment, &binding).unwrap();
        let session = serde_json::to_string(&binding).unwrap();
        assert_eq!(
            candidate_dir,
            root.join("candidate-receipts")
                .join(candidate_id.to_string())
        );
        let candidate = |id, session: &str, head: &str, tested_tree: &str| {
            candidate_artifacts(root, id, session, head, tested_tree, repo.to_str().unwrap())
                .map(|receipt| receipt.digests)
        };
        assert!(candidate(5, "session", &sha, &tree).is_err());
        assert!(candidate(candidate_id, "", &sha, &tree).is_err());
        assert!(candidate(candidate_id, &session, &sha, "invalid").is_err());
        assert!(candidate(candidate_id, &session, &sha, &tree)
            .unwrap()
            .is_empty());
        let (swift, result) = scripted_phone_fixture(None);
        let mut body = (swift.len() as u32).to_be_bytes().to_vec();
        body.extend(swift);
        body.extend(git(&archive_args(&tree, false)));
        let submit = |body: &[u8]| {
            record(root, 5, "session", &tree, body, &result).unwrap();
            record(root, candidate_id, &session, &tree, body, &result).unwrap()
        };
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
            verified_at(s, 5, commit, root, repo.to_str().unwrap(), false).unwrap()
        };
        let required = |commit: &str| {
            verified_at(&state, 5, commit, root, repo.to_str().unwrap(), true).unwrap()
        };
        assert!(!verified_at(&state, 4, &sha, root, repo.to_str().unwrap(), true).unwrap());
        let tip = String::from_utf8(git(&["rev-parse", "HEAD"])).unwrap();
        assert!(genuine(&state, tip.trim()));
        assert!(!required(tip.trim()));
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
        let guest: Value = serde_json::from_slice(&result).unwrap();
        let screenshot = STANDARD
            .decode(guest["images"][0].as_str().unwrap())
            .unwrap();
        let log = guest["log"].as_str().unwrap();
        assert_eq!(
            candidate(candidate_id, &session, &sha, &tree).unwrap(),
            std::collections::BTreeSet::from([hex(&screenshot), hex(log.as_bytes())]),
        );
        supervisor::candidate::revoke(root, &enrollment).unwrap();
        let trust = collect(&pinned).unwrap();
        let criteria = BTreeMap::from([(1, BTreeSet::from(["opens history".into()]))]);
        let report = Report {
            commit: sha.clone(),
            tree: tree.clone(),
            qa_run: 5,
            observations: BTreeMap::from([(
                1,
                BTreeMap::from([(
                    "opens history".into(),
                    Observation::Passed {
                        observation: "The History screen displays the selected workout".into(),
                        artifacts: BTreeSet::from([hex(&screenshot)]),
                    },
                )]),
            )]),
        };
        assert!(report
            .verify(&sha, &tree, 5, &criteria, &trust)
            .unwrap()
            .passed());
        let mut changed = pinned.clone();
        changed.tree = "d".repeat(40);
        assert!(collect(&changed).is_err());
        assert!(candidate(candidate_id + 1, &session, &sha, &tree)
            .unwrap()
            .is_empty());
        assert!(candidate(candidate_id, "another assignment", &sha, &tree)
            .unwrap()
            .is_empty());
        let different_tree = "b".repeat(40);
        assert!(candidate(candidate_id, &session, &sha, &different_tree)
            .unwrap()
            .is_empty());
        assert!(check(&sha));
        assert!(genuine(&state, &sha));
        assert!(required(&sha));
        assert!(genuine(&mandatory, &sha));
        assert!(!check("bad"));
        assert!(load(&dir, 6, "session", &tree).is_err());
        assert!(load(&dir, 5, "other", &tree).is_err());

        let scope = product_scope(1, "opens history");
        let (swift, failure_bytes) = scripted_phone_fixture(Some(&scope));
        let mut failure_body = (swift.len() as u32).to_be_bytes().to_vec();
        failure_body.extend(swift);
        failure_body.extend(unpack(&body).unwrap().1);
        let failure: Value = serde_json::from_slice(&failure_bytes).unwrap();
        begin(root, candidate_id).unwrap();
        record(
            root,
            candidate_id,
            &session,
            &tree,
            &failure_body,
            &failure_bytes,
        )
        .unwrap();
        let trusted_failure = collect(&pinned).unwrap();
        assert!(report
            .verify(&sha, &tree, 5, &criteria, &trusted_failure)
            .is_err());
        let mut failure_report = report.clone();
        failure_report.observations.get_mut(&1).unwrap().insert(
            "opens history".into(),
            Observation::Failed {
                defect: Defect {
                    summary: "History fails to show the selected workout".into(),
                    expected: "Selected workout history".into(),
                    observed: "Empty history screen".into(),
                    reproduction: vec!["Select a completed workout".into()],
                },
                artifacts: BTreeSet::from([hex(failure["log"].as_str().unwrap().as_bytes())]),
            },
        );
        let verified_failure = failure_report
            .verify(&sha, &tree, 5, &criteria, &trusted_failure)
            .unwrap();
        assert_eq!(verified_failure.defects().count(), 1);
        assert!(!verified_failure.passed());
        assert!(!verify_git(
            &candidate_dir,
            candidate_id,
            &session,
            &sha,
            repo.to_str().unwrap(),
            false
        )
        .unwrap());
        begin(root, 5).unwrap();
        record(root, 5, "session", &tree, &failure_body, &failure_bytes).unwrap();
        assert!(!check(&sha));
        begin(root, candidate_id).unwrap();
        let mut infrastructure = failure;
        infrastructure["bundles"] = json!([]);
        record(
            root,
            candidate_id,
            &session,
            &tree,
            &failure_body,
            &serde_json::to_vec(&infrastructure).unwrap(),
        )
        .unwrap();
        let unverified = collect(&pinned).unwrap();
        assert!(failure_report
            .verify(&sha, &tree, 5, &criteria, &unverified)
            .is_err());
        submit(&body);

        fs::write(repo.join("unrelated"), "changed").unwrap();
        git(&["add", "."]);
        assert!(!check(&commit()));
        let digest = fs::read_to_string(dir.join("latest")).unwrap();
        fs::write(dir.join(digest), "modified").unwrap();
        let digest = fs::read_to_string(candidate_dir.join("latest")).unwrap();
        fs::write(candidate_dir.join(digest), "modified").unwrap();
        assert!(load(&dir, 5, "session", &tree).is_err());
        assert!(candidate(candidate_id, &session, &sha, &tree)
            .unwrap()
            .is_empty());
        body.push(0);
        submit(&body);
        assert!(!check(&sha));
        assert!(candidate(candidate_id, &session, &sha, &tree)
            .unwrap()
            .is_empty());
        begin(root, 5).unwrap();
        begin(root, candidate_id).unwrap();
        assert!(candidate(candidate_id, &session, &sha, &tree)
            .unwrap()
            .is_empty());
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
