//! A successful read-only refresh is evidence for the host, never publication.
use super::*;

const TOOLS: [&str; 3] = [
    "verification/tla2tools.jar",
    "verification/bin/kani",
    "verification/npm/node_modules/.bin/codex",
];

pub(super) fn ready(root: &Path, tools: bool, vm: bool) -> Result<(), &'static str> {
    if !root.join("node").is_file() {
        return Err("missing worker Node");
    }
    if tools && !TOOLS.iter().all(|p| root.join(p).is_file()) {
        return Err("missing verification toolkit");
    }
    if vm && !root.join("factory-vm").is_file() {
        return Err("missing VM client");
    }
    Ok(())
}

pub(super) fn schema() -> Value {
    json!({"type":"object","additionalProperties":false,
        "required":["outcome","base","tree","log_sha256","reason"],
        "properties":{"outcome":{"type":"string","enum":["validated","blocked"]},
        "base":{"type":"string"},"tree":{"type":"string"},"log_sha256":{"type":"string"},"reason":{"type":"string"}}})
}

// Keep the historical wire format at the durable host boundary only. A
// refresh is never a Submitted issue. The host recomputes the merge tree.
pub(super) fn parse(text: &str) -> Option<String> {
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Proof {
        outcome: String,
        base: String,
        tree: String,
        log_sha256: String,
        reason: String,
    }
    let Proof {
        outcome,
        base,
        tree,
        log_sha256,
        reason,
    } = serde_json::from_str(text).ok()?;
    (outcome == "validated"
        && reason.is_empty()
        && github::valid_sha(&base)
        && github::valid_sha(&tree)
        && log_sha256.len() == 64
        && log_sha256
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()))
    .then(|| format!("BASE_REFRESH {base} {tree} {log_sha256}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_validated_proofs_reach_the_legacy_reconciler() {
        let h = "a".repeat(40);
        let digest = "b".repeat(64);
        let mut v =
            json!({"outcome":"validated","base":h,"tree":h,"log_sha256":digest,"reason":""});
        assert_eq!(
            parse(&v.to_string()),
            Some(format!("BASE_REFRESH {h} {h} {digest}"))
        );
        assert_eq!(schema()["required"].as_array().unwrap().len(), 5);
        for (key, bad) in [
            ("base", "unknown"),
            ("tree", ""),
            ("log_sha256", "incomplete"),
            ("reason", "fail"),
            ("outcome", "blocked"),
            ("extra", ""),
        ] {
            let mut bad_v = v.clone();
            bad_v[key] = json!(bad);
            assert!(parse(&bad_v.to_string()).is_none());
        }
        v["outcome"] = json!("blocked");
        assert!(parse(&v.to_string()).is_none());
        assert!(parse("not JSON").is_none());
    }

    #[test]
    fn preflight_fails_before_launch_and_only_retries_missing_prerequisites() {
        let d = tempfile::tempdir().unwrap();
        let root = d.path();
        assert_eq!(ready(root, false, false), Err("missing worker Node"));
        std::fs::write(root.join("node"), "").unwrap();
        assert!(ready(root, false, false).is_ok());
        assert_eq!(
            ready(root, true, false),
            Err("missing verification toolkit")
        );
        for name in TOOLS {
            let file = root.join(name);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(file, "").unwrap();
        }
        assert!(ready(root, true, false).is_ok());
        assert_eq!(ready(root, false, true), Err("missing VM client"));
        std::fs::write(root.join("factory-vm"), "").unwrap();
        assert!(ready(root, false, true).is_ok());
    }
}
