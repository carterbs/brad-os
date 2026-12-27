//! Read-only replay of the historical promotion cases in WorkerRecovery.tla.
//! No release executable or provider imports this module.
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct Preview {
    pub repository: String,
    pub sync_pr: u64,
    pub sync_sha: String,
    pub main_sha: String,
    pub integration_sha: String,
    pub commits: Vec<String>,
    pub changed_paths: Vec<String>,
    pub affected_checks: Vec<String>,
}

impl Preview {
    fn branch(&self) -> String {
        if self.sync_pr == 0 {
            format!("factory/release-{}", self.sync_sha)
        } else {
            "integration".into()
        }
    }
}
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct PullRequest {
    pub number: u64,
    pub state: String,
    pub merged: bool,
    pub draft: bool,
    pub head_ref: String,
    pub head_sha: String,
    pub head_repository: String,
    pub base_ref: String,
    pub base_sha: String,
    pub base_repository: String,
    pub author: String,
    pub merge_sha: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct RequiredCheck {
    pub name: String,
    pub app_id: u64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct Protection {
    pub strict: bool,
    pub enforce_admins: bool,
    pub dismiss_stale_reviews: bool,
    pub required_approvals: u32,
    pub checks: Vec<RequiredCheck>,
}

impl Protection {
    pub fn validate(&self) -> Result<(), String> {
        if !self.strict
            || !self.enforce_admins
            // GateEvidence always checks the latest review against the exact head,
            // even on repositories that retain old approvals in GitHub.
            || self.required_approvals == 0
            || self.checks.is_empty()
            || self
                .checks
                .iter()
                .any(|check| check.name.trim().is_empty() || check.app_id == 0)
        {
            return Err(
                "main protection does not enforce strict checks, fresh review and administrators"
                    .into(),
            );
        }
        let names = self
            .checks
            .iter()
            .map(|check| &check.name)
            .collect::<BTreeSet<_>>();
        if names.len() != self.checks.len() {
            return Err("main protection contains duplicate required check names".into());
        }
        Ok(())
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct CheckObservation {
    pub name: String,
    pub app_id: u64,
    pub head_sha: String,
    pub status: String,
    pub conclusion: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ReviewObservation {
    pub author: String,
    pub state: String,
    pub commit_sha: String,
    pub submitted_at: String,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct GateEvidence {
    pub pr_number: u64,
    pub head_sha: String,
    pub base_sha: String,
    pub mergeable: bool,
    pub checks: Vec<CheckObservation>,
    pub reviews: Vec<ReviewObservation>,
}

impl GateEvidence {
    pub fn validate(
        &self,
        preview: &Preview,
        pr: &PullRequest,
        protection: &Protection,
    ) -> Result<(), String> {
        protection.validate()?;
        if self.pr_number != pr.number
            || pr.head_ref != preview.branch()
            || pr.base_ref != "main"
            || pr.head_repository != "carterbs/brad-os"
            || pr.base_repository != "carterbs/brad-os"
            || pr.head_sha != preview.integration_sha
            || pr.base_sha != preview.main_sha
            || self.head_sha != preview.integration_sha
            || self.base_sha != preview.main_sha
            || pr.state != "open"
            || pr.merged
            || pr.draft
            || !self.mergeable
        {
            return Err("promotion PR or gate evidence is stale or unavailable".into());
        }
        for required in &protection.checks {
            let mut matching = self.checks.iter().filter(|check| {
                check.name == required.name
                    && check.app_id == required.app_id
                    && check.head_sha == preview.integration_sha
            });
            let Some(check) = matching.next() else {
                return Err(format!(
                    "required check is missing for current head: {}",
                    required.name
                ));
            };
            if matching.next().is_some() {
                return Err(format!(
                    "required check is ambiguous for current head: {}",
                    required.name
                ));
            }
            if check.status != "completed" || check.conclusion.as_deref() != Some("success") {
                return Err(format!(
                    "required check has not passed for current head: {}",
                    required.name
                ));
            }
        }
        let mut latest = std::collections::BTreeMap::<&str, &ReviewObservation>::new();
        for review in &self.reviews {
            let replace = latest
                .get(review.author.as_str())
                .is_none_or(|current| current.submitted_at <= review.submitted_at);
            if replace {
                latest.insert(review.author.as_str(), review);
            }
        }
        let approvals = latest
            .values()
            .filter(|review| {
                review.author != pr.author
                    && review.state == "APPROVED"
                    && review.commit_sha == preview.integration_sha
            })
            .map(|review| review.author.as_str())
            .collect::<BTreeSet<_>>();
        let needed = protection.required_approvals.max(1) as usize;
        if approvals.len() < needed {
            return Err("an approving review for the current integration head is required".into());
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn preview() -> Preview {
        Preview {
            repository: "carterbs/brad-os".into(),
            sync_pr: 17,
            sync_sha: "1".repeat(40),
            main_sha: "2".repeat(40),
            integration_sha: "3".repeat(40),
            commits: vec!["3".repeat(40)],
            changed_paths: vec!["ios/BradOS/project.yml".into()],
            affected_checks: vec!["Validate (typecheck + lint + test + architecture)".into()],
        }
    }

    fn pr(preview: &Preview) -> PullRequest {
        PullRequest {
            number: 23,
            state: "open".into(),
            merged: false,
            draft: false,
            head_ref: "integration".into(),
            head_sha: preview.integration_sha.clone(),
            head_repository: preview.repository.clone(),
            base_ref: "main".into(),
            base_sha: preview.main_sha.clone(),
            base_repository: preview.repository.clone(),
            author: "promotion-bot".into(),
            merge_sha: None,
        }
    }

    fn protection() -> Protection {
        Protection {
            strict: true,
            enforce_admins: true,
            dismiss_stale_reviews: true,
            required_approvals: 1,
            checks: vec![RequiredCheck {
                name: "Validate (typecheck + lint + test + architecture)".into(),
                app_id: 15368,
            }],
        }
    }

    fn gates(preview: &Preview, pr: &PullRequest) -> GateEvidence {
        GateEvidence {
            pr_number: pr.number,
            head_sha: preview.integration_sha.clone(),
            base_sha: preview.main_sha.clone(),
            mergeable: true,
            checks: vec![CheckObservation {
                name: "Validate (typecheck + lint + test + architecture)".into(),
                app_id: 15368,
                head_sha: preview.integration_sha.clone(),
                status: "completed".into(),
                conclusion: Some("success".into()),
            }],
            reviews: vec![ReviewObservation {
                author: "independent-reviewer".into(),
                state: "APPROVED".into(),
                commit_sha: preview.integration_sha.clone(),
                submitted_at: "2026-12-19T12:00:00Z".into(),
            }],
        }
    }

    #[test]
    fn promotion_gates_bind_app_check_review_and_mergeability_to_the_exact_heads() {
        let preview = preview();
        let pr = pr(&preview);
        let protection = protection();
        let mut evidence = gates(&preview, &pr);
        assert!(evidence.validate(&preview, &pr, &protection).is_ok());

        let mut live = protection.clone();
        live.strict = false;
        assert!(evidence.validate(&preview, &pr, &live).is_err());
        live.strict = true;
        live.dismiss_stale_reviews = false;
        assert!(evidence.validate(&preview, &pr, &live).is_ok());
        evidence.reviews[0].commit_sha = preview.main_sha.clone();
        assert!(evidence.validate(&preview, &pr, &live).is_err());
        evidence.reviews[0].commit_sha = preview.integration_sha.clone();
        evidence.checks[0].app_id += 1;
        assert!(evidence.validate(&preview, &pr, &protection).is_err());
        evidence.checks[0].app_id = protection.checks[0].app_id;
        evidence.reviews.push(ReviewObservation {
            author: "independent-reviewer".into(),
            state: "CHANGES_REQUESTED".into(),
            commit_sha: preview.integration_sha.clone(),
            submitted_at: "2026-12-19T12:01:00Z".into(),
        });
        assert!(evidence.validate(&preview, &pr, &protection).is_err());
        evidence.reviews.pop();
        evidence.checks[0].head_sha = preview.main_sha.clone();
        assert!(evidence.validate(&preview, &pr, &protection).is_err());
        evidence.checks[0].head_sha = preview.integration_sha.clone();
        evidence.mergeable = false;
        assert!(evidence.validate(&preview, &pr, &protection).is_err());

        evidence.mergeable = true;
        evidence.reviews[0].author = pr.author.clone();
        assert!(evidence.validate(&preview, &pr, &protection).is_err());
    }
}
