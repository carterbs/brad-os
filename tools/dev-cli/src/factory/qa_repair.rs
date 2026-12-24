//! Small, evidence-bound exceptions for defects on an assigned app journey.
//! The graph stays immutable. Only a confirmed publication can extend the
//! reconciler's path set, and only for the accepted revision of that issue.
use super::*;
use std::path::Path;

pub(super) const GUIDANCE: &str = "Compare git diff --cached --no-renames --name-only -z <assigned-head> before QA and git diff --no-renames --name-only -z <assigned-head> HEAD before pushing against task.paths. You may fix a reproducible defect blocking an approved scenario, including behavior, accessibility, data presentation and recovery. Keep the original outcome. For an iOS task you may additionally modify up to TWO existing Swift files under ios/BradOS/BradOS/Views, ios/BradOS/BradOS/Components, or ios/BradOS/BradOSCore/Sources/BradOSCore/{Models,ViewModels,Extensions}, and add or modify up to TWO Swift *Tests.swift files under ios/BradOS/BradOSCore/Tests/BradOSCoreTests or ios/BradOS/BradOSTests. Maximum 200 changed lines across extras. Include a regression test and at least one planned file in the diff. No permission, authentication, privacy, security, storage, networking, release, deployment or unrelated changes. Never edit a sibling task's files. Rerun full validation and exact-tree guest QA. For extras add one commit trailer QA-Repair: <reproduction> | <why required by the assigned outcome> | <regression and observed result>. No extras beyond this budget across retries. Otherwise preserve work and report the blocker before pushing.";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct QaRepair {
    pub paths: BTreeSet<String>,
    pub evidence: String,
    pub lines: u64,
}

fn under(file: &str, root: &str) -> bool {
    Path::new(file).starts_with(root)
}
fn test(file: &str) -> bool {
    file.ends_with("Tests.swift")
        && [
            "ios/BradOS/BradOSCore/Tests/BradOSCoreTests",
            "ios/BradOS/BradOSTests",
        ]
        .iter()
        .any(|root| under(file, root))
}

impl QaRepair {
    pub(super) fn allowed(
        &self,
        policy: &Policy,
        issue: &Issue,
        key: &str,
        prior: &BTreeSet<String>,
    ) -> bool {
        let spec = &issue.tasks[key].spec;
        let evidence: Vec<_> = self.evidence.split('|').collect();
        if spec.kind != Kind::Code
            || !spec.paths.iter().any(|p| under(p, "ios/BradOS"))
            || self.paths.is_empty()
            || !(1..=200).contains(&self.lines)
            || self.evidence.len() > 1024
            || evidence.len() != 3
            || evidence.iter().any(|e| e.trim().len() < 8)
            || self.evidence.chars().any(char::is_control)
        {
            return false;
        }
        let mut sources = 0;
        let mut tests = 0;
        for f in self.paths.union(prior) {
            let lower = f.to_ascii_lowercase();
            if !f.ends_with(".swift")
                || !f.split('/').all(plan::identifier)
                || f.split('/').any(|c| c.starts_with('.'))
                || [
                    "auth",
                    "security",
                    "privacy",
                    "password",
                    "credential",
                    "keychain",
                    "permission",
                    "network",
                    "token",
                    "storage",
                    "persistence",
                    "healthkit",
                    "entitlement",
                    "billing",
                    "consent",
                    "sessionstore",
                ]
                .iter()
                .any(|s| lower.contains(s))
                || !policy.paths.iter().any(|root| under(f, root))
                || issue
                    .tasks
                    .values()
                    .any(|t| t.spec.paths.iter().any(|root| under(f, root)))
            {
                return false;
            }
            if test(f) {
                tests += 1
            } else if [
                "ios/BradOS/BradOS/Views",
                "ios/BradOS/BradOS/Components",
                "ios/BradOS/BradOSCore/Sources/BradOSCore/Models",
                "ios/BradOS/BradOSCore/Sources/BradOSCore/ViewModels",
                "ios/BradOS/BradOSCore/Sources/BradOSCore/Extensions",
            ]
            .iter()
            .any(|r| under(f, r))
            {
                sources += 1
            } else {
                return false;
            }
        }
        repair_budget(sources, tests, self.paths.iter().any(|p| test(p)), true)
    }
}

/// Shared with the TLC vector replay in verify_factory.
pub fn repair_budget(sources: usize, tests: usize, regression: bool, evidence: bool) -> bool {
    sources <= 2 && (1..=2).contains(&tests) && regression && evidence
}

impl Snapshot {
    pub(super) fn allows_repair(&self, p: &Policy, run: u64, repair: &QaRepair) -> bool {
        let r = &self.runs[&run];
        let i = &self.issues[&r.issue];
        let prior = self.repair_paths(r.issue, Some(&r.key));
        let all = self.repair_paths(r.issue, None);
        let used: u64 = self
            .qa_repairs
            .iter()
            .filter_map(|(n, a)| {
                let other = &self.runs[n];
                (other.issue == r.issue && other.revision == r.revision && other.key == r.key)
                    .then_some(a.lines)
            })
            .sum();
        repair
            .paths
            .iter()
            .all(|f| !all.contains(f) || prior.contains(f))
            && used.saturating_add(repair.lines) <= 200
            && repair.allowed(p, i, &r.key, &prior)
    }

    pub(super) fn repair_paths(&self, id: u64, key: Option<&str>) -> BTreeSet<String> {
        self.qa_repairs
            .iter()
            .filter(|(n, _)| {
                self.runs.get(n).is_some_and(|r| {
                    r.issue == id
                        && r.revision == self.issues[&id].revision
                        && key.is_none_or(|k| k == r.key)
                })
            })
            .flat_map(|(_, repair)| repair.paths.iter().cloned())
            .collect()
    }
}
