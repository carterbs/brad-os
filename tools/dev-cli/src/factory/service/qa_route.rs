//! Project historical routing onto a VM-backed launch. Keep the approved
//! plan and its digest intact, including every scenario and explicit hold.
use super::*;

pub(super) fn apply(prompt: &mut Value) {
    prompt.as_object_mut().unwrap().remove("mac_qa");
    let task = &mut prompt["task"];
    task["rationale"] = json!(github::WORKER_QA);
    for key in ["objective", "evidence"] {
        if let Some(text) = task[key].as_str() {
            task[key] = json!(route(text));
        }
    }
    if let Some(criteria) = task["criteria"].as_array_mut() {
        for value in criteria {
            if let Some(text) = value.as_str() {
                *value = json!(route(text));
            }
        }
    }
}

pub(super) fn route(text: &str) -> String {
    // Rewrite the transport only. In particular, never strip a sentence
    // containing a handoff: it can also contain the sole acceptance test.
    if !text.contains("return DOT: MAC_QA") && !text.contains("return `DOT: MAC_QA`") {
        return text.to_owned();
    }
    text.replace("`DOT: MAC_QA`", "DOT: MAC_QA")
        .replace("return DOT: MAC_QA", "record private VM evidence")
        .replace("Ask the foreman to open", "In the assigned VM, open")
        .replace("Have the foreman use a disposable simulator with synthetic data per `docs/guides/locked-mac-qa.md`", "Use the assigned VM simulator with synthetic data")
        .replace("Use the returned QA evidence", "Use the VM evidence")
        .replace("Resume publication only with passing QA evidence", "Publish only with passing QA evidence")
        .replace("Resume publication after matching QA evidence", "Publish after matching QA evidence")
}

#[test]
fn preserves_scenarios_review_and_release_holds() {
    let hold =
        "Do not return control or release. Wait for independent owner review of DOT: MAC_QA.";
    assert_eq!(route(hold), hold);
    let mut p = json!({"task":{
        "evidence":"Preserve the private candidate and return `DOT: MAC_QA` with the exact commit or Git tree. Have the foreman use a disposable simulator with synthetic data per `docs/guides/locked-mac-qa.md`. Check 47.5 lb. Resume publication after matching QA evidence.",
        "objective":"Preserve the candidate privately before publication and return DOT: MAC_QA with the exact commit. Ask the foreman to open Profile → Connections → Strava. Use the returned QA evidence only for identical tested content.",
        "criteria":["Never release without owner approval.", "Review foreman authentication."],
        "review":"security"
    },"feedback":"Preserve candidate abc123", "mac_qa":"host qa:start"});
    let before = p.clone();
    apply(&mut p);
    for key in ["criteria", "review"] {
        assert_eq!(p["task"][key], before["task"][key]);
    }
    assert_eq!(p["feedback"], before["feedback"]);
    for term in ["MAC_QA", "locked-mac", "the foreman", "qa:start"] {
        assert!(!p.to_string().contains(term));
    }
    for term in [
        "47.5 lb",
        "synthetic data",
        "Connections → Strava",
        "identical tested content",
        "matching QA evidence",
    ] {
        assert!(p.to_string().contains(term));
    }
    let once = p.clone();
    apply(&mut p);
    assert_eq!(once, p);
}
