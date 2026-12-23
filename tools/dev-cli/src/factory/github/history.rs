//! A reused issue branch can have one completed historical generation.
use super::*;

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn historical_head_must_be_merged_and_strictly_behind_both_refs() {
        let old = "a".repeat(40);
        let head = "b".repeat(40);
        let base = "c".repeat(40);
        for bad in [
            "",
            "both",
            "closed",
            "foreign",
            "merge",
            "base",
            "head",
            "truncated",
            "duplicate",
            "changed",
            "wrong-ref",
            "unknown",
        ] {
            let prior = json!({"number":8,"state":"closed","merged":true,"merged_at":"2026-02-01T00:00:00Z",
                "merge_commit_sha":old,"head":{"sha":old,"ref":"factory/issue-1","repo":{"full_name":BRADOS}},
                "base":{"ref":INTEGRATION,"repo":{"full_name":BRADOS}}});
            let current = json!({"number":9,"head":{"sha":head,"ref":"factory/issue-1","repo":{"full_name":BRADOS}},
                "base":{"ref":INTEGRATION,"repo":{"full_name":BRADOS}},"state":"open","merged":false});
            let mut list = vec![prior.clone()];
            if matches!(bad, "both" | "truncated" | "duplicate" | "changed") {
                list.insert(0, current.clone());
            }
            if bad == "duplicate" {
                list[0] = prior.clone();
            }
            let get = |p: &str| {
                let path = p.strip_prefix("repos/carterbs/brad-os/")?;
                Some(match path {
                    "git/ref/heads/integration" => {
                        json!({"ref":"refs/heads/integration","object":{"type":"commit","sha":base}})
                    }
                    "git/ref/heads/factory/issue-1" => {
                        json!({"ref":"refs/heads/factory/issue-1","object":{"type":"commit","sha":head}})
                    }
                    "pulls/8" => {
                        let mut row = prior.clone();
                        match bad {
                            "closed" => row["merged"] = json!(false),
                            "foreign" => row["head"]["repo"]["full_name"] = json!("other/repo"),
                            "merge" => row["merge_commit_sha"] = json!(base),
                            "wrong-ref" => row["head"]["ref"] = json!("factory/issue-2"),
                            "unknown" => return None,
                            _ => {}
                        };
                        row
                    }
                    "pulls/9" => current.clone(),
                    s if s.starts_with("compare/") => {
                        let fail = (bad == "base" && s.ends_with(&base))
                            || (bad == "head" && s.ends_with(&head));
                        json!({"status":if fail{"diverged"}else{"ahead"},"merge_base_commit":{"sha":old}})
                    }
                    s if s.starts_with("pulls?") => {
                        if s.ends_with("page=3") && bad == "truncated" {
                            json!([current, prior, prior])
                        } else if s.ends_with("page=3") && bad == "changed" {
                            json!([prior, current])
                        } else {
                            json!(list)
                        }
                    }
                    _ => return None,
                })
            };
            assert_eq!(
                pr_needed(1, &head, None, get),
                match bad {
                    "" => Some(true),
                    "both" => Some(false),
                    _ => None,
                },
                "{bad}"
            );
            if bad == "both" {
                assert_eq!(
                    Api {
                        repo: BRADOS,
                        base: INTEGRATION,
                        fetch: get
                    }
                    .pr(1, &head, None),
                    Some(current)
                );
            }
        }
    }
}

impl<F: FnMut(&str) -> Option<Value>> Api<'_, F> {
    // Only retire a single fast-forwarded, fully included generation. A
    // closed PR or an unrelated merge cannot prove that the branch is free.
    pub(super) fn current_rows(
        &mut self,
        issue: u64,
        head: &str,
        list: Value,
    ) -> Option<Vec<Value>> {
        let rows = list.as_array()?;
        if rows.is_empty() || (rows.len() == 1 && rows[0]["state"] != "closed") {
            return Some(rows.clone());
        }
        if self.repo != BRADOS || self.base != INTEGRATION || rows.len() > 2 {
            return None;
        }
        if rows.len() == 2 {
            let all = self.read(&format!(
                "pulls?state=all&head=carterbs%3Afactory%2Fissue-{issue}&per_page=3"
            ))?;
            if all != list {
                return None;
            }
        }
        let mut retired = rows.iter().filter(|r| r["state"] == "closed");
        let old = retired.next()?;
        let n = old["number"].as_u64()?;
        let prior = oid(&old["head"]["sha"])?;
        if retired.next().is_some() || old["merge_commit_sha"] != prior || prior == head {
            return None;
        }
        let detail = self.pr(issue, prior, Some(&n.to_string()))?;
        if detail["state"] != "closed"
            || detail["merged"] != true
            || detail["merged_at"].as_str()?.is_empty()
            || detail["merge_commit_sha"] != prior
        {
            return None;
        }
        let base = self.tip(INTEGRATION)?;
        if self.relation(prior, &base)? != "ahead"
            || self.relation(prior, head)? != "ahead"
            || self.tip(&format!("factory/issue-{issue}"))? != head
            || self.tip(INTEGRATION)? != base
        {
            return None;
        }
        let mut current = vec![];
        for row in rows.iter().filter(|r| r["state"] != "closed") {
            if row["number"].as_u64()? <= n || row["state"] != "open" || row["head"]["sha"] != head
            {
                return None;
            }
            current.push(row.clone());
        }
        Some(current)
    }
}
