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

#[test]
fn source_drift_invalidates_candidate_qa_and_merge_started_state_cannot_refresh() {
    let mut state = PromotionState::new(preview());
    state.candidate_qa = Some(QaEvidence {
        source_sha: state.preview.integration_sha.clone(),
        base_sha: state.preview.main_sha.clone(),
        report: "simulator QA passed".into(),
        passed: true,
    });
    let mut changed = state.preview.clone();
    changed.integration_sha = "4".repeat(40);
    changed.commits.push(changed.integration_sha.clone());
    assert!(state.refresh_preview(changed.clone()).unwrap());
    assert_eq!(state.preview, changed);
    assert!(state.candidate_qa.is_none());

    state.merge = WriteState::Pending {
        operation_id: "merge-pending".into(),
    };
    let mut later = state.preview.clone();
    later.integration_sha = "5".repeat(40);
    assert!(state.refresh_preview(later).is_err());
}
