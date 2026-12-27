//! Turn a host-selected set of result files into criterion-scoped evidence.
use super::*;
use crate::factory::{
    async_qa::{evidence::TrustedProof, worker::CriterionReceipt},
    hash,
};
use rustix::fs::{open, Mode, OFlags};
use std::collections::BTreeMap;

pub(in crate::factory) fn read_receipts(
    scripted: &ScriptedRun,
    bindings: &BTreeMap<u64, BTreeMap<String, Vec<String>>>,
    proof: &TrustedProof,
) -> Result<BTreeMap<u64, BTreeMap<String, CriterionReceipt>>, String> {
    if (scripted.commit(), scripted.tree(), scripted.qa_run())
        != (proof.commit.as_str(), proof.tree.as_str(), proof.qa_run)
    {
        return Err("candidate receipt proof has a different run or source".into());
    }
    let supports_pass = scripted.succeeded() && proof.product_failures.is_empty();
    if bindings.is_empty() || (!supports_pass && proof.product_failures.is_empty()) {
        return Ok(BTreeMap::new());
    }
    let private = Pin::open(&scripted.root)?;
    let directory = scripted.directory();
    if directory.canonicalize().ok().as_ref() != Some(&directory) || !directory.is_dir() {
        return Err("scripted result directory unavailable".into());
    }
    let swift = bounded(&scripted.root.join("Journey.swift"), 128 * 1024)?;
    proof_source(&directory, scripted.tree(), &swift)?;
    let mut result = BTreeMap::new();
    for (&issue, cases) in bindings {
        let mapped = criterion_receipts(
            &directory,
            issue,
            cases,
            supports_pass,
            &proof.product_failures,
        )?;
        if !mapped.is_empty() {
            result.insert(issue, mapped);
        }
    }
    private.check()?;
    Ok(result)
}

pub(super) fn criterion_receipts(
    directory: &Path,
    issue: u64,
    cases: &BTreeMap<String, Vec<String>>,
    supports_pass: bool,
    product_failures: &BTreeSet<String>,
) -> Result<BTreeMap<String, CriterionReceipt>, String> {
    if issue == 0 || cases.is_empty() {
        return Err("missing scripted criterion binding".into());
    }
    let log = bounded(&directory.join("journey.log"), 8 << 20)?;
    let observed = observed_tests(&log)?;
    let mut mapped = BTreeMap::new();
    let mut cache = BTreeMap::<_, String>::new();
    for (criterion, labels) in cases {
        if !supports_pass && !product_failures.contains(&hash(&(issue, criterion.as_str()))) {
            continue;
        }
        let unique: BTreeSet<_> = labels.iter().collect();
        if criterion.trim().is_empty() || labels.is_empty() || labels.len() != unique.len() {
            return Err("invalid scripted criterion binding".into());
        }
        let mut artifacts = BTreeSet::new();
        for label in labels {
            if let Some(digest) = cache.get(label.as_str()) {
                artifacts.insert(digest.clone());
                continue;
            }
            let digest = artifact(directory, label)?;
            artifacts.insert(digest.clone());
            cache.insert(label.as_str(), digest);
        }
        mapped.insert(
            criterion.clone(),
            CriterionReceipt {
                observed: observed.clone(),
                artifacts,
                supports_pass,
            },
        );
    }
    Ok(mapped)
}

fn bounded(file: &Path, limit: usize) -> Result<Vec<u8>, String> {
    let opened: File = open(
        file,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK,
        Mode::empty(),
    )
    .map_err(|_| "scripted evidence file unavailable")?
    .into();
    let meta = opened
        .metadata()
        .map_err(|_| "cannot verify scripted evidence metadata")?;
    if !meta.is_file() || meta.uid() != rustix::process::geteuid().as_raw() || meta.nlink() != 1 {
        return Err("scripted evidence must be a private regular file".into());
    }
    let mut data = Vec::new();
    opened
        .take(limit as u64 + 1)
        .read_to_end(&mut data)
        .map_err(|_| "cannot read scripted evidence")?;
    if data.is_empty() || data.len() > limit {
        return Err("scripted evidence has an invalid size".into());
    }
    Ok(data)
}

fn artifact(proof: &Path, label: &str) -> Result<String, String> {
    let png = label
        .strip_prefix("screen-")
        .and_then(|v| v.strip_suffix(".png"))
        .and_then(|v| v.parse::<u32>().ok())
        .is_some_and(|index| label == format!("screen-{index}.png"));
    if !png && !matches!(label, "journey.log" | "core.log") {
        return Err("unknown scripted candidate artifact label".into());
    }
    let bytes = bounded(&proof.join(label), if png { 4 << 20 } else { 8 << 20 })?;
    if png && !bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        return Err("scripted screenshot is not a PNG".into());
    }
    Ok(format!("{:x}", Sha256::digest(bytes)))
}

