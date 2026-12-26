use super::*;
use crate::factory::QaRepair;
use std::path::Path;

/// Keep pure GitHub observations available to the replay and simulation paths.
pub(super) fn require_host_proof(
    state: &Snapshot,
    effect: &Effect,
    result: Option<Receipt>,
    verify: impl FnOnce(&Snapshot, u64, &str) -> Result<bool, String>,
) -> Result<Option<Receipt>, String> {
    if let ("brados-live", Some(Receipt::PublishedRepair(commit, _))) =
        (state.project.as_str(), &result)
    {
        let Effect::Publish { run, candidate, .. } = effect else {
            return Err("unexpected extra-path publication".into());
        };
        if candidate != commit || !verify(state, *run, commit)? {
            return Ok(Some(Receipt::Failed(
                "extra-path repair requires exact-tree host VM evidence".into(),
            )));
        }
    }
    Ok(result)
}

impl<F: FnMut(&str) -> Option<Value>> Api<'_, F> {
    pub(super) fn publication(
        &mut self,
        policy: &Policy,
        state: &Snapshot,
        run: u64,
        sha: &str,
    ) -> Option<Receipt> {
        let r = &state.runs[&run];
        let issue = &state.issues[&r.issue];
        let paths = &issue.tasks[&r.key].spec.paths;
        let plain = || Some(Receipt::Published(sha.to_owned()));
        if issue.tasks[&r.key].spec.contract.is_none()
            && (self.repo != BRADOS || state.project != "brados-live")
        {
            return plain();
        }
        let commit = self.read(&format!("commits/{sha}?per_page=100"))?;
        if commit["sha"] != sha {
            return None;
        }
        let files = commit["files"].as_array()?;
        let denied = || {
            Some(Receipt::Failed(
                crate::factory::reconcile::carried::DENIED.into(),
            ))
        };
        // Check and Publish already require the single assigned parent. Only
        // an unchanged, confirmed recheck tree can carry a QA-only commit.
        if files.is_empty() {
            let meta = &commit["commit"];
            let matches = state.recheck_receipt(r.parent).is_some_and(|receipt| {
                receipt.issue == r.issue
                    && receipt.candidate == issue.head
                    && meta["tree"]["sha"] == receipt.tree
                    && (receipt.recheck.as_ref().is_some_and(|a| a.task == r.key)
                        || receipt
                            .revision_carry
                            .as_ref()
                            .is_some_and(|a| a.task == r.key))
            });
            if matches
                && qa_record(meta).is_some()
                && self
                    .tip(&format!("factory/task-{}-{run}", r.issue))?
                    .as_str()
                    == sha
                && self.tip(&format!("factory/issue-{}", r.issue))?.as_str() == sha
            {
                return plain();
            }
        }
        // A full page might hide further files. Never infer scope from a prefix.
        if files.is_empty() || files.len() >= 100 {
            return denied();
        }
        let planned = |name: &str| {
            candidate::valid_path(name) && paths.iter().any(|p| Path::new(name).starts_with(p))
        };
        let mut extra = BTreeSet::new();
        let mut lines = 0u64;
        let mut anchored = false;
        for file in files {
            let name = file["filename"].as_str()?;
            if (file["status"] == "renamed" || file.get("previous_filename").is_some())
                && !planned(file["previous_filename"].as_str()?)
            {
                return denied();
            }
            if planned(name) {
                anchored = true;
                continue;
            }
            if !(file["status"] == "modified"
                || (file["status"] == "added" && name.ends_with("Tests.swift")))
                || file["patch"].as_str().is_none_or(str::is_empty)
                || !extra.insert(name.to_owned())
            {
                return denied();
            }
            lines = lines.checked_add(file["changes"].as_u64()?)?;
        }
        if extra.is_empty() {
            return plain();
        }
        let meta = &commit["commit"];
        if !anchored || qa_record(meta).is_none() {
            return denied();
        }
        let mut notes = meta["message"]
            .as_str()?
            .lines()
            .filter_map(|s| s.strip_prefix("QA-Repair: "));
        let repair = QaRepair {
            paths: extra,
            evidence: notes.next().unwrap_or_default().to_owned(),
            lines,
        };
        if notes.next().is_some() || !state.allows_repair(policy, run, &repair) {
            return denied();
        }
        let tree = oid(&meta["tree"]["sha"])?;
        let objects = self.read(&format!("git/trees/{tree}?recursive=1"))?;
        if objects["sha"] != tree || objects["truncated"] != false {
            return None;
        }
        let entries = objects["tree"].as_array()?;
        if !repair.paths.iter().all(|f| {
            entries
                .iter()
                .any(|v| v["path"] == *f && v["type"] == "blob" && v["mode"] == "100644")
        }) {
            return denied();
        }
        Some(Receipt::PublishedRepair(sha.to_owned(), repair))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::{
        fixtures::policy,
        github::tests::{check, sha},
        *,
    };
    use serde_json::json;
    const VIEW: &str = "ios/BradOS/BradOS/Views/MealPlan/MealPlanView.swift";
    const MODEL: &str = "ios/BradOS/BradOSCore/Sources/BradOSCore/Models/ShoppingList.swift";
    const TEST: &str =
        "ios/BradOS/BradOSCore/Tests/BradOSCoreTests/Services/ShoppingListFormatterTests.swift";
    fn sample() -> (Snapshot, Policy, Value, Value) {
        let mut s = check();
        let mut p = policy();
        s.project = "brados-live".into();
        p.project = s.project.clone();
        p.paths.insert("ios".into());
        let task = s.issues.get_mut(&1).unwrap().tasks.get_mut("a").unwrap();
        task.spec.paths = BTreeSet::from([VIEW.into()]);
        let key = s.pending.keys().next().unwrap().clone();
        s.receive(
            &p,
            key,
            Receipt::Verified {
                candidate: Some(sha('b')),
            },
        )
        .unwrap();
        let message=format!("QA-Tree: {}\nQA-Tests: suite passed\nQA-Review: checked\nQA-UI: verified\nQA-Repair: large quantity traps | prevents preview opening | large amount now renders",sha('c'));
        let diff = json!({"sha":sha('b'),"commit":{"tree":{"sha":sha('c')},"message":message},"files":[
            {"filename":VIEW,"status":"modified"},
            {"filename":MODEL,"status":"modified","changes":7,"patch":"fix"},
            {"filename":TEST,"status":"added","changes":18,"patch":"regression"}]});
        let tree = json!({"sha":sha('c'),"truncated":false,"tree":[{"path":MODEL,"type":"blob","mode":"100644"},{"path":TEST,"type":"blob","mode":"100644"}]});
        (s, p, diff, tree)
    }
    fn observe(s: &Snapshot, p: &Policy, d: &Value, t: &Value) -> Option<Receipt> {
        let mut api = Api {
            repo: BRADOS,
            base: INTEGRATION,
            fetch: |path: &str| {
                if path.ends_with(&format!("commits/{}?per_page=100", sha('b'))) {
                    Some(d.clone())
                } else if path.ends_with(&format!("git/trees/{}?recursive=1", sha('c'))) {
                    Some(t.clone())
                } else {
                    None
                }
            },
        };
        api.publication(p, s, 2, &sha('b'))
    }
    #[test]
    fn live_extra_paths_require_proof_for_the_published_candidate() {
        let (mut s, p, d, t) = sample();
        let proof = observe(&s, &p, &d, &t);
        let publish = Effect::Publish {
            run: 2,
            parent: sha('a'),
            candidate: sha('b'),
        };
        for verified in [false, true] {
            let got = require_host_proof(&s, &publish, proof.clone(), |_, run, commit| {
                assert_eq!((run, commit), (2, sha('b').as_str()));
                Ok(verified)
            })
            .unwrap();
            assert_eq!(
                matches!(got, Some(Receipt::PublishedRepair(_, _))),
                verified
            );
            assert_eq!(matches!(got, Some(Receipt::Failed(_))), !verified);
        }
        let check = Effect::Check {
            run: 2,
            parent: sha('a'),
        };
        assert!(require_host_proof(&s, &check, proof.clone(), |_, _, _| unreachable!()).is_err());
        let unrelated = Effect::Publish {
            run: 2,
            parent: sha('a'),
            candidate: sha('d'),
        };
        assert!(matches!(
            require_host_proof(&s, &unrelated, proof.clone(), |_, _, _| unreachable!()),
            Ok(Some(Receipt::Failed(_)))
        ));
        assert!(
            require_host_proof(&s, &publish, proof.clone(), |_, _, _| Err(
                "receipt inaccessible".into()
            ))
            .is_err()
        );
        let scoped = Some(Receipt::Published(sha('b')));
        assert_eq!(
            require_host_proof(&s, &publish, scoped.clone(), |_, _, _| unreachable!()).unwrap(),
            scoped
        );
        s.project = "demo".into();
        assert_eq!(
            require_host_proof(&s, &publish, proof.clone(), |_, _, _| unreachable!()).unwrap(),
            proof
        );
    }

    #[test]
    fn scoped_repair_survives_replay_and_expires_on_revision() {
        let (mut s, p, d, t) = sample();
        let result = observe(&s, &p, &d, &t).unwrap();
        let Receipt::PublishedRepair(_, repair) = &result else {
            panic!()
        };
        assert_eq!(repair.lines, 25);
        let mut forged = repair.clone();
        forged.paths.insert("factory/prompts/worker.md".into());
        let key = s.pending.keys().next().unwrap().clone();
        assert!(s
            .clone()
            .receive(&p, key.clone(), Receipt::PublishedRepair(sha('b'), forged))
            .is_err());
        s.receive(&p, key, result).unwrap();
        assert_eq!(s.issues[&1].head, sha('b'));
        assert_eq!(s.issues[&1].tasks["a"].status, Status::Satisfied(2));
        assert_eq!(
            s.repair_paths(1, None),
            BTreeSet::from([MODEL.into(), TEST.into()])
        );
        let mut restored: Snapshot =
            serde_json::from_slice(&serde_json::to_vec(&s).unwrap()).unwrap();
        assert_eq!(restored.qa_repairs, s.qa_repairs);
        restored.issues.get_mut(&1).unwrap().revision += 1;
        assert!(restored.repair_paths(1, None).is_empty());
    }
    #[test]
    fn policy_scope_and_cumulative_budgets() {
        let (mut s, p, d, t) = sample();
        let Some(Receipt::PublishedRepair(_, mut repair)) = observe(&s, &p, &d, &t) else {
            panic!()
        };
        for path in [
            "ios/BradOS/BradOS/Views/../Other.swift",
            "ios/BradOS/BradOS/Views/Auth.swift",
            "ios/BradOS/BradOS/Views/.X.swift",
            "ios/BradOS/BradOS/Views2/Bad.swift",
            "factory/file.swift",
            VIEW,
        ] {
            let mut bad = repair.clone();
            bad.paths.insert(path.into());
            assert!(!s.allows_repair(&p, 2, &bad), "{path}");
        }
        let mut pair = repair.clone();
        pair.paths
            .insert("ios/BradOS/BradOS/Views/Second.swift".into());
        assert!(s.allows_repair(&p, 2, &pair));
        pair.paths
            .insert("ios/BradOS/BradOS/Views/Third.swift".into());
        assert!(!s.allows_repair(&p, 2, &pair));
        assert!(!s.allows_repair(&policy(), 2, &repair));
        repair.paths.remove(MODEL);
        assert!(s.allows_repair(&p, 2, &repair));
        repair.lines = 190;
        s.qa_repairs.insert(2, repair.clone());
        assert!(!s.allows_repair(&p, 2, &repair));
        repair.lines = 10;
        assert!(s.allows_repair(&p, 2, &repair));
        repair.paths.insert(TEST.replace("Formatter", "Item"));
        repair.paths.insert(TEST.replace("Formatter", "More"));
        assert!(!s.allows_repair(&p, 2, &repair));
    }
    #[test]
    fn github_rejects_unbounded_unverified_and_ambiguous_repairs() {
        let (s, p, d, t) = sample();
        for (path, v) in [
            ("/files/1/status", json!("added")),
            ("/files/1/changes", json!(201)),
            ("/files/1/patch", json!("")),
            ("/files/2/filename", json!(MODEL)),
            ("/files/2/filename", json!(VIEW)),
            ("/files/0/filename", json!(TEST)),
            ("/commit/tree/sha", json!(sha('f'))),
            ("/files", json!([])),
            ("/files", json!(vec![d["files"][0].clone(); 100])),
            (
                "/commit/message",
                json!(format!(
                    "{}\nQA-Repair: extra",
                    d["commit"]["message"].as_str().unwrap()
                )),
            ),
            (
                "/commit/message",
                json!(d["commit"]["message"]
                    .as_str()
                    .unwrap()
                    .split("QA-Repair:")
                    .next()
                    .unwrap()),
            ),
        ] {
            let mut bad = d.clone();
            *bad.pointer_mut(path).unwrap() = v;
            assert!(
                matches!(observe(&s, &p, &bad, &t), Some(Receipt::Failed(_))),
                "{path}"
            );
        }
        let mut bad = t.clone();
        bad["truncated"] = json!(true);
        assert_eq!(observe(&s, &p, &d, &bad), None);
        bad = t.clone();
        bad["tree"][0]["mode"] = json!("120000");
        assert!(matches!(
            observe(&s, &p, &d, &bad),
            Some(Receipt::Failed(_))
        ));
        let mut normal = d.clone();
        normal["files"] =
            json!([{"filename":VIEW,"status":"renamed","previous_filename":"secrets"}]);
        assert!(matches!(
            observe(&s, &p, &normal, &t),
            Some(Receipt::Failed(_))
        ));
        normal["files"] = json!([{"filename":VIEW,"status":"modified"}]);
        assert_eq!(
            observe(&s, &p, &normal, &t),
            Some(Receipt::Published(sha('b')))
        );
        normal["sha"] = json!(sha('f'));
        assert_eq!(observe(&s, &p, &normal, &t), None);
    }
}

// Verify the historical task as well as the issue. Never use a PR's cached
// base as authority for a new assignment.
pub(in crate::factory) fn carry_refs(
    original: &crate::factory::reconcile::Request,
    x: &crate::factory::reconcile::Resolution,
    stopped: u64,
    launching: bool,
    mut fetch: impl FnMut(&str) -> Option<Value>,
) -> Option<()> {
    let id = original.issue;
    crate::factory::service::conflict::unpublished(id, stopped, &mut fetch)?;
    let mut api = Api {
        repo: BRADOS,
        base: INTEGRATION,
        fetch: &mut fetch,
    };
    if launching
        && (api.tip(&format!("factory/issue-{id}"))? != x.tip || api.tip(INTEGRATION)? != x.base)
    {
        return None;
    }
    let prior = x.prior?;
    let commit = api.read(&format!("git/commits/{}", x.tip))?;
    qa_record(&commit)?;
    (commit["sha"] == x.tip
        && commit["tree"]["sha"] == original.tree
        && commit["parents"].as_array()?.len() == 1
        && commit["parents"][0]["sha"] == original.candidate
        && api.tip(&format!("factory/task-{id}-{prior}"))? == x.tip)
        .then_some(())
}