fn observed_tests(log: &[u8]) -> Result<String, String> {
    let text = std::str::from_utf8(log).map_err(|_| "invalid scripted test transcript")?;
    let mut cases = BTreeSet::new();
    for line in text.lines() {
        let Some((name, result)) = line
            .strip_prefix("Test Case '-[")
            .and_then(|line| line.split_once("]' "))
        else {
            continue;
        };
        if name.is_empty()
            || name.len() > 180
            || !name
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b' '))
        {
            continue;
        }
        if let Some(outcome) = result.split_ascii_whitespace().next() {
            if matches!(outcome, "passed" | "failed" | "skipped") {
                cases.insert(format!("{name} {outcome}"));
            }
        }
    }
    if cases.is_empty() {
        return Err("scripted transcript contains no recorded XCTest case outcome".into());
    }
    Ok(cases.into_iter().take(16).collect::<Vec<_>>().join("\n"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn receipt_artifacts_are_read_from_the_attested_result() {
        let temp = tempfile::Builder::new()
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir()
            .unwrap();
        let root = temp.path().canonicalize().unwrap();
        let mut scripted = ScriptedRun {
            root,
            commit: "a".repeat(40),
            tree: "b".repeat(40),
            qa_run: 9,
            broker_run: 11,
            success: true,
        };
        fs::create_dir(scripted.directory()).unwrap();
        let swift = b"// trusted check";
        let log = b"Test Case '-[Health.History testOpensHistory]' passed (1.2 seconds).\n";
        let png = b"\x89PNG\r\n\x1a\nsynthetic image fixture";
        let proof = scripted.directory();
        fs::write(scripted.root.join("Journey.swift"), swift).unwrap();
        fs::write(proof.join("journey.log"), log).unwrap();
        fs::write(proof.join("screen-1.png"), png).unwrap();
        let seal = format!(
            "{}\n{:x}\n{}\n",
            scripted.tree,
            Sha256::digest(swift),
            "c".repeat(64)
        );
        fs::write(proof.join("source.txt"), seal).unwrap();
        let bindings = |labels: &[&str]| {
            BTreeMap::from([(
                12,
                BTreeMap::from([(
                    "opens history".into(),
                    labels.iter().map(|label| (*label).into()).collect(),
                )]),
            )])
        };
        let mut trust = TrustedProof {
            commit: scripted.commit.clone(),
            tree: scripted.tree.clone(),
            qa_run: scripted.qa_run,
            checks_passed: true,
            artifacts: BTreeSet::from([
                format!("{:x}", Sha256::digest(log)),
                format!("{:x}", Sha256::digest(png)),
            ]),
            product_failures: BTreeSet::new(),
            batch: None,
        };
        let result = read_receipts(
            &scripted,
            &bindings(&["journey.log", "screen-1.png"]),
            &trust,
        )
        .unwrap();
        let receipt = &result[&12]["opens history"];
        assert_eq!(receipt.observed, "Health.History testOpensHistory passed");
        assert_eq!(
            receipt.artifacts,
            BTreeSet::from([
                format!("{:x}", Sha256::digest(log)),
                format!("{:x}", Sha256::digest(png)),
            ])
        );
        for invalid in [
            vec!["../Journey.swift"],
            vec!["screen-01.png"],
            vec!["screen-2.png"],
            vec!["journey.log", "journey.log"],
            vec![],
        ] {
            assert!(read_receipts(&scripted, &bindings(&invalid), &trust).is_err());
        }
        fs::remove_file(proof.join("screen-1.png")).unwrap();
        symlink(proof.join("journey.log"), proof.join("screen-1.png")).unwrap();
        assert!(read_receipts(&scripted, &bindings(&["screen-1.png"]), &trust).is_err());
        scripted.success = false;
        trust.checks_passed = false;
        assert!(
            read_receipts(&scripted, &bindings(&["journey.log"]), &trust)
                .unwrap()
                .is_empty()
        );
        trust
            .product_failures
            .insert(hash(&(12u64, "opens history")));
        let mut cases = bindings(&["journey.log"]);
        cases
            .get_mut(&12)
            .unwrap()
            .insert("unreached".into(), vec!["screen-42.png".into()]);
        let failed = read_receipts(&scripted, &cases, &trust).unwrap();
        assert_eq!(failed[&12].len(), 1);
        assert!(!failed[&12]["opens history"].supports_pass);
        fs::write(proof.join("source.txt"), "wrong\n").unwrap();
        assert!(read_receipts(&scripted, &bindings(&["journey.log"]), &trust).is_err());
    }
}
